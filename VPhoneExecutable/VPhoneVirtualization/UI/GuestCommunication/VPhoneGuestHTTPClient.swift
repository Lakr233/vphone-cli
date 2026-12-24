import Darwin
import Foundation
import os
import VPhoneCoreKit

final class VPhoneHTTPConnectionPool: @unchecked Sendable {
    private struct IdleEntry {
        let connection: VPhoneGuestSocketConnection
        let checkedInAt: ContinuousClock.Instant
    }

    private struct State {
        var generation: UInt64 = 0
        var idle: [IdleEntry] = []
    }

    private static let maxIdleConnections = 4
    private static let maxIdleAge: Duration = .seconds(25)
    private let state = OSAllocatedUnfairLock(initialState: State())

    var currentGeneration: UInt64 {
        state.withLock { $0.generation }
    }

    func checkout() -> (VPhoneGuestSocketConnection, UInt64)? {
        let now = ContinuousClock.now
        while true {
            let (candidate, expired): ((VPhoneGuestSocketConnection, UInt64)?, [VPhoneGuestSocketConnection]) =
                state.withLock { state in
                    var stale: [VPhoneGuestSocketConnection] = []
                    while let first = state.idle.first, first.checkedInAt.duration(to: now) >= Self.maxIdleAge {
                        stale.append(state.idle.removeFirst().connection)
                    }
                    guard let entry = state.idle.popLast() else {
                        return (nil, stale)
                    }
                    return ((entry.connection, state.generation), stale)
                }
            for stale in expired {
                stale.close()
            }
            guard let (connection, generation) = candidate else {
                return nil
            }
            if Self.isReusableIdleSocket(connection.fileDescriptor) {
                return (connection, generation)
            }
            connection.close()
        }
    }

    func checkin(_ connection: VPhoneGuestSocketConnection, generation: UInt64) {
        let now = ContinuousClock.now
        let rejected: VPhoneGuestSocketConnection? = state.withLock { state in
            guard state.generation == generation, connection.fileDescriptor >= 0 else {
                return connection
            }
            if state.idle.count >= Self.maxIdleConnections {
                let evicted = state.idle.removeFirst().connection
                state.idle.append(IdleEntry(connection: connection, checkedInAt: now))
                return evicted
            }
            state.idle.append(IdleEntry(connection: connection, checkedInAt: now))
            return nil
        }
        rejected?.close()
    }

    func reset() {
        let drained: [VPhoneGuestSocketConnection] = state.withLock { state in
            state.generation &+= 1
            let connections = state.idle.map(\.connection)
            state.idle.removeAll()
            return connections
        }
        for connection in drained {
            connection.close()
        }
    }

    /// An idle HTTP/1.1 client socket must have no pending readable bytes,
    /// EOF, hangup or error before sending the next request.
    private static func isReusableIdleSocket(_ fd: Int32) -> Bool {
        guard fd >= 0 else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let rc = Darwin.poll(&pfd, 1, 0)
        return rc == 0 && pfd.revents == 0
    }
}

struct VPhoneHTTPResponse: Sendable {
    let status: Int
    let body: Data
    /// The bytes written to the transaction's `download` handle instead of `body`.
    var streamedLength: Int64 = 0
}

// MARK: - Limits

/// How much one guest response may send and how long the whole exchange may
/// take. SO_RCVTIMEO bounds each read; the deadline bounds a guest that
/// drips bytes so that queued input behind the request is not held forever.
struct VPhoneHTTPLimits: Sendable {
    let maxBodyLength: Int
    let deadline: Duration

    /// JSON, RPC and clipboard responses. A guest operation may run up to the
    /// 120 s read timeout before it answers, so the deadline sits above it.
    static let rpc = VPhoneHTTPLimits(maxBodyLength: 64 * 1024 * 1024, deadline: .seconds(180))
    /// The search for vphoned. While the guest replaces it, a request can go unanswered without an
    /// error, and the next one finds the new vphoned.
    static let probe = VPhoneHTTPLimits(maxBodyLength: 1024 * 1024, deadline: .seconds(10))
    /// `agent.apply_update`: vphoned ends half a second after its reply, which can be lost with it.
    static let agentUpdate = VPhoneHTTPLimits(maxBodyLength: 1024 * 1024, deadline: .seconds(20))
    static let homePodDisplay = VPhoneHTTPLimits(maxBodyLength: 64 * 1024, deadline: .seconds(1))
    /// File downloads: the response body is the file.
    static let download = VPhoneHTTPLimits(maxBodyLength: 2_147_483_647, deadline: .seconds(30 * 60))
    /// Uploads: the request body is large, the response is a small JSON reply.
    static let upload = VPhoneHTTPLimits(maxBodyLength: 64 * 1024 * 1024, deadline: .seconds(30 * 60))
    /// `push` and `pull` on vphone.sock: the file streams between the guest
    /// and a host file, so only an error reply is held in memory. The
    /// deadline allows a few GiB over a slow guest; a stall still ends at the
    /// per-read timeout.
    static let fileTransfer = VPhoneHTTPLimits(maxBodyLength: 64 * 1024 * 1024, deadline: .seconds(2 * 60 * 60))
}

