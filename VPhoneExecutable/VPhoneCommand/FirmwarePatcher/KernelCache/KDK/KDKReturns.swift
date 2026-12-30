import VPhonePatchKit

/// Which functions come back to their caller.
///
/// The code after a call to one that does not is reached some other way, and a
/// register may hold something else there. A walk follows a function from its
/// start. At a call it waits until the called function is known to come back, so
/// functions that only call each other never are.
final class KDKReturns {
    private struct Waiting {
        let function: UInt64
        /// Where the walk goes on. Nil for a jump to another function: once that
        /// one comes back, so does this.
        let address: UInt64?
    }

    private let word: (UInt64) -> UInt32?
    private let function: (UInt64) -> KDKFunction?
    private let startupJumps: [UInt64: UInt64]
    private var returning = Set<UInt64>()
    private var started = Set<UInt64>()
    private var waiting: [UInt64: [Waiting]] = [:]
    private var walked: [UInt64: Set<UInt64>] = [:]
    private var work: [(function: UInt64, address: UInt64)] = []

    init(word: @escaping (UInt64) -> UInt32?, function: @escaping (UInt64) -> KDKFunction?, startupJumps: [UInt64: UInt64] = [:]) {
        self.word = word
        self.function = function
        self.startupJumps = startupJumps
    }

    /// Whether the function at `start` can come back. One this cannot read does.
    func comesBack(_ start: UInt64) -> Bool {
        begin(start)
        while let (function, address) = work.popLast() {
            if !returning.contains(function) {
                walk(function, from: address)
            }
        }
        return returning.contains(start)
    }

    private func begin(_ start: UInt64) {
        if started.insert(start).inserted {
            work.append((start, start))
        }
    }

    private func finish(_ start: UInt64) {
        var ended = [start]
        while let start = ended.popLast() {
            guard returning.insert(start).inserted else { continue }
            walked[start] = nil
            for next in waiting.removeValue(forKey: start) ?? [] {
                if let address = next.address {
                    work.append((next.function, address))
                } else {
                    ended.append(next.function)
                }
            }
        }
    }

    private func walk(_ start: UInt64, from address: UInt64) {
        guard walked[start, default: []].insert(address).inserted else { return }
        guard let own = function(start) else { return finish(start) }
        var pc = address
        while true {
            // Assembly may run on into the function behind it.
            guard own.contains(pc) else { return leave(start, to: pc) }
            guard let word = word(pc) else { return finish(start) }
            if KDKInstruction.ret(word) || KDKInstruction.br(word) || KDKInstruction.authJump(word) {
                return finish(start)
            }
            if KDKInstruction.brk(word) {
                return
            }
            if ARM64Inst.isBL(word), let callee = KDKInstruction.branch(word, pc) {
                if !returning.contains(callee) {
                    waiting[callee, default: []].append(.init(function: start, address: pc + 4))
                    return begin(callee)
                }
            } else if let target = KDKInstruction.branch(word, pc) ?? startupJumps[pc] {
                if own.contains(target) {
                    work.append((start, target))
                } else {
                    leave(start, to: target)
                }
                if KDKInstruction.b(word) {
                    return
                }
            }
            pc += 4
        }
    }

    private func leave(_ start: UInt64, to target: UInt64) {
        if returning.contains(target) {
            return finish(start)
        }
        waiting[target, default: []].append(.init(function: start, address: nil))
        begin(target)
    }
}
