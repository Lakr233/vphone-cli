// FirmwareKernelKRWPatchSet.swift — Manifest for opt-in OpenKRW kernel read/write integration.
//
// OpenKRW links a standalone kernel extension (`dev.owngoal.openkrw`) into the
// guest's kernelcache via kmutil and stamps its link-time kernel addresses into
// `__TEXT,__const`, paired with optional guest userspace tools (`/usr/bin/openkrw`
// and `/usr/lib/libkrw/libkrw-openkrw.dylib`).
//
// Both declarations are strictly opt-in: every shipped preset leaves them off by
// default, so default firmware outputs remain unchanged unless explicitly allowed
// (for example, `fw set-patches <vm> --allow kernel-exp-openkrw_kext --allow system-openkrw-exp-tools`).

import Foundation
import VPhonePatchKit

public enum FirmwareKernelKRWPatchSet {
    public static let identifier = "com.vphone.patchset.krw"

    /// Link `dev.owngoal.openkrw` into the kernelcache and stamp its anchor.
    public static let kernelKext = "kernel-exp-openkrw_kext"

    /// Install `/usr/bin/openkrw` and `/usr/lib/libkrw/libkrw-openkrw.dylib` into the guest.
    public static let guestTools = "system-openkrw-exp-tools"

    /// Bundle identifier of the OpenKRW kext inside the kernel collection.
    public static let kextBundleIdentifier = OpenKRWAnchorStamper.bundleIdentifier

    /// Guest filesystem destination of the OpenKRW CLI binary.
    public static let cliGuestPath = "/usr/bin/openkrw"

    /// Guest filesystem destination of the OpenKRW libkrw provider library.
    public static let libkrwGuestPath = "/usr/lib/libkrw/libkrw-openkrw.dylib"

    /// Bundled guest-resource filename of the OpenKRW CLI binary.
    public static let cliResourceName = "openkrw"

    /// Bundled guest-resource filename of the OpenKRW libkrw provider library.
    public static let libkrwResourceName = "libkrw-openkrw.dylib"

    public static let manifest = VPhonePatchSetManifest(
        identifier: identifier,
        name: "OpenKRW",
        summary: "Opt-in OpenKRW kernel extension and libkrw userspace tools for kernel research",
        patches: [
            VPhonePatchDeclaration(
                identifier: kernelKext,
                title: "OpenKRW kernel extension",
                summary: "Links dev.owngoal.openkrw into the guest kernelcache and stamps its unslid collection, kernel and anchor addresses plus the kernel UUID. Off in every preset; opt in explicitly per VM.",
                target: .firmware(.kernelcache),
                bootEssential: false,
            ),
            VPhonePatchDeclaration(
                identifier: guestTools,
                title: "OpenKRW guest tools",
                summary: "Installs /usr/bin/openkrw and /usr/lib/libkrw/libkrw-openkrw.dylib into the guest system volume (or pre-reseal restore image under minimal). Off in every preset and cleanly removed when turned off.",
                target: .guestExecutable(path: cliGuestPath),
                bootEssential: false,
            ),
        ],
        requires: [],
        provides: ["vphone.krw"],
        after: ["vphone.research.board"],
    )
}
