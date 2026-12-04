import Foundation

/// The one place that sees HCI packets in both directions between the guest and the controller.
/// It answers LE Read All Local Supported Features (0x2087), which standard USB dongles lack, from
/// the controller's LE Read Local Supported Features (0x2003), clamps LE Set Event Mask (0x2001)
/// to the controller's HCI version, answers Write Default Erroneous Data Reporting (0x0c5b) and
/// Set Event Mask Page 2 (0x0c63) itself when the controller does not support them, turns the
/// controller's rejection of Set Controller To Host Flow Control (0x0c31) into success, passes everything else through unchanged and, with a
/// writer, records each packet as the guest sees it, or a clamped command as forwarded.
public struct VPhoneHCIPacketStage {
    // MARK: - Constants

    /// The guest's LE Read All Local Supported Features command.
    static let allFeaturesCommand = Data([0x01, 0x87, 0x20, 0x00])
    /// The LE Read Local Supported Features command sent in its place.
    static let localFeaturesCommand = Data([0x01, 0x03, 0x20, 0x00])
    /// Feature bytes in a 0x2087 reply after the first 8: the rest of the 248.
    static let trailingFeatureBytes = 240

    // MARK: - State

    private var capture: VPhoneBTSnoopWriter?
    private let log: (String) -> Void
    private var pendingAllFeatures = false
    /// The HCI version from the controller's last successful 0x1001 reply.
    var hciVersion: UInt8?
    /// The 64 Supported Commands octets from the controller's last successful 0x1002 reply.
    var supportedCommands: [UInt8]?

    public init(capture: VPhoneBTSnoopWriter?, log: @escaping (String) -> Void) {
        self.capture = capture
        self.log = log
    }

    // MARK: - Packets

    /// The packets to send to the controller for one guest packet, and the stage's own answers to
    /// send straight back to the guest.
    public mutating func fromGuest(_ packet: VPhoneH4Packet) -> (toController: [VPhoneH4Packet], toGuest: [VPhoneH4Packet]) {
        if Self.isLEEventMaskCommand(packet) {
            let forwarded = clampedLEEventMask(packet)
            record(forwarded, direction: .sent)
            return ([forwarded], [])
        }
        record(packet, direction: .sent)
        if let opcode = Self.answerableCommand(packet), controllerSupports(opcode, supportedCommands: supportedCommands) == false,
           let reply = answerWhenUnsupported[opcode]?.reply
        {
            log("[bluetooth-hci] answered 0x\(String(format: "%04x", opcode)): controller does not support it")
            record(reply, direction: .received)
            return ([], [reply])
        }
        guard packet.bytes == Self.allFeaturesCommand else { return ([packet], []) }
        pendingAllFeatures = true
        return ([VPhoneH4Packet(Self.localFeaturesCommand)], [])
    }

    /// The packets to send to the guest for one controller packet.
    public mutating func fromController(_ packet: VPhoneH4Packet) -> [VPhoneH4Packet] {
        var out = packet
        if let version = Self.localVersion(in: packet) {
            hciVersion = version
        }
        if let commands = Self.supportedCommandsList(in: [UInt8](packet.bytes)) {
            // Remember the controller's own list; the guest gets the advertised copy.
            supportedCommands = commands
            if let advertised = advertisingUnsupported([UInt8](packet.bytes)) {
                for opcode in advertised.opcodes {
                    log("[bluetooth-hci] advertised 0x\(String(format: "%04x", opcode)) as supported to the guest: controller does not support it")
                }
                out = VPhoneH4Packet(Data(advertised.reply))
            }
        }
        if let tolerated = toleratingRejection([UInt8](packet.bytes)) {
            log("[bluetooth-hci] tolerated 0x\(String(format: "%02x%02x", tolerated[5], tolerated[4]))")
            out = VPhoneH4Packet(Data(tolerated))
        }
        if pendingAllFeatures, Self.isLocalFeaturesComplete(packet) {
            pendingAllFeatures = false
            out = Self.allFeaturesReply(from: packet)
        }
        record(out, direction: .received)
        return [out]
    }

    /// Forgets a 0x2087 still waiting for its reply, the controller's HCI version and its
    /// supported commands, for a new guest stream.
    public mutating func reset() {
        pendingAllFeatures = false
        hciVersion = nil
        supportedCommands = nil
    }

