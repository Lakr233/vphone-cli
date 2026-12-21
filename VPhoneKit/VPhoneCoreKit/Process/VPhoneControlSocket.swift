import Darwin
import Foundation

/// Requests to a running VM's control socket, `vphone.sock`. `vm create` pings
/// through it instead of parsing the VM process's buffered stdout, and
/// `vm network` drives the NIC through it.
public enum VPhoneControlSocket {
    public static func ping(socketPath: String) -> Bool {
        ping(socketPath: socketPath, within: nil)
    }

    /// Connect, send and receive one complete reply in at most two seconds,
    /// shortened to the remaining wait budget when one is supplied.
    public static func ping(socketPath: String, within remaining: TimeInterval?) -> Bool {
        let seconds = min(remaining ?? 2, 2)
        guard seconds > 0 else { return false }
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        return ping(socketPath: socketPath, until: deadline)
    }

    private static func ping(socketPath: String, until deadline: ContinuousClock.Instant) -> Bool {
        let reply = send(["t": "ping", "screen": false], socketPath: socketPath,
                         timeout: 2, maximumReply: 1 << 20, deadline: deadline)
        return ContinuousClock.now < deadline && reply?["ok"] as? Bool == true
    }

    /// One request, one reply line. Nil when the socket is not there or the
    /// reply is not JSON. `timeout` bounds each read; `maximumReply` the
    /// reply (an `apps.list` or `processes.list` runs to a few hundred KB).
    public static func send(
        _ request: [String: Any],
        socketPath: String,
        timeout seconds: Int = 2,
        maximumReply: Int = 1 << 20,
    ) -> [String: Any]? {
        send(request, socketPath: socketPath, timeout: seconds, maximumReply: maximumReply, deadline: nil)
    }

    private static func send(
        _ request: [String: Any],
        socketPath: String,
        timeout seconds: Int,
        maximumReply: Int,
        deadline: ContinuousClock.Instant?,
    ) -> [String: Any]? {
        guard case let .success(fd) = VPhoneUnixSocket.connect(to: socketPath, deadline: deadline) else { return nil }
        defer { close(fd) }

        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) {
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
        }
        var noSigPipe: Int32 = 1
        _ = withUnsafePointer(to: &noSigPipe) {
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, $0, socklen_t(MemoryLayout<Int32>.size))
        }
        guard var request = try? JSONSerialization.data(withJSONObject: request) else { return nil }
        request.append(0x0A)
        if let deadline, !VPhoneUnixSocket.wait(for: fd, events: Int16(POLLOUT), until: deadline) { return nil }
        let written = request.withUnsafeBytes { bytes in
            Darwin.write(fd, bytes.baseAddress, bytes.count)
        }
        guard written == request.count else { return nil }

        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while reply.count < maximumReply {
            if let deadline, !VPhoneUnixSocket.wait(for: fd, events: Int16(POLLIN), until: deadline) { return nil }
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(fd, bytes.baseAddress, bytes.count)
            }
            guard count > 0 else { return nil }
            reply.append(contentsOf: buffer.prefix(count))
            if let newline = reply.firstIndex(of: 0x0A),
               let json = try? JSONSerialization.jsonObject(with: Data(reply[..<newline])) as? [String: Any]
            {
                return json
            }
        }
        return nil
    }
}

public extension VPhoneControlSocket {
    /// Probe `vphone.sock` (served by `vphone-hv`) first,
    /// falling back to `vphone-vsock.sock` only for legacy standalone runs.
    /// Both probes share the remaining launch budget, including fragmented reads.
    static func pingAny(in bundleURL: URL, within remaining: TimeInterval? = nil) -> Bool {
        let seconds = min(remaining ?? 2, 2)
        guard seconds > 0 else { return false }
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        let control = bundleURL.appendingPathComponent("vphone.sock").path
        if ping(socketPath: control, until: deadline) {
            return true
        }
        guard ContinuousClock.now < deadline else { return false }
        let vsock = bundleURL.appendingPathComponent(VPhoneHypervisorBootPlanner.vsockSocketFileName).path
        return pingVsock(socketPath: vsock, timeout: 2, deadline: deadline)
    }

    /// Probe `vphoned` directly over `vphone-hv`'s VirtIO-vsock Unix bridge (`GET /v1/health`).
    static func pingVsock(socketPath: String, timeout seconds: Int = 2) -> Bool {
        guard seconds > 0 else { return false }
        return pingVsock(socketPath: socketPath, timeout: seconds, deadline: .now.advanced(by: .seconds(seconds)))
    }

    private static func pingVsock(socketPath: String, timeout seconds: Int, deadline: ContinuousClock.Instant) -> Bool {
        let request = "GET /v1/health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
        guard let response = httpExchange(
            Data(request.utf8),
            socketPath: socketPath,
            timeout: seconds,
            maximumReply: 1 << 20,
            deadline: deadline,
        ), response.status == 200, ContinuousClock.now < deadline else {
            return false
        }
        if let json = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
           let status = json["status"] as? String
        {
            return status == "ok"
        }
        return true
    }

