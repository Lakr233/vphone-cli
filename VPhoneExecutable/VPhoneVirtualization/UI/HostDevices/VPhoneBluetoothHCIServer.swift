import Foundation
import VPhoneCoreKit

/// How long the HCI server waits before reconnect attempt `attempt`.
enum VPhoneHCIReconnect {
    /// Wait before reconnect attempt `attempt` (0-based): min(5, 2^attempt) seconds.
    static func waitSeconds(attempt: Int) -> Double {
        min(5, pow(2, Double(max(0, attempt))))
    }
}

/// Host side of the guest's raw-HCI Bluetooth transport.
///
/// The guest shim (libvphonebthci) listens on a guest UNIX socket that vphoned
/// relays as `/v1/bluetooth-hci`. While the guest is connected, this server
/// opens a guest stream to vphoned, upgrades it to a WebSocket on that route,
/// and reads the shim's H4 command, ACL and SCO packets from its binary frames.
/// Every packet passes through the packet stage, which records it to the
/// capture writer when there is one; the backend's packets go back as binary
/// frames. All I/O is non-blocking on the
/// main queue.
@MainActor
final class VPhoneBluetoothHCIServer {
    nonisolated static let routePath = "/v1/bluetooth-hci"
    static let captureFileName = "bluetooth-hci.btsnoop"

    private let openStream: () async throws -> VPhoneGuestStream
    private let backend: any VPhoneHCIBackend
    var onControllerAddress: ((Data) -> Void)?
    private var controllerAddress: Data?
    /// Wraps the capture writer, which boot selection created before the VM started.
    private var stage: VPhoneHCIPacketStage
    private var task: Task<Void, Never>?
    private var attempt = 0

    // One stream at a time; all of this is reset for each.
    private var stream: VPhoneGuestStream?
    private var streamEnded: CheckedContinuation<Void, Never>?
    private var descriptor: Int32 = -1
    private var upgradeKey = ""
    private var upgradeHead: Data?
    private var connected = false
    private var decoder = VPhoneGuestWebSocketDecoder()
    private var framer = VPhoneH4Framer()
    private var writeBuffer: VPhoneHCIWriteBuffer?
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var writeSourceRunning = false

    init(
        capture: VPhoneBTSnoopWriter?,
        openStream: @escaping () async throws -> VPhoneGuestStream,
        backend: any VPhoneHCIBackend,
    ) {
        self.openStream = openStream
        self.backend = backend
        stage = VPhoneHCIPacketStage(capture: capture, log: { print($0) })
    }

    /// Starts the client task; does nothing while one is running.
    func guestDidConnect() {
        guard task == nil else { return }
        attempt = 0
        task = Task { [weak self] in
            await self?.run()
        }
    }

    /// Cancels the task and closes the stream.
    func guestDidDisconnect() {
        task?.cancel()
        task = nil
        closeStream()
    }

    /// Cancels the task, closes the stream, the backend and the capture file.
    func stop() {
        guestDidDisconnect()
        backend.close()
        stage.closeCapture()
    }

    // MARK: - Client task

    private func run() async {
        while !Task.isCancelled {
            if let stream = try? await openStream() {
                guard !Task.isCancelled else {
                    stream.connection.close()
                    return
                }
                await serve(stream)
            }
            guard !Task.isCancelled else { return }
            let wait = VPhoneHCIReconnect.waitSeconds(attempt: attempt)
            attempt += 1
            try? await Task.sleep(for: .seconds(wait))
        }
    }

