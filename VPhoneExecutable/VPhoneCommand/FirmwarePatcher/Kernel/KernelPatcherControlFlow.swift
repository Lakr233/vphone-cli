// KernelPatcherControlFlow.swift — Where a function ends, and which function is `_panic`.

import Foundation
import VPhonePatchKit

extension KernelPatcherBase {
    // MARK: - Function End

    /// The end of the function that starts at `funcStart`, at most `maxSize` on.
    ///
    /// A function without a frame has no `PACIBSP`, so the next `PACIBSP` may
    /// belong to the function after the next one. The end is therefore read
    /// from the control flow: the first instruction that leaves the function
    /// with no branch seen so far leading past it. The next `PACIBSP` stays the
    /// limit, and the answer when a jump table hides the rest of the body.
    ///
    /// Reads the unpatched image, so a site already rewritten does not move it.
    func findFuncEnd(_ funcStart: Int, maxSize: Int = 0x4000) -> Int {
        let raw = buffer.original
        func word(_ offset: Int) -> UInt32 { raw.loadLE(UInt32.self, at: offset) }

        let bound = min(funcStart + maxSize, raw.count & ~3)
        // The function's own `PACIBSP` may come after a landing pad, or after an
        // early return: then the instruction before it runs into it.
        var signed = word(funcStart) == ARM64.pacibspU32
        var limit = funcStart + 4
        while limit + 4 <= bound {
            if word(limit) == ARM64.pacibspU32 {
                guard !signed, KernelControlFlow(word(limit - 4), at: limit - 4).fallsThrough else { break }
                signed = true
            }
            limit += 4
        }
        limit = min(limit, bound)

        // The furthest offset a branch of the body leads to.
        var reach = funcStart
        // The return address was authenticated in this run of instructions, so
        // an unconditional branch hands over to another function.
        var leaving = false
        var offset = funcStart
        while offset + 4 <= limit {
            var ends = false
            switch KernelControlFlow(word(offset), at: offset) {
            case .none, .call:
                // Past a call that does not return, the next function begins at
                // its landing pad or where some call leads.
                if offset > funcStart + 4, offset > reach,
                   word(offset) == ARM64.btiCU32 || blIndex[offset] != nil
                {
                    return offset
                }
            case .authenticateReturn:
                leaving = true
            case let .conditional(target):
                if target > offset, target < limit {
                    reach = max(reach, target)
                }
            case let .jump(target):
                if !leaving, target > offset, target < limit {
                    reach = max(reach, target)
                }
                ends = true
                leaving = false
            case .indirectJump:
                guard leaving else { return limit }
                ends = true
                leaving = false
            case .leave:
                ends = true
                leaving = false
            case .trap:
                // The check of the authenticated return address traps inside an epilogue.
                ends = true
            }
            offset += 4
            if ends, offset > reach {
                return offset
            }
        }
        return limit
    }

    // MARK: - Panic

    /// Find `_panic`: the one function that most of its callers hand a format
    /// ending in the panic macro's ` @%s:%d`.
    ///
    /// Loggers are called far more often, and their formats may hold a plain
    /// `%s:%d`, so neither the number of calls nor that string says anything.
    /// Without such a function `panicOffset` stays nil, and a patch that needs
    /// it is missed instead of matching calls to something else.
    public func findPanic() {
        func log(_ message: String) {
            if verbose { print(message) }
        }
        panicOffset = nil
        let marker = Data("@%s:%d".utf8)
        var found: [(target: Int, confirmed: Int, callers: Int)] = []
        for (target, callers) in blIndex.sorted(by: { ($0.value.count, $1.key) > ($1.value.count, $0.key) }).prefix(64) {
            var formats = 0
            var confirmed = 0
            for caller in callers {
                guard let format = stringArgument(before: caller) else { continue }
                formats += 1
                if format.range(of: marker) != nil { confirmed += 1 }
            }
            if confirmed >= 3, confirmed * 2 > formats {
                found.append((target, confirmed, callers.count))
            }
        }
        guard let best = found.max(by: { $0.confirmed < $1.confirmed }) else {
            log("  [-] _panic not found: no function takes the panic macro's formats")
            return
        }
        // A wrapper with a few such callers of its own is no rival.
        guard !found.contains(where: { $0.target != best.target && $0.confirmed * 4 > best.confirmed }) else {
            log("  [-] _panic not unique: \(found.map { String(format: "0x%X (%d)", $0.target, $0.confirmed) })")
            return
        }
        panicOffset = best.target
        log(String(format: "  [*] _panic at foff 0x%X (%d callers, %d panic formats)", best.target, best.callers, best.confirmed))
    }

