// KernelCustomFirmwarePatchVmMapEntryLayout.swift — The flags word of
// `struct vm_map_entry`, read from the kernel itself.
//
// Its place in the structure and the bits in it move between releases (current
// execute is bit 9 up to cloudOS 26.7 and bit 6 on 27.2), so the patches that
// test or copy those bits take them from `vm_map_entry_cs_associate`:
//
//     ldr  wF, [x1, #word]
//     tbnz wF, #currentX, 1f
//     tbz  x2, #remapProtCopy, <return>
//     tbnz wF, #maxX, <debug region>
//     ...
// 1:  tbnz x2, #remapProtCopy, <debug region>
//
// After the monitor took the region, the function sets `vme_permanent` and
// `csm_associated` together; when it refused, it takes execute out of both
// protections. The second is the proof of the two execute bits.

import Foundation
import VPhonePatchKit

struct KernelVmMapEntryLayout {
    /// `vm_map_entry_cs_associate(map, entry, flags)`.
    let associate: Int
    /// `vmkf_remap_prot_copy`, as `vm_map_protect` passes it.
    let remapProtCopy: UInt64
    let flagsOffset: Int32
    let currentExecute: UInt32
    let maxExecute: UInt32
    /// `vme_permanent` and `csm_associated`.
    let associatedBits: UInt32
    /// `vme_xnu_user_debug`.
    let userDebug: UInt32
}

extension KernelCustomFirmwarePatcher {
    private static let vmMapProtectPanic = "vm_map_protect(%p,0x%llx,0x%llx) new=0x%x wired=%x @%s:%d"

    /// The one function holding every ADRP+ADD reference to `string`.
    func functionReferencing(_ string: String) -> Int? {
        guard let strOff = buffer.findString(string) else { return nil }
        let starts = Set(findStringRefs(strOff).compactMap { findFunctionStart($0.adrpOff) })
        guard starts.count == 1, let fn = starts.first else { return nil }
        return fn
    }

    func moveImmediate(_ insn: ARM64Instruction, to rd: ARM64Register) -> Int64? {
        guard insn.mnemonic == "mov" || insn.mnemonic == "movz",
              let o = insn.detail?.operands, o.count == 2,
              o[0].type == .register, o[0].reg == rd, o[1].type == .immediate
        else { return nil }
        // Capstone folds the `lsl #n` of a movz alias into the immediate; a
        // shift it leaves on the operand is applied here.
        return o[1].shift.type == .lsl ? o[1].imm << Int64(o[1].shift.amount) : o[1].imm
    }

    func readVmMapEntryLayout() -> KernelVmMapEntryLayout? {
        guard let protect = functionReferencing(Self.vmMapProtectPanic) else {
            log("  [-] vm_map_protect not recovered from its panic")
            return nil
        }
        guard let call = findCsAssociateCall(in: protect) else {
            log("  [-] vm_map_protect: no unique `mov x2, #remap_prot_copy ; bl vm_map_entry_cs_associate`")
            return nil
        }
        let end = findFuncEnd(call.function, maxSize: 0x600)
        let code = disasm.disassemble(in: buffer.data, at: call.function, count: (end - call.function) / 4)
        let flagsBit = Int64(call.flags.trailingZeroBitCount)

        guard let (word, currentExecute, maxExecute) = executeTests(in: code, flagsBit: flagsBit) else {
            log("  [-] vm_map_entry_cs_associate: the tests of the two execute bits not found")
            return nil
        }
        let changes = flagsChanges(in: code, word: word)
        guard changes.cleared == [1 << currentExecute | 1 << maxExecute],
              changes.set.count == 2,
              let associated = changes.set.first(where: { $0.nonzeroBitCount == 2 }),
              let debug = changes.set.first(where: { $0.nonzeroBitCount == 1 })
        else {
            log("  [-] vm_map_entry_cs_associate: its changes to the flags word are not the known ones")
            return nil
        }
        return KernelVmMapEntryLayout(
            associate: call.function, remapProtCopy: call.flags, flagsOffset: word,
            currentExecute: currentExecute, maxExecute: maxExecute,
            associatedBits: associated, userDebug: UInt32(debug.trailingZeroBitCount),
        )
    }

