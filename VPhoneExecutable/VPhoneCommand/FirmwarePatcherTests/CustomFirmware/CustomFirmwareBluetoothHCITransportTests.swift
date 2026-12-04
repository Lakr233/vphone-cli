import CryptoKit
@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

private typealias HCI = CustomFirmwareBluetoothHCITransport

/// A signed Mach-O whose __text holds the chipset-construction run (one per
/// entry of `runs`, each with that chipset constant) and a sister
/// `mov w1, #0xbb8; bl <target>` pair.
private struct HCIFixture {
    var data: Data
    let textOffset = 0x200
    let textAddress: UInt64 = 0x100004000
    static let signatureOffset = 0xA00
    static let hashOffset = signatureOffset + 0x80

    func runOffset(_ index: Int) -> Int { textOffset + index * 32 }
    /// File offset of instruction 2 of run `index`.
    func siteOffset(_ index: Int = 0) -> Int { runOffset(index) + 4 }

    init(runs: [UInt16] = [0x1770], sisterCallsSameTarget: Bool = true, includeRun: Bool = true) {
        var bytes = Data(count: 0xB00)
        func put(_ value: UInt32, _ at: Int) { bytes.replaceSubrange(at..<at + 4, with: ARM64.encodeU32(value)) }
        func put64(_ value: UInt64, _ at: Int) {
            put(UInt32(truncatingIfNeeded: value), at); put(UInt32(truncatingIfNeeded: value >> 32), at + 4)
        }
        func name(_ value: String, _ at: Int) { bytes.replaceSubrange(at..<at + value.utf8.count, with: Data(value.utf8)) }
        func big(_ value: UInt32, _ at: Int) { put(value.byteSwapped, at) }
        func place(_ word: Data?, _ at: Int) {
            bytes.replaceSubrange(at..<at + 4, with: word!)
        }
        put(0xFEED_FACF, 0); put(0x0100_000C, 4); put(2, 12); put(3, 16); put(192, 20)
        put(0x19, 32); put(152, 36); name("__TEXT", 40)
        put64(textAddress - UInt64(textOffset), 56); put64(0xA00, 64); put64(0xA00, 80); put(1, 96)
        name("__text", 104); name("__TEXT", 120); put64(textAddress, 136)
        put64(0x200, 144); put(UInt32(textOffset), 152)
        put(2, 184); put(24, 188); put(0x800, 192); put(0, 196); put(0x850, 200); put(0x10, 204)
        put(0x1D, 208); put(16, 212); put(UInt32(Self.signatureOffset), 216); put(0x100, 220)

        let target = textOffset + 40 * 4, other = textOffset + 41 * 4
        for index in 0..<0x80 { place(ARM64.nop, textOffset + index * 4) }
        place(ARM64.ret, target); place(ARM64.ret, other)
        if includeRun {
            for (n, chipset) in runs.enumerated() {
                let base = textOffset + n * 32
                place(ARM64Encoder.encodeMovX(rd: 21, rm: 0), base)
                place(ARM64Encoder.encodeMovzW(rd: 1, imm16: chipset), base + 4)
                place(ARM64Encoder.encodeBL(from: base + 8, to: target), base + 8)
                place(ARM64Encoder.encodeADRP(rd: 8, pc: textAddress + UInt64(base + 12 - textOffset),
                                              target: textAddress + 0x1000), base + 12)
                place(ARM64Encoder.encodeStrXUnsignedOffset(rt: 21, rn: 8, offset: 0x7B8), base + 16)
            }
        }
        let sister = textOffset + 24 * 4
        place(ARM64Encoder.encodeMovzW(rd: 1, imm16: 0xBB8), sister)
        place(ARM64Encoder.encodeBL(from: sister + 4, to: sisterCallsSameTarget ? target : other), sister + 4)

        big(0xFADE0CC0, 0xA00); big(0x100, 0xA04); big(1, 0xA08); big(0, 0xA0C); big(0x20, 0xA10)
        big(0xFADE0C02, 0xA20); big(0x80, 0xA24); big(0x20001, 0xA28)
        big(0x60, 0xA30); big(44, 0xA34); big(1, 0xA3C); big(0xA00, 0xA40)
        bytes[0xA44] = 32; bytes[0xA45] = 2; bytes[0xA47] = 12
        name("com.apple.bluetoothd", 0xA4C)
        bytes.replaceSubrange(Self.hashOffset..<Self.hashOffset + 32, with: Data(SHA256.hash(data: bytes.prefix(0xA00))))
        data = bytes
    }

