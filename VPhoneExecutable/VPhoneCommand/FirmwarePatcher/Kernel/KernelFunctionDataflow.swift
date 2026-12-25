// KernelFunctionDataflow.swift — Where the values inside one kernel function come from.
//
// A finder that takes "the nearest BL before the string" or a structure offset
// written down once works until the compiler or the source moves something, and
// then it finds the wrong thing without a word. With this a finder asks what an
// instruction works on instead: "the call whose third argument is the result of
// vfs_context_current", "the offset from the process that is set and cleared".
//
// It reads one function at a time, follows its branches backward from the place
// of the question, and never guesses: a value it cannot follow is `.unknown`,
// which equals nothing but itself. Three limits to know when asking: a load names
// a place and not the moment it was read, a value that only a loop changes is
// reported as it enters the loop, and a stack slot is taken to keep its value over
// a call, which is true for spilled registers and not for a local whose address
// the callee gets.

import Foundation
import VPhonePatchKit

// MARK: - Values

/// The origin of a value. Addresses in the image are file offsets.
indirect enum KernelValue: Hashable, Sendable {
    /// x0...x7 as the caller passed them.
    case argument(Int)
    /// SP before the first instruction of the function.
    case entryStack
    /// TPIDR_EL1, the running thread.
    case currentThread
    case constant(UInt64)
    case sum(KernelValue, Int)
    /// What memory holds at a base plus a displacement.
    case load(KernelValue, Int)
    /// What the function at this file offset returned in x0.
    case result(Int)
    /// Several paths meet, each with its own value.
    case oneOf(Set<KernelValue>)
    /// Not followed; carries the index of the instruction that made it, or a
    /// negative number for what a register held on entry.
    case unknown(Int)

    func adding(_ displacement: Int) -> KernelValue {
        switch self {
        case let .constant(value): .constant(value &+ UInt64(bitPattern: Int64(displacement)))
        case let .sum(base, offset): offset &+ displacement == 0 ? base : .sum(base, offset &+ displacement)
        default: displacement == 0 ? self : .sum(self, displacement)
        }
    }

    /// The value taken as an address: what it is relative to, and how far.
    var address: (base: KernelValue, offset: Int) {
        if case let .sum(base, offset) = self {
            return (base, offset)
        }
        return (self, 0)
    }

    var alternatives: Set<KernelValue> {
        if case let .oneOf(values) = self {
            return values
        }
        return [self]
    }

    static func loaded(from address: KernelValue) -> KernelValue {
        let (base, offset) = address.address
        return .load(base, offset)
    }

    fileprivate static func merged(_ values: Set<KernelValue>) -> KernelValue? {
        let flat = values.reduce(into: Set<KernelValue>()) { $0.formUnion($1.alternatives) }
        return flat.count > 1 ? .oneOf(flat) : flat.first
    }
}

// MARK: - Function

final class KernelFunctionDataflow {
    /// File offset of the first instruction.
    let start: Int
    let instructions: [ARM64Instruction]
    /// Direct calls, with stubs and tail branches followed to the function itself.
    let calls: [(index: Int, target: Int)]

    private var predecessors: [[Int]]
    private var callTargets: [Int: Int] = [:]
    private var known: [Query: KernelValue] = [:]
    private var active: Set<Query> = []
    private var cuts = 0
    private var steps = 0

    /// - Parameter instructions: one entry for each word of the function, with
    ///   its file offset as the address.
    init(start: Int, instructions: [ARM64Instruction], callTarget: (Int) -> Int) {
        self.start = start
        self.instructions = instructions
        predecessors = Array(repeating: [], count: instructions.count)
        for (index, instruction) in instructions.enumerated() where instruction.mnemonic == "bl" {
            if let target = instruction.detail?.operands.first, target.type == .immediate {
                callTargets[index] = callTarget(Int(target.imm))
            }
        }
        calls = callTargets.sorted { $0.key < $1.key }.map { (index: $0.key, target: $0.value) }
        for index in instructions.indices {
            for next in successors(of: index) {
                predecessors[next].append(index)
            }
        }
    }

