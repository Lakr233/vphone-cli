@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("AppleFSCompression LZ4 decmpfs fallback")
struct DyldSharedCacheAFSCLZ4FallbackTests {
    typealias Patcher = DyldSharedCacheAFSCLZ4FallbackPatcher

    let base2701: UInt64 = 0x2_53DE_F7F0
    let site1Index2701 = 44
    let fallbackIndex2701 = 45
    let site2Index2701 = 61

    /// Frozen from `_CreateStreamCompressorQueueWithOptions` (`0x253def7f0..0x253def8e8`)
    /// in `AppleFSCompression`, iOS 27.0.1 (`24A446`).
    func fixture2701() -> Data {
        let words: [UInt32] = [
            0x9100_6261, 0x9100_7262, 0x9400_11D6, 0x3400_0500,
            0xB841_C269, 0xB85A_43A8, 0x7140_413F, 0x5400_06A1,
            0x1100_0500, 0xB900_1260, 0x9100_6261, 0x9100_7262,
            0x9400_11CC, 0xB85A_43A8, 0xB940_1269, 0xD100_83FF,
            0xA901_27E8, 0xD000_0028, 0x912D_D908, 0x5280_1509,
            0xA900_27E8, 0xD011_2600, 0x9109_6000, 0x1400_0012,
            0xD100_83FF, 0xD000_0028, 0x912D_D908, 0x5280_13C9,
            0xA900_D7E9, 0xF900_03E8, 0xD011_2600, 0x9108_E000,
            0x1400_0009, 0xD100_83FF, 0xA901_57F6, 0xD000_0028,
            0x912D_D908, 0x5280_1309, 0xA900_27E8, 0xD011_2600,
            0x9108_6000, 0x9400_03A1, 0x9100_83FF, 0xB940_1268,
            0x3500_00E8, 0x5280_0108, 0xB900_1268, 0x9100_6261,
            0x9100_7262, 0x5280_0100, 0x9400_11A6, 0xB940_1A68,
            0x3900_8268, 0xD011_2601, 0x910E_E021, 0xAA14_03E0,
            0x5280_0002, 0x9400_049E, 0x3901_6260, 0x17FF_FF33,
            0xB900_1268, 0x34FF_FE08, 0x17FF_FFF5,
        ]
        return words.reduce(into: Data()) { $0 += ARM64.encodeU32($1) }
    }

    let base272: UInt64 = 0x2_615D_2FC0
    let site1Index272 = 46
    let fallbackIndex272 = 47
    let site2Index272 = 64

    /// Frozen from `_CreateStreamCompressorQueueWithOptions` (`0x2615d2fc0..0x2615d30c4`)
    /// in the 27.2 `AppleFSCompression` build (`26B131`), where `get_compression_info`
    /// takes an additional `mov w3, #0x1` flag argument.
    func fixture272() -> Data {
        let words: [UInt32] = [
            0x9100_6261, 0x9100_7262, 0x5280_0023, 0x9400_1837,
            0x3400_0520, 0xB841_C269, 0xB85A_43A8, 0x7140_413F,
            0x5400_06E1, 0x1100_0500, 0xB900_1260, 0x9100_6261,
            0x9100_7262, 0x5280_0023, 0x9400_182C, 0xB85A_43A8,
            0xB940_1269, 0xD100_83FF, 0xA901_27E8, 0x5280_1508,
            0xF000_0029, 0x9139_C929, 0xA900_23E9, 0xD006_8E80,
            0x9134_4000, 0x1400_0012, 0xD100_83FF, 0x5280_13C8,
            0xF000_0029, 0x9139_C929, 0xA900_D7E8, 0xF900_03E9,
            0xD006_8E80, 0x9133_C000, 0x1400_0009, 0xD100_83FF,
            0xA901_57F6, 0x5280_1308, 0xF000_0029, 0x9139_C929,
            0xA900_23E9, 0xD006_8E80, 0x9133_4000, 0x9400_0A37,
            0x9100_83FF, 0xB940_1268, 0x3500_0108, 0x5280_0108,
            0xB900_1268, 0x9100_6261, 0x9100_7262, 0x5280_0100,
            0x5280_0023, 0x9400_1805, 0xB940_1A68, 0x3900_8268,
            0xD006_8E81, 0x9139_C021, 0xAA14_03E0, 0x5280_0002,
            0x9400_0B33, 0x3901_6260, 0x17FF_FF30, 0xB900_1268,
            0x34FF_FDE8, 0x17FF_FFF5,
        ]
        return words.reduce(into: Data()) { $0 += ARM64.encodeU32($1) }
    }

    func replace(_ code: inout Data, _ index: Int, _ word: Data?) throws {
        let word = try #require(word)
        code.replaceSubrange(index * 4 ..< index * 4 + 4, with: word)
    }

    func site(_ bytes: Data, at base: UInt64) throws -> Patcher.Site {
        try Patcher.findSite(in: ARM64Disassembler().disassemble(bytes, at: base))
    }

