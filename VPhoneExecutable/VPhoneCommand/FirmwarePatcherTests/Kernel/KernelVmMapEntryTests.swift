// KernelVmMapEntryTests.swift — The Frida patches that read a map entry's flags,
// on the three layouts of `struct vm_map_entry`.
//
// Up to cloudOS 26.7 current execute is bit 9 of the flags word, and maximum execute
// bit 13; on 27.2 they are bits 6 and 10. The patches take both from
// `vm_map_entry_cs_associate`. Up to 26.3 the word is at +0x48 instead of +0x38, and
// the flags of a mapping take two registers.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

struct KernelVmMapEntryTests {
    private struct Map {
        var kernel: KernelImageFixture
        let associate: Int
        /// The two tests of current execute in `vm_map_delete`.
        var gates: [Int] = []
        var link = 0
        var linkCall = 0
    }

    enum Layout: CaseIterable {
        case cloudOS263, cloudOS26, cloudOS27
    }

    /// `vm_map_entry_cs_associate` and `vm_map_protect`, which calls it with
    /// `vmkf_remap_prot_copy`.
    private func map(_ layout: Layout, failureClears: UInt32? = nil) throws -> Map {
        var kernel = KernelImageFixture()
        let panic = kernel.string("vm_map_protect(%p,0x%llx,0x%llx) new=0x%x wired=%x @%s:%d")
        let monitor = try kernel.function([
            0xD503_237F, // pacibsp
            0xD65F_0FFF, // retab
        ])
        let associate: Int
        switch layout {
        case .cloudOS263:
            associate = try kernel.function([
                0xD503_237F, // pacibsp
                0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
                0xB940_4828, // ldr w8, [x1, #0x48]
                0x3748_00A8, // tbnz w8, #9, executable
                0xB658_0042, // tbz x2, #43, none
                0x3768_0168, // tbnz w8, #13, debug
                // none:
                0x5280_00A0, // mov w0, #5
                0x1400_0011, // b out
                // executable:
                0xB758_0102, // tbnz x2, #43, debug
                0xD503_201F, // bl <monitor>
                0x3500_0140, // cbnz w0, refused
                0xB940_4828, // ldr w8, [x1, #0x48]
                0x52A0_1109, // mov w9, #0x880000
                0x2A09_0108, // orr w8, w8, w9
                0xB900_4828, // str w8, [x1, #0x48]
                0x1400_0009, // b out
                // debug:
                0xB940_4828, // ldr w8, [x1, #0x48]
                0x3205_0108, // orr w8, w8, #0x8000000
                0xB900_4828, // str w8, [x1, #0x48]
                0x1400_0005, // b out
                // refused:
                0xB940_4828, // ldr w8, [x1, #0x48]
                0x1284_4009, // mov w9, #-0x2201
                0x0A09_0108, // and w8, w8, w9
                0xB900_4828, // str w8, [x1, #0x48]
                // out:
                0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
                0xD65F_0FFF, // retab
            ], calls: [9: monitor])
        case .cloudOS26:
            associate = try kernel.function([
                0xD503_237F, // pacibsp
                0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
                0xB940_3828, // ldr w8, [x1, #0x38]
                0x3748_00A8, // tbnz w8, #9, executable
                0xB650_0042, // tbz x2, #42, none
                0x3768_0168, // tbnz w8, #13, debug
                // none:
                0x5280_00A0, // mov w0, #5
                0x1400_0011, // b out
                // executable:
                0xB750_0102, // tbnz x2, #42, debug
                0xD503_201F, // bl <monitor>
                0x3500_0140, // cbnz w0, refused
                0xB940_3828, // ldr w8, [x1, #0x38]
                0x52A0_1109, // mov w9, #0x880000
                0x2A09_0108, // orr w8, w8, w9
                0xB900_3828, // str w8, [x1, #0x38]
                0x1400_0009, // b out
                // debug:
                0xB940_3828, // ldr w8, [x1, #0x38]
                0x3205_0108, // orr w8, w8, #0x8000000
                0xB900_3828, // str w8, [x1, #0x38]
                0x1400_0005, // b out
                // refused:
                0xB940_3828, // ldr w8, [x1, #0x38]
                0x1284_4009, // mov w9, #-0x2201
                0x0A09_0108, // and w8, w8, w9
                0xB900_3828, // str w8, [x1, #0x38]
                // out:
                0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
                0xD65F_0FFF, // retab
            ], calls: [9: monitor])
        case .cloudOS27:
            associate = try kernel.function([
                0xD503_237F, // pacibsp
                0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
                0xB940_3828, // ldr w8, [x1, #0x38]
                0x3730_00A8, // tbnz w8, #6, executable
                0xB650_0042, // tbz x2, #42, none
                0x3750_0168, // tbnz w8, #10, debug
                // none:
                0x5280_00A0, // mov w0, #5
                0x1400_0011, // b out
                // executable:
                0xB750_0102, // tbnz x2, #42, debug
                0xD503_201F, // bl <monitor>
                0x3500_0140, // cbnz w0, refused
                0xB940_3828, // ldr w8, [x1, #0x38]
                0x52A0_0129, // mov w9, #0x90000
                0x2A09_0108, // orr w8, w8, w9
                0xB900_3828, // str w8, [x1, #0x38]
                0x1400_0009, // b out
                // debug:
                0xB940_3828, // ldr w8, [x1, #0x38]
                0x3209_0108, // orr w8, w8, #0x800000
                0xB900_3828, // str w8, [x1, #0x38]
                0x1400_0005, // b out
                // refused:
                0xB940_3828, // ldr w8, [x1, #0x38]
                0x1280_8809, // mov w9, #-0x441
                0x0A09_0108, // and w8, w8, w9
                0xB900_3828, // str w8, [x1, #0x38]
                // out:
                0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
                0xD65F_0FFF, // retab
            ], calls: [9: monitor])
        }
        if let failureClears {
            kernel.write(ARM64.encodeU32(failureClears), at: associate + 21 * 4)
        }
        try kernel.function([
            0xD503_237F, // pacibsp
            0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
            0xAA13_03E0, // mov x0, x19
            0xAA14_03E1, // mov x1, x20
        ] + (layout == .cloudOS263 ? [
            0xD2C1_0002, // mov x2, #0x80000000000
            0xD280_0003, // mov x3, #0
        ] : [
            0xD503_201F, // nop
            0xD2C0_8002, // mov x2, #0x40000000000
        ]) + [
            0xD503_201F, // bl <associate>
            0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
            0xD65F_0FFF, // retab
            0x1000_0000, // adrp x0, <panic>
            0xD503_201F, // add x0, x0, <panic>
            0xD420_0020, // brk #1
        ], strings: [9: panic], calls: [6: associate])
        return Map(kernel: kernel, associate: associate)
    }

