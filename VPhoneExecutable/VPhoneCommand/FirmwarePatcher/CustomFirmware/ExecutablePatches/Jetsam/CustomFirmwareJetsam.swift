// CustomFirmwareJetsam.swift — Keep launchd running when a jetsam overlay names a
// category it has not loaded.
//
// WHY
// ---
// `/sbin/launchd` merges jetsam property overlays (the Developer disk image's,
// a cryptex's) into the property categories it loaded at boot. An entry for a
// category that was never loaded makes it log "jetsam property category (%s) is
// not initialized" and end itself. initproc dying is a panic. A guest whose
// device tree names no jetsam product type loads no category at all, so the
// first overlay stops it (`Research/0_binary_patch_comparison/device-identity.md`).
//
// The merge runs once for each entry of the overlay and returns true to go on
// with the next one. It already passes over the "Global" entry and values of
// another type that way. This patch sends an entry of an unloaded category down
// the same path. Entries of loaded categories are merged as Apple wrote it.
//
// REVEAL PROCEDURE (no file offset, virtual address or instruction byte in
// this file is written down — every step derives its address and has one answer
// or throws):
//
//   1. String — the failure message, a whole C string that occurs once.
//   2. Cross-reference — the one ADRP+ADD pair in `__TEXT,__text` that computes
//      its address.
//   3. Function — the entry of `LC_FUNCTION_STARTS` around the reference. Not a
//      `pacibsp` search: a tvOS or HomePod launchd is arm64 and has none, and
//      the iPhone Duo's signs with `pacibsppc`.
//   4. Failure block — the basic block containing the reference. Nothing falls
//      through into it.
//   5. Guard — the one conditional branch whose target is that block.
//   6. Return block — the one block ahead of it that other conditional branches
//      of the function go to and that only returns true.
//
// The guard keeps its condition and gets the return block as its target, so it
// still leads loaded categories to the merge.
//
// Until 2026-12 the patch took the earliest conditional branch into the return
// block and made it unconditional. That is the `cbz` after
// `strcmp(name, "Global")`: every named entry of every overlay was dropped, and
// limits meant for the Developer disk image's daemons never applied. A file that
// still carries that edit gets Apple's branch back, or is refused.
//
// The replacement comes from the `ARM64Encoder` branch encoders and is decoded
// again to prove that only the destination differs. Branches are classified
// from Capstone's typed operands, never from operand text.
//
// IDEMPOTENCE
// -----------
// After the patch no branch reaches the failure block. A compiler emits no such
// block in a function without computed jumps, so that is what a second run
// recognises. See `Verdict.alreadyPatched`.
//
// SIGNING
// -------
// `reattest` defaults to false: every call site re-signs the result immediately
// afterwards, which rebuilds the signature whole.
// Pass `reattest: true` when nothing downstream re-signs — it recomputes the
// slot hash of the one page this patch dirties through
// `CustomFirmwareMachOCodeSignature`, short tail slot included, and the result passes
// `codesign -v`.

import Foundation
import VPhonePatchKit

public enum CustomFirmwareJetsamPatcher {
    // MARK: - Anchors

    /// What launchd logs before it ends itself: the format string, as the image
    /// carries it.
    public static let failureMessage = "jetsam property category (%s) is not initialized"

    /// Conditional branches that can gate the jetsam failure path. Matched
    /// against Capstone's mnemonic, which is the instruction's identity; the
    /// target comes from its typed immediate operand.
    static let conditionalBranchMnemonics: Set<String> = [
        "b.eq", "b.ne", "b.cs", "b.hs", "b.cc", "b.lo", "b.mi", "b.pl",
        "b.vs", "b.vc", "b.hi", "b.ls", "b.ge", "b.lt", "b.gt", "b.le",
        "cbz", "cbnz", "tbz", "tbnz",
    ]

    /// Instructions to decode from a branch target while deciding whether it is
    /// a return block: the result, the frame's register pairs and the return.
    static let returnBlockProbeInstructions = 16

