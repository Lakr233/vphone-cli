// FirmwareRestoreImagePatchSet.swift — Manifest for the customised restore image.
//
// The patchless way to a guest: instead of patching the boot chain and kernel to
// accept a modified system, the restore installs one whose digests the boot chain
// already accepts. `fw patch` merges the AppOS and SystemOS cryptexes into the OS
// image, adds what the guest needs to run (GPU driver, activation, vphoned), seals
// the result again, and rehashes every component in the BuildManifest. The boot
// chain, kernel and TXM stay stock, and nothing writes the System volume after the
// restore, because that would break the seal.
//
// Only the `minimal` preset and its watch form, `watchos`, name this set,
// and both allow all of it but the launchd_cache_loader gate. Every patch in
// it but the three experiments is boot-essential for them, and naming it
// nowhere else keeps `standard` from counting them as dropped. A watchOS image
// has no cryptexes: for a watch the merge only reseals the image with the
// guest payload.

import Foundation
import VPhoneCoreKit
import VPhonePatchKit

public enum FirmwareRestoreImagePatchSet {
    public static let identifier = "com.vphone.patchset.restore.image"

    /// The merge and reseal of the OS image. Every other filesystem patch writes
    /// into the merged image, so they run only with it.
    public static let cryptexMerge = "filesystem-boot-cryptex_merge"
    public static let gpuDriver = "filesystem-boot-gpu_driver"
    /// Applies to an iOS 18 guest only; the patcher skips it on any other.
    public static let surfaceCompression = "filesystem-boot-ios18_surface_compression"
    public static let mobileActivation = "filesystem-boot-mobileactivationd_should_hactivate"
    public static let vphoned = "filesystem-boot-vphoned"
    /// No longer needed by `minimal` or `watchos`: the vphoned step re-signs the
    /// edited launchd.plist and the trust cache takes its cdhashes.
    public static let launchdCacheLoader = "filesystem-exp-launchd_cache_loader_unsecure_cache_gate"
    public static let virtualBluetooth = "filesystem-exp-btvc_le_connection"
    public static let watchAudio = "filesystem-exp-watch_audio"
    /// `dyld-boot-iomfb_swapend` for a guest whose shared cache is sealed with
    /// the image: no install writes it after the restore.
    public static let frameSize = "filesystem-boot-iomfb_swapend"
    public static let debugserver = "filesystem-exp-debugserver"
    public static let launchdJetsam = "filesystem-exp-launchd_jetsam_panic_guard"
    /// Restores the guest as trusted darwinOS (`Ap,OSEnvironment` 6) and adds
    /// cryptexctl, so cryptexes can be installed while it runs. Changes the
    /// restore's ticket, so it reaches a guest only through a restore.
    public static let trustedDarwinOS = "filesystem-exp-trusted_darwinos"
    /// The `Ap,OSEnvironment` value of trusted darwinOS, which every cloudOS
    /// research identity carries; `/osenvironments/trusted-darwinos` in the
    /// device tree is its overlay.
    public static let trustedDarwinOSEnvironment = 6
    /// SystemVersion.plist says ReleaseType Internal, so libmis lets a free
    /// personal team's app run without the online authorization an
    /// offline-activated guest cannot get (CustomFirmwareInternalReleaseType).
    /// On in `minimal` for iPhone and iPad guests; a watch is left alone.
    public static let internalReleaseType = "filesystem-exp-internal_release_type"
    public static let digestRehash = "manifest-boot-digest_rehash"

    /// Patches a machine asks for by name (`--allow`, or a preset that lists them);
    /// `minimal` and `watchos` leave them off, so the plain presets stay a lifelike
    /// stock guest.
    public static let optInPatches: Set = [debugserver, launchdJetsam, trustedDarwinOS]
    /// What `minimal` and `watchos` select from this set: everything but the
    /// opt-in patches.
    public static var presetPatches: Set<String> {
        Set(manifest.patches.map(\.identifier)).subtracting(optInPatches)
    }

