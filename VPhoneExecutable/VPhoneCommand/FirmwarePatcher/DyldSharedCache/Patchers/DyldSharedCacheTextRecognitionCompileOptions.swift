// The devices iOS 27's TextRecognition compiles its E5 models for, and what
// makes the CPU one of them.
//
// Every caller of its loader takes the options from a function that stores
// constants: `pureANE`, or the default `init()`, which names no device. The
// recognizers use `pureANE` from the first release on, the text detector the
// defaults until it moved to `pureANE` too. A later release also has a
// `pureCPU`; where there is none, the option a caller takes becomes what
// `pureCPU` stores.
//
// Which device is the CPU is read from the function that hands the options to
// E5RT: options that are not `fullyANEResident` get one device more, for what
// the Neural Engine cannot run. Where `pureCPU` exists it has to name the same.

import Foundation
import VPhonePatchKit

extension DyldSharedCacheTextRecognitionANEPatcher {
    /// What a compile option getter stores for its caller.
    struct CompileOptions: Equatable {
        /// The set of devices E5RT may compile for. Empty leaves it to E5RT.
        var devices: UInt64
        /// Whether every operation has to run on the Neural Engine.
        var fullyResident: Bool

        static let devicesOffset: Int32 = 0
        static let fullyResidentOffset: Int32 = 8
    }

    private static let optionsType = "_$s15TextRecognition36E5RTProgramLibraryCompilationOptionsV"
    static let neuralEngineOptionsSymbol = optionsType + "7pureANEACvgZ"
    static let cpuOptionsSymbol = optionsType + "7pureCPUACvgZ"
    static let initialOptionsSymbol = optionsType + "ACycfC"
    static let fullyResidentSymbol = optionsType + "16fullyANEResidentSbvg"
    static let deviceSetterSymbol = "_e5rt_e5_compiler_options_set_compute_device_types_mask"

    // MARK: - The options a caller takes

    /// The option makers the callers of the loader use. A caller with none of
    /// them would keep its devices unseen and is refused.
    static func optionMakers(
        loaderCalls: [UInt64], makers: [String: UInt64], calls: [UInt64: [UInt64]], starts: [UInt64], textEnd: UInt64,
    ) throws -> [String] {
        var used: Set<String> = []
        for call in loaderCalls {
            let caller = try function(containing: call, starts: starts, textEnd: textEnd)
            let taken = makers.filter { calls[$0.value, default: []].contains(where: caller.contains) }.keys
            guard !taken.isEmpty else {
                throw PatcherError.patchSiteNotFound("the function at 0x\(String(caller.lowerBound, radix: 16)) loads an E5 model with options from an unknown place")
            }
            used.formUnion(taken)
        }
        guard !used.isEmpty else {
            throw PatcherError.patchSiteNotFound("nothing in TextRecognition loads an E5 model")
        }
        return used.sorted()
    }

    /// Makes an option maker give the CPU's options: it continues in `pureCPU`,
    /// or stores what that would.
    static func compileOptionsEdit(
        name: String, maker: [ARM64Instruction], cpu: [ARM64Instruction]?, cpuDevice: UInt64,
    ) throws -> Edit {
        let wanted = CompileOptions(devices: cpuDevice, fullyResident: false)
        guard let first = maker.first?.address else { throw PatcherError.patchSiteNotFound("\(name): no code") }
        let replacement: Data
        if let cpu {
            guard compileOptions(of: cpu) == wanted, let target = cpu.first?.address,
                  let branch = ARM64Encoder.encodeB(from: Int(first), to: Int(target))
            else { throw PatcherError.patchSiteNotFound("\(cpuOptionsSymbol) does not name the CPU alone") }
            replacement = branch
        } else {
            replacement = try storing(wanted, at: first)
        }
        guard maker.count * 4 >= replacement.count else { throw PatcherError.patchSiteNotFound("\(name): too short") }
        if maker.prefix(replacement.count / 4).reduce(into: Data(), { $0 += $1.bytes }) == replacement {
            return Edit(address: first, replacement: replacement, alreadyPatched: true)
        }
        guard let options = compileOptions(of: maker), options.fullyResident, options.devices & cpuDevice == 0,
              options.devices.nonzeroBitCount == (name == neuralEngineOptionsSymbol ? 1 : 0)
        else {
            throw PatcherError.patchSiteNotFound("\(name) stores other options than expected")
        }
        return Edit(address: first, replacement: replacement, alreadyPatched: false)
    }

