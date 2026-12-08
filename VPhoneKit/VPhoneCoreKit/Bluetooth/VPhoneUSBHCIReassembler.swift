import Foundation

/// Rebuilds H4 packets from the transfers of one USB HCI endpoint. USB transfers carry no H4
/// indicator; a packet may span transfers and a transfer may hold several packets. Bytes of an
/// incomplete packet stay buffered until the next `append`.
public struct VPhoneUSBHCIReassembler: Sendable {
    public enum Kind: Sendable {
        /// Interrupt IN: a 2-byte header (code, length); output indicator 0x04.
        case event
        /// Bulk IN: a 4-byte header (handle, little-endian length); output indicator 0x02.
        case acl
    }

    private let kind: Kind
    private var buffer: [UInt8] = []

    public init(kind: Kind) {
        self.kind = kind
    }

    public mutating func append(_ data: Data) -> [VPhoneH4Packet] {
        buffer.append(contentsOf: data)
        var packets: [VPhoneH4Packet] = []
        var offset = 0
        while let total = packetLength(at: offset), buffer.count - offset >= total {
            packets.append(VPhoneH4Packet(Data([indicator]) + Data(buffer[offset ..< offset + total])))
            offset += total
        }
        buffer.removeSubrange(0 ..< offset)
        return packets
    }

    /// Drops a partial packet, for a new guest stream.
    public mutating func reset() {
        buffer.removeAll()
    }

    // MARK: - Framing

    private var indicator: UInt8 {
        switch kind {
        case .event: 0x04
        case .acl: 0x02
        }
    }

    /// The whole packet's length when its header at `offset` is complete.
    private func packetLength(at offset: Int) -> Int? {
        let available = buffer.count - offset
        switch kind {
        case .event:
            guard available >= 2 else { return nil }
            return 2 + Int(buffer[offset + 1])
        case .acl:
            guard available >= 4 else { return nil }
            return 4 + Int(UInt16(buffer[offset + 2]) | UInt16(buffer[offset + 3]) << 8)
        }
    }
}
