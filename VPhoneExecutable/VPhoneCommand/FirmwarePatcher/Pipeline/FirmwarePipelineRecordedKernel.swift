// FirmwarePipelineRecordedKernel.swift — The kernelcache the last `fw patch` wrote,
// as a stand-in for one patched anew.
//
// `cfw update-kernel` takes it when the kernelcache mix cannot be built. It holds what
// the release and the selection of that run asked for, so two questions come first:
// did the owner change the selection since, and what does this release want besides.

import Foundation
import VPhoneCoreKit
import VPhonePatchKit

/// What a kernelcache patched for a recorded plan says about the kernel patches this
/// release selects and that run did not write.
public struct RecordedKernelcacheReview: Sendable {
    public var inPlace: Set<String>
    public var notNeeded: Set<String>
    public var misses: [FirmwarePatchMiss]

    public init(inPlace: Set<String> = [], notNeeded: Set<String> = [], misses: [FirmwarePatchMiss] = []) {
        self.inPlace = inPlace
        self.notNeeded = notNeeded
        self.misses = misses
    }
}

public extension FirmwarePipeline {
    /// The kernel patches this VM's owner switched on or off since `recorded`, and the
    /// external sets they removed.
    ///
    /// Only the kernel's: no other patch changes the kernelcache, and releases rename and
    /// add those of the guest. A patch the older release left out by version was not the
    /// owner's choice either. What an external set changed is not known here.
    func kernelPatchesSwitched(since recorded: VPhoneVirtualMachinePatchPlan) throws -> Set<String> {
        let (plan, added, removed) = try kernelSelection(comparedWith: recorded)
        let sets = Set(FirmwarePatchSetCatalog.bundled.map(\.identifier)).union(plan.patchSets.map(\.identifier))
        return removed.union(added.subtracting(recorded.leftOutByVersion))
            .union(Set(recorded.patchSets).subtracting(sets))
    }

    /// Whether `fw patch` wrote `kernelcache`, the file at `path` of the restore tree
    /// `tree`. It puts the original aside before it writes, and `fw prepare` removes the
    /// originals with the tree they belong to, but not the plan of the last run.
    ///
    /// A run that ended between the two leaves the shipped file in both places. A mix is
    /// never the file it replaced. Any other kernelcache is when no patch of it is on.
    static func hasPatchedKernelcache(
        _ kernelcache: Data, at path: String, tree: String, isMix: Bool, in machine: VPhoneConfinedDirectory,
    ) -> Bool {
        guard let original = try? machine.readData("\(originalsDirectoryName)/\(tree)/\(path)") else { return false }
        return !isMix || original != kernelcache
    }

    /// Looks for the patches `recorded` lacks or could not place in the `kernelcache`
    /// patched for it, with their own finders. What they would still write there, or do
    /// not find, it misses. Up to 3.4.5 a patch the kernel has itself was unplaced too.
    func reviewRecordedKernelcache(
        _ kernelcache: Data, recorded: VPhoneVirtualMachinePatchPlan,
    ) throws -> RecordedKernelcacheReview {
        let (plan, added, _) = try kernelSelection(comparedWith: recorded)
        let unwritten = added.union(plan.enabled.intersection(recorded.unplacedPatches).intersection(kernelPatches))
        var review = RecordedKernelcacheReview(notNeeded: unwritten.intersection(notApplicablePatches))
        let wanted = unwritten.subtracting(review.notNeeded)
        guard !wanted.isEmpty else { return review }

        // A run of its own that has only these patches on. Its result is thrown away: the
        // code caves of a patched kernel are no place to patch a second time. The narrow
        // user client gate is not needed beside the wide one, so that one stays on.
        let on = wanted.union([KernelCustomFirmwarePatcher.wideUserClientGate])
        let trial = FirmwarePipeline(
            vmDirectory: vmDirectory,
            variant: variant,
            verbose: false,
            preset: preset,
            patchSets: patchSets,
            blockedPatches: blockedPatches.union(plan.enabled.subtracting(on)),
            allowedPatches: allowedPatches,
        )
        let payload = try KernelCacheMixer.payload(of: kernelcache)
        do {
            _ = try trial.patchKernelcache(payload, iOSBase: recorded.iOSBase, cloudOS: recorded.cloudOS)
        } catch {
            // What a patcher that finished said still counts.
            log("  [-] the recorded kernelcache could not be read to the end: \(error)")
        }
        review.inPlace = wanted.intersection(trial.outcomes.inPlace)
        review.notNeeded.formUnion(wanted.intersection(trial.outcomes.notNeeded.keys))
        review.misses = plan.declarations
            .filter { wanted.subtracting(review.inPlace).subtracting(review.notNeeded).contains($0.identifier) }
            .map { FirmwarePatchMiss($0, reason: FirmwarePatchMiss.notWrittenByLastRun) }
        return review
    }

    /// This release's plan, with the kernel patches it has on and `recorded` does not, and
    /// the reverse.
    private func kernelSelection(
        comparedWith recorded: VPhoneVirtualMachinePatchPlan,
    ) throws -> (plan: VPhonePatchPlan, added: Set<String>, removed: Set<String>) {
        guard let plan = try resolveKernelPlan(iOSBase: recorded.iOSBase, cloudOS: recorded.cloudOS) else {
            throw PatcherError.invalidFormat("this VM has no patch preset to compare its recorded plan with")
        }
        let now = plan.enabled.intersection(kernelPatches)
        let before = recorded.selectedPatches.intersection(kernelPatches)
        return (plan, now.subtracting(before), before.subtracting(now))
    }

    /// Of every set: the preset now may no longer have the one a recorded patch is in.
    private var kernelPatches: Set<String> {
        Set(FirmwarePatchSetCatalog.allDeclarations.filter { $0.target == .firmware(.kernelcache) }.map(\.identifier))
    }
}

public extension VPhoneVirtualMachinePatchPlan {
    /// The kernel patches the run of this plan did not write. Up to 3.4.5 these include
    /// patches the kernel has no use for.
    var unwrittenKernelPatches: [FirmwarePatchMiss] {
        FirmwarePatchSetCatalog.allDeclarations
            .filter { $0.target == .firmware(.kernelcache) && unplacedPatches.contains($0.identifier) }
            .map { FirmwarePatchMiss($0, reason: FirmwarePatchMiss.notWrittenByLastRun) }
    }
}

private extension VPhoneVirtualMachinePatchPlan {
    var iOSBase: VPhoneVersion? {
        VPhoneVersion(iOSBaseVersion)
    }

    var cloudOS: VPhoneVersion? {
        VPhoneVersion(cloudOSVersion)
    }
}
