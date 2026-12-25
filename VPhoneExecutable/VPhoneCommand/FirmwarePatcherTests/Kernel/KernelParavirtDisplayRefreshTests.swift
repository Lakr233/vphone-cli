// KernelParavirtDisplayRefreshTests.swift — `kernel-cfw-display_promotion` on both
// ways the kernel walks the display's modes.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("kernel-cfw-display_promotion")
struct KernelParavirtDisplayRefreshTests {
    /// `createDisplayAttributes`, with the three loads of one mode in it.
    private func kernel(loads: [UInt32]) throws -> (kernel: KernelImageFixture, refresh: Int) {
        var kernel = KernelImageFixture()
        let name = kernel.string("createDisplayAttributes")
        let makeTiming = try kernel.function([
            0xD503_237F, // pacibsp
            0xD65F_0FFF, // retab
        ])
        var words: [UInt32] = [
            0xD503_237F, // pacibsp
            0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
            0xD503_201F, // nop
            0xD503_201F, // nop
            0xD503_201F, // nop
            0xAA14_03E0, // mov x0, x20
        ]
        words.replaceSubrange(2 ..< 5, with: loads)
        words += [
            0xD503_201F, // nop
            0xB400_0060, // cbz x0, error
            0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
            0xD65F_0FFF, // retab
            // error:
            0x1000_0000, // adr x0, #0
            0xD503_201F, // nop
            0xD420_0020, // brk #1
        ]
        let function = try kernel.function(words, strings: [10: name], calls: [6: makeTiming])
        return (kernel, function + 4 * 4)
    }

    /// Behind the mode up to cloudOS 26.7, at it on 27.2.
    private static let walks: [[UInt32]] = [
        [
            0x785F_82E1, // ldurh w1, [x23, #-8]
            0x785F_A2E2, // ldurh w2, [x23, #-6]
            0xB85F_C2E3, // ldur w3, [x23, #-4]
        ],
        [
            0x7940_02E1, // ldrh w1, [x23]
            0x7940_06E2, // ldrh w2, [x23, #2]
            0xB940_06E3, // ldr w3, [x23, #4]
        ],
    ]

    @Test(arguments: walks)
    func `the refresh rate becomes 120 Hz`(loads: [UInt32]) throws {
        let (kernel, refresh) = try kernel(loads: loads)
        let patcher = kernel.customFirmwarePatcher
        #expect(patcher.patchParavirtDisplayRefreshRate())
        #expect(patcher.patches.map(\.patchID) == ["kernel-cfw-display_promotion"])
        #expect(patcher.patches.map(\.fileOffset) == [refresh])
        // movz w3, #120, lsl #16
        #expect(patcher.patches.first?.patchedBytes == ARM64.encodeU32(0x52A0_0F03))
    }

    /// Three loads that are not width, height and the word behind them.
    private static let others: [[UInt32]] = [
        [
            0x7940_02E1, // ldrh w1, [x23]
            0x7940_06E2, // ldrh w2, [x23, #2]
            0xB940_0AE3, // ldr w3, [x23, #8]
        ],
        [
            0x7940_02E1, // ldrh w1, [x23]
            0x7940_06C2, // ldrh w2, [x22, #2]
            0xB940_06E3, // ldr w3, [x23, #4]
        ],
    ]

    @Test(arguments: others)
    func `another structure is refused`(loads: [UInt32]) throws {
        let patcher = try kernel(loads: loads).kernel.customFirmwarePatcher
        #expect(!patcher.patchParavirtDisplayRefreshRate())
        #expect(patcher.patches.isEmpty)
    }
}
