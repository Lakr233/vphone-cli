// FirmwareGuestPatchResolution+NotApplicable.swift — Selected guest patches a guest has no use for.
//
// A version gate cannot say that a patch is for another model, or for a program
// this guest does not have. The guest half of an install skips such a patch and
// records it as not applicable; without that it would stay pending, and no
// environment update could clear it. A patch that should have gone in and did
// not is never among these: it is missed.

import VPhoneCoreKit
import VPhonePatchKit

public extension FirmwareGuestPatchResolution {
    /// The model whose inner panel, hinge and fold identity the fold patches serve.
    static func isFoldable(_ device: VPhoneGuestDevice) -> Bool {
        CustomFirmwarePostRestoreDeviceTree.foldableVMSubtypes.keys.contains(device.deviceClass.uppercased())
    }

    /// The hooks and Preboot repairs only a foldable guest gets.
    static let foldablePatches: Set<String> = foldableHooks.union([
        FirmwareGuestSystemPatchSet.prebootFoldableVMSubtype,
        FirmwareGuestSystemPatchSet.prebootFoldableProductId,
        FirmwareGuestSystemPatchSet.prebootFoldableDisplays,
    ])

    /// The hinge serves a foldable guest's CoreMotion, the guard exists only
    /// beside the foldable identity, and the display pad answers the fold
    /// layouts' two-display gate.
    static let foldableHooks: Set<String> = [
        FirmwareGuestSystemPatchSet.hinge,
        FirmwareGuestSystemPatchSet.foldGuard,
        FirmwareGuestSystemPatchSet.foldDisplay,
    ]

    /// A guest whose developer image needs the native Cryptex class and that
    /// can load the arm64e cryptexd library: a HomePod, a Vision Pro, or an
    /// Apple TV other than the HD.
    static func takesStagedDeveloperImage(_ device: VPhoneGuestDevice) -> Bool {
        [.homePod, .vision].contains(device.family) || (device.family == .appleTV && !device.hasPlainArm64Userland)
    }

    /// Patches only one kind of device has a use for.
    struct DeviceRule: Sendable {
        public let patches: Set<String>
        public let serves: @Sendable (VPhoneGuestDevice) -> Bool
        /// What an install says when one was allowed by name for another device.
        public let refusal: String

        init(_ patches: Set<String>, _ refusal: String, serves: @escaping @Sendable (VPhoneGuestDevice) -> Bool) {
            self.patches = patches
            self.serves = serves
            self.refusal = refusal
        }

        init(_ patches: Set<String>, only family: VPhoneGuestDevice.Family, _ refusal: String) {
            self.init(patches, refusal) { $0.family == family }
        }
    }