    /// The string an `ADRP x0 ; ADD x0, x0` in the eight instructions before
    /// the call at `caller` loads.
    private func stringArgument(before caller: Int) -> Data? {
        for add in stride(from: caller - 4, through: max(caller - 32, 4), by: -4) {
            let addWord = buffer.readU32(at: add)
            guard addWord & 0xFFC0_03FF == 0x9100_0000 else { continue }
            let adrpWord = buffer.readU32(at: add - 4)
            guard ARM64Inst.isADRP(adrpWord), ARM64Inst.rd(adrpWord) == 0 else { return nil }
            let imm21 = ((adrpWord >> 5) & 0x7FFFF) << 2 | ((adrpWord >> 29) & 3)
            let pages = Int(Int32(bitPattern: imm21 << 11) >> 11)
            let start = ((add - 4) & ~0xFFF) + (pages << 12) + Int((addWord >> 10) & 0xFFF)
            guard start >= 0, start < buffer.count else { return nil }
            let bytes = buffer.data[(buffer.data.startIndex + start) ..< (buffer.data.startIndex + min(start + 512, buffer.count))]
            return bytes.prefix { $0 != 0 }
        }
        return nil
    }
}

/// What one instruction does to the flow of control, read from its encoding.
enum KernelControlFlow {
    case none
    case call
    /// `autibsp`, `autiasp`: an epilogue has restored the return address.
    case authenticateReturn
    case conditional(target: Int)
    case jump(target: Int)
    case indirectJump
    case leave
    case trap

    /// Whether the next instruction in memory is the next one that runs. Not so
    /// after a call, which may be to a function that does not return.
    var fallsThrough: Bool {
        switch self {
        case .none, .authenticateReturn, .conditional: true
        case .call, .jump, .indirectJump, .leave, .trap: false
        }
    }

    init(_ word: UInt32, at offset: Int) {
        func target(_ field: UInt32, bits: UInt32) -> Int {
            offset + Int(Int32(bitPattern: field << (32 - bits)) >> (32 - bits)) * 4
        }
        if word & 0xFC00_0000 == 0x1400_0000 { // b
            self = .jump(target: target(word & 0x03FF_FFFF, bits: 26))
        } else if word & 0xFC00_0000 == 0x9400_0000 { // bl
            self = .call
        } else if word & 0xFF00_0000 == 0x5400_0000 || word & 0x7E00_0000 == 0x3400_0000 { // b.cond, cbz, cbnz
            self = .conditional(target: target((word >> 5) & 0x7FFFF, bits: 19))
        } else if word & 0x7E00_0000 == 0x3600_0000 { // tbz, tbnz
            self = .conditional(target: target((word >> 5) & 0x3FFF, bits: 14))
        } else if word & 0xFE00_0000 == 0xD600_0000 { // unconditional branch (register)
            switch (word >> 21) & 0xF {
            case 0, 8: self = .indirectJump // br, braa, brab
            case 1, 9: self = .call // blr, blraa, blrab
            default: self = .leave // ret, retaa, retab, eret
            }
        } else if word & 0xFFE0_001F == 0xD420_0000 || word & 0xFFFF_0000 == 0 { // brk, udf
            self = .trap
        } else if word == ARM64.autibsp.loadLE(UInt32.self, at: 0) || word == ARM64.autiasp.loadLE(UInt32.self, at: 0) {
            self = .authenticateReturn
        } else {
            self = .none
        }
    }
}
