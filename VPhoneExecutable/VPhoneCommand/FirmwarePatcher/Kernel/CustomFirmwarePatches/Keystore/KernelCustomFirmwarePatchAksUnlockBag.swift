// KernelCustomFirmwarePatchAksUnlockBag.swift — CFW kernel patch: let the
// AppleSEPKeyStore keybag-unlock handler accept iOS 27's 5-scalar call.
//
// An iOS 26.6-or-newer userland's keybag unlock always sends scalarInputCount == 5
// (scalars[3] = flags & 1, scalars[4] = flags) — 26.5 and earlier send 4 — but the
// kernels before cloudOS 26.6 accept only 3 or 4:
//
//     bti  j
//     ldr  wC, [args, #0x28]     ; scalarInputCount
//     cmp  wC, #3 ; b.eq <count3>
//     cmp  wC, #4 ; b.ne <BadArgument>
//     ldr  wN, [args, #0x50]     ; scalarOutputCount
//     cbnz wN, <BadArgument>
//     ldr  xS, [args, #0x20]     ; scalars
//     ldr  xF, [xS, #0x18]       ; scalars[3]
//     cmp  xF, #0 ; cset wF, ne ; b <join>
//
// so every iOS 27 unlock returns kIOReturnBadArgument and escrow-bag unlock (what
// `backup2 encryption` needs) fails. The count-4 path reads only scalars[3], which
// iOS 27 fills with the same flag bit, so a count of 5 is routed to it unchanged.
//
// The `cmp wC, #4` is redirected into a cave that accepts 4 or 5 (both to the
// original count-4 path) and otherwise branches to the handler's own BadArgument.
//
// Finder: the user client's method switch has two cases of this shape, unlock and
// verify. Both hand their selector to the keybag permission check right after the
// arguments are read (`mov w1, #<selector> ; bl`), and the selector is the user
// client's interface to its callers: 12 is unlock. The argument offsets are those
// of `IOExternalMethodArguments`. From cloudOS 26.6 on the case has the third
// comparison itself (`cmp wC, #4 ; b.eq ; cmp wC, #5 ; b.ne <BadArgument>`), and
// there is nothing to write.

import Foundation
import VPhonePatchKit

extension KernelCustomFirmwarePatcher {
    static let aksUnlockBagPatch = "kernel-cfw-aks_unlock_bag"

    /// `aks_unlock_bag`'s selector in AppleSEPKeyStore's user client.
    private static let aksUnlockBagSelector: Int64 = 12

    /// Where a method's case tells the scalar counts apart.
    private struct AksCountCheck {
        /// `cmp wC, #4`.
        let site: Int
        let countRegister: UInt32
        let countFour: Int
        let badArgument: Int
        let acceptsFive: Bool
    }

    @discardableResult
    func patchAksUnlockBagCount5() -> Bool {
        log("\n[CFW]AppleSEPKeyStore aks_unlock_bag: accept scalarInputCount 5 (iOS 26.6+ userland)")

        guard let (ks, ke) = kernTextRange else {
            log("  [-] no kernel text range")
            return false
        }

        var checks: [AksCountCheck] = []
        for off in stride(from: ks, to: ke - 0x40, by: 4) where buffer.readU32(at: off) == ARM64.btiJU32 {
            if let check = aksCountCheck(at: off + 4, end: ke) { checks.append(check) }
        }
        guard checks.count == 1, let check = checks.first else {
            log("  [-] the unlock method's count check not found uniquely (\(checks.count))")
            return false
        }
        guard !check.acceptsFive else {
            log("  [=] the unlock method takes 5 scalars itself")
            patchesInPlace.insert(Self.aksUnlockBagPatch)
            return true
        }

        guard let cave = findCodeCave(size: 24) else {
            log("  [-] no code cave")
            return false
        }

        // site/cave/count4/bad are all in __TEXT_EXEC, so a branch delta computed
        // in file-offset space equals the VA-space delta.
        let accept = cave + 0x14
        let count = check.countRegister
        guard let cmp4 = ARM64Encoder.encodeCmpWImmediate(rn: count, imm12: 4),
              let eq4 = ARM64Encoder.encodeBCond(from: cave + 0x04, to: accept, condition: .eq),
              let cmp5 = ARM64Encoder.encodeCmpWImmediate(rn: count, imm12: 5),
              let eq5 = ARM64Encoder.encodeBCond(from: cave + 0x0C, to: accept, condition: .eq),
              let bBad = ARM64Encoder.encodeB(from: cave + 0x10, to: check.badArgument),
              let bCount4 = ARM64Encoder.encodeB(from: accept, to: check.countFour),
              let redirect = ARM64Encoder.encodeB(from: check.site, to: cave)
        else {
            log("  [-] branch encoding failed")
            return false
        }

        emit(
            check.site,
            redirect,
            patchID: Self.aksUnlockBagPatch + ".redirect",
            virtualAddress: fileOffsetToVA(check.site),
            description: "cmp w\(count),#4 -> b cave [aks_unlock_bag accept scalarInputCount 5]",
        )
        emit(
            cave,
            cmp4 + eq4 + cmp5 + eq5 + bBad + bCount4,
            patchID: Self.aksUnlockBagPatch + ".cave",
            virtualAddress: fileOffsetToVA(cave),
            description: "scalarInputCount 4 or 5 -> count-4 path, else BadArgument",
        )
        return true
    }

