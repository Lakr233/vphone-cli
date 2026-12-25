// KernelCustomFirmwarePatchSyscallmask.swift — CFW kernel patch: Sandbox installs no syscall filter masks
//
// A sandbox profile may carry three bitmaps, one each for BSD syscalls, Mach
// traps and kernel MIG routines. When a process gets such a profile, Sandbox's
// `syscallmask_apply_to_proc` hands them to the process, one call a kind:
//
//     mov  x19, x2                        ; the mask in the profile
//     cbz  x2, 1f
//     bl   _zone_require_ro               ; it lies in Sandbox's read-only zone
// 1:  ...                                 ; w3 = the bits this kind has
//     mov  x0, x21 ; mov x1, x20
//     mov  x2, x19                        ; <- mov x2, #0
//     <epilogue>
//     b    _proc_set_syscall_filter_mask
//
// `proc_set_syscall_filter_mask(p, which, maskptr, masklen)` (xnu,
// bsd/kern/kern_proc.c) takes a NULL mask for "no filter" and then does not
// look at the length. It is what every process without such a profile has, so
// nothing of Sandbox's is referenced from the process, and freeing the profile
// leaves nothing behind.
//
// Finder:
//   1. The function that references the three "failed to apply …" errors.
//   2. In it, the one callee called with w1 = 0, 1 and 2.
//   3. In that callee, the register that keeps x2, and the one `mov x2` from it
//      after the last call and before the first branch out of the function.
//   4. The branch must lead to the setter: a function that compares w1 with 1
//      and 2 and skips the length check on a NULL x2 once for each kind.

import Foundation
import VPhonePatchKit

extension KernelCustomFirmwarePatcher {
    static let syscallmaskPatch = "kernel-boot-syscallmask"

    @discardableResult
    func patchSyscallmaskApplyToProc() -> Bool {
        log("\n[CFW]_syscallmask_apply_to_proc: hand over no mask")

        guard let manager = findSyscallmaskManager() else {
            log("  [-] the function that reports the three mask errors not found")
            return false
        }
        guard let wrapper = findSyscallmaskWrapper(in: manager) else {
            log("  [-] no unique callee that takes the mask kinds 0, 1 and 2")
            return false
        }
        guard let site = findSyscallmaskArgument(in: wrapper) else {
            log("  [-] the mask argument of the setter call not found")
            return false
        }
        guard isSyscallmaskSetter(site.setter) else {
            log("  [-] 0x\(String(site.setter, radix: 16)) does not take a NULL mask for the three kinds")
            return false
        }

        let argument = buffer.readU32(at: site.argument)
        guard argument != ARM64Encoder.encodeMovzX(rd: 2, imm16: 0)?.loadLE(UInt32.self, at: 0) else {
            patchesInPlace.insert(Self.syscallmaskPatch)
            return true
        }
        guard let noMask = ARM64Encoder.encodeMovzX(rd: 2, imm16: 0) else { return false }
        emit(
            site.argument,
            noMask,
            patchID: Self.syscallmaskPatch + ".null_mask",
            virtualAddress: fileOffsetToVA(site.argument),
            description: "x2 = NULL, no filter [_syscallmask_apply_to_proc -> _proc_set_syscall_filter_mask]",
        )
        return true
    }

    // MARK: - Finders

    private func findSyscallmaskManager() -> Int? {
        var functions: Set<Int>?
        for error in [
            "failed to apply unix syscall mask",
            "failed to apply mach trap mask",
            "failed to apply kernel MIG routine mask",
        ] {
            guard let string = buffer.findString(error) else { return nil }
            let starts = Set(findStringRefs(string).compactMap { findFunctionStart($0.adrpOff) })
            functions = functions?.intersection(starts) ?? starts
        }
        guard let functions, functions.count == 1 else { return nil }
        return functions.first
    }

