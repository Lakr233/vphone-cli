// FirmwarePipelineRecordedKernelTests.swift — When the kernelcache of the last `fw patch` may stand in.
//
// The plans are what 3.4.4 and 3.4.5 recorded for their `standard` preset, with names
// that were merged or withdrawn since.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit
import VPhonePatchKit

private struct PlainFileLoader: FirmwarePipeline.FirmwareLoader {
    func load(from url: URL) throws -> Data { try Data(contentsOf: url) }
    func save(_ data: Data, to url: URL) throws { try data.write(to: url) }
}

@Suite("The recorded kernelcache")
struct FirmwarePipelineRecordedKernelTests {
    private static func names(_ prefix: String, _ names: String) -> Set<String> {
        Set(names.split(whereSeparator: \.isWhitespace).map { prefix + $0 })
    }

    private static let everyGuest = names("kernel-boot-", """
    amfi_execve amfi_trustcache apfs_graft apfs_mount_upgrade_checks apfs_root_snapshot apfs_seal_broken apfs_vfsop_mount
    bsd_init_auth bsd_init_rootvp cred_label_update_execve dounmount dyld_policy handle_fsioc_graft handle_get_dev_by_role
    hook_cred_label io_secure_bsd_root iouc_macf_gate kcall10 launch_constraints load_dylinker mac_mount port_to_map
    post_validation post_validation_unsigned proc_security_policy sandbox_ext sandbox_mount_check_mount
    sandbox_mount_check_remount shared_region_map spawn_validate_persona syscallmask task_conversion_eval
    thid_should_crash vm_fault_enter_prepare vm_map_protect vresearch101_kext_mix
    """).union(names("kernel-cfw-", """
    aks_unlock_bag debugger display_promotion nvram_verify_permission paravirt_gles_renderer proc_pidinfo
    sandbox_file_check_mmap sandbox_mount_check_umount sandbox_vnode_check_rename task_for_pid virtio_balloon
    """)).union(["dyld-boot-iomfb_swapend"])

    private static let iOS27 = everyGuest.union(names("kernel-boot-", """
    container_manager_upcall_force_success cssc_emulation di2 exec_security_policy_kill fpfs_scoped_open iomfb_swapend
    iouc_sandbox_gate shared_region_size x1_exception_port
    """)).union(["kernel-cfw-virtio_ane_chunking"])

    private static let iOS26 = everyGuest.union([FirmwarePatchSetCatalog.paravirtUserClientsPatch])

    /// What 3.4.5 could not place on cloudOS 27.2, most of it because that kernel has it.
    private static let unplacedOn272 = names("kernel-boot-", """
    amfi_execve container_manager_upcall_force_success di2 fpfs_scoped_open iomfb_swapend post_validation_unsigned
    """).union(["kernel-cfw-aks_unlock_bag", "kernel-cfw-display_promotion"])

    private static let bundledSets = names("com.vphone.patchset.", """
    bootchain kernel.base kernel.cfw kernel.hypervisor kernel.frida research.board devicetree guest.system guest.display
    guest.identity
    """)

    private static func plan(
        _ enabled: Set<String>, iOS: String, cloudOS: String, patchSets: Set<String> = bundledSets,
    ) throws -> VPhoneVirtualMachinePatchPlan {
        let recorded: [String: Any] = [
            "Preset": "standard", "PatchSets": patchSets.sorted(), "EnabledPatches": enabled.sorted(),
            "UnplacedPatches": cloudOS == "27.2" ? unplacedOn272.sorted() : [],
            "NotApplicablePatches": iOS.hasPrefix("27") ? ["kernel-boot-arm64e_x1"] : [],
            "IOSBaseVersion": iOS, "CloudOSVersion": cloudOS,
        ]
        return try PropertyListDecoder().decode(
            VPhoneVirtualMachinePatchPlan.self,
            from: PropertyListSerialization.data(fromPropertyList: recorded, format: .xml, options: 0),
        )
    }

