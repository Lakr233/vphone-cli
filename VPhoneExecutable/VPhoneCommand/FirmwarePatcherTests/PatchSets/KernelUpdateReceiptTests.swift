// KernelUpdateReceiptTests.swift — What `cfw update-kernel` records as live.
//
// The receipt may name only patches the guest has a use for. `fw patches`
// compares it with a selection that leaves the others out, so one too many
// reads as a pending change no update clears.

import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit
import VPhonePatchKit

struct KernelUpdateReceiptTests {
    private static let x1 = "kernel-boot-arm64e_x1"
    private static let mix = FirmwareResearchBoardPatchSet.kernelMix

    /// The kernel patches `fw patches` calls pending on a VM with the standard
    /// preset and an unchanged selection, once an update recorded `live`.
    private func pending(on device: VPhoneGuestDevice, mixed: Bool, live: (FirmwarePipeline) -> Set<String>) throws -> [String] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try VPhoneVirtualMachineManifest.newVM().updating(guestDevice: device).write(to: root.appendingPathComponent("config.plist"))

        let iOSBase = VPhoneVersion("27.2")
        let cloudOS = VPhoneVersion(mixed ? "27.2" : "26.1")
        let pipeline = FirmwarePipeline(vmDirectory: root, variant: .jb, verbose: false, preset: FirmwarePatchSetCatalog.standardPreset)
        let plan = try #require(try pipeline.resolveKernelPlan(iOSBase: iOSBase, cloudOS: cloudOS))
        #expect(plan.enabled.isSuperset(of: [Self.x1, Self.mix]))

        // As `fw patch` leaves out what does not apply.
        var notApplicable: Set<String> = device.hasArm64eX1Userland ? [] : [Self.x1]
        if !mixed {
            notApplicable.insert(Self.mix)
        }
        let recorded = VPhoneVirtualMachinePatchPlan(plan: plan, iOSBase: iOSBase, cloudOS: cloudOS, notApplicablePatches: notApplicable)
        let declarations = FirmwarePatchSetCatalog.allDeclarations.filter { $0.target == .firmware(.kernelcache) }
        let receipt = FirmwarePatchDrift.restoredParts(enabledPatches: live(pipeline))[.kernelcache] ?? []
        return FirmwarePatchDrift.states(
            declarations: declarations,
            wanted: FirmwarePatchDrift.wantedPatches(selected: plan.enabled, declarations: declarations, iOSBase: iOSBase, cloudOS: cloudOS)
                .subtracting(recorded.notApplicablePatches),
            planned: Set(recorded.enabledPatches),
            applied: ["kernelcache": Set(receipt)],
            part: { _ in "kernelcache" },
        ).filter { $0.isPending == true }.map(\.identifier).sorted()
    }

    @Test(arguments: [VPhoneGuestDevice.iPhone17_3, .iPhone19_4], [true, false])
    func `nothing is pending after an update`(device: VPhoneGuestDevice, mixed: Bool) throws {
        #expect(try pending(on: device, mixed: mixed) { $0.liveKernelPatches(mixed: mixed) } == [])
    }

    @Test func `the plan alone would leave patches pending that never apply`() throws {
        #expect(try pending(on: .iPhone17_3, mixed: true) { $0.resolvedPlan?.enabled ?? [] } == [Self.x1])
        #expect(try pending(on: .iPhone17_3, mixed: false) { $0.resolvedPlan?.enabled ?? [] } == [Self.x1, Self.mix].sorted())
    }
}
