import Darwin
import Foundation
import os

// MARK: - VPhoneSSHRamdiskSession

/// Persistent metadata describing an active SSH Ramdisk VM session.
/// Stored at `<vmDir>/.ramdisk-session.json` while `vphone-hv --ramdisk` runs
/// and removed on shutdown; `loadActive(in:)` verifies that `pid` is still alive.
public struct VPhoneSSHRamdiskSession: Codable, Equatable, Sendable {
    public static let fileName = ".ramdisk-session.json"

    public let pid: Int32
    public let sshPort: UInt16
    public let sshIdentityPath: String
    public let startedAt: Date

    public init(pid: Int32, sshPort: UInt16, sshIdentityPath: String, startedAt: Date = Date()) {
        self.pid = pid
        self.sshPort = sshPort
        self.sshIdentityPath = sshIdentityPath
        self.startedAt = startedAt
    }

    public static func fileURL(in bundleURL: URL) -> URL {
        bundleURL.appendingPathComponent(fileName)
    }

    public static func loadActive(in bundleURL: URL) -> VPhoneSSHRamdiskSession? {
        let url = fileURL(in: bundleURL)
        guard let data = try? Data(contentsOf: url),
              let session = try? JSONDecoder().decode(VPhoneSSHRamdiskSession.self, from: data)
        else {
            return nil
        }
        guard session.pid > 0, kill(session.pid, 0) == 0 || errno == EPERM else {
            return nil
        }
        return session
    }

    public func write(in bundleURL: URL) throws {
        let url = Self.fileURL(in: bundleURL)
        let data = try JSONEncoder().encode(self)
        try data.write(to: url, options: .atomic)
        try? VPhoneHostFilePermissions.makeAccessible(at: url)
    }

    public static func remove(in bundleURL: URL) {
        _ = unlink(fileURL(in: bundleURL).path)
    }

    /// Standard OpenSSH command line to connect to this ramdisk session.
    public var sshCommandLine: String {
        let quotedKey = Self.shellQuote(sshIdentityPath)
        return "ssh -i \(quotedKey) -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -p \(sshPort) root@127.0.0.1"
    }

    /// Arguments to pass to `/usr/bin/ssh` directly.
    public var sshArguments: [String] {
        [
            "-i", sshIdentityPath,
            "-o", "StrictHostKeyChecking=no",
            "-o", "UserKnownHostsFile=/dev/null",
            "-o", "LogLevel=ERROR",
            "-o", "ServerAliveInterval=15",
            "-p", String(sshPort),
            "root@127.0.0.1",
        ]
    }