    // MARK: - The layout

    @Test func `the bits are read from the association`() throws {
        for (layout, word, flag) in [(Layout.cloudOS263, 0x48, 43), (.cloudOS26, 0x38, 42)] as [(Layout, Int32, UInt64)] {
            let old = try #require(map(layout).kernel.customFirmwarePatcher.readVmMapEntryLayout())
            #expect(old.flagsOffset == word)
            #expect((old.currentExecute, old.maxExecute) == (9, 13))
            #expect((old.associatedBits, old.userDebug) == (0x88_0000, 27))
            #expect(old.remapProtCopy == 1 << flag)
        }
        let new = try #require(map(.cloudOS27).kernel.customFirmwarePatcher.readVmMapEntryLayout())
        #expect((new.currentExecute, new.maxExecute) == (6, 10))
        #expect((new.associatedBits, new.userDebug) == (0x9_0000, 23))
    }

    /// The refusal of the monitor takes away exactly the two execute bits. When it
    /// does something else, the tested bits are not those.
    @Test func `bits the refusal does not clear are not taken`() throws {
        // mov w9, #-0x2001: only maximum execute.
        let kernel = try map(.cloudOS26, failureClears: 0x1284_0009).kernel
        #expect(kernel.customFirmwarePatcher.readVmMapEntryLayout() == nil)
    }

    // MARK: - vm_map_delete

