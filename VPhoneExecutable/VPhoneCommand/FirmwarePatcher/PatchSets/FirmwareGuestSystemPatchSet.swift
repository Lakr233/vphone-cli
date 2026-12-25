// FirmwareGuestSystemPatchSet.swift — Manifest for the mounted guest volume.
//
// What `cfw install` does after the restore: the shared-cache policy gates a 27
// userland needs, the handful of system daemons that must be patched to start on
// a research board, and the vphone payload itself.
//
// Unlike the boot chain, several of these are Mach-O or shared-cache edits that
// emit no patch record — a string mangled in place, a file installed. Their
// identifiers name the operation instead of mirroring a record, and they are
// still the names a preset selects and the UI lists.

import Foundation
import VPhonePatchKit

public enum FirmwareGuestSystemPatchSet {
    public static let identifier = "com.vphone.patchset.guest.system"

    public static let settingsRootRows = "system-preferences-exp-root_rows"
    public static let settingsSoftwareUpdate = "dyld-exp-settings_software_update_row"
    public static let settingsRowPatches: Set<String> = [settingsRootRows, settingsSoftwareUpdate]

    public static let installCoordinationPersona = "system-installcoordination_proxy-cfw-persona_lookup"
    public static let installCoordinationPersonaMarker = "/usr/lib/vphone-installcoordination-persona-lookup"
    public static let backboardWirelessPerception = "system-backboardd-boot-wirelessperception_lookup"
    public static let backboardWirelessPerceptionMarker = "/usr/lib/vphone-backboardd-wirelessperception-lookup"
    public static let homePodInstallPersonaLibrary = "/usr/lib/libvphoneinstallpersona.dylib"
    public static let homePodAdHocInstall = "system-installd-exp-homepod_adhoc"
    public static let homePodMISFixLibrary = "/usr/lib/libvphonehomepodmisfix.dylib"
    public static let ios17Desktop = "system-springboard-exp-ios17_desktop"
    public static let ios16MachPorts = "system-launchd-exp-ios16_mach_ports"
    public static let ios16PortsLookup = "dyld-exp-ios16_mach_ports_lookup"
    public static let ios16Migration = "system-backboard-exp-ios16_migration"
    public static let ios16Desktop = "system-springboard-exp-ios16_desktop"
    public static let ios16Keybag = "system-keybag-exp-ios16_ephemeral"
    public static let ios16Surface = "system-systemhook-exp-ios16_surface"
    public static let ios16SurfaceMarker = "/usr/lib/vphone-ios16-surface"
    public static let ios16Framebuffer = "system-systemhook-exp-ios16_framebuffer"
    public static let ios16FramebufferMarker = "/usr/lib/vphone-ios16-framebuffer"
    public static let ios16EphemeralStorage = "preboot-exp-ios16_ephemeral_storage"
    public static let ios16Touchscreen = "system-vphoned-exp-ios16_touchscreen"
    public static let ios16TouchscreenMarker = "/usr/lib/vphone-ios16-touchscreen"
    public static let ios16KeybaglessUI = "system-springboard-exp-ios16_keybagless_ui"
    public static let ios16KeybaglessUIMarker = "/usr/lib/vphone-ios16-keybagless-ui"
    public static let ios16KeybagMarker = "/usr/lib/vphone-ios16-keybag-ephemeral"
    public static let ios16MachPortsMarker = "/usr/lib/vphone-ios16-mach-ports"
    public static let metalCacheReuse = "system-systemhook-cfw-metal_cache_reuse"
    public static let metalCacheReuseMarker = "/usr/lib/vphone-metal-cache-reuse"
    public static let glesUpperLeft = "system-systemhook-cfw-gles_upper_left"
    public static let glesUpperLeftMarker = "/usr/lib/vphone-gles-upper-left"
    public static let ios18GPUTransport = "system-systemhook-cfw-ios18_gpu_transport"
    public static let ios18GPUTransportMarker = "/usr/lib/vphone-ios18-gpu"
    public static let ios18SafariSoftwareRendering = "system-systemhook-cfw-ios18_safari_software_rendering"
    public static let ios18SafariSoftwareRenderingMarker = "/usr/lib/vphone-ios18-safari-software"
    public static let ios17Wallpaper = "system-wallpaper-cfw-ios17_image_assets"
    public static let ios17WallpaperPath = "/Library/Wallpaper/Collections/iOS_17~iphone.wallpaperCollection/Wallpapers"
    public static let ios17AstronomyBackground = "system-systemhook-cfw-ios17_astronomy_background"
    public static let ios17AstronomyBackgroundMarker = "/usr/lib/vphone-ios17-astronomy-background"
    public static let metalVertexIDFormat = "dyld-cfw-metal_vertex_id_format"
    public static let glesPrimitiveRestart = "dyld-cfw-gles_primitive_restart"
    public static let glesPointDraw = "dyld-cfw-gles_point_draw"
    public static let glesBlitOrientation = "dyld-cfw-gles_blit_orientation"
    public static let glesDepthClip = "dyld-cfw-gles_depth_clip"
    public static let metalCacheReuseKey = "dyld-cfw-metal_cache_reuse_key"
    public static let textRecognitionANE = "dyld-cfw-text_recognition_ane"
    public static let afscLZ4Fallback = "dyld-cfw-afsc_lz4_fallback"
    public static let gyroscope = "system-backboardd-cfw-gyroscope"
    public static let accelerometer = "system-backboardd-cfw-accelerometer"
    public static let hinge = "system-backboardd-cfw-hinge"
    public static let foldGuard = "system-springboard-cfw-fold_guard"
    public static let foldDisplay = "system-springboard-cfw-fold_display"
    public static let memoryWarning = "system-apps-cfw-memory_warning"
    public static let attitude = "system-apps-cfw-attitude"
    public static let cellular = "system-apps-cfw-cellular"
    public static let followUpGroups = "system-preferences-cfw-followup_groups"
    public static let signInSheets = "system-apps-cfw-signin_sheets"
    public static let videoDecoderFlow = "system-videocodecd-cfw-pv_decoder_flow"
    public static let videoDecoderFlowMarker = "/usr/lib/vphone-video-decoder"
    public static let arm64eX1DyldBootstrap = "system-dyld-boot-arm64e_x1_bootstrap"
    public static let arm64eX1CacheBootstrap = "dyld-boot-arm64e_x1_bootstrap"
    public static let arm64eX1CacheRemaining = "dyld-cfw-arm64e_x1_cache"
    public static let arm64eX1LaunchdBootstrap = "system-launchd-boot-arm64e_x1_bootstrap"
    public static let arm64eX1FsckBootstrap = "system-fsck-boot-arm64e_x1_bootstrap"
    public static let arm64eX1MountBootstrap = "system-mount-boot-arm64e_x1_bootstrap"
    public static let arm64eX1CIBarcode = "system-cibarcode-cfw-arm64e_x1"
    /// Standalone iOS 27.1 accessibility bundle, not covered by shared-cache lowering.
    public static let arm64eX1HomePopAccessibility = "system-homepopaccessibility-cfw-arm64e_x1"
    public static let homePopAccessibilityBundlePath =
        "System/Library/AccessibilityBundles/SpringBoardHomePopAccessibility.axbundle"
    public static let homePopAccessibilityExecutablePath =
        homePopAccessibilityBundlePath + "/SpringBoardHomePopAccessibility"
    public static let ciBarcodeBundlePath = "System/Library/CoreImage/CIBarcode.cifilter"
    public static let ciBarcodeExecutablePath = ciBarcodeBundlePath + "/CIBarcode"

    /// Standalone debugger libraries and their dependencies, outside the shared
    /// cache. Select by the installed binary's X1 instructions, not its OS label.
    /// Paths are relative to System, including the installed OS cryptex.
    public static let arm64eX1DebugImages: [(identifier: String, path: String, bundle: String?)] = [
        ("system-libdispatch-cfw-arm64e_x1_introspection", "usr/lib/system/introspection/libdispatch.dylib", nil),
        ("system-libbacktracerecording-cfw-arm64e_x1", "usr/lib/libBacktraceRecording.dylib", nil),
        ("system-libmainthreadchecker-cfw-arm64e_x1", "usr/lib/libMainThreadChecker.dylib", nil),
        ("system-librpac-cfw-arm64e_x1", "usr/lib/libRPAC.dylib", nil),
        ("system-libviewdebuggersupport-cfw-arm64e_x1", "usr/lib/libViewDebuggerSupport.dylib", nil),
        ("system-liblogredirect-cfw-arm64e_x1", "System/Cryptexes/OS/usr/lib/libLogRedirect.dylib", nil),
        ("system-libmtlhud-cfw-arm64e_x1", "System/Cryptexes/OS/usr/lib/libMTLHud.dylib", nil),
        ("system-libglinterpose-cfw-arm64e_x1", "System/Cryptexes/OS/usr/lib/libglInterpose.dylib", nil),
        ("system-libmetalmetricsinterpose-cfw-arm64e_x1", "System/Cryptexes/OS/usr/lib/libMetalMetricsInterpose.dylib", nil),
        (
            "system-debughierarchyfoundation-cfw-arm64e_x1",
            "System/Library/PrivateFrameworks/DebugHierarchyFoundation.framework/DebugHierarchyFoundation",
            "System/Library/PrivateFrameworks/DebugHierarchyFoundation.framework"
        ),
        (
            "system-gputoolscapture-cfw-arm64e_x1",
            "System/Library/PrivateFrameworks/GPUToolsCapture.framework/GPUToolsCapture",
            "System/Library/PrivateFrameworks/GPUToolsCapture.framework"
        ),
        (
            "system-gputoolsdiagnostics-cfw-arm64e_x1",
            "System/Library/PrivateFrameworks/GPUToolsDiagnostics.framework/GPUToolsDiagnostics",
            "System/Library/PrivateFrameworks/GPUToolsDiagnostics.framework"
        ),
    ]

