import Foundation
import VPhoneCoreKit

// MARK: - VirtIO Memory Balloon

/// Host-side facts about the VirtIO traditional memory balloon
/// (`VIRTIO_ID_BALLOON`, deviceID = 5) that vphone-hv emulates in
/// `libvphone_hv.a`.
///
/// Pairs with the `kernel-cfw-virtio_balloon` guest kernel patch, which fixes
/// `AppleVirtIOBalloonMemory`'s 4 KiB PFN / 16 KiB hardware-page ratio across
/// inflate and deflate, so the session can hand inflated 16 KiB guest pages
/// back to the host.
enum VPhoneVirtioMemoryBalloonDevice {
    static let virtioPageSize: UInt64 = 0x1000
    static let hostPageSize: UInt64 = 0x4000
    static let pfnsPerHostPage: UInt64 = hostPageSize / virtioPageSize

    static let kernelPatchIdentifier = "kernel-cfw-virtio_balloon"

    enum BalloonControlError: LocalizedError, CustomStringConvertible {
        case invalidTargetMB(Int, minMB: Int, maxMB: Int)
        case invalidFloorMB(Int, minMB: Int, maxMB: Int)

        var errorDescription: String? {
            switch self {
            case let .invalidTargetMB(requested, minMB, maxMB):
                "target_mb (\(requested)) must be between \(minMB) and \(maxMB)"
            case let .invalidFloorMB(requested, minMB, maxMB):
                "min_mb (\(requested)) must be between \(minMB) and \(maxMB) (or 0 to clear)"
            }
        }

        var description: String { errorDescription ?? "invalid balloon request" }
    }

    enum HostPressureLevel: String, Sendable {
        case normal
        case warning
        case critical
    }

    // MARK: - Patch Receipt Check

    /// Returns true only when `PatchReceipt.plist` inside `bundleURL` records
    /// `kernel-cfw-virtio_balloon` under `Parts.kernelcache.Patches`.
    /// Never activate the balloon against an unpatched stock kernel, whose
    /// `AppleVirtIOBalloonMemory` divides `0x4000` by `1 << PAGE_SHIFT` (`= 1`)
    /// and traps guest RAM on deflate (`kIOReturnUnderflow`).
    static func bundleSupportsPatchedBalloon(at bundleURL: URL) -> Bool {
        let receiptURL = bundleURL.appendingPathComponent("PatchReceipt.plist", isDirectory: false)
        guard (try? VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: receiptURL)) == true,
              let data = try? Data(contentsOf: receiptURL),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let parts = plist["Parts"] as? [String: Any],
              let kernelPart = parts["kernelcache"] as? [String: Any],
              let patches = kernelPart["Patches"] as? [String]
        else { return false }
        return patches.contains(kernelPatchIdentifier)
    }
}
