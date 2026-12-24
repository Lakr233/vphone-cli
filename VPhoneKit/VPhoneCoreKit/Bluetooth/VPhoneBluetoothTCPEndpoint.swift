import Darwin
import Foundation

/// A parsed `host:port` endpoint for an H4-over-TCP Bluetooth controller.
public struct VPhoneBluetoothTCPEndpoint: Equatable, Sendable {
    public let host: String
    public let port: UInt16

    public init(host: String, port: UInt16) {
        precondition(!host.isEmpty)
        precondition(port != 0)
        self.host = host
        self.port = port
    }

    public var displayAddress: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    public var isLoopback: Bool {
        if ["localhost", "localhost."].contains(host.lowercased()) {
            return true
        }
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            return UInt32(bigEndian: v4.s_addr) >> 24 == 127
        }
        let address = host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? host
        var v6 = in6_addr()
        if inet_pton(AF_INET6, address, &v6) == 1 {
            return withUnsafeBytes(of: &v6) { $0.elementsEqual([UInt8](repeating: 0, count: 15) + [1]) }
        }
        return false
    }

    public static func parse(_ raw: String) -> Self? {
        guard !raw.isEmpty,
              !raw.contains(where: \.isWhitespace),
              !raw.contains("://")
        else {
            return nil
        }

        let host: String
        let portPart: Substring
        if raw.hasPrefix("[") {
            guard let close = raw.firstIndex(of: "]") else { return nil }
            let afterBracket = raw.index(after: close)
            guard afterBracket < raw.endIndex, raw[afterBracket] == ":" else { return nil }
            let inner = raw[raw.index(after: raw.startIndex) ..< close]
            guard let normalized = normalizedIPv6Host(inner) else { return nil }
            host = normalized
            portPart = raw[raw.index(after: afterBracket)...]
        } else {
            let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let candidate = parts[0]
            guard !candidate.isEmpty, isValidHostnameOrIPv4(candidate) else { return nil }
            host = String(candidate)
            portPart = parts[1]
        }

        guard let port = parsePort(portPart) else { return nil }
        return Self(host: host, port: port)
    }

    private static func normalizedIPv6Host(_ raw: Substring) -> String? {
        guard !raw.isEmpty else { return nil }
        let addressPart: Substring
        let zonePart: Substring?
        if let percent = raw.firstIndex(of: "%") {
            addressPart = raw[..<percent]
            let afterPercent = raw[raw.index(after: percent)...]
            // Accept either raw "%en0" or RFC 6874 "%25en0".
            if afterPercent.hasPrefix("25"), afterPercent.count > 2 {
                zonePart = afterPercent.dropFirst(2)
            } else {
                zonePart = afterPercent
            }
            guard let zonePart, !zonePart.isEmpty, isValidZoneID(zonePart) else { return nil }
        } else {
            addressPart = raw
            zonePart = nil
        }
        let address = String(addressPart)
        var v6 = in6_addr()
        guard !address.isEmpty, inet_pton(AF_INET6, address, &v6) == 1 else { return nil }
        if let zonePart {
            return "\(address)%\(zonePart)"
        }
        return address
    }

    private static func isValidHostnameOrIPv4(_ value: Substring) -> Bool {
        var labels = value.split(separator: ".", omittingEmptySubsequences: false)
        if labels.allSatisfy({ $0.utf8.allSatisfy { (0x30 ... 0x39).contains($0) } }) {
            var v4 = in_addr()
            return inet_pton(AF_INET, String(value), &v4) == 1
        }
        if labels.last?.isEmpty == true { labels.removeLast() } // one root trailing dot
        return !labels.isEmpty
            && labels.map(\.utf8.count).reduce(labels.count - 1, +) <= 253
            && labels.allSatisfy { label in
                (1 ... 63).contains(label.utf8.count)
                    && label.first != "-"
                    && label.last != "-"
                    && label.utf8.allSatisfy { byte in
                        (byte >= 0x30 && byte <= 0x39) // 0-9
                            || (byte >= 0x41 && byte <= 0x5A) // A-Z
                            || (byte >= 0x61 && byte <= 0x7A) // a-z
                            || byte == 0x2D // -
                    }
            }
    }

    private static func isValidZoneID(_ value: Substring) -> Bool {
        value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2E // .
                || byte == 0x5F // _
                || byte == 0x2D // -
        }
    }

    private static func parsePort(_ value: Substring) -> UInt16? {
        guard !value.isEmpty, value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        guard let port = UInt16(value), port != 0 else { return nil }
        return port
    }
}