// MARK: - Transaction

final class VPhoneHTTPTransaction: @unchecked Sendable {
    struct StaleConnectionError: Error {}

    let connection: VPhoneGuestSocketConnection
    let method: String
    let path: String
    let body: Data
    let contentType: String
    let limits: VPhoneHTTPLimits
    /// A file sent as the request body in place of `body`.
    let upload: URL?
    /// Where a 200 response body goes in place of memory.
    let download: FileHandle?
    let keepAlive: Bool
    let isReusedConnection: Bool
    private(set) var canReuseConnection = false
    private let deadline: ContinuousClock.Instant

    /// Per-read and per-write socket timeout.
    private static let socketTimeout: Duration = .seconds(120)

    init(
        connection: VPhoneGuestSocketConnection,
        method: String,
        path: String,
        body: Data,
        contentType: String,
        limits: VPhoneHTTPLimits,
        upload: URL? = nil,
        download: FileHandle? = nil,
        keepAlive: Bool = false,
        isReusedConnection: Bool = false,
    ) {
        self.connection = connection
        self.upload = upload
        self.download = download
        self.method = method
        self.path = path
        self.body = body
        self.contentType = contentType
        self.limits = limits
        self.keepAlive = keepAlive
        self.isReusedConnection = isReusedConnection
        deadline = ContinuousClock.now + limits.deadline
    }

    func run() throws -> VPhoneHTTPResponse {
        let fd = connection.fileDescriptor
        guard fd >= 0, fcntl(fd, F_SETNOSIGPIPE, 1) != -1 else {
            if isReusedConnection { throw StaleConnectionError() }
            throw VPhoneGuestControl.ControlError.notConnected
        }
        var timeout = Self.socketTimeval(min(limits.deadline, Self.socketTimeout))
        guard
            setsockopt(
                fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                socklen_t(MemoryLayout<timeval>.size),
            ) == 0,
            setsockopt(
                fd, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                socklen_t(MemoryLayout<timeval>.size),
            ) == 0
        else {
            if isReusedConnection { throw StaleConnectionError() }
            throw VPhoneGuestControl.ControlError.notConnected
        }
        lastRcvTimeout = timeout
        let source = try upload.map { try FileHandle(forReadingFrom: $0) }
        defer { try? source?.close() }
        let bodyLength: Int64 = if let source { Int64(try source.seekToEnd()) } else { Int64(body.count) }
        try source?.seek(toOffset: 0)
        let connectionHeader = keepAlive ? "keep-alive" : "close"
        let headers =
            "\(method) \(path) HTTP/1.1\r\nHost: vphoned\r\nConnection: \(connectionHeader)\r\nContent-Type: \(contentType)\r\nContent-Length: \(bodyLength)\r\n\r\n"
        do {
            if let source {
                try write(fd, data: Data(headers.utf8))
                var sent: Int64 = 0
                while sent < bodyLength {
                    guard let chunk = try source.read(upToCount: Int(min(1 << 20, bodyLength - sent))), !chunk.isEmpty
                    else { throw VPhoneGuestControl.ControlError.protocolError("the file shrank while it was sent") }
                    try write(fd, data: chunk)
                    sent += Int64(chunk.count)
                }
            } else if body.isEmpty {
                try write(fd, data: Data(headers.utf8))
            } else if body.count <= 32 * 1024 {
                var combined = Data(headers.utf8)
                combined.append(body)
                try write(fd, data: combined)
            } else {
                try write(fd, data: Data(headers.utf8))
                try write(fd, data: body)
            }
        } catch VPhoneGuestControl.ControlError.notConnected where isReusedConnection {
            throw StaleConnectionError()
        }

        var received = Data()
        let marker = Data("\r\n\r\n".utf8)
        while received.range(of: marker) == nil {
            guard received.count < 64 * 1024 else {
                throw VPhoneGuestControl.ControlError.protocolError("HTTP headers too large")
            }
            do {
                try readMore(fd, into: &received)
            } catch VPhoneGuestControl.ControlError.notConnected where isReusedConnection && received.isEmpty {
                throw StaleConnectionError()
            }
        }
        let boundary = received.range(of: marker)!
        let header = String(decoding: received[..<boundary.lowerBound], as: UTF8.self)
        let lines = header.components(separatedBy: "\r\n")
        guard let first = lines.first, let status = Int(first.split(separator: " ").dropFirst().first ?? "") else {
            throw VPhoneGuestControl.ControlError.protocolError("invalid HTTP status")
        }
        let headerLines = lines.dropFirst()
        let length = try Self.contentLength(headerLines)
        let serverAllowsKeepAlive = first.uppercased().hasPrefix("HTTP/1.1 ")
            && Self.responseAllowsKeepAlive(headerLines)
        if let download, status == 200 {
            var payload = Data(received[boundary.upperBound...])
            var written: Int64 = 0
            while true {
                let part = payload.prefix(Int(min(Int64(payload.count), Int64(length) - written)))
                try download.write(contentsOf: part)
                written += Int64(part.count)
                guard written < Int64(length) else { break }
                payload.removeAll(keepingCapacity: true)
                try readMore(fd, into: &payload)
            }
            return VPhoneHTTPResponse(status: status, body: Data(), streamedLength: written)
        }
        guard length <= limits.maxBodyLength else {
            throw VPhoneGuestControl.ControlError.protocolError("HTTP body of \(length) bytes exceeds the \(limits.maxBodyLength)-byte limit")
        }
        var payload = Data(received[boundary.upperBound...])
        while payload.count < length {
            try readMore(fd, into: &payload)
        }
        guard payload.count == length else {
            throw VPhoneGuestControl.ControlError.protocolError("HTTP body length mismatch")
        }
        canReuseConnection = keepAlive && serverAllowsKeepAlive
        return VPhoneHTTPResponse(status: status, body: payload)
    }

