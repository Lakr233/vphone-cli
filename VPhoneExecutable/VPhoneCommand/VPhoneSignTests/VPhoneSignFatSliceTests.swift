//
//  VPhoneSignFatSliceTests.swift
//  vphone-cli
//
//  Created by Phineas Guo on 2026/11/01.
//

import Foundation
import MachO
import Testing
@testable import VPhoneSign

@Suite("32-bit-header ARM slices in universal binaries")
struct VPhoneSignFatSliceTests {
    /// A preserved slice kind, in each position of a two-slice fat file.
    struct Case: CustomTestStringConvertible, Sendable {
        let name: String
        let cpuType: Int32
        let legacyFirst: Bool
        var testDescription: String { "\(name), \(legacyFirst ? "first" : "last")" }
        var image: Data { VPhoneSignFatSliceTests.thin32(cpuType) }
    }

    /// The slice kinds the signer preserves, which `lipo` names `armv7` and `arm64_32`.
    static let legacyCPUTypes = [CPU_TYPE_ARM, CPU_TYPE_ARM64_32]

    static let cases = legacyCPUTypes.flatMap { cpu in
        [false, true].map { Case(name: cpu == CPU_TYPE_ARM ? "armv7" : "arm64_32", cpuType: cpu, legacyFirst: $0) }
    }

    @Test(arguments: VPhoneSignFatSliceTests.cases, [VPhoneSignOptions.Style.ldid, .appleAdHoc])
    func `mixed legacy and arm64 files preserve the legacy slice and sign arm64`(
        slice: Case,
        style: VPhoneSignOptions.Style,
    ) throws {
        let arm64 = try Data(contentsOf: VPhoneSignFixtures.url("hello-arm64"))
        let legacy = slice.image
        let images = slice.legacyFirst ? [legacy, arm64] : [arm64, legacy]
        let input = Self.fat(images)
        let options = VPhoneSignOptions(identifier: "mixed", mergesExisting: true, style: style)

        let signed = try VPhoneSigner.sign(input, options: options)
        // lipo independently checks the table and extracts both slices.
        let directory = try VPhoneSignFixtures.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("mixed")
        let extracted = directory.appendingPathComponent("arm64")
        let preserved = directory.appendingPathComponent(slice.name)
        try signed.write(to: file)
        let info = try VPhoneSignFixtures.run(URL(fileURLWithPath: "/usr/bin/lipo"), ["-archs", file.path])
        #expect(info.status == 0, "\(info.error)")
        let expectedArchitectures = slice.legacyFirst ? "\(slice.name) arm64" : "arm64 \(slice.name)"
        #expect(String(decoding: info.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == expectedArchitectures)
        let extract = try VPhoneSignFixtures.run(
            URL(fileURLWithPath: "/usr/bin/lipo"),
            [file.path, "-thin", "arm64", "-output", extracted.path],
        )
        #expect(extract.status == 0, "\(extract.error)")
        #expect(try Data(contentsOf: extracted) == VPhoneSigner.sign(arm64, options: options))
        let extractLegacy = try VPhoneSignFixtures.run(
            URL(fileURLWithPath: "/usr/bin/lipo"),
            [file.path, "-thin", slice.name, "-output", preserved.path],
        )
        #expect(extractLegacy.status == 0, "\(extractLegacy.error)")
        #expect(try Data(contentsOf: preserved) == legacy)
        #expect(try VPhoneSignBlobs(fileAt: extracted).slices[0][0] != nil)
        #expect(try VPhoneSigner.sign(signed, options: options) == signed)
    }

    @Test(arguments: VPhoneSignFatSliceTests.legacyCPUTypes)
    func `thin and fat files holding only 32-bit-header slices are refused`(cpuType: Int32) throws {
        let legacy = Self.thin32(cpuType)
        for input in [legacy, Self.fat([legacy])] {
            Self.expectUnsupported(input)
        }
    }

    @Test
    func `a fat file mixing only armv7 and arm64_32 slices is refused`() {
        Self.expectUnsupported(Self.fat([Self.thin32(CPU_TYPE_ARM), Self.thin32(CPU_TYPE_ARM64_32)]))
    }

    @Test
    func `a 32-bit x86 slice in a fat file is refused as unsupported`() throws {
        let arm64 = try Data(contentsOf: VPhoneSignFixtures.url("hello-arm64"))
        Self.expectUnsupported(Self.fat([Self.thin32(CPU_TYPE_X86), arm64]))
    }

