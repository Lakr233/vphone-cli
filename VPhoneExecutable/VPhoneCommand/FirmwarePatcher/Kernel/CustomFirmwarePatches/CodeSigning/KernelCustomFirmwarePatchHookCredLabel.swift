// KernelCustomFirmwarePatchHookCredLabel.swift — CFW kernel patch: set-uid and set-gid exec on a nosuid volume
//
// Strategy: redirect the Sandbox policy's mpo_cred_label_update_execve to a code
// cave that:
//   1. Saves all argument registers and the frame record.
//   2. Calls vnode_getattr(vp, &attributes, vfs_context_current()) with the
//      request the kernel's own exec path makes for the same vnode.
//   3. If the mode has VSUID or VSGID: copies the file's owner or group into the
//      new credential and sets P_SUGID.
//   4. Restores all registers and branches on to the original hook.
//
// Nothing about a kernel is written down here: the functions, the structure
// offsets and the hook's slot come from KernelSetIDExecLayout, which reads them
// from the kernel's own set-uid path. When one of them is missing the patch
// writes nothing.
//
// The ops entry is an auth-rebase chained pointer. We re-encode it preserving
// PAC metadata but changing the target to our cave address.

import Foundation
import VPhonePatchKit

extension KernelCustomFirmwarePatcher {
    // MARK: - Entry Point

    /// Redirects the credential update hook to a cave that repeats the kernel's set-uid step.
    @discardableResult
    func patchHookCredLabelUpdateExecve() -> Bool {
        log("\n[CFW]_hook_cred_label_update_execve: set-uid and set-gid on a nosuid volume")

        // Everything is resolved before the first write: a kernel gets the whole patch or none of it.
        let layout: KernelSetIDExecLayout
        do {
            layout = try readSetIDExecLayout()
        } catch {
            log("  [-] \((error as? KernelLayoutError)?.missing ?? "\(error)")")
            return false
        }
        logLayout(layout)

        guard let (entryOff, entryRaw, wrapperOff) = findHookCredLabelWrapper(layout) else {
            return false
        }
        guard let cave = buildSetIDCave(layout, wrapperOff: wrapperOff) else {
            log("  [-] vnode_attr of 0x\(String(format: "%X", layout.attributeSize)) bytes does not fit the cave's frame")
            return false
        }
        guard let caveOff = findCodeCave(size: cave.size) else {
            log("  [-] no executable code cave found for the set-uid step (\(cave.size) bytes)")
            return false
        }
        guard let caveBytes = cave.encoded(at: caveOff) else {
            log("  [-] an offset or a branch of the set-uid cave is out of range")
            return false
        }
        guard let newEntry = encodeAuthRebaseLike(origVal: entryRaw, targetFoff: caveOff) else {
            log("  [-] failed to encode hook ops entry retarget")
            return false
        }

        emit(
            entryOff,
            newEntry,
            patchID: "kernel-boot-hook_cred_label.ops_retarget",
            description: "retarget ops[\(layout.hookSlot)] to the set-uid cave [_hook_cred_label_update_execve]",
        )

        emit(
            caveOff,
            caveBytes,
            patchID: "kernel-boot-hook_cred_label.c23_cave",
            description: "set-uid cave (vnode_getattr -> uid/gid/P_SUGID fixup -> original hook)",
        )

        return true
    }

    private func logLayout(_ layout: KernelSetIDExecLayout) {
        func hex(_ value: Int) -> String {
            "0x" + String(value, radix: 16, uppercase: true)
        }
        log("  [+] vfs_context_current at \(hex(layout.vfsContextCurrent)), vnode_getattr at \(hex(layout.vnodeGetattr))")
        log("  [+] proc.p_flag +\(hex(layout.processFlags)); ucred uid +\(hex(layout.credentialUID)), gid +\(hex(layout.credentialGID))")
        log("  [+] vnode_attr uid +\(hex(layout.attributeUID)), gid +\(hex(layout.attributeGID)), mode +\(hex(layout.attributeMode)), "
            + "size \(hex(layout.attributeSize)), request 0x\(String(layout.attributeRequest, radix: 16, uppercase: true))")
    }

    // MARK: - Sandbox Ops Table Finder

