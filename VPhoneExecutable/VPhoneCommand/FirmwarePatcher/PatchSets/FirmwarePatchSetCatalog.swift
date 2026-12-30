// FirmwarePatchSetCatalog.swift — The patch sets built into the bundle.
//
// These are the sets a preset can name as `Bundled`. They are compiled in rather
// than loaded, so `cfw install` running as root never has to open a file to learn
// what the bundle's own patches are — an external `.vphonepatchset` is the only
// thing that has to be imported and pinned first.

import Foundation
import VPhonePatchKit

public enum FirmwarePatchSetCatalog {
    /// Every bundled set, in the order the pipeline would run them.
    public static let bundled: [VPhonePatchSetManifest] = [
        FirmwareBootChainPatchSet.manifest,
        FirmwareKernelBasePatchSet.manifest,
        FirmwareKernelCustomFirmwarePatchSet.manifest,
        FirmwareKernelHypervisorPatchSet.manifest,
        FirmwareKernelFridaPatchSet.manifest,
        FirmwareKernelKRWPatchSet.manifest,
        FirmwareResearchBoardPatchSet.manifest,
        FirmwareDeviceTreePatchSet.manifest,
        FirmwareGuestSystemPatchSet.manifest,
        FirmwareGuestDisplayPatchSet.manifest,
        FirmwareGuestIdentityPatchSet.manifest,
        FirmwareRestoreImagePatchSet.manifest,
    ]

    /// Every bundled set but the restore image, as a preset references them.
    ///
    /// Every custom-firmware preset names all of them. A preset picks patches with
    /// its selection, not by leaving a set out, so the editor always sees the whole
    /// catalogue and can turn any patch on or off.
    ///
    /// The restore image is the exception, in both directions: it customises the
    /// system before the restore, which the custom-firmware sets do after it, and
    /// only ``minimalPreset`` names it. See ``FirmwareRestoreImagePatchSet``.
    public static let bundledReferences: [VPhonePatchSetReference] =
        bundled.filter { $0.identifier != FirmwareRestoreImagePatchSet.identifier }
            .map { .bundled($0.identifier) }

    public static func manifest(identifier: String) -> VPhonePatchSetManifest? {
        bundled.first { $0.identifier == identifier }
    }

    /// Every declared patch across every bundled set.
    public static var allDeclarations: [VPhonePatchDeclaration] {
        bundled.flatMap(\.patches)
    }

    // MARK: - Built-in Presets

    /// Patches that are declared but off unless someone asks for them.
    ///
    /// The Frida relaxations widen what any process in the guest may do and
    /// nothing needs them to boot, so `standard` leaves them off. They stay in the
    /// catalogue, version-gated like everything else, and a VM can check them on.
    ///
    /// The hypervisor concealment pair is off for a harder reason: it stops a
    /// freshly restored 26.4 guest booting at all. See
    /// ``hypervisorConcealmentPatches``. The rest of the former EXP variant is
    /// off with it, bar the camera: see ``experimentalIdentityPatches``.
    ///
    /// `dyld-exp-mis_trust_auth` is off because a userspace hook now does its
    /// job: see ``misTrustAuthPatch``.
    /// `kernel-cfw-paravirt_user_clients` and `kernel-cfw-display_promotion`
    /// are not in this list: `standard` turns them on. See
    /// ``paravirtUserClientsPatch`` and ``proMotionPatch``.
    public static let manualOnlyPatches: Set<String> =
        Set(FirmwareKernelFridaPatchSet.manifest.patches.map(\.identifier))
            .union(hypervisorConcealmentPatches)
            .union(experimentalIdentityPatches)
            .union([FirmwareGuestSystemPatchSet.homeViewEnvironmentService, FirmwareGuestSystemPatchSet.ios17Desktop, FirmwareGuestSystemPatchSet.ios16MachPorts, FirmwareGuestSystemPatchSet.ios16KeybaglessUI, FirmwareGuestSystemPatchSet.ios16Touchscreen, FirmwareGuestSystemPatchSet.ios16EphemeralStorage, FirmwareGuestSystemPatchSet.ios16Framebuffer, FirmwareGuestSystemPatchSet.ios16Surface, FirmwareGuestSystemPatchSet.ios16Desktop, FirmwareGuestSystemPatchSet.ios16Keybag, FirmwareGuestSystemPatchSet.ios16Migration, FirmwareGuestSystemPatchSet.ios16PortsLookup])
            .union([FirmwareGuestSystemPatchSet.homeViewProfileLookup, FirmwareGuestSystemPatchSet.homeViewDisplayLookups, FirmwareGuestDisplayPatchSet.homeViewSwapEnd, FirmwareGuestSystemPatchSet.homeViewCampoDisplay, FirmwareGuestSystemPatchSet.homeViewNetwork, FirmwareGuestSystemPatchSet.homeViewWidgetFallback, FirmwareGuestSystemPatchSet.homeViewHomeGesture, FirmwareGuestSystemPatchSet.homeViewSetupBypass, FirmwareGuestSystemPatchSet.otaUserland, FirmwareGuestSystemPatchSet.homePodTopCap, FirmwareGuestSystemPatchSet.homePodSetupBypass, FirmwareGuestSystemPatchSet.homePodAirPlayVM, FirmwareGuestSystemPatchSet.homePodAudioProduct, FirmwareGuestSystemPatchSet.homePodWelcome, FirmwareGuestSystemPatchSet.homePodSiriSpeech, FirmwareGuestSystemPatchSet.homePodOTAUserland, FirmwareGuestSystemPatchSet.homePodSoundGlow, FirmwareGuestSystemPatchSet.homePodCryptexStaging, FirmwareGuestSystemPatchSet.homePodCryptexClass, FirmwareGuestSystemPatchSet.homePodAdHocInstall])
            .union([FirmwareGuestSystemPatchSet.visionOSNonfatalServices])
            .union([FirmwareGuestSystemPatchSet.visionOSVirtualProduct, FirmwareGuestSystemPatchSet.visionOSLegacyUXM])
            .union([FirmwareGuestSystemPatchSet.visionOSUXMIPC, FirmwareGuestSystemPatchSet.visionOSSkipBuddy, FirmwareGuestSystemPatchSet.visionOSEnvironments, FirmwareGuestSystemPatchSet.visionOSFramePacing, FirmwareGuestSystemPatchSet.visionOSMigrationProgress, FirmwareGuestSystemPatchSet.bluetoothHCITransport])
            .union(FirmwareGuestSystemPatchSet.visionOSDisplayIPCPatches)
            .union([FirmwareKernelCustomFirmwarePatchSet.tvTPROPagers, misTrustAuthPatch, FirmwareGuestSystemPatchSet.settingsRootRows, FirmwareGuestSystemPatchSet.settingsSoftwareUpdate, FirmwareGuestSystemPatchSet.tvTPRO, FirmwareGuestSystemPatchSet.tvOTAUserland, FirmwareGuestSystemPatchSet.tvSetupDisplayLookup, FirmwareGuestSystemPatchSet.tvSetupFocus, FirmwareGuestSystemPatchSet.tvLocalActivation, FirmwareGuestSystemPatchSet.tvLegacySetup])
            // Legacy TXM force-admit, off by default; standard uses native
            // classification (txm-cfw-executable_remap). Selected per VM when the
            // guest injects CS_ADHOC code (ellekit/roothide). See TXMDevPatcher.
            .union([TXMDevPatcher.precheckAdmissionID])
            // Manual only, so standard, which patches launchd's jetsam guard
            // instead, keeps the tree it has always had. minimal lists both, and
            // experimental takes every manual patch.
            .union([DeviceTreePatcher.syscfgPlaceholdersPatch, FirmwareDeviceTreePatchSet.boardTargetType])
            // Only minimal and watchos are tested with LLB keeping NVRAM; every
            // other preset, experimental included, keeps the scrub it has always
            // booted with.
            .union(["llb-exp-nvram_scrub_bypass"])
            // libvmapplekrw is strictly opt-in across every shipped preset.
            .union([FirmwareKernelKRWPatchSet.kernelKext, FirmwareKernelKRWPatchSet.guestTools])

