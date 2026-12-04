import Foundation
import Testing
@testable import VPhoneCoreKit

struct VPhoneUSBHCIReassemblerTests {
    private let event: [UInt8] = [0x0e, 0x04, 0x01, 0x03, 0x0c, 0x00]

    @Test func `an event split over two appends is one packet`() {
        var reassembler = VPhoneUSBHCIReassembler(kind: .event)
        #expect(reassembler.append(Data(event[0 ..< 3])).isEmpty)
        #expect(reassembler.append(Data(event[3...])) == [VPhoneH4Packet(Data([0x04] + event))])
    }

    @Test func `two events in one append are two packets`() {
        var reassembler = VPhoneUSBHCIReassembler(kind: .event)
        let second: [UInt8] = [0x13, 0x01, 0x07]
        #expect(reassembler.append(Data(event + second))
            == [VPhoneH4Packet(Data([0x04] + event)), VPhoneH4Packet(Data([0x04] + second))])
    }

    @Test func `a 300 byte ACL split over three appends is one packet`() {
        var reassembler = VPhoneUSBHCIReassembler(kind: .acl)
        let acl = [0x01, 0x20, 0x2c, 0x01] + [UInt8](repeating: 0x5a, count: 300)
        #expect(reassembler.append(Data(acl[0 ..< 3])).isEmpty)
        #expect(reassembler.append(Data(acl[3 ..< 150])).isEmpty)
        #expect(reassembler.append(Data(acl[150...])) == [VPhoneH4Packet(Data([0x02] + acl))])
    }

    @Test func `reset drops a partial packet`() {
        var reassembler = VPhoneUSBHCIReassembler(kind: .event)
        #expect(reassembler.append(Data(event[0 ..< 4])).isEmpty)
        reassembler.reset()
        #expect(reassembler.append(Data(event)) == [VPhoneH4Packet(Data([0x04] + event))])
    }
}
