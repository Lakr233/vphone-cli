// DyldSharedCacheIOMFBSwapEndConversionTests.swift — The 27.3 swap in the 27.2 layout.
//
// `_kern_SwapEnd` is assembled here the way iOS 27.3 (24C69) has it, patched, and
// then executed by a small interpreter: what matters is what the call receives,
// what stays untouched and what the function returns, not which words were
// written. The expected words of the instructions used are keystone's, below.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

/// `_kern_SwapEnd` of iOS 27.3, without the body of its telemetry report.
enum SwapEndFunction {
    static let base: UInt64 = 0x2_2FEB_7334
    static let callee: UInt64 = 0x2_3018_6B00
    static let counter: UInt32 = 0xC48
    static let reportLength = 27

    static func assemble(size: UInt16 = 0x830, input: UInt32 = 0x18, reportLength: Int = reportLength, strayBranch: Bool = false) throws -> Data {
        var code = Data()
        func pc() -> Int { Int(base) + code.count }
        func put(_ bytes: Data?) throws { code += try #require(bytes) }
        try put(ARM64Encoder.encodeSubImm12(rd: 31, rn: 31, imm12: 0x30))
        try put(ARM64Encoder.encodeStpX(rt1: 20, rt2: 19, rn: 31, offset: 0x10))
        try put(ARM64Encoder.encodeStpX(rt1: 29, rt2: 30, rn: 31, offset: 0x20))
        try put(ARM64Encoder.encodeMovX(rd: 19, rm: 0))
        try put(ARM64Encoder.encodeLdrWUnsignedOffset(rt: 0, rn: 0, offset: 0x14))
        try put(ARM64Encoder.encodeAddImm12(rd: 2, rn: 19, imm12: input))
        try put(ARM64Encoder.encodeMovzW(rd: 1, imm16: 5))
        try put(ARM64Encoder.encodeMovzW(rd: 3, imm16: size))
        try put(ARM64Encoder.encodeMovzX(rd: 4, imm16: 0))
        try put(ARM64Encoder.encodeMovzX(rd: 5, imm16: 0))
        try put(ARM64Encoder.encodeBL(from: pc(), to: Int(callee)))
        try put(ARM64Encoder.encodeMovX(rd: 20, rm: 0))
        try put(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 1, rn: 19, offset: 0x11C0))
        // Past the release of a gain map, into the counter or the middle of it.
        try put(ARM64Encoder.encodeCompareBranch(nonzero: false, register: 1, from: pc(), to: pc() + (strayBranch ? 12 : 8), width64: true))
        try put(ARM64Encoder.encodeStrXUnsignedOffset(rt: 31, rn: 19, offset: 0x11C0))
        let done = pc() + (5 + reportLength + 1) * 4
        try put(ARM64Encoder.encodeLdrWUnsignedOffset(rt: 8, rn: 19, offset: counter))
        code += Data([0x08, 0x05, 0x00, 0x11]) // add w8, w8, #1, as the cache has it
        try put(ARM64Encoder.encodeStrWUnsignedOffset(rt: 8, rn: 19, offset: counter))
        try put(ARM64Encoder.encodeCmpWImmediate(rn: 8, imm12: 0x3E))
        try put(ARM64Encoder.encodeBCond(from: pc(), to: done, condition: .lo))
        for _ in 0 ..< reportLength { code += ARM64.nop }
        try put(ARM64Encoder.encodeStrWUnsignedOffset(rt: 31, rn: 19, offset: counter))
        try put(ARM64Encoder.encodeMovX(rd: 0, rm: 20))
        try put(ARM64Encoder.encodeAddImm12(rd: 31, rn: 31, imm12: 0x30))
        code += ARM64.retab
        return code
    }

    static func disassemble(_ code: Data) -> [ARM64Instruction] {
        ARM64Disassembler().disassemble(code, at: base, count: code.count / 4)
    }

    static func patched(_ code: Data) throws -> Data {
        let instructions = disassemble(code)
        let site = try #require(DyldSharedCacheIOMFBSwapEndPatcher.findSizeInstruction(
            in: instructions, disassembler: ARM64Disassembler(),
        ))
        var result = code
        for write in try DyldSharedCacheIOMFBSwapEndConversion.writes(in: instructions, site: site) {
            let offset = Int(write.address - base)
            result.replaceSubrange(offset ..< offset + write.bytes.count, with: write.bytes)
        }
        return result
    }
}