    /// Upgrades the stream and pumps it until it ends.
    private func serve(_ stream: VPhoneGuestStream) async {
        let fd = stream.connection.fileDescriptor
        decoder = VPhoneGuestWebSocketDecoder()
        framer = VPhoneH4Framer()
        stage.reset()
        controllerAddress = nil
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        // The write buffer sets SO_NOSIGPIPE on the descriptor.
        let buffer = VPhoneHCIWriteBuffer(fileDescriptor: fd)
        // Mark current before awaiting so a guest disconnect or controller close ends it.
        self.stream = stream
        connected = false
        upgradeHead = Data()
        do {
            try await backend.start(
                deliver: { [weak self] in self?.toGuest($0) },
                closed: { [weak self] in self?.closeStream() },
            )
        } catch {
            if isCurrent(stream) { closeStream() }
            return
        }
        // closeStream() ran during the wait and closed this stream; a newer one may be current.
        guard isCurrent(stream) else { return }
        descriptor = fd
        writeBuffer = buffer

        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        readSource.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.readable() }
        }
        let writeSource = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: .main)
        writeSource.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.flush() }
        }
        // The stream closes once neither source can touch its descriptor.
        let sources = DispatchGroup()
        for source in [readSource, writeSource] as [any DispatchSourceProtocol] {
            sources.enter()
            source.setCancelHandler { sources.leave() }
        }
        sources.notify(queue: .main) { stream.connection.close() }
        self.readSource = readSource
        self.writeSource = writeSource
        writeSourceRunning = false
        readSource.resume()

        let upgrade = VPhoneGuestWebSocket.upgradeRequest(path: Self.routePath)
        upgradeKey = upgrade.key
        writeBuffer?.append(upgrade.request)
        flush()

        await withCheckedContinuation { continuation in
            if self.stream == nil {
                continuation.resume()
            } else {
                streamEnded = continuation
            }
        }
    }

    private func isCurrent(_ stream: VPhoneGuestStream) -> Bool {
        self.stream?.connection === stream.connection
    }

    /// Ends the current stream: cancels both sources, which then close it,
    /// and lets the client task go on to its reconnect wait.
    private func closeStream() {
        guard let stream else { return }
        self.stream = nil
        // Before the upgrade there are no sources whose cancel handlers close it.
        if readSource == nil { stream.connection.close() }
        descriptor = -1
        writeBuffer = nil
        upgradeHead = nil
        readSource?.cancel()
        readSource = nil
        if let writeSource {
            if !writeSourceRunning { writeSource.resume() }
            writeSource.cancel()
        }
        writeSource = nil
        writeSourceRunning = false
        backend.stop()
        if connected {
            connected = false
            print("[bluetooth-hci] guest disconnected")
        }
        streamEnded?.resume()
        streamEnded = nil
    }

    // MARK: - Reading

    private func readable() {
        guard descriptor >= 0 else { return }
        var bytes = [UInt8](repeating: 0, count: 65536)
        var count: Int
        repeat {
            count = bytes.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
        } while count < 0 && errno == EINTR
        if count < 0, errno == EAGAIN { return }
        guard count > 0 else {
            closeStream()
            return
        }
        var data = Data(bytes[0 ..< count])

        if var head = upgradeHead {
            head.append(data)
            let terminator = Data("\r\n\r\n".utf8)
            guard let end = head.range(of: terminator) else {
                // An upgrade reply is a few hundred bytes.
                if head.count > 16384 { closeStream() } else { upgradeHead = head }
                return
            }
            guard VPhoneGuestWebSocket.validateUpgradeResponse(
                Data(head[head.startIndex ..< end.upperBound]), key: upgradeKey,
            ) else {
                closeStream()
                return
            }
            upgradeHead = nil
            data = Data(head[end.upperBound...])
            if data.isEmpty { return }
        }

        let events: [VPhoneGuestWebSocketDecoder.Event]
        do {
            events = try decoder.feed(data)
        } catch {
            closeStream()
            return
        }
        for event in events {
            switch event {
            case let .binary(payload):
                if !connected {
                    connected = true
                    attempt = 0
                    print("[bluetooth-hci] guest connected")
                }
                guard handle(payload) else { return }
            case let .pong(payload):
                writeBuffer?.append(VPhoneGuestWebSocket.controlFrame(opcode: 0xA, payload: payload))
            case .close:
                closeStream()
                return
            }
        }
        flush()
    }

    /// Frames one binary payload and sends each packet through the stage to
    /// the backend. False when the stream was closed.
    private func handle(_ payload: Data) -> Bool {
        let packets: [VPhoneH4Packet]
        do {
            packets = try framer.append(payload)
        } catch let VPhoneH4Framer.Failure.unknownIndicator(indicator) {
            print("[bluetooth-hci] unknown H4 indicator 0x\(String(format: "%02x", indicator)); closing")
            closeStream()
            return false
        } catch {
            closeStream()
            return false
        }
        for packet in packets {
            let out = stage.fromGuest(packet)
            for toController in out.toController {
                backend.send(toController)
            }
            // The stage's own answers go straight to the guest, not back through the stage.
            for toGuest in out.toGuest {
                writeFrame(toGuest)
            }
        }
        return true
    }

    // MARK: - Writing

    /// Writes one controller packet, through the stage, to the guest. Dropped
    /// with no stream or before the upgrade completes.
    private func toGuest(_ packet: VPhoneH4Packet) {
        guard stream != nil, upgradeHead == nil else { return }
        if let address = packet.controllerAddress, controllerAddress != address {
            controllerAddress = address
            onControllerAddress?(address)
        }
        for out in stage.fromController(packet) {
            writeFrame(out)
        }
    }

    /// Writes one packet to the guest as one binary frame. Dropped with no
    /// stream or before the upgrade completes.
    private func writeFrame(_ packet: VPhoneH4Packet) {
        guard stream != nil, upgradeHead == nil else { return }
        writeBuffer?.append(VPhoneGuestWebSocket.binaryFrame(packet.bytes))
        flush()
    }

    private func flush() {
        guard descriptor >= 0, var buffer = writeBuffer else { return }
        let result = buffer.flush(to: descriptor)
        writeBuffer = buffer
        if result == 0 {
            suspendWriteSource()
        } else if result == EAGAIN, !buffer.exceedsLimit {
            resumeWriteSource()
        } else {
            closeStream()
        }
    }

    private func resumeWriteSource() {
        if !writeSourceRunning, let writeSource {
            writeSourceRunning = true
            writeSource.resume()
        }
    }

    private func suspendWriteSource() {
        if writeSourceRunning, let writeSource {
            writeSourceRunning = false
            writeSource.suspend()
        }
    }
}