    private static func pipeline(blocked: Set<String> = []) -> FirmwarePipeline {
        FirmwarePipeline(
            vmDirectory: URL(fileURLWithPath: "/var/empty"), variant: .jb, verbose: false,
            preset: FirmwarePatchSetCatalog.standardPreset, blockedPatches: blocked,
        )
    }

    /// It has names this release dropped, and lacks new ones of the guest half.
    /// cloudOS 27.2 implements Task3 natively (0 bytes written), so an authentic 3.4.4
    /// recorded plan without Task3 still preserves the `cfw update-kernel` fallback.
    @Test(arguments: [(iOS27, "27.3.1", "27.2"), (iOS26.union([FirmwarePatchSetCatalog.paravirtTask3Patch]), "26.6.2", "26.4")])
    func `a plan of 3.4.4 with the same selection is no change`(enabled: Set<String>, iOS: String, cloudOS: String) throws {
        let plan = try Self.plan(enabled, iOS: iOS, cloudOS: cloudOS)
        let pipeline = Self.pipeline()
        #expect(try pipeline.kernelPatchesSwitched(since: plan) == [])
        #expect(pipeline.resolvedPlan?.enabled != plan.selectedPatches)
    }

    @Test(arguments: [(iOS26, "26.6.2", "26.5"), (iOS26, "26.6.2", "26.6"), (iOS26, "26.7", "26.7")])
    func `a pre-Task3-widening plan on cloudOS 26.5+ reports Task3 switched on`(enabled: Set<String>, iOS: String, cloudOS: String) throws {
        let oldPlan = try Self.plan(enabled, iOS: iOS, cloudOS: cloudOS)
        #expect(try Self.pipeline().kernelPatchesSwitched(since: oldPlan) == [FirmwarePatchSetCatalog.paravirtTask3Patch])
        let updatedPlan = try Self.plan(enabled.union([FirmwarePatchSetCatalog.paravirtTask3Patch]), iOS: iOS, cloudOS: cloudOS)
        #expect(try Self.pipeline().kernelPatchesSwitched(since: updatedPlan) == [])
    }

    @Test func `a patch switched off since is a change`() throws {
        let plan = try Self.plan(Self.iOS27, iOS: "27.3.1", cloudOS: "27.2")
        #expect(try Self.pipeline(blocked: ["kernel-cfw-debugger"]).kernelPatchesSwitched(since: plan) == ["kernel-cfw-debugger"])
        // One of a set the preset no longer has.
        let frida = try Self.plan(Self.iOS27.union(["kernel-exp-frida_tpro_off"]), iOS: "27.3.1", cloudOS: "27.2")
        #expect(try Self.pipeline().kernelPatchesSwitched(since: frida) == ["kernel-exp-frida_tpro_off"])
    }

    @Test(arguments: ["kernel-cfw-virtio_balloon", "kernel-boot-iomfb_swapend"])
    func `a patch switched on since is a change`(identifier: String) throws {
        let plan = try Self.plan(Self.iOS27.subtracting([identifier]), iOS: "27.3.1", cloudOS: "27.2")
        #expect(try Self.pipeline().kernelPatchesSwitched(since: plan) == [identifier])
        // And off all along is none.
        #expect(try Self.pipeline(blocked: [identifier]).kernelPatchesSwitched(since: plan) == [])
    }

    /// It may have patched the kernel, and its names are not in the catalogue.
    @Test func `an external set removed since is a change`() throws {
        let plan = try Self.plan(Self.iOS27, iOS: "27.3.1", cloudOS: "27.2", patchSets: Self.bundledSets.union(["org.example.kernel"]))
        #expect(try Self.pipeline().kernelPatchesSwitched(since: plan) == ["org.example.kernel"])
    }

    @Test func `what an older release could not place is named, and blamed on no finder`() throws {
        let plan = try Self.plan(Self.iOS27, iOS: "27.3.1", cloudOS: "27.2")
        let misses = plan.unwrittenKernelPatches
        #expect(Set(misses.map(\.identifier)) == Set(FirmwarePatchSetCatalog.currentExcludedIdentifiers(Self.unplacedOn272.sorted())))
        #expect(misses.contains { $0.identifier == "kernel-boot-di2" })
        #expect(plan.placedPatches.isDisjoint(with: misses.map(\.identifier)))
        let summary = try #require(FirmwarePatchMiss.summary(misses))
        #expect(!summary.contains("finder needs a repair"))
    }

