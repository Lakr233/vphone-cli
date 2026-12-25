// KernelSyscallmaskTests.swift — `kernel-boot-syscallmask` on Sandbox's mask functions.
//
// The three functions have the shape the cloudOS 26.1 to 27.2 kernels share. A leaf
// without a frame follows the wrapper, as it does there: the finder used to take
// that function's branch for the wrapper's own.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("kernel-boot-syscallmask")
struct KernelSyscallmaskTests {
    private struct Site {
        var kernel: KernelImageFixture
        var argument: Int
    }

    private static let record = "kernel-boot-syscallmask.null_mask"

    /// `argument` is the word before the epilogue that hands on the mask.
    private func site(argument: UInt32 = 0xAA13_03E2, setterChecksNull: Bool = true) throws -> Site {
        var kernel = KernelImageFixture()
        let unix = kernel.string("failed to apply unix syscall mask")
        let mach = kernel.string("failed to apply mach trap mask")
        let mig = kernel.string("failed to apply kernel MIG routine mask")
        let requireReadOnly = try kernel.function([
            0xD503_237F, // pacibsp
            0xD65F_0FFF, // retab
        ])
        var setterWords: [UInt32] = [
            0xD503_237F, // pacibsp
            0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
            0x7100_083F, // cmp w1, #2
            0x5400_01A0, // b.eq mig
            0x7100_043F, // cmp w1, #1
            0x5400_00C0, // b.eq mach
            0xB400_0062, // cbz x2, unixStore
            0xF108_C07F, // cmp x3, #0x230
            0x5400_01C1, // b.ne bad
            // unixStore:
            0xF900_0C02, // str x2, [x0, #0x18]
            0x1400_000A, // b good
            // mach:
            0xB400_0062, // cbz x2, machStore
            0xF102_007F, // cmp x3, #0x80
            0x5400_0121, // b.ne bad
            // machStore:
            0xF900_1002, // str x2, [x0, #0x20]
            0x1400_0005, // b good
            // mig:
            0xB400_0062, // cbz x2, migStore
            0xF116_807F, // cmp x3, #0x5a0
            0x5400_0081, // b.ne bad
            // migStore:
            0xF900_1402, // str x2, [x0, #0x28]
            // good:
            0x5280_0000, // mov w0, #0
            0x1400_0002, // b out
            // bad:
            0x5280_02C0, // mov w0, #22
            // out:
            0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
            0xD65F_0FFF, // retab
        ]
        if !setterChecksNull {
            setterWords[6] = 0xD503_201F
        }
        let setter = try kernel.function(setterWords)
        let wrapper = try kernel.function([
            0xD503_237F, // pacibsp
            0xA9BD_57F6, // stp x22, x21, [sp, #-0x30]!
            0xA901_4FF4, // stp x20, x19, [sp, #0x10]
            0xA902_7BFD, // stp x29, x30, [sp, #0x20]
            0xAA02_03F3, // mov x19, x2
            0xAA01_03F4, // mov x20, x1
            0xAA00_03F5, // mov x21, x0
            0xB400_0042, // cbz x2, length
            0xD503_201F, // bl <requireReadOnly>
            // length:
            0x5280_4603, // mov w3, #0x230
            0xAA15_03E0, // mov x0, x21
            0xAA14_03E1, // mov x1, x20
            0xAA13_03E2, // mov x2, x19
            0xA942_7BFD, // ldp x29, x30, [sp, #0x20]
            0xA941_4FF4, // ldp x20, x19, [sp, #0x10]
            0xA8C3_57F6, // ldp x22, x21, [sp], #0x30
            0xD503_23FF, // autibsp
            0xCA1E_07D0, // eor x16, x30, x30, lsl #1
            0xB6F0_0050, // tbz x16, #62, go
            0xD438_8E20, // brk #0xc471
            // go:
            0xD503_201F, // b <setter>
        ], calls: [8: requireReadOnly], jumps: [20: setter])
        kernel.write(ARM64.encodeU32(argument), at: wrapper + 12 * 4)
        // The neighbour that has no prologue, and the next one that has.
        try kernel.function([
            0xAA02_03E0, // mov x0, x2
            0xD503_201F, // b <requireReadOnly>
        ], jumps: [1: requireReadOnly])
        try kernel.function([
            0xD503_237F, // pacibsp
            0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
            0xAA00_03F3, // mov x19, x0
            0xF940_0A62, // ldr x2, [x19, #0x10]
            0x5280_0001, // mov w1, #0
            0xAA14_03E0, // mov x0, x20
            0xD503_201F, // bl <wrapper>
            0x3500_01A0, // cbnz w0, unixError
            0xF940_0E62, // ldr x2, [x19, #0x18]
            0x5280_0021, // mov w1, #1
            0xAA14_03E0, // mov x0, x20
            0xD503_201F, // bl <wrapper>
            0x3500_0160, // cbnz w0, machError
            0xF940_1262, // ldr x2, [x19, #0x20]
            0x5280_0041, // mov w1, #2
            0xAA14_03E0, // mov x0, x20
            0xD503_201F, // bl <wrapper>
            0x3500_0120, // cbnz w0, migError
            0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
            0xD65F_0FFF, // retab
            // unixError:
            0x1000_0000, // adrp x0, <unix>
            0xD503_201F, // add x0, x0, <unix>
            0xD420_0020, // brk #1
            // machError:
            0x1000_0000, // adrp x0, <mach>
            0xD503_201F, // add x0, x0, <mach>
            0xD420_0020, // brk #1
            // migError:
            0x1000_0000, // adrp x0, <mig>
            0xD503_201F, // add x0, x0, <mig>
            0xD420_0020, // brk #1
        ], strings: [20: unix, 23: mach, 26: mig], calls: [6: wrapper, 11: wrapper, 16: wrapper])
        return Site(kernel: kernel, argument: wrapper + 12 * 4)
    }

    @Test func `the setter gets no mask and nothing else changes`() throws {
        let site = try site()
        let patcher = site.kernel.customFirmwarePatcher
        #expect(patcher.patchSyscallmaskApplyToProc())
        #expect(patcher.patches.map(\.patchID) == [Self.record])
        #expect(patcher.patches.map(\.fileOffset) == [site.argument])
        var expected = site.kernel.image
        // mov x2, #0
        expected.replaceSubrange(site.argument ..< site.argument + 4, with: ARM64.encodeU32(0xD280_0002))
        #expect(patcher.patchedData == expected)
    }

    @Test func `a kernel that hands over no mask is in place`() throws {
        let patcher = try site(argument: 0xD280_0002).kernel.customFirmwarePatcher
        #expect(patcher.patchSyscallmaskApplyToProc())
        #expect(patcher.patches.isEmpty)
        #expect(patcher.patchesInPlace == ["kernel-boot-syscallmask"])
    }

    @Test func `another argument than the kept mask is refused`() throws {
        // mov x2, x20
        let patcher = try site(argument: 0xAA14_03E2).kernel.customFirmwarePatcher
        #expect(!patcher.patchSyscallmaskApplyToProc())
        #expect(patcher.patches.isEmpty)
        #expect(patcher.patchesInPlace.isEmpty)
    }

    @Test func `a setter that does not take NULL for each kind is refused`() throws {
        let patcher = try site(setterChecksNull: false).kernel.customFirmwarePatcher
        #expect(!patcher.patchSyscallmaskApplyToProc())
        #expect(patcher.patches.isEmpty)
    }
}
