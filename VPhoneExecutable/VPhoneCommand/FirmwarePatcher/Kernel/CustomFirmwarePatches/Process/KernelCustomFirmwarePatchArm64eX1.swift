// ARM64E_X1 admission; reveal procedure is in Research/0_binary_patch_comparison.md.

import Foundation
import VPhonePatchKit

extension KernelCustomFirmwarePatcher {
    @discardableResult
    func patchArm64eX1Admission() -> Bool {
        let identifier = "kernel-boot-arm64e_x1"
        guard gate.isEnabled(identifier) else { return false }
        guard let (start, end) = kernTextRange else { return false }

        var grades: [(entry: Int, compare: Int)] = []
        let raw = buffer.original
        for block in stride(from: start, to: end, by: 0x4000) {
            let scanStart = max(start, block - 16)
            let stop = min(end, block + 0x4000 + 0x100)
            let instructions = disasm.disassemble(raw.subdata(in: scanStart ..< stop), at: UInt64(scanStart))
            for (index, instruction) in instructions.enumerated() where instruction.address >= UInt64(block) && instruction.address < UInt64(block + 0x4000) {
                guard x1RegImmediate(instruction, mnemonic: "cmp", register: .w(1), immediate: 2),
                      index >= 3, index + 7 < instructions.count
                else { continue }
                let tail = Array(instructions[(index - 3) ... (index + 7)])
                guard x1GradeTail(tail) else { continue }

                // ml_grade_binary has no PAC prologue; anchor its entry on the per-CPU load and BL xref.
                let compare = Int(instruction.address)
                let prefix = disasm.disassemble(in: raw, at: max(start, compare - 0x100), count: min(0x100, compare - start) / 4)
                let entries = prefix.filter { candidate in
                    guard candidate.mnemonic == "mrs", blIndex[Int(candidate.address)] != nil else { return false }
                    let head = disasm.disassemble(in: raw, at: Int(candidate.address), count: 3)
                    guard head.count == 3,
                          let register = head[0].detail?.operands.first?.reg,
                          let first = head[1].detail?.operands, first.count == 2,
                          first[0].type == .register, first[0].reg == register,
                          first[1].type == .memory, first[1].mem.base == register,
                          let second = head[2].detail?.operands, second.count == 2,
                          second[1].type == .memory, second[1].mem.base == register,
                          second[1].mem.disp == 8
                    else { return false }
                    return head[1].mnemonic == "ldr" && head[2].mnemonic == "ldr"
                }
                if entries.count == 1 { grades.append((Int(entries[0].address), compare)) }
            }
        }
        if grades.isEmpty, patchHostSubtypeArm64eX1Grade(identifier: identifier, start: start, end: end) {
            return true
        }
        guard grades.count == 1 else {
            log("  [-] ARM64E_X1: ml_grade_binary not unique (\(grades.count))")
            return false
        }
        let grade = grades[0]
        var execSites: [(offset: Int, register: UInt32)] = []
        for caller in blIndex[grade.entry] ?? [] {
            let instructions = disasm.disassemble(in: raw, at: caller + 4, count: 32)
            for index in instructions.indices where index >= 2 && index + 6 < instructions.count {
                if let register = x1ExecPACGate(Array(instructions[(index - 2) ... (index + 6)])) {
                    execSites.append((Int(instructions[index].address), register))
                }
            }
        }
        guard execSites.count == 1 else {
            log("  [-] ARM64E_X1: exec IMGPF_NOJOP gate not unique (\(execSites.count))")
            return false
        }

        // The successful shared-region path retains subtype 2 for the existing auth pagers.
        guard let shared = x1ExecSharedRegionGate(after: execSites[0].offset) else {
            log("  [-] ARM64E_X1: exec shared-region PAC gate not unique")
            return false
        }
        let sites: [(offset: Int, register: UInt32, name: String)] = [
            (grade.compare, 1, "grade"),
            (execSites[0].offset, execSites[0].register, "exec_ptrauth"),
            (shared.offset, shared.register, "exec_shared_region"),
        ]
        guard let cave = findCodeCave(size: sites.count * 12) else {
            log("  [-] ARM64E_X1: no executable cave")
            return false
        }
        var writes: [(offset: Int, data: Data, name: String)] = []
        for (index, site) in sites.enumerated() {
            let trampoline = cave + index * 12
            guard let entry = ARM64Encoder.encodeB(from: site.offset, to: trampoline),
                  let cmp = ARM64Encoder.encodeCmpWImmediate(rn: site.register, imm12: 12),
                  let ccmp = ARM64Encoder.encodeCcmpWImmediate(rn: site.register, imm5: 2, nzcv: 6, condition: .ne),
                  let resume = ARM64Encoder.encodeB(from: trampoline + 8, to: site.offset + 4)
            else { return false }
            // NZCV=0110 makes subtype 12 equivalent to CMP Wn,#2 with Wn=2.
            writes.append((trampoline, cmp + ccmp + resume, site.name + ".cave"))
            writes.append((site.offset, entry, site.name))
        }
        for write in writes {
            emit(write.offset, write.data, patchID: identifier + "." + write.name,
                 virtualAddress: fileOffsetToVA(write.offset),
                 description: "ARM64E_X1 subtype 12 or legacy subtype 2 [\(write.name)]")
        }
        return true
    }

