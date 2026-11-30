import Foundation

/// Pure SOCKS5 byte formats (RFC 1928 requests and replies, RFC 1929 auth, and
/// the UDP datagram header), shared by every forwarder that talks to a proxy.
/// No I/O and no state: callers build bytes, and ask how long a reply is.
enum VPhoneSOCKS5 {
    enum Command: UInt8 {
        case connect = 0x01
        case udpAssociate = 0x03
    }

    /// How much of a reply has arrived.
    enum ReplyFraming: Equatable {
        /// More bytes are needed before the reply length is known or reached.
        case need
        /// The total reply length in bytes, once known.
        case length(Int)
        /// The ATYP byte is not 1, 3 or 4.
        case invalid(UInt8)
    }

    /// The method-selection greeting. Without credentials it offers no-auth
    /// only (`05 01 00`); with credentials it offers no-auth and
    /// username/password (`05 02 00 02`).
    static func greeting(credentials: VPhoneSOCKSCredentials?) -> [UInt8] {
        credentials == nil ? [0x05, 0x01, 0x00] : [0x05, 0x02, 0x00, 0x02]
    }

    /// The RFC 1929 frame `01 <ulen> user <plen> pass`. Lengths must already be
    /// validated (ULEN 1-255, PLEN 0-255).
    static func authFrame(_ credentials: VPhoneSOCKSCredentials) -> [UInt8] {
        let user = Array(credentials.username.utf8)
        let password = Array(credentials.password.utf8)
        var frame: [UInt8] = [0x01, UInt8(user.count)]
        frame += user
        frame.append(UInt8(password.count))
        frame += password
        return frame
    }

    /// A request for an IPv4 address: `05 <cmd> 00 01 addr port`.
    static func request(command: Command, address: VPhoneIPv4Address, port: UInt16) -> [UInt8] {
        [0x05, command.rawValue, 0x00, 0x01] + address.bytes + portBytes(port)
    }

    /// Length framing for a reply `VER REP RSV ATYP BND.ADDR BND.PORT`.
    static func replyFraming(_ bytes: [UInt8]) -> ReplyFraming {
        guard bytes.count >= 4 else { return .need }
        switch bytes[3] {
        case 0x01: return .length(10) // 4 header + 4 addr + 2 port
        case 0x04: return .length(22) // 4 header + 16 addr + 2 port
        case 0x03: // 4 header + 1 length + N + 2 port
            guard bytes.count >= 5 else { return .need }
            return .length(7 + Int(bytes[4]))
        default: return .invalid(bytes[3])
        }
    }

    /// The bound endpoint of a reply whose framing is already `.length(total)`
    /// with `bytes.count >= total`. `address` is nil when it is not IPv4.
    static func boundEndpoint(_ bytes: [UInt8], length total: Int) -> (address: VPhoneIPv4Address?, port: UInt16) {
        let address: VPhoneIPv4Address? = bytes[3] == 0x01
            ? VPhoneIPv4Address(bytes[4], bytes[5], bytes[6], bytes[7])
            : nil
        return (address, UInt16(bytes[total - 2]) << 8 | UInt16(bytes[total - 1]))
    }

    /// A reply or method byte as `0x..` for log lines.
    static func hex(_ byte: UInt8) -> String {
        String(format: "0x%02x", byte)
    }

    /// The UDP request header `00 00 00 01 addr port`.
    static func udpHeader(address: VPhoneIPv4Address, port: UInt16) -> [UInt8] {
        [0x00, 0x00, 0x00, 0x01] + address.bytes + portBytes(port)
    }

    /// Split a relayed datagram. Nil for a fragment (`FRAG != 0`), a non-IPv4
    /// ATYP, or input shorter than the 10-byte header.
    static func parseUDPDatagram(_ bytes: [UInt8]) -> (address: VPhoneIPv4Address, port: UInt16, payload: [UInt8])? {
        guard bytes.count >= 10, bytes[2] == 0x00, bytes[3] == 0x01 else { return nil }
        let address = VPhoneIPv4Address(bytes[4], bytes[5], bytes[6], bytes[7])
        let port = UInt16(bytes[8]) << 8 | UInt16(bytes[9])
        return (address, port, Array(bytes[10...]))
    }

    private static func portBytes(_ port: UInt16) -> [UInt8] {
        [UInt8(truncatingIfNeeded: port >> 8), UInt8(truncatingIfNeeded: port)]
    }
}