    private static func shellQuote(_ value: String) -> String {
        let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./~"))
        if !value.isEmpty, value.unicodeScalars.allSatisfy(safe.contains) {
            return value
        }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - VPhoneSSHRamdiskKeys

/// Manages the dedicated host SSH Ed25519 keypair under `~/.vphone/ssh/`
/// and collects authorized public keys for ramdisk injection.
public enum VPhoneSSHRamdiskKeys {
    public static func sshDirectory() -> URL {
        VPhoneResources.userDataRoot().appendingPathComponent("ssh", isDirectory: true)
    }

    public static func privateKeyURL() -> URL {
        sshDirectory().appendingPathComponent("id_ed25519")
    }

    public static func publicKeyURL() -> URL {
        sshDirectory().appendingPathComponent("id_ed25519.pub")
    }

    /// Ensures `~/.vphone/ssh/id_ed25519` (mode 0600) and `.pub` exist, creating
    /// them with `/usr/bin/ssh-keygen` on first use.
    @discardableResult
    public static func ensureHostKeypair() throws -> (privateKey: URL, publicKey: URL) {
        let dir = sshDirectory()
        let priv = privateKeyURL()
        let pub = publicKeyURL()
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        _ = chmod(dir.path, 0o700)

        if !fm.fileExists(atPath: priv.path) || !fm.fileExists(atPath: pub.path) {
            _ = unlink(priv.path)
            _ = unlink(pub.path)
            let result = try VPhoneProcessRunner.runCapturing(
                URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
                ["-q", "-t", "ed25519", "-N", "", "-C", "vphone-ramdisk", "-f", priv.path],
            )
            guard result.exitCode == 0 else {
                throw NSError(
                    domain: "VPhoneSSHRamdiskKeys",
                    code: Int(result.exitCode),
                    userInfo: [NSLocalizedDescriptionKey: "ssh-keygen failed: \(result.stderr)"],
                )
            }
        }
        _ = chmod(priv.path, 0o600)
        _ = chmod(pub.path, 0o644)
        return (priv, pub)
    }

    /// Collects `~/.vphone/ssh/id_ed25519.pub` plus any `~/.ssh/id_*.pub` keys.
    public static func collectAuthorizedKeys() throws -> String {
        let (_, pub) = try ensureHostKeypair()
        var lines: [String] = []
        var seen = Set<String>()

        func appendKeyFile(_ url: URL) {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
                if seen.insert(trimmed).inserted {
                    lines.append(trimmed)
                }
            }
        }

        appendKeyFile(pub)
        let userHome = VPhoneInvokingUser.current?.home ?? FileManager.default.homeDirectoryForCurrentUser
        let userSSH = userHome.appendingPathComponent(".ssh", isDirectory: true)
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: userSSH.path) {
            for name in entries.sorted() where name.hasPrefix("id_") && name.hasSuffix(".pub") {
                appendKeyFile(userSSH.appendingPathComponent(name))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - VPhoneSSHRamdiskBannerProbe

/// Checks whether a local SSH endpoint answers with an `"SSH-2.0-"` greeting.
public enum VPhoneSSHRamdiskBannerProbe {
    public static func probe(port: UInt16, timeoutSeconds: Double = 1.0) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var tv = timeval(
            tv_sec: Int(timeoutSeconds),
            tv_usec: __darwin_suseconds_t((timeoutSeconds - floor(timeoutSeconds)) * 1_000_000),
        )
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { return false }

        var buf = [UInt8](repeating: 0, count: 32)
        let n = recv(fd, &buf, buf.count, 0)
        guard n >= 8 else { return false }
        return String(decoding: buf.prefix(n), as: UTF8.self).hasPrefix("SSH-2.0-")
    }
}

// MARK: - VPhoneRamdiskSSHProxy

/// Bridges `127.0.0.1:<port>` TCP connections over the VM's user-space
/// `vphone-usbmuxd.sock` to guest TCP port 22.
public final class VPhoneRamdiskSSHProxy: @unchecked Sendable {
    public let usbmuxdSocketPath: String
    public let guestPort: UInt16
    public private(set) var boundPort: UInt16 = 0

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private struct State {
        var listenFD: Int32 = -1
        var stopped = false
    }

    public init(usbmuxdSocketPath: String, guestPort: UInt16 = 22) {
        self.usbmuxdSocketPath = usbmuxdSocketPath
        self.guestPort = guestPort
    }

    deinit {
        stop()
    }

    @discardableResult
    public func start(requestedPort: UInt16 = 0) throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        sin.sin_port = requestedPort.bigEndian

        let bindRC = withUnsafePointer(to: &sin) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EADDRINUSE)
        }
        guard Darwin.listen(fd, 32) == 0 else {
            let err = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &boundLen)
            }
        }
        let port = UInt16(bigEndian: bound.sin_port)
        boundPort = port
        lock.withLock {
            $0.listenFD = fd
            $0.stopped = false
        }

        let thread = Thread { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
        thread.name = "vphone.ramdisk.ssh-proxy"
        thread.start()
        return port
    }

    public func stop() {
        let fd: Int32 = lock.withLock { state in
            state.stopped = true
            let current = state.listenFD
            state.listenFD = -1
            return current
        }
        if fd >= 0 {
            _ = shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    private func acceptLoop(listenFD: Int32) {
        while !lock.withLock({ $0.stopped }) {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let pr = poll(&pfd, 1, 500)
            if pr <= 0 { continue }
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 { continue }

            let muxPath = usbmuxdSocketPath
            let targetPort = guestPort
            let worker = Thread {
                Self.handleClient(clientFD: clientFD, usbmuxdSocketPath: muxPath, guestPort: targetPort)
            }
            worker.name = "vphone.ramdisk.ssh-client"
            worker.start()
        }
    }

    private static func handleClient(clientFD: Int32, usbmuxdSocketPath: String, guestPort: UInt16) {
        defer { close(clientFD) }
        guard let muxFD = connectViaUSBMux(socketPath: usbmuxdSocketPath, guestPort: guestPort) else {
            return
        }
        defer { close(muxFD) }

        var buf = [UInt8](repeating: 0, count: 32768)
        var pfds = [
            pollfd(fd: clientFD, events: Int16(POLLIN), revents: 0),
            pollfd(fd: muxFD, events: Int16(POLLIN), revents: 0),
        ]
        while true {
            pfds[0].revents = 0
            pfds[1].revents = 0
            let pr = poll(&pfds, 2, 30_000)
            if pr < 0 {
                if errno == EINTR { continue }
                break
            }
            if pr == 0 { continue }

            if (pfds[0].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                let n = recv(clientFD, &buf, buf.count, 0)
                if n <= 0 { break }
                if !writeAll(fd: muxFD, bytes: buf, count: n) { break }
            }
            if (pfds[1].revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                let n = recv(muxFD, &buf, buf.count, 0)
                if n <= 0 { break }
                if !writeAll(fd: clientFD, bytes: buf, count: n) { break }
            }
        }
    }

    private static func connectViaUSBMux(socketPath: String, guestPort: UInt16) -> Int32? {
        guard let deviceID = queryFirstDeviceID(socketPath: socketPath) else { return nil }
        guard case let .success(fd) = VPhoneUnixSocket.connect(to: socketPath) else { return nil }

        let swappedPort = Int(guestPort.bigEndian)
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>MessageType</key>
            <string>Connect</string>
            <key>DeviceID</key>
            <integer>\(deviceID)</integer>
            <key>PortNumber</key>
            <integer>\(swappedPort)</integer>
        </dict>
        </plist>
        """
        guard sendMuxPlist(fd: fd, tag: 2, xml: xml),
              let reply = recvMuxPlist(fd: fd),
              let number = reply["Number"] as? Int,
              number == 0
        else {
            close(fd)
            return nil
        }
        return fd
    }

    private static func queryFirstDeviceID(socketPath: String) -> Int? {
        guard case let .success(fd) = VPhoneUnixSocket.connect(to: socketPath) else { return nil }
        defer { close(fd) }

        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>MessageType</key>
            <string>ListDevices</string>
        </dict>
        </plist>
        """
        guard sendMuxPlist(fd: fd, tag: 1, xml: xml),
              let reply = recvMuxPlist(fd: fd),
              let list = reply["DeviceList"] as? [[String: Any]],
              let first = list.first
        else {
            return nil
        }
        if let id = first["DeviceID"] as? Int {
            return id
        }
        if let props = first["Properties"] as? [String: Any], let id = props["DeviceID"] as? Int {
            return id
        }
        return nil
    }

    private static func sendMuxPlist(fd: Int32, tag: UInt32, xml: String) -> Bool {
        let payload = Array(xml.utf8)
        let totalLen = UInt32(16 + payload.count)
        var packet = [UInt8]()
        packet.reserveCapacity(Int(totalLen))
        func appendLE(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { packet.append(contentsOf: $0) }
        }
        appendLE(totalLen)
        appendLE(1) // USBMUX_VERSION_PLIST
        appendLE(8) // USBMUX_MSG_PLIST
        appendLE(tag)
        packet.append(contentsOf: payload)
        return writeAll(fd: fd, bytes: packet, count: packet.count)
    }

    private static func recvMuxPlist(fd: Int32) -> [String: Any]? {
        var hdr = [UInt8](repeating: 0, count: 16)
        guard readAll(fd: fd, bytes: &hdr, count: 16) else { return nil }
        let totalLen: UInt32 = hdr.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }.littleEndian
        guard totalLen >= 16, totalLen <= 1_048_576 else { return nil }
        let bodyLen = Int(totalLen - 16)
        var body = [UInt8](repeating: 0, count: bodyLen)
        guard readAll(fd: fd, bytes: &body, count: bodyLen) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: Data(body), format: nil)) as? [String: Any]
    }

    private static func readAll(fd: Int32, bytes: inout [UInt8], count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let r = bytes.withUnsafeMutableBytes { raw in
                recv(fd, raw.baseAddress!.advanced(by: offset), count - offset, 0)
            }
            if r < 0 {
                if errno == EINTR { continue }
                return false
            }
            if r == 0 { return false }
            offset += r
        }
        return true
    }

    private static func writeAll(fd: Int32, bytes: [UInt8], count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let w = bytes.withUnsafeBytes { raw in
                send(fd, raw.baseAddress!.advanced(by: offset), count - offset, 0)
            }
            if w < 0 {
                if errno == EINTR { continue }
                return false
            }
            if w == 0 { return false }
            offset += w
        }
        return true
    }
}
