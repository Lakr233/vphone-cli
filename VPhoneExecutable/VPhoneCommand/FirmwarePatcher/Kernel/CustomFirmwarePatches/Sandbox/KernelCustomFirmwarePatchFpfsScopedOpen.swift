// KernelCustomFirmwarePatchFpfsScopedOpen.swift — iOS 27 only.
//
// The CFW neuters Sandbox vnode_check_open globally so processes can reach /var/jb. But
// FileProvider's fpfs parent-walk needs the stock check to deny at the domain-container
// boundary; without it the walk climbs unbounded and ResolverService balloons → jetsam →
// respring. KernelCustomFirmwarePatchSandboxExtended therefore leaves ops[267] un-neutered on 27, and
// this patch retargets it to a trampoline that runs the real check only for the FileProvider
// daemons (matched by p_comm) and returns allow for everyone else — preserving the bypass.
//
// The way from the running thread to its process and to p_comm differs between kernels and
// is read from the kernel: KernelProcessNameLayout.

import Foundation
import VPhonePatchKit

extension KernelCustomFirmwarePatcher {
    private static let vnodeCheckOpenIndex = 267
    /// Clang's type discriminator for `int (kauth_cred_t, struct vnode *, struct label *, int)`,
    /// the type of mpo_vnode_check_open: `ptrauth_type_discriminator` in <ptrauth.h>.
    private static let vnodeCheckOpenDiscriminator: UInt16 = 0x1586

    @discardableResult
    func patchFpfsScopedVnodeOpen() -> Bool {
        log("\n[CFW]fpfs: scope vnode_check_open to FileProvider daemons")

        guard let opsTable = findSandboxOpsTableFpfs() else {
            log("  [-] sandbox ops table not found"); return false
        }
        let entryOff = opsTable + Self.vnodeCheckOpenIndex * 8
        guard entryOff + 8 <= buffer.count else { return false }
        let entryRaw = buffer.readU64(at: entryOff)
        guard (entryRaw & (1 << 63)) != 0 else {
            log("  [-] ops[267] not the real hook (neutered?): 0x\(String(format: "%016X", entryRaw))"); return false
        }
        // A neutered entry keeps its signature, and the trampoline would hand over to the allow stub.
        guard entryRaw == buffer.original.loadLE(UInt64.self, at: entryOff) else {
            log("  [-] ops[267] was changed by another patch: 0x\(String(format: "%016X", entryRaw))"); return false
        }
        // Key IA, no address diversity, and the type of vnode_check_open.
        guard (entryRaw >> 48) & 0b111 == 0, UInt16(truncatingIfNeeded: entryRaw >> 32) == Self.vnodeCheckOpenDiscriminator else {
            log("  [-] ops[267] is not signed as mpo_vnode_check_open: 0x\(String(format: "%016X", entryRaw))"); return false
        }
        let realHookOff = decodeChainedPtr(entryRaw)
        guard realHookOff >= 0, codeRanges.contains(where: { realHookOff >= $0.start && realHookOff < $0.end }) else {
            log("  [-] ops[267] target not in code"); return false
        }

        let layout: KernelProcessNameLayout
        do {
            layout = try readProcessNameLayout()
        } catch {
            log("  [-] \((error as? KernelLayoutError)?.missing ?? "\(error)")"); return false
        }
        log(String(format: "  [+] thread +0x%X -> +0x%X proc, p_comm +0x%X", layout.threadReadOnly, layout.threadProcess, layout.processName))

        let cave = Self.scopedOpenCave(layout, realHookOff: realHookOff)
        guard let caveOff = findCodeCave(size: cave.size) else { log("  [-] no code cave"); return false }
        guard let caveBytes = cave.encoded(at: caveOff) else {
            log("  [-] an offset or a branch of the trampoline is out of range"); return false
        }
        guard let newEntry = encodeAuthRebaseTarget(origVal: entryRaw, targetFoff: caveOff) else { return false }

        emit(
            entryOff,
            newEntry,
            patchID: "kernel-boot-fpfs_scoped_open.ops_retarget",
            description: "ops[267] -> FileProvider-scoped vnode_check_open trampoline",
        )
        emit(
            caveOff,
            caveBytes,
            patchID: "kernel-boot-fpfs_scoped_open.cave",
            description: "trampoline: FileProvider daemons -> real check, else allow",
        )
        return true
    }