    /// In-process accessibility plug-ins with standalone X1 images in 27.1.
    /// HomePop keeps its existing declaration above. A cache-only or ordinary
    /// arm64e image needs no write; inspect the installed bytes as for debug libraries.
    public static let arm64eX1AccessibilityImages: [(identifier: String, path: String, bundle: String?)] = [
        ("system-accessibilitysettingspopaccessibility-cfw-arm64e_x1", "AccessibilitySettingsPopAccessibility"),
        ("system-accessibilityuiservicepopaccessibility-cfw-arm64e_x1", "AccessibilityUIServicePopAccessibility"),
        ("system-accessibilityutilitiespopaccessibility-cfw-arm64e_x1", "AccessibilityUtilitiesPopAccessibility"),
        ("system-activityachievementsui-cfw-arm64e_x1", "ActivityAchievementsUI"),
        ("system-activitybridgesetup-cfw-arm64e_x1", "ActivityBridgeSetup"),
        ("system-activityringsui-cfw-arm64e_x1", "ActivityRingsUI"),
        ("system-activitysharing-cfw-arm64e_x1", "ActivitySharing"),
        ("system-activitysharingui-cfw-arm64e_x1", "ActivitySharingUI"),
        ("system-ambientsettingspopaccessibility-cfw-arm64e_x1", "AmbientSettingsPopAccessibility"),
        ("system-assistivetouchpopaccessibility-cfw-arm64e_x1", "AssistiveTouchPopAccessibility"),
        ("system-clarityboardpopaccessibility-cfw-arm64e_x1", "ClarityBoardPopAccessibility"),
        ("system-fitnessapp-cfw-arm64e_x1", "FitnessApp"),
        ("system-fitnessui-cfw-arm64e_x1", "FitnessUI"),
        ("system-gaxspringboardserverpopaccessibility-cfw-arm64e_x1", "GAXSpringboardServerPopAccessibility"),
        ("system-gaxuiserverpopaccessibility-cfw-arm64e_x1", "GAXUIServerPopAccessibility"),
        ("system-livespeechuiservicepopaccessibility-cfw-arm64e_x1", "LiveSpeechUIServicePopAccessibility"),
        ("system-magnifierangelpopaccessibility-cfw-arm64e_x1", "MagnifierAngelPopAccessibility"),
        ("system-ntkcustomization-cfw-arm64e_x1", "NTKCustomization"),
        ("system-ntkpride2026facebundle-cfw-arm64e_x1", "NTKPride2026FaceBundle"),
        ("system-ntkultracubefacebundlecompanion-cfw-arm64e_x1", "NTKUltraCubeFaceBundleCompanion"),
        ("system-nanomailbridgesettings-cfw-arm64e_x1", "NanoMailBridgeSettings"),
        ("system-nanomediabridgeui-cfw-arm64e_x1", "NanoMediaBridgeUI"),
        ("system-nanopeoplebridgesettings-cfw-arm64e_x1", "NanoPeopleBridgeSettings"),
        ("system-nanotimekitcompanion-cfw-arm64e_x1", "NanoTimeKitCompanion"),
        ("system-schooltimesettingsui-cfw-arm64e_x1", "SchoolTimeSettingsUI"),
        ("system-speechrecognitioncommandandcontrolpopaccessibility-cfw-arm64e_x1", "SpeechRecognitionCommandAndControlPopAccessibility"),
        ("system-springboardpopaccessibility-cfw-arm64e_x1", "SpringBoardPopAccessibility"),
        ("system-springboardpopframework-cfw-arm64e_x1", "SpringBoardPopFramework"),
        ("system-swiftuipopaccessibility-cfw-arm64e_x1", "SwiftUIPopAccessibility"),
        ("system-systemstatusuipopaccessibility-cfw-arm64e_x1", "SystemStatusUIPopAccessibility"),
        ("system-uikitpopaccessibility-cfw-arm64e_x1", "UIKitPopAccessibility"),
        ("system-votaxuiservicepopaccessibility-cfw-arm64e_x1", "VOTAXUIServicePopAccessibility"),
        ("system-voiceovertouchpopaccessibility-cfw-arm64e_x1", "VoiceOverTouchPopAccessibility"),
        ("system-activity_widget-cfw-arm64e_x1", "activity-widget"),
        ("system-com_apple_nanotimekit_createwatchface-cfw-arm64e_x1", "com.apple.NanoTimeKit.CreateWatchFace"),
    ].map { image in
        let bundle = "System/Library/AccessibilityBundles/" + image.1 + ".axbundle"
        return (identifier: image.0, path: bundle + "/" + image.1, bundle: bundle)
    }

    /// Programs that fork and run their own code before exec. launchd lowers a
    /// page of an X1 program in the program's memory, and a forked child may not
    /// run such a page. Lowered on disk, the pages stay as signed. fsck and
    /// mount have boot patches of their own above.
    public static let arm64eX1ForkingPrograms: [(identifier: String, path: String, bundle: String?)] = [
        ("system-diskarbitrationd-cfw-arm64e_x1", "usr/libexec/diskarbitrationd", nil),
    ]

    /// Shared by installation and CLI lookup so declared optional images cannot
    /// accidentally keep using the non-strict bootstrap conversion path.
    public static let arm64eX1OptionalImages =
        arm64eX1DebugImages + arm64eX1AccessibilityImages + arm64eX1ForkingPrograms

    /// Userspace ARM64E_X1 static lowering patches. On a host that executes
    /// FEAT_PAuth_LR and FEAT_CPA natively (matching `vp_probe_native_x1` in
    /// `VPhoneX1Exception.c`), PID 1 installs no runtime X1 trap handler and
    /// standalone binaries run natively, so lowering shared-cache or bootstrap
    /// images would mix SP-only and SP+PC PAC frames in one process.
    public static let arm64eX1UserspaceLoweringPatches: Set<String> = Set([
        arm64eX1DyldBootstrap,
        arm64eX1CacheBootstrap,
        arm64eX1CacheRemaining,
        arm64eX1LaunchdBootstrap,
        arm64eX1FsckBootstrap,
        arm64eX1MountBootstrap,
        arm64eX1CIBarcode,
        arm64eX1HomePopAccessibility,
    ] + arm64eX1OptionalImages.map(\.identifier))

    public static let paravirtGPUIndexOffset = "system-paravirt_gpu-cfw-heap_index_offset"
    public static let paravirtGPUPrimitiveRestart = "system-paravirt_gpu-cfw-primitive_restart"
    public static let paravirtGPUCompilerCache = "system-paravirt_gpu-cfw-compiler_cache"
    public static let paravirtGPUDriverPath =
        "System/Library/Extensions/AppleParavirtGPUMetalIOGPUFamily.bundle/AppleParavirtGPUMetalIOGPUFamily"

    public static let locationdCohorting = "system-locationd-cfw-disable_auto_cohort"
    public static let virtualBluetooth = "system-bluetoothd-cfw-btvc_le_connection"
    public static let jetsamDisableAllowed = "system-jetsamproperties-cfw-disable_allowed"
    public static let homeViewProfileLookup = "system-userprofilesd-exp-keybag_lookup"
    public static let homeViewDisplayLookups = "system-breadboard-exp-mach_lookup"
    public static let homeViewCampoDisplay = "system-campo-exp-homeview_display"
    public static let homeViewNetwork = "system-breadboard-exp-wired_network"
    public static let homeViewWidgetFallback = "system-breadboard-exp-widget_fallback"
    public static let homeViewHomeGesture = "system-breadboard-exp-home_gesture"
    public static let homeViewLibrary = "/usr/lib/vphome"
    public static let homeViewPolicy = "/usr/share/vphone/HomeView.plist"
    public static let homeViewSetupBypass = "system-homeview-exp-setup_bypass"
    public static let homeViewEnvironmentService = "dyld-exp-homeview_environment_service"
    public static let homeViewSetupPath = "/usr/share/vphone/HomeViewSetup.plist"
    public static let tvTPRO = "system-dyld-exp-tv_tpro"
    public static let tvSetupDisplayLookup = "system-setupbackground-exp-pineboard_lookup"
    public static let tvLegacySetup = "system-tv-exp-legacy_setup"
    public static let tvSetupFocus = "system-setup-exp-deferred_focus"
    public static let tvSetupFocusLibrary = "/usr/lib/libvphonetvsetupfocus.dylib"
    public static let tvLocalActivation = "system-mobileactivationd-exp-tv_activation"
    /// Replaces the restored System volume with an Apple TV 4K userland
    /// staged from its OTA. Research only: no IPSW exists for that device.
    public static let tvOTAUserland = "system-tv-exp-ota_userland"
    public static let homePodOTAUserland = "system-homepod-exp-ota_userland"
    public static let homePodCryptexClass = "preboot-homepod-exp-cryptex_class"
    public static let homePodCryptexStaging = "system-cryptexd-exp-homepod_staging"
    public static let homePodCryptexStagingLibrary = "/usr/lib/libvphonecryptexstaging.dylib"
    public static let homePodSoundGlow = "system-homepod-exp-sound_glow"
    public static let homePodSoundGlowPath = "/usr/share/vphone/HomePodSoundGlow.plist"
    public static let otaUserland = "system-exp-ota_userland"
    public static let visionOSNonfatalServices = "system-launchdaemons-exp-visionos_nonfatal_services"
    public static let visionOSVirtualProduct = "preboot-exp-visionos_virtual_product"
    public static let visionOSLegacyUXM = "system-featureflags-exp-visionos_legacy_uxm"
    public static let visionOSFramePacing = "system-wakeboard-exp-visionos_frame_pacing"
    public static let visionOSFramePacingPath = "/usr/libexec/wakeboardd"
    public static let visionOSMigrationProgress = "system-datamigrator-exp-visionos_windowless_progress"
    public static let visionOSMigrationProgressPath = "/System/Library/PrivateFrameworks/DataMigration.framework/XPCServices/com.apple.datamigrator.xpc/com.apple.datamigrator"
    public static let bluetoothHCITransport = "system-bluetoothd-exp-hci_transport"
    public static let bluetoothHCITransportPath = "/usr/sbin/bluetoothd"
    public static let bluetoothHCITransportLibrary = "libvphonebthci.dylib"
    public static let visionOSEnvironments = "system-featureflags-exp-visionos_environments"
    public static let visionOSEnvironmentsPath = "/System/Library/FeatureFlags/Domain/RealityEnvironment.plist"
    public static let visionOSSkipBuddy = "system-preferences-exp-visionos_skip_buddy"
    public static let visionOSSkipBuddyMarker = "/usr/share/vphone/VisionOSSkipBuddy.plist"
    public static let visionOSUXMIPC = "system-launchd-exp-visionos_uxm_ipc"
    public static let visionOSUXMIPCLibrary = "/usr/lib/libvphonevisionosipc.dylib"
    public static let visionOSUXMIPCMarker = "/usr/lib/vphone-visionos-uxm-ipc"
    public static let visionOSHMDPropertiesIPC = "system-launchd-exp-visionos_hmd_properties_ipc"
    public static let visionOSHMDPropertiesIPCMarker = "/usr/lib/vphone-visionos-hmd-properties-ipc"
    public static let visionOSHMDPresentableIPC = "system-launchd-exp-visionos_hmd_presentable_ipc"
    public static let visionOSHMDPresentableIPCMarker = "/usr/lib/vphone-visionos-hmd-presentable-ipc"
    public static let visionOSHMDSystemSetterIPC = "system-launchd-exp-visionos_hmd_system_setter_ipc"
    public static let visionOSHMDSystemSetterIPCMarker = "/usr/lib/vphone-visionos-hmd-system-setter-ipc"
    public static let visionOSWakeboardSystemIPC = "system-launchd-exp-visionos_wakeboard_system_ipc"
    public static let visionOSWakeboardSystemIPCMarker = "/usr/lib/vphone-visionos-wakeboard-system-ipc"
    public static let visionOSEnvironmentIPC = "system-launchd-exp-visionos_environment_ipc"
    public static let visionOSEnvironmentIPCMarker = "/usr/lib/vphone-visionos-environment-ipc"
    public static let visionOSDisplayIPCPatches: Set<String> = [
        visionOSHMDPropertiesIPC, visionOSHMDPresentableIPC, visionOSHMDSystemSetterIPC,
        visionOSWakeboardSystemIPC, visionOSEnvironmentIPC,
    ]

    private static let ios27 = VPhonePatchApplicability(iOSBase: .major(27))
    private static let homeViewServices = VPhonePatchApplicability(
        iOSBase: .oneOf([.release(major: 27, minor: 2), .release(major: 27, minor: 3)]),
    )
    private static let visionOSDisplayServices = VPhonePatchApplicability(
        iOSBase: .oneOf([.release(major: 26, minor: 4), .release(major: 27, minor: 2)]),
        cloudOS: .oneOf([.release(major: 26, minor: 4), .release(major: 27, minor: 2)]),
    )

    /// The bases where short-circuiting `checkTrustAndAuthorization` in the
    /// shared cache is survivable.
    ///
    /// Not a preference — a preference belongs in a preset's block list, and
    /// `standard` blocks this one too. This is the harder statement: on iOS 27 the
    /// patch stops the guest booting. TXM rejects the re-attested page, dyld
    /// cannot map `libSystem.B.dylib`, and `initproc failed to start`
    /// (issue #532). Without the gate, `experimental` — which is `Kind = All` —
    /// would hand a 27 user an unbootable VM.
    ///
    /// An unreadable base satisfies only `.any`, so an unknown release skips the
    /// patch. That is the safe direction here.
    private static let misTrustAuthBases = VPhonePatchApplicability(
        iOSBase: .oneOf([.major(18), .major(26)]),
    )