    static let deviceRules: [DeviceRule] = {
        typealias System = FirmwareGuestSystemPatchSet
        return [
            DeviceRule([System.visionOSNonfatalServices], only: .vision,
                       "Headless service panic policies are available only for visionOS research guests."),
            DeviceRule([System.visionOSSkipBuddy], only: .vision,
                       "The headset onboarding preference requires a visionOS guest."),
            DeviceRule([System.visionOSEnvironments], only: .vision,
                       "The native environment feature flag requires a visionOS guest."),
            DeviceRule([System.visionOSFramePacing], only: .vision,
                       "The V201 frame pacing correction requires a visionOS guest."),
            DeviceRule([System.visionOSMigrationProgress], only: .vision,
                       "Windowless migration progress requires a visionOS guest."),
            DeviceRule(System.visionOSDisplayIPCPatches
                .union([System.visionOSVirtualProduct, System.visionOSLegacyUXM, System.visionOSUXMIPC]), only: .vision,
                "The virtual display product, legacy UXM and native IPC experiments require a visionOS research guest."),
            DeviceRule([System.bluetoothHCITransport], only: .iPhone, CustomFirmwareBluetoothTransportError.family.description),
            DeviceRule([System.productType],
                       "The app product type is supported only for an iPhone guest that does not fold.",
                       serves: { $0.family == .iPhone && !isFoldable($0) }),
            DeviceRule([System.tvLegacySetup], only: .appleTV,
                       "The TV setup compatibility patch is supported only for an Apple TV guest."),
            DeviceRule([System.tvSetupDisplayLookup], only: .appleTV,
                       "The TV setup display-connection patch is supported only for an Apple TV guest."),
            DeviceRule([System.tvLocalActivation], only: .appleTV,
                       "The TV local-activation patch is supported only for an Apple TV guest."),
            DeviceRule([System.tvSetupFocus], only: .appleTV,
                       "The TV setup focus adapter is supported only for an Apple TV guest."),
            DeviceRule([System.homeViewProfileLookup], only: .homeView,
                       "HomeView guest-profile keybag access requires a HomeView guest."),
            DeviceRule([FirmwareGuestDisplayPatchSet.homeViewSwapEnd], only: .homeView,
                       "The HomeView framebuffer layout requires a HomeView guest."),
            DeviceRule([System.homeViewCampoDisplay], only: .homeView,
                       "The Siri AI display adapter requires a HomeView guest."),
            DeviceRule([System.homeViewNetwork, System.homeViewWidgetFallback, System.homeViewHomeGesture], only: .homeView,
                       "BreadBoard adapters require a HomeView guest."),
            DeviceRule([System.homeViewDisplayLookups], only: .homeView,
                       "BreadBoard display access is supported only for a HomeView guest."),
            DeviceRule([System.homeViewSetupBypass], only: .homeView,
                       "The HomeView setup bypass is supported only for a HomeView guest."),
            DeviceRule([System.homeViewEnvironmentService], only: .homeView,
                       "The HomeView environment simulation service requires a HomeView guest."),
            DeviceRule([System.homePodTopCap], only: .homePod,
                       "The HomePod top-cap patch is supported only for a HomePod guest."),
            DeviceRule([System.homePodSetupBypass], only: .homePod,
                       "The HomePod setup-completion patch is supported only for a HomePod guest."),
            DeviceRule([System.homePodAirPlayVM], only: .homePod,
                       "The HomePod AirPlay patch is supported only for a HomePod guest."),
            DeviceRule([System.homePodAudioProduct], only: .homePod,
                       "The HomePod audio-product patch is supported only for a HomePod guest."),
            DeviceRule([System.homePodWelcome], only: .homePod,
                       "The HomePod welcome patch is supported only for a HomePod guest."),
            DeviceRule([System.homePodSiriSpeech], only: .homePod,
                       "The HomePod Siri-speech patch is supported only for a HomePod guest."),
            DeviceRule([System.homePodAdHocInstall], only: .homePod,
                       "The HomePod local app signature patch is supported only for a HomePod guest."),
            DeviceRule([System.homePodCryptexStaging, System.homePodCryptexClass],
                       "The developer image patches are supported only for a HomePod, Apple TV 4K or Vision Pro guest.",
                       serves: { takesStagedDeveloperImage($0) }),
            DeviceRule([System.homePodSoundGlow], only: .homePod,
                       "The HomePod Sound Glow patch is supported only for a HomePod guest."),
            DeviceRule([System.homePodOTAUserland], only: .homePod,
                       "The HomePod OTA userland patch is supported only for a HomePod guest."),
            DeviceRule(Set(System.arm64eX1PlugInFolders.map(\.identifier)),
                       "Lowering the X1 plug-ins of a folder has not been validated for an Apple TV, HomePod or HomeView guest.",
                       serves: { !$0.usesTVOS }),
        ]
    }()

    /// The patches of `enabled` that another kind of device has a use for and
    /// nobody chose for this one.
    ///
    /// A preset with a block list turns on every patch it does not name, and one
    /// exported by an older bundle cannot name those of a later bundle. A patch
    /// that an allow list or the VM's own selection names stays in, and
    /// ``refusal(enabled:for:)`` stops the install.
    static func patchesForAnotherDevice(
        enabled: Set<String>, device: VPhoneGuestDevice, preset: VPhonePatchPreset?, allowed: Set<String>,
    ) -> Set<String> {
        var named = allowed
        if case let .allow(identifiers) = preset?.selection { named.formUnion(identifiers) }
        return deviceRules.filter { !$0.serves(device) }
            .reduce(into: Set<String>()) { $0.formUnion($1.patches) }
            .intersection(enabled).subtracting(named)
    }

    /// Why an install of `enabled` on `device` must stop, or nil.
    static func refusal(enabled: Set<String>, for device: VPhoneGuestDevice) -> String? {
        deviceRules.first { !$0.serves(device) && !$0.patches.isDisjoint(with: enabled) }?.refusal
    }

    /// Patches for other models than `device`.
    ///
    /// A guest whose board tree could not be recovered is not covered here: its
    /// repair is missed.
    static func patchesForOtherDevices(than device: VPhoneGuestDevice) -> Set<String> {
        var result = deviceRules.filter { !$0.serves(device) }.reduce(into: Set<String>()) { $0.formUnion($1.patches) }
        // An iPhone XS Max is not presented as its own board.
        if !device.presentsBoard {
            result.insert(FirmwareGuestSystemPatchSet.prebootBoardAudio)
        } else {
            // Its device tree already names the model.
            result.insert(FirmwareGuestIdentityPatchSet.prebootDeviceTreeIdentity)
        }
        if device.family != .iPhone {
            result.insert(FirmwareGuestSystemPatchSet.prebootIPhoneProduct)
            result.insert(FirmwareGuestSystemPatchSet.ios18SafariSoftwareRendering)
        }
        if ![.iPhone, .iPad].contains(device.family) {
            result.insert(FirmwareGuestSystemPatchSet.prebootVirtualUSBDriverKit)
        }
        if !device.usesTVOS || device.family == .homePod {
            result.insert(FirmwareGuestSystemPatchSet.tvOTAUserland)
        }
        if !isFoldable(device) {
            result.formUnion(foldablePatches)
        }
        if !device.usesTVOS {
            result.insert(FirmwareGuestSystemPatchSet.tvTPRO)
        }
        return result
    }

