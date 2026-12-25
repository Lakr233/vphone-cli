// KernelFunctionDataflowTests.swift — What KernelFunctionDataflow says about a register, and when it refuses to say.
//
// Fixed words: Keystone 0.9.2, outside the repository.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("Kernel function dataflow")
struct KernelFunctionDataflowTests {
    /// A function at `start` whose words are given; calls go where they say.
    static func function(_ words: [UInt32], start: Int = 0x1000) -> KernelFunctionDataflow {
        let code = words.reduce(into: Data()) { $0.append(ARM64.encodeU32($1)) }
        return KernelFunctionDataflow(start: start, instructions: ARM64Disassembler().disassemble(code, at: UInt64(start)), callTarget: { $0 })
    }

    static func word(_ data: Data?) throws -> UInt32 {
        try #require(data).loadLE(UInt32.self, at: 0)
    }

    @Test func `a call replaces the scratch registers and keeps the others`() throws {
        let function = try Self.function([
            0xAA01_03F5, // mov x21, x1
            Self.word(ARM64Encoder.encodeBL(from: 0x1004, to: 0x2000)),
            ARM64.nopU32,
        ])
        #expect(function.register(0, before: 2) == .result(0x2000))
        #expect(function.register(21, before: 2) == .argument(1))
        #expect(function.register(1, before: 2) == .unknown(1))
        #expect(function.calls.map(\.target) == [0x2000])
    }

    @Test func `a branch that joins gives both values`() throws {
        let function = try Self.function([
            0xF940_0C13, // ldr x19, [x0, #0x18]
            Self.word(ARM64Encoder.encodeCompareBranch(nonzero: true, register: 19, from: 0x1004, to: 0x100C, width64: true)),
            0xAA01_03F3, // mov x19, x1
            ARM64.nopU32,
        ])
        #expect(function.register(19, before: 3) == .oneOf([.load(.argument(0), 0x18), .argument(1)]))
        #expect(function.register(19, before: 2) == .load(.argument(0), 0x18))
    }

    @Test func `code after a return is not reached from before it`() {
        let function = Self.function([
            0xAA01_03F3, // mov x19, x1
            ARM64.retU32,
            ARM64.nopU32,
        ])
        #expect(function.register(19, before: 1) == .argument(1))
        #expect(function.register(19, before: 2) == .unknown(2))
    }

    @Test func `a value a loop moves on is given as it enters the loop`() throws {
        let function = try Self.function([
            0x9100_A00B, // add x11, x0, #0x28
            0xB840_456C, // ldr w12, [x11], #4
            Self.word(ARM64Encoder.encodeCompareBranch(nonzero: true, register: 12, from: 0x1008, to: 0x1004)),
            ARM64.nopU32,
        ])
        #expect(function.register(12, before: 2) == .load(.argument(0), 0x28))
    }

    @Test func `an index a loop counts up is given as it enters the loop`() throws {
        let function = try Self.function([
            0xD280_000A, // mov x10, #0
            0xB86A_796C, // ldr w12, [x11, x10, lsl #2]
            0x9100_054A, // add x10, x10, #1
            Self.word(ARM64Encoder.encodeCompareBranch(nonzero: true, register: 12, from: 0x100C, to: 0x1004)),
            ARM64.nopU32,
        ])
        #expect(function.register(10, before: 1) == .constant(0))
        #expect(function.register(10, before: 3) == .constant(1))
    }

    @Test func `an address put together inside a loop is not taken for a loop's step`() throws {
        let function = try Self.function([
            Self.word(ARM64Encoder.encodeADRP(rd: 8, pc: 0x1000, target: 0x3000)),
            0x9100_A108, // add x8, x8, #0x28
            0xB840_456C, // ldr w12, [x11], #4
            Self.word(ARM64Encoder.encodeCompareBranch(nonzero: true, register: 12, from: 0x100C, to: 0x1000)),
            ARM64.nopU32,
        ])
        #expect(function.register(8, before: 2) == .constant(0x3028))
    }

    @Test func `a spilled register is read back from its stack slot`() {
        let function = Self.function([
            0xD108_03FF, // sub sp, sp, #0x200
            0xF900_27E2, // str x2, [sp, #0x48]
            0xD282_4682, // mov x2, #0x1234
            0xA944_93F8, // ldp x24, x4, [sp, #0x48]
            ARM64.nopU32,
        ])
        #expect(function.register(24, before: 4) == .argument(2))
        #expect(function.register(2, before: 4) == .constant(0x1234))
        #expect(function.stack(0x48, before: 4) == .argument(2))
    }

    @Test func `sixteen bytes copied through a vector register keep both halves`() {
        let function = Self.function([
            0x3DC0_0000, // ldr q0, [x0]
            0x3D80_0020, // str q0, [x1]
            ARM64.nopU32,
        ])
        #expect(function.stored(at: .argument(1), before: 2) == .load(.argument(0), 0))
        #expect(function.stored(at: .sum(.argument(1), 8), before: 2) == .load(.argument(0), 8))
    }

    @Test func `constants are put together from their parts`() {
        let function = Self.function([
            0xD280_7208, // mov x8, #0x390
            0xF2A0_0248, // movk x8, #0x12, lsl #16
            0xF2C0_4008, // movk x8, #0x200, lsl #32
            ARM64.nopU32,
        ])
        #expect(function.register(8, before: 3) == .constant(0x200_0012_0390))
    }

    @Test func `what it does not follow equals nothing else`() {
        let function = Self.function([
            0x8B02_0028, // add x8, x1, x2
            0x8B02_0029, // add x9, x1, x2
            ARM64.nopU32,
        ])
        #expect(function.register(8, before: 2) == .unknown(0))
        #expect(function.register(8, before: 2) != function.register(9, before: 2))
        #expect(function.register(19, before: 2) != function.register(20, before: 2))
    }
}
