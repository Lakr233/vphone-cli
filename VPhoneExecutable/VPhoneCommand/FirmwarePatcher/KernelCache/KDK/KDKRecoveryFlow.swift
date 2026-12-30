// Which page a register holds at an instruction with a page offset.
//
// A use counts only if each path to it has loaded the same page. A search along
// single paths from an ADRP also finds uses that another path reaches with an
// address of its own: relinked, `str x8, [x19, #0x110]` of a structure the caller
// passed would get the page offset of an unrelated variable.
import Foundation
import VPhonePatchKit

extension KDKRecovery {
    /// What a register holds on all the paths that lead to an instruction.
    enum PageState: Equatable {
        /// No path so far has written it.
        case unwritten
        /// Every path loaded this page, at one of these ADRPs.
        case page(UInt64, sources: [UInt64])
        /// Something else, or not the same on every path.
        case other

        func joined(_ next: PageState) -> PageState {
            if self == next || next == .unwritten {
                return self
            }
            if self == .unwritten {
                return next
            }
            guard case let .page(page, sources) = self, case let .page(nextPage, nextSources) = next, page == nextPage else {
                return .other
            }
            return .page(page, sources: Set(sources).union(nextSources).sorted())
        }
    }

    typealias Registers = [PageState]

    /// A function's instructions in blocks that are entered only at their start.
    private struct FlowGraph {
        let function: KDKFunction
        /// Instruction indexes from the function's start.
        var blocks: [Range<Int>] = []
        var successors: [[Int]] = []
        var isEntered: [Bool] = []
        var callees = Set<UInt64>()

        func address(_ index: Int) -> UInt64 {
            function.start + UInt64(index) * 4
        }
    }

    func recoverOff12(_ image: KDKImage, _ code: KDKCode, _ adrps: [UInt64: UInt64]) -> [KDKReference] {
        let functions = (functions[image.identifier] ?? []).filter { code.section.contains($0.start) }.sorted { $0.start < $1.start }
        let starts = functions.map(\.start)
        var pages: [Int: [UInt64: UInt64]] = [:]
        var result: [KDKReference] = []
        for (source, page) in adrps {
            let index = starts.upperBound(source) - 1
            if index >= 0, functions[index].contains(source) {
                pages[index, default: [:]][source] = page
            } else {
                result += usesOutsideFunctions(code, of: source, page: page)
            }
        }
        // An outlined function may load a page for its callers.
        var graphs: [Int: FlowGraph] = [:], references: [Int: [KDKReference]] = [:]
        var handedBack: [UInt64: Registers] = [:]
        for (index, pages) in pages {
            let graph = flowGraph(code, of: functions[index])
            graphs[index] = graph
            let (uses, atReturn) = pageUses(code, graph, pages: pages, handedBack: [:])
            references[index] = uses
            if let atReturn, atReturn.contains(where: { if case .page = $0 { true } else { false } }) {
                handedBack[functions[index].start] = atReturn
            }
        }
        if !handedBack.isEmpty {
            for index in functions.indices {
                let callees = graphs[index]?.callees ?? directCallees(code, of: functions[index])
                if callees.contains(where: { handedBack[$0] != nil }) {
                    references[index] = pageUses(code, graphs[index] ?? flowGraph(code, of: functions[index]),
                                                 pages: pages[index] ?? [:], handedBack: handedBack).uses
                }
            }
        }
        return result + references.values.flatMap(\.self)
    }

    /// A load of a page outside LC_FUNCTION_STARTS is followed to the end of its block.
    private func usesOutsideFunctions(_ code: KDKCode, of source: UInt64, page: UInt64) -> [KDKReference] {
        guard let load = code.word(source) else { return [] }
        let register = ARM64Inst.rd(load)
        var result: [KDKReference] = [], pc = source + 4
        while let word = code.word(pc), pc < source + 0x100 {
            if let offset = ARM64Encoder.decodePageOffset(word), ARM64Inst.rn(word) == register {
                result.append(.init(kind: 6, source: pc, target: page + UInt64(offset), extra: source))
            }
            if endsBlock(word) || isCall(word) || KDKInstruction.writes(word, register) {
                break
            }
            pc += 4
        }
        return result
    }