    private func x1RegImmediate(_ instruction: ARM64Instruction, mnemonic: String, register: ARM64Register, immediate: Int64) -> Bool {
        guard instruction.mnemonic == mnemonic, let ops = instruction.detail?.operands, ops.count == 2 else { return false }
        return ops[0].type == .register && ops[0].reg == register && ops[1].type == .immediate && ops[1].imm == immediate
    }

    private func x1ExecSharedRegionGate(after execCompare: Int) -> (offset: Int, register: UInt32)? {
        let instructions = disasm.disassemble(in: buffer.original, at: execCompare + 4,
                                              count: min(0x800, buffer.original.count - execCompare - 4) / 4)
        var hits: [(Int, UInt32)] = []
        for index in instructions.indices where index >= 2 && index + 3 < instructions.count {
            let i = Array(instructions[(index - 2) ... (index + 3)])
            guard i[0].mnemonic == "ldr", let load = i[0].detail?.operands, load.count == 2,
                  load[0].type == .register, load[1].type == .memory,
                  i[1].mnemonic == "and", let mask = i[1].detail?.operands, mask.count == 3,
                  mask[0].reg == load[0].reg, mask[1].reg == load[0].reg,
                  mask[2].type == .immediate, mask[2].imm == 0x0FFF_FFFF,
                  x1RegImmediate(i[2], mnemonic: "cmp", register: load[0].reg, immediate: 2),
                  let reject = x1BranchTarget(i[3], mnemonic: "b.ne"),
                  i[4].mnemonic == "ldr", let flags = i[4].detail?.operands, flags.count == 2,
                  flags[1].type == .memory, flags[1].mem.disp == 0x48,
                  x1BranchTarget(i[5], mnemonic: "tbnz") == reject,
                  let bit = i[5].detail?.operands, bit.count == 3,
                  bit[0].reg == flags[0].reg, bit[1].type == .immediate, bit[1].imm == 31
            else { continue }
            let failure = disasm.disassemble(in: buffer.original, at: reject, count: 1)
            guard failure.count == 1, let subtypeRegister = failure[0].detail?.operands.first?.reg,
                  x1RegImmediate(failure[0], mnemonic: "mov", register: subtypeRegister, immediate: 0),
                  x1SelectsARM64eRegion(from: Int(i[5].address) + 4, register: subtypeRegister, reject: reject),
                  let register = (0 ... 30).first(where: { ARM64Register.w($0) == load[0].reg })
            else { continue }
            hits.append((Int(i[2].address), UInt32(register)))
        }
        return hits.count == 1 ? hits[0] : nil
    }

