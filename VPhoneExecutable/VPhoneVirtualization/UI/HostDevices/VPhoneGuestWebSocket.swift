import CryptoKit
import Foundation

/// The client half of a WebSocket over a guest stream, as the HCI server
/// needs it: the upgrade request and its check, and masked client frames.
/// Small and self-contained; the HCI server is its only user.
enum VPhoneGuestWebSocket {
    /// An upgrade for `path` on vphoned. `Host: vphoned` and no `Origin` are
    /// what vphoned reads as a local, non-browser client; over VSOCK there is
    /// no token. `key` is the random `Sec-WebSocket-Key` the reply must answer.
    static func upgradeRequest(path: String) -> (request: Data, key: String) {
        var nonce = [UInt8](repeating: 0, count: 16)
        for index in nonce.indices { nonce[index] = UInt8.random(in: 0 ... 255) }
        let key = Data(nonce).base64EncodedString()
        let request = """
        GET \(path) HTTP/1.1\r
        Host: vphoned\r
        Upgrade: websocket\r
        Connection: Upgrade\r
        Sec-WebSocket-Key: \(key)\r
        Sec-WebSocket-Version: 13\r
        \r

        """
        return (Data(request.utf8), key)
    }

    /// True when `head` (the reply up to its blank line) is a 101 whose
    /// `Sec-WebSocket-Accept` answers `key`.
    static func validateUpgradeResponse(_ head: Data, key: String) -> Bool {
        let lines = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
        guard let status = lines.first?.split(separator: " "), status.count >= 2,
              status[0].hasPrefix("HTTP/1."), status[1] == "101"
        else { return false }
        let expected = Data(Insecure.SHA1.hash(
            data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8),
        )).base64EncodedString()
        return lines.dropFirst().contains { line in
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "sec-websocket-accept" else { return false }
            return parts[1].trimmingCharacters(in: .whitespaces) == expected
        }
    }

    /// One masked text frame carrying `payload`.
    static func textFrame(_ payload: Data) -> Data {
        frame(opcode: 0x1, payload: payload)
    }

    /// One masked binary frame carrying `payload`.
    static func binaryFrame(_ payload: Data) -> Data {
        frame(opcode: 0x2, payload: payload)
    }

    /// One masked control frame: pong is 0xA, close is 0x8.
    static func controlFrame(opcode: UInt8, payload: Data) -> Data {
        frame(opcode: opcode, payload: payload)
    }

    /// XORs `data` in place with the 4-byte WebSocket mask `key`, processing
    /// 8 bytes per iteration on the aligned prefix.
    static func applyMask(_ data: inout Data, key: [UInt8]) {
        guard key.count == 4, !data.isEmpty else { return }
        let k0 = UInt64(key[0])
        let k1 = UInt64(key[1])
        let k2 = UInt64(key[2])
        let k3 = UInt64(key[3])
        let mask32 = k0 | (k1 << 8) | (k2 << 16) | (k3 << 24)
        let mask64 = mask32 | (mask32 << 32)
        let count = data.count
        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            var index = 0
            while index + 8 <= count {
                var word: UInt64 = 0
                memcpy(&word, bytes.advanced(by: index), 8)
                word ^= mask64
                memcpy(bytes.advanced(by: index), &word, 8)
                index += 8
            }
            while index < count {
                bytes[index] ^= key[index & 3]
                index += 1
            }
        }
    }

    static func frame(opcode: UInt8, payload: Data) -> Data {
        var out = Data(capacity: payload.count + 14)
        out.append(0x80 | opcode)
        if payload.count < 126 {
            out.append(0x80 | UInt8(payload.count))
        } else if payload.count <= 0xFFFF {
            out.append(0x80 | 126)
            out.append(contentsOf: [UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)])
        } else {
            out.append(0x80 | 127)
            out.append(contentsOf: (0 ..< 8).reversed().map { UInt8((UInt64(payload.count) >> ($0 * 8)) & 0xFF) })
        }
        var mask = [UInt8](repeating: 0, count: 4)
        for index in mask.indices { mask[index] = UInt8.random(in: 0 ... 255) }
        out.append(contentsOf: mask)
        var masked = payload
        applyMask(&masked, key: mask)
        out.append(masked)
        return out
    }
}

/// Turns the bytes read from a guest WebSocket into events. Binary messages
/// are reassembled from their fragments; a ping becomes a `.pong` the caller
/// writes back; a close ends the stream.
struct VPhoneGuestWebSocketDecoder {
    enum Event: Equatable {
        case binary(Data)
        case pong(Data)
        case close
    }

    enum Failure: Error, Equatable {
        case reservedBits
        case unsupportedOpcode(UInt8)
        case messageTooLarge
    }

    static let maximumMessage = 1 << 20

    private var buffer: [UInt8] = []
    private var fragments: Data?

    /// Handles binary, ping and close; reassembles fragments. Throws on any
    /// other frame type, reserved bits set or a message over 1 MiB.
    mutating func feed(_ bytes: Data) throws -> [Event] {
        buffer.append(contentsOf: bytes)
        var events: [Event] = []
        var offset = 0
        defer { buffer.removeFirst(offset) }
        while buffer.count - offset >= 2 {
            let first = buffer[offset]
            let second = buffer[offset + 1]
            guard first & 0x70 == 0 else { throw Failure.reservedBits }
            let fin = first & 0x80 != 0
            let opcode = first & 0x0F
            let masked = second & 0x80 != 0
            var cursor = offset + 2
            var length = UInt64(second & 0x7F)
            let extended = length == 126 ? 2 : length == 127 ? 8 : 0
            if extended > 0 {
                guard buffer.count - cursor >= extended else { break }
                length = buffer[cursor ..< cursor + extended].reduce(0) { $0 << 8 | UInt64($1) }
                cursor += extended
            }
            let carried = opcode == 0x0 ? fragments?.count ?? 0 : 0
            guard length <= UInt64(Self.maximumMessage - carried) else { throw Failure.messageTooLarge }
            let maskLength = masked ? 4 : 0
            guard buffer.count - cursor >= maskLength + Int(length) else { break }
            let mask = buffer[cursor ..< cursor + maskLength]
            cursor += maskLength
            var payload = Data(buffer[cursor ..< cursor + Int(length)])
            if masked {
                VPhoneGuestWebSocket.applyMask(&payload, key: Array(mask))
            }
            offset = cursor + Int(length)

            switch opcode {
            case 0x0:
                guard var message = fragments else { throw Failure.unsupportedOpcode(opcode) }
                message.append(payload)
                if fin {
                    fragments = nil
                    events.append(.binary(message))
                } else {
                    fragments = message
                }
            case 0x2:
                guard fragments == nil else { throw Failure.unsupportedOpcode(opcode) }
                if fin {
                    events.append(.binary(payload))
                } else {
                    fragments = payload
                }
            case 0x9:
                events.append(.pong(payload))
            case 0x8:
                events.append(.close)
                return events
            default:
                throw Failure.unsupportedOpcode(opcode)
            }
        }
        return events
    }
}