    private func findSyscallmaskWrapper(in manager: Int) -> Int? {
        var kinds: [Int: Set<Int64>] = [:]
        // The latest immediate in w1 since the last call.
        var kind: Int64?
        for offset in stride(from: manager, to: findFuncEnd(manager), by: 4) {
            if let target = decodeBL(at: offset) {
                if let kind { kinds[target, default: []].insert(kind) }
                kind = nil
            } else if let insn = disasAt(offset), let written = insn.detail?.operands.first,
                      written.type == .register, written.reg == .w(1) || written.reg == .x(1),
                      !insn.mnemonic.hasPrefix("st"), !insn.mnemonic.hasPrefix("cb"), !insn.mnemonic.hasPrefix("cmp")
            {
                let operands = insn.detail?.operands ?? []
                kind = insn.mnemonic == "mov" && operands.count == 2 && operands[1].type == .immediate ? operands[1].imm : nil
            }
        }
        let wrappers = kinds.filter { $0.value.isSuperset(of: [0, 1, 2]) }.map(\.key)
        guard wrappers.count == 1, let wrapper = wrappers.first else { return nil }
        return functionBody(at: wrapper)
    }

    /// The `mov x2, <the kept mask>` before the tail call, and where that leads.
    private func findSyscallmaskArgument(in wrapper: Int) -> (argument: Int, setter: Int)? {
        let end = findFuncEnd(wrapper, maxSize: 0x400)
        guard end - wrapper >= 8, let setter = jbDecodeBBranch(at: end - 4), jbIsInCodeRange(setter),
              setter < wrapper || setter >= end
        else { return nil }

        var kept: ARM64Register?
        var lastCall: Int?
        var arguments: [Int] = []
        for offset in stride(from: wrapper, to: end - 4, by: 4) {
            if decodeBL(at: offset) != nil {
                lastCall = offset
                arguments = []
                continue
            }
            guard let insn = disasAt(offset), insn.mnemonic == "mov",
                  let operands = insn.detail?.operands, operands.count == 2, operands[0].type == .register
            else { continue }
            if lastCall == nil, operands[1].type == .register, operands[1].reg == .x(2) {
                guard kept == nil else { return nil }
                kept = operands[0].reg
            } else if operands[0].reg == .x(2) {
                let isKept = operands[1].type == .register && operands[1].reg == kept
                let isNull = operands[1].type == .immediate && operands[1].imm == 0
                if isKept || isNull { arguments.append(offset) }
            }
        }
        guard kept != nil, lastCall != nil, arguments.count == 1, let argument = arguments.first else { return nil }
        return (argument, setter)
    }

    /// Whether the function a branch to `entry` reaches is
    /// `proc_set_syscall_filter_mask`, with its three NULL checks.
    private func isSyscallmaskSetter(_ entry: Int) -> Bool {
        let setter = functionBody(at: stubTarget(at: entry) ?? entry)
        guard jbIsInCodeRange(setter) else { return false }
        var kinds: Set<Int64> = []
        var nullChecks = 0
        for offset in stride(from: setter, to: findFuncEnd(setter, maxSize: 0x400), by: 4) {
            guard let insn = disasAt(offset), let operands = insn.detail?.operands, let first = operands.first,
                  first.type == .register
            else { continue }
            if insn.mnemonic == "cmp", first.reg == .w(1), operands.count == 2, operands[1].type == .immediate {
                kinds.insert(operands[1].imm)
            } else if insn.mnemonic == "cbz", first.reg == .x(2) {
                nullChecks += 1
            }
        }
        return kinds.isSuperset(of: [1, 2]) && nullChecks == 3
    }

    /// Where an authenticated stub between two parts of a collection leads:
    /// `adrp x17 ; add x17 ; ldr x16, [x17] ; braa x16, x17`.
    private func stubTarget(at entry: Int) -> Int? {
        let start = buffer.readU32(at: entry) == ARM64.btiCU32 ? entry + 4 : entry
        let insns = disasm.disassemble(in: buffer.data, at: start, count: 4)
        guard insns.count == 4, insns.map(\.mnemonic) == ["adrp", "add", "ldr", "braa"],
              let page = insns[0].detail?.operands, let add = insns[1].detail?.operands,
              let load = insns[2].detail?.operands, let jump = insns[3].detail?.operands,
              page.count == 2, add.count == 3, add[2].type == .immediate, load.count == 2, load[1].type == .memory,
              jump.count == 2, add[1].reg == page[0].reg, load[1].mem.base == add[0].reg, jump[0].reg == load[0].reg
        else { return nil }
        let slot = Int(page[1].imm + add[2].imm) + Int(load[1].mem.disp)
        guard slot >= 0, slot + 8 <= buffer.count else { return nil }
        let target = decodeChainedPtr(buffer.readU64(at: slot))
        return target >= 0 ? target : nil
    }
}
