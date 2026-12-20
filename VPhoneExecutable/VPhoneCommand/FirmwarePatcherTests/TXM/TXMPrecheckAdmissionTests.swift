import Foundation
@testable import FirmwarePatcher
import Testing
import VPhoneCoreKit
import VPhonePatchKit

@Suite("TXM pre-check admission")
struct TXMPrecheckAdmissionTests {
    // Unmodified selector-24 pre-check walk (`sub_30BAC`) from TXM 187.100.3
    // (same verified fixture as TXMExecutableRemapTests fragment 0x4458).
    private static let txm187PrecheckWalkHex = """
    7f2303d5ffc301d1fa6702a9f85f03a9f65704a9f44f05a9fd7b06a9fd830191
    f30301aaf40300aaff7f01a9960644f8ff0700f9c81240f9680000b5c80e40f9
    480400b4d7c24039ff020072e843009115119f9ab8feffd018e7149179008052
    c81240f9480000b5c80e40f900f35f38e10314aae20315aa31ca8fd211093fd7
    1f1c1872e100005497010036e0430091e123009185f0ff97e8234039e8000836
    180b0091390700f1c1fdff54003285524000a072070000140803403968020039
    0012805203000014001285522000a072fd7b46a9f44f45a9f65744a9f85f43a9
    fa6742a9ffc30191ff0f5fd6
    """

    // `blraa x8, x17` extracted from the unmodified TXM 187.100.3 walk above (+0x7C).
    private static let blraaX8X17 = Data([0x11, 0x09, 0x3F, 0xD7])

    private static func decodeHex(_ hex: String) -> Data {
        let chars = Array(hex.filter { !$0.isWhitespace })
        precondition(chars.count % 2 == 0)
        var out = Data()
        out.reserveCapacity(chars.count / 2)
        for idx in stride(from: 0, to: chars.count, by: 2) {
            let pair = String(chars[idx ... idx + 1])
            out.append(UInt8(pair, radix: 16)!)
        }
        return out
    }

    private func appendInstructions(_ insns: [Data], to data: inout Data) {
        for insn in insns {
            precondition(insn.count == 4)
            data.append(insn)
        }
    }

    /// Unrelated TXM helper carrying `mov x17, #0x7e51 ; blraa x8, x17` without a policy-table walk.
    private func makeSelectorDecoy(
        includeV18TableLoad: Bool = false,
        includeBodyMovX19: Bool = false,
        includeEpilogue: Bool = true,
    ) throws -> Data {
        var fn = Data()
        let movSelector = try #require(ARM64Encoder.encodeMovzX(rd: 17, imm16: 0x7E51))
        let ldrV18 = try #require(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 22, rn: 0, offset: 0))
        appendInstructions([
            ARM64.pacibsp,
            ARM64.encodeU32(ARM64.stpFP_LR_pre),
            ARM64.encodeU32(ARM64.movFP_SP),
        ], to: &fn)
        if includeBodyMovX19 {
            appendInstructions([ARM64Encoder.encodeMovX(rd: 19, rm: 1)], to: &fn)
        }
        if includeV18TableLoad {
            appendInstructions([ldrV18], to: &fn)
        }
        appendInstructions([
            ARM64.nop,
            movSelector,
            Self.blraaX8X17,
        ], to: &fn)
        if includeEpilogue {
            appendInstructions([
                ARM64.encodeU32(ARM64.c23_ldpFP_LR),
                ARM64.retab,
            ], to: &fn)
        } else {
            appendInstructions([ARM64.ret], to: &fn)
        }
        return fn
    }