    /// A getter's body that stores the options through `x8`, read back by the
    /// reader that checks the framework's own.
    private static func storing(_ options: CompileOptions, at address: UInt64) throws -> Data {
        guard !options.fullyResident, let devices = UInt16(exactly: options.devices),
              let load = ARM64Encoder.encodeMovzW(rd: 9, imm16: devices),
              let store = ARM64Encoder.encodeStrXUnsignedOffset(rt: 9, rn: 8, offset: UInt32(CompileOptions.devicesOffset)),
              let clear = ARM64Encoder.encodeStrBUnsignedOffset(rt: 31, rn: 8, offset: UInt32(CompileOptions.fullyResidentOffset)),
              case let body = load + store + clear + ARM64.ret,
              compileOptions(of: ARM64Disassembler().disassemble(body, at: address)) == options
        else { throw PatcherError.patchSiteNotFound("no instructions store the CPU option") }
        return body
    }

    /// The options a getter returns through `x8`, when storing constants there
    /// is all it does.
    static func compileOptions(of code: [ARM64Instruction]) -> CompileOptions? {
        var constants: [Int: UInt64] = [:]
        var devices: UInt64?
        var fullyResident: Bool?
        func value(_ register: ARM64Register) -> UInt64? {
            isZero(register) ? 0 : number(of: register).flatMap { constants[$0] }
        }
        for instruction in code {
            if isReturn(instruction) {
                guard let devices, let fullyResident else { return nil }
                return CompileOptions(devices: devices, fullyResident: fullyResident)
            }
            guard let operands = instruction.detail?.operands, operands.count == 2, operands[0].type == .register else { return nil }
            switch instruction.mnemonic {
            case "mov":
                guard operands[1].type == .immediate, operands[1].imm >= 0,
                      let register = number(of: operands[0].reg), register != 8
                else { return nil }
                constants[register] = UInt64(operands[1].imm)
            case "str":
                guard operands[1].type == .memory, operands[1].mem.base == .x(8), operands[1].mem.disp == CompileOptions.devicesOffset,
                      devices == nil, let stored = value(operands[0].reg)
                else { return nil }
                devices = stored
            case "strb":
                guard operands[1].type == .memory, operands[1].mem.base == .x(8), operands[1].mem.disp == CompileOptions.fullyResidentOffset,
                      fullyResident == nil, let stored = value(operands[0].reg), stored <= 1
                else { return nil }
                fullyResident = stored == 1
            default:
                return nil
            }
        }
        return nil
    }

    // MARK: - Which device is the CPU

    /// The device that options get beside their own when they are not
    /// `fullyANEResident`.
    static func cpuDevice(step: [ARM64Instruction], setters: Set<UInt64>, fullyResident getter: [ARM64Instruction]) throws -> UInt64 {
        guard getter.count >= 2, isReturn(getter[1]), getter[0].mnemonic == "ldrb", let operands = getter[0].detail?.operands,
              operands.count == 2, operands[0].type == .register, operands[0].reg == .w(0), operands[1].type == .memory,
              operands[1].mem.base == .x(20), operands[1].mem.disp == CompileOptions.fullyResidentOffset
        else { throw PatcherError.patchSiteNotFound("\(fullyResidentSymbol) does not return the flag of the options") }
        func named(_ devices: UInt64, fullyResident: Bool) throws -> UInt64 {
            try devicesNamed(for: CompileOptions(devices: devices, fullyResident: fullyResident), by: step, setters: setters)
        }
        // A device the function does not know is dropped.
        let known = try (0 ..< 32).map { UInt64(1) << $0 }.filter { try named($0, fullyResident: true) == $0 }
        let completed = try known.map { try (own: $0, all: named($0, fullyResident: false)) }
        let added = completed.reduce(UInt64.max) { $0 & $1.all }
        guard known.count > 1, known.contains(added), completed.allSatisfy({ $0.all == $0.own | added }) else {
            throw PatcherError.patchSiteNotFound("the options of the E5 compiler do not show which device is the CPU")
        }
        return added
    }