    /// ProMotion: the 120 Hz timing for the paravirtual display.
    ///
    /// On in `standard`. The choice also sets the host's display mode
    /// (`VPhoneDisplayRefreshRate`), which the guest takes its rate from where the
    /// patch finds no place, as on cloudOS 27.2. The guest renders at the rate the
    /// timing element advertises, and the host scans out every frame it presents. A guest
    /// rendering twice as often costs up to twice the host CPU and GPU while it
    /// animates, and nothing while it is static. Blocking it per VM keeps 60 Hz.
    ///
    /// Introduced opt-in as `kernel-exp-display_refresh_120hz`, which shipped from
    /// 2.4.2; renamed `kernel-cfw-display_promotion` when `standard` turned it on,
    /// as the naming rule requires. ``renamedPatches`` maps a VM's record of the
    /// old name. See
    /// `Research/Guest/display_refresh_rate.md`.
    public static let proMotionPatch = "kernel-cfw-display_promotion"

    /// Paravirtual GPU Task3: keep the guest's features and supply each owning
    /// executable's cdhash so the host retains separate shader caches across
    /// boots. On in `standard`; tvOS presets leave it off. Introduced as
    /// `kernel-exp-paravirt_gpu_task3` in development bundles; existing VM
    /// records migrate through ``renamedPatches``. See
    /// `Research/Guest/gpu_acceleration.md`.
    public static let paravirtTask3Patch = "kernel-cfw-paravirt_gpu_task3"

    /// OpenGL ES: the paravirtual GPU's personality names AppleMetalGLRenderer
    /// as AGX's does, so `EAGLContext` gets a renderer. On in `standard`. See
    /// `Research/Guest/gpu_acceleration.md`.
    public static let paravirtGLESPatch = "kernel-cfw-paravirt_gles_renderer"

    /// VirtIO memory balloon: fixes `AppleVirtIOBalloonMemory`'s 4 KiB PFN /
    /// 16 KiB hardware-page ratio (`0x4000 / PAGE_SIZE == 1` instead of `4` on
    /// arm64e) across inflate and deflate, and allocates unzeroed single-page
    /// balloon descriptors so boot-time ceiling reservations stay unfaulted in
    /// host Stage-2 memory until deflated. On in `standard`. See
    /// `Research/Host/virtio_memory_balloon.md`.
    public static let virtioBalloonPatch = "kernel-cfw-virtio_balloon"

    /// Identifiers an installed bundle declared that a later one renamed, old to new.
    ///
    /// A VM's `PatchSelection.plist` and `PatchReceipt.plist` outlive the bundle
    /// that wrote them, and `fw patch` throws `unknownPatch` for an identifier
    /// nothing declares. Include development bundles used on real VMs as well
    /// as releases: their records need the same migration.
    public static let renamedPatches: [String: String] = [
        "kernel-exp-display_refresh_120hz": proMotionPatch,
        "kernel-exp-paravirt_gpu_task3": paravirtTask3Patch,
        "preboot-exp-devicetree_foldable_product_id": FirmwareGuestSystemPatchSet.prebootFoldableProductId,
        // Boot-essential until the vphoned step signed launchd.plist itself.
        "filesystem-boot-launchd_cache_loader_unsecure_cache_gate": FirmwareRestoreImagePatchSet.launchdCacheLoader,
    ]