    /// The first eight bytes of p_comm: ResolverService and fileproviderd.
    private static let fileProviderNames = ["Resolver", "fileprov"]

    /// It only uses x8 ... x10, which carry no argument, and neither the stack nor a call.
    private static func scopedOpenCave(_ layout: KernelProcessNameLayout, realHookOff: Int) -> KernelCodeCave {
        func load(_ offset: Int) -> Data? {
            UInt32(exactly: offset).flatMap { ARM64Encoder.encodeLdrXUnsignedOffset(rt: 8, rn: 8, offset: $0) }
        }
        var cave = KernelCodeCave()
        cave.add(ARM64.encodeU32(ARM64.btiCU32)) // the hook is reached by an indirect call
        cave.add(ARM64Encoder.encodeMrsTPIDREL1(rt: 8))
        cave.add(load(layout.threadReadOnly))
        cave.add(load(layout.threadProcess))
        // A thread without a process works for the kernel; current_proc() takes kernproc for it.
        cave.add(to: "allow") { ARM64Encoder.encodeCompareBranch(nonzero: false, register: 8, from: $0, to: $1, width64: true) }
        // p_comm is not aligned to eight, so its offset does not fit the load.
        cave.add(UInt32(exactly: layout.processName).flatMap { ARM64Encoder.encodeAddImm12(rd: 8, rn: 8, imm12: $0) })
        cave.add(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 9, rn: 8, offset: 0))
        for name in fileProviderNames {
            let value = Data(name.utf8).loadLE(UInt64.self, at: 0)
            for shift: UInt32 in [0, 16, 32, 48] {
                let lane = UInt16(truncatingIfNeeded: value >> UInt64(shift))
                cave.add(shift == 0 ? ARM64Encoder.encodeMovzX(rd: 10, imm16: lane) : ARM64Encoder.encodeMovkX(rd: 10, imm16: lane, shift: shift))
            }
            cave.add(ARM64Encoder.encodeCmpX(rn: 9, rm: 10))
            cave.add(to: "enforce") { ARM64Encoder.encodeBCond(from: $0, to: $1, condition: .eq) }
        }
        cave.mark("allow")
        cave.add(ARM64.movX0_0)
        cave.add(ARM64.ret)
        cave.mark("enforce")
        cave.add(to: realHookOff) { ARM64Encoder.encodeB(from: $0, to: $1) }
        return cave
    }

    private func encodeAuthRebaseTarget(origVal: UInt64, targetFoff: Int) -> Data? {
        guard (origVal & (1 << 63)) != 0 else { return nil }
        let v = (origVal & ~UInt64(0xFFFF_FFFF)) | (UInt64(targetFoff) & 0xFFFF_FFFF)
        return withUnsafeBytes(of: v.littleEndian) { Data($0) }
    }

    private func findSandboxOpsTableFpfs() -> Int? {
        guard let seatbeltOff = buffer.findString("Seatbelt sandbox policy"),
              let pattern = "\u{0}Sandbox\u{0}".data(using: .utf8),
              let range = buffer.data.range(of: pattern) else { return nil }
        let sandboxOff = range.lowerBound + 1
        for seg in segments where (seg.name == "__DATA_CONST" || seg.name == "__DATA") && seg.fileSize > 40 {
            var i = Int(seg.fileOffset); let end = i + Int(seg.fileSize)
            while i <= end - 40 {
                defer { i += 8 }
                let v0 = buffer.readU64(at: i)
                guard v0 != 0, (v0 & (1 << 63)) == 0, (v0 & 0x7FF_FFFF_FFFF) == UInt64(sandboxOff) else { continue }
                let v1 = buffer.readU64(at: i + 8)
                guard (v1 & (1 << 63)) == 0, (v1 & 0x7FF_FFFF_FFFF) == UInt64(seatbeltOff) else { continue }
                let vOps = buffer.readU64(at: i + 32)
                if (vOps & (1 << 63)) == 0 {
                    return Int(vOps & 0x7FF_FFFF_FFFF)
                }
            }
        }
        return nil
    }
}
