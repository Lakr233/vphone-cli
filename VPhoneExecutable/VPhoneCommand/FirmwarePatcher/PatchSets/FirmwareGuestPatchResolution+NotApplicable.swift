// FirmwareGuestPatchResolution+NotApplicable.swift — Selected guest patches a guest has no use for.
//
// A version gate cannot say that a patch is for another model, or for a program
// this guest does not have. The guest half of an install skips such a patch and
// records it as not applicable; without that it would stay pending, and no
// environment update could clear it. A patch that should have gone in and did
// not is never among these.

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

    /// Patches for other models than `device`.
    ///
    /// A guest whose board tree could not be recovered is not covered here: its
    /// repair is missing, and drift should keep saying so.
    static func patchesForOtherDevices(than device: VPhoneGuestDevice) -> Set<String> {
        var result = Set<String>()
        // An iPhone XS Max is not presented as its own board.
        if !device.presentsBoard {
            result.insert(FirmwareGuestSystemPatchSet.prebootBoardAudio)
        }
        if device.family != .iPhone {
            result.insert(FirmwareGuestSystemPatchSet.prebootIPhoneProduct)
            result.insert(FirmwareGuestSystemPatchSet.ios18SafariSoftwareRendering)
        }
        if ![.iPhone, .iPad].contains(device.family) {
            result.insert(FirmwareGuestSystemPatchSet.prebootVirtualUSBDriverKit)
        }
        if device.family != .homePod {
            result.insert(FirmwareGuestSystemPatchSet.homePodAudioProduct)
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

    /// Of the GLES patches an install skipped, the ones it skipped because this
    /// guest's binaries have an unsupported layout: `unavailable`, and what
    /// cannot go in without it. One left out for a missing choice stays pending.
    static func unsupportedGLESPatches(skipped: Set<String>, unavailable: Set<String>) -> Set<String> {
        var result = unavailable
        if !unavailable.isDisjoint(with: [
            FirmwareGuestSystemPatchSet.paravirtGPUCompilerCache, FirmwareGuestSystemPatchSet.metalCacheReuseKey,
        ]) {
            result.formUnion([
                FirmwareGuestSystemPatchSet.paravirtGPUCompilerCache, FirmwareGuestSystemPatchSet.glesDepthClip,
                FirmwareGuestSystemPatchSet.metalCacheReuse,
            ])
        }
        if !unavailable.isDisjoint(with: glesPrimitiveRestartDependencies) {
            result.insert(FirmwareGuestSystemPatchSet.glesPrimitiveRestart)
        }
        return result.intersection(skipped)
    }
}
