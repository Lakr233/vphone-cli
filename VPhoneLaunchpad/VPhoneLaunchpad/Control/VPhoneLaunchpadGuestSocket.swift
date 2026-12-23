import Foundation

/// One request to a running machine's control socket, `vphone.sock`
/// (newline-delimited JSON served by `vphone-hv`).
nonisolated enum VPhoneLaunchpadGuestSocket {
    /// Sends a request to `<machine>/vphone.sock`.
    static func send(_ object: [String: Any], in bundleURL: URL, timeout: Int = 120) async throws -> Any {
        let controlPath = bundleURL.appendingPathComponent("vphone.sock").path
        return try await send(object, socketPath: controlPath, timeout: timeout)
    }

    /// `timeout` is how long to wait for the reply, in seconds. vphone-hv
    /// waits on vphoned for up to its own limit, and an rpc such as a package
    /// install can take a while, so the default is long.
    static func send(_ object: [String: Any], socketPath: String, timeout: Int = 120) async throws -> Any {
        let line = try JSONSerialization.data(withJSONObject: object) + Data([0x0A])
        let response = try await Task.detached { try exchange(line, socketPath: socketPath, timeout: timeout) }.value
        guard let json = try? JSONSerialization.jsonObject(with: response) else {
            throw VPhoneLaunchpadError(String(localized: "The machine sent a reply that could not be read. Try again."), detail: String(decoding: response.prefix(512), as: UTF8.self))
        }
        if let dictionary = json as? [String: Any], dictionary["ok"] as? Bool == false {
            // Newer bundles add vphoned's whole error object to a refused
            // rpc; its last line is that object as JSON, for scripts.
            let guestError = (dictionary["guest_error"] as? [String: Any]).flatMap {
                try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes])
            }
            let detail = [dictionary["error"] as? String, guestError.map { String(decoding: $0, as: UTF8.self) }]
                .compactMap(\.self).joined(separator: "\n")
            throw VPhoneLaunchpadError(String(localized: "The machine refused the request. Try again."), detail: detail.isEmpty ? nil : detail)
        }
        return json
    }

    private static func exchange(_ line: Data, socketPath: String, timeout seconds: Int) throws -> Data {
        guard FileManager.default.fileExists(atPath: socketPath) else {
            throw notResponding("\(socketPath): \(String(cString: strerror(ENOENT)))")
        }
        var address = sockaddr_un()
        guard VPhoneLaunchpadControl.address(socketPath, into: &address) else {
            throw VPhoneLaunchpadError(String(localized: "The vphone.sock path is too long."))
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw VPhoneLaunchpadError(String(localized: "Unable to open a socket."))
        }
        defer { close(fd) }
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            throw notResponding(String(cString: strerror(errno)))
        }
        guard VPhoneLaunchpadControl.write(line, to: fd) else {
            throw VPhoneLaunchpadError(String(localized: "Unable to send the request to the machine."))
        }
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR {
                continue
            }
            guard count > 0 else {
                break
            }
            response.append(contentsOf: buffer[0 ..< count])
        }
        guard !response.isEmpty else {
            throw VPhoneLaunchpadError(String(localized: "The machine closed the connection without answering."))
        }
        return response
    }

    private static func notResponding(_ reason: String) -> VPhoneLaunchpadError {
        VPhoneLaunchpadError(String(localized: "The machine is not responding. Make sure it is running, then try again."), detail: reason)
    }
}