    public mutating func closeCapture() {
        capture?.close()
        capture = nil
    }

    // MARK: - 0x2087

    /// `04 0e <len> <ncmd> 03 20 <status> …`: Command Complete for 0x2003.
    private static func isLocalFeaturesComplete(_ packet: VPhoneH4Packet) -> Bool {
        let b = [UInt8](packet.bytes.prefix(7))
        return b.count == 7 && b[0] == 0x04 && b[1] == 0x0e && b[4] == 0x03 && b[5] == 0x20
    }

    /// `04 0e fd <ncmd> 87 20 <status> 00 <f0 … f7> <240 × 00>`: the 8 feature bytes after the
    /// 0x2003 status, zero-filled when fewer arrive and zero for a non-zero status.
    private static func allFeaturesReply(from complete: VPhoneH4Packet) -> VPhoneH4Packet {
        let b = [UInt8](complete.bytes)
        let ncmd = b[3]
        let status = b[6]
        var features = [UInt8](repeating: 0, count: 8)
        if status == 0 {
            for (i, byte) in b.dropFirst(7).prefix(8).enumerated() {
                features[i] = byte
            }
        }
        var reply: [UInt8] = [0x04, 0x0e, 0xfd, ncmd, 0x87, 0x20, status, 0x00]
        reply += features
        reply += [UInt8](repeating: 0, count: trailingFeatureBytes)
        return VPhoneH4Packet(Data(reply))
    }

    // MARK: - LE event mask

    /// `01 01 20 08 <mask>`: LE Set Event Mask, exactly 12 bytes with parameter length 8.
    private static func isLEEventMaskCommand(_ packet: VPhoneH4Packet) -> Bool {
        let b = [UInt8](packet.bytes)
        return b.count == 12 && b[0] == 0x01 && b[1] == 0x01 && b[2] == 0x20 && b[3] == 0x08
    }

    /// `04 0e <len> <ncmd> 01 10 <status> <hciVersion> …`: the HCI version of a successful Read
    /// Local Version Information reply of at least 8 bytes.
    private static func localVersion(in packet: VPhoneH4Packet) -> UInt8? {
        let b = [UInt8](packet.bytes.prefix(8))
        guard b.count == 8, b[0] == 0x04, b[1] == 0x0e, b[4] == 0x01, b[5] == 0x10, b[6] == 0 else { return nil }
        return b[7]
    }

