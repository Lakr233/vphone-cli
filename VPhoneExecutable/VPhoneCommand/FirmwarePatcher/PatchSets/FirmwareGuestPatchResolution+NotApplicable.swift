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

    /// Patches for other models than `device`.
    ///
    /// A guest whose board tree could not be recovered is not covered here: its
    /// repair is missed.
    static func patchesForOtherDevices(than device: VPhoneGuestDevice) -> Set<String> {
        var result = Set<String>()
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
        if device.family != .homePod {
            result.formUnion([FirmwareGuestSystemPatchSet.homePodAudioProduct, FirmwareGuestSystemPatchSet.homePodOTAUserland])
        }
        if !device.usesTVOS || device.family == .homePod {
            result.insert(FirmwareGuestSystemPatchSet.tvOTAUserland)
        }
        if !takesStagedDeveloperImage(device) {
            result.insert(FirmwareGuestSystemPatchSet.homePodCryptexClass)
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
    /// volume. Not every system that passes the version gate has it.
    static let optionalPrograms: [String: String] = {
        let virtualAudio = "Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin/VirtualAudio"
        return [
            "system-campo-cfw-entitlements": "Applications/Campo.app/Campo",
            "system-debugserver-cfw-install": CustomFirmwareDebugserver.guestPath,
            FirmwareGuestSystemPatchSet.tvSetupDisplayLookup: "Applications/SetupBackground.app/SetupBackground",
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
