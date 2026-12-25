// SyntheticSetIDKernel.swift — The exec code KernelSetIDExecLayout reads, as the kernels compile it.
//
// Every fixed word is what Keystone 0.9.2 gives for the instruction beside it;
// Apple clang gave the pointer-authentication and LSE ones, which Keystone does
// not know. Both ran outside the repository.

import Foundation
import Testing
import VPhonePatchKit

extension SyntheticKernel {
    /// What differs between two kernels and is not in the code of the functions themselves.
    struct SetID {
        var setFlags: UInt32 = 0x454
        var clearedFlags: UInt32 = 0x454
        /// How the 27.2 kernel differs from the 26 ones besides the offset: an
        /// earlier string with "vnode_getattr" in it, kexts that call through
        /// stubs, pads before the prologue, the request as a literal and the
        /// groups through an index.
        var is27 = false
    }

    static func setID(_ options: SetID = SetID()) -> SyntheticKernel {
        var kernel = SyntheticKernel()
        if options.is27 {
            kernel.strings.append(.init(name: "shared region", content: "vm: shared_region: [%d(%s)] vnode_getattr(%p) failed\n"))
        }
        kernel.strings += [
            .init(name: "/dev/null", content: "/dev/null"),
            .init(name: "/dev/nullified", content: "/dev/null is not it"),
            .init(name: "%s: vnode_getattr", content: "%s: vnode_getattr: %d\n"),
            .init(name: "vnode_getattr failed", content: "vnode_getattr failed"),
            .init(name: "Sandbox", content: "Sandbox"),
            .init(name: "Seatbelt", content: "Seatbelt sandbox policy"),
        ]
        if options.is27 {
            // va_supported and va_active
            kernel.literals.append(.init(name: "request", content: [0, 0x200_0012_0390]))
        }

        var operations = [Quad](repeating: .value(0), count: 40)
        operations[18] = .signed("hook", 0xEC79)
        kernel.data = [
            .init(name: "kernproc", content: [.value(0)]),
            .init(name: "policies", content: [.pointer("policy")]),
            .init(name: "policy", content: [.pointer("Sandbox"), .pointer("Seatbelt"), .value(0), .value(0), .pointer("operations"), .value(0)]),
            .init(name: "operations", content: operations),
            .init(name: "vfs_context_current slot", content: [.signed("vfs_context_current", 0)]),
            .init(name: "vnode_getattr slot", content: [.signed("vnode_getattr", 0)]),
        ]

        let enter: [Code] = (options.is27 ? [.word(ARM64.btiCU32)] : []) + [
            .word(ARM64.pacibspU32),
            .word(0xA9BF_7BFD), // stp x29, x30, [sp, #-0x10]!
        ]
        let leave: [Code] = [
            .word(0xA8C1_7BFD), // ldp x29, x30, [sp], #0x10
            .word(ARM64.retabU32),
        ]

        kernel.function("vfs_context_current", [
            .word(ARM64.pacibspU32),
            .word(0xA9BF_7BFD), // stp x29, x30, [sp, #-0x10]!
            .word(0x9100_03FD), // mov x29, sp
            .word(0xD538_D080), // mrs x0, tpidr_el1
            .word(0xF941_F801), // ldr x1, [x0, #0x3f0]
            .word(0xAA01_03E0), // mov x0, x1
        ] + leave)
        kernel.function("vnode_getattr", enter + [
            .word(0x5280_0000), // mov w0, #0
        ] + leave)
        // What the old finder took for vnode_getattr on 27.2: it never returns zero.
        for name in ["pointer hash", "lookup", "log", "allocate"] {
            kernel.function(name, enter + [
                .word(0x5280_0020), // mov w0, #1
            ] + leave)
        }
        kernel.function("hook", enter + leave)

        kernel.function("exec_handle_sugid", exec_handle_sugid(options, enter: enter, leave: leave))
        kernel.function("block", enter + [
            .word(0xAA02_03F3), // mov x19, x2
            .word(0xA942_0800), // ldp x0, x2, [x0, #0x20]
            .word(0xAA13_03E1), // mov x1, x19
            .call("mac_cred_label_update_execve"),
        ] + leave)
        kernel.function("mac_cred_label_update_execve", enter + [
            .word(0xD108_03FF), // sub sp, sp, #0x200
            .word(0xAA00_03F3), // mov x19, x0
            .word(0xAA01_03F5), // mov x21, x1
            .word(0xF900_27E2), // str x2, [sp, #0x48]
            .call("vfs_context_current"),
            .word(0xF940_0C16), // ldr x22, [x0, #0x18]
            .address(8, "policies"),
            .word(0xF940_010A), // ldr x10, [x8]
            .word(0xF940_114B), // ldr x11, [x10, #0x20]
            .word(0xF940_4969), // ldr x9, [x11, #0x90]
            .word(0xA944_93F8), // ldp x24, x4, [sp, #0x48]
            .word(0xAA13_03E0), // mov x0, x19
            .word(0xAA15_03E1), // mov x1, x21
            .word(0xAA16_03E2), // mov x2, x22
            .word(0xAA18_03E3), // mov x3, x24
            .word(0xD29D_8F31), // mov x17, #0xec79
            .word(0xD73F_0931), // blraa x9, x17
            .word(0x9108_03FF), // add sp, sp, #0x200
        ] + leave)
        kernel.function("exec_check_permissions", enter + [
            .word(0xAA00_03F3), // mov x19, x0
            .word(0xA942_5674), // ldp x20, x21, [x19, #0x20]
        ] + (options.is27 ? [
            .address(8, "request"),
            .word(0x3DC0_0100), // ldr q0, [x8]
            .word(0x3D80_07E0), // str q0, [sp, #0x10]
            .word(0x3DC0_07E0), // ldr q0, [sp, #0x10]
            .word(0x3D80_02A0), // str q0, [x21]
        ] : [
            .word(0xD280_7208), // mov x8, #0x390
            .word(0xF2A0_0248), // movk x8, #0x12, lsl #16
            .word(0xF2C0_4008), // movk x8, #0x200, lsl #32
            .word(0xA900_22BF), // stp xzr, x8, [x21]
        ]) + [
            .word(0xB900_12BF), // str wzr, [x21, #0x10]
            .word(0xF941_5662), // ldr x2, [x19, #0x2a8]
            .word(0xAA14_03E0), // mov x0, x20
            .word(0xAA15_03E1), // mov x1, x21
            .call("vnode_getattr"),
            .compareBranch(0, nonzero: true, "failed"),
            .word(0x7940_9AA8), // ldrh w8, [x21, #0x4c]
            .label("failed"),
        ] + leave)
        kernel.function("execve", enter + [
            .call("allocate"),
            .word(0x910D_6008), // add x8, x0, #0x358
            .word(0x9114_8009), // add x9, x0, #0x520
            .word(0xA902_A408), // stp x8, x9, [x0, #0x28]
        ] + leave)

        if options.is27 {
            kernel.function("shared region caller", enter + [
                .word(0xAA00_03F4), // mov x20, x0
                .call("vfs_context_current"),
                .word(0xAA00_03E2), // mov x2, x0
                .word(0x9100_83E1), // add x1, sp, #0x20
                .word(0xAA14_03E0), // mov x0, x20
                .call("vnode_getattr"),
                .compareBranch(0, nonzero: false, "worked"),
                .word(0xAA14_03E0), // mov x0, x20
                .call("pointer hash"), // the nearest call before the string
                .address(0, "shared region"),
                .call("log"),
                .label("worked"),
            ] + leave)
        }
        kernel.function("other caller", asking(for: "%s: vnode_getattr", stubs: false, enter: enter, leave: leave))
        kernel.function("sandbox caller", asking(for: "vnode_getattr failed", stubs: options.is27, enter: enter, leave: leave))
        for name in ["vfs_context_current", "vnode_getattr"] {
            kernel.function("\(name) stub", [
                .address(17, "\(name) slot"),
                .word(0xF940_0230), // ldr x16, [x17]
                .word(0xD71F_0A11), // braa x16, x17
            ])
        }
        return kernel
    }