    /// Whether every path from `accepted` gives `register` the subtype 2 before
    /// the function returns or comes to `reject`. Where the compiler puts the
    /// block that does so differs: right before `reject` from 26.4 beta on, further
    /// on in the function on 26.1 to 26.3.
    private func x1SelectsARM64eRegion(from accepted: Int, register: ARM64Register, reject: Int) -> Bool {
        let raw = buffer.original
        var seen: Set<Int> = [accepted]
        var queue = [accepted]
        var selected = false
        while let offset = queue.popLast() {
            guard seen.count <= 512, offset != reject, offset >= 0, offset + 4 <= raw.count,
                  let instruction = disasAt(offset)
            else { return false }
            if x1RegImmediate(instruction, mnemonic: "mov", register: register, immediate: 2) {
                selected = true
                continue
            }
            let next: [Int]
            switch KernelControlFlow(raw.loadLE(UInt32.self, at: offset), at: offset) {
            case .none, .call, .authenticateReturn: next = [offset + 4]
            case let .conditional(target): next = [offset + 4, target]
            case let .jump(target): next = [target]
            case .trap: next = []
            case .indirectJump, .leave: return false
            }
            queue += next.filter { seen.insert($0).inserted }
        }
        return selected
    }

    private func x1BranchTarget(_ instruction: ARM64Instruction, mnemonic: String) -> Int? {
        guard instruction.mnemonic == mnemonic, let op = instruction.detail?.operands.last, op.type == .immediate else { return nil }
        return Int(exactly: op.imm)
    }

    private func x1ReturnsGrade(at offset: Int, grade: Int64) -> Bool {
        let instructions = disasm.disassemble(in: buffer.original, at: offset, count: 2)
        return instructions.count == 2 && x1RegImmediate(instructions[0], mnemonic: "mov", register: .w(0), immediate: grade)
            && instructions[1].mnemonic == "ret"
    }

    private func x1GradeTail(_ i: [ARM64Instruction]) -> Bool {
        guard let all = x1BranchTarget(i[0], mnemonic: "cbz"), i[0].detail?.operands.first?.reg == .w(1),
              x1ReturnsGrade(at: all, grade: 9),
              x1RegImmediate(i[1], mnemonic: "cmp", register: .w(1), immediate: 1),
              let v8 = x1BranchTarget(i[2], mnemonic: "b.eq"), x1ReturnsGrade(at: v8, grade: 10),
              let reject = x1BranchTarget(i[4], mnemonic: "b.ne"), x1ReturnsGrade(at: reject, grade: 0),
              x1RegImmediate(i[5], mnemonic: "tst", register: .w(2), immediate: 0x0F00_0000),
              i[6].mnemonic == "mov", let mov = i[6].detail?.operands, mov.count == 2,
              mov[0].type == .register, mov[1].type == .immediate, mov[1].imm == 11,
              i[7].mnemonic == "cinc", let cinc = i[7].detail?.operands, cinc.count == 2,
              cinc[0].reg == mov[0].reg, cinc[1].reg == mov[0].reg,
              i[8].mnemonic == "and", let result = i[8].detail?.operands, result.count == 3,
              result[0].reg == .w(0), result[1].reg == mov[0].reg, result[2].reg == .w(2),
              i[9].mnemonic == "ret"
        else { return false }
        return true
    }