    /// In vm_map_protect, `vm_map_entry_cs_associate(map, current, flags)` with
    /// flags = VM_MAP_KERNEL_FLAGS_NONE + vmkf_remap_prot_copy: a single-bit
    /// `mov x2, #imm` right before the `bl`, and a callee that tests that bit
    /// of x2 (`tbz/tbnz x2, #n`). Up to cloudOS 26.3 the flags take two registers,
    /// and `mov x3, #0` stands between the two. Exactly one such call.
    private func findCsAssociateCall(in protect: Int) -> (function: Int, flags: UInt64)? {
        let end = findFuncEnd(protect, maxSize: 0x2000)
        let count = (end - protect) / 4
        let w = disasm.disassemble(in: buffer.data, at: protect, count: count)
        guard w.count == count, count > 1 else { return nil }
        var hits: [(Int, UInt64)] = []
        for i in 1 ..< count where w[i].mnemonic == "bl" {
            let flags = i > 1 && moveImmediate(w[i - 1], to: .x(3)) == 0 ? w[i - 2] : w[i - 1]
            guard let imm = moveImmediate(flags, to: .x(2)), imm > 0,
                  imm & (imm - 1) == 0,
                  let callee = decodeBL(at: protect + i * 4), jbIsInCodeRange(callee)
            else { continue }
            let bit = Int64(UInt64(imm).trailingZeroBitCount)
            let body = disasm.disassemble(in: buffer.data, at: callee, count: 0x100 / 4)
            if body.contains(where: { bitTest($0)?.reg == .x(2) && bitTest($0)?.bit == bit }) {
                hits.append((callee, UInt64(imm)))
            }
        }
        guard Set(hits.map(\.0)).count == 1, let first = hits.first else { return nil }
        return first
    }

    private func bitTest(_ insn: ARM64Instruction) -> (reg: ARM64Register, bit: Int64, target: Int, ifSet: Bool)? {
        guard insn.mnemonic == "tbz" || insn.mnemonic == "tbnz", let o = insn.detail?.operands, o.count == 3,
              o[0].type == .register, o[1].type == .immediate, o[2].type == .immediate
        else { return nil }
        return (o[0].reg, o[1].imm, Int(o[2].imm), insn.mnemonic == "tbnz")
    }

    private func executeTests(
        in code: [ARM64Instruction], flagsBit: Int64,
    ) -> (word: Int32, currentExecute: UInt32, maxExecute: UInt32)? {
        var word: (reg: ARM64Register, disp: Int32)?
        for (i, insn) in code.enumerated() {
            if let access = entryAccess(insn, "ldr") {
                word = access
                continue
            }
            guard let word, i + 2 < code.count, let current = bitTest(insn), current.ifSet, current.reg == word.reg,
                  let second = code.first(where: { Int($0.address) == current.target }).flatMap(bitTest),
                  second.ifSet, second.reg == .x(2), second.bit == flagsBit
            else { continue }
            // Without current execute: the flag, then max execute.
            for j in (i + 1) ..< min(i + 5, code.count - 1) {
                guard let flag = bitTest(code[j]), !flag.ifSet, flag.reg == .x(2), flag.bit == flagsBit,
                      let max = bitTest(code[j + 1]), max.ifSet, max.reg == word.reg, max.target == second.target,
                      max.bit != current.bit, current.bit < 32, max.bit < 32
                else { continue }
                return (word.disp, UInt32(current.bit), UInt32(max.bit))
            }
        }
        return nil
    }

    /// `ldr`/`str wF, [x1, #disp]`.
    private func entryAccess(_ insn: ARM64Instruction, _ mnemonic: String) -> (reg: ARM64Register, disp: Int32)? {
        guard insn.mnemonic == mnemonic, let o = insn.detail?.operands, o.count == 2,
              o[0].type == .register, o[0].reg.name?.hasPrefix("w") == true,
              o[1].type == .memory, o[1].mem.base == .x(1), o[1].mem.index == .invalid
        else { return nil }
        return (o[0].reg, o[1].mem.disp)
    }

    /// The masks the function sets in and clears from the flags word: a load of
    /// it, the mask as an immediate or in a register, then `orr` or `and`.
    private func flagsChanges(in code: [ARM64Instruction], word: Int32) -> (set: Set<UInt32>, cleared: Set<UInt32>) {
        var set: Set<UInt32> = []
        var cleared: Set<UInt32> = []
        for i in code.indices.dropLast(2) {
            guard let load = entryAccess(code[i], "ldr"), load.disp == word else { continue }
            var masks: [ARM64Register: UInt32] = [:]
            for insn in code[(i + 1) ..< min(i + 4, code.count)] {
                guard let o = insn.detail?.operands else { break }
                if o.count == 2, o[0].type == .register, let imm = moveImmediate(insn, to: o[0].reg) {
                    masks[o[0].reg] = UInt32(truncatingIfNeeded: imm)
                    continue
                }
                guard insn.mnemonic == "orr" || insn.mnemonic == "and", o.count == 3, o[0].reg == load.reg, o[1].reg == load.reg,
                      let mask = o[2].type == .immediate ? UInt32(truncatingIfNeeded: o[2].imm) : masks[o[2].reg]
                else { break }
                if insn.mnemonic == "orr" { set.insert(mask) } else { cleared.insert(~mask) }
                break
            }
        }
        return (set, cleared)
    }
}