    /// Minimal cloudOS 18.x selector-24 pre-check walk (`ldr x22, [x0]`, `mov x19, x1` only).
    private func makeV18PrecheckWalk(
        tableLoad: Data? = nil,
        bodyPadWords: Int = 4,
    ) throws -> (data: Data, bodyOffset: Int, epilogueOffset: Int) {
        var fn = Data()
        let ldrTable = try tableLoad ?? #require(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 22, rn: 0, offset: 0))
        let movSelector = try #require(ARM64Encoder.encodeMovzX(rd: 17, imm16: 0x7E51))

        appendInstructions([
            ARM64.pacibsp,
            ARM64.encodeU32(ARM64.stpFP_LR_pre),
            ARM64.encodeU32(ARM64.movFP_SP),
            ARM64Encoder.encodeMovX(rd: 19, rm: 1),
        ], to: &fn)
        let bodyOffset = fn.count

        appendInstructions([ldrTable], to: &fn)
        for _ in 0 ..< bodyPadWords {
            appendInstructions([ARM64.nop], to: &fn)
        }
        appendInstructions([
            movSelector,
            Self.blraaX8X17,
        ], to: &fn)
        let epilogueOffset = fn.count
        appendInstructions([
            ARM64.encodeU32(ARM64.c23_ldpFP_LR),
            ARM64.retab,
        ], to: &fn)
        return (fn, bodyOffset, epilogueOffset)
    }

