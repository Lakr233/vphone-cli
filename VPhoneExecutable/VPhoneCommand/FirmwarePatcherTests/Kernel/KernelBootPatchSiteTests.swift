// KernelBootPatchSiteTests.swift — Kernel patches that wrote one instruction too many.
//
// Each of the four functions holds the right site beside one that looks alike.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

struct KernelBootPatchSiteTests {
    // MARK: - bsd_init

    /// `bsd_init` around its root authentication, `gates` times.
    private func bsdInit(gates: Int = 1) throws -> (kernel: KernelImageFixture, gate: Int) {
        var kernel = KernelImageFixture()
        let message = kernel.string("rootvp not authenticated after mounting @%s:%d")
        let panic = try kernel.function([
            0xD503_237F, // pacibsp
            0xD65F_0FFF, // retab
        ])
        let ioctl = try kernel.function([
            0xD503_237F, // pacibsp
            0xD65F_0FFF, // retab
        ])
        var words: [UInt32] = [
            0xD503_237F, // pacibsp
            0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
            0xB400_0154, // cbz x20, failed
            0xD503_201F, // nop
            0x3500_0100, // cbnz w0, failed
            0xD503_201F, // nop
            0xD503_201F, // nop
            0xD503_201F, // nop
            0xD503_201F, // nop
            0xD503_201F, // nop
            0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
            0xD65F_0FFF, // retab
            // failed:
            0x1000_0000, // adr x0, #0
            0xD503_201F, // nop
            0xD503_201F, // nop
        ]
        var calls = [3: ioctl, 5: ioctl, 14: panic]
        if gates == 2 {
            words[8] = 0x3500_0080 // cbnz w0, failed
            calls[7] = ioctl
            calls[9] = ioctl
        }
        let function = try kernel.function(words, strings: [12: message], calls: calls)
        return (kernel, function + 4 * 4)
    }

    @Test func `only the branch on the authentication's result goes`() throws {
        let (kernel, gate) = try bsdInit()
        let patcher = kernel.basePatcher
        patcher.panicOffset = 0x8000
        #expect(patcher.patchBsdInitRootvp())
        #expect(patcher.patches.map(\.patchID) == ["kernel-boot-bsd_init_rootvp"])
        #expect(patcher.patches.map(\.fileOffset) == [gate])
    }

    @Test func `two such branches are refused`() throws {
        let patcher = try bsdInit(gates: 2).kernel.basePatcher
        patcher.panicOffset = 0x8000
        #expect(!patcher.patchBsdInitRootvp())
        #expect(patcher.patches.isEmpty)
    }

    // MARK: - APFS dev role

    /// Two refusals of the role lookup are about the entitlement. The third is about
    /// its arguments, and the caller has to see that one.
    @Test func `the role lookup still refuses wrong arguments`() throws {
        var kernel = KernelImageFixture()
        let entitlement = kernel.string("com.apple.apfs.get-dev-by-role")
        let needs = kernel.string("%s:%d: %s This operation needs entitlement\n")
        let denied = kernel.string("%s:%d: %s lookup takes place out of a volume group, but the source volume is in one\n")
        let name = kernel.string("handle_get_dev_by_role")
        let check = try kernel.function([
            0xD503_237F, // pacibsp
            0xD65F_0FFF, // retab
        ])
        let function = try kernel.function([
            0xD503_237F, // pacibsp
            0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
            0x1000_0000, // adrp x0, <entitlement>
            0xD503_201F, // add x0, x0, <entitlement>
            0xD503_201F, // bl <check>
            0x3400_0120, // cbz w0, refused
            0xAA14_03E0, // mov x0, x20
            0xD503_201F, // bl <check>
            0x3400_00C0, // cbz w0, refused
            0xAA15_03E0, // mov x0, x21
            0xD503_201F, // bl <check>
            0x3500_0160, // cbnz w0, failed
            0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
            0xD65F_0FFF, // retab
            // refused:
            0x1000_0000, // adrp x0, <needs>
            0xD503_201F, // add x0, x0, <needs>
            0x1000_0001, // adrp x1, <name>
            0xD503_201F, // add x1, x1, <name>
            0x5286_65A2, // mov w2, #0x332d
            0xD503_201F, // bl <check>
            0x5280_0020, // mov w0, #1
            0xD65F_0FFF, // retab
            // failed:
            0x1000_0000, // adrp x0, <denied>
            0xD503_201F, // add x0, x0, <denied>
            0x1000_0001, // adrp x1, <name>
            0xD503_201F, // add x1, x1, <name>
            0x5286_67E2, // mov w2, #0x333f
            0xD503_201F, // bl <check>
            0x5280_0040, // mov w0, #2
            0xD65F_0FFF, // retab
        ], strings: [2: entitlement, 14: needs, 16: name, 22: denied, 24: name], calls: [4: check, 7: check, 10: check, 19: check, 27: check])
        let patcher = kernel.basePatcher
        #expect(patcher.patchHandleGetDevByRoleEntitlement())
        #expect(patcher.patches.map(\.fileOffset) == [function + 5 * 4, function + 8 * 4])
    }