    private func deletingMap(_ layout: Layout, secondGate: Bool = true) throws -> Map {
        var map = try map(layout)
        let first: Int
        let second: Int
        switch layout {
        case .cloudOS263, .cloudOS26:
            // ldr w8, [x20, #0x48] or [x20, #0x38]
            let load: UInt32 = layout == .cloudOS263 ? 0xB940_4A88 : 0xB940_3A88
            first = try map.kernel.function([
                0xD503_237F, // pacibsp
                load,
                0x3698_00A8, // tbz w8, #19, permanent
                0x3940_02A9, // ldrb w9, [x21]
                0x3600_00A9, // tbz w9, #0, refuse
                0x3618_0096, // tbz w22, #3, refuse
                0x3648_0068, // tbz w8, #9, refuse
                // permanent:
                0x5280_0000, // mov w0, #0
                0xD65F_0FFF, // retab
                // refuse:
                0x5280_0040, // mov w0, #2
                0xD65F_0FFF, // retab
            ])
            second = try map.kernel.function([
                0xD503_237F, // pacibsp
                load,
                0x3698_00E8, // tbz w8, #19, permanent
                0x3940_02A9, // ldrb w9, [x21]
                0x3600_0069, // tbz w9, #0, refuse
                0xD503_201F, // nop
                0x3748_0068, // tbnz w8, #9, permanent
                // refuse:
                0x5280_0040, // mov w0, #2
                0xD65F_0FFF, // retab
                // permanent:
                0x5280_0000, // mov w0, #0
                0xD65F_0FFF, // retab
            ])
        case .cloudOS27:
            // Another register is tested between the load and the permanent bit.
            first = try map.kernel.function([
                0xD503_237F, // pacibsp
                0xB940_3A88, // ldr w8, [x20, #0x38]
                0x3680_00A8, // tbz w8, #16, permanent
                0x3940_02A9, // ldrb w9, [x21]
                0x3600_00A9, // tbz w9, #0, refuse
                0x3618_0096, // tbz w22, #3, refuse
                0x3630_0068, // tbz w8, #6, refuse
                // permanent:
                0x5280_0000, // mov w0, #0
                0xD65F_0FFF, // retab
                // refuse:
                0x5280_0040, // mov w0, #2
                0xD65F_0FFF, // retab
            ])
            second = try map.kernel.function([
                0xD503_237F, // pacibsp
                0xB940_3A88, // ldr w8, [x20, #0x38]
                0x3700_00B7, // tbnz w23, #0, refuse
                0x3680_00C8, // tbz w8, #16, permanent
                0x3940_02A9, // ldrb w9, [x21]
                0x3600_0049, // tbz w9, #0, refuse
                0x3730_0068, // tbnz w8, #6, permanent
                // refuse:
                0x5280_0040, // mov w0, #2
                0xD65F_0FFF, // retab
                // permanent:
                0x5280_0000, // mov w0, #0
                0xD65F_0FFF, // retab
            ])
        }
        map.gates = [first + 6 * 4, second + 6 * 4]
        if !secondGate {
            map.kernel.write(ARM64.nop, at: map.gates[1])
        }
        return map
    }

    @Test(arguments: Layout.allCases)
    func `both gates of vm_map_delete test maximum execute`(layout: Layout) throws {
        let map = try deletingMap(layout)
        let patcher = map.kernel.customFirmwarePatcher
        #expect(patcher.patchVmMapDeleteImmutableCode())
        #expect(patcher.patches.map(\.fileOffset) == map.gates)
        let bits: (Int64, Int64) = layout == .cloudOS27 ? (6, 10) : (9, 13)
        for gate in map.gates {
            let before = try #require(patcher.disasm.disassembleOne(in: map.kernel.image, at: gate))
            let after = try #require(patcher.disasm.disassembleOne(in: patcher.patchedData, at: gate))
            let was = try #require(before.detail?.operands), now = try #require(after.detail?.operands)
            #expect(before.mnemonic == after.mnemonic)
            #expect(was[0].reg == now[0].reg)
            #expect(was[2].imm == now[2].imm)
            #expect((was[1].imm, now[1].imm) == bits)
        }
    }

    /// A finder that found nothing used to report success.
    @Test func `one gate alone is a miss`() throws {
        let patcher = try deletingMap(.cloudOS26, secondGate: false).kernel.customFirmwarePatcher
        #expect(!patcher.patchVmMapDeleteImmutableCode())
        #expect(patcher.patches.isEmpty)
        let none = try map(.cloudOS27).kernel.customFirmwarePatcher
        #expect(!none.patchVmMapDeleteImmutableCode())
    }

    // MARK: - vm_map_fork