    /// Patches that wrote what another one writes, old to the one that does it.
    ///
    /// A list of patches to turn on reads the old name as the new one. A list of
    /// patches to leave off drops it: leaving off one of two that wrote the same
    /// instruction never had an effect, and must not start to turn off the other.
    public static let mergedPatches: [String: String] = [
        "kernel-boot-amfi_execve": "kernel-boot-cred_label_update_execve",
        "kernel-boot-bsd_init_auth": "kernel-boot-bsd_init_rootvp",
        "kernel-boot-post_validation_unsigned": "kernel-boot-post_validation",
    ]

    /// Patches that are gone without a successor, since what they wrote was wrong.
    public static let withdrawnPatches: Set<String> = [
        // It removed `vnode_rele(coveredvp)`, so each unmount left a use count on
        // the vnode below.
        "kernel-boot-dounmount",
        // Its branch was in another function. At its place it takes the syscall masks
        // from a process and leaves them in the sandbox profile. Sandbox compares the
        // two after each exec and panics when they differ.
        "kernel-boot-syscallmask",
    ]

    /// The identifiers this bundle declares for ones a VM recorded as turned on
    /// or written, in order, each once.
    public static func currentIdentifiers(_ identifiers: [String]) -> [String] {
        var seen = Set<String>()
        return identifiers
            .filter { !withdrawnPatches.contains($0) }
            .map { renamedPatches[$0] ?? mergedPatches[$0] ?? $0 }
            .filter { seen.insert($0).inserted }
    }

    /// As ``currentIdentifiers(_:)``, for identifiers recorded as left off, not
    /// needed or missed: a merged patch says nothing about the one that remains.
    public static func currentExcludedIdentifiers(_ identifiers: [String]) -> [String] {
        currentIdentifiers(identifiers.filter { mergedPatches[$0] == nil })
    }

    /// `preset` with the identifiers this bundle declares. A preset file a user
    /// keeps can name a patch that was renamed, merged or withdrawn since.
    public static func current(_ preset: VPhonePatchPreset) -> VPhonePatchPreset {
        var preset = preset
        switch preset.selection {
        case .all: break
        case let .allow(identifiers): preset.selection = .allow(Set(currentIdentifiers(identifiers.sorted())))
        case let .block(identifiers): preset.selection = .block(Set(currentExcludedIdentifiers(identifiers.sorted())))
        @unknown default: break
        }
        return preset
    }

    /// A narrow IOUserClient sandbox allowlist for the paravirtual devices, on a
    /// base older than 27.
    ///
    /// A 26.x sandbox knows nothing of the research board's paravirtual devices,
    /// so only an app's container profile lets a process open them. A daemon or a
    /// command-line tool gets no Metal device, WebKit no hardware video decoder,
    /// and Core ML no Neural Engine. The edit allows only the four paravirt device
    /// classes, by name, and leaves every other denial in place.
    ///
    /// On in `standard`. `cameracaptured` prewarms its capture shaders on the GPU at
    /// every boot; refused the device, it crashes inside the paravirtual Metal
    /// driver and crash-loops, and the first process to touch AVCapture blocks on a
    /// synchronous XPC to it — SpringBoard's main thread when a guest app starts
    /// recording. What it widens is four class-name prefixes of devices apps already
    /// open, to processes outside an app sandbox, on a research VM.
    ///
    /// Introduced opt-in as `kernel-exp-paravirt_user_clients`; renamed `cfw` when
    /// `standard` turned it on, as the naming rule requires.
    /// On 27 the broad `kernel-boot-iouc_sandbox_gate` is boot-essential instead. See
    /// `Research/Guest/gpu_acceleration.md`.
    public static let paravirtUserClientsPatch = "kernel-cfw-paravirt_user_clients"

    /// The shared-cache short-circuit of `libmis`'s `checkTrustAndAuthorization`.
    ///
    /// Off in `standard` because `libmisfix.dylib` reaches the same outcome from
    /// userspace without editing the cache. The hook passes
    /// `RespectUppTrustAndAuthorization = false` in the options dictionary, and
    /// libmis only calls `checkTrustAndAuthorization` when that flag is set, so
    /// `0xE8008026` — "missing trust and/or authorization", which a hacktivated
    /// guest with no activation record can never satisfy — is never produced.
    /// The spawn hooks insert it into `installd`, `misagent` and `SpringBoard`.
    ///
    /// Leaving the patch on costs more than it buys. On iOS 27 it stops the guest
    /// booting: TXM rejects the re-attested page, dyld cannot map
    /// `libSystem.B.dylib`, and `initproc failed to start` (issue #532). On 24A435
    /// it cannot even be applied — `checkTrustAndAuthorization` there carries
    /// neither the seeding prologue the patcher matches nor the patcher's own
    /// output, so `cfw install` fails outright before it writes anything.
    ///
    /// Why it stays declared rather than being deleted: on a 26.x guest whose
    /// environment predates SpringBoard getting the hook, an installed app is
    /// refused at launch, and this box is an alternative to updating the
    /// environment. On 27 it is not offered.
    public static let misTrustAuthPatch = "dyld-exp-mis_trust_auth"

