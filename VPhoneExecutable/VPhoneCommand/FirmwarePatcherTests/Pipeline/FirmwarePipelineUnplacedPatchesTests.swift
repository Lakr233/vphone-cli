// FirmwarePipelineUnplacedPatchesTests.swift — A selected kernel patch that is not in the kernelcache is not recorded as installed.
//
// The kernel patchers go on without a patch that finds no place. The plan and
// the receipt used to list it all the same, as `kernel-cfw-display_promotion`
// on cloudOS 27.2.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit
import VPhonePatchKit

/// A kernel patcher that writes `written` and finds `inPlace` already done.
private final class RecordingKernelPatcher: KernelPatcherBase, BufferedPatcher {
    let component = "kernelcache"
    private let written: Set<String>

    init(written: Set<String>, inPlace: Set<String> = []) {
        self.written = written
        super.init(data: Data(count: 4), verbose: false)
        patchesInPlace = inPlace
    }

    func findAll() throws -> [PatchRecord] {
        // A record may name a part of its patch.
        written.sorted().map {
            PatchRecord(
                patchID: $0 + ".site", component: component, fileOffset: 0,
                originalBytes: Data(), patchedBytes: Data(), description: "",
            )
        }
    }

    func apply() throws -> Int {
        written.count
    }
}

@Suite("Kernel patches without a place")
struct FirmwarePipelineUnplacedPatchesTests {
    private static let promotion = FirmwarePatchSetCatalog.proMotionPatch
    private static let regionSize = "kernel-boot-shared_region_size"
    private static let iOSBase = VPhoneVersion("27.3")

    /// A standard VM's pipeline and plan, once every selected kernel patch but
    /// `missed` wrote a record.
    private func patched(
        cloudOS: String = "27.2",
        missed: Set<String> = [Self.promotion],
        inPlace: Set<String> = [],
        component: String = "kernelcache",
    ) throws -> (pipeline: FirmwarePipeline, plan: VPhonePatchPlan) {
        let pipeline = FirmwarePipeline(
            vmDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            variant: .jb, verbose: false, preset: FirmwarePatchSetCatalog.standardPreset,
        )
        let plan = try #require(try pipeline.resolveKernelPlan(iOSBase: Self.iOSBase, cloudOS: VPhoneVersion(cloudOS)))
        #expect(plan.enabled.isSuperset(of: missed))
        let (_, records) = try pipeline.patchData(
            Data(count: 4), componentName: component,
            patcherFactories: [{ _, _ in RecordingKernelPatcher(written: plan.enabled.subtracting(missed), inPlace: inPlace) }],
        )
        pipeline.noteUnplacedPatches(component: component, records: records, plan: plan)
        return (pipeline, plan)
    }

    @Test func `a patch without a record is neither installed nor pending`() throws {
        let (pipeline, plan) = try patched()
        #expect(pipeline.unplacedPatches == [Self.promotion])
        let live = pipeline.liveKernelPatches(mixed: true)
        #expect(!live.contains(Self.promotion))

        let declarations = FirmwarePatchSetCatalog.allDeclarations.filter { $0.target == .firmware(.kernelcache) }
        func state(applied: Set<String>, notApplicable: Set<String>) throws -> FirmwarePatchDrift.PatchState {
            try #require(FirmwarePatchDrift.states(
                declarations: declarations,
                wanted: plan.enabled,
                planned: plan.enabled,
                applied: ["kernelcache": applied],
                notApplicable: notApplicable,
                part: { _ in "kernelcache" },
            ).first { $0.identifier == Self.promotion })
        }
        let recorded = try state(applied: live, notApplicable: pipeline.unplacedPatches)
        #expect(recorded.applied == false)
        #expect(recorded.notApplicable)
        #expect(recorded.isPending == false)
        // One that is missing for any other reason still counts.
        #expect(try state(applied: live, notApplicable: []).isPending == true)
    }

    /// `cfw install` refuses a cache over 6 GiB without this name in the
    /// receipt. A 27 kernel has the wider region itself and is not patched.
    @Test(arguments: [("26.4", false), ("27.0", true), ("27.2", true)])
    func `the region size counts on a kernel that has it`(cloudOS: String, counts: Bool) throws {
        let (pipeline, plan) = try patched(cloudOS: cloudOS, missed: [Self.regionSize])
        #expect(pipeline.unplacedPatches == (counts ? [] : [Self.regionSize]))
        #expect(pipeline.liveKernelPatches(mixed: false).contains(Self.regionSize) == counts)
        // The restore writes its receipt from the plan.
        let written = VPhoneVirtualMachinePatchPlan(
            plan: plan, iOSBase: Self.iOSBase, cloudOS: VPhoneVersion(cloudOS), unplacedPatches: pipeline.unplacedPatches,
        )
        #expect(written.placedPatches.contains(Self.regionSize) == counts)
    }

    @Test func `a patch that finds its change already made counts`() throws {
        let shared: Set = ["kernel-boot-post_validation_unsigned", "kernel-boot-bsd_init_auth"]
        #expect(try patched(missed: shared, inPlace: shared).pipeline.unplacedPatches.isEmpty)
        #expect(try patched(missed: shared).pipeline.unplacedPatches == shared)
    }

    @Test func `the plan keeps the patch enabled for releases that do not know the list`() throws {
        let (pipeline, plan) = try patched()
        let written = VPhoneVirtualMachinePatchPlan(
            plan: plan, iOSBase: Self.iOSBase, cloudOS: VPhoneVersion("27.2"), unplacedPatches: pipeline.unplacedPatches,
        )
        let read = try PropertyListDecoder().decode(VPhoneVirtualMachinePatchPlan.self, from: PropertyListEncoder().encode(written))
        #expect(read.unplacedPatches == [Self.promotion])
        #expect(read.isEnabled(Self.promotion))
        #expect(read.placedPatches == plan.enabled.subtracting([Self.promotion]))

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