    public static let manifest = VPhonePatchSetManifest(
        identifier: identifier,
        name: "Guest System",
        summary: "Shared-cache policy gates, patched system daemons and the vphone guest payload",
        patches: [
            VPhonePatchDeclaration(
                identifier: ios16EphemeralStorage,
                title: "iOS 16 fresh-lab ephemeral storage",
                summary: "Declares temporary storage through the existing chosen and product device-tree flags. Tests the native keybag-less platform path; user preferences may not persist. Fresh labs only, experimental and off by default.",
                target: .prebootDeviceTree,
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 16, minor: 6), cloudOS: .release(major: 26, minor: 1)),
            ),
            VPhonePatchDeclaration(
                identifier: ios16Framebuffer,
                title: "iOS 16 lab framebuffer transport",
                summary: "Translates iOS 16's frame token, surfaces, rectangles and verified flags into cloudOS 26.1's swap layout. New event fields stay zero. Experimental, off by default; restart after changing.",
                target: .guestFile(path: ios16FramebufferMarker),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 16, minor: 6), cloudOS: .release(major: 26, minor: 1)),
            ),
            VPhonePatchDeclaration(
                identifier: ios16Surface,
                title: "iOS 16 lab IOSurface transport",
                summary: "Adapts the widened IOSurfaceRoot capability and allocation replies to iOS 16's layout through a UUID-checked, private runtime stub. Experimental, off by default; restart after changing.",
                target: .guestFile(path: ios16SurfaceMarker),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 16, minor: 6), cloudOS: .release(major: 26, minor: 1)),
            ),
            VPhonePatchDeclaration(
                identifier: ios16KeybaglessUI,
                title: "iOS 16 fresh keybag-less lab UI",
                summary: "Enables UI-only desktop testing while root verifies ephemeral storage and no persistent keybag. Does not unlock encrypted storage or provide passcode support. Requires desktop startup; experimental, off by default.",
                target: .guestFile(path: ios16KeybaglessUIMarker),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 16, minor: 6), cloudOS: .release(major: 26, minor: 1)),
            ),
            VPhonePatchDeclaration(
                identifier: ios16Touchscreen,
                title: "iOS 16 lab touchscreen service",
                summary: "Registers a built-in HID touchscreen when the lab has none and, with desktop startup, mirrors native backlight states to legacy HID. Experimental, off by default.",
                target: .guestFile(path: ios16TouchscreenMarker),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 16, minor: 6), cloudOS: .release(major: 26, minor: 1)),
            ),
            VPhonePatchDeclaration(
                identifier: ios16Desktop,
                title: "iOS 16 lab desktop startup",
                summary: "Skips unavailable media/widget/flashlight waits and keeps Setup mode off in the fresh lab's local shell state. Audio and widgets remain unavailable; no setup preference is persisted. Experimental, off by default.",
                target: .guestExecutable(path: "/System/Library/CoreServices/SpringBoard.app/SpringBoard"),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 16, minor: 6), cloudOS: .release(major: 26, minor: 1)),
            ),
            VPhonePatchDeclaration(
                identifier: ios16Keybag,
                title: "iOS 16 lab keybag init",
                summary: "Uses keybagd --init's native ephemeral-storage exit on the keybag-less cloudOS platform. Does not provision a keybag or enable passcodes. Experimental, off by default.",
                target: .guestExecutable(path: "/usr/libexec/keybagd"),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 16, minor: 6), cloudOS: .release(major: 26, minor: 1)),
            ),
            VPhonePatchDeclaration(
                identifier: ios16Migration,
                title: "iOS 16 lab startup migration wait",
                summary: "Skips the fresh lab's migration wait, clears the local shell sentinel and omits its measured PreBoard-only re-block. Does not migrate user data, persist migration completion or unlock the keybag. Experimental, off by default.",
                target: .guestExecutable(path: "/usr/libexec/backboardd"),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 16, minor: 6), cloudOS: .release(major: 26, minor: 1)),
            ),
            VPhonePatchDeclaration(
                identifier: ios16PortsLookup,
                title: "iOS 16 early Mach ports lookup",
                summary: "Adapts libsystem_kernel's registered-port lookup to cloudOS 26.1's three-descriptor reply before libxpc initializes. Pairs with the launchd registered-port bridge. Experimental, off by default.",
                target: .dyldSharedCache,
                applicability: VPhonePatchApplicability(iOSBase: .major(16), cloudOS: .release(major: 26, minor: 1)),
            ),
            VPhonePatchDeclaration(
                identifier: ios16MachPorts,
                title: "iOS 16 registered Mach ports",
                summary: "Translates legacy registered-port array RPCs to the fixed three-port protocol used by cloudOS 26.1. Experimental, off by default; restart after changing.",
                target: .guestExecutable(path: "/sbin/launchd"),
                applicability: VPhonePatchApplicability(iOSBase: .major(16)),
            ),
            VPhonePatchDeclaration(
                identifier: ios17Desktop,
                title: "iOS 17 desktop bring-up",
                summary: "Skips unavailable flashlight construction and synchronous widget discovery that stall SpringBoard on iOS 17 research guests. Widgets and flashlight are unavailable while selected. Experimental, off by default.",
                target: .guestExecutable(path: "/System/Library/CoreServices/SpringBoard.app/SpringBoard"),
                applicability: VPhonePatchApplicability(iOSBase: .major(17)),
            ),
            VPhonePatchDeclaration(
                identifier: homeViewEnvironmentService,
                title: "HomeView distance simulation service",
                summary: "Enables BreadBoard's native environment simulation service on retail HomeView 27.2 by opening only its internal-install gate. Preserves the service's client entitlement check and global build identity. Experimental, off by default; native near/far runtime validation is pending.",
                target: .dyldSharedCache,
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 27, minor: 2)),
            ),
            VPhonePatchDeclaration(
                identifier: visionOSMigrationProgress,
                title: "visionOS windowless migration progress",
                summary: "Runs the native migration jobs without constructing their Metal progress window. Applies only to the reviewed 27.2.1 executable and keeps migration state and results under the native migrator's control.",
                target: .guestExecutable(path: visionOSMigrationProgressPath),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 27, minor: 2)),
            ),
            VPhonePatchDeclaration(
                identifier: visionOSFramePacing,
                title: "visionOS virtual display frame pacing",
                summary: "Corrects V201's late-vsync rounding so the native 60 Hz compositor does not skip another whole period after each synchronous present. Preserves its display clock, rendering, frame submission and native signature metadata. Experimental visionOS26.4/26.4 research only, independently reversible and off by default.",
                target: .guestExecutable(path: visionOSFramePacingPath),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 26, minor: 4), cloudOS: .release(major: 26, minor: 4)),
            ),
            VPhonePatchDeclaration(
                identifier: bluetoothHCITransport,
                title: "Bluetooth raw-HCI transport",
                summary: "Makes bluetoothd use chipset 0 and carry raw HCI through the guest shim and vphoned to the host. At runtime the host synchronizes both Preboot Bluetooth address properties with the selected controller. A changed address takes effect on restart. Turning off hardware Bluetooth restores the VM address on the next synchronization. Requires explicit selection on an iPhone guest and excludes the Bonjour virtual controller.",
                target: .guestExecutable(path: bluetoothHCITransportPath),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 26, minor: 0)),
            ),
            VPhonePatchDeclaration(
                identifier: visionOSEnvironments,
                title: "visionOS native environments on VM",
                summary: "Enables only RealityEnvironment's native ShowEnvironmentsOnSimulator feature flag so ordinary environment assets are not marked unavailable solely because the headset is virtual. Journals and restores the original Enabled Boolean or absence while retaining other feature fields. Does not supply assets or certify background rendering; experimental visionOS26.4 research only.",
                target: .guestFile(path: visionOSEnvironmentsPath),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 26, minor: 4), cloudOS: .release(major: 26, minor: 4)),
            ),
            VPhonePatchDeclaration(
                identifier: visionOSSkipBuddy,
                title: "visionOS desktop preferences",
                summary: "Installs a System policy for a one-shot UID 501 helper that sets two native preferences on Data at boot: ForceNoBuddy, which skips the headset setup a VM cannot draw, and the headset camera plug-in in userexperiencemanagerd's PluginDenyList. SurfBoard shows its Home View only with both. Does not alter activation or account data and does not mark enrollment complete. Journals and restores only these keys.",
                target: .guestFile(path: visionOSSkipBuddyMarker),
                applicability: visionOSDisplayServices,
            ),
            VPhonePatchDeclaration(
                identifier: visionOSEnvironmentIPC,
                title: "visionOS environment service lookup",
                summary: "Enables only RealityEnvironment's observed lookup of com.apple.surfboard.environmentservice in the scoped launchd adapter, avoiding its nil-endpoint startup crash. Requires the UXM IPC adapter plus its independent root-owned marker, exact native app path/signing identity and validated audit token. Retains the native service's command checks; experimental visionOS26.4 research only.",
                target: .guestFile(path: visionOSEnvironmentIPCMarker),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 26, minor: 4), cloudOS: .release(major: 26, minor: 4)),
            ),
            VPhonePatchDeclaration(
                identifier: visionOSWakeboardSystemIPC,
                title: "visionOS wakeboard system lookup",
                summary: "Enables only backboardd's observed lookup of the native com.apple.wakeboardd.system endpoint in the scoped launchd adapter. Requires the UXM IPC adapter plus its independent root-owned marker, exact caller path/signing identity and validated audit token. Retains wakeboardd's per-command entitlement checks; experimental visionOS26.4 research, native Home and Settings were observed in the documented manually configured VM.",
                target: .guestFile(path: visionOSWakeboardSystemIPCMarker),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 26, minor: 4), cloudOS: .release(major: 26, minor: 4)),
            ),
            VPhonePatchDeclaration(
                identifier: visionOSHMDPresentableIPC,
                title: "visionOS HMD presentable lookup",
                summary: "Enables only backboardd's observed lookup of com.apple.wakeboard.hmdpresentable.owner in the scoped launchd adapter. Requires the UXM IPC adapter plus its independent root-owned marker, exact caller path/signing identity and validated audit token. Experimental visionOS research on the reviewed OS pairs.",
                target: .guestFile(path: visionOSHMDPresentableIPCMarker),
                applicability: visionOSDisplayServices,
            ),
            VPhonePatchDeclaration(
                identifier: visionOSHMDSystemSetterIPC,
                title: "visionOS HMD system setter lookup",
                summary: "Enables only backboardd's native lookup of com.apple.wakeboard.hmdsystemsetter in the scoped launchd adapter. Requires the UXM IPC adapter plus its independent root-owned marker, exact caller path/signing identity and validated audit token. Selected from the native RS call chain and exercised in the documented UI checkpoint.",
                target: .guestFile(path: visionOSHMDSystemSetterIPCMarker),
                applicability: visionOSDisplayServices,
            ),
            VPhonePatchDeclaration(
                identifier: visionOSHMDPropertiesIPC,
                title: "visionOS HMD properties lookup",
                summary: "Enables only backboardd's observed lookup of com.apple.wakeboard.hmdproperties in the scoped launchd adapter. Requires the UXM IPC adapter plus both root-owned markers, exact caller path/signing identity and validated audit token. Experimental visionOS research on the reviewed OS pairs.",
                target: .guestFile(path: visionOSHMDPropertiesIPCMarker),
                applicability: visionOSDisplayServices,
            ),
            VPhonePatchDeclaration(
                identifier: visionOSUXMIPC,
                title: "visionOS UXM service lookups",
                summary: "Loads a scoped launchd adapter for the PCC sandbox's missing UXM/Polaris service rules. Requires exact caller path, signing identity, audit token and root-owned marker; permits only the two observed native service lookups and forwards other checks unchanged. Experimental visionOS research on the reviewed OS pairs.",
                target: .guestExecutable(path: "/sbin/launchd"),
                applicability: visionOSDisplayServices,
            ),
            VPhonePatchDeclaration(
                identifier: visionOSVirtualProduct,
                title: "visionOS virtual display product",
                summary: "Replaces only the generic virtual iPhone product token with visionOS's native virtual V201 token, selecting wakeboardd's IOMobileFramebuffer display path. Keeps RealityDevice14,1 identity and paravirtual hardware; experimental and reversible through the Preboot repair backup.",
                target: .prebootDeviceTree,
                applicability: VPhonePatchApplicability(
                    iOSBase: .oneOf([.release(major: 26, minor: 4), .release(major: 27, minor: 2)]),
                    cloudOS: .oneOf([.release(major: 26, minor: 4), .release(major: 27, minor: 2)]),
                ),
            ),
            VPhonePatchDeclaration(
                identifier: visionOSLegacyUXM,
                title: "visionOS legacy UXM transport",
                summary: "Diagnostic trial selecting BoundaryManagerLegacy by disabling UXMSharedMemoryBlackboard and UXMShim. Native ClientSession users abort in this mode, so it is incompatible with the full interface. Journals and restores only Enabled and DevelopmentPhase fields; keep off for normal UI experiments.",
                target: .guestFile(path: "/System/Library/FeatureFlags/Domain/UserExperienceManagerFeatures.plist"),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 26, minor: 4), cloudOS: .release(major: 26, minor: 4)),
            ),
            VPhonePatchDeclaration(
                identifier: visionOSNonfatalServices,
                title: "visionOS headless service exits",
                summary: "Reversibly removes panic-on-crash policies from four headset service jobs while retaining their launch configuration. Headless visionOS research only; does not supply missing hardware or repair the services.",
                target: .guestFile(path: "/System/Library/xpc/launchd.plist"),
                applicability: VPhonePatchApplicability(iOSBase: .oneOf([
                    .release(major: 26, minor: 4),
                    .release(major: 27, minor: 2),
                ])),
            ),
            VPhonePatchDeclaration(
                identifier: homePodCryptexClass,
                title: "Native Cryptex product class",
                summary: "Sets the research kernel's Cryptex product class to the native tvOS/HomePod or visionOS value so signed developer images pass Image4 equality validation. Changes only /product/cryptex1-product-class; preserves the global product token.",
                target: .prebootDeviceTree,
                applicability: ios27,
            ),
            VPhonePatchDeclaration(
                identifier: homeViewProfileLookup,
                title: "HomeView guest profile keybag access",
                summary: "Adds only the native Keybag/UserManager Mach service lookup to userprofilesd's temporary sandbox so its guest-profile request can reach the service on the older research kernel. Preserves authorization checks and original entitlements; reversible from backup.",
                target: .guestExecutable(path: "/System/Library/PrivateFrameworks/UserProfilesDaemon.framework/Support/userprofilesd"),
                applicability: homeViewServices,
            ),
            VPhonePatchDeclaration(
                identifier: homeViewDisplayLookups,
                title: "HomeView shell display access",
                summary: "Adds backboard/frontboard and Metal compiler lookups to BreadBoard, plus IconServices on 27.3. Preserves its existing entitlements and keeps an executable backup for deselection.",
                target: .guestExecutable(path: "/System/Library/CoreServices/BreadBoard.app/BreadBoard"),
                applicability: homeViewServices,
            ),
            VPhonePatchDeclaration(
                identifier: homeViewNetwork,
                title: "HomeView wired connectivity",
                summary: "Lets BreadBoard observe the VM's network path when there is no Wi-Fi radio. The indicator follows connection changes.",
                target: .guestExecutable(path: "/System/Library/CoreServices/BreadBoard.app/BreadBoard"),
                applicability: VPhonePatchApplicability(iOSBase: FirmwareGuestDisplayPatchSet.homeView273, cloudOS: .release(major: 26, minor: 4)),
            ),
            VPhonePatchDeclaration(
                identifier: homeViewWidgetFallback,
                title: "HomeView widget fallback",
                summary: "Uses the single-widget layout and a local Calendar Month tile on the guest app grid.",
                target: .guestExecutable(path: "/System/Library/CoreServices/BreadBoard.app/BreadBoard"),
                applicability: VPhonePatchApplicability(iOSBase: FirmwareGuestDisplayPatchSet.homeView273, cloudOS: .release(major: 26, minor: 4)),
            ),
            VPhonePatchDeclaration(
                identifier: homeViewHomeGesture,
                title: "HomeView app dismissal",
                summary: "Routes bottom-edge swipes to HomeView’s app dismissal gesture while an app is in the foreground.",
                target: .guestExecutable(path: "/System/Library/CoreServices/BreadBoard.app/BreadBoard"),
                applicability: VPhonePatchApplicability(iOSBase: FirmwareGuestDisplayPatchSet.homeView273, cloudOS: .release(major: 26, minor: 4)),
            ),
            VPhonePatchDeclaration(
                identifier: homeViewCampoDisplay,
                title: "HomeView Siri display access",
                summary: "Lets the Siri AI app initialize its display using Campo’s backboard and frontboard services on HomeView 27.3.",
                target: .guestExecutable(path: "/Applications/Siri AI.app/Siri AI"),
                applicability: VPhonePatchApplicability(iOSBase: FirmwareGuestDisplayPatchSet.homeView273, cloudOS: .release(major: 26, minor: 4)),
            ),
            VPhonePatchDeclaration(
                identifier: homeViewSetupBypass,
                title: "HomeView setup bypass",
                summary: "Sets the native SetupAssistant ForceNoBuddy preference as mobile, with a key-level journal restored when disabled. Account, activation and HomeKit state remain native. Off by default; takes effect at boot.",
                target: .guestFile(path: homeViewSetupPath),
                applicability: ios27,
            ),
            VPhonePatchDeclaration(
                identifier: homePodAdHocInstall,
                title: "HomePod local app signatures",
                summary: "Ports the existing MIS signature-option adapter to HomePod installd so locally signed research apps install without the provisioning service HomePod does not ship. Keeps MIS's native signature validation and returned metadata; no device identity or profile scope hooks.",
                target: .guestExecutable(path: "/usr/libexec/installd"),
                applicability: ios27,
            ),
            VPhonePatchDeclaration(
                identifier: homePodCryptexStaging,
                title: "Developer image staging",
                summary: "Lets HomePod 27, Apple TV 4K and Vision Pro cryptexd stage and activate developer images on the research guest: accepts unsupported protection classes, uses until-reboot DDI lifetime, and tolerates the research SEP's unavailable digest storage only for the verified DDI. Retains Apple personalization, signature, root-hash and trust-cache checks.",
                target: .guestExecutable(path: "/usr/libexec/cryptexd"),
                applicability: ios27,
            ),
            VPhonePatchDeclaration(
                identifier: homePodOTAUserland,
                title: "HomePod userland from OTA",
                summary: "Research: replaces the restored HomePod mini System volume with its full 27.2 or later OTA, retaining the HomePod restore identity and cloudOS boot chain. The staged payload is verified before installation.",
                target: .guestFile(path: "/"),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 27, minor: 2)),
            ),
            VPhonePatchDeclaration(
                identifier: homePodSoundGlow,
                title: "HomePod Sound Glow",
                summary: "Enables the native HomePod 27.2 media display through a process-local accessory setting adapter. Requires vphoned and the donor-driven HomePod top cap; keeps the original product token.",
                target: .guestFile(path: "/usr/share/vphone/HomePodSoundGlow.plist"),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 27, minor: 2)),
            ),
            VPhonePatchDeclaration(
                identifier: otaUserland,
                title: "Full OTA system update",
                summary: "Experimental: replaces the System volume from a staged full OTA, retaining Data, xART, NVRAM and SEPStorage. Requires a stopped disk/SEP/NVRAM snapshot and a prepared target; installs the target kernelcache and TXM in the same transaction. Use fw ota to verify migration and roll back.",
                target: .guestFile(path: "/"),
                applicability: ios27,
            ),
            VPhonePatchDeclaration(
                identifier: tvTPRO,
                title: "TV TPRO feature detection",
                summary: "Plain-arm64 TVOS compatibility: stops standalone and cached dyld enabling cloudOS-advertised hardware TPRO and pager modes, preserving page-in linking and all fixups.",
                target: .guestExecutable(path: "/usr/lib/dyld"),
                applicability: VPhonePatchApplicability(iOSBase: .major(26)),
            ),
            VPhonePatchDeclaration(
                identifier: tvLegacySetup,
                title: "Legacy TV setup (research)",
                summary: "Research fallback: selects the legacy TVSetup app in tvOS 27.2 by disabling TVSetupV2 and TVSetupV2HW. Off in every preset; disabling restores the original flags and the new Setup flow.",
                target: .guestFile(path: "/" + CustomFirmwareTVSetup.relativePath),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 27, minor: 2)),
            ),
            VPhonePatchDeclaration(
                identifier: tvLocalActivation,
                title: "TV local activation",
                summary: "Uses mobileactivationd’s existing local activation path for the tvOS 27.2 research guest, allowing the native Setup assistant to proceed without an Apple activation record.",
                target: .guestExecutable(path: "/usr/libexec/mobileactivationd"),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 27, minor: 2)),
            ),
            VPhonePatchDeclaration(
                identifier: tvSetupFocus,
                title: "TV setup button focus",
                summary: "Uses native TV button-focus policy in the new tvOS 27.2 Setup window, so Consumer Select works without indirect-touch activity, including after idle. Preserves explicit focus overrides, eligibility and all Setup readiness checks.",
                target: .guestExecutable(path: "/Applications/Setup.app/Setup"),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 27, minor: 2)),
            ),
            VPhonePatchDeclaration(
                identifier: tvSetupDisplayLookup,
                title: "TV setup display connection",
                summary: "Lets tvOS 27.2 SetupBackground look up PineBoardServices on the cloudOS kernel. Without this one sandbox exception, its display-state request times out and setup stays black.",
                target: .guestEntitlements(path: "/Applications/SetupBackground.app/SetupBackground"),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 27, minor: 2)),
            ),
            VPhonePatchDeclaration(
                identifier: tvOTAUserland,
                title: "Apple TV 4K userland from OTA",
                summary: "Research: replaces the System volume with the arm64e tvOS userland staged in the VM's OTAUserland folder, extracted with aa so ownership, modes, flags and compression survive.",
                target: .guestFile(path: "/"),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 26, minor: 0)),
            ),
            VPhonePatchDeclaration(
                identifier: virtualBluetooth,
                title: "Virtual Bluetooth",
                summary: "Turns on the feature flag that lets bluetoothd establish LE connections between guests over its Bonjour virtual controller.",
                target: .guestFile(path: "/" + CustomFirmwareBluetoothVirtualController.relativePath),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 26, minor: 0)),
            ),
            VPhonePatchDeclaration(
                identifier: locationdCohorting,
                title: "locationd startup stability",
                summary: "Uses independent location silos to avoid iOS 27 startup crashes and queue hangs on the research guest.",
                target: .guestFile(path: "/" + CustomFirmwareLocationdCohorting.relativePath),
                applicability: ios27,
            ),
            VPhonePatchDeclaration(
                identifier: jetsamDisableAllowed,
                title: "Disabled services stay off",
                summary: """
                Removes the iOS 27 jetsam property that makes launchd load some daemons whatever \
                its disabled list says. Without it the trimmed service profile and the OTA block \
                do not hold on a guest that presents its board.
                """,
                target: .guestFile(path: "/" + CustomFirmwareJetsamDisableAllowed.directory),
                applicability: ios27,
            ),

            // MARK: Shared Cache Policy

            VPhonePatchDeclaration(
                identifier: glesBlitOrientation,
                title: "GLES framebuffer blit orientation",
                summary: """
                Makes internal framebuffer copies use the renderer's viewport origin \
                even when the paravirtual GPU drops attachment Y inversion. Discovers \
                the position submissions and framebuffer dimensions from the binary; \
                ordinary draws, caller buffers and source texture coordinates stay intact.
                """,
                target: .dyldSharedCache,
                applicability: VPhonePatchApplicability(cloudOS: .release(major: 26, minor: 4)),
            ),

            // Depth conversion and its cache dependencies are not tied to an
            // OS release. Their patchers verify the actual binary semantics;
            // unsupported layouts skip a new pair before any writes. Existing
            // paired state is preserved when its upgrade cannot be completed.
            VPhonePatchDeclaration(
                identifier: glesDepthClip,
                title: "GLES signed depth clipping",
                summary: """
                Converts GLES vertex positions and renderer depth endpoints together so \
                the paravirtual Metal path preserves OpenGL's signed clip volume and \
                glDepthRange. Versions the configured compiler plugin's shader cache. \
                Native Metal shaders and viewport calls are unchanged.
                """,
                target: .dyldSharedCache,
            ),

            VPhonePatchDeclaration(
                identifier: metalCacheReuseKey,
                title: "Metal cache version validation",
                summary: """
                Keeps the cache-key check when FS_CACHE_REUSE_ON_REBOOT permits reuse across \
                boots. A compiler identity change still invalidates old shader output; \
                cache reuse with the same identity and the opt-out path remain intact.
                """,
                target: .dyldSharedCache,
            ),
            VPhonePatchDeclaration(
                identifier: glesPointDraw,
                title: "GLES point draw submission",
                summary: """
                Keeps valid point draws from being discarded because the paravirtual device \
                reports no pipeline usage flags. The vertex shader's point-size output \
                continues to determine rasterization. Changes only the four reflected \
                point-size checks in AppleMetalGLRenderer; other draw guards remain active.
                """,
                target: .dyldSharedCache,
                applicability: VPhonePatchApplicability(
                    cloudOS: .release(major: 26, minor: 4),
                ),
            ),
            VPhonePatchDeclaration(
                identifier: glesPrimitiveRestart,
                title: "GLES primitive restart semantics",
                summary: """
                Expands indexed line and triangle strips through GLEngine when primitive \
                restart is disabled, so a valid maximum index is not discarded by Metal. \
                Restart-enabled and other draws retain their normal renderer path. Requires \
                the paravirtual GPU restart-command suppression and GLES vertex ID format \
                correction. The fallback copies vertex data on the CPU.
                """,
                target: .dyldSharedCache,
                applicability: VPhonePatchApplicability(
                    cloudOS: .release(major: 26, minor: 4),
                ),
            ),
            VPhonePatchDeclaration(
                identifier: metalVertexIDFormat,
                title: "GLES vertex ID format",
                summary: """
                Serializes Metal's legacy vertex and instance ID attribute formats as UInt \
                for the paravirtual GPU. The original private formats make the host compiler \
                fail while cloning the vertex descriptor. Other attribute formats, the \
                original descriptor and shader code are unchanged.
                """,
                target: .dyldSharedCache,
                applicability: VPhonePatchApplicability(
                    cloudOS: .release(major: 26, minor: 4),
                ),
            ),
            VPhonePatchDeclaration(
                identifier: "dyld-boot-maxslide",
                title: "Shared cache max slide",
                summary: """
                Zeroes the shared cache's maximum slide. A 27 userland otherwise computes a slide \
                the patched cache cannot satisfy.
                """,
                target: .dyldSharedCache,
                applicability: ios27,
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "dyld-boot-lsd_embedded_reg",
                title: "lsd registration entitlement",
                summary: "Lets lsd register the guest's embedded app bundles.",
                target: .dyldSharedCache,
                applicability: ios27,
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "dyld-boot-xpc_lwcr",
                title: "XPC lightweight code requirements",
                summary: "Stops XPC refusing a peer whose lightweight code requirement no longer matches.",
                target: .dyldSharedCache,
                applicability: ios27,
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "dyld-boot-lockdown_mode",
                title: "Lockdown mode sysctl gate",
                summary: "Stops a failed lockdown-mode sysctl read being treated as an error.",
                target: .dyldSharedCache,
                applicability: ios27,
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: textRecognitionANE,
                title: "Accurate text recognition",
                summary: """
                Runs TextRecognition's E5 text detection and recognition models on the CPU, compiled \
                from the host's copies of the same models, which are added beside the firmware's. A \
                guest has no Neural Engine, so TextRecognition otherwise picks a CPU detector the \
                iPhone firmware has no weights for, and accurate recognition fails. Each app compiles \
                the models once, on its first accurate request. Not needed, and reported so with the \
                reason, when the guest's device tree has a Neural Engine or its system has no \
                TextRecognition or no E5 models.
                """,
                target: .dyldSharedCache,
            ),
            VPhonePatchDeclaration(
                identifier: afscLZ4Fallback,
                title: "AppleFSCompression LZ4 decmpfs fallback",
                summary: """
                Routes decmpfs compression types 15 and 16 (LZ4 inline xattr and resource-fork chunks, \
                requested by iOS 27 SplashBoard for app snapshots) in CreateStreamCompressorQueueWithOptions \
                to AppleFSCompression's built-in default type 8 (LZVN, or type 7 inline). 26.x and 18.x \
                kernels register only types 3, 4 and 7..14 and return EIO when opening type 15 or 16 files; \
                27.x kernels register types 15 and 16 natively and skip this patch.
                """,
                target: .dyldSharedCache,
                applicability: VPhonePatchApplicability(
                    iOSBase: .atLeast(major: 27, minor: 0),
                    cloudOS: .oneOf([.major(26), .major(18)]),
                ),
            ),
            VPhonePatchDeclaration(
                identifier: "dyld-exp-mis_trust_auth",
                title: "MIS online authorization",
                summary: """
                Accepts a provisioning profile that wants online authorization, by short-circuiting \
                the check in the shared cache. Off by default: libmisfix.dylib already declines the \
                same check from userspace in installd, misagent and SpringBoard, and editing the \
                cache for it stops an iOS 27 guest booting. Not offered on iOS 27.
                """,
                target: .dyldSharedCache,
                applicability: misTrustAuthBases,
            ),

            VPhonePatchDeclaration(
                identifier: settingsRootRows,
                title: "Hide selected Settings root rows",
                summary: "Hides Apple Account, Game Center, iCloud and Wallet on reviewed 24A435 Preferences. Does not hide Indexing or Software Update. Other binary revisions are refused.",
                target: .guestExecutable(path: "/Applications/Preferences.app/Preferences"),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 27, minor: 0)),
            ),

            VPhonePatchDeclaration(
                identifier: settingsSoftwareUpdate,
                title: "Hide Software Update in Settings",
                summary: "Hides the General Software Update row in reviewed 24A435 GeneralSettingsUI. Uses cache-page re-attestation and the normal undo log; other image UUIDs are refused.",
                target: .dyldSharedCache,
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 27, minor: 0)),
            ),

            // MARK: System Daemons

            VPhonePatchDeclaration(
                identifier: arm64eX1DyldBootstrap,
                title: "ARM64E_X1 dyld bootstrap",
                summary: "Lowers X1 instructions in dyld so launchd can install the host exception handler that translates later faults on demand.",
                target: .guestExecutable(path: "/usr/lib/dyld"),
                applicability: ios27,
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: arm64eX1CacheBootstrap,
                title: "ARM64E_X1 cache bootstrap",
                summary: "Lowers only libSystem's pre-constructor X1 code so launchd can install the global on-demand instruction handler.",
                target: .dyldSharedCache,
                applicability: ios27,
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: arm64eX1CacheRemaining,
                title: "ARM64E_X1 cache lowering",
                summary: "Lowers X1 instructions in every other shared-cache image ahead of time, so apps and extensions do not queue on launchd's on-demand handler until FrontBoard's watchdog kills them.",
                target: .dyldSharedCache,
                applicability: ios27,
            ),
            VPhonePatchDeclaration(
                identifier: arm64eX1LaunchdBootstrap,
                title: "ARM64E_X1 launchd bootstrap",
                summary: "Lowers PID 1 itself so its injected on-demand instruction handler can become active for the rest of userland.",
                target: .guestExecutable(path: "/sbin/launchd"),
                applicability: ios27,
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: arm64eX1FsckBootstrap,
                title: "ARM64E_X1 fsck bootstrap",
                summary: "Lowers the boot fsck wrapper so its forked checker does not inherit runtime-modified signed pages.",
                target: .guestExecutable(path: "/sbin/fsck"),
                applicability: ios27,
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: arm64eX1MountBootstrap,
                title: "ARM64E_X1 mount bootstrap",
                summary: "Lowers the boot mount wrapper so its forked mount helpers do not inherit runtime-modified signed pages.",
                target: .guestExecutable(path: "/sbin/mount"),
                applicability: ios27,
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: arm64eX1HomePopAccessibility,
                title: "ARM64E_X1 HomePop accessibility",
                summary: """
                Lowers the standalone HomePop accessibility plug-in before UIKit loads it. \
                Its X1 instructions are outside the shared cache and can fault in app processes.
                """,
                target: .guestExecutable(path: "/" + homePopAccessibilityExecutablePath),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 27, minor: 1)),
            ),
            VPhonePatchDeclaration(
                identifier: arm64eX1CIBarcode,
                title: "ARM64E_X1 barcode filters",
                summary: """
                Lowers the standalone CIBarcode plug-in before apps load its barcode filters. \
                This image is outside the shared cache, so whole-cache lowering cannot prevent \
                its remaining X1 instruction faults.
                """,
                target: .guestExecutable(path: "/" + ciBarcodeExecutablePath),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 27, minor: 1)),
            ),

            VPhonePatchDeclaration(
                identifier: "system-seputil-boot-gigalocker_uuid",
                title: "seputil Gigalocker UUID",
                summary: "Points seputil at the renamed Gigalocker so key material resolves.",
                target: .guestExecutable(path: "/usr/libexec/seputil"),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "system-diskimagesiod-cfw-is_mount_complete",
                title: "diskimagesiod mount completion",
                summary: "Reports the personalised developer image as mounted on a 27 userland.",
                target: .guestExecutable(path: "/usr/libexec/diskimagesiod"),
                applicability: ios27,
            ),
            VPhonePatchDeclaration(
                identifier: CustomFirmwareRemotePairing.patchID,
                title: "Pairing from guest apps",
                summary: "Allows apps inside the guest to connect to its pairing control channel and tunnels.",
                target: .guestExecutable(path: "/usr/libexec/remotepairingdeviced"),
                applicability: VPhonePatchApplicability(iOSBase: .oneOf([.major(17), .major(18), .major(26), .major(27)])),
            ),
            VPhonePatchDeclaration(
                identifier: "system-launchd_cache_loader-boot-unsecure_cache_gate",
                title: "launchd cache loader gate",
                summary: "Lets the launchd cache loader accept the patched, unsealed cache.",
                target: .guestExecutable(path: "/usr/libexec/launchd_cache_loader"),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "system-mobileactivationd-boot-should_hactivate",
                title: "mobileactivationd activation",
                summary: "Reports the device activated, so the guest reaches the home screen.",
                target: .guestExecutable(path: "/usr/libexec/mobileactivationd"),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "system-launchd-boot-jetsam_panic_guard_bypass",
                title: "launchd jetsam panic guard",
                summary: "Stops launchd panicking when jetsam reaps a process the VM needs.",
                target: .guestExecutable(path: "/sbin/launchd"),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "system-debugserver-cfw-install",
                title: "debugserver",
                summary: "Installs a debugserver that can attach in the guest.",
                target: .guestFile(path: "/usr/bin/debugserver"),
            ),
            VPhonePatchDeclaration(
                identifier: "system-campo-cfw-entitlements",
                title: "Campo entitlements",
                summary: "Widens Campo's entitlements so the 27 setup assistant completes.",
                target: .guestEntitlements(path: "/System/Library/PrivateFrameworks/Campo.framework/Campo"),
                applicability: ios27,
            ),

            VPhonePatchDeclaration(
                identifier: installCoordinationPersona,
                title: "Xcode installation persona lookup",
                summary: "Allows only the CoreDevice installation proxy to look up UserManager through launchd on the hybrid guest. HomePod uses a dedicated tvOS adapter with the same audit-token checks, independently of the iPhone environment.",
                target: .guestFile(path: installCoordinationPersonaMarker),
                applicability: ios27,
            ),
            VPhonePatchDeclaration(
                identifier: backboardWirelessPerception,
                title: "Backboard WirelessPerception lookup",
                summary: "Allows backboardd to look up com.apple.wirelessperception.session through launchd on an iOS 27.3+ userland over a cloudOS 26.x kernel.",
                target: .guestFile(path: backboardWirelessPerceptionMarker),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 27, minor: 3), cloudOS: .major(26)),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: metalCacheReuse,
                title: "Keep Metal shader caches",
                summary: """
                Has SystemHook request FS_CACHE_REUSE_ON_REBOOT=1 at process startup, \
                allowing Metal's guest shader caches to survive a reboot and reducing \
                repeated shader compilation. An explicit environment setting takes precedence.
                """,
                target: .guestFile(path: metalCacheReuseMarker),
            ),
            VPhonePatchDeclaration(
                identifier: glesUpperLeft,
                title: "GLES drawable orientation",
                summary: """
                Selects AppleMetalGLRenderer's UPPER_LEFT viewport and scissor path at \
                process startup because the paravirtual GPU does not preserve IOSurface \
                attachment yInvert, which reverses GLES screen output. An explicit \
                environment setting takes precedence.
                """,
                target: .guestFile(path: glesUpperLeftMarker),
                applicability: VPhonePatchApplicability(
                    cloudOS: .release(major: 26, minor: 4),
                ),
            ),
            VPhonePatchDeclaration(
                identifier: ios17Wallpaper,
                title: "iOS 17 stock wallpaper assets",
                summary: "Transcodes the stock layered wallpaper's HEIC images to PNG using the host decoder so iOS 17 can render its original wallpaper.",
                target: .guestFile(path: ios17WallpaperPath),
                applicability: VPhonePatchApplicability(
                    iOSBase: .release(major: 17, minor: 7), cloudOS: .release(major: 26, minor: 1),
                ),
            ),
            VPhonePatchDeclaration(
                identifier: ios18GPUTransport,
                title: "Legacy iOS GPU transport",
                summary: """
                Gives iOS 18.6 guests and iOS 17.7 guests on iPhone SE 3 and iPhone 15 a Metal device with cloudOS 26.1. \
                Firmware preparation stages the cloudOS 18.6 paravirtual GPU driver. SystemHook \
                translates the IOGPU calls and the iOS 17 completion records. Switching it on or off \
                requires preparing the matching driver again before CFW installation.
                """,
                target: .guestFile(path: ios18GPUTransportMarker),
                applicability: VPhonePatchApplicability(
                    iOSBase: .oneOf([.release(major: 17, minor: 7), .release(major: 18, minor: 6)]),
                    cloudOS: .release(major: 26, minor: 1),
                ),
            ),
            VPhonePatchDeclaration(
                identifier: ios17AstronomyBackground,
                title: "iOS 17 Astronomy background",
                summary: "Corrects the Astronomy wallpaper background on iPhone SE 3 when iOS 17.7 runs on cloudOS 26.1.",
                target: .guestFile(path: ios17AstronomyBackgroundMarker),
                applicability: VPhonePatchApplicability(
                    iOSBase: .release(major: 17, minor: 7), cloudOS: .release(major: 26, minor: 1),
                ),
            ),
            VPhonePatchDeclaration(
                identifier: ios18SafariSoftwareRendering,
                title: "iOS 18 Safari software rendering",
                summary: "Uses software backing stores and disables local and GPU-process 2D Canvas acceleration in MobileSafari on iOS 18.6 with cloudOS 26.1.",
                target: .guestFile(path: ios18SafariSoftwareRenderingMarker),
                applicability: VPhonePatchApplicability(
                    iOSBase: .release(major: 18, minor: 6),
                    cloudOS: .release(major: 26, minor: 1),
                ),
            ),

            // MARK: Guest Payload

            VPhonePatchDeclaration(
                identifier: "system-gigalocker-boot-rename",
                title: "Gigalocker rename",
                summary: "Renames the data volume's Gigalocker so the guest recreates it.",
                target: .guestFile(path: "/private/var/Gigalocker"),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: "system-extensions-boot-gpu_bundle",
                title: "GPU driver bundle",
                summary: "Installs the GPU bundle the virtual display needs.",
                target: .guestFile(path: "/System/Library/Extensions"),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: paravirtGPUIndexOffset,
                title: "GPU heap index buffers",
                summary: """
                Makes the paravirtual GPU driver send every indexed draw with 64-bit offsets. Its \
                compact command keeps an index buffer's heap offset in 16 bits, so meshes whose \
                indices sit 64 KiB or more into an MTLHeap (Unity games) draw with another \
                mesh's indices.
                """,
                target: .guestExecutable(path: "/\(paravirtGPUDriverPath)"),
                applicability: VPhonePatchApplicability(cloudOS: .release(major: 26, minor: 4)),
            ),
            VPhonePatchDeclaration(
                identifier: paravirtGPUPrimitiveRestart,
                title: "GPU primitive restart",
                summary: """
                Stops the paravirtual GPU driver sending the primitive restart override OpenGL ES \
                sets before its draws. The host checks its restart index as if it were a viewport \
                index and fails the whole command buffer, so nothing an OpenGL ES app draws appears.
                """,
                target: .guestExecutable(path: "/\(paravirtGPUDriverPath)"),
                applicability: VPhonePatchApplicability(cloudOS: .release(major: 26, minor: 4)),
            ),
            VPhonePatchDeclaration(
                identifier: paravirtGPUCompilerCache,
                title: "GPU compiler cache identity",
                summary: """
                Derives the paravirtual GPU shader-cache namespace from the installed compiler \
                plugin, so a plugin update compiles fresh shaders while unchanged plugins keep \
                their warm cache. Replaces only the compiler identity seed used by setupCompiler; \
                existing caches are retained.
                """,
                target: .guestExecutable(path: "/\(paravirtGPUDriverPath)"),
            ),
            VPhonePatchDeclaration(
                identifier: "system-vphoned-boot-install",
                title: "vphoned",
                summary: "Installs the guest daemon the host talks to over VSOCK.",
                target: .guestFile(path: "/usr/local/bin/vphoned"),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: homePodTopCap,
                title: "HomePod top cap",
                summary: "Stages the donor MiniDisplay geometry for vphoned's virtual HomePod LED display and volume buttons, with a SoundBoard-only shim for its reserved HID class identity.",
                target: .guestFile(path: homePodDisplayPath),
            ),
            VPhonePatchDeclaration(
                identifier: homePodSetupBypass,
                title: "HomePod setup completion",
                summary: "Completes the donor's local AudioAccessory setup state as mobile, prepares SetupAssistant's native launch sentinel and lets SoundBoard initialize its post-setup services. Turning it off restores the prior completion flags at the next boot. Does not provision accounts, activation or a HomeKit home.",
                target: .guestFile(path: homePodSetupPath),
                // 26.5 has the same AudioAccessory gate and SetupAssistant
                // exports; the helper refuses if one is missing.
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 26, minor: 5)),
            ),
            VPhonePatchDeclaration(
                identifier: homePodAirPlayVM,
                title: "HomePod AirPlay on a VM",
                summary: "Sets AirPlay's own virtual-machine override (useWiFiAndAWDLOnVirtualMachine in mobile's com.apple.airplay) through the HomePod helper, so AirPlay keeps discovery and its own endpoint and a Mac or iPhone can play to the guest. Turning it off restores the prior value at the next boot.",
                target: .guestFile(path: homePodAirPlayVMPath),
                applicability: VPhonePatchApplicability(iOSBase: .release(major: 26, minor: 5)),
            ),
            VPhonePatchDeclaration(
                identifier: homePodSiriSpeech,
                title: "HomePod native Siri speech",
                summary: "Enables the HomePod guest's output-only auxiliary audio session on native Siri speech events, using the existing SoundBoard adapter. Requires vphoned, the HomePod top cap and virtio sound. Turning it off removes only this policy. The native branch is verified; repair playback remains pending runtime validation.",
                target: .guestFile(path: homePodSiriSpeechPath),
                applicability: VPhonePatchApplicability(iOSBase: .major(27)),
            ),
            VPhonePatchDeclaration(
                identifier: homePodWelcome,
                title: "HomePod first-boot welcome",
                summary: "Enables a guest-owned, one-time welcome after HomePod setup, display and audio services become ready. Requires vphoned, the HomePod top cap, local setup completion, virtio sound and native Siri speech. Turning it off removes the policy and preserves the guest's once-only state. Native welcome playback remains pending runtime validation.",
                target: .guestFile(path: homePodWelcomePath),
                applicability: VPhonePatchApplicability(iOSBase: .major(27)),
            ),
            VPhonePatchDeclaration(
                identifier: "system-launchdaemons-boot-environment",
                title: "Guest environment",
                summary: """
                Installs the launchd environment and plists the guest tools read, and the hooks \
                launchd and SystemHook insert at spawn. Among them is libmisfix.dylib, inserted \
                into installd, misagent and SpringBoard, which lets Xcode install and launch an \
                app signed for someone else's team, or ad hoc, without writing the shared cache, \
                and into lockdownd and remoted, which tell the host a configured UDID. It also \
                ships libhapticsfix.dylib, which SystemHook loads into SpringBoard so UIKit's \
                feedback engine takes the no-haptics path instead of crashing on the VM's absent \
                haptic hardware, libbatteryhealthfix.dylib, inserted into Settings, which gives \
                the virtual battery the health record Battery Health waits for, and \
                libdevicehubfix.dylib, inserted into cryptexd, which then stages the iOS 27 \
                developer disk image, into the image's dtremotedisplayd and dtdeviceinfod, \
                which then report the media stream features and the screen mask Xcode's \
                DeviceHub needs to show the screen, and into avconferenced, where a stream \
                split into bands would otherwise deadlock the host GPU. \
                libdevicename.dylib, inserted into configd and lockdownd, does nothing until \
                vphoned stores a device name (the host sends the VM's name); then configd \
                publishes that name and lockdownd refuses to rename the device.
                """,
                target: .guestFile(path: "/Library/LaunchDaemons"),
                bootEssential: true,
            ),

            // MARK: Account prompts

            VPhonePatchDeclaration(
                identifier: followUpGroups,
                title: "Hide Settings follow-up groups",
                summary: "Installs libprefsfix.dylib, loaded by SystemHook into Settings. Hides the CoreFollowUp groups: Apple Account suggestions, services included with purchase, AppleCare, More for Your iPhone and Screen Time updates. Removing the library shows them again on the next Settings launch.",
                target: .guestFile(path: "/usr/lib/libprefsfix.dylib"),
            ),

            VPhonePatchDeclaration(
                identifier: signInSheets,
                title: "Suppress sign-in sheets",
                summary: "Installs libsigninfix.dylib, loaded by SystemHook into every app. Drops Apple Account, iCloud, Game Center and Media & Purchases sign-in sheets; account daemons are untouched. Removing the library restores the sheets on the next app launch.",
                target: .guestFile(path: "/usr/lib/libsigninfix.dylib"),
            ),

            VPhonePatchDeclaration(
                identifier: videoDecoderFlow,
                title: "PV video decoder flow",
                summary: "Keeps pixel-buffer requests moving during frame-output backpressure in videocodecd, protects decoder lifetime, and excludes output callbacks from decode-reply timeouts. Enabled by standard; skips unsupported cache layouts. Requires an arm64e iOS/iPadOS cache and UUID-checked metadata. Removing the library and metadata restores native behavior at the next daemon launch.",
                target: .guestFile(path: "/usr/lib/libvphonevideodecode.dylib"),
            ),

            // MARK: Motion

            VPhonePatchDeclaration(
                identifier: accelerometer,
                title: "Virtual gravity accelerometer",
                summary: "Installs libvphoneaccelerometer.dylib. Publishes a built-in HID gravity sensor and bridges its classified pose into backboardd's native device-orientation sink. In SpringBoard, recomputes orientation delivery and deferral after the real backlight seed. Follows display.rotation across relaunches; removing the library disables both after a reboot.",
                target: .guestFile(path: "/usr/lib/libvphoneaccelerometer.dylib"),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 18, minor: 0)),
            ),

            VPhonePatchDeclaration(
                identifier: gyroscope,
                title: "Virtual 3D gyroscope",
                summary: "Installs libvphonegyro.dylib, loaded by SystemHook into backboardd. Publishes a virtual HID gyro service using the three-axis rotation rate configured through vphoned. Removing the library disables the provider after a reboot.",
                target: .guestFile(path: "/usr/lib/libvphonegyro.dylib"),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 18, minor: 0)),
            ),

            VPhonePatchDeclaration(
                identifier: hinge,
                title: "Virtual hinge angle sensor",
                summary: """
                Installs libvphonehinge.dylib, loaded by SystemHook into backboardd. Publishes the \
                foldable's virtual hinge HID service (usage page 0xFF0C, usage 0x21) and reports \
                the hinge angle chosen by display.posture, so CoreMotion's angle manager — and \
                through it CoreDevice's hingeAngle stream — reads the fold state instead of \
                finding no sensor. With the foldable product identity patch, which is what makes \
                CoreMotion look for the service. On iOS 27.2 it also loads into locationd, where \
                the device-state relay then passes on an unchanged angle, so a CoreMotion client \
                started while the hinge rests gets it. Foldable guests only.
                """,
                target: .guestFile(path: "/usr/lib/libvphonehinge.dylib"),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 18, minor: 0)),
            ),

            VPhonePatchDeclaration(
                identifier: foldGuard,
                title: "Foldable secure-indicator guard",
                summary: """
                Installs libvphonefoldguard.dylib, loaded by SystemHook into SpringBoard. With \
                the foldable product identity, SpringBoard's first CA transaction reaches \
                CASecureIndicatorLayer, which raises about indicator geometry a single-display \
                guest cannot supply — the raise crash-loops SpringBoard into device-recovery \
                (SIGABRT, measured twice on 27.1 24A94425). The guard catches that one exception \
                and answers no layer copy, so the system app boots with the Duo identity and its \
                fold layouts; the secure indicator is the casualty. Inert on any guest without \
                the identity. Foldable guests only.
                """,
                target: .guestFile(path: "/usr/lib/libvphonefoldguard.dylib"),
                applicability: VPhonePatchApplicability(iOSBase: .major(27)),
            ),

            VPhonePatchDeclaration(
                identifier: foldDisplay,
                title: "Foldable inner display",
                summary: """
                Installs libvphonefolddisplay.dylib, loaded by SystemHook into backboardd and \
                SpringBoard. A real iPhone Duo drives two panels: the cover is Main and the \
                inner panel a second built-in, always-connected landscape display. backboardd \
                publishes the inner panel as a software render display with the device tree's \
                surface types and routes the one digitizer to whichever panel is lit; SpringBoard \
                classifies it as built-in, resolves the fold postures for both displays natively \
                and composites the inner display onto the guest's single panel while open. \
                Experimental. Acts only on iPhone19,4.
                """,
                target: .guestFile(path: "/usr/lib/libvphonefolddisplay.dylib"),
                applicability: VPhonePatchApplicability(iOSBase: .major(27)),
            ),

            VPhonePatchDeclaration(
                identifier: memoryWarning,
                title: "Simulate Memory Warning",
                summary: "Delivers a UIKit memory warning to the active app without increasing memory pressure.",
                target: .guestFile(path: "/usr/lib/libvphonememorywarning.dylib"),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 18, minor: 0)),
            ),

            VPhonePatchDeclaration(
                identifier: attitude,
                title: "Device attitude simulation",
                summary: "Installs libvphoneattitude.dylib, loaded by SystemHook into apps outside system UI services such as SpringBoard. Supplies a stationary Core Motion pose configured through vphoned, with polling and callback updates in all four attitude reference frames. The motion panels control linear acceleration, angular velocity and the reference magnetic field for raw and fused samples. Disabling motion simulation restores native motion. CMAltimeter supplies barometric pressure and relative altitude from the first sample of each simulated subscription. Removing the library reverts the hook on app relaunch.",
                target: .guestFile(path: "/usr/lib/libvphoneattitude.dylib"),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 18, minor: 0)),
            ),

            VPhonePatchDeclaration(
                identifier: cellular,
                title: "Cellular services simulation",
                summary: "Simulates up to two cellular services across apps, Settings and the status bar on iOS and iPadOS 18+, enabled by default on iPhone and cellular iPad models without changing network routing.",
                target: .guestFile(path: "/usr/lib/libvphonecellular.dylib"),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 18, minor: 0)),
            ),

            // MARK: Audio

            VPhonePatchDeclaration(
                identifier: virtioSoundDriver,
                title: "Virtual sound driver",
                summary: """
                Installs the CoreAudio HAL plugin that plays the guest's audio through the VM's \
                virtio sound device. iOS ships the kernel driver but not this half, so without \
                it nothing reaches the Mac's speakers.
                """,
                target: .guestFile(path: "/System/Library/Audio/Plug-Ins/HAL/VPhoneVirtIOSound.driver"),
            ),
            VPhonePatchDeclaration(
                identifier: virtualAudioSpeakerRouteThrows,
                title: "VirtualAudio speaker-route throws",
                summary: """
                Turns VirtualAudio's \"No default VAD present\" exception into a quiet return. \
                Applying a speaker route with no default VAD throws through an AudioServerPlugIn \
                callback, which cannot propagate it: audiomxd aborts, and the saved route state \
                replays the same throw into every launch. The speaker route the virtio plugin \
                publishes is what makes the walk reach that throw, so the two patches go together.
                """,
                target: .guestExecutable(path: "/Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/VirtualAudio"),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 26, minor: 0)),
            ),
            VPhonePatchDeclaration(
                identifier: virtualAudioMuteSetThrow,
                title: "VirtualAudio mute-set throw",
                summary: """
                Turns the CAException VirtualAudio throws when the HAL server refuses its \
                device-level mute set into a quiet return. iOS's HAL never forwards that \
                selector to a plugin device, and RoutingManager catches the throw by \
                abandoning the route — the aggregate is left on Null_Device and the guest \
                is silent. With the throw quieted, the route survives on the virtio device.
                """,
                target: .guestExecutable(path: "/Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/VirtualAudio"),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 26, minor: 0)),
            ),
            VPhonePatchDeclaration(
                identifier: virtualAudioSpeakerProtectionGate,
                title: "VirtualAudio speaker-protection gate",
                summary: """
                Stops the ringtone route handler from declining its own finished route for lack \
                of HAL Speaker Protection — a capability only a physical codec reports, whose \
                query never leaves VirtualAudio. The decline leaves the vdef playing into \
                Null_Device, silent with the volume dead; with the gate opened, the route keeps \
                the virtio device it already built. The handler for routes that play and record \
                has the same gate, and declines every recording app's route; it is opened too.
                """,
                target: .guestExecutable(path: "/Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/VirtualAudio"),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 26, minor: 0)),
            ),
            VPhonePatchDeclaration(
                identifier: virtualAudioVolumeModePrecondition,
                title: "VirtualAudio volume-mode precondition",
                summary: """
                One step after the speaker-protection gate, the same handler declines the \
                finished route because its software-volume mode is not the kHardwareOnlyReadOnly \
                the routing database demands — a mismatch every virtio-plugin device carries, \
                since the mode a VM's device reports is SoftwareHardwareMix. The decline throws \
                past the route's own teardown, leaving the session on Null_Device: silent, \
                volume dead. With the precondition opened, the route keeps the virtio aggregate \
                it already built.
                """,
                target: .guestExecutable(path: "/Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/VirtualAudio"),
                applicability: VPhonePatchApplicability(iOSBase: .atLeast(major: 26, minor: 0)),
            ),
            VPhonePatchDeclaration(
                identifier: virtualAudioDeviceStateNullGate,
                title: "VirtualAudio device-state null gate",
                summary: """
                Makes VirtualAudio_Device's two device-state updates wait for the
                DeviceStateManager singleton instead of dereferencing it when it does
                not exist. On a guest with no haptic hardware deferred initialization
                never constructs the manager, and a route push that arrives while the
                gates answer true reads the null singleton and crash-loops audiomxd.
                Each update's gate-check call is redirected to TheInstance, so the
                branch that already skips the update on a failed check now tests the
                singleton itself: no manager, the update is skipped through the
                function's own path; manager present, the update runs exactly as
                designed. Applies only to the arm64e.x1 plugin (iOS 27.1's
                iPhone19,4); earlier builds are left byte-identical.
                """,
                target: .guestExecutable(path: "/Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/VirtualAudio"),
                applicability: VPhonePatchApplicability(iOSBase: .major(27)),
            ),
            VPhonePatchDeclaration(
                identifier: virtualAudioGraphConfigurations,
                title: "VirtualAudio speaker graph chains",
                summary: """
                Moves every speaker_* entry in the tuning set's graph_configurations.plist from the \
                `clhs` HAL SpeakerProtection chain to the `dflt` generic graph chain the mic \
                configurations use. The HAL chain's construction looks a physical "Speaker" device \
                up in the device registry and throws when a VM has none, which is what still kills \
                every speaker route once the route walk itself survives.
                """,
                target: .guestFile(path: "/Library/Audio/Tunings"),
            ),
            VPhonePatchDeclaration(
                identifier: virtualAudioSpeakerRawChains,
                title: "VirtualAudio raw speaker chain",
                summary: """
                Gives every speaker_* entry in the tuning set's graph_configurations.plist the chain \
                of speaker_raw: the volume and a limiter. The general chain's loudness normalizer, \
                virtual bass, equalizers and compressor are tuned to the board's own speaker; \
                through the Mac's they turn the quiet low end of what plays into noise.
                """,
                target: .guestFile(path: "/Library/Audio/Tunings"),
            ),
            VPhonePatchDeclaration(
                identifier: virtualAudioMicrophoneChains,
                title: "VirtualAudio microphone chains",
                summary: """
                Gives every <mic>_general entry in the tuning set's graph_configurations.plist the \
                tunings of its <mic>_measurement sibling. The general chain's loudness normalizer, \
                compressor and limiter are tuned to the board's own microphone; on the Mac's they \
                raise the noise floor about 10 dB and a recording sounds like wind.
                """,
                target: .guestFile(path: "/Library/Audio/Tunings"),
            ),
            VPhonePatchDeclaration(
                identifier: prebootBoardAudio,
                title: "iPad audio configuration",
                summary: """
                Gives an iPad guest's restored Preboot device tree the iPad's own audio node, as \
                fw patch now does. Earlier trees kept the iPhone's, whose acoustic ID names tunings \
                an iPad image does not ship, so iOS's audio routing failed to start. Takes the \
                iPad's device tree from the VM's FirmwareOriginals, and recovers it there from the \
                VM's IPSW in ~/.vphone/ipsws when it is missing.
                """,
                target: .prebootDeviceTree,
            ),
            VPhonePatchDeclaration(
                identifier: homePodAudioProduct,
                title: "HomePod donor product identity (experimental)",
                summary: "Copies the donor's product-id into Preboot, changing MobileGestalt identity system-wide. Off in every preset: audio uses VirtualAudio's local product override instead. Retained for explicit research and to restore the shared Preboot backup when disabled after an earlier install.",
                target: .prebootDeviceTree,
                applicability: VPhonePatchApplicability(iOSBase: .major(27)),
            ),
            VPhonePatchDeclaration(
                identifier: prebootIPhoneProduct,
                title: "iPhone product description",
                summary: """
                Gives an iPhone guest's restored Preboot device tree the product description of the \
                iPhone's own tree: model name, Siri and dictation, button and display geometry, \
                Camera Control and the Action Button. vphone600 leaves them as syscfg placeholders, \
                which MobileGestalt reads as absent, so Settings has no Siri, Camera Control or Action \
                Button and About no Model Name. Hardware the VM does not have is left out. An iPhone \
                with an Always On display is marked, so vphoned offers Always On Display. Takes the \
                iPhone's device tree from the VM's FirmwareOriginals, and recovers it there from the \
                VM's IPSW in ~/.vphone/ipsws when it is missing.
                """,
                target: .prebootDeviceTree,
            ),
            VPhonePatchDeclaration(
                identifier: prebootVirtualUSBDriverKit,
                title: "Virtual USB HID DriverKit",
                summary: "Enables DriverKit in an existing virtual iPhone or iPad's Preboot tree for its USB touchscreen. Changes only supports-driverkit and keeps the personalized IMG4 container. The shared pre-repair backup allows the change to be reverted with the selection.",
                target: .prebootDeviceTree,
            ),
            VPhonePatchDeclaration(
                identifier: prebootFoldableVMSubtype,
                title: "Foldable VM sub-type",
                summary: """
                Reports Apple's own VM sub-type for a foldable board in the restored Preboot device \
                tree (iPhone Duo's V68AP becomes V68VM2025). SpringBoard then treats the device as a \
                VM and restores its fold pose from settings, instead of waiting for hinge hardware \
                the VM does not have. Restore keeps the board's own sub-type.
                """,
                target: .prebootDeviceTree,
            ),
            VPhonePatchDeclaration(
                identifier: prebootFoldableProductId,
                title: "Foldable product identity",
                summary: """
                Replaces /product/product-id in a foldable guest's restored Preboot device tree \
                with the board's own token, taken from the Duo's DeviceTree.v68ap. CoreMotion \
                picks its motion capabilities from that token: without it the guest is a generic \
                virtual device with none, so the angle, device-state and magic-pose managers are \
                unavailable and locationd starts no device-state relay for the virtual hinge. The \
                Duo branches the token opens expect the second panel the fold display patch \
                publishes; with one display SpringBoard crash-loops. Introduced, off, as \
                preboot-exp-devicetree_foldable_product_id.
                """,
                target: .prebootDeviceTree,
            ),
            VPhonePatchDeclaration(
                identifier: prebootFoldableDisplays,
                title: "Foldable panel nodes",
                summary: """
                Copies a foldable board's panel nodes (/product/display0 and display1 on the \
                Duo's V68AP) into the guest's restored Preboot device tree. MobileGestalt counts \
                them for the logical display count and reads their rotation, scale, corner radii \
                and chrome identifiers into DisplayExtendedProperties, which QuartzCore gives each \
                display; without them the guest reports one display and no properties, where \
                Apple's Duo simulator reports two.
                """,
                target: .prebootDeviceTree,
            ),
            VPhonePatchDeclaration(
                identifier: prebootHaptics,
                title: "Haptics node",
                summary: """
                Removes the haptics node from a guest's restored Preboot device tree, iPhone or \
                iPad, as fw patch now does. With it iOS believes the guest has a Taptic Engine, \
                plays every tone with its haptic track, and drops the tone when the haptic engine \
                a VM does not have fails to start.
                """,
                target: .prebootDeviceTree,
            ),
            VPhonePatchDeclaration(
                identifier: prebootMicrophoneArray,
                title: "Microphone array claims",
                summary: """
                Removes spatial audio capture and Audio Mix from the audio node of a guest's \
                restored Preboot device tree, as fw patch now does. Both stand for a \
                four-microphone array; with them iOS 27's Voice Memos records through the spatial \
                capture route, which gives silence for the Mac's one or two channels.
                """,
                target: .prebootDeviceTree,
            ),

            VPhonePatchDeclaration(
                identifier: "system-systemversion-cfw-build_version",
                title: "Reported build version",
                summary: """
                Rewrites the guest's SystemVersion build string. Needs a build to write: the \
                preset's BuildVersion parameter, or the SPOOF_BUILD environment variable. With \
                neither, this patch has nothing to do even when it is on.
                """,
                target: .guestFile(path: "/System/Library/CoreServices/SystemVersion.plist"),
            ),
        ] + arm64eX1DebugImages.map { image in
            VPhonePatchDeclaration(
                identifier: image.identifier,
                title: "\((image.path as NSString).lastPathComponent) X1 compatibility",
                summary: "Lowers unsupported X1 instructions in this standalone debug library before a debugger can intercept their faults. Missing images and images needing no conversion keep their original bytes and signature.",
                target: .guestFile(path: "/" + image.path),
            )
        } + arm64eX1AccessibilityImages.map { image in
            VPhonePatchDeclaration(
                identifier: image.identifier,
                title: "\((image.path as NSString).lastPathComponent) X1 compatibility",
                summary: "Lowers unsupported X1 instructions in this standalone accessibility plug-in before UIKit loads it into an app. Missing images and images needing no conversion keep their original bytes and signature.",
                target: .guestFile(path: "/" + image.path),
            )
        } + arm64eX1ForkingPrograms.map { image in
            VPhonePatchDeclaration(
                identifier: image.identifier,
                title: "\((image.path as NSString).lastPathComponent) X1 compatibility",
                summary: "Lowers unsupported X1 instructions in this program on disk, because it forks and a forked child cannot run code pages rewritten in memory. Missing programs and programs needing no conversion keep their original bytes and signature.",
                target: .guestExecutable(path: "/" + image.path),
                applicability: ios27,
            )
        },
        requires: ["vphone.kernel.base"],
        provides: ["vphone.guest.system"],
    )

    /// The virtio sound HAL plugin, installed by `cfw install` and by the
    /// environment update.
    public static let virtioSoundDriver = "system-virtiosound-cfw-hal_plugin"

    /// The no-default-VAD throw VirtualAudio must survive when the virtio
    /// plugin publishes the guest's speaker route.
    public static let virtualAudioSpeakerRouteThrows = "system-virtualaudio-cfw-speaker_route_throws"

    /// The mute-set CAException that makes VirtualAudio abandon the speaker
    /// route when the HAL server refuses the device-level unmute.
    public static let virtualAudioMuteSetThrow = "system-virtualaudio-cfw-mute_set_throw"

    /// The branch that declines a finished route for lack of HAL Speaker
    /// Protection, opened so the ringtone route keeps the virtio device it
    /// already built instead of falling back to Null_Device, and so a route
    /// that also records is not refused.
    public static let virtualAudioSpeakerProtectionGate = "system-virtualaudio-cfw-speaker_protection_gate"

    /// The precondition that declines a finished route whose software-volume
    /// mode is not the kHardwareOnlyReadOnly the routing database demands,
    /// opened one step after the speaker-protection gate so the route keeps
    /// the virtio aggregate it already built.
    public static let virtualAudioVolumeModePrecondition = "system-virtualaudio-cfw-volume_mode_precondition"

    /// The two device-state updates made to wait for the DeviceStateManager
    /// singleton instead of dereferencing it when no manager was ever
    /// constructed — the null gate audiomxd crash-loops without.
    public static let virtualAudioDeviceStateNullGate = "system-virtualaudio-cfw-device_state_null_gate"

    /// The speaker chains in graph_configurations.plist, moved onto the
    /// generic graph path so the DSP chain factory never needs the physical
    /// Speaker device a VM does not have.
    public static let virtualAudioGraphConfigurations = "system-virtualaudio-cfw-speaker_graph_chains"

    /// Every speaker chain in graph_configurations.plist, pointed at the raw
    /// one so playback is not shaped for a speaker the VM does not have.
    public static let virtualAudioSpeakerRawChains = "system-virtualaudio-cfw-speaker_raw_chains"

    /// The general microphone chains in graph_configurations.plist, pointed at
    /// their measurement siblings so a recording is not pushed through
    /// dynamics tuned to a microphone the VM does not have.
    public static let virtualAudioMicrophoneChains = "system-virtualaudio-cfw-microphone_graph_chains"

    /// The iPad audio node repair in the restored Preboot device tree, for an
    /// iPad VM patched before `fw patch` copied the board's node.
    public static let homePodTopCap = "system-homepod-exp-top_cap"
    public static let homePodDisplayPath = "/usr/share/vphone/HomePodDisplay.plist"
    public static let homePodSetupBypass = "system-homepod-exp-setup_bypass"
    public static let homePodSetupPath = "/usr/share/vphone/HomePodSetup.plist"
    public static let homePodAirPlayVM = "system-homepod-exp-airplay_vm"
    public static let homePodAirPlayVMPath = "/usr/share/vphone/HomePodAirPlay.plist"
    public static let homePodWelcome = "system-homepod-exp-welcome"
    public static let homePodWelcomePath = "/usr/share/vphone/HomePodWelcome.plist"
    public static let homePodSiriSpeech = "system-homepod-exp-siri_speech"
    public static let homePodSiriSpeechPath = "/usr/share/vphone/HomePodSiriSpeech.plist"

    public static let prebootBoardAudio = "preboot-cfw-devicetree_board_audio"
    public static let homePodAudioProduct = "preboot-homepod-exp-audio_product"

    /// The iPhone product description in the restored Preboot device tree,
    /// taken from the iPhone's own tree: see `DeviceTreePatcher.presentPhoneProduct`.
    public static let prebootIPhoneProduct = "preboot-cfw-devicetree_iphone_product"
    public static let prebootVirtualUSBDriverKit = "preboot-cfw-devicetree_virtual_usb_driverkit"

    /// Apple's VM sub-type for a foldable board in the restored Preboot
    /// device tree.
    public static let prebootFoldableVMSubtype = "preboot-cfw-devicetree_foldable_vm_subtype"
    public static let prebootFoldableProductId = "preboot-cfw-devicetree_foldable_product_id"
    /// The foldable board's panel nodes under `/product`.
    public static let prebootFoldableDisplays = "preboot-cfw-devicetree_foldable_displays"

    /// The haptics node removal in the restored Preboot device tree, for any
    /// VM patched before `fw patch` removed it from every guest's tree.
    public static let prebootHaptics = "preboot-cfw-devicetree_haptics"

    /// The microphone array claims removed from the restored Preboot device
    /// tree, for any VM patched before `fw patch` removed them from every
    /// guest's tree.
    public static let prebootMicrophoneArray = "preboot-cfw-devicetree_microphone_array"

    /// The boot-chain DeviceTree patch each Preboot repair stands in for.
    /// `fw patch` writes the first into the tree a restore installs; the
    /// repair writes the same change into the tree a VM restored before that
    /// patch existed already has. Either one puts the change in the guest, so
    /// the drift report counts the pair as one.
    public static let prebootRepairs: [String: String] = [
        "devicetree-cfw-virtual_usb_driverkit": prebootVirtualUSBDriverKit,
        "devicetree-cfw-ipad_audio": prebootBoardAudio,
        "devicetree-cfw-product_haptics_node": prebootHaptics,
        "devicetree-cfw-product_audio_microphone_array": prebootMicrophoneArray,
    ]

    /// The preset parameter `system-systemversion-cfw-build_version` reads.
    public static let buildVersionParameter = "BuildVersion"
}