    /// The former EXP patches that make the guest claim to be an iPhone17,3.
    ///
    /// `standard` is the JB baseline plus the camera. The camera needs the device
    /// tree's `/product/camera`, ISP and SMC nodes and `dyld-cfw-camera`, which stay on;
    /// it does not need the identity rewrites. They shipped on with the hypervisor
    /// concealment when EXP joined the JB flow, and guests from that build lost
    /// location (issue #438), so they go back to opt-in with it. `extended` or a
    /// per-VM checkmark turns them back on.
    public static let experimentalIdentityPatches: Set<String> = [
        "devicetree-exp-target_sub_type",
        "devicetree-exp-compatible_secondary",
        "devicetree-exp-product_fdr_product_type",
        "devicetree-exp-product_sub_product_type",
        "devicetree-exp-product_unique_model",
        "devicetree-exp-product_gestalt_variants_rename",
        "devicetree-exp-arm_io_device_type",
        "devicetree-exp-arm_io_soc_generation",
        FirmwareGuestIdentityPatchSet.prebootDeviceTreeIdentity,
    ]

    /// The `hv_vmm_present` concealment, which is one patch in everything but name
    /// and has to be selected as a whole.
    ///
    /// Renaming the OID without mangling the shared cache breaks the graphics and
    /// ML paths; mangling the cache without the rename does nothing. watchdogd
    /// caches the sysctl at startup and, when the renamed OID returns ENOENT,
    /// reaches a `brk` that launchd turns into a panic, so its patch goes with the
    /// rename and is pointless without it. All three are off
    /// in `standard` because on a freshly restored 26.4 guest the rename makes
    /// `bluetoothd`'s cached `kern.hv_vmm_present` lookup fail, which sends it down
    /// the `MGIsDeviceOneOfType` path, leaves its transport singleton NULL and
    /// crash-loops it until launchd throttles it; `locationd` then blocks on the
    /// throttled Bluetooth XPC service, the data migrator hangs, and SpringBoard
    /// waits on migration forever — a black screen with no panic. See
    /// `Research/Patches/hv_vmm_present_usermode_xrefs.md`.
    public static let hypervisorConcealmentPatches: Set<String> = [
        "kernel-exp-hv_vmm",
        "dyld-exp-hv_vmm",
        "system-watchdogd-exp-hv_vmm_cache",
    ]

    /// The preset a VM gets when nothing else is named.
    ///
    /// The shipped `standard.plist` must match this; `FirmwarePatchSetTests`
    /// checks that it does. This copy is what a dev build with no staged
    /// `patches_presets` directory falls back to, so `fw patch` works straight out
    /// of an Xcode build.
    public static let standardPreset = VPhonePatchPreset(
        identifier: VPhonePatchPreset.standardIdentifier,
        title: "Standard",
        summary: "The patches every vphone VM needs to boot custom firmware, with a working display and camera.",
        patchSets: bundledReferences,
        selection: .block(manualOnlyPatches),
    )

    /// The general-purpose experimental patches, including the Frida relaxations, the
    /// hypervisor concealment and the iPhone17,3 identity. Each patch's own version
    /// gate still decides whether it lands.
    public static let experimentalPreset = VPhonePatchPreset(
        identifier: "experimental",
        title: "Experimental",
        summary: """
        The experimental patches, including the Frida Stalker relaxations, \
        the iPhone17,3 identity rewrites, and the hv_vmm_present concealment that a \
        freshly restored 26.4 guest does not survive. The HomePod-only top cap is off.
        """,
        patchSets: bundledReferences,
        selection: .block([FirmwareGuestSystemPatchSet.visionOSMigrationProgress, FirmwareGuestSystemPatchSet.visionOSFramePacing, FirmwareGuestSystemPatchSet.bluetoothHCITransport, FirmwareGuestSystemPatchSet.visionOSEnvironments, FirmwareGuestSystemPatchSet.visionOSEnvironmentIPC, FirmwareGuestSystemPatchSet.visionOSSkipBuddy, FirmwareGuestSystemPatchSet.visionOSWakeboardSystemIPC, FirmwareGuestSystemPatchSet.visionOSHMDPresentableIPC, FirmwareGuestSystemPatchSet.visionOSHMDSystemSetterIPC, FirmwareGuestSystemPatchSet.visionOSHMDPropertiesIPC, FirmwareGuestSystemPatchSet.visionOSUXMIPC, FirmwareGuestSystemPatchSet.visionOSVirtualProduct, FirmwareGuestSystemPatchSet.visionOSLegacyUXM, FirmwareGuestSystemPatchSet.visionOSNonfatalServices, FirmwareGuestSystemPatchSet.ios16KeybaglessUI, FirmwareGuestSystemPatchSet.ios16Touchscreen, FirmwareGuestSystemPatchSet.ios16EphemeralStorage, FirmwareGuestSystemPatchSet.ios16Framebuffer, FirmwareGuestSystemPatchSet.ios16Surface, FirmwareGuestSystemPatchSet.ios16Desktop, FirmwareGuestSystemPatchSet.ios16Keybag, FirmwareGuestSystemPatchSet.ios16Migration, FirmwareGuestSystemPatchSet.ios16PortsLookup, FirmwareGuestSystemPatchSet.ios16MachPorts, FirmwareGuestSystemPatchSet.ios17Desktop, FirmwareGuestSystemPatchSet.homeViewEnvironmentService, FirmwareGuestSystemPatchSet.homeViewProfileLookup, FirmwareGuestSystemPatchSet.homeViewDisplayLookups, FirmwareGuestDisplayPatchSet.homeViewSwapEnd, FirmwareGuestSystemPatchSet.homeViewCampoDisplay, FirmwareGuestSystemPatchSet.homeViewNetwork, FirmwareGuestSystemPatchSet.homeViewWidgetFallback, FirmwareGuestSystemPatchSet.homeViewHomeGesture, FirmwareGuestSystemPatchSet.homeViewSetupBypass, FirmwareGuestSystemPatchSet.tvLegacySetup, FirmwareGuestSystemPatchSet.tvSetupDisplayLookup, FirmwareGuestSystemPatchSet.tvSetupFocus, FirmwareGuestSystemPatchSet.tvLocalActivation, FirmwareGuestSystemPatchSet.homePodTopCap, FirmwareGuestSystemPatchSet.homePodSetupBypass, FirmwareGuestSystemPatchSet.homePodAirPlayVM, FirmwareGuestSystemPatchSet.homePodAudioProduct, FirmwareGuestSystemPatchSet.homePodWelcome, FirmwareGuestSystemPatchSet.homePodSiriSpeech, FirmwareGuestSystemPatchSet.homePodOTAUserland, FirmwareGuestSystemPatchSet.homePodSoundGlow, FirmwareGuestSystemPatchSet.homePodCryptexStaging, FirmwareGuestSystemPatchSet.homePodCryptexClass, FirmwareGuestSystemPatchSet.homePodAdHocInstall, "llb-exp-nvram_scrub_bypass", "kernel-exp-frida_tss_clause_exception", "kernel-exp-frida_tss_clause_audit", "kernel-exp-frida_tss_clause_debug_flavors", FirmwareKernelKRWPatchSet.kernelKext, FirmwareKernelKRWPatchSet.guestTools]),
    )

