// KernelCustomFirmwarePatchDisplayRefresh.swift — CFW kernel patch: make the
// paravirtual display advertise a 120 Hz timing instead of the host's 60 Hz.
//
// Background: Apple's VM service built its one display mode with a constant
// `refreshRateInHz: 60.0`, and Virtualization has no setting for it. `vphone-hv`
// asks for 120 itself (`VPhoneDisplayRefreshRate`), so the patch only repeats that.
// ParavirtualizedGraphics writes each mode into the display's shared state page
// as a 16-byte entry — u16 width, u16 height, u32 refresh in 16.16 Hz, flags —
// and that page is the only way the rate reaches the guest. Nothing on the host
// paces the guest: a present is consumed when it arrives, and its completion is
// what the guest's display driver sees as VBL.
//
// In the guest, `AppleParavirtDisplay::createDisplayAttributes`
// (AppleParavirtGPUIOGPUFamily) walks those entries and turns each into an IOAV
// timing element:
//
//     ldurh w1, [xN, #-8]     ; width             ldrh w1, [xN]
//     ldurh w2, [xN, #-6]     ; height            ldrh w2, [xN, #2]
//     ldur  w3, [xN, #-4]     ; refresh, 16.16 Hz ldr  w3, [xN, #4]
//     mov   x0, xIndex
//     bl    <make timing element>
//
// The loop walks the entries with a pointer behind the entry (left, up to
// cloudOS 26.7) or at it (right, cloudOS 27).
//
// `TimingElements` is where IOMobileFramebuffer and the render server learn the
// display's rate, so the load of `w3` becomes `movz w3, #120, lsl #16`.
//
// Anchor (no offsets): the `createDisplayAttributes` function-name cstring the
// driver passes to its logger, whose references all sit in that one function;
// inside it, the only place three consecutive loads off one base fill w1, w2 and
// w3 with two halfwords and the word after them, ahead of a call. The distances
// between the fields are the entry's layout; where the base points is not.

import Foundation
import VPhonePatchKit

extension KernelCustomFirmwarePatcher {
    /// The rate the guest display advertises once patched.
    private static let displayRefreshHz: UInt16 = 120

    @discardableResult
    func patchParavirtDisplayRefreshRate() -> Bool {
        log("\n[CFW]AppleParavirtDisplay timing element refresh: host 60 Hz -> \(Self.displayRefreshHz) Hz")

        guard let (ks, ke) = kernTextRange else {
            log("  [-] no kernel text range")
            return false
        }
        guard let nameOff = buffer.findString("createDisplayAttributes") else {
            log("  [-] createDisplayAttributes cstring not found")
            return false
        }
        let refs = findStringRefs(nameOff, in: (ks, ke))
        let starts = Set(refs.compactMap { findFunctionStart($0.adrpOff) })
        guard starts.count == 1, let funcStart = starts.first,
              let lastRef = refs.map(\.adrpOff).max()
        else {
            log("  [-] createDisplayAttributes not resolved to one function (found \(starts.count))")
            return false
        }

        var hits: [Int] = []
        var off = funcStart
        while off + 12 <= lastRef {
            defer { off += 4 }
            guard let width = load(at: off, ["ldrh", "ldurh"], into: .w(1)),
                  let height = load(at: off + 4, ["ldrh", "ldurh"], into: .w(2)),
                  let refresh = load(at: off + 8, ["ldr", "ldur"], into: .w(3)),
                  width.base == height.base, height.base == refresh.base,
                  height.disp == width.disp + 2, refresh.disp == width.disp + 4,
                  callFollows(off + 12)
            else { continue }
            hits.append(off + 8)
        }

        guard hits.count == 1, let loadOff = hits.first else {
            log("  [-] timing element refresh load not found uniquely (found \(hits.count))")
            return false
        }
        guard let movz = ARM64Encoder.encodeMovzW(rd: 3, imm16: Self.displayRefreshHz, shift: 16) else {
            log("  [-] could not encode the refresh constant")
            return false
        }

        emit(
            loadOff,
            movz,
            patchID: FirmwarePatchSetCatalog.proMotionPatch,
            virtualAddress: fileOffsetToVA(loadOff),
            description: "timing element refresh, load of w3 -> movz w3,#\(Self.displayRefreshHz),lsl #16 [16.16 Hz]",
        )
        return true
    }

    /// The address of the instruction at `off`, when it loads `reg` from a base
    /// and a displacement under one of the two spellings.
    private func load(at off: Int, _ mnemonics: [String], into reg: ARM64Register) -> (base: ARM64Register, disp: Int32)? {
        guard let insn = disasAt(off), mnemonics.contains(insn.mnemonic),
              let ops = insn.detail?.operands, ops.count == 2,
              ops[0].type == .register, ops[0].reg == reg,
              ops[1].type == .memory, ops[1].mem.index == .invalid,
              insn.detail?.writeback == false, insn.detail?.postIndex == false
        else { return nil }
        return (ops[1].mem.base, ops[1].mem.disp)
    }

    /// True when a `bl` comes within the next three instructions, before any
    /// other control flow.
    private func callFollows(_ off: Int) -> Bool {
        for delta in stride(from: 0, to: 12, by: 4) {
            guard let insn = disasAt(off + delta) else { return false }
            if insn.mnemonic == "bl" {
                return true
            }
            if insn.isJump || insn.isReturn {
                return false
            }
        }
        return false
    }
}