    /// Find the sandbox mac_policy_ops table via the mac_policy_conf struct:
    /// locates the conf struct by its "Sandbox" + "Seatbelt sandbox policy"
    /// string pair, then reads the mpc_ops pointer.
    private func findSandboxOpsTable(operations: Int) -> Int? {
        guard let seatbeltOff = buffer.findString("Seatbelt sandbox policy") else {
            log("  [-] Sandbox/Seatbelt strings not found")
            return nil
        }
        // Find "\0Sandbox\0" and return offset of 'S'
        guard let sandboxPattern = "\u{0}Sandbox\u{0}".data(using: .utf8),
              let sandboxRange = buffer.data.range(of: sandboxPattern)
        else {
            log("  [-] Sandbox string not found")
            return nil
        }
        let sandboxOff = sandboxRange.lowerBound + 1 // skip leading NUL

        // Collect __DATA_CONST and __DATA segment ranges.
        var dataRanges: [(Int, Int)] = []
        for seg in segments {
            if seg.name == "__DATA_CONST" || seg.name == "__DATA", seg.fileSize > 0 {
                let s = Int(seg.fileOffset)
                dataRanges.append((s, s + Int(seg.fileSize)))
            }
        }

        for (dStart, dEnd) in dataRanges {
            var i = dStart
            while i <= dEnd - operations - 8 {
                defer { i += 8 }
                let val = buffer.readU64(at: i)
                if val == 0 || (val & (1 << 63)) != 0 {
                    continue
                }
                guard (val & 0x7FF_FFFF_FFFF) == UInt64(sandboxOff) else { continue }

                let val2 = buffer.readU64(at: i + 8)
                if (val2 & (1 << 63)) != 0 {
                    continue
                }
                guard (val2 & 0x7FF_FFFF_FFFF) == UInt64(seatbeltOff) else { continue }

                let valOps = buffer.readU64(at: i + operations)
                if (valOps & (1 << 63)) == 0 {
                    let opsOff = Int(valOps & 0x7FF_FFFF_FFFF)
                    log("  [+] mac_policy_conf at foff 0x\(String(format: "%X", i)), mpc_ops -> 0x\(String(format: "%X", opsOff))")
                    return opsOff
                }
            }
        }

        log("  [-] mac_policy_conf not found")
        return nil
    }

    /// Find the hook the kernel calls, returning (entryOff, entryRaw, wrapperOff).
    private func findHookCredLabelWrapper(_ layout: KernelSetIDExecLayout) -> (Int, UInt64, Int)? {
        guard let opsTable = findSandboxOpsTable(operations: layout.policyOperations) else {
            log("  [-] sandbox ops table not found")
            return nil
        }

        let entryOff = opsTable + layout.hookSlot * 8
        guard entryOff + 8 <= buffer.count else {
            log("  [-] hook ops entry outside file")
            return nil
        }

        let entryRaw = buffer.readU64(at: entryOff)
        guard entryRaw != 0 else {
            log("  [-] hook ops entry is null")
            return nil
        }
        guard (entryRaw & (1 << 63)) != 0 else {
            log("  [-] hook ops entry is not auth-rebase encoded: 0x\(String(format: "%016X", entryRaw))")
            return nil
        }
        // Key IA, no address diversity, and the discriminator of the call: what BLRAA Xn, X17 authenticates.
        guard (entryRaw >> 48) & 0b111 == 0, UInt16(truncatingIfNeeded: entryRaw >> 32) == layout.hookDiscriminator else {
            log("  [-] ops[\(layout.hookSlot)] is not signed for the call of the credential update hook")
            return nil
        }

        let wrapperOff = decodeChainedPtr(entryRaw)
        guard wrapperOff >= 0 else {
            log("  [-] decoded wrapper target invalid: 0x\(String(format: "%X", Int(entryRaw & 0x3FFF_FFFF)))")
            return nil
        }
        guard jbIsInCodeRange(wrapperOff) else {
            log("  [-] wrapper target not in code range: 0x\(String(format: "%X", wrapperOff))")
            return nil
        }

        log("  [+] hook cred-label wrapper ops[\(layout.hookSlot)] entry 0x\(String(format: "%X", entryOff)) -> 0x\(String(format: "%X", wrapperOff))")
        return (entryOff, entryRaw, wrapperOff)
    }

    // MARK: - Cave Builder