    /// The iOS payloads, hooks and shared-cache patches an Apple TV guest has no
    /// validated port of: display, camera, audio, sensors, the GPU driver (a
    /// plain-arm64 HD cannot load it), debugserver, the environment hooks, and
    /// the iPhone 19 ARM64E_X1 boot path.
    /// The standalone X1 images join from their table, so a new entry is blocked
    /// here without a second list.
    public static let tvOSBlockedPatches: Set<String> = Set<String>([
        FirmwareGuestSystemPatchSet.videoDecoderFlow,
        FirmwareGuestSystemPatchSet.glesDepthClip,
        FirmwareGuestSystemPatchSet.metalCacheReuseKey,
        FirmwareGuestSystemPatchSet.glesPointDraw,
        FirmwareGuestSystemPatchSet.glesBlitOrientation,
        FirmwareGuestSystemPatchSet.glesPrimitiveRestart,
        FirmwareGuestSystemPatchSet.metalVertexIDFormat,
        FirmwareGuestSystemPatchSet.textRecognitionANE,
        FirmwareGuestSystemPatchSet.afscLZ4Fallback,
        paravirtTask3Patch,
        paravirtGLESPatch,
        virtioBalloonPatch,
        FirmwareGuestSystemPatchSet.arm64eX1CacheBootstrap,
        FirmwareGuestSystemPatchSet.arm64eX1CacheRemaining,
        "dyld-boot-iomfb_force_kern",
        "dyld-boot-lockdown_mode",
        "dyld-boot-lsd_embedded_reg",
        "dyld-boot-maxslide",
        "dyld-boot-xpc_lwcr",
        "dyld-cfw-camera",
        FirmwareGuestDisplayPatchSet.quartzCoreUnrotatedFramebuffer,
        "kernel-boot-arm64e_x1",
        FirmwareKernelCustomFirmwarePatchSet.cssc,
        FirmwareKernelCustomFirmwarePatchSet.x1ExceptionPort,
        "preboot-cfw-devicetree_board_audio",
        "preboot-cfw-devicetree_haptics",
        "preboot-cfw-devicetree_iphone_product",
        "preboot-cfw-devicetree_foldable_vm_subtype",
        "preboot-cfw-devicetree_foldable_product_id",
        "preboot-cfw-devicetree_foldable_displays",
        "preboot-cfw-devicetree_microphone_array",
        FirmwareGuestSystemPatchSet.prebootVirtualUSBDriverKit,
        RestoreRamDiskSealPatcher.patchIdentifier,
        "system-apps-cfw-attitude",
        "system-apps-cfw-cellular",
        "system-apps-cfw-memory_warning",
        "system-apps-cfw-product_type",
        FirmwareGuestSystemPatchSet.signInSheets,
        FirmwareGuestSystemPatchSet.followUpGroups,
        "system-backboardd-boot-wirelessperception_lookup",
        "system-backboardd-cfw-gyroscope",
        "system-backboardd-cfw-accelerometer",
        "system-backboardd-cfw-hinge",
        "system-springboard-cfw-fold_guard",
        "system-springboard-cfw-fold_display",
        "system-campo-cfw-entitlements",
        "system-debugserver-cfw-install",
        FirmwareGuestSystemPatchSet.arm64eX1DyldBootstrap,
        "system-diskimagesiod-cfw-is_mount_complete",
        "system-extensions-boot-gpu_bundle",
        FirmwareGuestSystemPatchSet.arm64eX1FsckBootstrap,
        "system-installcoordination_proxy-cfw-persona_lookup",
        "system-jetsamproperties-cfw-disable_allowed",
        FirmwareGuestSystemPatchSet.arm64eX1LaunchdBootstrap,
        "system-launchd-boot-jetsam_panic_guard_bypass",
        "system-launchdaemons-boot-environment",
        "system-locationd-cfw-disable_auto_cohort",
        "system-mobileactivationd-boot-should_hactivate",
        FirmwareGuestSystemPatchSet.arm64eX1MountBootstrap,
        "system-paravirt_gpu-cfw-heap_index_offset",
        "system-paravirt_gpu-cfw-primitive_restart",
        FirmwareGuestSystemPatchSet.paravirtGPUCompilerCache,
        FirmwareGuestSystemPatchSet.glesUpperLeft,
        FirmwareGuestSystemPatchSet.ios18GPUTransport,
        FirmwareGuestSystemPatchSet.ios18SafariSoftwareRendering,
        CustomFirmwareRemotePairing.patchID,
        "system-systemhook-cfw-metal_cache_reuse",
        "system-systemversion-cfw-build_version",
        "system-virtiosound-cfw-hal_plugin",
        "system-virtualaudio-cfw-device_state_null_gate",
        "system-virtualaudio-cfw-microphone_graph_chains",
        "system-virtualaudio-cfw-mute_set_throw",
        "system-virtualaudio-cfw-speaker_graph_chains",
        "system-virtualaudio-cfw-speaker_protection_gate",
        "system-virtualaudio-cfw-speaker_raw_chains",
        "system-virtualaudio-cfw-speaker_route_throws",
        "system-virtualaudio-cfw-volume_mode_precondition",
    ]).union(FirmwareGuestSystemPatchSet.arm64eX1OptionalImages.map(\.identifier))
        .union(FirmwareGuestSystemPatchSet.arm64eX1PlugInFolders.map(\.identifier))