    // MARK: - Finder

    /// The count check of the unlock method, when its case starts at `start`.
    private func aksCountCheck(at start: Int, end: Int) -> AksCountCheck? {
        guard let count = aksArgument(at: start, offset: 0x28), !count.is64Bit,
              comparesCount(at: start + 4, count.into, with: 3), let three = aksBranch(at: start + 8), three.mnemonic == "b.eq",
              comparesCount(at: start + 12, count.into, with: 4), let four = aksBranch(at: start + 16)
        else { return nil }

        let countFour: Int
        let badArgument: Int
        let acceptsFive: Bool
        switch four.mnemonic {
        case "b.ne":
            countFour = start + 20
            badArgument = four.target
            acceptsFive = false
        case "b.eq":
            guard comparesCount(at: start + 20, count.into, with: 5),
                  let five = aksBranch(at: start + 24), five.mnemonic == "b.ne"
            else { return nil }
            countFour = four.target
            badArgument = five.target
            acceptsFive = true
        default:
            return nil
        }
        guard countFour > start, aksReadsFlag(from: countFour, arguments: count.base, end: end),
              acceptsFive || aksRefusesOutputs(at: countFour, arguments: count.base, badArgument: badArgument),
              aksSelector(from: countFour, end: end) == Self.aksUnlockBagSelector
        else { return nil }
        return AksCountCheck(
            site: start + 12, countRegister: count.number, countFour: countFour, badArgument: badArgument, acceptsFive: acceptsFive,
        )
    }

    /// Whether the count-4 path at `start` turns scalars[3] into a flag.
    private func aksReadsFlag(from start: Int, arguments: ARM64Register, end: Int) -> Bool {
        var scalars: ARM64Register?
        var flag: ARM64Register?
        for off in stride(from: start, to: min(start + 0x30, end), by: 4) {
            if let load = aksArgument(at: off, offset: 0x20), load.base == arguments, load.is64Bit {
                scalars = load.into
            } else if let base = scalars, let load = aksArgument(at: off, offset: 0x18), load.base == base, load.is64Bit {
                flag = load.into
            } else if let flag, let insn = disasAt(off), insn.mnemonic == "cmp",
                      let ops = insn.detail?.operands, ops.count == 2,
                      ops[0].type == .register, ops[0].reg == flag, ops[1].type == .immediate, ops[1].imm == 0
            {
                return true
            }
        }
        return false
    }

    /// `ldr wN, [args, #0x50] ; cbnz wN, <BadArgument>`.
    private func aksRefusesOutputs(at off: Int, arguments: ARM64Register, badArgument: Int) -> Bool {
        guard let outputs = aksArgument(at: off, offset: 0x50), outputs.base == arguments, !outputs.is64Bit,
              let branch = disasAt(off + 4), branch.mnemonic == "cbnz", let ops = branch.detail?.operands, ops.count == 2,
              ops[0].type == .register, ops[0].reg == outputs.into
        else { return false }
        return Int(ops[1].imm) == badArgument
    }

    /// The immediate in w1 at the first call the path from `start` makes.
    private func aksSelector(from start: Int, end: Int) -> Int64? {
        var off = start
        var selector: Int64?
        for _ in 0 ..< 32 {
            guard off >= 0, off + 4 <= end, let insn = disasAt(off) else { return nil }
            if insn.mnemonic == "bl" { return selector }
            if insn.mnemonic == "b" {
                guard let target = jbDecodeBBranch(at: off) else { return nil }
                off = target
                continue
            }
            if insn.isReturn { return nil }
            if insn.mnemonic == "mov", let ops = insn.detail?.operands, ops.count == 2,
               ops[0].type == .register, ops[0].reg == .w(1), ops[1].type == .immediate
            {
                selector = ops[1].imm
            }
            off += 4
        }
        return nil
    }

    private func aksArgument(
        at off: Int, offset: Int32,
    ) -> (into: ARM64Register, base: ARM64Register, number: UInt32, is64Bit: Bool)? {
        let word = buffer.readU32(at: off)
        guard let insn = disasAt(off), insn.mnemonic == "ldr", let ops = insn.detail?.operands, ops.count == 2,
              ops[0].type == .register, ops[1].type == .memory, ops[1].mem.index == .invalid, ops[1].mem.disp == offset
        else { return nil }
        let number = ARM64Inst.rd(word)
        guard ops[0].reg == .x(Int(number)) || ops[0].reg == .w(Int(number)) else { return nil }
        return (ops[0].reg, ops[1].mem.base, number, ops[0].reg == .x(Int(number)))
    }

    private func comparesCount(at off: Int, _ count: ARM64Register, with value: Int64) -> Bool {
        guard let insn = disasAt(off), insn.mnemonic == "cmp", let ops = insn.detail?.operands, ops.count == 2 else { return false }
        return ops[0].type == .register && ops[0].reg == count && ops[1].type == .immediate && ops[1].imm == value
    }

    private func aksBranch(at off: Int) -> (mnemonic: String, target: Int)? {
        guard let insn = disasAt(off), let target = conditionalBranchTarget(insn: insn) else { return nil }
        return (insn.mnemonic, target)
    }
}
