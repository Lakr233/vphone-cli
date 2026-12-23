// FirmwarePipelineUnplacedPatchesTests.swift — A selected kernel patch that finds no place is not recorded as installed.
//
// The kernel patchers go on without such a patch. The plan and the receipt used
// to list it all the same, as `kernel-cfw-display_promotion` on cloudOS 27.2.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit
import VPhonePatchKit

@Suite("Kernel patches without a place")
struct FirmwarePipelineUnplacedPatchesTests {
    private static let missed = FirmwarePatchSetCatalog.proMotionPatch
    private static let iOSBase = VPhoneVersion("27.3")
    private static let cloudOS = VPhoneVersion("27.2")

    /// A standard VM's pipeline and plan, once every selected kernel patch but
    /// `missed` wrote a record.
    private func patched(component: String = "kernelcache") throws -> (pipeline: FirmwarePipeline, plan: VPhonePatchPlan) {
        let pipeline = FirmwarePipeline(
            vmDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            variant: .jb, verbose: false, preset: FirmwarePatchSetCatalog.standardPreset,
        )
        let plan = try #require(try pipeline.resolveKernelPlan(iOSBase: Self.iOSBase, cloudOS: Self.cloudOS))
        #expect(plan.isEnabled(Self.missed))
        let records = plan.enabled.subtracting([Self.missed]).map { identifier in
            // A record may name a part of its patch.
            PatchRecord(
                patchID: identifier + ".site", component: component, fileOffset: 0, virtualAddress: nil,
                originalBytes: Data(), patchedBytes: Data(), description: "",
            )
        }
        pipeline.noteUnplacedPatches(component: component, records: records, plan: plan)
        return (pipeline, plan)
    }

    @Test func `a patch without a record is neither installed nor pending`() throws {
        let (pipeline, plan) = try patched()
        #expect(pipeline.unplacedPatches == [Self.missed])
        let live = pipeline.liveKernelPatches(mixed: true)
        #expect(!live.contains(Self.missed))

        let declarations = FirmwarePatchSetCatalog.allDeclarations.filter { $0.target == .firmware(.kernelcache) }
        func state(applied: Set<String>, notApplicable: Set<String>) throws -> FirmwarePatchDrift.PatchState {
            try #require(FirmwarePatchDrift.states(
                declarations: declarations,
                wanted: plan.enabled,
                planned: plan.enabled,
                applied: ["kernelcache": applied],
                notApplicable: notApplicable,
                part: { _ in "kernelcache" },
            ).first { $0.identifier == Self.missed })
        }
        let recorded = try state(applied: live, notApplicable: pipeline.unplacedPatches)
        #expect(recorded.applied == false)
        #expect(recorded.notApplicable)
        #expect(recorded.isPending == false)
        // One that is missing for any other reason still counts.
        #expect(try state(applied: live, notApplicable: []).isPending == true)
    }

    @Test func `the plan keeps the patch enabled for releases that do not know the list`() throws {
        let (pipeline, plan) = try patched()
        let written = VPhoneVirtualMachinePatchPlan(
            plan: plan, iOSBase: Self.iOSBase, cloudOS: Self.cloudOS, unplacedPatches: pipeline.unplacedPatches,
        )
        let read = try PropertyListDecoder().decode(VPhoneVirtualMachinePatchPlan.self, from: PropertyListEncoder().encode(written))
        #expect(read.unplacedPatches == [Self.missed])
        #expect(read.isEnabled(Self.missed))
        #expect(read.placedPatches == plan.enabled.subtracting([Self.missed]))

        // A plan from such a release has no list.
        var old = try #require(PropertyListSerialization.propertyList(
            from: PropertyListEncoder().encode(written), format: nil,
        ) as? [String: Any])
        #expect(old.removeValue(forKey: "UnplacedPatches") != nil)
        let data = try PropertyListSerialization.data(fromPropertyList: old, format: .xml, options: 0)
        #expect(try PropertyListDecoder().decode(VPhoneVirtualMachinePatchPlan.self, from: data).placedPatches == plan.enabled)
    }

    @Test func `only the kernelcache is looked at`() throws {
        #expect(try patched(component: "TXM").pipeline.unplacedPatches.isEmpty)
    }
}