    /// posix_spawn's question for an entitlement, and the function that answers it.
    private func addEntitlementCheck(to map: inout Map) throws {
        let entitlement = map.kernel.string("com.apple.private.coalition-spawn")
        let hasEntitlement = try map.kernel.function([
            0xD503_237F, // pacibsp
            0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
            0xB500_0040, // cbnz x0, known
            0xD538_D080, // mrs x0, tpidr_el1
            // known:
            0x5280_0000, // mov w0, #0
            0xD503_201F, // nop
            0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
            0xD65F_0FFF, // retab
        ])
        try map.kernel.function([
            0xD503_237F, // pacibsp
            0xD280_0000, // mov x0, #0
            0x1000_0001, // adrp x1, <entitlement>
            0xD503_201F, // add x1, x1, <entitlement>
            0xD503_201F, // bl <hasEntitlement>
            0xD65F_0FFF, // retab
        ], strings: [2: entitlement], calls: [4: hasEntitlement])
    }

    /// `flags` is the word that sets the link's fifth argument.
    private func forkingMap(flags: UInt32, linkKeepsFlags: Bool = true) throws -> Map {
        var map = try map(.cloudOS26)
        let panic = map.kernel.string("vm_map_fork(%p): attempting to fork from a kernel map @%s:%d")
        try addEntitlementCheck(to: &map)
        let associate = map.associate
        let link = try map.kernel.function([
            0xD503_237F, // pacibsp
            0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
            0xAA04_03F5, // mov x21, x4
            0xAA01_03F4, // mov x20, x1
            0xAA00_03F3, // mov x19, x0
            0xAA13_03E0, // mov x0, x19
            0xAA14_03E1, // mov x1, x20
            0xAA15_03E2, // mov x2, x21
            0xD503_201F, // bl <associate>
            0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
            0xD65F_0FFF, // retab
        ], calls: [8: associate])
        if !linkKeepsFlags {
            // mov x2, x20
            map.kernel.write(ARM64.encodeU32(0xAA14_03E2), at: link + 7 * 4)
        }
        let fork = try map.kernel.function([
            0xD503_237F, // pacibsp
            0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
            0xB940_3B88, // ldr w8, [x28, #0x38]
            0x120D_0108, // and w8, w8, #0x80000
            0xB940_3AC9, // ldr w9, [x22, #0x38]
            0x120C_7929, // and w9, w9, #0xfff7ffff
            0x2A08_0128, // orr w8, w9, w8
            0xB900_3AC8, // str w8, [x22, #0x38]
            0xAA13_03E0, // mov x0, x19
            0xAA16_03E1, // mov x1, x22
            0xD280_0002, // mov x2, #0
            0xD280_0003, // mov x3, #0
            0xD503_201F, // nop
            0xD503_201F, // bl <link>
            0xF940_0317, // ldr x23, [x24]
            0xAA13_03E0, // mov x0, x19
            0xAA17_03E1, // mov x1, x23
            0xD280_0002, // mov x2, #0
            0xD280_0003, // mov x3, #0
            0xD503_201F, // nop
            0xD503_201F, // bl <link>
            0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
            0xD65F_0FFF, // retab
            0x1000_0000, // adrp x0, <panic>
            0xD503_201F, // add x0, x0, <panic>
            0xD420_0020, // brk #1
        ], strings: [23: panic], calls: [13: link, 20: link])
        map.kernel.write(ARM64.encodeU32(flags), at: fork + 12 * 4)
        map.kernel.write(ARM64.encodeU32(flags), at: fork + 19 * 4)
        map.link = link
        map.linkCall = fork + 13 * 4
        return map
    }

    /// No flags up to cloudOS 26.4 beta, one bit from 26.4 on. The slow copy's
    /// link has the same shape and takes the copied entry.
    @Test(arguments: [0xD280_0004, 0x5280_0024] as [UInt32]) // mov x4, #0 ; mov w4, #1
    func `fork hooks the link of the shared entry and keeps its flags`(flags: UInt32) throws {
        let map = try forkingMap(flags: flags)
        let patcher = map.kernel.customFirmwarePatcher
        #expect(patcher.patchForkInheritInvalidCode())
        let identifier = "kernel-exp-frida_fork_inherit_invalid_code"
        let hook = try #require(patcher.patches.first { $0.patchID == identifier + ".hook" })
        let cave = try #require(patcher.patches.first { $0.patchID == identifier + ".cave" })
        #expect(patcher.patches.count == 2)
        #expect(hook.fileOffset == map.linkCall)
        #expect(hook.patchedBytes == ARM64Encoder.encodeBL(from: map.linkCall, to: cave.fileOffset))
        let code = patcher.disasm.disassemble(cave.patchedBytes, at: UInt64(cave.fileOffset), count: 35)
        // The parent's entry is x28, its debug bit 27.
        #expect(code[12].operandString == "w8, [x28, #0x38]")
        #expect(code[13].operandString.hasPrefix("w8, #0x1b, "))
        // Bit 42 joins the flags the link was given, and they go on in x4.
        #expect(cave.patchedBytes.subdata(in: 19 * 4 ..< 20 * 4) == ARM64Encoder.encodeMovkX(rd: 23, imm16: 0x400, shift: 32))
        #expect(cave.patchedBytes.subdata(in: 24 * 4 ..< 25 * 4) == ARM64Encoder.encodeMovX(rd: 4, rm: 23))
    }