    /// The iOS 27 shared-cache patches a 27 userland needs on the 26.4 kernel,
    /// the display swap through the kernel among them. The Apple TV 4K keeps
    /// them on for its tvOS 27 OTA; each is gated on 27, so a 26 userland
    /// never meets them.
    public static let tvOS27UserlandPatches: Set<String> = [
        "dyld-boot-iomfb_force_kern",
        "dyld-boot-lockdown_mode",
        "dyld-boot-lsd_embedded_reg",
        "dyld-boot-maxslide",
        "dyld-boot-xpc_lwcr",
    ]

    /// Standard for an Apple TV guest: the TV TPRO compatibility on, and
    /// ``tvOSBlockedPatches`` off. The shipped `tvos.plist` must match this.
    public static let tvOSPreset = VPhonePatchPreset(
        identifier: VPhonePatchPreset.tvOSIdentifier,
        title: "Apple TV",
        summary: "Standard for an Apple TV HD guest: plain-arm64 TPRO compatibility and vphoned, without the iOS display, camera, audio, sensor and shared-cache patches tvOS has no validated port of.",
        patchSets: bundledReferences,
        selection: .block(
            manualOnlyPatches
                .subtracting([FirmwareGuestSystemPatchSet.tvTPRO, FirmwareKernelCustomFirmwarePatchSet.tvTPROPagers])
                .union(tvOSBlockedPatches),
        ),
    )

    /// The Apple TV preset for an arm64e Apple TV 4K whose userland comes from
    /// its OTA: the paravirtual GPU driver, which the HD cannot load, and the
    /// userland swap and ``tvOS27UserlandPatches`` on; the TV TPRO patches,
    /// which only plain-arm64 dyld needs, off. The shipped `tvos-4k.plist`
    /// must match this.
    public static let tvOS4KPreset = VPhonePatchPreset(
        identifier: VPhonePatchPreset.tvOS4KIdentifier,
        title: "Apple TV 4K",
        summary: "Research: the Apple TV preset for an Apple TV 4K restored over the Apple TV HD, with its arm64e userland from the OTA and the paravirtual GPU driver, without the plain-arm64 TPRO patches.",
        patchSets: bundledReferences,
        selection: .block(
            manualOnlyPatches
                .subtracting([FirmwareGuestSystemPatchSet.tvOTAUserland, FirmwareGuestSystemPatchSet.tvSetupDisplayLookup, FirmwareGuestSystemPatchSet.tvSetupFocus, FirmwareGuestSystemPatchSet.tvLocalActivation, FirmwareGuestSystemPatchSet.homePodCryptexStaging, FirmwareGuestSystemPatchSet.homePodCryptexClass])
                .union(tvOSBlockedPatches.subtracting(["system-extensions-boot-gpu_bundle"]).subtracting(tvOS27UserlandPatches)),
        ),
    )

    /// Only HomeView's HD-based restores need the tvOS OTA replacement.
    /// Apple TV remote/focus/activation adapters are deliberately left off, and
    /// the swap is converted under HomeView's own identifier.
    public static let homeViewPreset = VPhonePatchPreset(
        identifier: VPhonePatchPreset.homeViewIdentifier,
        title: "HomeView",
        summary: "Research: HomeView from its native 27.3 IPSW or the 27.2 OTA over Apple TV HD, with its own board identity, touch display, vphoned and paravirtual GPU. Native setup is retained by default.",
        patchSets: bundledReferences,
        selection: .block(
            manualOnlyPatches
                .subtracting([FirmwareGuestSystemPatchSet.tvOTAUserland, FirmwareGuestSystemPatchSet.homeViewDisplayLookups, FirmwareGuestDisplayPatchSet.homeViewSwapEnd, FirmwareGuestSystemPatchSet.homeViewCampoDisplay, FirmwareGuestSystemPatchSet.homeViewNetwork, FirmwareGuestSystemPatchSet.homeViewWidgetFallback, FirmwareGuestSystemPatchSet.homeViewHomeGesture, FirmwareGuestSystemPatchSet.homeViewProfileLookup])
                .union(tvOSBlockedPatches.subtracting(["system-extensions-boot-gpu_bundle"]).subtracting(tvOS27UserlandPatches))
                .union([FirmwareGuestDisplayPatchSet.swapEnd]),
        ),
    )

