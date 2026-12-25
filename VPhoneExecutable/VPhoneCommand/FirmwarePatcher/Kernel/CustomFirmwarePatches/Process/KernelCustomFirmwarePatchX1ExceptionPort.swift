import Foundation
import VPhonePatchKit

extension KernelCustomFirmwarePatcher {
    /// The exception-port validator rejects a port its IPC policy does not
    /// accept with KERN_INVALID_RIGHT: `cbnz wN, <accept>; mov w0, #0x11`.
    func patchX1ExceptionPort() throws {
        let identifier = FirmwareKernelCustomFirmwarePatchSet.x1ExceptionPort
        guard gate.isEnabled(identifier) else { return }
        guard let (start, end) = kernTextRange,
              let anchor = buffer.findString("com.apple.security.only-one-exception-port")
        else { throw PatcherError.invalidFormat("cannot find the kernel exception-port validator") }

        let prologues: Set = ["pacibsp", "pacibsppc", "pacnbibsppc"]
        func isPrologue(_ offset: Int) -> Bool { disasAt(offset).map { prologues.contains($0.mnemonic) } ?? false }

        var sites = [Int: Int]()
        for ref in findStringRefs(anchor, in: (start, end)) {
            var function = ref.adrpOff
            while function > start, !isPrologue(function) { function -= 4 }
            var limit = ref.adrpOff + 4
            while limit < end, !isPrologue(limit) { limit += 4 }
            for offset in stride(from: function, to: limit - 4, by: 4) {
                guard let target = Self.backwardCbnzTarget(disasAt(offset), from: function),
                      Self.returnsInvalidRight(disasAt(offset + 4))
                else { continue }
                sites[offset] = target
            }
        }
        guard sites.count == 1, let (site, target) = sites.first else {
            throw PatcherError.invalidFormat("kernel exception-port policy reject not unique (\(sites.count))")
        }
        // Kernels from cloudOS 26.4 on ask IPC policy rules about the port. Up to 26.7
        // a violation is counted and the port accepted, and an ARM64E_X1 launchd starts
        // there without the patch. 27.2 refuses it.
        let rules = exceptionPortRules(before: site)
        if !rules.isEmpty, rules.allSatisfy({ $0.value != .enforced }) {
            patchesNotNeeded[identifier] = "this kernel counts violations of its exception-port rules"
                + " (\(rules.keys.sorted().map(String.init).joined(separator: ", "))) and refuses none"
            return
        }
        guard let branch = ARM64Encoder.encodeB(from: site, to: target) else {
            throw PatcherError.invalidFormat("cannot encode the exception-port policy branch")
        }
        emit(site, branch, patchID: identifier, virtualAddress: fileOffsetToVA(site),
             description: "cbnz -> b [exception-port IPC policy accept]")
    }

    /// What the kernel does when a port violates a rule, as the first byte of the
    /// rule's entry says. 1 turns the rule off, 2 counts the violation.
    enum IPCPolicyMode: UInt8 {
        case off = 1, counted, enforced
    }

    /// The IPC policy rules the validator called before `site` evaluates, itself or
    /// in the function it ends in, each with its mode.
    private func exceptionPortRules(before site: Int) -> [Int: IPCPolicyMode] {
        guard let validator = stride(from: site - 4, to: max(0, site - 0x60), by: -4).lazy
            .compactMap({ self.decodeBL(at: $0) }).first
        else { return [:] }
        var rules: [Int: IPCPolicyMode] = [:]
        var visited: Set<Int> = []
        var queue = [validator]
        while let function = queue.popLast(), visited.count < 4 {
            guard visited.insert(function).inserted else { continue }
            let end = findFuncEnd(function, maxSize: 0x1000)
            for offset in stride(from: function, to: end, by: 4) {
                if let tail = jbDecodeBBranch(at: offset), !(function ..< end).contains(tail) {
                    queue.append(tail)
                } else if let evaluator = decodeBL(at: offset), let table = ipcPolicyTable(of: evaluator) {
                    guard let rule = ipcPolicyRule(before: offset), table.start + rule * table.stride < buffer.count,
                          let mode = IPCPolicyMode(rawValue: buffer.original[table.start + rule * table.stride])
                    else { return [:] }
                    rules[rule] = mode
                }
            }
        }
        return rules
    }

    /// The table a rule evaluator indexes with its first argument:
    /// `mov wS, #size ; umull xI, w0, wS ; adrp xT ; add xT`.
    private func ipcPolicyTable(of evaluator: Int) -> (start: Int, stride: Int)? {
        let instructions = disasm.disassemble(in: buffer.original, at: evaluator, count: 40)
        for index in instructions.indices.dropFirst().dropLast(2) {
            guard instructions[index].mnemonic == "umull", let multiply = instructions[index].detail?.operands,
                  multiply.count == 3, multiply[1].reg == .w(0),
                  instructions[index - 1].mnemonic == "mov", let size = instructions[index - 1].detail?.operands,
                  size.count == 2, size[0].reg == multiply[2].reg, size[1].type == .immediate, (1 ... 0x1000).contains(size[1].imm),
                  instructions[index + 1].mnemonic == "adrp", let page = instructions[index + 1].detail?.operands,
                  page.count == 2, page[1].type == .immediate,
                  instructions[index + 2].mnemonic == "add", let low = instructions[index + 2].detail?.operands,
                  low.count == 3, low[1].reg == page[0].reg, low[2].type == .immediate
            else { continue }
            return (Int(page[1].imm + low[2].imm), Int(size[1].imm))
        }
        return nil
    }

    /// The rule number a call of the evaluator passes: the last `mov w0, #rule`.
    private func ipcPolicyRule(before call: Int) -> Int? {
        for offset in stride(from: call - 4, to: max(0, call - 0x38), by: -4) {
            guard let instruction = disasAt(offset), let operands = instruction.detail?.operands else { return nil }
            if instruction.mnemonic == "mov", operands.count == 2, operands[0].reg == .w(0), operands[1].type == .immediate {
                return (0 ..< 0x1000).contains(operands[1].imm) ? Int(operands[1].imm) : nil
            }
        }
        return nil
    }

    /// The target of `cbnz wN, <target>` when it branches back into the function.
    static func backwardCbnzTarget(_ insn: ARM64Instruction?, from function: Int) -> Int? {
        guard let insn, insn.mnemonic == "cbnz", let ops = insn.detail?.operands, ops.count == 2,
              ops[0].type == .register, ops[0].reg.name?.hasPrefix("w") == true, ops[1].type == .immediate
        else { return nil }
        let target = Int(ops[1].imm)
        return target >= function && target < Int(insn.address) ? target : nil
    }

    /// `mov w0, #0x11` (KERN_INVALID_RIGHT).
    static func returnsInvalidRight(_ insn: ARM64Instruction?) -> Bool {
        guard let insn, insn.mnemonic == "mov", let ops = insn.detail?.operands, ops.count == 2 else { return false }
        return ops[0].type == .register && ops[0].reg == .w(0) && ops[1].type == .immediate && ops[1].imm == 0x11
    }
}