    // MARK: - Outcome

    /// What one run did.
    public struct Outcome: Sendable {
        public enum Verdict: Sendable, Equatable, CustomStringConvertible {
            /// The guard led to the failure block and now returns.
            case patched
            /// Nothing reaches the failure block: a previous run retargeted the
            /// guard. Nothing was written and nothing needed re-attesting.
            case alreadyPatched
            /// A dry run that located a live gate and stopped short of writing.
            case wouldPatch

            public var description: String {
                switch self {
                case .patched: "patched"
                case .alreadyPatched: "already patched"
                case .wouldPatch: "would patch"
                }
            }
        }

        public let verdict: Verdict
        /// File offset of the branch that was (or would be) retargeted.
        public let gateOffset: Int
        /// Virtual address of the same.
        public let gateVMA: UInt64
        /// File offset the gate branches to — the function's return block.
        public let returnBlockOffset: Int
        /// File offset of the block that ends launchd.
        public let failureOffset: Int
        /// File offset of the enclosing function's first instruction.
        public let functionOffset: Int
        /// The record of the guard's write, on a run that wrote or would write it.
        public let record: PatchRecord?
        /// The record of the write that takes back the edit of version 3.4.5 or
        /// earlier, on a run that found one.
        public let restored: PatchRecord?
        /// Slot hashes re-attestation replaced, on a run that wrote with
        /// `reattest: true`.
        public let rehashes: [CustomFirmwareSlotRehash]

        public init(
            verdict: Verdict,
            gateOffset: Int,
            gateVMA: UInt64,
            returnBlockOffset: Int,
            failureOffset: Int,
            functionOffset: Int,
            record: PatchRecord? = nil,
            restored: PatchRecord? = nil,
            rehashes: [CustomFirmwareSlotRehash] = [],
        ) {
            self.verdict = verdict
            self.gateOffset = gateOffset
            self.gateVMA = gateVMA
            self.returnBlockOffset = returnBlockOffset
            self.failureOffset = failureOffset
            self.functionOffset = functionOffset
            self.record = record
            self.restored = restored
            self.rehashes = rehashes
        }

        /// Sites this run put on disk.
        public var sitesWritten: Int {
            verdict == .patched ? [record, restored].compactMap(\.self).count : 0
        }
    }

    // MARK: - Entry points

