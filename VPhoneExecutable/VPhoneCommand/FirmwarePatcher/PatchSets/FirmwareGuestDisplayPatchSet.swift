// FirmwareGuestDisplayPatchSet.swift — Manifest for the guest display path.
//
// IOMFB talks to a framebuffer that does not exist on a research board. Which
// patch is needed depends on the userland: a 27 base routes the swap through the
// kernel, while 26.0 and 18.x only need the swap-end structure resized. 27.3
// needs both, and its structure converted, since it submits a new layout that no
// cloudOS kernel accepts; the installer reads the accepted size from the guest's
// own kernel. The legacy resize is for a 26.x kernel: an 18.x userland on its own
// release's research board kernel submits the structure that kernel expects, and
// the resized one fails (`swap_end returned error e00002c2`, a black screen).
// The installer leaves it out on a cloudOS 27 kernel.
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
                summary: "Converts the swap HomeView 27.3 submits to the layout the 26.4 kernel with the 27 swap handler reads. Without it HomeView 27.3 boots to a black display.",
                target: .dyldSharedCache,
                applicability: VPhonePatchApplicability(
                    iOSBase: homeView273,
                    cloudOS: .release(major: 26, minor: 4),
                ),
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
                summary: "Converts the swap a 27.3+ userland submits to the layout the guest's kernel accepts, and resizes the one of 26.0, 18.x or experimental 17.7/16.x on a 26.x kernel. Without it the VM window stays black.",
                target: .dyldSharedCache,
                applicability: VPhonePatchApplicability(
                    iOSBase: .oneOf([.atLeast(major: 27, minor: 3), .release(major: 26, minor: 0), .major(18), .major(17), .major(16)]),
                    cloudOS: .atLeast(major: 26, minor: 0),
                ),
                bootEssential: true,
            ),
        ],
        requires: ["vphone.guest.system"],
        provides: ["vphone.guest.display"],
        after: ["vphone.guest.system"],
    )

    /// QuartzCore: no rotated framebuffer texture on a GPU without compression.
    public static let quartzCoreUnrotatedFramebuffer = "dyld-cfw-quartzcore_unrotated_framebuffer"

    /// The swap-end target size the verb is invoked with for 26.0 and older.
    public static let swapEndTargetSize = "0x560"
}