    private func isCall(_ word: UInt32) -> Bool {
        ARM64Inst.isBL(word) || KDKInstruction.blr(word) || KDKInstruction.authCall(word)
    }

    private func endsBlock(_ word: UInt32) -> Bool {
        !isCall(word) && (!KDKInstruction.linear(word) || KDKInstruction.ret(word) || KDKInstruction.brk(word) || KDKInstruction.authJump(word))
    }

    private func directCallees(_ code: KDKCode, of function: KDKFunction) -> Set<UInt64> {
        var result = Set<UInt64>()
        for pc in stride(from: function.start, to: function.end, by: 4) {
            if let word = code.word(pc), ARM64Inst.isBL(word), let callee = KDKInstruction.branch(word, pc) {
                result.insert(callee)
            }
        }
        return result
    }

    // MARK: - Control flow

    private func flowGraph(_ code: KDKCode, of function: KDKFunction) -> FlowGraph {
        var graph = FlowGraph(function: function)
        let words = stride(from: function.start, to: function.end, by: 4).map { code.word($0) }.prefix { $0 != nil }.map(\.unsafelyUnwrapped)
        guard !words.isEmpty else { return graph }
        /// The index of a place in this function.
        func index(_ target: UInt64) -> Int? {
            guard function.contains(target), (target - function.start) % 4 == 0 else { return nil }
            let index = Int((target - function.start) / 4)
            return index < words.count ? index : nil
        }
        var leaders: Set = [0], switches: [Int: [Int]] = [:], deadEnds = Set<Int>()
        for (i, word) in words.enumerated() {
            let pc = graph.address(i)
            if ARM64Inst.isBL(word), let callee = KDKInstruction.branch(word, pc) {
                graph.callees.insert(callee)
                if !returns.comesBack(callee) {
                    deadEnds.insert(i)
                    leaders.insert(i + 1)
                }
            } else if endsBlock(word) {
                leaders.insert(i + 1)
                if KDKInstruction.br(word) {
                    let targets = jumpTableTargets(code, at: pc, word: word).compactMap(index)
                    switches[i] = targets
                    leaders.formUnion(targets)
                } else if let target = KDKInstruction.branch(word, pc).flatMap(index) {
                    leaders.insert(target)
                }
            } else if let target = startupJumps[pc].flatMap(index) {
                leaders.formUnion([i + 1, target])
            }
        }
        let starts = leaders.filter { $0 < words.count }.sorted()
        graph.blocks = starts.indices.map { starts[$0] ..< ($0 + 1 < starts.count ? starts[$0 + 1] : words.count) }
        graph.successors = .init(repeating: [], count: starts.count)
        graph.isEntered = .init(repeating: false, count: starts.count)
        let blockAt = Dictionary(uniqueKeysWithValues: starts.enumerated().map { ($1, $0) })
        func connect(_ block: Int, _ next: Int) {
            guard next < starts.count, !graph.successors[block].contains(next) else { return }
            graph.successors[block].append(next)
            graph.isEntered[next] = true
        }
        var unknownJumps: [Int] = []
        for (block, range) in graph.blocks.enumerated() {
            let last = range.upperBound - 1, word = words[last]
            if KDKInstruction.br(word), let targets = switches[last] {
                targets.compactMap { blockAt[$0] }.forEach { connect(block, $0) }
                if targets.isEmpty {
                    unknownJumps.append(block)
                }
            } else if deadEnds.contains(last) || KDKInstruction.ret(word) || KDKInstruction.brk(word) || KDKInstruction.authJump(word) {
                continue
            } else {
                let pc = graph.address(last)
                if !isCall(word), let target = (KDKInstruction.branch(word, pc) ?? startupJumps[pc]).flatMap(index),
                   let next = blockAt[target]
                {
                    connect(block, next)
                }
                if !KDKInstruction.b(word) {
                    connect(block, block + 1)
                }
            }
        }
        // Compilers leave no code that nothing reaches: a jump whose table is not
        // understood leads there.
        for block in graph.blocks.indices.dropFirst() where !graph.isEntered[block] {
            let first = words[graph.blocks[block].lowerBound]
            if first != Self.pacibsp, first != Self.btiC {
                unknownJumps.forEach { connect($0, block) }
            }
        }
        return graph
    }