    private static func responseAllowsKeepAlive(_ lines: ArraySlice<String>) -> Bool {
        for line in lines {
            guard let colon = line.firstIndex(of: ":"),
                  line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "connection"
            else { continue }
            let tokens = line[line.index(after: colon)...]
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            if tokens.contains("close") {
                return false
            }
        }
        return true
    }

    /// The single Content-Length of a response. A missing, malformed, negative
    /// or repeated-but-different value is a protocol error.
    private static func contentLength(_ lines: ArraySlice<String>) throws -> Int {
        var length: Int?
        for line in lines {
            guard let colon = line.firstIndex(of: ":"),
                  line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "content-length"
            else { continue }
            let text = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty, text.allSatisfy({ $0 >= "0" && $0 <= "9" }), let value = Int(text), value >= 0 else {
                throw VPhoneGuestControl.ControlError.protocolError("invalid HTTP content length")
            }
            if let length, length != value {
                throw VPhoneGuestControl.ControlError.protocolError("conflicting HTTP content lengths")
            }
            length = value
        }
        guard let length else {
            throw VPhoneGuestControl.ControlError.protocolError("missing HTTP content length")
        }
        return length
    }

    private func write(_ fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                guard ContinuousClock.now < deadline else {
                    throw VPhoneGuestControl.ControlError.protocolError("HTTP request timed out")
                }
                let sent = Darwin.write(fd, base + offset, bytes.count - offset)
                if sent < 0, errno == EINTR {
                    continue
                }
                if sent <= 0 {
                    throw VPhoneGuestControl.ControlError.notConnected
                }
                offset += sent
            }
        }
    }

    private var lastRcvTimeout: timeval?

    private func readMore(_ fd: Int32, into data: inout Data) throws {
        // Each read waits at most until the overall deadline.
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else {
            throw VPhoneGuestControl.ControlError.protocolError("HTTP response timed out")
        }
        var timeout = Self.socketTimeval(min(remaining, Self.socketTimeout))
        if lastRcvTimeout?.tv_sec != timeout.tv_sec || lastRcvTimeout?.tv_usec != timeout.tv_usec {
            guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
                throw VPhoneGuestControl.ControlError.notConnected
            }
            lastRcvTimeout = timeout
        }
        var bytes = [UInt8](repeating: 0, count: 32 * 1024)
        var count = 0
        repeat {
            count = Darwin.read(fd, &bytes, bytes.count)
        } while count < 0 && errno == EINTR
        if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
            throw VPhoneGuestControl.ControlError.protocolError("HTTP response timed out")
        }
        guard count > 0 else {
            throw VPhoneGuestControl.ControlError.notConnected
        }
        data.append(contentsOf: bytes[..<count])
    }

    private static func socketTimeval(_ duration: Duration) -> timeval {
        let (seconds, attoseconds) = duration.components
        // A zero timeval means "wait forever", so round up to at least 1 µs.
        let microseconds = max(Int32(attoseconds / 1_000_000_000_000), seconds == 0 ? 1 : 0)
        return timeval(tv_sec: Int(seconds), tv_usec: microseconds)
    }
}