    // MARK: - proc_pidinfo

    /// The first guard keeps a NULL process from the function called after it.
    @Test func `the NULL check before the permission check stays`() throws {
        var kernel = KernelImageFixture()
        let function = try kernel.function([
            0xD503_237F, // pacibsp
            0xF940_0E74, // ldr x20, [x19, #0x18]
            0xB400_00D4, // cbz x20, denied
            0x9400_0005, // bl denied
            0x3400_0080, // cbz w0, denied
            0x5280_02C0, // mov w0, #22
            0x5100_06A8, // sub w8, w21, #1
            0xD65F_0FFF, // retab
            // denied:
            0x5280_0020, // mov w0, #1
            0xD65F_0FFF, // retab
        ])
        let patcher = kernel.customFirmwarePatcher
        #expect(patcher.patchProcPidinfo())
        #expect(patcher.patches.map(\.patchID) == ["kernel-cfw-proc_pidinfo.nop_guard_b"])
        #expect(patcher.patches.map(\.fileOffset) == [function + 4 * 4])
    }

    // MARK: - cred_label_update_execve

    /// A process without code signing flags has a NULL pointer to them.
    @Test func `the cave leaves a NULL flags pointer alone`() throws {
        var kernel = KernelImageFixture()
        let killing = kernel.string("AMFI: hook..execve() killing %s (pid %u): %s\n")
        let body: [UInt32] = [
            0xD503_237F, // pacibsp
            0xA9BE_7BFD, // stp x29, x30, [sp, #-0x20]!
            0x9100_03FD, // mov x29, sp
            0xF940_0BBA, // ldr x26, [x29, #0x10]
            0xB400_00A0, // cbz x0, deny
            0x5280_0000, // mov w0, #0
            0x1400_0004, // b out
            0x1000_0000, // adr x0, #0
            0xD503_201F, // nop
            // deny:
            0x5280_0020, // mov w0, #1
            // out:
            0xA8C2_7BFD, // ldp x29, x30, [sp], #0x20
            0xD65F_0FFF, // retab
        ]
        // The real function is long, and the finder asks for that.
        let filler = [UInt32](repeating: 0xD503_201F, count: 0x100)
        var words = Array(body[..<4]) + filler + Array(body[4...])
        words[4 + filler.count] = body[4]
        let first = filler.count
        try kernel.function(words, strings: [7 + first: killing])
        let patcher = kernel.customFirmwarePatcher
        patcher.patchCredLabelUpdateExecve()

        let cave = patcher.patches.filter { $0.patchID == "kernel-boot-cred_label_update_execve.success_cave" }
        #expect(cave.count == 8)
        let start = try #require(cave.map(\.fileOffset).min())
        let code = patcher.disasm.disassemble(in: patcher.patchedData, at: start, count: 8)
        #expect(code.map(\.mnemonic) == ["ldr", "cbz", "ldr", "and", "orr", "str", "mov", "b"])
        let skip = try #require(code[1].detail?.operands)
        #expect(skip[0].reg == .x(26))
        // Past the store, to `mov w0, #0`.
        #expect(skip[1].imm == Int64(start + 6 * 4))
    }
}
