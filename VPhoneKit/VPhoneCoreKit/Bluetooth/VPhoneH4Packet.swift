import Foundation

/// One HCI packet in H4 form: the first byte is the packet indicator.
public struct VPhoneH4Packet: Sendable, Equatable {
    public enum Kind: UInt8, Sendable {
        case command = 0x01
        case acl = 0x02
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
}