    func index(at offset: Int) -> Int? {
        let index = (offset - start) / 4
        return offset >= start && instructions.indices.contains(index) ? index : nil
    }

    // MARK: Control Flow

    private static let endMnemonics: Set<String> = [
        "ret", "retaa", "retab", "eret", "eretaa", "eretab", "brk", "udf", "br", "braa", "brab", "braaz", "brabz",
    ]

    /// Where a branch goes when it is taken, or nil outside this function.
    func branchTarget(of index: Int) -> Int? {
        let instruction = instructions[index]
        guard instruction.mnemonic == "b" || KernelPatcherBase.conditionalBranchMnemonics.contains(instruction.mnemonic),
              let target = instruction.detail?.operands.last(where: { $0.type == .immediate })
        else { return nil }
        return self.index(at: Int(target.imm))
    }

    func successors(of index: Int) -> [Int] {
        let instruction = instructions[index]
        guard instruction.isDecoded, !Self.endMnemonics.contains(instruction.mnemonic) else { return [] }
        let taken = branchTarget(of: index).map { [$0] } ?? []
        if instruction.mnemonic == "b" {
            return taken
        }
        return index + 1 < instructions.count ? taken + [index + 1] : taken
    }

    /// Every instruction that can run after `first`, itself included, without passing one of `barriers`.
    func reachable(from first: Int, avoiding barriers: Set<Int> = []) -> Set<Int> {
        guard instructions.indices.contains(first), !barriers.contains(first) else { return [] }
        var seen: Set<Int> = [first]
        var queue = [first]
        while let index = queue.popLast() {
            for next in successors(of: index) where !barriers.contains(next) && seen.insert(next).inserted {
                queue.append(next)
            }
        }
        return seen
    }

    // MARK: Questions

    /// The value of general register `number` just before the instruction at `index`.
    func register(_ number: Int, before index: Int) -> KernelValue {
        ask(.register(number), before: index)
    }

    /// The value an operand has for the instruction at `index`: a register or an immediate.
    func value(of operand: ARM64Operand, at index: Int) -> KernelValue {
        switch operand.type {
        case .immediate:
            return .constant(UInt64(bitPattern: operand.imm))
        case .register:
            if Self.isZero(operand.reg) {
                return .constant(0)
            }
            guard let place = Self.places[operand.reg] else { return .unknown(index) }
            return ask(place.location, before: index)
        default:
            return .unknown(index)
        }
    }

    /// The address the memory operand of the instruction at `index` names.
    func address(at index: Int) -> KernelValue? {
        guard let detail = instructions[index].detail,
              let memory = detail.operands.first(where: { $0.type == .memory })?.mem,
              let base = Self.places[memory.base]
        else { return nil }
        if memory.index != .invalid {
            // The first element of an array is the only one with a fixed place.
            guard let element = Self.places[memory.index], ask(element.location, before: index) == .constant(0) else { return nil }
        }
        let value = ask(base.location, before: index)
        return detail.postIndex ? value : value.adding(Int(memory.disp))
    }

    /// The eight bytes last stored at `address` before the instruction at `index`.
    func stored(at address: KernelValue, before index: Int) -> KernelValue {
        let (base, offset) = address.address
        return ask(.memory(base, offset), before: index)
    }

    /// The value at `offset` from SP as it is at `index`, such as an argument passed on the stack.
    func stack(_ offset: Int, before index: Int) -> KernelValue {
        stored(at: ask(.register(31), before: index).adding(offset), before: index)
    }

    // MARK: Places

    private enum Location: Hashable, Sendable {
        /// x0...x30, and 31 for SP.
        case register(Int)
        case vector(Int)
        case memory(KernelValue, Int)
    }

    private struct Query: Hashable {
        let location: Location
        let index: Int
    }

