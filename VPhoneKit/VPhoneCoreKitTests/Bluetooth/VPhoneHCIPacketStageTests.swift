import Foundation
import Testing
@testable import VPhoneCoreKit

struct VPhoneHCIPacketStageTests {
    private static let features: [UInt8] = [0xff, 0x49, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00]

    private func packet(_ bytes: [UInt8]) -> VPhoneH4Packet {
        VPhoneH4Packet(Data(bytes))
    }

    private func stage(capture: VPhoneBTSnoopWriter? = nil) -> VPhoneHCIPacketStage {
        VPhoneHCIPacketStage(capture: capture, log: { _ in })
    }

    /// `fromGuest(packet).toController`, expecting no answer straight back to the guest.
    private func forwarded(_ stage: inout VPhoneHCIPacketStage, _ packet: VPhoneH4Packet) -> [VPhoneH4Packet] {
        let out = stage.fromGuest(packet)
        #expect(out.toGuest.isEmpty)
        return out.toController
    }

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("stage-\(UUID().uuidString)")
    }

    // MARK: - Pass-through

    @Test func `packets pass through unchanged both ways`() {
        var stage = stage()
        let reset = packet([0x01, 0x03, 0x0c, 0x00])
        let aclOut = packet([0x02, 0x01, 0x00, 0x01, 0x00, 0xff])
        let event = packet([0x04, 0x0e, 0x04, 0x01, 0x03, 0x0c, 0x00])
        let aclIn = packet([0x02, 0x01, 0x20, 0x02, 0x00, 0xaa, 0xbb])
        #expect(forwarded(&stage, reset) == [reset])
        #expect(forwarded(&stage, aclOut) == [aclOut])
        #expect(stage.fromController(event) == [event])
        #expect(stage.fromController(aclIn) == [aclIn])
    }

    @Test func `a 0x2003 reply with no pending 0x2087 passes unchanged`() {
        var stage = stage()
        let reply = packet([0x04, 0x0e, 0x0c, 0x01, 0x03, 0x20, 0x00] + Self.features)
        #expect(stage.fromController(reply) == [reply])
    }

    // MARK: - 0x2087

    @Test func `0x2087 goes to the controller as 0x2003`() {
        var stage = stage()
        #expect(forwarded(&stage, packet([0x01, 0x87, 0x20, 0x00])) == [packet([0x01, 0x03, 0x20, 0x00])])
    }

    @Test func `a successful 0x2003 reply becomes the full 0x2087 reply`() throws {
        var stage = stage()
        _ = forwarded(&stage, packet([0x01, 0x87, 0x20, 0x00]))
        let out = stage.fromController(packet([0x04, 0x0e, 0x0c, 0x01, 0x03, 0x20, 0x00] + Self.features))
        let reply = try #require(out.first)
        #expect(out.count == 1)
        let expected = [0x04, 0x0e, 0xfd, 0x01, 0x87, 0x20, 0x00, 0x00] + Self.features + [UInt8](repeating: 0, count: 240)
        #expect(reply.bytes.count == 256)
        #expect(reply == packet(expected))
    }

    @Test func `a failed 0x2003 reply copies the status with the features zeroed`() {
        var stage = stage()
        _ = forwarded(&stage, packet([0x01, 0x87, 0x20, 0x00]))
        let out = stage.fromController(packet([0x04, 0x0e, 0x0c, 0x01, 0x03, 0x20, 0x0c] + Self.features))
        let expected = [0x04, 0x0e, 0xfd, 0x01, 0x87, 0x20, 0x0c, 0x00] + [UInt8](repeating: 0, count: 248)
        #expect(out == [packet(expected)])
    }

    @Test func `reset forgets a pending 0x2087`() {
        var stage = stage()
        _ = forwarded(&stage, packet([0x01, 0x87, 0x20, 0x00]))
        stage.reset()
        let reply = packet([0x04, 0x0e, 0x0c, 0x01, 0x03, 0x20, 0x00] + Self.features)
        #expect(stage.fromController(reply) == [reply])
    }

    // MARK: - Capture

    @Test func `the capture holds the guest 0x2087 and the built reply only`() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try VPhoneBTSnoopWriter(url: url, now: { Date(timeIntervalSince1970: 0) })
        var stage = stage(capture: writer)
        let command = packet([0x01, 0x87, 0x20, 0x00])
        _ = forwarded(&stage, command)
        let reply = try #require(stage.fromController(packet([0x04, 0x0e, 0x0c, 0x01, 0x03, 0x20, 0x00] + Self.features)).first)
        stage.closeCapture()

        let expectedURL = temporaryURL()
        defer { try? FileManager.default.removeItem(at: expectedURL) }
        let expected = try VPhoneBTSnoopWriter(url: expectedURL, now: { Date(timeIntervalSince1970: 0) })
        try expected.record(command, direction: .sent)
        try expected.record(reply, direction: .received)
        expected.close()
        #expect(try Data(contentsOf: url) == Data(contentsOf: expectedURL))
    }

    @Test func `a failing writer logs once, stops recording and packets still pass`() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try VPhoneBTSnoopWriter(url: url)
        writer.close()
        final class Lines { var all: [String] = [] }
        let lines = Lines()
        var stage = VPhoneHCIPacketStage(capture: writer, log: { lines.all.append($0) })
        let reset = packet([0x01, 0x03, 0x0c, 0x00])
        let event = packet([0x04, 0x0e, 0x04, 0x01, 0x03, 0x0c, 0x00])
        #expect(forwarded(&stage, reset) == [reset])
        #expect(stage.fromController(event) == [event])
        #expect(forwarded(&stage, reset) == [reset])
        #expect(lines.all == ["[bluetooth-hci] capture write failed: Bad file descriptor; recording stopped"])
    }

    @Test func `with no writer nothing is written`() throws {
        let directory = temporaryURL()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        var stage = stage()
        _ = forwarded(&stage, packet([0x01, 0x87, 0x20, 0x00]))
        _ = stage.fromController(packet([0x04, 0x0e, 0x04, 0x01, 0x03, 0x0c, 0x00]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    // MARK: - LE event mask

    private static let eventMaskCommand: [UInt8] = [0x01, 0x01, 0x20, 0x08, 0x7f, 0xfa, 0x86, 0x3f, 0xff, 0xfb, 0x8f, 0x80]

    /// A 0x1001 Command Complete with `status` at index 6 and the HCI version at index 7.
    private func versionReply(_ version: UInt8, status: UInt8 = 0x00) -> VPhoneH4Packet {
        packet([0x04, 0x0e, 0x0c, 0x01, 0x01, 0x10, status, version, 0x00, 0x00, 0x06, 0x0a, 0x00, 0x00, 0x00])
    }

    private func maskCommand(_ mask: [UInt8]) -> VPhoneH4Packet {
        packet([0x01, 0x01, 0x20, 0x08] + mask)
    }

    final class Lines: @unchecked Sendable { var all: [String] = [] }

    private func loggingStage(_ lines: Lines, capture: VPhoneBTSnoopWriter? = nil) -> VPhoneHCIPacketStage {
        VPhoneHCIPacketStage(capture: capture, log: { lines.all.append($0) })
    }

    @Test(arguments: [
        (UInt8(6), [UInt8]([0x1f, 0, 0, 0, 0, 0, 0, 0])),
        (UInt8(7), [UInt8]([0x3f, 0, 0, 0, 0, 0, 0, 0])),
        (UInt8(8), [UInt8]([0x7f, 0x02, 0, 0, 0, 0, 0, 0])),
    ])
    func `the LE event mask is clamped to the controller's HCI version`(version: UInt8, mask: [UInt8]) {
        let lines = Lines()
        var stage = loggingStage(lines)
        _ = stage.fromController(versionReply(version))
        #expect(forwarded(&stage, packet(Self.eventMaskCommand)) == [maskCommand(mask)])
        #expect(lines.all.count == 1)
    }

    @Test func `version 8 keeps bit 10 and clears bit 11`() {
        let lines = Lines()
        var stage = loggingStage(lines)
        _ = stage.fromController(versionReply(8))
        let bit10 = maskCommand([0x00, 0x04, 0, 0, 0, 0, 0, 0])
        #expect(forwarded(&stage, bit10) == [bit10])
        #expect(forwarded(&stage, maskCommand([0x00, 0x08, 0, 0, 0, 0, 0, 0])) == [maskCommand([0, 0, 0, 0, 0, 0, 0, 0])])
        #expect(lines.all == ["[bluetooth-hci] clamped LE event mask 0008000000000000 -> 0000000000000000"])
    }

    @Test func `a clamp logs the old and new mask once per command`() {
        let lines = Lines()
        var stage = loggingStage(lines)
        _ = stage.fromController(versionReply(6))
        _ = forwarded(&stage, packet(Self.eventMaskCommand))
        #expect(lines.all == ["[bluetooth-hci] clamped LE event mask 7ffa863ffffb8f80 -> 1f00000000000000"])
        _ = forwarded(&stage, packet(Self.eventMaskCommand))
        #expect(lines.all.count == 2)
    }

    @Test(arguments: [UInt8(0), 5, 9])
    func `other HCI versions leave the mask unchanged`(version: UInt8) {
        let lines = Lines()
        var stage = loggingStage(lines)
        _ = stage.fromController(versionReply(version))
        #expect(forwarded(&stage, packet(Self.eventMaskCommand)) == [packet(Self.eventMaskCommand)])
        #expect(lines.all.isEmpty)
    }

    @Test func `with no 0x1001 reply the mask is unchanged`() {
        let lines = Lines()
        var stage = loggingStage(lines)
        #expect(forwarded(&stage, packet(Self.eventMaskCommand)) == [packet(Self.eventMaskCommand)])
        #expect(lines.all.isEmpty)
    }

    @Test func `an already allowed mask is forwarded silently`() {
        let lines = Lines()
        var stage = loggingStage(lines)
        _ = stage.fromController(versionReply(6))
        let allowed = maskCommand([0x1f, 0, 0, 0, 0, 0, 0, 0])
        #expect(forwarded(&stage, allowed) == [allowed])
        #expect(lines.all.isEmpty)
    }

    @Test func `a failed 0x1001 reply sets no version`() {
        var stage = stage()
        _ = stage.fromController(versionReply(6, status: 0x01))
        #expect(forwarded(&stage, packet(Self.eventMaskCommand)) == [packet(Self.eventMaskCommand)])
    }

    @Test func `a short 0x1001 reply passes unchanged and sets no version`() {
        var stage = stage()
        let short = packet([0x04, 0x0e, 0x04, 0x01, 0x01, 0x10, 0x00])
        #expect(stage.fromController(short) == [short])
        #expect(forwarded(&stage, packet(Self.eventMaskCommand)) == [packet(Self.eventMaskCommand)])
    }

    @Test func `a failed 0x1001 reply keeps the remembered version`() {
        var stage = stage()
        _ = stage.fromController(versionReply(6))
        _ = stage.fromController(versionReply(6, status: 0x01))
        #expect(forwarded(&stage, packet(Self.eventMaskCommand)) == [maskCommand([0x1f, 0, 0, 0, 0, 0, 0, 0])])
    }

    @Test func `a later successful 0x1001 reply replaces the version`() {
        var stage = stage()
        _ = stage.fromController(versionReply(6))
        _ = stage.fromController(versionReply(8))
        #expect(forwarded(&stage, packet(Self.eventMaskCommand)) == [maskCommand([0x7f, 0x02, 0, 0, 0, 0, 0, 0])])
    }

    @Test(arguments: [
        [UInt8]([0x01, 0x01, 0x20, 0x00]),
        [0x01, 0x01, 0x20, 0x08, 0x7f, 0xfa],
        [0x01, 0x01, 0x20, 0x09, 0x7f, 0xfa, 0x86, 0x3f, 0xff, 0xfb, 0x8f, 0x80, 0x00],
        [0x01, 0x01, 0x20, 0x07, 0x7f, 0xfa, 0x86, 0x3f, 0xff, 0xfb, 0x8f, 0x80],
    ])
    func `a malformed 0x2001 passes unchanged`(bytes: [UInt8]) {
        let lines = Lines()
        var stage = loggingStage(lines)
        _ = stage.fromController(versionReply(6))
        #expect(forwarded(&stage, packet(bytes)) == [packet(bytes)])
        #expect(lines.all.isEmpty)
    }

    @Test func `another command is not clamped`() {
        var stage = stage()
        _ = stage.fromController(versionReply(6))
        let setEventMask = packet([0x01, 0x01, 0x0c, 0x08, 0x7f, 0xfa, 0x86, 0x3f, 0xff, 0xfb, 0x8f, 0x80])
        #expect(forwarded(&stage, setEventMask) == [setEventMask])
    }

    @Test func `the capture holds the clamped command`() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try VPhoneBTSnoopWriter(url: url, now: { Date(timeIntervalSince1970: 0) })
        var stage = stage(capture: writer)
        let reply = versionReply(6)
        _ = stage.fromController(reply)
        _ = forwarded(&stage, packet(Self.eventMaskCommand))
        stage.closeCapture()

        let expectedURL = temporaryURL()
        defer { try? FileManager.default.removeItem(at: expectedURL) }
        let expected = try VPhoneBTSnoopWriter(url: expectedURL, now: { Date(timeIntervalSince1970: 0) })
        try expected.record(reply, direction: .received)
        try expected.record(maskCommand([0x1f, 0, 0, 0, 0, 0, 0, 0]), direction: .sent)
        expected.close()
        #expect(try Data(contentsOf: url) == Data(contentsOf: expectedURL))
    }

    // MARK: - Unsupported 0x0c5b

    private static let erroneousDataCommand: [UInt8] = [0x01, 0x5b, 0x0c, 0x01, 0x00]
    private static let erroneousDataReply: [UInt8] = [0x04, 0x0e, 0x04, 0x01, 0x5b, 0x0c, 0x00]
    private static let answeredLine = "[bluetooth-hci] answered 0x0c5b: controller does not support it"

    /// A 0x1002 Command Complete: `04 0e 44 01 02 10 <status>`, then 64 octets with `octet18` at
    /// octet 18 (packet index 25) and `octet22` at octet 22 (packet index 29; by default 0x0c63's
    /// bit set): 71 bytes.
    private func commandsReply(_ octet18: UInt8, octet22: UInt8 = 0x04, status: UInt8 = 0x00) -> VPhoneH4Packet {
        var list = [UInt8](repeating: 0, count: 64)
        list[18] = octet18
        list[22] = octet22
        return packet([0x04, 0x0e, 0x44, 0x01, 0x02, 0x10, status] + list)
    }

    @Test func `an unsupported 0x0c5b is answered to the guest and not forwarded`() {
        let lines = Lines()
        var stage = loggingStage(lines)
        _ = stage.fromController(commandsReply(0x83))
        let out = stage.fromGuest(packet(Self.erroneousDataCommand))
        #expect(out.toController.isEmpty)
        #expect(out.toGuest == [packet(Self.erroneousDataReply)])
        #expect(lines.all.filter { $0 == Self.answeredLine }.count == 1)
        _ = stage.fromGuest(packet(Self.erroneousDataCommand))
        #expect(lines.all.filter { $0 == Self.answeredLine }.count == 2)
    }

    @Test func `a supported 0x0c5b is forwarded silently`() {
        let lines = Lines()
        var stage = loggingStage(lines)
        _ = stage.fromController(commandsReply(0x8b))
        #expect(forwarded(&stage, packet(Self.erroneousDataCommand)) == [packet(Self.erroneousDataCommand)])
        #expect(lines.all.isEmpty)
    }

    @Test func `with no 0x1002 reply 0x0c5b is forwarded`() {
        var stage = stage()
        #expect(forwarded(&stage, packet(Self.erroneousDataCommand)) == [packet(Self.erroneousDataCommand)])
    }

    /// The short reply, a 70-byte and a 72-byte reply, and the 71-byte reply with status 01.
    private static let unusableCommandsReplies: [[UInt8]] = {
        let head: [UInt8] = [0x04, 0x0e, 0x44, 0x01, 0x02, 0x10]
        let lead = [UInt8](repeating: 0, count: 18) + [0x83]
        let seventy: [UInt8] = head + [0x00] + lead + [UInt8](repeating: 0, count: 44)
        let seventyTwo: [UInt8] = head + [0x00] + lead + [UInt8](repeating: 0, count: 46)
        let failed: [UInt8] = head + [0x01] + lead + [UInt8](repeating: 0, count: 45)
        return [[0x04, 0x0e, 0x04, 0x01, 0x02, 0x10, 0x00], seventy, seventyTwo, failed]
    }()

    @Test(arguments: unusableCommandsReplies)
    func `a 0x1002 reply that is short, the wrong length or failed sets no list`(reply: [UInt8]) {
        var stage = stage()
        #expect(stage.fromController(packet(reply)) == [packet(reply)])
        #expect(forwarded(&stage, packet(Self.erroneousDataCommand)) == [packet(Self.erroneousDataCommand)])
    }

    @Test func `a short 0x1002 reply keeps the remembered list`() {
        var stage = stage()
        _ = stage.fromController(commandsReply(0x83))
        _ = stage.fromController(packet([0x04, 0x0e, 0x04, 0x01, 0x02, 0x10, 0x00]))
        #expect(stage.fromGuest(packet(Self.erroneousDataCommand)).toGuest == [packet(Self.erroneousDataReply)])
    }

    @Test func `a later supporting 0x1002 reply replaces the list`() {
        var stage = stage()
        _ = stage.fromController(commandsReply(0x83))
        _ = stage.fromController(commandsReply(0x8b))
        #expect(forwarded(&stage, packet(Self.erroneousDataCommand)) == [packet(Self.erroneousDataCommand)])
    }

    @Test func `a failed 0x1002 reply keeps the remembered list`() {
        var stage = stage()
        _ = stage.fromController(commandsReply(0x83))
        _ = stage.fromController(commandsReply(0x8b, status: 0x01))
        #expect(stage.fromGuest(packet(Self.erroneousDataCommand)).toGuest == [packet(Self.erroneousDataReply)])
    }

    @Test(arguments: [
        [UInt8]([0x01, 0x5b, 0x0c]),
        [0x01, 0x5b, 0x0c, 0x01],
        [0x01, 0x5b, 0x0c, 0x01, 0x02],
        [0x01, 0x5b, 0x0c, 0x01, 0x00, 0x00],
        [0x01, 0x5b, 0x0c, 0x02, 0x00],
        [0x01, 0x5b, 0x0c, 0x02, 0x01, 0x00],
        [0x01, 0x5b, 0x0c, 0x01, 0x01, 0xff],
    ])
    func `a malformed 0x0c5b is forwarded unchanged`(bytes: [UInt8]) {
        let lines = Lines()
        var stage = loggingStage(lines)
        _ = stage.fromController(commandsReply(0x83))
        let setupLines = lines.all.count
        #expect(forwarded(&stage, packet(bytes)) == [packet(bytes)])
        #expect(lines.all.count == setupLines)
    }

    @Test func `another opcode is not answered`() {
        var stage = stage()
        _ = stage.fromController(commandsReply(0x83))
        let setEventMask = packet([0x01, 0x01, 0x0c, 0x08, 0xff, 0xff, 0xfb, 0xff, 0x07, 0xf8, 0xbf, 0x3d])
        #expect(forwarded(&stage, setEventMask) == [setEventMask])
    }

    @Test func `controllerSupports is nil for an opcode not on the list`() {
        #expect(controllerSupports(0x0c01, supportedCommands: [UInt8](repeating: 0xff, count: 64)) == nil)
    }

    @Test func `the capture holds the 0x1002 reply, the 0x0c5b command and the stage reply`() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try VPhoneBTSnoopWriter(url: url, now: { Date(timeIntervalSince1970: 0) })
        var stage = stage(capture: writer)
        let returned = stage.fromController(commandsReply(0x83))
        _ = stage.fromGuest(packet(Self.erroneousDataCommand))
        stage.closeCapture()

        let expectedURL = temporaryURL()
        defer { try? FileManager.default.removeItem(at: expectedURL) }
        let expected = try VPhoneBTSnoopWriter(url: expectedURL, now: { Date(timeIntervalSince1970: 0) })
        try expected.record(#require(returned.first), direction: .received)
        try expected.record(packet(Self.erroneousDataCommand), direction: .sent)
        try expected.record(packet(Self.erroneousDataReply), direction: .received)
        expected.close()
        #expect(try Data(contentsOf: url) == Data(contentsOf: expectedURL))
    }

    @Test func `reset forgets the supported commands`() {
        var stage = stage()
        _ = stage.fromController(commandsReply(0x83))
        stage.reset()
        #expect(forwarded(&stage, packet(Self.erroneousDataCommand)) == [packet(Self.erroneousDataCommand)])
    }

    // MARK: - Advertised 0x0c5b

    private static let advertisedLine =
        "[bluetooth-hci] advertised 0x0c5b as supported to the guest: controller does not support it"

    @Test func `advertisingUnsupported sets octet 18 bit 3 only when it is clear`() {
        let unsupported = [UInt8](commandsReply(0x83).bytes)
        var expected = unsupported
        expected[25] = 0x8b
        let advertised = advertisingUnsupported(unsupported)
        #expect(advertised?.reply == expected)
        #expect(advertised?.opcodes == [0x0c5b])
        #expect(advertisingUnsupported([UInt8](commandsReply(0x8b).bytes)) == nil)
    }

    @Test func `an unsupported 0x0c5b is advertised to the guest once per reply`() {
        let lines = Lines()
        var stage = loggingStage(lines)
        var expected = [UInt8](commandsReply(0x83).bytes)
        expected[25] = 0x8b
        #expect(stage.fromController(commandsReply(0x83)) == [packet(expected)])
        #expect(lines.all.filter { $0 == Self.advertisedLine }.count == 1)
        _ = stage.fromController(commandsReply(0x83))
        #expect(lines.all.filter { $0 == Self.advertisedLine }.count == 2)
    }

    @Test func `the remembered list stays the controller's after advertising`() {
        var stage = stage()
        _ = stage.fromController(commandsReply(0x83))
        let out = stage.fromGuest(packet(Self.erroneousDataCommand))
        #expect(out.toController.isEmpty)
        #expect(out.toGuest == [packet(Self.erroneousDataReply)])
    }

    @Test func `the capture holds only the advertised 0x1002 reply`() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try VPhoneBTSnoopWriter(url: url, now: { Date(timeIntervalSince1970: 0) })
        var stage = stage(capture: writer)
        _ = stage.fromController(commandsReply(0x83))
        stage.closeCapture()

        var advertised = [UInt8](commandsReply(0x83).bytes)
        advertised[25] = 0x8b
        let expectedURL = temporaryURL()
        defer { try? FileManager.default.removeItem(at: expectedURL) }
        let expected = try VPhoneBTSnoopWriter(url: expectedURL, now: { Date(timeIntervalSince1970: 0) })
        try expected.record(packet(advertised), direction: .received)
        expected.close()
        #expect(try Data(contentsOf: url) == Data(contentsOf: expectedURL))
    }

    @Test func `a supported 0x1002 reply is returned unchanged and silently`() {
        let lines = Lines()
        var stage = loggingStage(lines)
        #expect(stage.fromController(commandsReply(0x8b)) == [commandsReply(0x8b)])
        #expect(lines.all.isEmpty)
    }

    @Test(arguments: unusableCommandsReplies)
    func `a 0x1002 reply that is short, the wrong length or failed is not advertised`(reply: [UInt8]) {
        let lines = Lines()
        var stage = loggingStage(lines)
        #expect(stage.fromController(packet(reply)) == [packet(reply)])
        #expect(lines.all.isEmpty)
    }

    // MARK: - Unsupported 0x0c63

    private static let eventMaskPage2Command: [UInt8] = [0x01, 0x63, 0x0c, 0x08] + [UInt8](repeating: 0, count: 8)
    private static let eventMaskPage2Reply: [UInt8] = [0x04, 0x0e, 0x04, 0x01, 0x63, 0x0c, 0x00]
    private static let answeredPage2Line = "[bluetooth-hci] answered 0x0c63: controller does not support it"
    private static let advertisedPage2Line =
        "[bluetooth-hci] advertised 0x0c63 as supported to the guest: controller does not support it"

    @Test func `a supported 0x0c63 is forwarded and its 0x1002 reply returned unchanged`() {
        let lines = Lines()
        var stage = loggingStage(lines)
        #expect(stage.fromController(commandsReply(0x8b, octet22: 0x04)) == [commandsReply(0x8b, octet22: 0x04)])
        #expect(!lines.all.contains(Self.advertisedPage2Line))
        #expect(forwarded(&stage, packet(Self.eventMaskPage2Command)) == [packet(Self.eventMaskPage2Command)])
        #expect(lines.all.isEmpty)
    }

    @Test func `an unsupported 0x0c63 is advertised, answered to the guest and not forwarded`() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try VPhoneBTSnoopWriter(url: url, now: { Date(timeIntervalSince1970: 0) })
        let lines = Lines()
        var stage = loggingStage(lines, capture: writer)
        var expected = [UInt8](commandsReply(0x8b, octet22: 0x00).bytes)
        expected[29] = 0x04
        #expect(stage.fromController(commandsReply(0x8b, octet22: 0x00)) == [packet(expected)])
        #expect(lines.all.filter { $0 == Self.advertisedPage2Line }.count == 1)
        for answered in 1 ... 2 {
            let out = stage.fromGuest(packet(Self.eventMaskPage2Command))
            #expect(out.toController.isEmpty)
            #expect(out.toGuest == [packet(Self.eventMaskPage2Reply)])
            #expect(lines.all.filter { $0 == Self.answeredPage2Line }.count == answered)
        }
        stage.closeCapture()

        let expectedURL = temporaryURL()
        defer { try? FileManager.default.removeItem(at: expectedURL) }
        let capture = try VPhoneBTSnoopWriter(url: expectedURL, now: { Date(timeIntervalSince1970: 0) })
        try capture.record(packet(expected), direction: .received)
        for _ in 1 ... 2 {
            try capture.record(packet(Self.eventMaskPage2Command), direction: .sent)
            try capture.record(packet(Self.eventMaskPage2Reply), direction: .received)
        }
        capture.close()
        #expect(try Data(contentsOf: url) == Data(contentsOf: expectedURL))
    }

    @Test(arguments: [
        [UInt8]([0x01, 0x63, 0x0c, 0x08] + [UInt8](repeating: 0, count: 7)),
        [0x01, 0x63, 0x0c, 0x07] + [UInt8](repeating: 0, count: 8),
    ])
    func `a malformed 0x0c63 is forwarded unchanged`(bytes: [UInt8]) {
        let lines = Lines()
        var stage = loggingStage(lines)
        _ = stage.fromController(commandsReply(0x8b, octet22: 0x00))
        let setupLines = lines.all.count
        #expect(forwarded(&stage, packet(bytes)) == [packet(bytes)])
        #expect(lines.all.count == setupLines)
    }

    @Test func `with both bits clear both are advertised and each command gets its own reply`() {
        let lines = Lines()
        var stage = loggingStage(lines)
        var expected = [UInt8](commandsReply(0x83, octet22: 0x00).bytes)
        expected[25] = 0x8b
        expected[29] = 0x04
        #expect(stage.fromController(commandsReply(0x83, octet22: 0x00)) == [packet(expected)])
        #expect(lines.all.filter { $0.contains("advertised") } == [Self.advertisedLine, Self.advertisedPage2Line])
        let erroneous = stage.fromGuest(packet(Self.erroneousDataCommand))
        #expect(erroneous.toController.isEmpty)
        #expect(erroneous.toGuest == [packet(Self.erroneousDataReply)])
        let page2 = stage.fromGuest(packet(Self.eventMaskPage2Command))
        #expect(page2.toController.isEmpty)
        #expect(page2.toGuest == [packet(Self.eventMaskPage2Reply)])
    }

    @Test func `with no 0x1002 reply 0x0c63 is forwarded`() {
        var stage = stage()
        #expect(forwarded(&stage, packet(Self.eventMaskPage2Command)) == [packet(Self.eventMaskPage2Command)])
    }

    @Test(arguments: unusableCommandsReplies)
    func `a 0x1002 reply that is short, the wrong length or failed sets no list for 0x0c63`(reply: [UInt8]) {
        var stage = stage()
        _ = stage.fromController(packet(reply))
        #expect(forwarded(&stage, packet(Self.eventMaskPage2Command)) == [packet(Self.eventMaskPage2Command)])
    }

    @Test func `a later 0x1002 reply supporting 0x0c63 replaces the list`() {
        var stage = stage()
        _ = stage.fromController(commandsReply(0x8b, octet22: 0x00))
        _ = stage.fromController(commandsReply(0x8b, octet22: 0x04))
        #expect(forwarded(&stage, packet(Self.eventMaskPage2Command)) == [packet(Self.eventMaskPage2Command)])
    }

    @Test func `with only 0x0c63 clear only 0x0c63 is advertised and answered`() {
        let lines = Lines()
        var stage = loggingStage(lines)
        _ = stage.fromController(commandsReply(0x8b, octet22: 0x00))
        #expect(lines.all == [Self.advertisedPage2Line])
        #expect(forwarded(&stage, packet(Self.erroneousDataCommand)) == [packet(Self.erroneousDataCommand)])
        #expect(stage.fromGuest(packet(Self.eventMaskPage2Command)).toGuest == [packet(Self.eventMaskPage2Reply)])
    }

    @Test func `with only 0x0c5b clear only 0x0c5b is advertised and answered`() {
        let lines = Lines()
        var stage = loggingStage(lines)
        _ = stage.fromController(commandsReply(0x83, octet22: 0x04))
        #expect(lines.all == [Self.advertisedLine])
        #expect(forwarded(&stage, packet(Self.eventMaskPage2Command)) == [packet(Self.eventMaskPage2Command)])
        #expect(stage.fromGuest(packet(Self.erroneousDataCommand)).toGuest == [packet(Self.erroneousDataReply)])
    }

    // MARK: - Tolerated 0x0c31

    private static let toleratedLine = "[bluetooth-hci] tolerated 0x0c31"

    @Test(arguments: [UInt8(0x05), 0x01])
    func `a rejected 0x0c31 becomes success with its ncmd kept`(ncmd: UInt8) {
        let lines = Lines()
        var stage = loggingStage(lines)
        #expect(stage.fromController(packet([0x04, 0x0f, 0x04, 0x01, ncmd, 0x31, 0x0c]))
            == [packet([0x04, 0x0e, 0x04, ncmd, 0x31, 0x0c, 0x00])])
        #expect(lines.all == [Self.toleratedLine])
    }

    @Test func `the capture holds the tolerated 0x0c31 success, not the rejection`() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try VPhoneBTSnoopWriter(url: url, now: { Date(timeIntervalSince1970: 0) })
        var stage = stage(capture: writer)
        _ = stage.fromController(packet([0x04, 0x0f, 0x04, 0x01, 0x05, 0x31, 0x0c]))
        stage.closeCapture()

        let expectedURL = temporaryURL()
        defer { try? FileManager.default.removeItem(at: expectedURL) }
        let expected = try VPhoneBTSnoopWriter(url: expectedURL, now: { Date(timeIntervalSince1970: 0) })
        try expected.record(packet([0x04, 0x0e, 0x04, 0x05, 0x31, 0x0c, 0x00]), direction: .received)
        expected.close()
        #expect(try Data(contentsOf: url) == Data(contentsOf: expectedURL))
    }

    @Test(arguments: [
        [UInt8]([0x04, 0x0f, 0x04, 0x00, 0x05, 0x31, 0x0c]),
        [0x04, 0x0f, 0x04, 0x02, 0x05, 0x31, 0x0c],
        [0x04, 0x0f, 0x04, 0x01, 0x01, 0x63, 0x0c],
        [0x04, 0x0e, 0x04, 0x01, 0x31, 0x0c, 0x00],
        // The rejection's bytes with another event code.
        [0x04, 0x0e, 0x04, 0x01, 0x05, 0x31, 0x0c],
    ])
    func `another status, opcode or event is not tolerated`(bytes: [UInt8]) {
        let lines = Lines()
        var stage = loggingStage(lines)
        #expect(stage.fromController(packet(bytes)) == [packet(bytes)])
        #expect(lines.all.isEmpty)
    }

    @Test func `reset forgets the HCI version`() {
        var stage = stage()
        _ = stage.fromController(versionReply(6))
        stage.reset()
        #expect(forwarded(&stage, packet(Self.eventMaskCommand)) == [packet(Self.eventMaskCommand)])
    }
}
