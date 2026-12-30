// FirmwareKernelKRWPatchSet.swift — Manifest for opt-in VMAppleKRW kernel read/write integration.
//
// VMAppleKRW links a standalone kernel extension (`dev.owngoal.libvmapplekrw`) into
// the guest's kernelcache via kmutil and stamps its link-time kernel addresses into
// `__TEXT,__const`, paired with optional guest userspace tools (`/usr/bin/vmapplekrw`
// and `/usr/lib/libkrw/libkrw-vmapplekrw.dylib`). The kext is owngoal-dev's
// libvmapplekrw (formerly OpenKRW); it reads the guest kernel through the existing
// linear physical map, so a page-table walk never maps a frame SPTM protects.
//
// Both declarations are strictly opt-in: every shipped preset leaves them off by
// default, so default firmware outputs remain unchanged unless explicitly allowed
// (for example, `fw set-patches <vm> --allow kernel-exp-vmapplekrw_kext --allow system-vmapplekrw-exp-tools`).

import Foundation
import VPhonePatchKit

public enum FirmwareKernelKRWPatchSet {
    public static let identifier = "com.vphone.patchset.krw"

    /// Link `dev.owngoal.libvmapplekrw` into the kernelcache and stamp its anchor.
    public static let kernelKext = "kernel-exp-vmapplekrw_kext"

    /// Install `/usr/bin/vmapplekrw` and `/usr/lib/libkrw/libkrw-vmapplekrw.dylib` into the guest.
    public static let guestTools = "system-vmapplekrw-exp-tools"

    /// Bundle identifier of the VMAppleKRW kext inside the kernel collection.
    public static let kextBundleIdentifier = VMAppleKRWAnchorStamper.bundleIdentifier

    /// Guest filesystem destination of the VMAppleKRW CLI binary.
    public static let cliGuestPath = "/usr/bin/vmapplekrw"

    /// Guest filesystem destination of the VMAppleKRW libkrw provider library.
    public static let libkrwGuestPath = "/usr/lib/libkrw/libkrw-vmapplekrw.dylib"

    /// Bundled guest-resource filename of the VMAppleKRW CLI binary.
    public static let cliResourceName = "vmapplekrw"

    /// Bundled guest-resource filename of the VMAppleKRW libkrw provider library.
    public static let libkrwResourceName = "libkrw-vmapplekrw.dylib"

    public static let manifest = VPhonePatchSetManifest(
        identifier: identifier,
        name: "VMAppleKRW",
        summary: "Opt-in VMAppleKRW kernel extension and libkrw userspace tools for kernel research",
        patches: [
            VPhonePatchDeclaration(
                identifier: kernelKext,
                title: "VMAppleKRW kernel extension",
                summary: "Links dev.owngoal.libvmapplekrw into the guest kernelcache and stamps its unslid collection, kernel and anchor addresses plus the kernel UUID. Off in every preset; opt in explicitly per VM.",
                target: .firmware(.kernelcache),
                bootEssential: false,
            ),
            VPhonePatchDeclaration(
                identifier: guestTools,
                title: "VMAppleKRW guest tools",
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