    private static let places: [ARM64Register: (location: Location, size: Int)] = {
        var places: [ARM64Register: (location: Location, size: Int)] = [.sp: (.register(31), 8)]
        for number in 0 ... 30 {
            places[.x(number)] = (.register(number), 8)
            places[.w(number)] = (.register(number), 4)
        }
        for number in 0 ... 31 {
            places[.q(number)] = (.vector(number), 16)
            places[.d(number)] = (.vector(number), 8)
            places[.s(number)] = (.vector(number), 4)
            places[.h(number)] = (.vector(number), 2)
            places[.b(number)] = (.vector(number), 1)
        }
        return places
    }()

    private static func isZero(_ register: ARM64Register) -> Bool {
        register == .xzr || register == .wzr
    }

    // MARK: Search

    private static let maxSteps = 400_000

    private func ask(_ location: Location, before index: Int) -> KernelValue {
        if active.isEmpty {
            steps = 0
        }
        return resolve(location, before: index) ?? .unknown(index)
    }

    /// nil when every path only leads back to the question itself.
    private func resolve(_ location: Location, before index: Int) -> KernelValue? {
        let query = Query(location: location, index: index)
        if let value = known[query] {
            return value
        }
        guard steps < Self.maxSteps, active.count < 64 else { return .unknown(index) }
        guard active.insert(query).inserted else {
            cuts += 1
            return nil
        }
        defer { active.remove(query) }

        let cutsBefore = cuts
        var found: Set<KernelValue> = []
        var seen: Set<Int> = []
        var queue = [index]
        while let current = queue.popLast() {
            steps += 1
            if current == 0 {
                found.insert(entryValue(of: location))
            }
            for previous in predecessors[current] where seen.insert(previous).inserted {
                if isStep(previous, of: location), isNextRound(previous, of: location, at: index) {
                    continue
                }
                switch effect(of: previous, on: location) {
                case .none: queue.append(previous)
                case let .sets(value): value.map { _ = found.insert($0) }
                }
            }
        }
        let value = KernelValue.merged(found)
        if cuts == cutsBefore {
            let settled = value ?? .unknown(index)
            known[query] = settled
            return settled
        }
        return value
    }

    /// Whether the instruction moves `location` on from its own old value: `add x8, x8, #8` or `[x8], #8`.
    private func isStep(_ index: Int, of location: Location) -> Bool {
        guard case .register = location, let detail = instructions[index].detail else { return false }
        if detail.writeback {
            return isBase(of: detail, location)
        }
        guard ["add", "sub"].contains(instructions[index].mnemonic), detail.operands.count == 3, detail.operands[2].type == .immediate else { return false }
        return detail.operands[0 ... 1].allSatisfy { $0.type == .register && Self.places[$0.reg]?.location == location }
    }

    /// Whether `step` moves on the value `index` has already seen: the function
    /// gets to `index` without it, and from there to it with the value still in place.
    private func isNextRound(_ step: Int, of location: Location, at index: Int) -> Bool {
        guard step == index || reachable(from: 0, avoiding: [step]).contains(index) else { return false }
        var seen: Set<Int> = [index]
        var queue = [index]
        while let current = queue.popLast() {
            if current == step {
                return true
            }
            guard !writes(current, location) else { continue }
            queue += successors(of: current).filter { seen.insert($0).inserted }
        }
        return false
    }

    private func entryValue(of location: Location) -> KernelValue {
        switch location {
        case .register(31): .entryStack
        case let .register(number) where number < 8: .argument(number)
        case let .register(number): .unknown(-1 - number)
        case let .vector(number): .unknown(-100 - number)
        case let .memory(base, offset): .load(base, offset)
        }
    }

    // MARK: Effects

    private enum Effect {
        case none
        case sets(KernelValue?)
    }

    private static let loadMnemonics: Set<String> = [
        "ldr", "ldur", "ldrh", "ldurh", "ldrb", "ldurb", "ldp", "ldnp", "ldar", "ldarh", "ldarb", "ldapr", "ldapur",
    ]
    private static let storeSizes: [String: Int?] = [
        "str": nil, "stur": nil, "stp": nil, "stnp": nil, "stlr": nil, "stlur": nil,
        "strh": 2, "sturh": 2, "stlrh": 2, "strb": 1, "sturb": 1, "stlrb": 1,
    ]

