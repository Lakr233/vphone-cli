// FirmwareKernelKRWPatchSet.swift — Manifest for opt-in libvmapplekrw kernel read/write integration.
//
// libvmapplekrw links a standalone kernel extension (`dev.owngoal.libvmapplekrw`) into the
// guest's kernelcache via kmutil and stamps its link-time kernel addresses into
// `__TEXT,__const`, paired with optional guest userspace tools (`/usr/bin/vmapplekrw`
// and `/usr/lib/libkrw/libkrw-vmapplekrw.dylib`).
//
// Both declarations are strictly opt-in: every shipped preset leaves them off by
// default, so default firmware outputs remain unchanged unless explicitly allowed
// (`vm create --krw`, or `fw set-patches <vm> --allow kernel-exp-vmapplekrw_kext --allow system-vmapplekrw-exp-tools`).
//
// Neither turns off a protection of the kernel: no kernel code is patched for them,
// and a write to a page the kernel may not write panics as on a phone.

import Foundation
import VPhoneCoreKit
import VPhonePatchKit

public enum FirmwareKernelKRWPatchSet {
    public static let identifier = "com.vphone.patchset.krw"

    /// Link `dev.owngoal.libvmapplekrw` into the kernelcache and stamp its anchor.
    public static let kernelKext = "kernel-exp-vmapplekrw_kext"

    /// Install `/usr/bin/vmapplekrw` and `/usr/lib/libkrw/libkrw-vmapplekrw.dylib` into the guest.
    public static let guestTools = "system-vmapplekrw-exp-tools"

    /// Both patches. `vm create --krw` allows them for the new VM, as
    /// `fw set-patches --allow` would.
    public static let patches = [kernelKext, guestTools]

    /// Why a guest of this family cannot have what `enabled` turns on, or nil.
    public static func guestRefusal(enabled: Set<String>, family: VPhoneGuestDevice.Family) -> String? {
        guard !enabled.isDisjoint(with: patches), family != .iPhone, family != .iPad else { return nil }
        return "libvmapplekrw's tools are built for iOS and iPadOS; a \(family.osName) guest cannot run them. Leave out --krw, or turn off \(patches.joined(separator: " and "))."
    }

    /// Which of them a VM with this preset and these choices of its own gets. A
    /// preset file may turn them on without `--krw`.
    public static func requested(preset: VPhonePatchPreset, blocked: [String] = [], allowed: [String] = []) -> Set<String> {
        guard preset.patchSets.contains(.bundled(identifier)) else { return [] }
        let selection = preset.selection.allowing(Set(allowed)).blocking(Set(blocked))
        return Set(patches.filter(selection.includes))
    }

    /// Why a machine cannot be cloned from a template built with `enabled`, or
    /// nil: a clone has libvmapplekrw exactly when its template does, so it is said both
    /// when it is missing and when nobody asked for it.
    public static func templateConflict(requested: Set<String>, enabled: Set<String>) -> String? {
        let built = enabled.intersection(patches)
        guard built != requested else { return nil }
        return requested.isSubset(of: built)
            ? "the template was built with libvmapplekrw, and --krw was not given"
            : "--krw: the template was built without libvmapplekrw"
    }

    /// Why `--krw` cannot be used with `preset`, or nil. When cloning from a
    /// named template without an explicit `--preset`, the check is deferred so
    /// ``templateConflict(requested:enabled:)`` judges against the template's
    /// recorded plan instead; an explicit `--preset` omitting this patch set is
    /// refused even with `--template` so `--krw` is never silently ignored.
    public static func presetRefusal(
        allowedPatches: [String],
        preset: VPhonePatchPreset,
        hasTemplate: Bool,
        hasExplicitPreset: Bool,
        patchSets: [VPhonePatchSetManifest] = FirmwarePatchSetCatalog.bundled,
        builtInPresets: [VPhonePatchPreset] = FirmwarePatchSetCatalog.builtInPresets,
    ) -> String? {
        guard !(hasTemplate && !hasExplicitPreset) else { return nil }
        let uncarried = VPhonePatchScope.uncarriedPatchMessages(
            ids: allowedPatches,
            in: patchSets,
            preset: preset,
            presets: builtInPresets,
        )
        guard !uncarried.isEmpty else { return nil }
        return "--krw: " + uncarried.joined(separator: "\n")
    }

    /// Bundle identifier of the libvmapplekrw kext inside the kernel collection.
    public static let kextBundleIdentifier = VMAppleKRWAnchorStamper.bundleIdentifier

    /// Guest filesystem destination of the libvmapplekrw CLI binary.
    public static let cliGuestPath = "/usr/bin/vmapplekrw"

    /// Guest filesystem destination of the libvmapplekrw libkrw provider library.
    public static let libkrwGuestPath = "/usr/lib/libkrw/libkrw-vmapplekrw.dylib"

    /// Bundled guest-resource filename of the libvmapplekrw CLI binary.
    public static let cliResourceName = "vmapplekrw"

    /// Bundled guest-resource filename of the libvmapplekrw libkrw provider library.
    public static let libkrwResourceName = "libkrw-vmapplekrw.dylib"

    public static let manifest = VPhonePatchSetManifest(
        identifier: identifier,
        name: "libvmapplekrw",
        summary: "Opt-in libvmapplekrw kernel extension and libkrw userspace tools for kernel research",
        patches: [
            VPhonePatchDeclaration(
                identifier: kernelKext,
                title: "libvmapplekrw kernel extension",
                summary: "Links dev.owngoal.libvmapplekrw into the guest kernelcache and stamps its unslid collection, kernel and anchor addresses plus the kernel UUID. Off in every preset; opt in explicitly per VM.",
                target: .firmware(.kernelcache),
                bootEssential: false,
            ),
            VPhonePatchDeclaration(
                identifier: guestTools,
                title: "libvmapplekrw guest tools",
                summary: "Installs /usr/bin/vmapplekrw and /usr/lib/libkrw/libkrw-vmapplekrw.dylib into the guest system volume (or pre-reseal restore image under minimal). Off in every preset and cleanly removed when turned off.",
                target: .guestExecutable(path: cliGuestPath),
                bootEssential: false,
            ),
        ],
        requires: [],
        provides: ["vphone.krw"],
        after: ["vphone.research.board"],
    )
}
