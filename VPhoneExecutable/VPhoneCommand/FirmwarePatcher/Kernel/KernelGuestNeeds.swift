// KernelGuestNeeds.swift — Which kernel patches a guest needs because its userland
// is of another release than the kernel it runs on.
//
// Each decision compares one value of the kernel being patched with the same value
// of the guest's own kernel (KernelUserlandInterface), and says why when the patch
// is not needed. No version number takes part.

import Foundation

/// What a comparison says about one patch.
enum KernelGuestNeed: Equatable, Sendable {
    case needed
    /// The kernel already is what the patch makes of it.
    case inPlace
    /// The fact that makes the patch pointless.
    case notNeeded(String)
    /// The value that could not be read. The patch counts as missed.
    case unread(String)
}

/// The kernel being patched beside the kernel the guest's userland was built for.
struct KernelGuestNeeds: Sendable {
    let kernel: KernelUserlandInterface
    let guest: KernelUserlandInterface

    /// The frame an iOS 27 display client hands over. It is what
    /// `kernel-boot-iomfb_swapend` makes a kernel take, and what the larger frame of
    /// a HomeView is converted to in the guest (`dyld-exp-homeview_swapend`).
    static let widerFrameSize: UInt32 = 0x6E0

    /// `kernel-boot-iomfb_swapend`. The kernel compares the size exactly, so a wrong
    /// yes takes the display from a guest that sends the size it takes now.
    var frameSize: KernelGuestNeed {
        guard let taken = kernel.frameSize else { return .unread("the frame size this kernel takes") }
        guard taken < Self.widerFrameSize else {
            return .notNeeded("this kernel takes frames of \(Self.hex(taken)) bytes itself")
        }
        guard let sent = guest.frameSize else { return .unread("the frame size of the guest's own kernel") }
        return sent < Self.widerFrameSize ? .notNeeded("the guest sends frames of \(Self.hex(sent)) bytes") : .needed
    }

    /// `kernel-boot-shared_region_size`.
    var sharedRegionSize: KernelGuestNeed {
        guard let region = kernel.sharedRegionSize else { return .unread("the size of this kernel's shared region") }
        guard region < DyldSharedCacheMaxSlidePatcher.patchedKernelSharedRegionSize else { return .inPlace }
        guard let expected = guest.sharedRegionSize else { return .unread("the shared region size of the guest's own kernel") }
        return expected <= region ? .notNeeded("the guest's shared cache was built for a region of \(Self.hex(expected)) bytes, which this kernel has") : .needed
    }

    /// `kernel-boot-di2`.
    var diskImages: KernelGuestNeed {
        guard let offered = kernel.diskImagesInterface else { return .unread("the disk image interface of this kernel") }
        guard let expected = guest.diskImagesInterface else { return .unread("the disk image interface of the guest's own kernel") }
        return expected <= offered
            ? .notNeeded("this kernel has disk image interface \(offered), the guest's own kernel \(expected)") : .needed
    }

    /// `kernel-cfw-image4_cryptex1_vma2`.
    var mobileAssetTag: KernelGuestNeed {
        guard let tag = kernel.mobileAssetTag else { return .notNeeded("this kernel has no VMA2 MobileAsset chip") }
        guard tag != "c1ma" else { return .inPlace }
        return guest.mobileAssetTag == "c1ma" ? .needed : .notNeeded("the guest does not ask for the c1ma tag")
    }

    /// `kernel-boot-container_manager_upcall_force_success`.
    var containerManager: KernelGuestNeed {
        guard kernel.asksContainerManager else { return .notNeeded("this kernel does not ask containermanagerd at exec") }
        return guest.asksContainerManager ? .notNeeded("the guest's containermanagerd answers this kernel") : .needed
    }

    /// Whether the kernel is of an earlier generation than the guest's userland.
    /// The disk image interface stands for it: the developer disk image is one of
    /// the two things this decides (`mount_apfs` calling mount(2)), and the file
    /// provider trampoline was measured on that pairing only.
    var kernelIsOlder: Bool {
        diskImages == .needed
    }

    /// `kernel-boot-fpfs_scoped_open`.
    var fileProvider: KernelGuestNeed {
        switch diskImages {
        case .needed: .needed
        case let .unread(what): .unread(what)
        case .inPlace, .notNeeded: .notNeeded("vnode_check_open allows every process on this pairing")
        }
    }

    /// Whether the guest's clients are of the generation that sends the wider frame.
    ///
    /// Two patches go by it whose own value is in no kernel we can read: the user
    /// client gate, which denied that generation's backboardd its display, and the
    /// request size of its Neural Engine client. On every kernel read so far the
    /// frame size changed together with them.
    var clientsSendWiderFrame: Bool? {
        guest.frameSize.map { $0 >= Self.widerFrameSize }
    }

    private static func hex(_ value: some BinaryInteger) -> String {
        "0x" + String(value, radix: 16)
    }
}