    private static let pacibsp: UInt32 = 0xD503_237F
    private static let btiC: UInt32 = 0xD503_245F

    // MARK: - Data flow

    /// The page offsets whose page is certain, and what the registers hold when
    /// the function returns, or nil if it never does.
    private func pageUses(_ code: KDKCode, _ graph: FlowGraph, pages: [UInt64: UInt64],
                          handedBack: [UInt64: Registers]) -> (uses: [KDKReference], atReturn: Registers?)
    {
        guard !graph.blocks.isEmpty else { return ([], nil) }
        // The caller passes x0...x8, the frame and the return address. The others
        // hold nothing the function may use before it writes them: a path that
        // has not is one the compiler knows not to be taken.
        let entry: Registers = (0 ..< 31).map { $0 <= 8 || $0 >= 29 ? .other : .unwritten }
        var before = [Registers?](repeating: nil, count: graph.blocks.count)
        func run(_ block: Int, _ use: (UInt64, UInt64, [UInt64]) -> Void = { _, _, _ in }) -> Registers {
            var registers = before[block]!
            for index in graph.blocks[block] {
                let pc = graph.address(index), word = code.word(pc)!
                if let offset = ARM64Encoder.decodePageOffset(word), ARM64Inst.rn(word) < 31,
                   case let .page(page, sources) = registers[Int(ARM64Inst.rn(word))]
                {
                    use(pc, page + UInt64(offset), sources)
                }
                step(code, word, at: pc, pages: pages, handedBack: handedBack, &registers)
            }
            return registers
        }
        var queue: [Int] = [], isQueued = [Bool](repeating: false, count: graph.blocks.count)
        func enter(_ block: Int, with registers: Registers) {
            let joined = before[block].map { old in zip(old, registers).map { $0.joined($1) } } ?? registers
            guard joined != before[block] else { return }
            before[block] = joined
            if !isQueued[block] {
                isQueued[block] = true
                queue.append(block)
            }
        }
        func settle() {
            var next = 0
            while next < queue.count {
                let block = queue[next]
                next += 1
                isQueued[block] = false
                let after = run(block)
                graph.successors[block].forEach { enter($0, with: after) }
            }
            queue.removeAll(keepingCapacity: true)
        }
        for block in graph.blocks.indices where block == 0 || !graph.isEntered[block] {
            enter(block, with: entry)
        }
        settle()
        // What is left are loops that nothing enters.
        for block in graph.blocks.indices where before[block] == nil {
            enter(block, with: entry)
            settle()
        }
        var uses: [KDKReference] = [], atReturn: Registers?
        for block in graph.blocks.indices {
            let after = run(block) { pc, target, sources in
                uses += sources.map { .init(kind: 6, source: pc, target: target, extra: $0) }
            }
            if KDKInstruction.ret(code.word(graph.address(graph.blocks[block].upperBound - 1))!) {
                atReturn = atReturn.map { old in zip(old, after).map { $0.joined($1) } } ?? after
            }
        }
        return (uses, atReturn)
    }