    private func x1ExecPACGate(_ i: [ARM64Instruction]) -> UInt32? {
        guard i[0].mnemonic == "ldr", let load = i[0].detail?.operands, load.count == 2,
              load[0].type == .register, load[1].type == .memory, load[1].mem.disp == 8,
              i[1].mnemonic == "and", let mask = i[1].detail?.operands, mask.count == 3,
              mask[0].reg == load[0].reg, mask[1].reg == load[0].reg,
              mask[2].type == .immediate, mask[2].imm == 0x0FFF_FFFF,
              x1RegImmediate(i[2], mnemonic: "cmp", register: load[0].reg, immediate: 2),
              let disabled = x1BranchTarget(i[3], mnemonic: "b.ne"),
              i[4].mnemonic == "and", let clear = i[4].detail?.operands, clear.count == 3,
              clear[2].type == .immediate, clear[2].imm == 0x7FFF_FFFF,
              let common = x1BranchTarget(i[5], mnemonic: "b"),
              x1RegImmediate(i[6], mnemonic: "mov", register: .w(0), immediate: 86)
        else { return nil }
        let set = disasm.disassemble(in: buffer.original, at: disabled, count: 1)
        let store = disasm.disassemble(in: buffer.original, at: common, count: 1)
        guard set.count == 1, set[0].mnemonic == "orr", let ops = set[0].detail?.operands, ops.count == 3,
              ops[0].reg == clear[0].reg, ops[1].reg == clear[1].reg,
              ops[2].type == .immediate, UInt32(truncatingIfNeeded: ops[2].imm) == 0x8000_0000,
              store.count == 1, store[0].mnemonic == "str", let str = store[0].detail?.operands, str.count == 2,
              str[0].reg == clear[0].reg, str[1].type == .memory, str[1].mem.disp == 0x48
        else { return nil }
        return (0 ... 30).first(where: { ARM64Register.w($0) == load[0].reg }).map(UInt32.init)
    }

    /// 27-era research-board kernels (`vresearch101`, cloudOS 27.2) already carry
    /// subtype-12 support in `exec_mach_imgact` and `vm_shared_region`, and carry
    /// a subtype-12 grading arm in `ml_grade_binary`, but gate that arm on
    /// `cpu_datap->cpu_subtype == 12` while booting with `cpu_subtype == 2`.
    /// Route the `cpu_subtype == 2` branch to the subtype-12 grading arm (which
    /// admits 0, 1, 2, and 12 with the same grades for 0/1/2).
    private func patchHostSubtypeArm64eX1Grade(identifier: String, start: Int, end: Int) -> Bool {
        let raw = buffer.original
        var candidates: [(entry: Int, branchOffset: Int, x1HostArm: Int)] = []

        for block in stride(from: start, to: end, by: 0x4000) {
            let scanStart = max(start, block - 32)
            let stop = min(end, block + 0x4000 + 0x100)
            let instructions = disasm.disassemble(raw.subdata(in: scanStart ..< stop), at: UInt64(scanStart))
            for (index, instruction) in instructions.enumerated()
                where instruction.address >= UInt64(block) && instruction.address < UInt64(block + 0x4000)
            {
                guard index >= 4, index + 8 < instructions.count,
                      instruction.mnemonic == "mrs"
                else { continue }
                let prologue = Array(instructions[(index - 4) ..< index])
                let head = Array(instructions[index ... (index + 8)])
                guard let candidate = matchHostSubtypeGrade(prologue: prologue, head: head) else { continue }
                candidates.append(candidate)
            }
        }

        guard candidates.count == 1 else { return false }
        let candidate = candidates[0]

        var execCallers = 0
        for caller in callers(of: candidate.entry) {
            let postCall = disasm.disassemble(in: raw, at: caller + 4, count: 12)
            if x1NativeExecPACGate(postCall) {
                execCallers += 1
            }
        }
        guard execCallers == 1 else {
            log("  [-] ARM64E_X1: 27-kernel exec PAC gate not unique (\(execCallers))")
            return false
        }

        guard let replacement = ARM64Encoder.encodeBCond(
            from: candidate.branchOffset,
            to: candidate.x1HostArm,
            condition: .eq,
        ) else { return false }

        emit(
            candidate.branchOffset,
            replacement,
            patchID: identifier + ".host_subtype_grade",
            virtualAddress: fileOffsetToVA(candidate.branchOffset),
            description: "ARM64E_X1 subtype 12 admission on subtype-2 kernel [ml_grade_binary]",
        )
        return true
    }