    private static func exec_handle_sugid(_ options: SetID, enter: [Code], leave: [Code]) -> [Code] {
        func flags(_ offset: UInt32) -> [Code] {
            // add x8, x19, #offset
            [.to("done") { _, _ in ARM64Encoder.encodeAddImm12(rd: 8, rn: 19, imm12: offset) }]
        }
        let groups: [Code] = options.is27 ? [
            .word(0xD280_000A), // mov x10, #0
            .to("done") { _, _ in ARM64Encoder.encodeAddImm12(rd: 11, rn: 22, imm12: 0x28) }, // add x11, x22, #0x28
            .label("next"),
            .word(0xB86A_796C), // ldr w12, [x11, x10, lsl #2]
            .word(0x6B09_019F), // cmp w12, w9
            .branch(.eq, "done"),
            .word(0x9100_054A), // add x10, x10, #1
            .word(0xF100_415F), // cmp x10, #0x10
            .branch(.ne, "next"),
        ] : [
            .word(0x9100_A2CA), // add x10, x22, #0x28
            .word(0xAA0A_03EB), // mov x11, x10
            .label("next"),
            .word(0xB840_456C), // ldr w12, [x11], #4
            .word(0x6B09_019F), // cmp w12, w9
            .branch(.eq, "done"),
            .word(0xEB16_017F), // cmp x11, x22
            .branch(.ne, "next"),
        ]
        return enter + [
            .word(0xAA00_03F4), // mov x20, x0
            .call("vfs_context_current"),
            .word(0xF940_0C13), // ldr x19, [x0, #0x18]
            .compareBranch(19, nonzero: true, "process"),
            .address(8, "kernproc"),
            .word(0xF940_0113), // ldr x19, [x8]
            .label("process"),
            .word(0xF941_5688), // ldr x8, [x20, #0x2a8]
            .word(0xF940_0516), // ldr x22, [x8, #8]
        ] + flags(options.clearedFlags) + [
            .word(0x5280_2009), // mov w9, #0x100
            .word(0xB829_1109), // ldclr w9, w9, [x8]
            .word(0xF940_1A89), // ldr x9, [x20, #0x30]
            .word(0x7940_9928), // ldrh w8, [x9, #0x4c]
            .testBranch(8, bit: 11, nonzero: false, "group"),
            .word(0xB940_1ACA), // ldr w10, [x22, #0x18]
            .word(0xB940_452B), // ldr w11, [x9, #0x44]
            .word(0x6B0B_015F), // cmp w10, w11
            .branch(.ne, "changed"),
            .label("group"),
            .testBranch(8, bit: 10, nonzero: true, "set-gid"),
            .jump("done"),
            .label("set-gid"),
            .word(0xB940_4929), // ldr w9, [x9, #0x48]
        ] + groups + [
            .label("changed"),
            .address(16, "block"),
            .word(0xD282_4691), // mov x17, #0x1234
            .word(0xDAC1_0230), // pacia x16, x17
        ] + flags(options.setFlags) + [
            .word(0x5280_2009), // mov w9, #0x100
            .word(0xB829_3108), // ldset w9, w8, [x8]
            .address(0, "/dev/null"),
            .call("lookup"),
            .label("done"),
        ] + leave
    }

    /// vnode_getattr(vp, &attributes, vfs_context_current()), and a message when it fails.
    static func asking(for message: String, stubs: Bool, enter: [Code], leave: [Code]) -> [Code] {
        let suffix = stubs ? " stub" : ""
        return enter + [
            .word(0xD108_03FF), // sub sp, sp, #0x200
            .word(0xAA00_03F4), // mov x20, x0
            .call("allocate"),
            .word(0xAA00_03E2), // mov x2, x0
            .call("lookup"), // a call with something else in x2
            .call("vfs_context_current" + suffix),
            .word(0xAA00_03E2), // mov x2, x0
            .word(0x9100_83E1), // add x1, sp, #0x20
            .word(0xAA14_03E0), // mov x0, x20
            .call("vnode_getattr" + suffix),
            .compareBranch(0, nonzero: false, "worked"),
            .address(0, message),
            .call("log"),
            .label("worked"),
            .word(0x9108_03FF), // add sp, sp, #0x200
        ] + leave
    }
}