    /// Minimal legacy trustcache binary-search function so `TXMDevPatcher.findAll()`
    /// passes `patchTrustcacheBypass()` on an 18.x TXM lacking `executable_remap` sites.
    private func makeLegacyTrustcacheFunction() throws -> Data {
        var fn = Data()
        let movMarker = try #require(ARM64Encoder.encodeMovzW(rd: 19, imm16: 0x2446))
        let movLen = try #require(ARM64Encoder.encodeMovzW(rd: 2, imm16: 0x14))
        appendInstructions([
            ARM64.pacibsp,
            movMarker,
            movLen,
        ], to: &fn)
        let blOff = fn.count
        let bl = try #require(ARM64Encoder.encodeBL(from: blOff, to: blOff + 0x10))
        let cbz = try #require(ARM64Encoder.encodeCompareBranch(
            nonzero: false,
            register: 0,
            from: blOff + 4,
            to: blOff + 0x10,
        ))
        let tbnz = try #require(ARM64Encoder.encodeTestBitBranch(
            nonzero: true,
            register: 0,
            bit: 31,
            from: blOff + 8,
            to: blOff + 0x10,
        ))
        appendInstructions([
            bl,
            cbz,
            tbnz,
            ARM64.nop,
            ARM64.retab,
        ], to: &fn)
        return fn
    }

    // MARK: - Classic 26.x / 27.x Walk

    @Test
    func `Classic 26.x/27.x walk skips preceding 0x7e51 decoys and emits type 0xa force-pass`() throws {
        var image = Data()
        image.append(try makeSelectorDecoy())
        image.append(try makeSelectorDecoy(includeV18TableLoad: true, includeBodyMovX19: false))
        image.append(try makeSelectorDecoy(includeV18TableLoad: true, includeBodyMovX19: true, includeEpilogue: false))
        let walkStart = image.count
        image.append(Self.decodeHex(Self.txm187PrecheckWalkHex))

        let expectedBody = walkStart + 0x28
        let expectedEpilogue = walkStart + 0xD0

        let patcher = TXMDevPatcher(data: image, verbose: false)
        patcher.patchPrecheckForcePass()

        #expect(patcher.patches.count == 4)
        #expect(patcher.patches.map(\.patchID) == [
            "txm-exp-precheck_admission.mark_type",
            "txm-exp-precheck_admission.store_type",
            "txm-exp-precheck_admission.pass",
            "txm-exp-precheck_admission.branch",
        ])
        #expect(patcher.patches.map(\.fileOffset) == [
            expectedBody,
            expectedBody + 4,
            expectedBody + 8,
            expectedBody + 12,
        ])
        #expect(patcher.patches[0].patchedBytes == ARM64.movW8_0xA)
        #expect(patcher.patches[1].patchedBytes == ARM64.strbW8X19)
        #expect(patcher.patches[2].patchedBytes == ARM64.movW0_0x90)
        #expect(patcher.patches[3].patchedBytes == ARM64Encoder.encodeB(from: expectedBody + 12, to: expectedEpilogue))
    }

    // MARK: - cloudOS 18.x Walk

    @Test
    func `cloudOS 18.x walk skips decoys and emits type 0x8 force-pass right after mov x19, x1`() throws {
        var image = Data()
        image.append(try makeSelectorDecoy())
        image.append(try makeSelectorDecoy(includeV18TableLoad: true, includeBodyMovX19: false))
        image.append(try makeSelectorDecoy(includeV18TableLoad: true, includeBodyMovX19: true, includeEpilogue: false))
        let walkStart = image.count
        let walk = try makeV18PrecheckWalk()
        image.append(walk.data)

        let expectedBody = walkStart + walk.bodyOffset
        let expectedEpilogue = walkStart + walk.epilogueOffset

        let patcher = TXMDevPatcher(data: image, verbose: false)
        patcher.patchPrecheckForcePass()

        let expectedType = try #require(ARM64Encoder.encodeMovzW(rd: 8, imm16: 0x8))
        #expect(patcher.patches.count == 4)
        #expect(patcher.patches.map(\.patchID) == [
            "txm-exp-precheck_admission.mark_type",
            "txm-exp-precheck_admission.store_type",
            "txm-exp-precheck_admission.pass",
            "txm-exp-precheck_admission.branch",
        ])
        #expect(patcher.patches.map(\.fileOffset) == [
            expectedBody,
            expectedBody + 4,
            expectedBody + 8,
            expectedBody + 12,
        ])
        #expect(patcher.patches[0].patchedBytes == expectedType)
        #expect(patcher.patches[1].patchedBytes == ARM64.strbW8X19)
        #expect(patcher.patches[2].patchedBytes == ARM64.movW0_0x90)
        #expect(patcher.patches[3].patchedBytes == ARM64Encoder.encodeB(from: expectedBody + 12, to: expectedEpilogue))
    }

    // MARK: - Negative Shapes & Bounds

    @Test
    func `Non-matching ldr x22 shapes and short bodies are rejected`() throws {
        let nonZeroX0 = try #require(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 22, rn: 0, offset: 0x8))
        let nonPostIndexX20 = try #require(ARM64Encoder.encodeLdrXUnsignedOffset(rt: 22, rn: 20, offset: 0x40))

        for badLoad in [nonZeroX0, nonPostIndexX20] {
            let walk = try makeV18PrecheckWalk(tableLoad: badLoad)
            let patcher = TXMDevPatcher(data: walk.data, verbose: false)
            patcher.patchPrecheckForcePass()
            #expect(patcher.patches.isEmpty)
        }

        // Body has only 3 instructions (ldr + mov x17 + blraa = 12 bytes < 16) before epilogue.
        let shortWalk = try makeV18PrecheckWalk(bodyPadWords: 0)
        #expect(shortWalk.epilogueOffset - shortWalk.bodyOffset < 16)
        let shortPatcher = TXMDevPatcher(data: shortWalk.data, verbose: false)
        shortPatcher.patchPrecheckForcePass()
        #expect(shortPatcher.patches.isEmpty)
    }

    // MARK: - Applicability & Pipeline Plan Superseding

    @Test
    func `Applicability gates pre-check admission to iOS 18 and 27 only`() throws {
        let id = TXMDevPatcher.precheckAdmissionID
        func resolve(iOS: String?, cloud: String?) throws -> VPhonePatchPlan {
            try VPhonePatchPlan.resolve(
                preset: FirmwarePatchSetCatalog.standardPreset,
                patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: iOS.flatMap(VPhoneVersion.init),
                cloudOS: cloud.flatMap(VPhoneVersion.init),
                allowed: [id],
                presets: FirmwarePatchSetCatalog.builtInPresets,
            )
        }

        let plan18 = try resolve(iOS: "18.6", cloud: "18.6")
        #expect(plan18.isEnabled(id))
        #expect(!plan18.skippedByVersion.contains(id))

        let plan27 = try resolve(iOS: "27.0.1", cloud: "26.4")
        #expect(plan27.isEnabled(id))
        #expect(!plan27.skippedByVersion.contains(id))

        let plan26 = try resolve(iOS: "26.4", cloud: "26.4")
        #expect(!plan26.isEnabled(id))
        #expect(plan26.skippedByVersion.contains(id))

        let planNil = try resolve(iOS: nil, cloud: nil)
        #expect(!planNil.isEnabled(id))
        #expect(planNil.skippedByVersion.contains(id))
    }

    @Test
    func `standard + allow precheck supersedes executable_remap in pipeline, plan, receipt, and TXMDevPatcher on 18.x`() throws {
        let precheckID = TXMDevPatcher.precheckAdmissionID
        let remapID = TXMDevPatcher.executableRemapID

        let vmDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("txm-precheck-18-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: vmDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: vmDir) }
        try VPhoneVirtualMachineManifest.newVM()
            .write(to: vmDir.appendingPathComponent("config.plist"))

        let base = VPhoneVersion("18.6")
        let cloud = VPhoneVersion("18.6")
        let pipeline = FirmwarePipeline(
            vmDirectory: vmDir,
            variant: .jb,
            verbose: false,
            preset: FirmwarePatchSetCatalog.standardPreset,
            allowedPatches: [precheckID],
        )

        let plan = try #require(try pipeline.resolvePlan(iOSBase: base, cloudOS: cloud))
        #expect(plan.isEnabled(precheckID))
        #expect(plan.isEnabled(remapID))

        try pipeline.resolveFirmwareApplicability(
            restoreDir: vmDir,
            iOSBase: base,
            cloudOS: cloud,
            plan: plan,
        )
        #expect(pipeline.notApplicablePatches.contains(remapID))
        #expect(!pipeline.notApplicablePatches.contains(precheckID))

        // PatchPlan.plist excludes executable_remap from enabledPatches and records it as not applicable.
        let recorded = VPhoneVirtualMachinePatchPlan(
            plan: plan,
            iOSBase: base,
            cloudOS: cloud,
            notApplicablePatches: pipeline.notApplicablePatches,
        )
        #expect(recorded.isEnabled(precheckID))
        #expect(!recorded.isEnabled(remapID))
        #expect(recorded.notApplicablePatches.contains(remapID))

        // PatchReceipt.plist restoredParts reflects the same truth.
        let restored = FirmwarePatchDrift.restoredParts(enabledPatches: Set(recorded.enabledPatches))
        let txmRecorded = try #require(restored[.txm])
        #expect(txmRecorded.contains(precheckID))
        #expect(!txmRecorded.contains(remapID))

        // Synthetic cloudOS 18.x TXM image: trustcache bypass + 18.x pre-check walk, NO executable_remap sites.
        var image = Data()
        image.append(try makeLegacyTrustcacheFunction())
        image.append(try makeV18PrecheckWalk().data)

        // Without precheck_admission, standard fails because executable_remap sites are absent.
        let standardPlan = try VPhonePatchPlan.resolve(
            preset: FirmwarePatchSetCatalog.standardPreset,
            patchSets: FirmwarePatchSetCatalog.bundled,
            iOSBase: base,
            cloudOS: cloud,
            presets: FirmwarePatchSetCatalog.builtInPresets,
        )
        let standardPatcher = TXMDevPatcher(data: image, verbose: false)
        standardPatcher.gate = VPhonePatchGate(
            declared: Set(standardPlan.declarations.map(\.identifier)),
            enabled: standardPlan.enabled,
        )
        #expect(throws: PatcherError.self) {
            _ = try standardPatcher.findAll()
        }

        // With standard + allowed precheck_admission (no --block executable_remap),
        // TXMDevPatcher succeeds using the pipeline gate and emits precheck + base trustcache bypass.
        let gatedPatcher = TXMDevPatcher(data: image, verbose: false)
        gatedPatcher.gate = VPhonePatchGate(
            declared: Set(plan.declarations.map(\.identifier)),
            enabled: plan.enabled.subtracting(pipeline.notApplicablePatches),
        )
        let records = try gatedPatcher.findAll()
        #expect(records.contains { $0.patchID == "txm-boot-trustcache_bypass" })
        #expect(records.filter { $0.patchID.hasPrefix("\(precheckID).") }.count == 4)
        #expect(!records.contains { $0.patchID.hasPrefix(remapID) })
    }
}