/// Runs the handful of instructions `_kern_SwapEnd` consists of.
private struct Machine {
    static let connection: UInt64 = 0x1_0000_0000
    static let stack: UInt64 = 0x1_7000_0000

    struct Call: Equatable {
        var arguments: [UInt64]
        var structure: Data
    }

    var memory: [UInt64: UInt8] = [:]
    var registers = [UInt64](repeating: 0, count: 31)
    var sp = Machine.stack
    var lowestStackPointer = Machine.stack
    var compared: (UInt64, UInt64) = (0, 0)
    var calls: [Call] = []
    var writes: Set<UInt64> = []

    func read(_ address: UInt64, _ count: Int) throws -> UInt64 {
        try (0 ..< count).reduce(0) { value, index in
            value | UInt64(try #require(memory[address + UInt64(index)], "read of unset memory at \(String(address, radix: 16))")) << (8 * index)
        }
    }

    mutating func write(_ address: UInt64, _ value: UInt64, _ count: Int) {
        for index in 0 ..< count {
            memory[address + UInt64(index)] = UInt8(truncatingIfNeeded: value >> (8 * index))
            writes.insert(address + UInt64(index))
        }
    }

    private func number(_ register: ARM64Register) -> Int? {
        (0 ... 30).first { register == .x($0) || register == .w($0) }
    }

    private func value(_ register: ARM64Register) throws -> UInt64 {
        if register == .sp { return sp }
        if register == .wzr || register == .xzr { return 0 }
        let index = try #require(number(register))
        return register == .w(index) ? registers[index] & 0xFFFF_FFFF : registers[index]
    }

    private mutating func set(_ register: ARM64Register, _ value: UInt64) throws {
        if register == .sp {
            sp = value
            lowestStackPointer = min(lowestStackPointer, value)
            return
        }
        registers[try #require(number(register))] = value
    }

    /// Runs the function on the connection and returns x0.
    mutating func run(_ code: Data, result: UInt64) throws -> UInt64 {
        let instructions = Dictionary(uniqueKeysWithValues: SwapEndFunction.disassemble(code).map { ($0.address, $0) })
        registers[0] = Self.connection
        var pc = SwapEndFunction.base
        for _ in 0 ..< 20000 {
            let instruction = try #require(instructions[pc], "ran to \(String(pc, radix: 16))")
            let operands = try #require(instruction.detail).operands
            var next = pc + 4
            func offsetAddress(_ operand: ARM64Operand) throws -> UInt64 {
                try value(operand.mem.base) &+ UInt64(bitPattern: Int64(operand.mem.disp))
            }
            switch instruction.mnemonic {
            case "sub": try set(operands[0].reg, value(operands[1].reg) &- UInt64(operands[2].imm))
            case "add": try set(operands[0].reg, value(operands[1].reg) &+ UInt64(operands[2].imm))
            case "mov": try set(operands[0].reg, operands[1].type == .immediate ? UInt64(operands[1].imm) : value(operands[1].reg))
            case "nop": break
            case "ldr": try set(operands[0].reg, read(offsetAddress(operands[1]), number(operands[0].reg).map { operands[0].reg == .w($0) } == true ? 4 : 8))
            case "str": try write(offsetAddress(operands[1]), value(operands[0].reg), operands[0].reg == .xzr || (number(operands[0].reg).map { operands[0].reg == .x($0) } ?? false) ? 8 : 4)
            case "stp":
                let address = try offsetAddress(operands[2])
                try write(address, value(operands[0].reg), 8)
                try write(address + 8, value(operands[1].reg), 8)
            case "cmp": compared = try (value(operands[0].reg), operands[1].type == .immediate ? UInt64(operands[1].imm) : value(operands[1].reg))
            case "b.ne": if compared.0 != compared.1 { next = UInt64(operands[0].imm) }
            case "b.lo": if compared.0 < compared.1 { next = UInt64(operands[0].imm) }
            case "b": next = UInt64(operands[0].imm)
            case "cbz": if try value(operands[0].reg) == 0 { next = UInt64(operands[1].imm) }
            case "bl":
                registers[30] = pc + 4
                next = UInt64(operands[0].imm)
                guard next == SwapEndFunction.callee else { break }
                #expect(sp % 16 == 0)
                let structure = try (0 ..< registers[3]).map { UInt8(try read(registers[2] + $0, 1)) }
                calls.append(.init(arguments: Array(registers[0 ... 5]), structure: Data(structure)))
                // A call may change every register it does not have to keep.
                for index in 0 ... 17 { registers[index] = 0xDEAD_BEEF_0000_0000 | UInt64(index) }
                registers[0] = result
                next = pc + 4
            case "ret": next = registers[30]
            case "retab": return registers[0]
            default: Issue.record("unexpected \(instruction)")
            }
            pc = next
        }
        Issue.record("did not return")
        return 0
    }
}

struct DyldSharedCacheIOMFBSwapEndConversionTests {
    private typealias Conversion = DyldSharedCacheIOMFBSwapEndConversion

    /// A connection with a distinct value in every structure byte.
    private func machine(seed: Int = 0) -> Machine {
        var machine = Machine()
        for offset in 0 ..< 0x1200 {
            machine.memory[Machine.connection + UInt64(offset)] = UInt8(truncatingIfNeeded: (offset * 167 + offset / 256 + seed) % 251)
        }
        machine.write(Machine.connection + 0x14, 0x1307, 4)
        machine.write(Machine.connection + 0x11C0, 0, 8)
        machine.writes = []
        return machine
    }

    private func converted(_ machine: Machine) -> Data {
        Data(Conversion.fields.flatMap { field in
            field.target.indices.map { machine.memory[Machine.connection + UInt64(field.source + $0 - field.target.lowerBound)]! }
        })
    }

    @Test func `The fields cover the whole old structure once, and stay inside the new one`() {
        var next = Conversion.structureOffset
        for field in Conversion.fields {
            #expect(field.target.lowerBound == next)
            #expect(field.source >= field.target.lowerBound)
            #expect(field.source + UInt32(field.target.count) <= Conversion.structureOffset + Conversion.sourceSize)
            #expect(field.target.count % 4 == 0 && field.source % 4 == 0)
            next = field.target.upperBound
        }
        #expect(next == Conversion.structureOffset + Conversion.targetSize)
        for (earlier, later) in zip(Conversion.fields, Conversion.fields.dropFirst()) {
            #expect(earlier.source + UInt32(earlier.target.count) <= later.source)
        }
    }

    @Test func `The call gets the old layout and everything else is as before`() throws {
        let original = try SwapEndFunction.assemble()
        let code = try SwapEndFunction.patched(original)
        #expect(code.count == original.count)

        var before = machine(), after = machine()
        let expected = converted(after)
        #expect(try before.run(original, result: 0xE000_02C2) == 0xE000_02C2)
        #expect(try after.run(code, result: 0xE000_02C2) == 0xE000_02C2)

        let call = try #require(after.calls.first)
        #expect(after.calls.count == 1)
        #expect(call.structure == expected)
        #expect(call.structure.count == 0x6E0)
        #expect(call.arguments[0] == 0x1307)
        #expect(call.arguments[1] == 5)
        #expect(call.arguments[3 ... 5] == [0x6E0, 0, 0])
        #expect(try #require(before.calls.first).structure.count == 0x830)

        // Registers the caller keeps, the stack pointer, and the stack's depth.
        #expect(after.sp == Machine.stack)
        #expect(Array(after.registers[19 ... 29]) == Array(before.registers[19 ... 29]))
        #expect(Machine.stack - after.lowestStackPointer == 0x30 + 0x6E0)
        // Only the stack is written: the connection keeps the new layout.
        #expect(after.writes.allSatisfy { $0 < Machine.stack && $0 >= after.lowestStackPointer })
    }

    @Test func `Swap after swap is converted from what the setters wrote`() throws {
        let code = try SwapEndFunction.patched(SwapEndFunction.assemble())
        var machine = machine()
        for frame in 0 ..< 200 {
            // A setter that changes one field and leaves the rest standing.
            let offset = UInt64([0xF0, 0x344, 0x3B1, 0x720, 0x744, 0x829][frame % 6])
            machine.write(Machine.connection + offset, UInt64(frame), 4)
            let expected = converted(machine)
            #expect(try machine.run(code, result: UInt64(frame)) == UInt64(frame))
            #expect(machine.calls.last?.structure == expected)
            #expect(machine.sp == Machine.stack)
        }
        #expect(machine.calls.count == 200)
    }

    @Test func `A finished cache is recognised, the earlier alignment is refused`() throws {
        func site(_ code: Data) throws -> ([ARM64Instruction], DyldSharedCacheIOMFBSwapEndPatcher.SizeSite) {
            let instructions = SwapEndFunction.disassemble(code)
            return (instructions, try #require(DyldSharedCacheIOMFBSwapEndPatcher.findSizeInstruction(
                in: instructions, disassembler: ARM64Disassembler(),
            )))
        }
        let (finished, finishedSite) = try site(SwapEndFunction.patched(SwapEndFunction.assemble()))
        #expect(DyldSharedCacheIOMFBSwapEndPatcher.movRegisterImmediate(finishedSite.instruction, disassembler: ARM64Disassembler())?.immediate == 0x6E0)
        try DyldSharedCacheIOMFBSwapEndPatcher.requireNoEarlierAlignment(in: finished, site: finishedSite)
        let (native, nativeSite) = try site(SwapEndFunction.assemble(size: 0x6E0))
        try DyldSharedCacheIOMFBSwapEndPatcher.requireNoEarlierAlignment(in: native, site: nativeSite)
        let (aligned, alignedSite) = try site(SwapEndFunction.assemble(size: 0x6E0, input: 0x58))
        #expect(throws: PatcherError.self) {
            try DyldSharedCacheIOMFBSwapEndPatcher.requireNoEarlierAlignment(in: aligned, site: alignedSite)
        }
    }

    @Test func `A counter block that is too small, or entered from outside, is refused`() throws {
        #expect(throws: PatcherError.self) {
            _ = try SwapEndFunction.patched(SwapEndFunction.assemble(reportLength: SwapEndFunction.reportLength - 1))
        }
        #expect(throws: PatcherError.self) {
            _ = try SwapEndFunction.patched(SwapEndFunction.assemble(strayBranch: true))
        }
    }

    @Test func `The two sizes decide, and a pair nobody has a change for stays unknown`() {
        let cases: [(sent: UInt32, accepted: UInt32, change: DyldSharedCacheIOMFBSwapEndPatcher.Change)] = [
            (0x830, 0x6E0, .convert), (0x830, 0x830, .nothing), (0x6E0, 0x6E0, .nothing), (0x514, 0x514, .nothing),
            (0x46C, 0x560, .resize), (0x508, 0x560, .resize), (0x514, 0x560, .resize), (0x548, 0x560, .resize),
            (0x830, 0x588, .unknown), (0x830, 0x560, .unknown), (0x900, 0x6E0, .unknown), (0x6E0, 0x830, .unknown),
            (0x588, 0x6E0, .unknown), (0x560, 0x588, .unknown), (0x588, 0x560, .unknown), (0x548, 0x588, .unknown),
        ]
        for c in cases {
            #expect(
                DyldSharedCacheIOMFBSwapEndPatcher.change(sent: c.sent, accepted: c.accepted) == c.change,
                "0x\(String(c.sent, radix: 16)) to 0x\(String(c.accepted, radix: 16))",
            )
        }
        // A size chosen by hand is written, except over the layout whose fields moved.
        #expect(DyldSharedCacheIOMFBSwapEndPatcher.change(sent: 0x6E0, accepted: 0x588, matchingKernel: false) == .resize)
        #expect(DyldSharedCacheIOMFBSwapEndPatcher.change(sent: 0x830, accepted: 0x588, matchingKernel: false) == .unknown)
    }

    @Test func `A landmark is a store, a load or an address at its offset`() throws {
        func found(_ bytes: Data?) throws -> Bool {
            let word = try #require(bytes)
            return try Conversion.addresses(0x344, in: [#require(ARM64Disassembler().disassembleOne(word))])
        }
        #expect(try found(ARM64Encoder.encodeStrBUnsignedOffset(rt: 9, rn: 8, offset: 0x344)))
        #expect(try found(ARM64Encoder.encodeAddImm12(rd: 8, rn: 20, imm12: 0x344)))
        #expect(try !found(ARM64Encoder.encodeStrBUnsignedOffset(rt: 9, rn: 8, offset: 0x2E4)))
        #expect(try !found(ARM64Encoder.encodeAddImm12(rd: 8, rn: 31, imm12: 0x344)))
        #expect(try !found(ARM64Encoder.encodeMovzW(rd: 1, imm16: 0x344)))
    }

    @Test func `A setter ends where the next function signs its return address`() throws {
        let check = try #require(ARM64Encoder.encodeCompareBranch(nonzero: false, register: 0, from: 0, to: 0x40, width64: true))
        let body = try #require(ARM64Encoder.encodeStrBUnsignedOffset(rt: 8, rn: 19, offset: 0x829))
        func end(_ words: [Data]) -> Int {
            Conversion.functionEnd(in: SwapEndFunction.disassemble(words.reduce(Data(), +)))
        }
        #expect(end([ARM64.pacibsp, body, ARM64.ret, ARM64.pacibsp, body]) == 3)
        // `_kern_SwapSetLFCTimestamps` checks its argument before it signs.
        #expect(end([check, ARM64.pacibsp, body, ARM64.ret, ARM64.pacibsp, body]) == 4)
        #expect(end([body, ARM64.ret, ARM64.pacibsp, body]) == 2)
        #expect(end([ARM64.pacibsp, body, body]) == 3)
    }

    @Test func `The kernel's size is the one compare of the structure size`() throws {
        func size(_ pairs: [(UInt32, UInt32, ARM64Condition)]) throws -> UInt32 {
            var code = Data()
            for (register, value, condition) in pairs {
                code += try #require(ARM64Encoder.encodeCmpWImmediate(rn: register, imm12: value))
                code += try #require(ARM64Encoder.encodeBCond(from: code.count, to: 0, condition: condition))
            }
            return try IOMobileFramebufferSwapEndKernelSize.acceptedSize(in: ARM64Disassembler().disassemble(code, at: 0, count: code.count / 4))
        }
        #expect(try size([(2, 0x10, .ne), (2, 0x6E0, .ne), (1, 0x830, .ne), (2, 0x9C, .lo)]) == 0x6E0)
        #expect(throws: PatcherError.self) { _ = try size([(2, 0x10, .ne)]) }
        #expect(throws: PatcherError.self) { _ = try size([(2, 0x6E0, .ne), (2, 0x830, .ne)]) }
    }

    /// keystone 0.9.2 (`kstool arm64 "<insn>" [address]`), outside the repository.
    @Test func `The conversion's instructions are keystone's`() {
        let cases: [(UInt32, Data?)] = [
            (0xD11B_83FF, ARM64Encoder.encodeSubImm12(rd: 31, rn: 31, imm12: 0x6E0)), // sub sp, sp, #0x6e0
            (0x911B_83FF, ARM64Encoder.encodeAddImm12(rd: 31, rn: 31, imm12: 0x6E0)), // add sp, sp, #0x6e0
            (0x9100_03E8, ARM64Encoder.encodeAddImm12(rd: 8, rn: 31, imm12: 0)), // add x8, sp, #0
            (0x9100_03E2, ARM64Encoder.encodeAddImm12(rd: 2, rn: 31, imm12: 0)), // add x2, sp, #0
            (0x910D_1269, ARM64Encoder.encodeAddImm12(rd: 9, rn: 19, imm12: 0x344)), // add x9, x19, #0x344
            (0x910B_33EA, ARM64Encoder.encodeAddImm12(rd: 10, rn: 31, imm12: 0x2CC)), // add x10, sp, #0x2cc
            (0xB940_012B, ARM64Encoder.encodeLdrWUnsignedOffset(rt: 11, rn: 9, offset: 0)), // ldr w11, [x9]
            (0xB900_010B, ARM64Encoder.encodeStrWUnsignedOffset(rt: 11, rn: 8, offset: 0)), // str w11, [x8]
            (0x9100_1129, ARM64Encoder.encodeAddImm12(rd: 9, rn: 9, imm12: 4)), // add x9, x9, #4
            (0xEB0A_011F, ARM64Encoder.encodeCmpX(rn: 8, rm: 10)), // cmp x8, x10
            (0x54FF_FF61, ARM64Encoder.encodeBCond(from: 0x1014, to: 0x1000, condition: .ne)), // b.ne #0x1000 at 0x1014
            (0x9400_0015, ARM64Encoder.encodeBL(from: 0x1010, to: 0x1064)), // bl #0x1064 at 0x1010
            (0x17FF_FFEB, ARM64Encoder.encodeB(from: 0x1054, to: 0x1000)), // b #0x1000 at 0x1054
            (0x5280_DC03, ARM64Encoder.encodeMovzW(rd: 3, imm16: 0x6E0)), // mov w3, #0x6e0
            (0xD65F_03C0, ARM64.ret), // ret
        ]
        for (word, encoded) in cases {
            #expect(encoded == ARM64.encodeU32(word))
        }
    }
}