    /// The X1 lowering patches on a Mac that runs X1 code itself. An install
    /// leaves them out there whatever the guest's version, and most of those for
    /// single images are selected for every version.
    static func patchesReplacedByHost(runsX1Natively: Bool) -> Set<String> {
        runsX1Natively ? FirmwareGuestSystemPatchSet.arm64eX1UserspaceLoweringPatches : []
    }

    /// The program each of these patches changes, by its path on the System
    /// volume. Not every system has it.
    static let optionalPrograms: [String: String] = {
        let virtualAudio = "Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/VirtualAudio"
        return [
            "system-campo-cfw-entitlements": "Applications/Campo.app/Campo",
            "system-debugserver-cfw-install": CustomFirmwareDebugserver.guestPath,
            FirmwareGuestSystemPatchSet.settingsRootRows: "Applications/Preferences.app/Preferences",
            FirmwareGuestSystemPatchSet.tvSetupDisplayLookup: "Applications/SetupBackground.app/SetupBackground",
            FirmwareGuestSystemPatchSet.tvSetupFocus: "Applications/Setup.app/Setup",
            FirmwareGuestSystemPatchSet.virtualAudioSpeakerRouteThrows: virtualAudio,
            FirmwareGuestSystemPatchSet.virtualAudioMuteSetThrow: virtualAudio,
            FirmwareGuestSystemPatchSet.virtualAudioSpeakerProtectionGate: virtualAudio,
            FirmwareGuestSystemPatchSet.virtualAudioVolumeModePrecondition: virtualAudio,
            FirmwareGuestSystemPatchSet.virtualAudioDeviceStateNullGate: virtualAudio,
        ]
    }()

    /// Patches of a program this guest does not have. One that is there but
    /// could not be patched is not among them.
    static func patchesOfMissingPrograms(exists: (_ path: String) throws -> Bool) rethrows -> Set<String> {
        var result = Set<String>()
        for (identifier, path) in optionalPrograms where try !exists(path) {
            result.insert(identifier)
        }
        return result
    }

    /// Why an install left out each of the selected GLES patches in `policy`:
    /// its own finder failed (`unavailable`, with the reason), or a patch it only
    /// works together with is missed or off.
    static func glesMissReasons(
        policy: GLESUpdatePolicy, enabled: Set<String>, unavailable: [String: String],
    ) -> [String: String] {
        let cause = unavailable.isEmpty
            ? "a patch it depends on is off or its GPU driver is not installed"
            : "left out together with \(unavailable.keys.sorted().joined(separator: ", "))"
        let left = policy.skipped.union(policy.preserved).intersection(enabled)
        return Dictionary(uniqueKeysWithValues: left.map { ($0, unavailable[$0] ?? cause) })
    }

    /// The selected guest patches this install missed: neither live in the guest
    /// nor covered by a fact that says the guest does not need them. One whose
    /// step `failed` in this run is missed even when it is live, because then the
    /// guest only keeps what an earlier install wrote.
    static func missedPatches(
        enabled: Set<String>, live: Set<String>, notApplicable: Set<String>, reasons: [String: String],
        failed: Set<String> = [], leftOut: [String: FirmwarePatchLeftOut] = [:],
    ) -> [FirmwarePatchMiss] {
        FirmwarePatchSetCatalog.allDeclarations
            .filter {
                !$0.target.isBootChain && enabled.contains($0.identifier) && (failed.contains($0.identifier)
                    || !live.contains($0.identifier) && !notApplicable.contains($0.identifier))
            }
            .map { declaration in
                let id = declaration.identifier
                // A step that failed is a fault, whatever an earlier one read.
                if reasons[id] == nil, let leftOut = leftOut[id] { return FirmwarePatchMiss(declaration, leftOut: leftOut) }
                let reason = reasons[id] ?? "no step of this install applied it"
                return FirmwarePatchMiss(
                    declaration, reason: live.contains(id) ? "the guest keeps what an earlier install wrote: \(reason)" : reason,
                )
            }
    }
}
