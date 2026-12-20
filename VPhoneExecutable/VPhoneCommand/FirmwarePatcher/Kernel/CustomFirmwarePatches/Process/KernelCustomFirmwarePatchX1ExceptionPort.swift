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
        guard let branch = ARM64Encoder.encodeB(from: site, to: target) else {
            throw PatcherError.invalidFormat("cannot encode the exception-port policy branch")
        }
        emit(site, branch, patchID: identifier, virtualAddress: fileOffsetToVA(site),
             description: "cbnz -> b [exception-port IPC policy accept]")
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
