// KernelPatchBsdInit.swift — BSD init rootvp patch.
//
// Patch 3: NOP the conditional branch guarding the "rootvp not authenticated" panic.
//
// Allowed reveal flow (AGENTS.md, kernel patcher guardrails):
//   recover bsd_init → locate rootvp panic block → find the unique in-function call
//   → cbnz w0/x0, panic → bl imageboot_needed site → patch the branch gate only.

import Foundation
import VPhonePatchKit

extension KernelPatcher {
    // MARK: - Patch 3: rootvp not authenticated

    /// NOP the conditional branch guarding the "rootvp not authenticated after mounting" panic.
    ///
    ///     bl    <VNOP_IOCTL, FSIOC_KERNEL_ROOTAUTH>
    ///     cbnz  w0, <panic block>                      <- NOP this
    ///     …
    ///     bl    <imageboot_needed>
    @discardableResult
    func patchBsdInitRootvp() -> Bool {
        log("\n[3] _bsd_init: rootvp not authenticated panic")

        guard let panicOff = panicOffset else {
            log("  [-] _panic offset unknown, cannot patch")
            return false
        }
        guard let strOff = buffer.findString("rootvp not authenticated after mounting") else {
            log("  [-] string not found")
            return false
        }
        let refs = findStringRefs(strOff)
        guard !refs.isEmpty else {
            log("  [-] no code refs in kernel __text")
            return false
        }

        var gates = Set<Int>()
        for (adrpOff, addOff) in refs {
            guard let function = findFunctionStart(adrpOff),
                  let panicCall = stride(from: addOff, through: min(addOff + 0x40, buffer.count - 4), by: 4)
                  .first(where: { decodeBL(at: $0) == panicOff })
            else { continue }
            let panicBlock = panicCall - 0x40 ..< panicCall + 4
            for off in stride(from: max(function, adrpOff - 0x400), to: adrpOff, by: 4)
                where isRootAuthenticationGate(at: off, panicBlock: panicBlock)
            {
                gates.insert(off)
            }
        }
        guard gates.count == 1, let gate = gates.first else {
            log("  [-] expected 1 branch into the rootvp panic, found \(gates.count)")
            return false
        }

        emit(
            gate,
            ARM64.nop,
            patchID: "kernel-boot-bsd_init_rootvp",
            virtualAddress: fileOffsetToVA(gate),
            description: "NOP cbnz (rootvp auth) [_bsd_init]",
        )
        return true
    }

    /// Whether `off` is `cbnz w0/x0` into the panic block, right after a call, with
    /// the call of `imageboot_needed` on the path that goes on.
    private func isRootAuthenticationGate(at off: Int, panicBlock: Range<Int>) -> Bool {
        guard let branch = disasm.disassembleOne(in: buffer.original, at: off), branch.mnemonic == "cbnz",
              let operands = branch.detail?.operands, operands.count == 2,
              operands[0].reg == .w(0) || operands[0].reg == .x(0),
              panicBlock.contains(Int(operands[1].imm)),
              let call = disasm.disassembleOne(in: buffer.original, at: off - 4), call.mnemonic.hasPrefix("bl")
        else { return false }
        return stride(from: off + 4, through: off + 0x14, by: 4).contains { decodeBL(at: $0) != nil }
    }
}
