// FirmwarePipelineRecordedKernel.swift — The kernelcache the last `fw patch` wrote,
// as a stand-in for one patched anew.
//
// `cfw update-kernel` takes it when the kernelcache mix cannot be built. It holds what
// the selection of that run asked for, so the question is whether the owner changed the
// selection since.

import Foundation
import VPhoneCoreKit
import VPhonePatchKit

public extension FirmwarePipeline {
    /// The kernel patches this VM's owner switched on or off since `recorded`, and the
    /// external sets they removed.
    ///
    /// Only the kernel's: no other patch changes the kernelcache, and releases rename and
    /// add those of the guest. What an external set changed is not known here.
    func kernelPatchesSwitched(since recorded: VPhoneVirtualMachinePatchPlan) throws -> Set<String> {
        let cloudOS = VPhoneVersion(recorded.cloudOSVersion)
        let plan = try resolveKernelPlan(
            iOSBase: VPhoneVersion(recorded.iOSBaseVersion), cloudOS: cloudOS,
        )
        guard let plan else {
            throw PatcherError.invalidFormat("this VM has no patch preset to compare its recorded plan with")
        }
        // Of every set: the preset now may no longer have the one a recorded patch is in.
        let kernel = FirmwarePatchSetCatalog.allDeclarations.filter { $0.target == .firmware(.kernelcache) }.map(\.identifier)
        let sets = Set(FirmwarePatchSetCatalog.bundled.map(\.identifier)).union(plan.patchSets.map(\.identifier))
        var switched = plan.enabled.symmetricDifference(recorded.selectedPatches).intersection(kernel)
            .union(Set(recorded.patchSets).subtracting(sets))
        // cloudOS 27.2+ kernels implement Task3 natively (0 bytes written), so an
        // older recorded plan without it already holds the identical kernel bytes.
        if let cloudOS, cloudOS >= VPhoneVersion(major: 27, minor: 2) {
            switched.remove(FirmwarePatchSetCatalog.paravirtTask3Patch)
        }
        return switched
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