    @Test func `a callee that does not associate with its fifth argument is no link`() throws {
        let patcher = try forkingMap(flags: 0xD280_0004, linkKeepsFlags: false).kernel.customFirmwarePatcher
        #expect(!patcher.patchForkInheritInvalidCode())
        #expect(patcher.patches.isEmpty)
    }

    /// Up to cloudOS 26.3 the entry is the link's third argument and the flags are its
    /// fourth and fifth, the link ends in the association instead of calling it, and
    /// another panic names vm_map_fork.
    @Test func `fork hooks the link that takes the entry third`() throws {
        var map = try map(.cloudOS263)
        let name = map.kernel.string("vm_map_fork")
        try addEntitlementCheck(to: &map)
        let link = try map.kernel.function([
            0xD503_237F, // pacibsp
            0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
            0xAA02_03F3, // mov x19, x2
            0xAA04_03F4, // mov x20, x4
            0xAA03_03F5, // mov x21, x3
            0xAA13_03E1, // mov x1, x19
            0xAA15_03E2, // mov x2, x21
            0xAA14_03E3, // mov x3, x20
            0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
            0xD503_23FF, // autibsp
            0xD503_201F, // b <associate>
        ])
        try map.kernel.write(#require(ARM64Encoder.encodeB(from: link + 10 * 4, to: map.associate)), at: link + 10 * 4)
        let fork = try map.kernel.function([
            0xD503_237F, // pacibsp
            0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
            0xB940_4B8A, // ldr w10, [x28, #0x48]
            0x120D_014A, // and w10, w10, #0x80000
            0x2A0A_0129, // orr w9, w9, w10
            0x320F_012A, // orr w10, w9, #0x20000
            0x120E_7929, // and w9, w9, #0xfffdffff
            0xF27F_011F, // tst x8, #2
            0x1A89_0149, // csel w9, w10, w9, eq
            0xB900_4B29, // str w9, [x25, #0x48]
            0xAA15_03E0, // mov x0, x21
            0xAA19_03E2, // mov x2, x25
            0xD280_0003, // mov x3, #0
            0xD280_0004, // mov x4, #0
            0xD503_201F, // bl <link>
            0xF940_031B, // ldr x27, [x24]
            0xAA15_03E0, // mov x0, x21
            0xAA17_03E1, // mov x1, x23
            0xAA1B_03E2, // mov x2, x27
            0xD280_0003, // mov x3, #0
            0xD280_0004, // mov x4, #0
            0xD503_201F, // bl <link>
            0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
            0xD65F_0FFF, // retab
            0x1000_0008, // adrp x8, <name>
            0xD503_201F, // add x8, x8, <name>
            0xD420_0020, // brk #1
        ], strings: [24: name], calls: [14: link, 21: link])
        let patcher = map.kernel.customFirmwarePatcher
        #expect(patcher.patchForkInheritInvalidCode())
        let hook = try #require(patcher.patches.first { $0.patchID.hasSuffix(".hook") })
        let cave = try #require(patcher.patches.first { $0.patchID.hasSuffix(".cave") })
        #expect(patcher.patches.count == 2)
        #expect(hook.fileOffset == fork + 14 * 4)
        let code = patcher.disasm.disassemble(cave.patchedBytes, at: UInt64(cave.fileOffset), count: 35)
        #expect(code[12].operandString == "w8, [x28, #0x48]")
        // Bit 43 joins the flags, which go on in x3; x4 stays as it was given.
        #expect(cave.patchedBytes.subdata(in: 19 * 4 ..< 20 * 4) == ARM64Encoder.encodeMovkX(rd: 22, imm16: 0x800, shift: 32))
        #expect(cave.patchedBytes.subdata(in: 23 * 4 ..< 24 * 4) == ARM64Encoder.encodeMovX(rd: 3, rm: 22))
    }
}
