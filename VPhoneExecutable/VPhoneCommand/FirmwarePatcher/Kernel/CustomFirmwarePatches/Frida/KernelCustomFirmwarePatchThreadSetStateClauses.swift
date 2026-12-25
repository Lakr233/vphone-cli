// KernelCustomFirmwarePatchThreadSetStateClauses.swift — optional Frida Stalker support.
//
// Three experimental relaxations of the permission chain thread_set_state walks,
// declared `kernel-exp-frida_*` in FirmwareKernelFridaPatchSet and blocked by
// every shipped preset, `experimental` included. They cover the refusals the
// entitlement flag alone does not: `kernel-exp-frida_thread_set_state_entitlement_flag`
// clears TSSF_CHECK_ENTITLEMENT, but the fast-allow needs that bit clear *and*
// TH_IN_MACH_EXCEPTION clear on the target thread, so a thread stopped in a Mach
// exception still walks the whole chain.
//
// One checkbox per clause that can refuse, so a guest can be set up for the tool
// in hand without anyone editing a kernelcache. Each ships off, so nothing here
// applies unless it is chosen.
//
// cloudOS 27 also added a MACF hook ahead of this chain. It is not patched here:
// on every kernel measured the only module holding that slot posts an audit
// record and returns 0 on every path, and the mixed kernel a guest boots carries
// none at all. The analysis is in the research note, and `cfw update-kernel`
// reflashes an existing machine if a later release gives that slot a module that
// votes.
//
// How to test on a guest; all three were measured this way on 27.2 (see the
// research note's runtime A/B):
//
//   tss_clause_exception — not with a stock frida-server: it carries
//     com.apple.private.thread-set-state, so the clause lets it through and the
//     entitlement flag alone is enough. Strip that one key, re-sign
//     (`vphone-cli sign --apple-adhoc`, or AMFI kills it) and run that server
//     with frida_thread_set_state_entitlement_flag on. Its spawn then dies in
//     EXC_GUARD / GUARD_TYPE_MACH_PORT, THREAD_SET_STATE; with this patch it
//     spawns and the agent attaches.
//
//   tss_clause_debug_flavors — turn frida_thread_set_state_entitlement_flag OFF
//     first, or there is nothing to see: with the flag cleared the fast-allow
//     fires before the chain is reached. Then, in an attached session,
//     `Process.enumerateThreads()[n].setHardwareBreakpoint(0, addr)` (or
//     setHardwareWatchpoint). Without this patch the target is killed; with it,
//     the call takes.
//
//   tss_clause_audit — refuses from cloudOS 26.6 on; 26.4 and 26.5 only report
//     such a call, and earlier kernels do not look at the token, so the patch is
//     not needed there. Frida cannot reach it: it installs EXCEPTION_DEFAULT
//     handlers, so the kernel never applies state from its reply, and the plain
//     thread_set_state path passes a null audit token. Drive it with a handler
//     in another task using EXCEPTION_STATE_IDENTITY | MACH_EXCEPTION_CODES and
//     ARM_THREAD_STATE64, replying PC+4 to the victim's `brk`: without this
//     patch the reply is not applied and the victim takes SIGTRAP; with it the
//     victim runs on. Build that harness arm64, not arm64e — signing a PC from
//     another process takes a PAC_EXCEPTION.
//
// Each patch is one conditional branch rewritten to the unconditional branch it
// already points at, so every replacement word comes from ARM64Encoder.encodeB.
// Every anchor is a decoded mnemonic/operand; none names a register, because the
// flags and audit-token registers differ between releases (26.4 uses `w6`/`x28`
// where 27.2 uses `w20`/`x27`).
//
// Reveal + validation: Research/KernelCustomFirmwarePatches/patch_thread_set_state.md.

import Foundation
import VPhonePatchKit

extension KernelCustomFirmwarePatcher {
    private static let tssClauseEntitlement = "com.apple.private.thread-set-state"
    /// TSSF_CHECK_ENTITLEMENT.
    private static let tssCheckEntitlementBit: Int64 = 9
    /// TH_IN_MACH_EXCEPTION is bit 15 of `thread->options`, read as a sign-extended
    /// halfword, so the clauses test the sign bit of the widened word.
    private static let tssInMachExceptionBit: Int64 = 31
    /// Flavors the debug-register clause gates: ARM_DEBUG_STATE (4),
    /// ARM_DEBUG_STATE32 (14), ARM_DEBUG_STATE64 (15).
    private static let tssDebugFlavorMask: Int64 = 0xC010

