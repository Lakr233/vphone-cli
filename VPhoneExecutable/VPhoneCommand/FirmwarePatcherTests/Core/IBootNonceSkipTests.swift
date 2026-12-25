// IBootNonceSkipTests.swift — `ibss-boot-skip_generate_nonce`.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("ibss-boot-skip_generate_nonce")
struct IBootNonceSkipTests {
    private static let stringOffset = 0x200

    /// Code that reads boot-nonce and makes a new one when asked to, `copies` times.
    /// `reference` starts the structure around the string when it lies before it.
    private static func image(test: [UInt32] = [0x3600_0100], copies: Int = 1, reference: Int = stringOffset) throws -> Data {
        var code = Data()
        for _ in 0 ..< copies {
            try code.append(#require(ARM64Encoder.encodeADRP(rd: 0, pc: UInt64(code.count), target: UInt64(reference))))
            try code.append(#require(ARM64Encoder.encodeAddImm12(rd: 0, rn: 0, imm12: UInt32(reference & 0xFFF))))
            for word in test + [
                0x5280_0000, // mov w0, #0
                0x9400_0010, // bl generate_nonce
                0xD503_201F, // nop
            ] {
                code.append(ARM64.encodeU32(word))
            }
        }
        var image = code + Data(count: 0x400 - code.count)
        image.replaceSubrange(stringOffset ..< stringOffset + 10, with: Data("boot-nonce".utf8))
        return image
    }

    private static func records(_ image: Data, enabled: Bool = true) throws -> [PatchRecord] {
        let patcher = IBootCustomFirmwarePatcher(data: image, mode: .ibss, verbose: false)
        let identifier = IBootCustomFirmwarePatcher.nonceSkipPatch
        patcher.gate = VPhonePatchGate(declared: [identifier], enabled: enabled ? [identifier] : [])
        _ = patcher.patchSkipGenerateNonce()
        return patcher.patches
    }

    // tbz w0, #0, +0x20 and tbnz w0, #0, +0x20
    @Test(arguments: [0x3600_0100, 0x3700_0100] as [UInt32], [stringOffset, stringOffset - 16])
    func `goes to where no nonce is made`(test: UInt32, reference: Int) throws {
        let records = try Self.records(Self.image(test: [test], reference: reference))
        #expect(records.map(\.fileOffset) == [8])
        #expect(try records.first?.patchedBytes == #require(ARM64Encoder.encodeB(from: 8, to: 0x28)))
    }

    @Test func `a machine that blocks it keeps the branch`() throws {
        #expect(try Self.records(Self.image(), enabled: false).isEmpty)
    }

    @Test func `two places are none`() throws {
        #expect(try Self.records(Self.image(copies: 2)).isEmpty)
    }

    @Test(arguments: [
        [0x3608_0100], // tbz w0, #1, +0x20
        [0x3600_0101], // tbz w1, #0, +0x20
        [0x3600_0100, 0xD503_201F], // tbz w0, #0, +0x20 ; nop
    ] as [[UInt32]])
    func `another test is not the one`(test: [UInt32]) throws {
        #expect(try Self.records(Self.image(test: test)).isEmpty)
    }
}