    private func isBase(of detail: ARM64InstructionDetail, _ location: Location) -> Bool {
        guard let memory = detail.operands.first(where: { $0.type == .memory })?.mem else { return false }
        return Self.places[memory.base]?.location == location
    }

    private func writtenOperand(of detail: ARM64InstructionDetail, _ location: Location) -> Int? {
        detail.operands.firstIndex { $0.type == .register && $0.writesRegister && Self.places[$0.reg]?.location == location }
    }

    /// Whether the instruction leaves something else in a register.
    private func writes(_ index: Int, _ location: Location) -> Bool {
        if instructions[index].isCall {
            if case .none = callEffect(of: index, on: location) {
                return false
            }
            return true
        }
        guard let detail = instructions[index].detail else { return !instructions[index].isDecoded }
        return detail.writeback && isBase(of: detail, location) || writtenOperand(of: detail, location) != nil
    }

    private func effect(of index: Int, on location: Location) -> Effect {
        let instruction = instructions[index]
        if instruction.isCall {
            return callEffect(of: index, on: location)
        }
        guard let detail = instruction.detail else {
            return instruction.isDecoded ? .none : .sets(.unknown(index))
        }
        if case let .memory(base, offset) = location {
            return storeEffect(of: index, base: base, offset: offset)
        }
        if detail.writeback, isBase(of: detail, location), let memory = detail.operands.first(where: { $0.type == .memory })?.mem {
            return .sets(resolve(location, before: index)?.adding(postIndexStep(detail) ?? Int(memory.disp)))
        }
        guard let written = writtenOperand(of: detail, location) else { return .none }
        return .sets(result(of: index, operand: written, detail: detail))
    }

    /// The step of `[xN], #step` when it is an operand of its own.
    private func postIndexStep(_ detail: ARM64InstructionDetail) -> Int? {
        guard detail.postIndex, let last = detail.operands.last, last.type == .immediate else { return nil }
        return Int(last.imm)
    }

    private func callEffect(of index: Int, on location: Location) -> Effect {
        switch location {
        case .register(0):
            .sets(callTargets[index].map { .result($0) } ?? .unknown(index))
        case let .register(number):
            number <= 18 || number == 30 ? .sets(.unknown(index)) : .none
        case let .vector(number):
            (8 ... 15).contains(number) ? .none : .sets(.unknown(index))
        case let .memory(base, _):
            base == .entryStack ? .none : .sets(.unknown(index))
        }
    }

    private func storeEffect(of index: Int, base: KernelValue, offset: Int) -> Effect {
        guard let narrow = Self.storeSizes[instructions[index].mnemonic],
              let detail = instructions[index].detail,
              let target = address(at: index)?.address, target.base == base
        else { return .none }
        var place = target.offset
        for operand in detail.operands where operand.type == .register {
            let size = narrow ?? Self.places[operand.reg]?.size ?? (operand.reg == .wzr ? 4 : 8)
            if offset >= place, offset < place + size {
                return .sets(part(of: value(of: operand, at: index), offset: offset - place, at: index))
            }
            if offset < place, offset + 8 > place {
                return .sets(.unknown(index))
            }
            place += size
        }
        return .none
    }

    /// What lies `offset` bytes into a stored value.
    private func part(of value: KernelValue, offset: Int, at index: Int) -> KernelValue {
        switch value {
        case _ where offset == 0: value
        case let .load(base, start): .load(base, start + offset)
        case .constant(0): value
        default: .unknown(index)
        }
    }

    // MARK: Results