    /// Patch `/sbin/launchd` in place.
    ///
    /// `reattest: true` recomputes the slot hash of the page the patch dirties
    /// so the binary still verifies on its own; leave it false when the caller
    /// re-signs (every current one does).
    @discardableResult
    public static func patch(
        fileAt url: URL,
        dryRun: Bool = false,
        reattest: Bool = false,
        log: ((String) -> Void)? = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) },
    ) throws -> Outcome {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw PatcherError.fileNotFound(url.path)
        }
        var data = try Data(contentsOfFileToRewrite: url)
        let outcome = try patch(&data, dryRun: dryRun, reattest: reattest, log: log)
        if !dryRun, outcome.verdict == .patched {
            try data.write(to: url)
        }
        return outcome
    }

    /// Patch a `/sbin/launchd` image held in memory.
    @discardableResult
    public static func patch(
        _ data: inout Data,
        dryRun: Bool = false,
        reattest: Bool = false,
        log: ((String) -> Void)? = nil,
    ) throws -> Outcome {
        if data.startIndex != 0 {
            data = Data(data)
        }

        let image = try Image(data: data)
        let site = try locate(in: image)
        let gateVMA = image.virtualAddress(ofTextOffset: site.gateOffset)
        log?("  Found \"\(failureMessage)\"")
        log?(String(format: "    string start: va:0x%llX", site.stringVMA))
        log?(String(format: "    xref at foff:0x%X", site.xrefOffset))
        log?(String(format: "    function at foff:0x%X", site.functionOffset))
        log?(String(format: "    failure block at foff:0x%X", site.failureOffset))
        log?(String(format: "    return block at foff:0x%X", site.returnBlockOffset))

        func outcome(
            _ verdict: Outcome.Verdict,
            record: PatchRecord? = nil,
            restored: PatchRecord? = nil,
            rehashes: [CustomFirmwareSlotRehash] = [],
        ) -> Outcome {
            Outcome(
                verdict: verdict,
                gateOffset: site.gateOffset,
                gateVMA: gateVMA,
                returnBlockOffset: site.returnBlockOffset,
                failureOffset: site.failureOffset,
                functionOffset: site.functionOffset,
                record: record,
                restored: restored,
                rehashes: rehashes,
            )
        }
        func edit(at offset: Int, to bytes: Data, _ description: String) -> PatchRecord {
            let original = Data(data[offset ..< offset + 4])
            return PatchRecord(
                patchID: "system-launchd-boot-jetsam_panic_guard_bypass",
                component: "launchd_jetsam",
                fileOffset: offset,
                virtualAddress: image.virtualAddress(ofTextOffset: offset),
                originalBytes: original,
                patchedBytes: bytes,
                beforeDisasm: describe(original, at: offset),
                afterDisasm: describe(bytes, at: offset),
                description: description,
            )
        }

        let restored = site.formerEdit.map {
            edit(at: $0.offset, to: $0.original, "edit of version 3.4.5 or earlier taken back: overlay entries apply again")
        }
        var guarded: PatchRecord?
        if !site.isAlreadyPatched {
            guard let branch = retarget(data, at: site.gateOffset, to: site.returnBlockOffset) else {
                throw PatcherError.invalidFormat(
                    String(
                        format: "launchd jetsam: the guard at 0x%X cannot branch to 0x%X",
                        site.gateOffset,
                        site.returnBlockOffset,
                    ),
                )
            }
            guarded = edit(at: site.gateOffset, to: branch, String(
                format: "guard 0x%X -> 0x%X (jetsam panic guard bypass)", site.failureOffset, site.returnBlockOffset,
            ))
        }

        let records = [restored, guarded].compactMap(\.self)
        guard !records.isEmpty else {
            log?(String(
                format: "  [=] already patched at 0x%X: %@ (jetsam panic guard bypass)",
                site.gateOffset,
                describe(Data(data[site.gateOffset ..< site.gateOffset + 4]), at: site.gateOffset),
            ))
            return outcome(.alreadyPatched)
        }
        for record in records {
            log?(String(
                format: "  %@ at 0x%X: %@ -> %@ (%@)",
                dryRun ? "[.] would patch" : "[+] patching",
                record.fileOffset,
                record.beforeDisasm,
                record.afterDisasm,
                record.description,
            ))
        }
        guard !dryRun else {
            return outcome(.wouldPatch, record: guarded, restored: restored)
        }

        var written = data
        for record in records {
            written.replaceSubrange(record.fileOffset ..< record.fileOffset + 4, with: record.patchedBytes)
        }
        // The finder reads its own result: the guard retargeted, and no earlier
        // edit left in front of it.
        let result = try locate(in: Image(data: written))
        guard result.isAlreadyPatched, result.formerEdit == nil else {
            throw PatcherError.patchVerificationFailed(
                String(format: "launchd jetsam: the result does not read as patched at 0x%X", site.gateOffset),
            )
        }

        var rehashes: [CustomFirmwareSlotRehash] = []
        if reattest {
            rehashes = try CustomFirmwareMachOCodeSignature.reattest(&written, modifiedOffsets: records.map(\.fileOffset))
            for rehash in rehashes {
                log?("  [.] re-attest \(rehash)")
            }
        }
        data = written

        log?(String(format: "  [+] Patched at 0x%X: jetsam panic guard bypass", site.gateOffset))
        return outcome(.patched, record: guarded, restored: restored, rehashes: rehashes)
    }
}
