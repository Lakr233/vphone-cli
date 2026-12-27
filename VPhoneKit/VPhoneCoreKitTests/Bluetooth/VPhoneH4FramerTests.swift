import Foundation
import Testing
@testable import VPhoneCoreKit

struct VPhoneH4FramerTests {
    @Test func `only a successful Read BD_ADDR event supplies a public address`() {
        let event: [UInt8] = [4, 14, 10, 1, 9, 16, 0, 6, 5, 4, 3, 2, 1]
        #expect(VPhoneH4Packet(Data(event)).controllerAddress == Data([1, 2, 3, 4, 5, 6]))
        for i in [0, 1, 2, 4, 5, 6] {
            var invalid = event
            invalid[i] ^= 1
            #expect(VPhoneH4Packet(Data(invalid)).controllerAddress == nil)
        }
        for fill in [UInt8(0), 0xff] {
            #expect(VPhoneH4Packet(Data(event.prefix(7)) + Data(repeating: fill, count: 6)).controllerAddress == nil)
        }
        #expect(VPhoneH4Packet(Data(event.dropLast())).controllerAddress == nil)
    }

    private let command: [UInt8] = [0x01, 0x03, 0x0c, 0x00]
    private let acl: [UInt8] = [0x02, 0x01, 0x00, 0x01, 0x00, 0xff]

    @Test func `serial input accepts fragmented events interleaved with ACL but rejects commands`() throws {
        var framer = VPhoneH4Framer(direction: .fromController)
        let reset: [UInt8] = [4, 14, 4, 1, 3, 12, 0]
        #expect(try framer.append(Data(reset.prefix(2))).isEmpty)
        let packets = try framer.append(Data(reset.dropFirst(2) + acl + reset))
        #expect(packets.map(\.bytes) == [Data(reset), Data(acl), Data(reset)])
        #expect(throws: VPhoneH4Framer.Failure.unknownIndicator(1)) {
            try framer.append(Data(command))
        }
    }

    @Test func `one whole command and one whole ACL packet`() throws {
        var framer = VPhoneH4Framer()
        #expect(try framer.append(Data(command)) == [VPhoneH4Packet(Data(command))])
        #expect(try framer.append(Data(acl)) == [VPhoneH4Packet(Data(acl))])
        #expect(framer.bufferedByteCount == 0)
    }

    @Test func `a command split across three appends`() throws {
        var framer = VPhoneH4Framer()
        let bytes: [UInt8] = [0x01, 0x01, 0x0c, 0x08, 1, 2, 3, 4, 5, 6, 7, 8]
        #expect(try framer.append(Data(bytes[0 ..< 2])).isEmpty)
        #expect(try framer.append(Data(bytes[2 ..< 7])).isEmpty)
        #expect(try framer.append(Data(bytes[7...])) == [VPhoneH4Packet(Data(bytes))])
    }

    @Test func `two packets in one append`() throws {
        var framer = VPhoneH4Framer()
        let packets = try framer.append(Data(command + acl))
        #expect(packets == [VPhoneH4Packet(Data(command)), VPhoneH4Packet(Data(acl))])
    }

    @Test func `an ACL packet with a 300 byte payload`() throws {
        var framer = VPhoneH4Framer()
        let bytes = [0x02, 0x01, 0x00, 0x2c, 0x01] + [UInt8](repeating: 0xaa, count: 300)
        #expect(try framer.append(Data(bytes)) == [VPhoneH4Packet(Data(bytes))])
    }

    @Test func `a 65535 byte ACL payload split across appends is one packet`() throws {
        var framer = VPhoneH4Framer()
        let bytes = [0x02, 0x01, 0x00, 0xff, 0xff] + [UInt8](repeating: 0x55, count: 65535)
        #expect(bytes.count == 65540)
        var packets: [VPhoneH4Packet] = []
        for start in stride(from: 0, to: bytes.count, by: 10000) {
            packets += try framer.append(Data(bytes[start ..< min(start + 10000, bytes.count)]))
        }
        #expect(packets == [VPhoneH4Packet(Data(bytes))])
        #expect(framer.bufferedByteCount == 0)
    }

    @Test(arguments: [UInt8(0x04), UInt8(0x7f)])
    func `an unknown indicator throws`(indicator: UInt8) {
        var framer = VPhoneH4Framer()
        #expect(throws: VPhoneH4Framer.Failure.unknownIndicator(indicator)) {
            try framer.append(Data([indicator, 0x00, 0x00, 0x00]))
        }
    }

    @Test(arguments: [VPhoneH4Framer.Direction.fromGuest, .fromController])
    func `SCO packets frame in both directions including chunked, empty, and 255 byte payloads`(
        direction: VPhoneH4Framer.Direction,
    ) throws {
        var framer = VPhoneH4Framer(direction: direction)
        let empty: [UInt8] = [0x03, 0x00, 0x01, 0x00]
        let full = [0x03, 0x01, 0x41, 0xff] + [UInt8](repeating: 0x3c, count: 255)
        let sample: [UInt8] = [0x03, 0x00, 0x01, 0x03, 0xaa, 0xbb, 0xcc]
        #expect(try framer.append(Data(sample.prefix(3))).isEmpty)
        #expect(try framer.append(Data(sample.dropFirst(3) + empty + full.prefix(100))) == [
            VPhoneH4Packet(Data(sample)),
            VPhoneH4Packet(Data(empty)),
        ])
        let rest = try framer.append(Data(full.dropFirst(100)))
        #expect(rest == [VPhoneH4Packet(Data(full))])
        #expect(rest.first?.kind == .sco)
        #expect(framer.bufferedByteCount == 0)
    }
}