    /// The 0x2001 command with its mask clamped to `hciVersion`, logging when the mask changes.
    private func clampedLEEventMask(_ packet: VPhoneH4Packet) -> VPhoneH4Packet {
        let b = [UInt8](packet.bytes)
        let old = b[4 ..< 12].enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
        let new = clampLEEventMask(old, hciVersion: hciVersion)
        guard new != old else { return packet }
        let newBytes = (0 ..< 8).map { UInt8(truncatingIfNeeded: new >> (8 * UInt64($0))) }
        log("[bluetooth-hci] clamped LE event mask \(Self.hex(b[4 ..< 12])) -> \(Self.hex(newBytes))")
        return VPhoneH4Packet(Data(b[0 ..< 4] + newBytes))
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Unsupported commands

    /// `04 0e 44 <ncmd> 02 10 00 <64 octets>`: the Supported Commands list of a successful Read
    /// Local Supported Commands reply of exactly 71 bytes.
    static func supportedCommandsList(in b: [UInt8]) -> [UInt8]? {
        guard b.count == 71, b[0] == 0x04, b[1] == 0x0e, b[4] == 0x02, b[5] == 0x10, b[6] == 0 else { return nil }
        return Array(b[7 ..< 71])
    }

    /// The opcode of a well-formed command in `answerWhenUnsupported`: its entry's command and
    /// parameter lengths, and for 0x0c5b a mode of 0x00 or 0x01.
    private static func answerableCommand(_ packet: VPhoneH4Packet) -> UInt16? {
        let b = [UInt8](packet.bytes)
        guard b.count >= 4, b[0] == 0x01 else { return nil }
        let opcode = UInt16(b[1]) | UInt16(b[2]) << 8
        guard let entry = answerWhenUnsupported[opcode], b.count == entry.commandLength, b[3] == entry.parameterLength
        else { return nil }
        let erroneousDataModeValid = opcode != 0x0c5b || b[4] <= 0x01
        return erroneousDataModeValid ? opcode : nil
    }

    // MARK: - Capture

    private mutating func record(_ packet: VPhoneH4Packet, direction: VPhoneBTSnoopWriter.Direction) {
        guard let writer = capture else { return }
        do {
            try writer.record(packet, direction: direction)
        } catch {
            log("[bluetooth-hci] capture write failed: \(error); recording stopped")
            closeCapture()
        }
    }
}

/// `mask` (LE Set Event Mask) with the bits HCI version `hciVersion` does not define cleared:
/// 6 (4.0) keeps 0x1F, 7 (4.1) 0x3F, 8 (4.2) 0x7FF. Any other version, or none, keeps it all.
func clampLEEventMask(_ mask: UInt64, hciVersion: UInt8?) -> UInt64 {
    switch hciVersion {
    case 6: mask & 0x1F
    case 7: mask & 0x3F
    case 8: mask & 0x7FF
    default: mask
    }
}

/// The commands the stage answers itself when the controller does not support them, with their
/// Supported Commands position and the reply, Command Complete with status 0: Write Default
/// Erroneous Data Reporting (Core 4.1), which only sets a default flag, and Set Event Mask Page 2
/// (Core 5.x), whose events a controller without it never sends.
let answerWhenUnsupported: [UInt16: (octet: Int, bit: Int, commandLength: Int, parameterLength: UInt8, reply: VPhoneH4Packet)] = [
    0x0c5b: (octet: 18, bit: 3, commandLength: 5, parameterLength: 1,
             reply: VPhoneH4Packet(Data([0x04, 0x0e, 0x04, 0x01, 0x5b, 0x0c, 0x00]))),
    0x0c63: (octet: 22, bit: 2, commandLength: 12, parameterLength: 8,
             reply: VPhoneH4Packet(Data([0x04, 0x0e, 0x04, 0x01, 0x63, 0x0c, 0x00]))),
]

/// Whether the controller's Supported Commands list has `opcode`'s bit set; nil with no list or
/// for an opcode not in `answerWhenUnsupported`.
func controllerSupports(_ opcode: UInt16, supportedCommands: [UInt8]?) -> Bool? {
    guard let supportedCommands, let entry = answerWhenUnsupported[opcode], entry.octet < supportedCommands.count else { return nil }
    return supportedCommands[entry.octet] & (1 << entry.bit) != 0
}

/// A successful 71-byte 0x1002 reply with the bit of every `answerWhenUnsupported` command the
/// list (`reply[7..<71]`) lacks set, so the guest sends those commands for the stage to answer,
/// and those opcodes in ascending order; nil for any other reply or when no bit changes.
func advertisingUnsupported(_ reply: [UInt8]) -> (reply: [UInt8], opcodes: [UInt16])? {
    guard let list = VPhoneHCIPacketStage.supportedCommandsList(in: reply) else { return nil }
    var advertised = reply
    var opcodes: [UInt16] = []
    for opcode in answerWhenUnsupported.keys.sorted() where controllerSupports(opcode, supportedCommands: list) == false {
        let entry = answerWhenUnsupported[opcode]!
        advertised[7 + entry.octet] |= 1 << entry.bit
        opcodes.append(opcode)
    }
    return opcodes.isEmpty ? nil : (advertised, opcodes)
}

/// Optional commands whose rejection the guest treats as fatal although skipping them is safe:
/// Set Controller To Host Flow Control, which some controllers reject as unknown.
let tolerateWhenRejected: Set<UInt16> = [0x0c31]

/// A Command Status `04 0f 04 01 <ncmd> <opcode>` rejecting (status 0x01) an opcode in
/// `tolerateWhenRejected`, as the Command Complete success `04 0e 04 <ncmd> <opcode> 00`; nil for
/// any other packet.
func toleratingRejection(_ packet: [UInt8]) -> [UInt8]? {
    guard packet.count == 7, packet[0] == 0x04, packet[1] == 0x0f, packet[2] == 0x04, packet[3] == 0x01,
          tolerateWhenRejected.contains(UInt16(packet[5]) | UInt16(packet[6]) << 8)
    else { return nil }
    return [0x04, 0x0e, 0x04, packet[4], packet[5], packet[6], 0x00]
}