    /// The devices the function hands E5RT for some options. Follows its code
    /// from the entry, with the options at `x20` (Swift's `self`), no error in
    /// `x21` and calls that succeed, and refuses what it cannot follow.
    static func devicesNamed(
        for options: CompileOptions, by step: [ARM64Instruction], setters: Set<UInt64>,
    ) throws -> UInt64 {
        enum Value: Equatable { case number(UInt64), options }
        var registers: [Int: Value] = [20: .options, 21: .number(0)]
        func value(_ register: ARM64Register) -> Value? {
            isZero(register) ? .number(0) : number(of: register).flatMap { registers[$0] }
        }
        func constant(_ operand: ARM64Operand) -> UInt64? {
            switch operand.type {
            case .immediate: return UInt64(bitPattern: operand.imm)
            case .register: if case let .number(number) = value(operand.reg) { return number } else { return nil }
            default: return nil
            }
        }
        func set(_ register: ARM64Register, _ value: Value?) {
            guard let index = number(of: register) else { return }
            if case let .number(number) = value, register == .w(index) {
                registers[index] = .number(number & 0xFFFF_FFFF)
            } else {
                registers[index] = value
            }
        }
        func refusal(_ instruction: ARM64Instruction?) -> PatcherError {
            .patchSiteNotFound("cannot follow the options to the E5 compiler\(instruction.map { " at 0x\(String($0.address, radix: 16))" } ?? "")")
        }

        var index = 0
        var visited: Set<Int> = []
        while step.indices.contains(index), visited.insert(index).inserted {
            let instruction = step[index]
            let operands = instruction.detail?.operands ?? []
            index += 1
            func jump() throws {
                guard let target = operands.last, target.type == .immediate,
                      let next = step.firstIndex(where: { $0.address == UInt64(bitPattern: target.imm) })
                else { throw refusal(instruction) }
                index = next
            }
            switch instruction.mnemonic {
            case "bl":
                guard let target = callTarget(instruction) else { throw refusal(instruction) }
                if setters.contains(target) {
                    guard case let .number(devices) = registers[1] else { throw refusal(instruction) }
                    return devices
                }
                for register in 0 ... 17 { registers[register] = nil }
                registers[0] = .number(0)
            case "b":
                try jump()
            case "cbz", "cbnz":
                guard operands.count == 2, let tested = constant(operands[0]) else { throw refusal(instruction) }
                if (tested == 0) == (instruction.mnemonic == "cbz") { try jump() }
            case "tbz", "tbnz":
                guard operands.count == 3, let tested = constant(operands[0]), operands[1].type == .immediate,
                      (0 ..< 64).contains(operands[1].imm)
                else { throw refusal(instruction) }
                if (tested >> UInt64(operands[1].imm) & 1 == 0) == (instruction.mnemonic == "tbz") { try jump() }
            case "mov" where operands.count == 2 && operands[0].type == .register:
                set(operands[0].reg, constant(operands[1]).map(Value.number) ?? (operands[1].type == .register ? value(operands[1].reg) : nil))
            case "orr" where operands.count == 3 && operands[0].type == .register && operands[2].shift.type == .none:
                let sides = (constant(operands[1]), constant(operands[2]))
                set(operands[0].reg, sides.0.flatMap { left in sides.1.map { .number(left | $0) } })
            case let access where operands.contains { $0.type == .memory && value($0.mem.base) == .options }:
                guard operands.count == 2, operands[0].type == .register, operands[1].mem.index == .invalid,
                      let register = number(of: operands[0].reg)
                else { throw refusal(instruction) }
                switch (access, operands[1].mem.disp) {
                case ("ldr", CompileOptions.devicesOffset) where operands[0].reg == .x(register):
                    registers[register] = .number(options.devices)
                case ("ldrb", CompileOptions.fullyResidentOffset):
                    registers[register] = .number(options.fullyResident ? 1 : 0)
                default:
                    throw refusal(instruction)
                }
            case let store where store.hasPrefix("st"):
                break
            case let branch where branch.hasPrefix("b") || isReturn(instruction):
                throw refusal(instruction)
            default:
                for operand in operands where operand.type == .register { set(operand.reg, nil) }
            }
        }
        throw refusal(nil)
    }

    private static func number(of register: ARM64Register) -> Int? {
        (0 ..< 31).first { register == .x($0) || register == .w($0) }
    }

    private static func isZero(_ register: ARM64Register) -> Bool {
        register == .wzr || register == .xzr
    }
}