    private func result(of index: Int, operand written: Int, detail: ARM64InstructionDetail) -> KernelValue? {
        let instruction = instructions[index]
        let operands = detail.operands
        func source(_ number: Int) -> KernelValue? {
            guard operands.indices.contains(number) else { return .unknown(index) }
            let operand = operands[number]
            if operand.type == .register, !Self.isZero(operand.reg), let place = Self.places[operand.reg] {
                return resolve(place.location, before: index)
            }
            return value(of: operand, at: index)
        }
        func immediate(_ number: Int) -> UInt64? {
            guard operands.indices.contains(number), operands[number].type == .immediate else { return nil }
            return UInt64(bitPattern: operands[number].imm) << UInt64(operands[number].shift.type == .lsl ? operands[number].shift.amount : 0)
        }
        let narrow = Self.places[operands[written].reg]?.size == 4

        if Self.loadMnemonics.contains(instruction.mnemonic) {
            return loaded(by: index, operand: written, detail: detail)
        }
        switch instruction.mnemonic {
        case "mov", "movz", "fmov", "movi":
            if let value = immediate(1) {
                return .constant(narrow ? value & 0xFFFF_FFFF : value)
            }
            return source(1)
        case "movn":
            return immediate(1).map { .constant(narrow ? ~$0 & 0xFFFF_FFFF : ~$0) } ?? .unknown(index)
        case "movk":
            guard case let .constant(value)? = source(0), let lane = immediate(1) else { return .unknown(index) }
            return .constant(value & ~(0xFFFF << UInt64(operands[1].shift.type == .lsl ? operands[1].shift.amount : 0)) | lane)
        case "adr", "adrp":
            return immediate(1).map { .constant($0) } ?? .unknown(index)
        case "add", "sub":
            guard let value = immediate(2), let step = Int(exactly: value) else { return .unknown(index) }
            return source(1)?.adding(instruction.mnemonic == "add" ? step : 0 &- step)
        case "csel":
            return KernelValue.merged(Set([source(1), source(2)].compactMap(\.self)))
        case "mrs":
            guard case let .register(number)? = Self.places[operands[written].reg]?.location,
                  ARM64Encoder.encodeMrsTPIDREL1(rt: UInt32(number)).map(Array.init) == instruction.bytes
            else { return .unknown(index) }
            return .currentThread
        case "pacia", "pacib", "pacda", "pacdb", "paciza", "pacizb", "pacdza", "pacdzb",
             "autia", "autib", "autda", "autdb", "autiza", "autizb", "autdza", "autdzb", "xpaci", "xpacd":
            // A signature changes neither the pointer nor what it points to.
            return source(0)
        default:
            return .unknown(index)
        }
    }

    private func loaded(by index: Int, operand written: Int, detail: ARM64InstructionDetail) -> KernelValue? {
        guard let source = address(at: index), let size = Self.places[detail.operands[written].reg]?.size else { return .unknown(index) }
        let first = source.adding(written * size)
        let (base, offset) = first.address
        guard base == .entryStack else { return .loaded(from: first) }
        guard let low = resolve(.memory(base, offset), before: index), size == 16 else {
            return resolve(.memory(base, offset), before: index)
        }
        // Sixteen bytes have one origin only when both halves share it.
        return resolve(.memory(base, offset + 8), before: index) == part(of: low, offset: 8, at: index) ? low : .unknown(index)
    }
}

// MARK: - Finding Functions

extension KernelCustomFirmwarePatcherBase {
    /// The function that contains `offset`: from the PACIBSP before it to the next one.
    func dataflow(ofFunctionAround offset: Int) -> KernelFunctionDataflow? {
        let raw = buffer.original
        guard let range = codeRanges.first(where: { offset >= $0.start && offset < $0.end }), range.end <= raw.count else { return nil }
        // A call may land on the BTI C pad, one word before the prologue.
        var first = offset & ~3
        if first + 8 <= range.end, raw.loadLE(UInt32.self, at: first) == ARM64.btiCU32,
           raw.loadLE(UInt32.self, at: first + 4) == ARM64.pacibspU32
        {
            first += 4
        }
        let limit = max(range.start, first - 0x10000)
        while raw.loadLE(UInt32.self, at: first) != ARM64.pacibspU32 {
            guard first - 4 >= limit else { return nil }
            first -= 4
        }
        let end = min(findFuncEnd(first, maxSize: 0x10000), range.end)
        guard end > first else { return nil }
        return dataflow(from: first, to: end)
    }

