// FirmwarePipelineRecordedKernelTests.swift — When the kernelcache of the last `fw patch` may stand in.
//
// The plans are what 3.4.4 recorded for its `standard` preset, with names that were
// merged or withdrawn since.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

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

    private static func plan(_ enabled: Set<String>, iOS: String, cloudOS: String) throws -> VPhoneVirtualMachinePatchPlan {
        let recorded: [String: Any] = [
            "Preset": "standard", "EnabledPatches": enabled.sorted(), "UnplacedPatches": [String](),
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
    @Test(arguments: [(iOS27, "27.3.1", "27.2"), (iOS26, "26.7", "26.7"), (iOS26.union([FirmwarePatchSetCatalog.paravirtTask3Patch]), "26.6.2", "26.4")])
    func `a plan of 3.4.4 with the same selection is no change`(enabled: Set<String>, iOS: String, cloudOS: String) throws {
        let plan = try Self.plan(enabled, iOS: iOS, cloudOS: cloudOS)
        let pipeline = Self.pipeline()
        #expect(try pipeline.kernelPatchesSwitched(since: plan) == [])
        #expect(pipeline.resolvedPlan?.enabled != plan.selectedPatches)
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

    @Test func `a patch of the guest half does not change the kernelcache`() throws {
        let plan = try Self.plan(Self.iOS27, iOS: "27.3.1", cloudOS: "27.2")
        #expect(try Self.pipeline(blocked: ["dyld-boot-maxslide"]).kernelPatchesSwitched(since: plan) == [])
    }
}
