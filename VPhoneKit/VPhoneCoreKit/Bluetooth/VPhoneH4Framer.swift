import Foundation

/// Splits one direction of an H4 byte stream into packets. Bytes of an
/// incomplete packet stay buffered until the next `append`.
public struct VPhoneH4Framer: Sendable {
    public enum Failure: Error, Equatable {
        case unknownIndicator(UInt8)
    }

    public enum Direction: Sendable {
        case fromGuest, fromController
    }

    private let direction: Direction
    private var buffer: [UInt8] = []

    public init(direction: Direction = .fromGuest) {
        self.direction = direction
    }

    /// Bytes held for an incomplete packet.
    var bufferedByteCount: Int {
        buffer.count
    }

    public mutating func append(_ data: Data) throws -> [VPhoneH4Packet] {
        buffer.append(contentsOf: data)
        var packets: [VPhoneH4Packet] = []
        var offset = 0
        defer { buffer.removeSubrange(0 ..< offset) }
        while offset < buffer.count {
            let indicator = buffer[offset]
            let header: Int
            switch indicator {
            case 0x01 where direction == .fromGuest: header = 4
            case 0x04 where direction == .fromController: header = 3
            case 0x02: header = 5
            case 0x03: header = 4
            default: throw Failure.unknownIndicator(indicator)
            }
            guard buffer.count - offset >= header else { break }
            let payload = indicator == 0x02
                ? Int(buffer[offset + 3]) | Int(buffer[offset + 4]) << 8
                : Int(buffer[offset + header - 1])
            let total = header + payload
            guard buffer.count - offset >= total else { break }
            packets.append(VPhoneH4Packet(Data(buffer[offset ..< offset + total])))
            offset += total
        }
        return packets
    }
}
