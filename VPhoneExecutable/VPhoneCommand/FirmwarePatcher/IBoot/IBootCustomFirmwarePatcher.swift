// IBootCustomFirmwarePatcher.swift — CFW-variant iBoot patcher (nonce bypass).
//
// Historical note: derived from the legacy Python firmware patcher during the Swift migration.

import Foundation
import VPhonePatchKit

/// CFW-variant patcher for iBoot images.
///
/// Adds iBSS-only patches:
///   1. patchSkipGenerateNonce — locate "boot-nonce" ADRP+ADD refs, find
///      tbz w0, #0, <target> / mov w0, #0 / bl pattern, convert tbz → b <target>.
///      One place only, or none is written.
public final class IBootCustomFirmwarePatcher: IBootPatcher {
    override public func findAll() throws -> [PatchRecord] {
        patches = []
        if mode == .ibss {
            patchSkipGenerateNonce()
        }
        return patches
    }

    // MARK: - CFW Patches

    static let nonceSkipPatch = "ibss-boot-skip_generate_nonce"

    @discardableResult
    func patchSkipGenerateNonce() -> Bool {
        guard gateAllows(Self.nonceSkipPatch) else { return false }

        // The ADRP+ADD references to every "boot-nonce". The code may name the
        // structure around the string, which starts up to 16 bytes before it.
        let references = buffer.findAll(Data("boot-nonce".utf8)).flatMap { findRefsNear($0, tolerance: 16) }
        var sites: [Int: Int] = [:]
        for (_, reference) in references {
            for offset in stride(from: reference, through: min(reference + 0x100, buffer.count - 12), by: 4) {
                if let target = nonceSkipTarget(at: offset) {
                    sites[offset] = target
                }
            }
        }
        guard sites.count == 1, let (offset, target) = sites.first,
              let branch = ARM64Encoder.encodeB(from: offset, to: target)
        else {
            if verbose {
                print("  [-] iBSS CFW:generate_nonce branch not unique (\(sites.count) after \(references.count) refs to 'boot-nonce')")
            }
            return false
        }

        func text(_ instruction: ARM64Instruction?) -> String {
            instruction.map { "\($0.mnemonic) \($0.operandString)" } ?? "?"
        }
        let record = PatchRecord(
            patchID: Self.nonceSkipPatch,
            component: component,
            fileOffset: offset,
            virtualAddress: nil,
            originalBytes: buffer.readBytes(at: offset, count: 4),
            patchedBytes: branch,
            beforeDisasm: text(disasm.disassembleOne(in: buffer.data, at: offset)),
            afterDisasm: text(disasm.disassembleOne(branch, at: UInt64(offset))),
            description: "CFW: skip generate_nonce",
        )
        patches.append(record)
        if verbose {
            print(String(
                format: "  0x%06X: %@ → %@  [\(Self.nonceSkipPatch)]", offset, record.beforeDisasm, record.afterDisasm,
            ))
        }
        return true
    }

    /// Where `tbz/tbnz w0, #0, target ; mov w0, #0 ; bl` at `offset` goes when it
    /// does not make a nonce.
    private func nonceSkipTarget(at offset: Int) -> Int? {
        guard let test = disasm.disassembleOne(in: buffer.data, at: offset),
              test.mnemonic == "tbz" || test.mnemonic == "tbnz",
              let tested = test.detail?.operands, tested.count == 3,
              tested[0].type == .register, tested[0].reg == .w(0),
              tested[1].type == .immediate, tested[1].imm == 0, tested[2].type == .immediate,
              let argument = disasm.disassembleOne(in: buffer.data, at: offset + 4), argument.mnemonic == "mov",
              let moved = argument.detail?.operands, moved.count == 2,
              moved[0].type == .register, moved[0].reg == .w(0), moved[1].type == .immediate, moved[1].imm == 0,
              disasm.disassembleOne(in: buffer.data, at: offset + 8)?.mnemonic == "bl"
        else { return nil }
        return Int(exactly: tested[2].imm)
    }

    // MARK: - Reference Search Helpers

    /// Find all ADRP+ADD pairs that point within `tolerance` bytes before `targetOff`.
    ///
    /// This handles the common case where code references a structure header
    /// a few bytes before the actual string (e.g. a length-prefixed property).
    private func findRefsNear(_ targetOff: Int, tolerance: Int) -> [(adrpOff: Int, addOff: Int)] {
        let data = buffer.data
        let size = buffer.count
        var refs: [(Int, Int)] = []

        var off = 0
        while off + 8 <= size {
            guard
                let a = disasm.disassembleOne(in: data, at: off),
                let b = disasm.disassembleOne(in: data, at: off + 4)
            else {
                off += 4
                continue
            }

            guard
                a.mnemonic == "adrp",
                b.mnemonic == "add",
                let detA = a.detail,
                let detB = b.detail,
                detA.operands.count >= 2,
                detB.operands.count >= 3,
                detA.operands[0].reg == detB.operands[1].reg,
                detA.operands[1].type == .immediate,
                detB.operands[2].type == .immediate
            else {
                off += 4
                continue
            }

            let pageAddr = detA.operands[1].imm
            let addImm = detB.operands[2].imm
            let computed = Int(pageAddr + addImm)
            let delta = targetOff - computed

            if delta >= 0, delta <= tolerance {
                refs.append((off, off + 4))
            }

            off += 4
        }

        return refs
    }

    /// Find all ADRP+ADD pairs in the binary that point to `targetOff`.
    ///
    /// Scans the entire buffer in 4-byte steps, checking consecutive instruction
    /// pairs for the ADRP+ADD pattern. Matches when
    /// `adrp_page_addr + add_imm12 == targetOff` (raw binary, base address = 0).
    private func findRefsToOffset(_ targetOff: Int) -> [(adrpOff: Int, addOff: Int)] {
        let data = buffer.data
        let size = buffer.count
        var refs: [(Int, Int)] = []

        var off = 0
        while off + 8 <= size {
            guard
                let a = disasm.disassembleOne(in: data, at: off),
                let b = disasm.disassembleOne(in: data, at: off + 4)
            else {
                off += 4
                continue
            }

            guard
                a.mnemonic == "adrp",
                b.mnemonic == "add",
                let detA = a.detail,
                let detB = b.detail,
                detA.operands.count >= 2,
                detB.operands.count >= 3,
                // Destination register of ADRP must match source register of ADD
                detA.operands[0].reg == detB.operands[1].reg,
                detA.operands[1].type == .immediate,
                detB.operands[2].type == .immediate
            else {
                off += 4
                continue
            }

            let pageAddr = detA.operands[1].imm // ADRP result (page-aligned VA)
            let addImm = detB.operands[2].imm // ADD immediate (page offset)

            if pageAddr + addImm == Int64(targetOff) {
                refs.append((off, off + 4))
            }

            off += 4
        }

        return refs
    }
}