    @Test func `a patch of the guest half does not change the kernelcache`() throws {
        let plan = try Self.plan(Self.iOS27, iOS: "27.3.1", cloudOS: "27.2")
        #expect(try Self.pipeline(blocked: ["dyld-boot-maxslide"]).kernelPatchesSwitched(since: plan) == [])
    }

    // MARK: - The file in the restore tree

    private static let kernel = "kernelcache.research.vresearch101", tree = "iPhone17,3_27.3.1_24C101_Restore"

    /// A machine as `fw prepare` leaves it: a new tree nothing patched.
    private func withPreparedMachine(_ body: (_ root: URL, _ machine: VPhoneConfinedDirectory) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vphone-recorded-kernel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.write("shipped", to: Self.tree, of: root)
        try body(root, VPhoneConfinedDirectory(root: root.path))
    }

    private static func write(_ kernelcache: String, to folder: String, of root: URL) throws {
        let folder = root.appending(path: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(kernelcache.utf8).write(to: folder.appending(path: kernel))
    }

    private static func isPatched(_ kernelcache: String, isMix: Bool = true, in machine: VPhoneConfinedDirectory) -> Bool {
        FirmwarePipeline.hasPatchedKernelcache(Data(kernelcache.utf8), at: kernel, tree: tree, isMix: isMix, in: machine)
    }

    @Test func `without the original aside the kernelcache is not a patched one`() throws {
        try withPreparedMachine { root, machine in
            #expect(!Self.isPatched("shipped", in: machine))
            try Self.write("shipped", to: "FirmwareOriginals/iPhone17,3_27.2_24B5084a_Restore", of: root)
            #expect(!Self.isPatched("patched", in: machine))
            try Self.write("shipped", to: "FirmwareOriginals/\(Self.tree)", of: root)
            #expect(Self.isPatched("patched", in: machine))
        }
    }

    /// A run can end after the original went aside and before the mix took its place.
    @Test func `the shipped kernelcache of a mix machine is not a patched one`() throws {
        try withPreparedMachine { root, machine in
            try Self.write("shipped", to: "FirmwareOriginals/\(Self.tree)", of: root)
            #expect(!Self.isPatched("shipped", in: machine))
            // Without a mix it is what a run with no kernel patch leaves.
            #expect(Self.isPatched("shipped", isMix: false, in: machine))
        }
    }

    /// `fw prepare`, then `fw patch` without network, then `cfw update-kernel` with the
    /// plan of the run before.
    @Test func `a run that could not build the mix leaves nothing that looks patched`() throws {
        try withPreparedMachine { root, machine in
            let plan = try Self.plan(Self.iOS27, iOS: "27.3.1", cloudOS: "27.2")
            let pipeline = FirmwarePipeline(
                vmDirectory: root, variant: .jb, verbose: false, preset: FirmwarePatchSetCatalog.standardPreset, loader: PlainFileLoader(),
            )
            let component = FirmwarePipeline.ComponentDescriptor(
                name: "kernelcache", inRestoreDir: true, searchPatterns: [Self.kernel], patcherFactories: [],
                replacement: { throw URLError(.notConnectedToInternet) },
            )
            let tree = root.appending(path: Self.tree)
            #expect(throws: URLError.self) {
                try pipeline.patchComponents(
                    [component], restoreDir: tree, plan: pipeline.resolvePlan(iOSBase: VPhoneVersion("27.3.1"), cloudOS: VPhoneVersion("27.2")),
                )
            }
            #expect(try pipeline.kernelPatchesSwitched(since: plan) == [])
            #expect(try Data(contentsOf: tree.appending(path: Self.kernel)) == Data("shipped".utf8))
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: "FirmwareOriginals/\(Self.tree)/\(Self.kernel)").path))
            #expect(!Self.isPatched("shipped", in: machine))
        }
    }
}