    /// HomePod mini uses its own monolithic arm64e TVOS IPSW. Keep the 27
    /// kernel compatibility patches, but never swap in an Apple TV OTA or
    /// install the iPhone GPU/routing environment. The shared virtio audio
    /// driver selects native B520 routing through an audio-only preference,
    /// retaining the original VM product token for other services.
    public static let homePodMiniPreset = VPhonePatchPreset(
        identifier: VPhonePatchPreset.homePodMiniIdentifier,
        title: "HomePod mini",
        summary: "Research: HomePod mini's own arm64e TVOS IPSW with vphoned, its donor-driven top cap, local setup completion, AirPlay's own VM override and virtio audio using an audio-only B520 route, without changing the VM product token or adding Apple TV OTA replacement or iPhone display, camera and routing hooks.",
        patchSets: bundledReferences,
        selection: .block(
            manualOnlyPatches.subtracting([FirmwareGuestSystemPatchSet.homePodTopCap, FirmwareGuestSystemPatchSet.homePodSetupBypass, FirmwareGuestSystemPatchSet.homePodAirPlayVM, FirmwareGuestSystemPatchSet.homePodWelcome, FirmwareGuestSystemPatchSet.homePodSiriSpeech, FirmwareGuestSystemPatchSet.homePodOTAUserland, FirmwareGuestSystemPatchSet.homePodSoundGlow, FirmwareGuestSystemPatchSet.homePodCryptexStaging, FirmwareGuestSystemPatchSet.homePodCryptexClass, FirmwareGuestSystemPatchSet.homePodAdHocInstall])
                .union(tvOSBlockedPatches.subtracting(tvOS27UserlandPatches).subtracting([FirmwareGuestSystemPatchSet.virtioSoundDriver, FirmwareGuestSystemPatchSet.installCoordinationPersona])),
        ),
    )

    /// The device tree patches ``minimalPreset`` keeps: the board presentation the
    /// guest UI lays out against, DriverKit for virtual USB input, the haptics
    /// and microphone array no VM has, and answers for the syscfg placeholders
    /// a VM cannot answer, with the XS Max's board target type that iOS 18's
    /// launchd reads in place of one of them. They change no code, so they
    /// are no system modification.
    public static let minimalDeviceTreePatches: Set<String> = [
        "devicetree-exp-syscfg_placeholders",
        FirmwareDeviceTreePatchSet.boardTargetType,
        "devicetree-cfw-virtual_usb_driverkit",
        "devicetree-cfw-serial_number",
        "devicetree-cfw-home_button_type",
        "devicetree-cfw-artwork_device_subtype",
        "devicetree-cfw-island_notch_location",
        "devicetree-cfw-ipad_artwork",
        "devicetree-cfw-ipad_product",
        "devicetree-cfw-ipad_buttons",
        "devicetree-cfw-ipad_identity",
        "devicetree-cfw-ipad_audio",
        "devicetree-cfw-product_haptics_node",
        "devicetree-cfw-product_audio_microphone_array",
        "devicetree-cfw-watch_companion",
    ]

    /// The kernel patch ``minimalPreset`` keeps for `arm64e.x1` guests (`iPhone19,*`):
    /// the research-board kernel boots with `cpu_subtype == 2`, so `ml_grade_binary`
    /// needs subtype-12 admission to exec `/sbin/launchd`. Marked not-applicable on
    /// plain `arm64e` guests (`FirmwarePipeline.resolveFirmwareApplicability`), so
    /// their kernel stays unpatched.
    public static let minimalKernelPatches: Set<String> = ["kernel-boot-arm64e_x1"]

    /// The boot chain patches ``minimalPreset`` and ``watchOSPreset`` keep: iBEC's
    /// and LLB's. A stock LLB boots a guest with 8192 MB, but with 4096 MB
    /// OpenAVB accepts and decompresses it and the virtual machine stops at
    /// once (iOS 26.6.2 23G90 on cloudOS 26.4 23E5207q and watchOS 26.4 23T240
    /// on cloudOS 26.4 23E244, 2026-11-03), even with every BuildManifest
    /// digest rehashed; with these patches both boot at 4096 MB. AVPBooter,
    /// iBSS, TXM and the restore ramdisk stay stock. SPTM takes one patch, on
    /// cloudOS 18 only: without it a second vCPU stops the virtual machine.
    public static let minimalBootChainPatches: Set<String> = [
        "ibec-cfw-serial_label",
        "ibec-boot-image4_callback",
        "ibec-boot-boot_args",
        "ibec-boot-bootx_precondition",
        "llb-cfw-serial_label",
        "llb-boot-image4_callback",
        "llb-boot-boot_args",
        "llb-boot-rootfs",
        "llb-boot-panic_bypass",
        "llb-cfw-display_scale",
        SPTMSecondaryCPUPatcher.patchIdentifier,
    ]

    /// LLB keeps NVRAM across restarts, so Developer Mode is the guest's own
    /// switch (`llb-exp-nvram_scrub_bypass`). ``minimalPreset`` and ``watchOSPreset``
    /// take it.
    public static let keptNVRAMPatches: Set<String> = ["llb-exp-nvram_scrub_bypass"]

    /// A guest on a stock TXM and (bar `kernel-boot-arm64e_x1` on an `arm64e.x1`
    /// guest) a stock kernel, with only iBEC and LLB patched
    /// (``minimalBootChainPatches``): the system is customised before the
    /// restore instead (``FirmwareRestoreImagePatchSet``), and nothing after
    /// it. Naming both kernel sets also lets a machine turn on
    /// ``userspaceDebugging``. No guest set is named.
    /// The shipped `minimal.plist` must match this.
    public static let minimalPreset = VPhonePatchPreset(
        identifier: VPhonePatchPreset.minimalIdentifier,
        title: "Minimal",
        summary: "No kernel or TXM patches (except subtype-12 admission on an arm64e.x1 guest) and only iBEC and LLB in the boot chain: the restore installs a resealed system with vphoned, the GPU driver and activation, and nothing writes it afterwards.",
        patchSets: [
            .bundled(FirmwareBootChainPatchSet.identifier),
            .bundled(FirmwareKernelBasePatchSet.identifier),
            .bundled(FirmwareKernelCustomFirmwarePatchSet.identifier),
            .bundled(FirmwareKernelKRWPatchSet.identifier),
            .bundled(FirmwareResearchBoardPatchSet.identifier),
            .bundled(FirmwareDeviceTreePatchSet.identifier),
            .bundled(FirmwareRestoreImagePatchSet.identifier),
        ],
        selection: .allow(
            minimalBootChainPatches
                .union(keptNVRAMPatches)
                .union(minimalDeviceTreePatches)
                .union(minimalKernelPatches)
                .union(FirmwareResearchBoardPatchSet.manifest.patches.map(\.identifier))
                .union(FirmwareRestoreImagePatchSet.presetPatches)
                .subtracting([FirmwareRestoreImagePatchSet.launchdCacheLoader]),
        ),
    )