    private func matchHostSubtypeGrade(
        prologue: [ARM64Instruction],
        head: [ARM64Instruction],
    ) -> (entry: Int, branchOffset: Int, x1HostArm: Int)? {
        guard prologue.count == 4, head.count == 9,
              let tpidrReg = head[0].detail?.operands.first?.reg,
              head[1].mnemonic == "ldr", let perCPU = head[1].detail?.operands, perCPU.count == 2,
              perCPU[0].type == .register, perCPU[1].type == .memory, perCPU[1].mem.base == tpidrReg,
              head[2].mnemonic == "ldr", let subtypeLoad = head[2].detail?.operands, subtypeLoad.count == 2,
              subtypeLoad[0].type == .register,
              subtypeLoad[1].type == .memory, subtypeLoad[1].mem.base == perCPU[0].reg,
              subtypeLoad[1].mem.disp == 8
        else { return nil }

        let hostSubtype = subtypeLoad[0].reg
        guard x1RegImmediate(head[3], mnemonic: "cmp", register: hostSubtype, immediate: 1),
              x1BranchTarget(head[4], mnemonic: "b.eq") != nil,
              x1RegImmediate(head[5], mnemonic: "cmp", register: hostSubtype, immediate: 2),
              let arm64eHostArm = x1BranchTarget(head[6], mnemonic: "b.eq"),
              x1RegImmediate(head[7], mnemonic: "cmp", register: hostSubtype, immediate: 12),
              let reject = x1BranchTarget(head[8], mnemonic: "b.ne"),
              x1ReturnsGrade(at: reject, grade: 0)
        else { return nil }

        // Prologue: mov wT, #12 ; movk wT, #0x100, lsl #16 ; cmp w0, wT ; b.ne reject.
        guard prologue[0].mnemonic == "mov", let movOps = prologue[0].detail?.operands, movOps.count == 2,
              movOps[0].type == .register, movOps[1].type == .immediate, movOps[1].imm == 12,
              prologue[1].mnemonic == "movk", let movkOps = prologue[1].detail?.operands, movkOps.count >= 2,
              movkOps[0].reg == movOps[0].reg, movkOps[1].type == .immediate, movkOps[1].imm == 0x100,
              prologue[2].mnemonic == "cmp", let cmpOps = prologue[2].detail?.operands, cmpOps.count == 2,
              cmpOps[0].reg == .w(0), cmpOps[1].reg == movOps[0].reg,
              x1BranchTarget(prologue[3], mnemonic: "b.ne") == reject
        else { return nil }

        let branchOffset = Int(head[6].address)
        let x1HostArm = branchOffset + 12
        guard arm64eHostArm != x1HostArm else { return nil }

        // Subtype-2-only arm: admits 0 (grade 9), 1 (grade 10), 2 (arm64eGrade), else reject.
        let arm2 = disasm.disassemble(in: buffer.original, at: arm64eHostArm, count: 6)
        guard arm2.count == 6,
              let all = x1BranchTarget(arm2[0], mnemonic: "cbz"), arm2[0].detail?.operands.first?.reg == .w(1),
              x1ReturnsGrade(at: all, grade: 9),
              x1RegImmediate(arm2[1], mnemonic: "cmp", register: .w(1), immediate: 1),
              let v8 = x1BranchTarget(arm2[2], mnemonic: "b.eq"), x1ReturnsGrade(at: v8, grade: 10),
              x1RegImmediate(arm2[3], mnemonic: "cmp", register: .w(1), immediate: 2),
              let arm64eGrade = x1BranchTarget(arm2[4], mnemonic: "b.eq"),
              x1BranchTarget(arm2[5], mnemonic: "b") == reject
        else { return nil }

        // Subtype-12 arm: admits 0, 1, 2 (arm64eGrade), and 12 (grade 13/14).
        let arm12 = disasm.disassemble(in: buffer.original, at: x1HostArm, count: 6)
        guard arm12.count == 6,
              x1RegImmediate(arm12[0], mnemonic: "cmp", register: .w(1), immediate: 1),
              let highSubtypes = x1BranchTarget(arm12[1], mnemonic: "b.gt"),
              x1BranchTarget(arm12[2], mnemonic: "cbz") == all, arm12[2].detail?.operands.first?.reg == .w(1),
              x1RegImmediate(arm12[3], mnemonic: "cmp", register: .w(1), immediate: 1),
              x1BranchTarget(arm12[4], mnemonic: "b.eq") == v8,
              x1BranchTarget(arm12[5], mnemonic: "b") == reject
        else { return nil }

        let hi = disasm.disassemble(in: buffer.original, at: highSubtypes, count: 7)
        let grade2 = disasm.disassemble(in: buffer.original, at: arm64eGrade, count: 5)
        guard hi.count == 7, grade2.count == 5,
              x1RegImmediate(hi[0], mnemonic: "cmp", register: .w(1), immediate: 2),
              x1BranchTarget(hi[1], mnemonic: "b.eq") == arm64eGrade,
              x1RegImmediate(hi[2], mnemonic: "cmp", register: .w(1), immediate: 12),
              x1BranchTarget(hi[3], mnemonic: "b.ne") == reject,
              x1RegImmediate(hi[4], mnemonic: "tst", register: .w(2), immediate: 0x0F00_0000),
              hi[5].mnemonic == "mov", let mov13 = hi[5].detail?.operands, mov13.count == 2,
              mov13[0].type == .register, mov13[1].type == .immediate, mov13[1].imm == 13,
              x1BranchTarget(hi[6], mnemonic: "b") == arm64eGrade + 8,
              x1RegImmediate(grade2[0], mnemonic: "tst", register: .w(2), immediate: 0x0F00_0000),
              grade2[1].mnemonic == "mov", let mov11 = grade2[1].detail?.operands, mov11.count == 2,
              mov11[0].reg == mov13[0].reg, mov11[1].type == .immediate, mov11[1].imm == 11,
              grade2[2].mnemonic == "cinc", let cinc = grade2[2].detail?.operands, cinc.count >= 2,
              cinc[0].reg == mov13[0].reg, cinc[1].reg == mov13[0].reg,
              grade2[3].mnemonic == "and", let andOps = grade2[3].detail?.operands, andOps.count >= 3,
              andOps[0].reg == .w(0), andOps[1].reg == mov13[0].reg, andOps[2].reg == .w(2),
              grade2[4].mnemonic == "ret"
        else { return nil }

        return (entry: Int(prologue[0].address), branchOffset: branchOffset, x1HostArm: x1HostArm)
    }

