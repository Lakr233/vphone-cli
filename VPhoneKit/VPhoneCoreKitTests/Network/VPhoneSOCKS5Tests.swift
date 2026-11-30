import Foundation
import Testing
@testable import VPhoneCoreKit

struct VPhoneSOCKS5Tests {
    private let address = VPhoneIPv4Address(10, 1, 2, 3)

    @Test func `greeting offers no-auth only without credentials`() {
        #expect(VPhoneSOCKS5.greeting(credentials: nil) == [0x05, 0x01, 0x00])
    }

    @Test func `greeting offers no-auth and password with credentials`() {
        let credentials = VPhoneSOCKSCredentials(username: "u", password: "p")
        #expect(VPhoneSOCKS5.greeting(credentials: credentials) == [0x05, 0x02, 0x00, 0x02])
    }

    @Test func `auth frame carries lengths and bytes`() {
        let frame = VPhoneSOCKS5.authFrame(VPhoneSOCKSCredentials(username: "ab", password: "xyz"))
        #expect(frame == [0x01, 2, 0x61, 0x62, 3, 0x78, 0x79, 0x7A])
        let empty = VPhoneSOCKS5.authFrame(VPhoneSOCKSCredentials(username: "a", password: ""))
        #expect(empty == [0x01, 1, 0x61, 0])
    }

    @Test func `connect request encodes address and port`() {
        #expect(VPhoneSOCKS5.request(command: .connect, address: address, port: 443)
            == [0x05, 0x01, 0x00, 0x01, 10, 1, 2, 3, 0x01, 0xBB])
    }

    @Test func `associate request encodes command`() {
        #expect(VPhoneSOCKS5.request(command: .udpAssociate, address: VPhoneIPv4Address(0), port: 0)
            == [0x05, 0x03, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
    }

    @Test func `reply framing waits for the header`() {
        #expect(VPhoneSOCKS5.replyFraming([]) == .need)
        #expect(VPhoneSOCKS5.replyFraming([0x05, 0x00, 0x00]) == .need)
    }

    @Test func `reply framing by address type`() {
        #expect(VPhoneSOCKS5.replyFraming([0x05, 0, 0, 0x01]) == .length(10))
        #expect(VPhoneSOCKS5.replyFraming([0x05, 0, 0, 0x04]) == .length(22))
        #expect(VPhoneSOCKS5.replyFraming([0x05, 0, 0, 0x03]) == .need)
        #expect(VPhoneSOCKS5.replyFraming([0x05, 0, 0, 0x03, 5]) == .length(12))
        #expect(VPhoneSOCKS5.replyFraming([0x05, 0, 0, 0x02]) == .invalid(0x02))
    }

    @Test func `bound endpoint reads the IPv4 address and port`() {
        let reply: [UInt8] = [0x05, 0x00, 0x00, 0x01, 192, 168, 1, 9, 0x1F, 0x90]
        let bound = VPhoneSOCKS5.boundEndpoint(reply, length: 10)
        #expect(bound.address == VPhoneIPv4Address(192, 168, 1, 9))
        #expect(bound.port == 8080)
    }

    @Test func `bound endpoint with a domain address has no IPv4`() {
        let reply: [UInt8] = [0x05, 0x00, 0x00, 0x03, 1, 0x61, 0x00, 0x35]
        let bound = VPhoneSOCKS5.boundEndpoint(reply, length: 8)
        #expect(bound.address == nil)
        #expect(bound.port == 53)
    }

    @Test func `hex formats a byte for log lines`() {
        #expect(VPhoneSOCKS5.hex(0x07) == "0x07")
        #expect(VPhoneSOCKS5.hex(0xFF) == "0xff")
    }

    @Test func `udp header and datagram round trip`() throws {
        let header = VPhoneSOCKS5.udpHeader(address: address, port: 53)
        #expect(header == [0, 0, 0, 0x01, 10, 1, 2, 3, 0, 53])
        let parsed = try #require(VPhoneSOCKS5.parseUDPDatagram(header + [1, 2, 3]))
        #expect(parsed.address == address)
        #expect(parsed.port == 53)
        #expect(parsed.payload == [1, 2, 3])
    }

    @Test func `udp datagram with empty payload parses`() throws {
        let parsed = try #require(VPhoneSOCKS5.parseUDPDatagram(VPhoneSOCKS5.udpHeader(address: address, port: 1)))
        #expect(parsed.payload.isEmpty)
    }

    @Test func `udp datagram rejects fragments, other address types and short input`() {
        let header = VPhoneSOCKS5.udpHeader(address: address, port: 53)
        var fragmented = header
        fragmented[2] = 0x01
        #expect(VPhoneSOCKS5.parseUDPDatagram(fragmented) == nil)
        var domain = header
        domain[3] = 0x03
        #expect(VPhoneSOCKS5.parseUDPDatagram(domain) == nil)
        #expect(VPhoneSOCKS5.parseUDPDatagram(Array(header.dropLast())) == nil)
        #expect(VPhoneSOCKS5.parseUDPDatagram([]) == nil)
    }
}
