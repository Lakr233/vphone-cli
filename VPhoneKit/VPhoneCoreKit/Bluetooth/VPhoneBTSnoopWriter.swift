import Foundation

/// Writes a BTSnoop version 1 file with datalink 1002 (HCI UART/H4). Records
/// include the H4 indicator. All integers are big-endian.
public final class VPhoneBTSnoopWriter {
    public enum Direction: Sendable {
        /// Guest to controller.
        case sent
        /// Controller to guest.
        case received
    }

    public struct WriteFailure: Error, CustomStringConvertible {
        let code: Int32
        public var description: String {
            String(cString: strerror(code))
        }
    }

    /// Microseconds from 0000-01-01 to the Unix epoch.
    private static let epochOffset: UInt64 = 0x00dc_ddb3_0f2f_8000

    private var descriptor: Int32
    private let now: @Sendable () -> Date

    /// Removes any file at `url`, creates a new one only the owner can read
    /// and write, and writes the header. Creating it afresh, never following a
    /// link, keeps an earlier reader or a planted link from seeing the records.
    public init(url: URL, now: @escaping @Sendable () -> Date = { Date() }) throws {
        if unlink(url.path) != 0, errno != ENOENT { throw WriteFailure(code: errno) }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw WriteFailure(code: errno) }
        descriptor = fd
        self.now = now
        var header = Data("btsnoop\0".utf8)
        header.append(Self.bigEndian(UInt32(1)))
        header.append(Self.bigEndian(UInt32(1002)))
        do {
            try write(header)
        } catch {
            close()
            throw error
        }
    }

    deinit {
        close()
    }

    public func record(_ packet: VPhoneH4Packet, direction: Direction) throws {
        guard descriptor >= 0 else { throw WriteFailure(code: EBADF) }
        let count = UInt32(packet.bytes.count)
        var flags: UInt32 = direction == .received ? 1 : 0
        if packet.kind == .command || packet.kind == .event { flags |= 2 }
        let microseconds = UInt64((now().timeIntervalSince1970 * 1_000_000).rounded()) &+ Self.epochOffset
        var record = Data()
        record.append(Self.bigEndian(count))
        record.append(Self.bigEndian(count))
        record.append(Self.bigEndian(flags))
        record.append(Self.bigEndian(UInt32(0)))
        record.append(Self.bigEndian(microseconds))
        record.append(packet.bytes)
        try write(record)
    }

    public func close() {
        guard descriptor >= 0 else { return }
        Darwin.close(descriptor)
        descriptor = -1
    }

    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(descriptor, raw.baseAddress! + sent, raw.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw WriteFailure(code: errno)
                }
                sent += n
            }
        }
    }

    private static func bigEndian<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