    /// Relax the checks between Frida and another thread's registers. Every site
    /// is optional and independently gated; a shape that does not resolve
    /// exactly once is skipped rather than guessed at.
    @discardableResult
    func patchThreadSetStateClauses() -> Bool {
        log("\n[FRIDA] thread_set_state: experimental permission-chain relaxations")

        guard let strOff = buffer.findString(Self.tssClauseEntitlement) else {
            log("  [~] thread-set-state entitlement string absent; skipping")
            return true
        }

        // Every entitlement-string ref lands in thread_set_state_internal, which is
        // the one function all three sites live in.
        let starts = Set(findStringRefs(strOff).compactMap { findFunctionStart($0.adrpOff) })
        guard starts.count == 1, let fnStart = starts.first else {
            log("  [~] entitlement checks not in a single recovered function (\(starts.count)); skipping")
            return true
        }
        let fnEnd = findFuncEnd(fnStart, maxSize: 0x1000)

        var insns: [Int: ARM64Instruction] = [:]
        var scan = fnStart
        while scan + 4 <= fnEnd {
            if let insn = disasAt(scan) { insns[scan] = insn }
            scan += 4
        }

        let allowed = resolveAllowLabel(insns, fnStart: fnStart, fnEnd: fnEnd)
        emitExceptionClause(insns, fnStart: fnStart, fnEnd: fnEnd)
        emitAuditClause(insns, fnStart: fnStart, fnEnd: fnEnd)
        emitDebugFlavorClause(insns, fnStart: fnStart, fnEnd: fnEnd, allowed: allowed)
        return true
    }

    // MARK: - The allow label

    /// The fast-allow test — `if (!(flags & TSSF_CHECK_ENTITLEMENT) &&
    /// !(thread->options & TH_IN_MACH_EXCEPTION)) goto allowed;` — is not patched;
    /// it is how the allow label is found, which the debug-flavor clause needs.
    private func resolveAllowLabel(_ insns: [Int: ARM64Instruction], fnStart: Int, fnEnd: Int) -> Int? {
        var found: [Int] = []
        for off in stride(from: fnStart, to: max(fnStart, fnEnd - 8), by: 4) {
            guard let flags = insns[off], flags.mnemonic == "tbnz",
                  testedBit(flags) == Self.tssCheckEntitlementBit,
                  let options = insns[off + 4], options.mnemonic == "ldrsh",
                  let inException = insns[off + 8], inException.mnemonic == "tbz",
                  testedBit(inException) == Self.tssInMachExceptionBit,
                  let allowed = branchTarget(inException)
            else { continue }
            found.append(allowed)
        }
        guard found.count == 1, let allowed = found.first else {
            log("  [~] fast-allow test: \(found.count) candidates; skipping the debug-flavor clause")
            return nil
        }

        // The allow label is the chain's join point, so several branches reach it.
        // One arrival would mean this is some other test that merely looks alike.
        let arrivals = insns.values.filter { isDirectBranch($0) && branchTarget($0) == allowed }.count
        guard arrivals >= 2 else {
            log("  [~] fast-allow target is not a shared join point (\(arrivals) arrivals); skipping the debug-flavor clause")
            return nil
        }
        return allowed
    }

    // MARK: - Cross-task while the target is in a Mach exception

    /// The clause's test, and where the calls it lets through go on.
    private func findExceptionClause(_ insns: [Int: ARM64Instruction], fnStart: Int, fnEnd: Int) -> (off: Int, target: Int)? {
        var found: [(off: Int, target: Int)] = []
        for off in stride(from: fnStart, to: fnEnd, by: 4) {
            guard let test = insns[off], test.mnemonic == "tbz",
                  testedBit(test) == Self.tssInMachExceptionBit,
                  let target = branchTarget(test)
            else { continue }
            // The clause is entered only when the target is also a different task,
            // so a same-task `b.eq` leaves by the same door within a few words.
            for forward in 1 ... 4 {
                guard let next = insns[off + 4 * forward] else { break }
                if next.mnemonic == "b.eq", branchTarget(next) == target {
                    found.append((off, target))
                    break
                }
            }
        }
        guard found.count == 1, let site = found.first else {
            log("  [~] in-exception cross-task clause: \(found.count) candidates; skipping")
            return nil
        }
        return site
    }

    private func emitExceptionClause(_ insns: [Int: ARM64Instruction], fnStart: Int, fnEnd: Int) {
        guard let site = findExceptionClause(insns, fnStart: fnStart, fnEnd: fnEnd) else { return }
        emitBranch(
            at: site.off, to: site.target,
            patchID: "kernel-exp-frida_tss_clause_exception",
            description: "drop the cross-task in-exception entitlement clause [thread_set_state, --frida]",
        )
    }

    // MARK: - The audit token must name the target

    private func emitAuditClause(_ insns: [Int: ARM64Instruction], fnStart: Int, fnEnd: Int) {
        var found: [(off: Int, target: Int)] = []
        for off in stride(from: fnStart, to: max(fnStart, fnEnd - 8), by: 4) {
            // A null token and a target outside a Mach exception leave by the same
            // door, which is what tells this `cbz` apart from the others.
            guard let test = insns[off], test.mnemonic == "cbz",
                  ARM64Inst.isCBZX(buffer.readU32(at: off)),
                  let target = branchTarget(test),
                  let options = insns[off + 4], options.mnemonic == "ldrsh",
                  let inException = insns[off + 8], inException.mnemonic == "tbz",
                  testedBit(inException) == Self.tssInMachExceptionBit,
                  branchTarget(inException) == target
            else { continue }
            found.append((off, target))
        }
        let identifier = "kernel-exp-frida_tss_clause_audit"
        // The clause stands between the in-exception one and the test of
        // TSSF_CHECK_ENTITLEMENT. Without it the first leads right to the second.
        if found.isEmpty, let previous = findExceptionClause(insns, fnStart: fnStart, fnEnd: fnEnd),
           let next = insns[previous.target], next.mnemonic == "tbz", testedBit(next) == Self.tssCheckEntitlementBit
        {
            reportNotNeeded(identifier, "this kernel's thread_set_state does not look at the caller's audit token")
            return
        }
        guard found.count == 1, let site = found.first else {
            log("  [~] audit-token clause: \(found.count) candidates; skipping")
            return
        }
        guard canLeave(insns, from: site.off + 4, before: site.target) else {
            reportNotNeeded(identifier, "this kernel reports a call with another process's audit token and refuses none")
            return
        }
        emitBranch(
            at: site.off, to: site.target,
            patchID: identifier,
            description: "drop the audit-token pid clause and its violation report [thread_set_state, --frida]",
        )
    }