    @Test func `finds both LZ4 fallback gates in iOS 27.0.1 and accepts its own output`() throws {
        let code = fixture2701()
        let found = try site(code, at: base2701)
        let expectedSite1 = base2701 + UInt64(site1Index2701 * 4)
        let expectedFallback = base2701 + UInt64(fallbackIndex2701 * 4)
        let expectedSite2 = base2701 + UInt64(site2Index2701 * 4)

        #expect(found.checkZeroGateAddress == expectedSite1)
        #expect(found.fallbackAddress == expectedFallback)
        #expect(found.multiChunkGateAddress == expectedSite2)
        #expect(!found.alreadyPatched)

        let disassembler = ARM64Disassembler()
        let decodedSite1 = try #require(disassembler.disassembleOne(found.checkZeroReplacement, at: expectedSite1))
        #expect(decodedSite1.mnemonic == "cbnz")
        #expect(decodedSite1.detail?.operands.count == 2)
        #expect(decodedSite1.detail?.operands[0].reg == .w(8))
        #expect(UInt64(bitPattern: decodedSite1.detail?.operands[1].imm ?? 0) == expectedSite2)

        let decodedSite2 = try #require(disassembler.disassembleOne(found.multiChunkReplacement, at: expectedSite2))
        #expect(decodedSite2.mnemonic == "tbnz")
        #expect(decodedSite2.detail?.operands.count == 3)
        #expect(decodedSite2.detail?.operands[0].reg == .w(8))
        #expect(decodedSite2.detail?.operands[1].imm == 4)
        #expect(UInt64(bitPattern: decodedSite2.detail?.operands[2].imm ?? 0) == expectedFallback)

        var patched = code
        try replace(&patched, site1Index2701, found.checkZeroReplacement)
        try replace(&patched, site2Index2701, found.multiChunkReplacement)

        let again = try site(patched, at: base2701)
        #expect(again == Patcher.Site(
            checkZeroGateAddress: expectedSite1,
            multiChunkGateAddress: expectedSite2,
            fallbackAddress: expectedFallback,
            checkZeroReplacement: found.checkZeroReplacement,
            multiChunkReplacement: found.multiChunkReplacement,
            alreadyPatched: true,
        ))
    }

    @Test func `accepts the 4-argument 27.2 get_compression_info call shape`() throws {
        let code = fixture272()
        let found = try site(code, at: base272)
        #expect(found.checkZeroGateAddress == base272 + UInt64(site1Index272 * 4))
        #expect(found.fallbackAddress == base272 + UInt64(fallbackIndex272 * 4))
        #expect(found.multiChunkGateAddress == base272 + UInt64(site2Index272 * 4))
        #expect(!found.alreadyPatched)

        var patched = code
        try replace(&patched, site1Index272, found.checkZeroReplacement)
        try replace(&patched, site2Index272, found.multiChunkReplacement)
        let again = try site(patched, at: base272)
        #expect(again.alreadyPatched)
        #expect(again.checkZeroGateAddress == found.checkZeroGateAddress)
        #expect(again.multiChunkGateAddress == found.multiChunkGateAddress)
    }

    @Test func `rejects half-patched gates and structural lookalikes`() throws {
        let code = fixture2701()
        let found = try site(code, at: base2701)

        // Half-patched site 1 without site 2 must fail rather than re-patch or skip.
        var halfSite1 = code
        try replace(&halfSite1, site1Index2701, found.checkZeroReplacement)
        #expect(throws: (any Error).self) { try site(halfSite1, at: base2701) }

        // Half-patched site 2 without site 1 must also fail.
        var halfSite2 = code
        try replace(&halfSite2, site2Index2701, found.multiChunkReplacement)
        #expect(throws: (any Error).self) { try site(halfSite2, at: base2701) }

        // Wrong default compression type in fallback (`mov w0, #16` instead of `#8`).
        var wrongDefault = code
        try replace(&wrongDefault, 49, ARM64Encoder.encodeMovzW(rd: 0, imm16: 16))
        #expect(throws: (any Error).self) { try site(wrongDefault, at: base2701) }

        // Wrong register tested at site 2 (`cbz w9, fallback` instead of `w8`).
        var wrongRegister = code
        try replace(&wrongRegister, site2Index2701, ARM64Encoder.encodeCompareBranch(
            nonzero: false,
            register: 9,
            from: Int(base2701) + site2Index2701 * 4,
            to: Int(base2701) + fallbackIndex2701 * 4,
        ))
        #expect(throws: (any Error).self) { try site(wrongRegister, at: base2701) }

        // `evenStore` not reached by any `b.ne` in the function.
        var unreferencedEvenStore = code
        try replace(&unreferencedEvenStore, 7, ARM64.nop)
        #expect(throws: (any Error).self) { try site(unreferencedEvenStore, at: base2701) }

        // Fallback `bl` calling an unrelated helper that is never called elsewhere in the function.
        var isolatedCallee = code
        try replace(&isolatedCallee, 50, ARM64Encoder.encodeBL(
            from: Int(base2701) + 50 * 4,
            to: Int(base2701) + 0x4000,
        ))
        #expect(throws: (any Error).self) { try site(isolatedCallee, at: base2701) }

        // Two matching copies in the same function body are ambiguous.
        let duplicate = code + code
        #expect(throws: (any Error).self) { try site(duplicate, at: base2701) }
    }
}
