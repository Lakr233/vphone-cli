// FirmwarePipelineRecordedKernel.swift — The kernelcache the last `fw patch` wrote,
// as a stand-in for one patched anew.
//
// `cfw update-kernel` takes it when the kernelcache mix cannot be built. It holds what
// the selection of that run asked for, so the question is whether the owner changed the
// selection since.

import Foundation
import VPhonePatchKit

public extension FirmwarePipeline {
    /// The kernel patches this VM's owner switched on or off since `recorded`.
    ///
    /// Only the kernel's: no other patch changes the kernelcache, and releases rename and
    /// add those of the guest.
    func kernelPatchesSwitched(since recorded: VPhoneVirtualMachinePatchPlan) throws -> Set<String> {
        let plan = try resolveKernelPlan(
            iOSBase: VPhoneVersion(recorded.iOSBaseVersion), cloudOS: VPhoneVersion(recorded.cloudOSVersion),
        )
        guard let plan else {
            throw PatcherError.invalidFormat("this VM has no patch preset to compare its recorded plan with")
        }
        // Of every set: the preset now may no longer have the one a recorded patch is in.
        let kernel = FirmwarePatchSetCatalog.allDeclarations.filter { $0.target == .firmware(.kernelcache) }.map(\.identifier)
        return plan.enabled.symmetricDifference(recorded.selectedPatches).intersection(kernel)
    }
}