    /// Why a restore image cannot run on this host for `device`, or nil when it can.
    ///
    /// A resealed restore image skips `cfw install`, so an `arm64e.x1` userland
    /// (`iPhone19,*`) keeps its native `FEAT_PAuth_LR` / `FEAT_CPA` / `FEAT_CSSC`
    /// instructions and needs both native-X1 host silicon (Apple M6 or later) and
    /// `kernel-boot-arm64e_x1` so the research-board kernel (`cpu_subtype == 2`)
    /// admits subtype-12 binaries.
    public static func hostRefusal(
        plan: VPhonePatchPlan,
        device: VPhoneGuestDevice,
        hostSupportsNativeX1: Bool = CustomFirmwareArm64eX1.hostSupportsNativeExecution(),
    ) -> String? {
        guard plan.isEnabled(cryptexMerge), device.hasArm64eX1Userland else { return nil }
        if !hostSupportsNativeX1 {
            return "The \(plan.presetIdentifier) preset restores a resealed system without userspace X1 lowering, "
                + "and \(device.productName) (\(device.productType)) ships an arm64e.x1 userland that requires native "
                + "FEAT_PAuth_LR and FEAT_CPA silicon (Apple M6 or later). Use the standard preset on this Mac."
        }
        if !plan.isEnabled("kernel-boot-arm64e_x1") {
            return "The \(plan.presetIdentifier) preset cannot boot \(device.productName) (\(device.productType)) "
                + "with kernel-boot-arm64e_x1 blocked: the research board kernel boots with cpu_subtype 2 and rejects "
                + "arm64e.x1 binaries (EBADARCH) without subtype-12 admission."
        }
        return nil
    }

    /// Why a restore image cannot run on this pairing, or nil when it can.
    ///
    /// The restore image runs on a stock kernel (plus `kernel-boot-arm64e_x1` on
    /// `arm64e.x1` guests), and a userland built for a larger shared region does not
    /// boot on a kernel with the smaller one (2026-11-24, Research
    /// 0_binary_patch_comparison.md, the `minimal` notes). iPhone17,3 27.2's shared
    /// cache spans 0x18FC94000, more than the 6 GiB region of a cloudOS 26 kernel at
    /// any slide. iPad16,1 27.0.1's maps with its slide zeroed, and then launchd
    /// aborts, as on every userland of that generation: its libSystem queries the
    /// lockdown-mode sysctl, which those kernels lack. `standard` patches the kernel
    /// for both. iPhone and iPad only: no other guest was tried.
    static func kernelRefusal(
        plan: VPhonePatchPlan,
        device: VPhoneGuestDevice,
        needs: KernelGuestNeeds,
        iOSBase: VPhoneVersion?,
        cloudOS: VPhoneVersion?,
    ) -> String? {
        guard plan.isEnabled(cryptexMerge), device.family == .iPhone || device.family == .iPad,
              needs.sharedRegionSize == .needed
        else { return nil }
        let system = "\(device.family.osName) \(iOSBase?.description ?? "")".trimmingCharacters(in: .whitespaces)
        let kernel = "cloudOS \(cloudOS?.description ?? "")".trimmingCharacters(in: .whitespaces)
        let reason = "The \(plan.presetIdentifier) preset restores a resealed system without the patches that make an "
            + "older kernel suit a newer system, and \(system) does not boot on the \(kernel) kernel: "
            + "it was built for a kernel with a larger shared cache region, and its launchd needs a "
            + "lockdown-mode sysctl that kernel lacks."
        guard let iOSBase, let own = VPhoneFirmwareCatalog.researchBoardCloudOS(forVersion: iOSBase.description) else {
            return reason + " Use the standard preset, which patches the kernel."
        }
        if device.hasArm64eX1Userland {
            return reason + " Use its own \(own.name): --cloudos-source \(own.url). "
                + "Or use the standard preset, which patches the \(kernel) kernel."
        }
        return reason + " Use its own \(own.name), whose research board kernel needs no patch: "
            + "--cloudos-source \(own.url). Or use the standard preset, which patches the kernel."
    }

    private static func filesystem(_ identifier: String, _ title: String, _ summary: String) -> VPhonePatchDeclaration {
        VPhonePatchDeclaration(
            identifier: identifier,
            title: title,
            summary: summary,
            target: .firmware(.filesystem),
            bootEssential: true,
        )
    }

