// SyntheticProcessNameKernel.swift — The code KernelProcessNameLayout reads, on top of the exec code.
//
// Every fixed word is what Keystone 0.9.2 gives for the instruction beside it.

import Foundation
import Testing
import VPhonePatchKit

extension SyntheticKernel {
    struct ProcessName {
        var threadReadOnly: UInt32 = 0x3F0
        /// Where each of the three log calls finds the name.
        var ports: UInt32 = 0x56C
        var wakeups: UInt32 = 0x56C
        var exceptions: UInt32 = 0x56C
        /// The same for the shared region log of a 27 kernel, which a 26 one does not have.
        var sharedRegion: UInt32?
    }

    static func processName(_ options: ProcessName = ProcessName()) throws -> SyntheticKernel {
        var kernel = setID(.init(is27: options.sharedRegion != nil))
        try kernel.replace(in: "vfs_context_current", 0xF941_F801, with: [
            .to("vfs_context_current") { _, _ in ARM64Encoder.encodeLdrXUnsignedOffset(rt: 1, rn: 0, offset: options.threadReadOnly) },
        ])
        let operations = try #require(kernel.data.firstIndex { $0.name == "operations" })
        kernel.data[operations].content += [Quad](repeating: .value(0), count: 280 - kernel.data[operations].content.count)
        kernel.data[operations].content[267] = .signed("vnode_check_open", 0x1586)

        kernel.strings += [
            .init(name: "no name", content: "unknown"),
            .init(name: "ports", content: "process %s[%d] caught allocating too many mach ports. \n"),
            .init(name: "wakeups", content: "process %s[%d] caught waking the CPU %llu times\n"),
            .init(name: "exceptions", content: "%s: process %s[%d] hit an unrecoverable exception\n"),
        ]
        let enter: [Code] = [
            .word(ARM64.pacibspU32),
            .word(0xA9BF_7BFD), // stp x29, x30, [sp, #-0x10]!
        ]
        let leave: [Code] = [
            .word(0xA8C1_7BFD), // ldp x29, x30, [sp], #0x10
            .word(ARM64.retabU32),
        ]
        for name in ["vnode_check_open", "get_bsdtask_info", "other task"] {
            kernel.function(name, enter + leave)
        }
        func add(_ register: UInt32, from process: UInt32, _ offset: UInt32) -> Code {
            .to("log") { _, _ in ARM64Encoder.encodeAddImm12(rd: register, rn: process, imm12: offset) }
        }
        for (message, offset) in [("ports", options.ports), ("wakeups", options.wakeups), ("exceptions", options.exceptions)] {
            kernel.function("\(message) caller", enter + [
                .word(0xD100_C3FF), // sub sp, sp, #0x30
                .call("get_bsdtask_info"),
                .address(9, "no name"),
                .compareBranch(0, nonzero: false, "nameless"),
                add(9, from: 0, offset),
                .label("nameless"),
                .word(message == "exceptions" ? 0xF900_07E9 : 0xF900_03E9), // str x9, [sp, #8] or [sp]
                .call("vfs_context_current"),
                .word(0xF940_0C08), // ldr x8, [x0, #0x18]
                .word(0xB940_6108), // ldr w8, [x8, #0x60]
                .word(message == "exceptions" ? 0xF900_0BE8 : 0xF900_07E8), // str x8, [sp, #0x10] or [sp, #8]
                .address(3, message),
                .call("log"),
                .word(0x9100_C3FF), // add sp, sp, #0x30
            ] + leave)
        }
        if let offset = options.sharedRegion {
            kernel.strings.append(.init(name: "no files", content: "vm: shared_region: %p [%d(%s)] map(): no files\n"))
            kernel.function("no files caller", enter + [
                .word(0xD100_C3FF), // sub sp, sp, #0x30
                .word(0xAA00_03F4), // mov x20, x0
                .word(0xF900_03FF), // str xzr, [sp]
                .word(0xB940_6288), // ldr w8, [x20, #0x60]
                add(9, from: 20, offset),
                .word(0xA900_A7E8), // stp x8, x9, [sp, #8]
                .address(3, "no files"),
                .call("log"),
                .word(0x9100_C3FF), // add sp, sp, #0x30
            ] + leave)
        }
        return kernel
    }
}