    @Test(arguments: VPhoneSignFatSliceTests.legacyCPUTypes)
    func `an out of bounds legacy slice is still refused`(cpuType: Int32) throws {
        let arm64 = try Data(contentsOf: VPhoneSignFixtures.url("hello-arm64"))
        var input = Self.fat([Self.thin32(cpuType), arm64])
        // First fat_arch.size, deliberately extending beyond the whole file.
        input.replaceSubrange(20 ..< 24, with: [0xFF, 0xFF, 0xFF, 0xFF])
        #expect(throws: VPhoneSignError.self) {
            try VPhoneSigner.sign(input, options: .init(identifier: "bad"))
        }
    }

    @Test(arguments: VPhoneSignFatSliceTests.legacyCPUTypes)
    func `unknown and inconsistent legacy headers are refused`(cpuType: Int32) throws {
        let arm64 = try Data(contentsOf: VPhoneSignFixtures.url("hello-arm64"))
        let legacy = Self.thin32(cpuType)
        var wrongCPU = legacy
        wrongCPU.storeLittleEndian(UInt32(CPU_TYPE_X86), at: 4)
        var wrongMagic = legacy
        wrongMagic.storeLittleEndian(MH_MAGIC_64, at: 0)
        var badCommands = legacy
        badCommands.storeLittleEndian(UInt32.max, at: 20)
        for image in [Data(legacy.prefix(12)), wrongCPU, wrongMagic, badCommands] {
            var input = Self.fat([image, arm64])
            // The container claims the legacy cputype even when the embedded header does not.
            input.replaceSubrange(8 ..< 12, with: Self.bigEndianBytes(UInt32(bitPattern: cpuType)))
            #expect(throws: VPhoneSignError.self) {
                try VPhoneSigner.sign(input, options: .init(identifier: "bad"))
            }
        }
        // The container and the embedded header disagree about the subtype.
        var subtypeMismatch = Self.fat([legacy, arm64])
        subtypeMismatch.replaceSubrange(12 ..< 16, with: Self.bigEndianBytes(0x7F))
        #expect(throws: VPhoneSignError.self) {
            try VPhoneSigner.sign(subtypeMismatch, options: .init(identifier: "bad"))
        }
    }

    /// Signing `input` fails with `unsupportedSlice` and nothing else.
    static func expectUnsupported(_ input: Data) {
        do {
            _ = try VPhoneSigner.sign(input, options: .init(identifier: "legacy"))
            Issue.record("signing succeeded")
        } catch let error as VPhoneSignError {
            if case .unsupportedSlice = error { return }
            Issue.record("expected unsupportedSlice, got \(error)")
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    // MARK: - Container fixtures

    /// A synthetic 32-bit-header image with an opaque old signature to
    /// preserve. It is never signed or executed; the retained arm64 is a real
    /// fixture.
    static func thin32(_ cpuType: Int32) -> Data {
        let subtype: UInt32 = switch cpuType {
        case CPU_TYPE_ARM: UInt32(CPU_SUBTYPE_ARM_V7)
        case CPU_TYPE_ARM64_32: UInt32(CPU_SUBTYPE_ARM64_32_V8)
        default: UInt32(CPU_SUBTYPE_X86_ALL)
        }
        var image = Data()
        for word: UInt32 in [MH_MAGIC, UInt32(bitPattern: cpuType), subtype, UInt32(MH_BUNDLE), 1, 16, 0] {
            withUnsafeBytes(of: word.littleEndian) { image.append(contentsOf: $0) }
        }
        for word: UInt32 in [UInt32(LC_CODE_SIGNATURE), 16, 44, 12] {
            withUnsafeBytes(of: word.littleEndian) { image.append(contentsOf: $0) }
        }
        image.append(Data("oldSignature".utf8))
        return image
    }

    private static func bigEndianBytes(_ word: UInt32) -> [UInt8] {
        withUnsafeBytes(of: word.bigEndian) { Array($0) }
    }

    static func fat(_ images: [Data]) -> Data {
        var header = Data()
        header.appendBigEndian(FAT_MAGIC)
        header.appendBigEndian(UInt32(images.count))
        var body = Data()
        let headerSize = 8 + images.count * MemoryLayout<fat_arch>.size
        for image in images {
            let cpu: UInt32 = image.littleEndianValue(at: 4)
            // 64-bit slices are page aligned to 16 KiB, 32-bit-header ones to 4 KiB.
            let alignment: UInt32 = cpu & UInt32(CPU_ARCH_ABI64) != 0 ? 14 : 12
            let offset = (headerSize + body.count).aligned(to: 1 << Int(alignment))
            body.append(Data(count: offset - headerSize - body.count))
            body.append(image)
            let subtype: UInt32 = image.littleEndianValue(at: 8)
            for field in [cpu, subtype, UInt32(offset), UInt32(image.count), alignment] {
                header.appendBigEndian(field)
            }
        }
        return header + body
    }
}
