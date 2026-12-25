// FirmwarePipelineGuestKernelTests.swift — Where the pipeline takes the guest's own kernel from.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit
import VPhonePatchKit

@Suite("The guest's own kernel")
struct FirmwarePipelineGuestKernelTests {
    private static let path = "kernelcache.release.iphone17"

    /// A restore tree in a VM folder, with the kernelcaches the manifest names for
    /// each device class.
    private func withTree(
        _ kernels: [(deviceClass: String, path: String)] = [("d47ap", path)],
        _ test: (_ folder: URL, _ tree: URL) throws -> Void,
    ) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let tree = folder.appendingPathComponent("iPhone17,3_27.2_24B119_Restore")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try PropertyListSerialization.data(fromPropertyList: ["BuildIdentities": kernels.map {
            ["Info": ["DeviceClass": $0.deviceClass], "Manifest": ["KernelCache": ["Info": ["Path": $0.path]]]]
        }], format: .xml, options: 0).write(to: tree.appendingPathComponent("iPhone-BuildManifest.plist"))
        try test(folder, tree)
    }

    private func pipeline(_ folder: URL) -> FirmwarePipeline {
        FirmwarePipeline(vmDirectory: folder, variant: .jb, verbose: false)
    }

    private func write(_ interface: KernelUserlandInterface, to file: URL) throws {
        try SyntheticKernel(offering: interface).image().data.write(to: file)
    }

    @Test func `the kernelcache of the guest's firmware is read`() throws {
        try withTree { folder, tree in
            try write(.iOS27, to: tree.appendingPathComponent(Self.path))
            let pipeline = pipeline(folder)
            try pipeline.resolveGuestKernel(restoreDir: tree, device: .iPhone17_3)
            #expect(pipeline.guestKernel == .iOS27)
        }
    }

    @Test func `only the one release kernelcache of the device counts`() throws {
        // Another device's, the research kernel, one that leaves the tree, and two.
        for kernels in [
            [("d48ap", Self.path)], [("d47ap", "kernelcache.research.iphone17")], [("d47ap", "../kernelcache.release.iphone17")],
            [("d47ap", Self.path), ("d47ap", "kernelcache.release.other")],
        ] {
            try withTree(kernels) { _, tree in
                for name in [Self.path, "kernelcache.research.iphone17", "kernelcache.release.other", "../kernelcache.release.iphone17"] {
                    try write(.iOS27, to: tree.appendingPathComponent(name))
                }
                #expect(FirmwarePipeline.guestKernelcache(in: tree, for: .iPhone17_3) == nil)
            }
        }
        // Every build identity of a device names the same file.
        try withTree([("d47ap", Self.path), ("d47ap", Self.path)]) { _, tree in
            try write(.iOS27, to: tree.appendingPathComponent(Self.path))
            #expect(FirmwarePipeline.guestKernelcache(in: tree, for: .iPhone17_3)?.lastPathComponent == Self.path)
        }
    }

    /// With an OTA's userland the kernelcache of the IPSW is of an older release.
    @Test func `an OTA guest goes by the OTA's kernelcache`() throws {
        try withTree { folder, tree in
            try write(.beforeIOS27, to: tree.appendingPathComponent(Self.path))
            try Data().write(to: tree.appendingPathComponent(FirmwarePipeline.otaVersionFileName))
            #expect(FirmwarePipeline.guestKernelcache(in: tree, for: .iPhone17_3) == nil)
            try write(.iOS27, to: tree.appendingPathComponent(FirmwarePipeline.otaKernelcacheFileName))
            let pipeline = pipeline(folder)
            try pipeline.resolveGuestKernel(restoreDir: tree, device: .iPhone17_3)
            #expect(pipeline.guestKernel == .iOS27)
        }
    }

    /// On a research board the mix is written to the file the guest's own kernelcache was.
    @Test func `a second run reads the kept original, not the kernel that took its place`() throws {
        try withTree { folder, tree in
            let file = tree.appendingPathComponent(Self.path)
            try write(.iOS27, to: file)
            let pipeline = pipeline(folder)
            _ = try pipeline.pristineInput(for: file)
            try write(.beforeIOS27, to: file)
            try pipeline.resolveGuestKernel(restoreDir: tree, device: .iPhone17_3)
            #expect(pipeline.guestKernel == .iOS27)
        }
    }

    @Test func `a kernelcache that is none is an error, not a missing one`() throws {
        try withTree { folder, tree in
            try Data(count: 0x100).write(to: tree.appendingPathComponent(Self.path))
            #expect(throws: PatcherError.self) {
                try pipeline(folder).resolveGuestKernel(restoreDir: tree, device: .iPhone17_3)
            }
        }
    }

    // MARK: - The recorded plan

    private func plan(iOSBase: String, cloudOS: String, guest: KernelUserlandInterface?) throws -> VPhoneVirtualMachinePatchPlan {
        try VPhoneVirtualMachinePatchPlan(
            plan: .resolve(
                preset: FirmwarePatchSetCatalog.standardPreset, patchSets: FirmwarePatchSetCatalog.bundled,
                iOSBase: VPhoneVersion(iOSBase), cloudOS: VPhoneVersion(cloudOS),
            ),
            iOSBase: VPhoneVersion(iOSBase), cloudOS: VPhoneVersion(cloudOS), guestKernel: guest,
        )
    }

    @Test func `without the tree the plan of the last run says it`() throws {
        try withTree { folder, tree in
            var recorded = KernelUserlandInterface.iOS27
            recorded.frameSize = 0x830
            let plan = try plan(iOSBase: "27.2", cloudOS: "26.4", guest: recorded)
            try PropertyListEncoder().encode(plan).write(to: folder.appendingPathComponent(VPhoneVirtualMachinePatchPlan.fileName))
            for restoreDir in [nil, tree] {
                let pipeline = pipeline(folder)
                try pipeline.resolveGuestKernel(restoreDir: restoreDir, device: .iPhone17_3)
                #expect(pipeline.guestKernel == recorded)
            }
        }
    }

    @Test func `with neither the way to it is named`() throws {
        try withTree { folder, tree in
            let pipeline = pipeline(folder)
            try pipeline.resolveGuestKernel(restoreDir: tree, device: .iPhone17_3)
            #expect(pipeline.guestKernel == nil)
            let error = #expect(throws: PatcherError.self) { _ = try pipeline.requiredGuestKernel() }
            #expect("\(try #require(error))".contains("fw prepare"))
        }
    }

    /// Up to 3.4.5 the version of the guest chose these patches, and the plan recorded
    /// the choice only.
    @Test(arguments: [
        (["kernel-boot-iouc_sandbox_gate", "kernel-boot-iomfb_swapend"], "27.2", KernelUserlandInterface.iOS27),
        (["kernel-boot-iouc_sandbox_gate"], "27.2", .iOS27),
        ([FirmwarePatchSetCatalog.paravirtUserClientsPatch], "26.6.2", .beforeIOS27),
    ] as [([String], String, KernelUserlandInterface)])
    func `an older plan shows it in the patches it chose`(
        chosen: [String], iOSBase: String, expected: KernelUserlandInterface,
    ) throws {
        let read = try older(chosen: chosen, iOSBase: iOSBase)
        #expect(read.guestKernel == expected)
        // Before iOS 27 no userland is ARM64E_X1, and the version said so.
        #expect(read.notApplicablePatches.contains("kernel-boot-arm64e_x1") == (iOSBase == "26.6.2"))
    }

    @Test func `an older plan of a plain arm64 guest`() throws {
        let read = try older(chosen: [FirmwareKernelCustomFirmwarePatchSet.tvTPROPagers], iOSBase: "26.6.1")
        #expect(read.guestKernel?.isPlainARM64 == true)
        #expect(read.guestKernel?.frameSize == KernelUserlandInterface.beforeIOS27.frameSize)
    }

    /// `minimal` chose none of these patches, and an owner may have switched them off.
    @Test(arguments: [("26.6.2", .beforeIOS27), ("27.2", .iOS27), (nil, nil)] as [(String?, KernelUserlandInterface?)])
    func `an older plan without such a patch is read by its version`(iOSBase: String?, expected: KernelUserlandInterface?) throws {
        #expect(try older(chosen: ["kernel-boot-bsd_init_rootvp"], iOSBase: iOSBase).guestKernel == expected)
    }

    /// The whole selection of an iOS 26 guest less the one patch that says so.
    @Test func `an owner who switched the user client patch off can update the kernel`() throws {
        let chosen = try plan(iOSBase: "26.6.2", cloudOS: "26.4", guest: nil).enabledPatches
            .filter { !["kernel-boot-iouc_sandbox_gate", "kernel-boot-di2", "kernel-boot-iomfb_swapend",
                        FirmwarePatchSetCatalog.paravirtUserClientsPatch, FirmwareKernelCustomFirmwarePatchSet.tvTPROPagers].contains($0) }
        try withTree { folder, _ in
            try PropertyListEncoder().encode(older(chosen: chosen, iOSBase: "26.6.2"))
                .write(to: folder.appendingPathComponent(VPhoneVirtualMachinePatchPlan.fileName))
            let pipeline = pipeline(folder)
            try pipeline.resolveGuestKernel(restoreDir: nil, device: .iPhone17_3)
            #expect(try pipeline.requiredGuestKernel() == .beforeIOS27)
        }
    }

    private func older(chosen: [String], iOSBase: String?) throws -> VPhoneVirtualMachinePatchPlan {
        var plan = try plan(iOSBase: iOSBase ?? "26.4", cloudOS: "26.4", guest: nil)
        plan.enabledPatches = chosen
        plan.iOSBaseVersion = iOSBase
        return try PropertyListDecoder().decode(VPhoneVirtualMachinePatchPlan.self, from: PropertyListEncoder().encode(plan))
    }
}