    private func dataflow(from first: Int, to end: Int) -> KernelFunctionDataflow {
        let instructions = stride(from: first, to: end, by: 4).map { offset in
            disasm.disassembleOne(in: buffer.original, at: offset) ?? ARM64Instruction(
                isDecoded: false, address: UInt64(offset), size: 4, bytes: [], mnemonic: "", operandString: "",
                detail: nil, isJump: false, isCall: false, isReturn: false,
            )
        }
        return KernelFunctionDataflow(start: first, instructions: instructions) { self.calledFunction(at: $0) }
    }

    /// The function a call to `target` ends up in, as the offset of its PACIBSP
    /// when it has one. A kext reaches the kernel through a stub that loads the
    /// address from a table, an exported name can be a single branch to the
    /// function behind it, and a 27 kernel puts a BTI C pad before the prologue.
    func calledFunction(at target: Int) -> Int {
        var target = target
        for _ in 0 ..< 4 {
            guard let next = stubTarget(at: target), jbIsInCodeRange(next) else { break }
            target = next
        }
        let raw = buffer.original
        if jbIsInCodeRange(target), jbIsInCodeRange(target + 4), target + 8 <= raw.count,
           raw.loadLE(UInt32.self, at: target) == ARM64.btiCU32,
           raw.loadLE(UInt32.self, at: target + 4) == ARM64.pacibspU32
        {
            return target + 4
        }
        return target
    }

    /// Where the code at `offset` goes when all it does is go somewhere else.
    private func stubTarget(at offset: Int) -> Int? {
        guard jbIsInCodeRange(offset), let first = disasm.disassembleOne(in: buffer.original, at: offset) else { return nil }
        if first.mnemonic == "b", let next = first.detail?.operands.first, next.type == .immediate {
            return Int(next.imm)
        }
        guard first.mnemonic == "adrp" else { return nil }
        let stub = (0 ..< 4).compactMap { disasm.disassembleOne(in: buffer.original, at: offset + $0 * 4) }
        guard stub.count == 4, ["br", "braa", "brab", "braaz", "brabz"].contains(stub[3].mnemonic),
              let register = stub[3].detail?.operands.first,
              case let .load(.constant(slot), displacement) = KernelFunctionDataflow(start: offset, instructions: stub, callTarget: { $0 })
                  .value(of: register, at: 3),
              let place = Int(exactly: slot).map({ $0 &+ displacement }), place >= 0, place <= buffer.original.count - 8
        else { return nil }
        return Int(buffer.original.loadLE(UInt64.self, at: place) & 0x3FFF_FFFF)
    }

    /// File offsets of every C string that `matches`, given some text all of them contain.
    func cStrings(containing text: String, where matches: (String) -> Bool = { _ in true }) -> [Int] {
        let raw = buffer.original
        var starts: Set<Int> = []
        for hit in buffer.findAll(Data(text.utf8)) {
            var first = hit
            while first > 0, raw[first - 1] != 0, hit - first < 1024 {
                first -= 1
            }
            var end = hit
            while end < raw.count, raw[end] != 0, end - hit < 1024 {
                end += 1
            }
            if matches(String(decoding: raw[first ..< end], as: UTF8.self)) {
                starts.insert(first)
            }
        }
        return starts.sorted()
    }

    /// The functions whose code names the C string at one of `offsets`.
    func functions(naming offsets: [Int]) -> [KernelFunctionDataflow] {
        var functions: [Int: KernelFunctionDataflow] = [:]
        for reference in offsets.flatMap({ findStringRefs($0) }) {
            if let function = dataflow(ofFunctionAround: reference.addOff) {
                functions[function.start] = function
            }
        }
        return functions.sorted { $0.key < $1.key }.map(\.value)
    }
}