    static func storedHash(_ data: Data) -> Data { data.subdata(in: hashOffset..<hashOffset + 32) }
    static func recomputedHash(_ data: Data) -> Data { Data(SHA256.hash(data: data.prefix(0xA00))) }
}

struct CustomFirmwareBluetoothHCITransportTests {
    @Test func `Stock run patches exactly one word and re-attests its page`() throws {
        var fixture = HCIFixture()
        let original = fixture.data
        let report = try HCI.patch(&fixture.data)
        #expect(report.outcome == .patched && report.records.count == 1)
        let movzZero = try #require(ARM64Encoder.encodeMovzW(rd: 1, imm16: 0))
        let changed = stride(from: 0, to: HCIFixture.signatureOffset, by: 4).filter {
            original.subdata(in: $0..<$0 + 4) != fixture.data.subdata(in: $0..<$0 + 4)
        }
        #expect(changed == [fixture.siteOffset()])
        #expect(fixture.data.subdata(in: fixture.siteOffset()..<fixture.siteOffset() + 4) == movzZero)
        #expect(HCIFixture.storedHash(fixture.data) == HCIFixture.recomputedHash(fixture.data))
        #expect(HCIFixture.storedHash(fixture.data) != HCIFixture.storedHash(original))
    }

    @Test func `A patched file is reported already patched and left identical`() throws {
        var fixture = HCIFixture()
        try HCI.patch(&fixture.data)
        let once = fixture.data
        #expect(try HCI.patch(&fixture.data).outcome == .alreadyPatched)
        #expect(fixture.data == once)
    }

    @Test func `No run is absent and leaves the bytes identical`() throws {
        var fixture = HCIFixture(includeRun: false)
        let before = fixture.data
        #expect(try HCI.patch(&fixture.data).outcome == .absent)
        #expect(fixture.data == before)
    }

    @Test func `requireSite throws siteAbsent for a file with no site`() {
        let fixture = HCIFixture(includeRun: false)
        #expect(throws: CustomFirmwareBluetoothTransportError.self) {
            try HCI.requireSite(fixture.data)
        }
    }

    @Test func `requireSite passes a stock file and an already patched one`() throws {
        var fixture = HCIFixture()
        try HCI.requireSite(fixture.data)
        try HCI.patch(&fixture.data)
        try HCI.requireSite(fixture.data)
    }

    @Test func `requireSite error text names the unsupported build`() {
        let text = CustomFirmwareBluetoothTransportError.siteAbsent.description
        #expect(text.contains("24A446"))
        #expect(text.contains("system-bluetoothd-exp-hci_transport"))
    }

    @Test func `A bl target that differs from the 0xbb8 call is absent`() throws {
        var fixture = HCIFixture(sisterCallsSameTarget: false)
        let before = fixture.data
        #expect(try HCI.patch(&fixture.data).outcome == .absent)
        #expect(fixture.data == before)
    }

    @Test func `A duplicated run refuses and leaves the bytes identical`() throws {
        var fixture = HCIFixture(runs: [0x1770, 0x1770])
        let before = fixture.data
        #expect(throws: PatcherError.self) { try HCI.patch(&fixture.data) }
        #expect(fixture.data == before)
    }

    @Test func `A pre-patch and a post-patch run together refuse`() throws {
        var fixture = HCIFixture(runs: [0x1770, 0])
        let before = fixture.data
        #expect(throws: PatcherError.self) { try HCI.patch(&fixture.data) }
        #expect(fixture.data == before)
    }

    @Test func `Dry run reports wouldPatch and leaves the bytes identical`() throws {
        var fixture = HCIFixture()
        let before = fixture.data
        #expect(try HCI.patch(&fixture.data, dryRun: true).outcome == .wouldPatch)
        #expect(fixture.data == before)
    }

    @Test func `Patching a file on disk matches the in-memory result`() throws {
        let fixture = HCIFixture()
        var expected = fixture.data
        try HCI.patch(&expected)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("bluetoothd-hci-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try fixture.data.write(to: url)
        #expect(try HCI.patch(at: url).outcome == .patched)
        #expect(try Data(contentsOf: url) == expected)
    }
}
