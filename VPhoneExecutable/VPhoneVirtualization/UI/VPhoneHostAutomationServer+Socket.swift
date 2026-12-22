import AppKit
import Foundation
import ImageIO
import VPhoneCoreKit

// MARK: - Lifecycle & Socket Server

extension VPhoneHostAutomationServer {
    /// `captureView` is nil for a headless launch.
    @discardableResult
    func start(
        captureView: VPhoneVirtualMachineView?,
        screenRecorder: VPhoneScreenRecorder,
        control: VPhoneGuestControl,
        screenWidth: Int,
        screenHeight: Int,
    ) -> Bool {
        self.captureView = captureView
        self.screenRecorder = screenRecorder
        self.control = control
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight

        isStopped = false
        VPhoneUnixSocket.removeStale(at: socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            print("[hostctl] failed to create socket: \(String(cString: strerror(errno)))")
            return false
        }

        // A machine deep in the library (a template being built) has a path
        // longer than sun_path; it is bound through a short link to its folder.
        let bindResult: Int32? = VPhoneUnixSocket.withAddressablePath(socketPath) { path in
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = path.utf8CString
            guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: pathBytes.count) { dst in
                    for (i, byte) in pathBytes.enumerated() {
                        dst[i] = byte
                    }
                }
            }
            let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            return withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    bind(fd, sockPtr, addrLen)
                }
            }
        }
        guard let bindResult else {
            print("[hostctl] socket path too long")
            close(fd)
            return false
        }
        guard bindResult == 0 else {
            print("[hostctl] bind failed: \(String(cString: strerror(errno)))")
            close(fd)
            return false
        }

        guard let entry = VPhoneUnixSocket.BoundPath(socketPath) else {
            close(fd)
            return false
        }
        let chmodError = entry.chmodIfUnchanged(0o600)
        guard chmodError == 0 else {
            print("[hostctl] chmod failed: \(String(cString: strerror(chmodError)))")
            entry.unlinkIfUnchanged()
            close(fd)
            return false
        }
        guard listen(fd, SOMAXCONN) == 0 else {
            print("[hostctl] listen failed: \(String(cString: strerror(errno)))")
            entry.unlinkIfUnchanged()
            close(fd)
            return false
        }

        boundSocket = entry
        listenFD = fd
        print("[hostctl] listening on \(socketPath)")

        let capturedFD = fd
        acceptQueue.async { [weak self] in
            Self.acceptLoop(listenFD: capturedFD, controller: self)
        }
        return true
    }

    func stop() {
        isStopped = true
        boundSocket?.unlinkIfUnchanged()
        boundSocket = nil
        if listenFD >= 0 {
            // Wake the blocked accept before a VM restart creates a new socket.
            shutdown(listenFD, SHUT_RDWR)
            close(listenFD)
            listenFD = -1
        }
    }

    /// Stops accepting new connections and awaits any in-flight command tasks
    /// (e.g. screenshots or direct-mapped memory dumps) before tearing down the VM.
    func stopAndDrain() async {
        stop()
        while !inFlightTasks.isEmpty {
            let pending = Array(inFlightTasks.values)
            for task in pending {
                await task.value
            }
        }
    }

    func handleClientCommand(fd: Int32, line: String) {
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.inFlightTasks.removeValue(forKey: taskID) }
            let response: Data
            if let self, !self.isStopped {
                response = await self.respond(to: line)
            } else {
                response = Self.makeReply(ok: false, error: "host control stopped")
            }
            Self.clientQueue.async {
                Self.write(response, to: fd)
                close(fd)
            }
        }
        inFlightTasks[taskID] = task
    }


    // MARK: - Accept Loop

    nonisolated static func acceptLoop(listenFD: Int32, controller: VPhoneHostAutomationServer?) {
        while true {
            let clientFD = accept(listenFD, nil, nil)
            guard clientFD >= 0 else {
                // A client that gives up before accept must not end the loop.
                if errno == EINTR || errno == ECONNABORTED {
                    continue
                }
                break
            }
            guard fcntl(clientFD, F_SETNOSIGPIPE, 1) != -1 else {
                close(clientFD)
                continue
            }
            var timeout = timeval(tv_sec: 15, tv_usec: 0)
            guard setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                             socklen_t(MemoryLayout<timeval>.size)) == 0,
                setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                           socklen_t(MemoryLayout<timeval>.size)) == 0
            else {
                close(clientFD)
                continue
            }
            clientQueue.async {
                serveClient(clientFD, controller: controller)
            }
        }
    }

    /// Socket reads and writes block, so they stay on `clientQueue`; only the
    /// command itself runs on the main actor, where it awaits without
    /// holding a thread.
    nonisolated static func serveClient(_ fd: Int32, controller: VPhoneHostAutomationServer?) {
        guard let (line, typedAhead) = readCommand(from: fd) else {
            close(fd)
            return
        }
        // A shell has no reply: the connection becomes the terminal, so it
        // leaves the one-line protocol here and never comes back to it.
        if let request = shellRequest(in: line) {
            relayShell(fd, request: request, typedAhead: typedAhead, controller: controller)
            return
        }
        Task { @MainActor in
            if let controller {
                controller.handleClientCommand(fd: fd, line: line)
            } else {
                let response = makeReply(ok: false, error: "host control stopped")
                clientQueue.async {
                    write(response, to: fd)
                    close(fd)
                }
            }
        }
    }

    // MARK: - Socket I/O

    /// The command line, and whatever arrived behind it. Only a shell has
    /// anything behind it: its client starts typing without waiting for a
    /// reply, and those keystrokes are already the session's input.
    nonisolated static func readCommand(from fd: Int32) -> (line: String, rest: Data)? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        var accumulated = Data()

        while accumulated.count < maximumRequestLength {
            let n = read(fd, &buffer, buffer.count)
            guard n > 0 else { break }
            accumulated.append(contentsOf: buffer[..<n])
            if buffer[..<n].contains(0x0A) {
                break
            }
        }

        if let nlRange = accumulated.firstIndex(of: 0x0A) {
            guard let line = String(data: accumulated[..<nlRange], encoding: .utf8) else { return nil }
            return (line, Data(accumulated[accumulated.index(after: nlRange)...]))
        }
        guard !accumulated.isEmpty, let line = String(data: accumulated, encoding: .utf8) else { return nil }
        return (line, Data())
    }

    // MARK: - Interactive Shell

    /// The parsed command when it is `{"t":"shell"}`, or nil for everything
    /// else, which the one-line protocol answers as it always has.
    nonisolated static func shellRequest(in line: String) -> [String: Any]? {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["t"] as? String == "shell"
        else { return nil }
        return json
    }

    /// `{"t":"shell"}` hands the connection to the guest's terminal: every
    /// byte after the command line is input, everything the session writes
    /// comes back, and one JSON line at the end says how it finished. So
    /// `nc -U .../vphone.sock` is a shell in the guest, and the terminal
    /// window opens the same route.
    ///
    /// `program` picks what runs (unset for vphoned's own JavaScript session,
    /// a bare name from the bootstrap, or an absolute path); `cols` and `rows`
    /// set the initial terminal size.
    nonisolated static func relayShell(
        _ fd: Int32,
        request: [String: Any],
        typedAhead: Data,
        controller: VPhoneHostAutomationServer?,
    ) {
        // A terminal with nobody typing at it is the normal state, so the
        // read timeout the line protocol wants would end a healthy session.
        // The send timeout stays: a client that stops reading must not hold
        // the session's output thread for good.
        var none = timeval(tv_sec: 0, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &none, socklen_t(MemoryLayout<timeval>.size))
        var send = timeval(tv_sec: 30, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &send, socklen_t(MemoryLayout<timeval>.size))

        let relay = VPhoneHostShellRelay(descriptor: fd)
        let options = VPhoneGuestShellChannel.Options(
            program: request["program"] as? String,
            columns: (request["cols"] as? NSNumber)?.intValue ?? 80,
            rows: (request["rows"] as? NSNumber)?.intValue ?? 24,
        )
        Task { @MainActor in
            do {
                guard let controller else { throw HostControlError.guestNotConnected }
                let channel = try await VPhoneGuestShellChannel.open(
                    control: try controller.connectedControl(),
                    options: options,
                    onOutput: { relay.deliver($0) },
                    onEnd: { relay.end($0) },
                )
                relay.attach(channel, typedAhead: typedAhead)
            } catch {
                relay.refuse(String(describing: error))
            }
        }
    }

    /// One JSON line, ready to write.

    nonisolated static func write(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written < 0, errno == EINTR {
                    continue
                }
                if written <= 0 {
                    break
                }
                offset += written
            }
        }
    }
}
