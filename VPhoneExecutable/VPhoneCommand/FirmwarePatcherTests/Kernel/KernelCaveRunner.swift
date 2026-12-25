// KernelCaveRunner.swift — Runs the code of a kernel cave, one decoded instruction at a time.
//
// It knows the instructions caves are made of and refuses every other. A call
// out of the cave is answered by the test and then loses every register a real
// call may change.

import Foundation
import VPhonePatchKit

struct KernelCaveRunner {
    enum Failure: Error {
        case unsupported(String)
        case didNotLeave
        case wroteBelowStackPointer(UInt64)
    }

    var x: [UInt64] = (0 ..< 31).map { 0xDEAD_0000 + $0 }
    var sp: UInt64 = 0xFFFF_FE40_0001_0000
    /// TPIDR_EL1
    var thread: UInt64 = 0xFFFF_FE60_0000_0000
    /// Bytes nobody wrote read as 0xA5.
    var memory: [UInt64: UInt8] = [:]
    /// Every address written outside the cave's own frame.
    private(set) var written: Set<UInt64> = []
    private(set) var calls: [Int] = []

    private let disassembler = ARM64Disassembler()

    private static let registers: [ARM64Register: (number: Int, bytes: Int)] = {
        var registers: [ARM64Register: (number: Int, bytes: Int)] = [.sp: (31, 8), .xzr: (32, 8), .wzr: (32, 4)]
        for number in 0 ... 30 {
            registers[.x(number)] = (number, 8)
            registers[.w(number)] = (number, 4)
        }
        return registers
    }()

    // MARK: - State

    func read(_ address: UInt64, bytes: Int) -> UInt64 {
        (0 ..< bytes).reduce(0) { $0 | UInt64(memory[address + UInt64($1)] ?? 0xA5) << UInt64($1 * 8) }
    }

    mutating func write(_ value: UInt64, to address: UInt64, bytes: Int) {
        for index in 0 ..< bytes {
            memory[address + UInt64(index)] = UInt8(truncatingIfNeeded: value >> UInt64(index * 8))
        }
    }

    private func value(_ operand: ARM64Operand) -> UInt64 {
        guard operand.type == .register else { return UInt64(bitPattern: operand.imm) << UInt64(operand.shift.amount) }
        guard let register = Self.registers[operand.reg], register.number < 32 else { return 0 }
        let value = register.number == 31 ? sp : x[register.number]
        return register.bytes == 4 ? value & 0xFFFF_FFFF : value
    }

    private mutating func set(_ operand: ARM64Operand, _ value: UInt64) {
        guard let register = Self.registers[operand.reg], register.number < 32 else { return }
        let value = register.bytes == 4 ? value & 0xFFFF_FFFF : value
        if register.number == 31 {
            sp = value
        } else {
            x[register.number] = value
        }
    }

    // MARK: - Run

    /// Runs `code` from its first instruction until it branches out of itself or
    /// returns to x30, and returns where it went.
    mutating func run(_ code: Data, at start: Int, call: (inout KernelCaveRunner, Int) -> Void) throws -> Int {
        let top = sp
        var place = start
        var equal = false
        for _ in 0 ..< 500 {
            guard place >= start, place < start + code.count else { return place }
            guard let instruction = disassembler.disassembleOne(in: code, at: place - start, address: UInt64(place)),
                  let operands = instruction.detail?.operands
            else { throw Failure.unsupported("undecoded word") }
            var next = place + 4
            let target = operands.last.map { Int(truncatingIfNeeded: $0.imm) } ?? 0

            switch instruction.mnemonic {
            case "nop", "bti":
                break
            case "b":
                next = target
            case "bl":
                calls.append(target)
                call(&self, target)
                for register in Array(1 ... 17) + [30] {
                    x[register] = 0xBAD0_0000 + UInt64(register)
                }
            case "cbz", "cbnz":
                if (value(operands[0]) == 0) == (instruction.mnemonic == "cbz") {
                    next = target
                }
            case "tbz", "tbnz":
                if (value(operands[0]) >> UInt64(operands[1].imm) & 1 == 0) == (instruction.mnemonic == "tbz") {
                    next = target
                }
            case "cmp":
                equal = value(operands[0]) == value(operands[1])
            case "b.eq":
                if equal {
                    next = target
                }
            case "ret":
                return Int(truncatingIfNeeded: x[30])
            case "mrs":
                guard instruction.bytes == ARM64Encoder.encodeMrsTPIDREL1(rt: UInt32(Self.registers[operands[0].reg]?.number ?? 32)).map(Array.init) else {
                    throw Failure.unsupported(instruction.description)
                }
                set(operands[0], thread)
            case "mov", "movz":
                set(operands[0], value(operands[1]))
            case "movk":
                let shift = UInt64(operands[1].shift.amount)
                set(operands[0], value(operands[0]) & ~(0xFFFF << shift) | value(operands[1]))
            case "add":
                set(operands[0], value(operands[1]) &+ value(operands[2]))
            case "sub":
                set(operands[0], value(operands[1]) &- value(operands[2]))
            case "orr":
                set(operands[0], value(operands[1]) | value(operands[2]))
            case "ldr", "ldrh", "ldp", "str", "stp", "ldset", "stset":
                try access(instruction.mnemonic, operands, top: top)
            default:
                throw Failure.unsupported(instruction.description)
            }
            place = next
        }
        throw Failure.didNotLeave
    }

    private mutating func access(_ mnemonic: String, _ operands: [ARM64Operand], top: UInt64) throws {
        guard let memory = operands.last?.mem, let base = Self.registers[memory.base], memory.index == .invalid else {
            throw Failure.unsupported(mnemonic)
        }
        let address = (base.number == 31 ? sp : x[base.number]) &+ UInt64(bitPattern: Int64(memory.disp))
        let sizes = operands.dropLast().map { mnemonic == "ldrh" ? 2 : Self.registers[$0.reg]?.bytes ?? 8 }
        switch mnemonic {
        case "ldr", "ldrh", "ldp":
            var place = address
            for (operand, size) in zip(operands, sizes) {
                set(operand, read(place, bytes: size))
                place += UInt64(size)
            }
        case "str", "stp":
            var place = address
            for (operand, size) in zip(operands, sizes) {
                try store(value(operand), at: place, bytes: size, top: top)
                place += UInt64(size)
            }
        default:
            let old = read(address, bytes: sizes[0])
            try store(old | value(operands[0]), at: address, bytes: sizes[0], top: top)
            if operands.count == 3 {
                set(operands[1], old)
            }
        }
    }

    private mutating func store(_ value: UInt64, at address: UInt64, bytes: Int, top: UInt64) throws {
        let stack = top - 0x10000 ..< top
        if stack.contains(address), address < sp {
            throw Failure.wroteBelowStackPointer(address)
        }
        write(value, to: address, bytes: bytes)
        if !(sp ..< top).contains(address) {
            written.formUnion((0 ..< bytes).map { address + UInt64($0) })
        }
    }
}