    /// The cave, or nil when the attributes do not fit its frame.
    ///
    ///     sp + 0x00   x29, x30
    ///     sp + 0x10   x0 ... x7, the arguments of the hook
    ///     sp + 0x80   struct vnode_attr
    ///
    /// It is entered like the hook: x1 is the new credential, x2 the process and
    /// x3 the vnode. It only uses registers a call may change, and x9 ... x12
    /// carry no argument.
    private func buildSetIDCave(_ layout: KernelSetIDExecLayout, wrapperOff: Int) -> KernelCodeCave? {
        let frame = 0x400, arguments = 0x10, attributes = 0x80
        let fields = [layout.attributeUID, layout.attributeGID, layout.attributeMode]
        guard attributes + layout.attributeSize <= frame, fields.allSatisfy({ $0 >= 0 && $0 + 4 <= layout.attributeSize })
        else { return nil }
        let sp: UInt32 = 31, zero: UInt32 = 31
        func argument(_ number: Int) -> Int32 {
            Int32(arguments + number * 8)
        }
        func attribute(_ offset: Int) -> UInt32 {
            UInt32(attributes + offset)
        }

        var cave = KernelCodeCave()
        cave.add(ARM64.encodeU32(ARM64.btiCU32)) // the hook is reached by an indirect call
        cave.add(to: "hook") { ARM64Encoder.encodeCompareBranch(nonzero: false, register: 3, from: $0, to: $1, width64: true) }
        cave.add(ARM64Encoder.encodeSubImm12(rd: sp, rn: sp, imm12: UInt32(frame)))
        cave.add(ARM64Encoder.encodeStpX(rt1: 29, rt2: 30, rn: sp, offset: 0))
        for pair in 0 ..< 4 {
            cave.add(ARM64Encoder.encodeStpX(rt1: UInt32(pair * 2), rt2: UInt32(pair * 2 + 1), rn: sp, offset: argument(pair * 2)))
        }

        // vnode_getattr(vp, &attributes, vfs_context_current())
        cave.add(to: layout.vfsContextCurrent) { ARM64Encoder.encodeBL(from: $0, to: $1) }
        cave.add(ARM64Encoder.encodeMovX(rd: 2, rm: 0))
        cave.add(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 0, rn: sp, offset: UInt32(argument(3))))
        cave.add(ARM64Encoder.encodeAddImm12(rd: 1, rn: sp, imm12: UInt32(attributes)))
        // va_supported 0, va_active the request, va_vaflags and the word behind it 0
        cave.add(ARM64Encoder.encodeMovzX(rd: 9, imm16: UInt16(truncatingIfNeeded: layout.attributeRequest)))
        for shift: UInt32 in [16, 32, 48] {
            let lane = UInt16(truncatingIfNeeded: layout.attributeRequest >> UInt64(shift))
            if lane != 0 {
                cave.add(ARM64Encoder.encodeMovkX(rd: 9, imm16: lane, shift: shift))
            }
        }
        cave.add(ARM64Encoder.encodeStpX(rt1: zero, rt2: 9, rn: 1, offset: 0))
        cave.add(ARM64Encoder.encodeStpX(rt1: zero, rt2: zero, rn: 1, offset: 0x10))
        cave.add(to: layout.vnodeGetattr) { ARM64Encoder.encodeBL(from: $0, to: $1) }
        cave.add(to: "restore") { ARM64Encoder.encodeCompareBranch(nonzero: true, register: 0, from: $0, to: $1) }

        // x9 mode, x10 the new credential, x11 the process, x12 P_SUGID once a field changed
        cave.add(ARM64Encoder.encodeLdrHUnsignedOffset(rt: 9, rn: sp, offset: attribute(layout.attributeMode)))
        cave.add(ARM64Encoder.encodeLdpX(rt1: 10, rt2: 11, rn: sp, offset: argument(1)))
        cave.add(ARM64Encoder.encodeMovzW(rd: 12, imm16: 0))
        let steps = [
            ("group", KernelSetIDConstants.modeSetUIDBit, layout.attributeUID, layout.credentialUID),
            ("flags", KernelSetIDConstants.modeSetGIDBit, layout.attributeGID, layout.credentialGID),
        ]
        for (next, bit, file, credential) in steps {
            cave.add(to: next) { ARM64Encoder.encodeTestBitBranch(nonzero: false, register: 9, bit: UInt32(bit), from: $0, to: $1) }
            cave.add(ARM64Encoder.encodeLdrWUnsignedOffset(rt: 8, rn: sp, offset: attribute(file)))
            cave.add(UInt32(exactly: credential).flatMap { ARM64Encoder.encodeStrWUnsignedOffset(rt: 8, rn: 10, offset: $0) })
            cave.add(ARM64Encoder.encodeMovzW(rd: 12, imm16: UInt16(KernelSetIDConstants.processSetID)))
            cave.mark(next)
        }
        cave.add(to: "restore") { ARM64Encoder.encodeCompareBranch(nonzero: false, register: 12, from: $0, to: $1) }
        cave.add(UInt32(exactly: layout.processFlags).flatMap { ARM64Encoder.encodeAddImm12(rd: 11, rn: 11, imm12: $0) })
        cave.add(ARM64Encoder.encodeLdsetW(rs: 12, rt: 12, rn: 11))

        cave.mark("restore")
        for pair in 0 ..< 4 {
            cave.add(ARM64Encoder.encodeLdpX(rt1: UInt32(pair * 2), rt2: UInt32(pair * 2 + 1), rn: sp, offset: argument(pair * 2)))
        }
        cave.add(ARM64Encoder.encodeLdpX(rt1: 29, rt2: 30, rn: sp, offset: 0))
        cave.add(ARM64Encoder.encodeAddImm12(rd: sp, rn: sp, imm12: UInt32(frame)))
        cave.mark("hook")
        cave.add(to: wrapperOff) { ARM64Encoder.encodeB(from: $0, to: $1) }
        return cave
    }

    // MARK: - Auth-Rebase Pointer Encoder

    /// Retarget an auth-rebase chained pointer while preserving PAC metadata.
    private func encodeAuthRebaseLike(origVal: UInt64, targetFoff: Int) -> Data? {
        guard (origVal & (1 << 63)) != 0 else { return nil }
        // Preserve all bits above bit 31, replace the low 32 bits with target foff
        let newVal = (origVal & ~UInt64(0xFFFF_FFFF)) | (UInt64(targetFoff) & 0xFFFF_FFFF)
        return withUnsafeBytes(of: newVal.littleEndian) { Data($0) }
    }
}