    /// One vphoned RPC through `vphone.sock` (served by `vphone-hv`), falling
    /// back to `vphone-vsock.sock` only for legacy runs.
    static func rpcAny(_ method: String, params: [String: Any], in bundleURL: URL, timeout: Int) throws -> [String: Any] {
        let control = bundleURL.appendingPathComponent("vphone.sock").path
        if case let .success(fd) = VPhoneUnixSocket.connect(to: control) {
            close(fd)
            return try rpc(method, params: params, socketPath: control, timeout: timeout)
        }
        let vsock = bundleURL.appendingPathComponent(VPhoneHypervisorBootPlanner.vsockSocketFileName).path
        if FileManager.default.fileExists(atPath: vsock) {
            return try rpcVsock(method, params: params, socketPath: vsock, timeout: timeout)
        }
        return try rpc(method, params: params, socketPath: control, timeout: timeout)
    }

    /// One vphoned RPC directly over `vphone-hv`'s VirtIO-vsock Unix bridge (`POST /v1/rpc`).
    static func rpcVsock(_ method: String, params: [String: Any], socketPath: String, timeout: Int) throws -> [String: Any] {
        let payload = try JSONSerialization.data(withJSONObject: ["method": method, "params": params])
        let header = "POST /v1/rpc HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        var raw = Data(header.utf8)
        raw.append(payload)
        guard let response = httpExchange(raw, socketPath: socketPath, timeout: timeout, maximumReply: 64 << 20) else {
            throw VPhoneGuestCallError(kind: .transport, message: "no answer from \(VPhoneHypervisorBootPlanner.vsockSocketFileName)")
        }
        guard let json = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any] else {
            throw VPhoneGuestCallError(kind: .notConnected, message: "HTTP \(response.status) from vphoned")
        }
        if response.status >= 200, response.status < 300, let result = json["result"] as? [String: Any] {
            return result
        }
        if let detail = json["error"] as? [String: Any] {
            let message = detail["message"] as? String ?? "refused"
            throw VPhoneGuestCallError(kind: .refused, message: message, detail: detail)
        }
        throw VPhoneGuestCallError(kind: .notConnected, message: "HTTP \(response.status) from vphoned")
    }

    /// Send an HTTP/1.1 request with `Connection: close` over a Unix socket and
    /// return the parsed status code and response body.
    private static func httpExchange(
        _ request: Data,
        socketPath: String,
        timeout seconds: Int,
        maximumReply: Int,
        deadline: ContinuousClock.Instant? = nil,
    ) -> (status: Int, body: Data)? {
        guard case let .success(fd) = VPhoneUnixSocket.connect(to: socketPath, deadline: deadline) else { return nil }
        defer { close(fd) }

        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) {
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
        }
        _ = withUnsafePointer(to: &timeout) {
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
        }
        var noSigPipe: Int32 = 1
        _ = withUnsafePointer(to: &noSigPipe) {
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, $0, socklen_t(MemoryLayout<Int32>.size))
        }

        var sent = 0
        while sent < request.count {
            if let deadline, !VPhoneUnixSocket.wait(for: fd, events: Int16(POLLOUT), until: deadline) { return nil }
            let written = request.withUnsafeBytes { bytes in
                Darwin.write(fd, bytes.baseAddress!.advanced(by: sent), request.count - sent)
            }
            guard written > 0 else { return nil }
            sent += written
        }

        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        var expectedTotal: Int?
        while reply.count < maximumReply {
            if let deadline, !VPhoneUnixSocket.wait(for: fd, events: Int16(POLLIN), until: deadline) { return nil }
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(fd, bytes.baseAddress, bytes.count)
            }
            if count < 0 {
                return nil
            }
            if count == 0 {
                break
            }
            reply.append(contentsOf: buffer.prefix(count))
            if expectedTotal == nil, let headerEnd = reply.range(of: separator) {
                let headerText = String(decoding: reply[..<headerEnd.lowerBound], as: UTF8.self)
                for line in headerText.split(separator: "\r\n").dropFirst() {
                    if line.lowercased().hasPrefix("content-length:") {
                        let rawLen = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                        guard let contentLength = Int(rawLen), contentLength >= 0,
                              contentLength <= maximumReply - headerEnd.upperBound else { return nil }
                        expectedTotal = headerEnd.upperBound + contentLength
                        break
                    }
                }
            }
            if let expectedTotal, reply.count >= expectedTotal {
                break
            }
        }
        if let expectedTotal, reply.count < expectedTotal { return nil }
        guard let headerEnd = reply.range(of: separator) else { return nil }
        let headerText = String(decoding: reply[..<headerEnd.lowerBound], as: UTF8.self)
        guard let statusLine = headerText.split(separator: "\r\n", maxSplits: 1).first else { return nil }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let status = Int(parts[1]) else { return nil }
        let body = Data(reply[headerEnd.upperBound...])
        return (status, body)
    }

    /// One vphoned RPC through the VM process. A refusal from vphoned carries
    /// its error object as `detail`; anything else is a transport failure.
    static func rpc(_ method: String, params: [String: Any], socketPath: String, timeout: Int) throws -> [String: Any] {
        let request: [String: Any] = ["t": "rpc", "method": method, "params": params, "screen": false]
        guard let reply = send(request, socketPath: socketPath, timeout: timeout, maximumReply: 64 << 20) else {
            throw VPhoneGuestCallError(kind: .transport, message: "no answer from vphone.sock")
        }
        if reply["ok"] as? Bool == true {
            return reply["result"] as? [String: Any] ?? [:]
        }
        let message = reply["error"] as? String ?? "refused"
        if let detail = reply["guest_error"] as? [String: Any] {
            throw VPhoneGuestCallError(kind: .refused, message: message, detail: detail)
        }
        // The VM answered for the guest: not connected yet, or the request
        // to vphoned failed on the way.
        throw VPhoneGuestCallError(kind: .notConnected, message: message)
    }
}