    /// The device tree patches ``watchOSPreset`` keeps: the board presentation
    /// of its own tree, the watch display and DriverKit, and what no VM has.
    public static let watchOSDeviceTreePatches: Set<String> = [
        "devicetree-cfw-serial_number",
        "devicetree-cfw-ipad_artwork",
        "devicetree-cfw-ipad_product",
        "devicetree-cfw-ipad_buttons",
        "devicetree-cfw-ipad_identity",
        "devicetree-cfw-ipad_audio",
        "devicetree-cfw-watch_presentation",
        "devicetree-cfw-watch_driverkit",
        "devicetree-cfw-product_haptics_node",
        "devicetree-cfw-product_audio_microphone_array",
    ]

    /// ``minimalPreset`` for an Apple Watch: its device tree presents the watch
    /// board, and it keeps the same iBEC and LLB patches, LLB keeping NVRAM
    /// (``keptNVRAMPatches``) included. `filesystem-exp-internal_release_type`
    /// is left out: ``CryptexFilesystemPatcher`` never applies it to a watch.
    /// The shipped `watchos.plist` must match this.
    public static let watchOSPreset = VPhonePatchPreset(
        identifier: VPhonePatchPreset.watchOSIdentifier,
        title: "Apple Watch",
        summary: "Minimal for an Apple Watch guest: the watch board's device tree, and a resealed system with vphoned, the GPU driver, speaker audio and activation restored onto a stock kernel and TXM.",
        patchSets: minimalPreset.patchSets,
        selection: .allow(
            minimalBootChainPatches
                .union(keptNVRAMPatches)
                .union(watchOSDeviceTreePatches)
                .union(FirmwareResearchBoardPatchSet.manifest.patches.map(\.identifier))
                .union(FirmwareRestoreImagePatchSet.presetPatches)
                .subtracting([
                    FirmwareRestoreImagePatchSet.launchdCacheLoader,
                    FirmwareRestoreImagePatchSet.internalReleaseType,
                ]),
        ),
    )

    /// Restore baseline with the desktop. Without the virtual display product and
    /// the service lookups the guest never shows a frame, and without the
    /// onboarding preference SurfBoard starts a setup assistant that a VM cannot
    /// draw: it holds the Home gesture, refuses app launches and leaves the window
    /// black.
    /// The headset jobs lose their panic-on-crash policy: polarisd exits at once
    /// on a VM ("Failed to register expert session") and would panic every
    /// freshly created guest at its first boot.
    public static let visionOSGuestPatches: Set<String> = [
        "system-vphoned-boot-install", "system-launchd_cache_loader-boot-unsecure_cache_gate",
        "system-seputil-boot-gigalocker_uuid", "system-gigalocker-boot-rename",
        "system-extensions-boot-gpu_bundle", FirmwareGuestSystemPatchSet.visionOSNonfatalServices,
        FirmwareGuestSystemPatchSet.homePodCryptexStaging, FirmwareGuestSystemPatchSet.homePodCryptexClass,
        FirmwareGuestSystemPatchSet.visionOSVirtualProduct, FirmwareGuestSystemPatchSet.visionOSUXMIPC,
        FirmwareGuestSystemPatchSet.visionOSHMDPropertiesIPC, FirmwareGuestSystemPatchSet.visionOSHMDPresentableIPC,
        FirmwareGuestSystemPatchSet.visionOSHMDSystemSetterIPC, FirmwareGuestSystemPatchSet.visionOSMigrationProgress,
        FirmwareGuestSystemPatchSet.visionOSSkipBuddy, FirmwareGuestDisplayPatchSet.swapEnd,
    ]

    public static let visionOSDeviceTreePatches: Set<String> = [
        "devicetree-cfw-serial_number", "devicetree-cfw-ipad_artwork",
        "devicetree-cfw-ipad_product", "devicetree-cfw-ipad_buttons",
        "devicetree-cfw-ipad_identity", "devicetree-cfw-product_haptics_node",
        "devicetree-cfw-product_audio_microphone_array",
    ]

    public static let visionOSPreset = VPhonePatchPreset(
        identifier: VPhonePatchPreset.visionOSIdentifier,
        title: "visionOS (research)",
        summary: "Experimental visionOS restore with its donor board identity, the PCC boot chain, paravirtual GPU, desktop and application management. Setup is skipped; physical headset hardware is not emulated.",
        patchSets: bundledReferences,
        selection: .block(
            manualOnlyPatches.subtracting(visionOSGuestPatches)
                .union(Set(allDeclarations.filter { !$0.target.isBootChain }.map(\.identifier)).subtracting(visionOSGuestPatches))
                .union(Set(FirmwareDeviceTreePatchSet.manifest.patches.map(\.identifier)).subtracting(visionOSDeviceTreePatches))
                .union([proMotionPatch, paravirtTask3Patch, virtioBalloonPatch]),
        ),
    )

    /// The presets the bundle ships.
    public static let builtInPresets: [VPhonePatchPreset] = [standardPreset, experimentalPreset, tvOSPreset, tvOS4KPreset, homeViewPreset, homePodMiniPreset, minimalPreset, watchOSPreset, visionOSPreset]
}
