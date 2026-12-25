// FirmwareGuestDisplayPatchSet.swift — Manifest for the guest display path.
//
// IOMFB talks to a framebuffer that does not exist on a research board. A 27
// base routes the swap through the kernel. That kernel accepts a frame of one
// size only, and a cloudOS kernel is often not the one the userland was built
// for. So the swap-end patch is on for every guest and asks no version: the
// installer reads the size the userland submits and the one the guest's own
// kernel accepts, and the two decide. Equal sizes need nothing, as for an 18.x
// userland on its own release's kernel, where a resized structure would fail
// (`swap_end returned error e00002c2`, a black screen).
//
// The paravirtual GPU reports no framebuffer compression, so a 27 iPad in
// landscape would scan out of a rotated framebuffer texture that loses
// shape-layer content (the pointer's arrow). The QuartzCore patch keeps the
// framebuffer panel-native, as on real devices.

import Foundation
import VPhonePatchKit

public enum FirmwareGuestDisplayPatchSet {
    public static let identifier = "com.vphone.patchset.guest.display"
    public static let swapEnd = "dyld-boot-iomfb_swapend"
    public static let homeViewSwapEnd = "dyld-exp-homeview_swapend"
    public static let homeView273 = VPhoneVersionRequirement.release(major: 27, minor: 3)

    public static let manifest = VPhonePatchSetManifest(
        identifier: identifier,
        name: "Guest Display",
        summary: "IOMFB patches that let the guest present a frame on the virtual display, and keep its framebuffer panel-native",
        patches: [
            VPhonePatchDeclaration(
                identifier: "dyld-boot-iomfb_force_kern",
                title: "IOMFB force kernel swap",
                summary: "Routes the 27 display swap through the kernel, where the virtual framebuffer lives.",
                target: .dyldSharedCache,
                applicability: VPhonePatchApplicability(iOSBase: .major(27)),
                bootEssential: true,
            ),
            VPhonePatchDeclaration(
                identifier: homeViewSwapEnd,
                title: "HomeView framebuffer layout",
                summary: "Converts the swap HomeView submits to the layout the guest's kernel accepts, by the sizes read from both. Without it a HomeView whose swap is newer than its kernel boots to a black display.",
                target: .dyldSharedCache,
            ),
            VPhonePatchDeclaration(
                identifier: quartzCoreUnrotatedFramebuffer,
                title: "Panel-native framebuffer in landscape",
                summary: "Keeps the render server's framebuffer in the panel's native orientation, as on devices with framebuffer compression. The paravirtual GPU drops shape-layer content from a rotated framebuffer, which hides the iPad pointer in landscape.",
                target: .dyldSharedCache,
                applicability: VPhonePatchApplicability(iOSBase: .major(27)),
            ),
            VPhonePatchDeclaration(
                identifier: swapEnd,
                title: "IOMFB swap-end structure",
                summary: "Converts or resizes the swap the system submits to the layout the guest's kernel accepts, by the sizes read from both. Without it a system whose swap differs from its kernel's leaves the VM window black.",
                target: .dyldSharedCache,
                bootEssential: true,
            ),
        ],
        requires: ["vphone.guest.system"],
        provides: ["vphone.guest.display"],
        after: ["vphone.guest.system"],
    )

    /// QuartzCore: no rotated framebuffer texture on a GPU without compression.
    public static let quartzCoreUnrotatedFramebuffer = "dyld-cfw-quartzcore_unrotated_framebuffer"
}