    private func reportNotNeeded(_ identifier: String, _ fact: String) {
        log("  [=] \(identifier): \(fact)")
        if gate.isEnabled(identifier) { patchesNotNeeded[identifier] = fact }
    }

    /// Whether the code from `start` can leave the function without passing `join`.
    /// A trap is no way out.
    private func canLeave(_ insns: [Int: ARM64Instruction], from start: Int, before join: Int) -> Bool {
        var seen: Set<Int> = [join]
        var open = [start]
        while let off = open.popLast() {
            guard seen.insert(off).inserted else { continue }
            guard let insn = insns[off], !insn.isReturn else { return true }
            if insn.mnemonic == "brk" { continue }
            if isDirectBranch(insn) {
                guard let target = branchTarget(insn) else { return true }
                open.append(target)
                if insn.mnemonic == "b" { continue }
            }
            open.append(off + 4)
        }
        return false
    }

    // MARK: - Debug-register flavors

    /// The clause that makes ARM_DEBUG_STATE* need an entitlement — the hardware
    /// breakpoints and watchpoints Frida and lldb set.
    private func emitDebugFlavorClause(
        _ insns: [Int: ARM64Instruction], fnStart: Int, fnEnd: Int, allowed: Int?,
    ) {
        guard let allowed else { return }

        var masks: [Int] = []
        for off in stride(from: fnStart, to: fnEnd, by: 4) {
            guard let insn = insns[off], insn.mnemonic == "mov" || insn.mnemonic == "movz",
                  let ops = insn.detail?.operands, ops.count == 2,
                  ops[1].type == .immediate, ops[1].imm == Self.tssDebugFlavorMask
            else { continue }
            masks.append(off)
        }
        guard masks.count == 1, let mask = masks.first else {
            log("  [~] debug-flavor mask: \(masks.count) candidates; skipping")
            return
        }

        var siteOff: Int?
        for back in 1 ... 16 {
            let off = mask - 4 * back
            guard off >= fnStart, let insn = insns[off] else { break }
            if insn.mnemonic == "cbz", branchTarget(insn) == allowed {
                siteOff = off
                break
            }
        }
        guard let site = siteOff else {
            log("  [~] debug-flavor clause entry not found ahead of its mask; skipping")
            return
        }
        emitBranch(
            at: site, to: allowed,
            patchID: "kernel-exp-frida_tss_clause_debug_flavors",
            description: "let ARM_DEBUG_STATE flavors through without an entitlement [thread_set_state, --frida]",
        )
    }

    // MARK: - Helpers

    /// Assemble `b target` and record it, after round-tripping the word through the
    /// disassembler so a mis-encoded branch is never written.
    private func emitBranch(at offset: Int, to target: Int, patchID: String, description: String) {
        guard let bytes = ARM64Encoder.encodeB(from: offset, to: target),
              let check = disasm.disassembleOne(bytes, at: UInt64(offset)),
              check.mnemonic == "b",
              let ops = check.detail?.operands, ops.count == 1,
              ops[0].type == .immediate, Int(ops[0].imm) == target
        else {
            log("  [-] failed to assemble/verify branch at 0x\(String(format: "%X", offset))")
            return
        }
        emit(
            offset, bytes,
            patchID: patchID,
            virtualAddress: fileOffsetToVA(offset),
            description: description,
        )
    }

    /// The target of a direct or conditional branch, which is its last operand.
    private func branchTarget(_ insn: ARM64Instruction) -> Int? {
        guard isDirectBranch(insn), let last = insn.detail?.operands.last,
              last.type == .immediate
        else { return nil }
        return Int(last.imm)
    }

    private func isDirectBranch(_ insn: ARM64Instruction) -> Bool {
        switch insn.mnemonic {
        case "b", "tbz", "tbnz", "cbz", "cbnz": true
        default: insn.mnemonic.hasPrefix("b.")
        }
    }

    /// The bit a TBZ/TBNZ tests.
    private func testedBit(_ insn: ARM64Instruction) -> Int64? {
        guard insn.mnemonic == "tbz" || insn.mnemonic == "tbnz",
              let ops = insn.detail?.operands, ops.count == 3,
              ops[1].type == .immediate
        else { return nil }
        return ops[1].imm
    }
}