    public static let manifest = VPhonePatchSetManifest(
        identifier: identifier,
        name: "Restore Image",
        summary: "A pre-customised, resealed system image restored onto a stock boot chain",
        patches: [
            filesystem(
                cryptexMerge,
                "Cryptex merge",
                "Merges the AppOS and SystemOS cryptexes into the OS image and seals it again, so the stock boot chain mounts a system it has digests for.",
            ),
            filesystem(
                gpuDriver,
                "GPU driver",
                "Installs the paravirtual GPU driver from the cloudOS into the merged image.",
            ),
            filesystem(
                surfaceCompression,
                "iOS 18 surface compression",
                "On iOS 18, turns off CoreAnimation's IOSurface and framebuffer compression and its deep framebuffer, which that release's paravirtual IOSurface driver rejects, leaving the screen black.",
            ),
            filesystem(
                mobileActivation,
                "Activation",
                "Lets mobileactivationd activate the guest without Apple's activation servers.",
            ),
            filesystem(
                vphoned,
                "vphoned",
                "Installs the guest daemon and its launch daemon, which the host talks to, and signs the edited launchd.plist so the stock launchd_cache_loader accepts it.",
            ),
            filesystem(
                frameSize,
                "Display frame size",
                "Converts the display frame the system submits to the layout the guest's kernel accepts, by the sizes read from both. The kernel refuses a frame of another size, and the VM window stays black.",
            ),
            VPhonePatchDeclaration(
                identifier: launchdCacheLoader,
                title: "Unsigned launch daemon cache",
                summary: "NOPs launchd_cache_loader's launchd_unsecure_cache= gate, so launchd takes launchd.plist without checking its detached signature against the trust cache. Not needed: the vphoned step signs the edited launchd.plist and the rebuilt trust cache holds its cdhashes.",
                target: .firmware(.filesystem),
            ),
            VPhonePatchDeclaration(
                identifier: virtualBluetooth,
                title: "Virtual Bluetooth",
                summary: "Turns on the feature flag that lets bluetoothd connect over its virtual controller, which a watch and its phone talk over once paired.",
                target: .firmware(.filesystem),
            ),
            VPhonePatchDeclaration(
                identifier: watchAudio,
                title: "Watch speaker",
                summary: "Installs the virtio sound HAL plugin on watchOS.",
                target: .firmware(.filesystem),
            ),
            VPhonePatchDeclaration(
                identifier: debugserver,
                title: "debugserver",
                summary: "Re-signs the guest's debugserver with task_for_pid-allow and no sandbox profile, before the reseal, so it can attach to a process in the guest. Off by default — a lifelike guest ships no debugger, and a stock userland carries debugserver only in the Developer disk image, where this is a no-op. On its own it does not run on minimal's stock kernel and TXM: turn on Userspace debugging, which adds the kernel and TXM patches it needs.",
                target: .firmware(.filesystem),
            ),
            VPhonePatchDeclaration(
                identifier: launchdJetsam,
                title: "launchd jetsam panic guard",
                summary: "Patches launchd, before the reseal, so a daemon without jetsam properties does not panic the guest. Off by default. With developer mode on, MobileStorageMounter mounts the Developer disk image, and launchd's guard against its daemons kills init (\"jetsam property category (Daemon) is not initialized\"). The cause is the jetsam product type the VM's syscfg cannot supply, which devicetree-exp-syscfg_placeholders restores without touching launchd. The same change cfw install makes with system-launchd-boot-jetsam_panic_guard_bypass.",
                target: .firmware(.filesystem),
            ),
            VPhonePatchDeclaration(
                identifier: trustedDarwinOS,
                title: "Trusted darwinOS environment",
                summary: "Restores the guest in the trusted darwinOS environment (Ap,OSEnvironment 6, as cloudOS runs) and installs cloudOS's cryptexctl, so cryptexes can be personalized and installed while the guest runs instead of restoring again. Off by default, and an iPhone or iPad guest only. The environment comes from the restore's ticket, so changing this box needs a new restore. In it AMFI enforces Restricted Execution Mode, so the rebuilt trust cache allows every binary in both phases. Developer Mode does not work there: TXM runs only platform code in trusted darwinOS, so apps built with Xcode do not launch. Leave it off for app development.",
                target: .firmware(.filesystem),
            ),
            VPhonePatchDeclaration(
                identifier: internalReleaseType,
                title: "Offline app authorization",
                summary: "Sets ReleaseType Internal in SystemVersion.plist, before the reseal, so libmis on a virtual device skips the online authorization of a free personal team's app. A guest activated without Apple's servers has no activation record to sign that request with, so without this such an app never launches and Verify App fails. On in minimal for iPhone and iPad guests. Adds /usr/share/misc/os_variant_override, which keeps os_variant's internal content, diagnostics, UI and security checks off, as on a customer build; code that reads ReleaseType itself still sees Internal.",
                target: .firmware(.filesystem),
            ),
            VPhonePatchDeclaration(
                identifier: digestRehash,
                title: "Manifest digests",
                summary: "Rewrites the BuildManifest digests to match the merged image, its trust cache and seal.",
                target: .firmware(.manifest),
                bootEssential: true,
            ),
        ],
        provides: ["vphone.restore.image"],
    )
}
