import Foundation

/// One HCI packet in H4 form: the first byte is the packet indicator.
public struct VPhoneH4Packet: Sendable, Equatable {
    public enum Kind: UInt8, Sendable {
        case command = 0x01
        case acl = 0x02
        case sco = 0x03
        case event = 0x04
    }

    public let bytes: Data

    public init(_ bytes: Data) {
        precondition(!bytes.isEmpty, "An H4 packet carries at least its indicator")
        self.bytes = bytes
    }

    public var kind: Kind? {
        bytes.first.flatMap(Kind.init(rawValue:))
    }

    /// The public controller address, in device-tree order. Only a successful
    /// Read BD_ADDR Command Complete carries it, least significant octet first.
    public var controllerAddress: Data? {
        guard bytes.count == 13 else { return nil }
        let b = Array(bytes)
        guard b[0...2] == [0x04, 0x0e, 10], b[4...6] == [0x09, 0x10, 0],
              !b[7...].allSatisfy({ $0 == 0 }), !b[7...].allSatisfy({ $0 == 0xff })
        else { return nil }
        return Data(b[7...].reversed())
    }
}
