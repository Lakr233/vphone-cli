import Foundation

/// Reply bytes a non-blocking socket has not yet accepted.
public struct VPhoneHCIWriteBuffer: Sendable {
    public static let limit = 65_536

    public private(set) var pending = Data()

    /// Sets `SO_NOSIGPIPE` on the descriptor, so a write to a closed peer
    /// returns `EPIPE` instead of raising `SIGPIPE`.
    public init(fileDescriptor: Int32) {
        var on: Int32 = 1
        setsockopt(fileDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    public var exceedsLimit: Bool {
        pending.count > Self.limit
    }

    public mutating func append(_ data: Data) {
        pending.append(data)
    }

    public mutating func consume(_ count: Int) {
        pending = Data(pending.dropFirst(count))
    }

    /// Writes `pending` to the descriptor, retrying only `EINTR`. Returns 0
    /// when drained, else `EAGAIN` or the errno (for example `EPIPE`).
    public mutating func flush(to fd: Int32) -> Int32 {
        while !pending.isEmpty {
            let written = pending.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if written < 0 {
                if errno == EINTR { continue }
                return errno
            }
            consume(written)
        }
        return 0
    }
}
