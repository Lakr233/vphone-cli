// KernelPatcherControlFlowTests.swift — Where a function ends, and which one is `_panic`.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

struct KernelPatcherControlFlowTests {
    // MARK: - The end of a function

    /// The function after the one in question has no frame, so no `PACIBSP` either.
    private static let leaf: [UInt32] = [
        0x7100_043F, // cmp w1, #1
        0x1A9F_17E0, // cset w0, eq
        0xD65F_03C0, // ret
    ]
    private static let framed: [UInt32] = [
        0xD503_237F, // pacibsp
        0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
        0xB400_0040, // cbz x0, out
        0xD280_0020, // mov x0, #1
        // out:
        0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
        0xD65F_0FFF, // retab
    ]

    private func length(of function: [UInt32]) throws -> Int {
        var kernel = KernelImageFixture()
        let start = try kernel.function(function)
        try kernel.function(Self.leaf)
        try kernel.function(Self.framed)
        return (kernel.customFirmwarePatcher.findFuncEnd(start) - start) / 4
    }

    @Test func `a function ends before a neighbour without a frame`() throws {
        #expect(try length(of: Self.framed) == Self.framed.count)
        #expect(try length(of: Self.leaf) == Self.leaf.count)
    }

    @Test func `the code after an early return belongs to the function`() throws {
        let function: [UInt32] = [
            0xD503_237F, // pacibsp
            0xB400_0060, // cbz x0, zero
            0xD280_0020, // mov x0, #1
            0xD65F_0FFF, // retab
            // zero:
            0xD280_0000, // mov x0, #0
            0xD65F_0FFF, // retab
        ]
        #expect(try length(of: function) == function.count)
    }

    @Test func `the prologue may come after a landing pad or an early return`() throws {
        let landingPad: [UInt32] = [ARM64.btiCU32] + Self.framed
        #expect(try length(of: landingPad) == landingPad.count)
        let shrinkWrapped: [UInt32] = [
            0xB400_00C0, // cbz x0, zero
            0xD503_237F, // pacibsp
            0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
            0xD503_201F, // nop
            0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
            0xD65F_0FFF, // retab
            // zero:
            0xD65F_03C0, // ret
        ]
        #expect(try length(of: shrinkWrapped) == shrinkWrapped.count)
    }

    @Test func `a tail call leaves the function`() throws {
        var kernel = KernelImageFixture()
        let start = try kernel.function([
            0xD503_237F, // pacibsp
            0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
            0xD503_201F, // nop
            0xA8C1_7BFD, // ldp x29, x30, [sp], #0x10
            0xD503_23FF, // autibsp
            0xCA1E_07D0, // eor x16, x30, x30, lsl #1
            0xB6F0_0050, // tbz x16, #62, go
            0xD438_8E20, // brk #0xc471
            // go:
            0xD503_201F, // nop
        ])
        let next = try kernel.function(Self.leaf)
        let last = try kernel.function(Self.framed)
        kernel.write(try #require(ARM64Encoder.encodeB(from: next - 4, to: last)), at: next - 4)
        #expect(kernel.customFirmwarePatcher.findFuncEnd(start) == next)
    }

    /// The table's entries are not read, so the next prologue stays the answer.
    @Test func `a jump table keeps the old limit`() throws {
        let function: [UInt32] = [
            0xD503_237F, // pacibsp
            0x7100_0C1F, // cmp w0, #3
            0x5400_0168, // b.hi done
            0x1000_0008, // adr x8, #0
            0xB8A0_7909, // ldrsw x9, [x8, x0, lsl #2]
            0x8B09_0108, // add x8, x8, x9
            0xD61F_0100, // br x8
            0xD503_249F, // bti j
            0x5280_0020, // mov w0, #1
            0xD65F_0FFF, // retab
            0xD503_249F, // bti j
            0x5280_0040, // mov w0, #2
            0xD65F_0FFF, // retab
            // done:
            0xD65F_0FFF, // retab
        ]
        #expect(try length(of: function) == function.count + Self.leaf.count)
    }

    // MARK: - Panic

    /// `count` functions that hand `format` to `callee`.
    private func callers(of callee: Int, format: Int, count: Int, in kernel: inout KernelImageFixture) throws {
        for _ in 0 ..< count {
            try kernel.function([
                0xD503_237F, // pacibsp
                0xA9BF_7BFD, // stp x29, x30, [sp, #-0x10]!
                0x1000_0000, // adrp x0, <format>
                0xD503_201F, // add x0, x0, <format>
                0xD503_201F, // bl <callee>
            ], strings: [2: format], calls: [4: callee])
        }
    }

    @Test func `the function that takes the panic formats is found among busier ones`() throws {
        var kernel = KernelImageFixture()
        let format = kernel.string("zone %p is not in zone_map @%s:%d")
        let message = kernel.string("%s:%d: entered")
        var functions: [Int] = []
        for _ in 0 ..< 4 {
            functions.append(try kernel.function(Self.framed))
        }
        for logger in functions.prefix(3) {
            try callers(of: logger, format: message, count: 60, in: &kernel)
        }
        try callers(of: functions[3], format: format, count: 40, in: &kernel)
        let patcher = kernel.customFirmwarePatcher
        patcher.findPanic()
        #expect(patcher.panicOffset == functions[3])
    }

    /// The most called functions say nothing: a patch that needs `_panic` must miss.
    @Test func `without the panic formats there is no panic function`() throws {
        var kernel = KernelImageFixture()
        let message = kernel.string("%s:%d: entered")
        var functions: [Int] = []
        for _ in 0 ..< 4 {
            functions.append(try kernel.function(Self.framed))
        }
        for (index, logger) in functions.enumerated() {
            try callers(of: logger, format: message, count: 60 - index, in: &kernel)
        }
        let patcher = kernel.customFirmwarePatcher
        patcher.findPanic()
        #expect(patcher.panicOffset == nil)
    }

    @Test func `two functions with as many panic formats are none`() throws {
        var kernel = KernelImageFixture()
        let format = kernel.string("zone %p is not in zone_map @%s:%d")
        let first = try kernel.function(Self.framed)
        let second = try kernel.function(Self.framed)
        try callers(of: first, format: format, count: 40, in: &kernel)
        try callers(of: second, format: format, count: 38, in: &kernel)
        let patcher = kernel.customFirmwarePatcher
        patcher.findPanic()
        #expect(patcher.panicOffset == nil)
    }
}