    private func step(_ code: KDKCode, _ word: UInt32, at pc: UInt64, pages: [UInt64: UInt64],
                      handedBack: [UInt64: Registers], _ registers: inout Registers)
    {
        if ARM64Inst.isADRP(word) {
            if ARM64Inst.rd(word) < 31 {
                registers[Int(ARM64Inst.rd(word))] = pages[pc].map { .page($0, sources: [pc]) } ?? .other
            }
        } else if word & 0xFFE0_FFE0 == 0xAA00_03E0 {
            // MOV between registers.
            if ARM64Inst.rd(word) < 31 {
                registers[Int(ARM64Inst.rd(word))] = ARM64Inst.rm(word) < 31 ? registers[Int(ARM64Inst.rm(word))] : .other
            }
        } else if isCall(word) {
            let callee = ARM64Inst.isBL(word) ? KDKInstruction.branch(word, pc) : nil
            for register in registers.indices where registers[register] != .other {
                switch register {
                case 0 ... 8, 29, 30:
                    registers[register] = .other
                case 9 ... 18:
                    // A function may be known to leave one of them alone.
                    if callee.map({ calleeWrites(code, at: $0, register: UInt32(register)) != (false, true) }) ?? true {
                        registers[register] = .unwritten
                    }
                default:
                    if let callee, calleeWrites(code, at: callee, register: UInt32(register)).0 {
                        registers[register] = .other
                    }
                }
            }
            if let callee, let after = handedBack[callee] {
                for register in after.indices {
                    if case .page = after[register] {
                        registers[register] = after[register]
                    }
                }
            }
        } else {
            var written = endsBlock(word) ? 0 : KDKInstruction.writtenRegisters(word)
            while written != 0 {
                registers[written.trailingZeroBitCount] = .other
                written &= written - 1
            }
        }
    }

    /// Whether a function writes the register before it saves it, and whether the
    /// answer is certain. Outlined functions write registers that others preserve.
    func calleeWrites(_ code: KDKCode, at start: UInt64, register: UInt32) -> (Bool, Bool) {
        var pc = start
        for _ in 0 ..< 64 {
            guard let word = code.word(pc) else { return (false, false) }
            if KDKInstruction.ret(word) {
                return (false, true)
            }
            if !KDKInstruction.linear(word) || KDKInstruction.authJump(word) || KDKInstruction.authCall(word) {
                return (false, false)
            }
            // Saved, to the stack or to where another register points in it, as the
            // copy routines do.
            if KDKInstruction.store(word) || KDKInstruction.storePair(word),
               ARM64Inst.rd(word) == register || (KDKInstruction.storePair(word) && (word >> 10) & 31 == register)
            {
                return (false, false)
            }
            if KDKInstruction.writes(word, register) {
                return (true, true)
            }
            pc += 4
        }
        return (false, false)
    }

    /// Where `adrp; add; ldrsw; adr; add; br` goes: a table of distances from the
    /// `adr`, with one entry more than the highest index the code admits.
    private func jumpTableTargets(_ code: KDKCode, at pc: UInt64, word branch: UInt32) -> [UInt64] {
        guard pc >= code.section.address + 24,
              let add = code.word(pc - 4), KDKInstruction.add(add), ARM64Inst.rn(branch) == ARM64Inst.rd(add),
              let load = code.word(pc - 12), load & 0xFFE0_FC00 == 0xB8A0_7800, ARM64Inst.rm(add) == ARM64Inst.rd(load),
              let low = code.word(pc - 16), KDKInstruction.add(low), ARM64Inst.rn(load) == ARM64Inst.rd(low),
              let adrp = code.word(pc - 20), ARM64Inst.isADRP(adrp), ARM64Inst.rn(low) == ARM64Inst.rd(adrp)
        else { return [] }
        let base = pc - 8, table = KDKInstruction.adrp(adrp, pc - 20) + UInt64(ARM64Encoder.decodePageOffset(low) ?? 0)
        // The comparison is right before, or a few instructions up where the index
        // is also masked against speculation.
        let compares = (6 ... 13).lazy.map { UInt64($0) * 4 }.filter { pc >= code.section.address + $0 }.compactMap { code.word(pc - $0) }
        guard let compare = compares.first(where: { $0 & 0x7F80_001F == 0x7100_001F && ARM64Inst.rn($0) == ARM64Inst.rm(load) }) else { return [] }
        let highest = UInt64((compare >> 10) & 0xFFF) << ((compare >> 22) & 1 == 1 ? 12 : 0)
        var result: [UInt64] = []
        for entry in 0 ... highest {
            guard let distance = code.word(table + entry * 4) else { break }
            result.append(base &+ UInt64(bitPattern: Int64(Int32(bitPattern: distance))))
        }
        return result
    }
}