    private func x1NativeExecPACGate(_ i: [ARM64Instruction]) -> Bool {
        guard i.count >= 9,
              let ebadarch = x1BranchTarget(i[0], mnemonic: "cbz"),
              i[0].detail?.operands.first?.reg == .w(0),
              i[1].mnemonic == "ldr", let load = i[1].detail?.operands, load.count == 2,
              load[0].type == .register, load[1].type == .memory, load[1].mem.disp == 8,
              i[2].mnemonic == "and", let mask = i[2].detail?.operands, mask.count == 3,
              mask[0].type == .register, mask[1].reg == load[0].reg, mask[2].type == .immediate,
              mask[2].imm == 0x00FF_FFFF || mask[2].imm == 0x0FFF_FFFF,
              x1RegImmediate(i[3], mnemonic: "cmp", register: mask[0].reg, immediate: 12),
              let capsCheck = x1BranchTarget(i[4], mnemonic: "b.eq"),
              x1RegImmediate(i[5], mnemonic: "cmp", register: mask[0].reg, immediate: 2),
              x1BranchTarget(i[6], mnemonic: "b.ne") != nil,
              Int(i[7].address) == capsCheck,
              x1RegImmediate(i[7], mnemonic: "tst", register: load[0].reg, immediate: 0x0F00_0000),
              x1BranchTarget(i[8], mnemonic: "b.eq") != nil
        else { return false }
        let reject = disasm.disassemble(in: buffer.original, at: ebadarch, count: 1)
        return reject.count == 1 && x1RegImmediate(reject[0], mnemonic: "mov", register: .w(0), immediate: 86)
    }
}
