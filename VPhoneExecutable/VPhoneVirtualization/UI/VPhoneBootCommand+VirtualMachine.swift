import Foundation
import VPhoneCoreKit

/// The half of VPhoneBootCommand that needs the Virtualization framework. The
/// options themselves live in VPhoneCoreKit so vphone-cli can parse and forward
/// them without linking any of this.
extension VPhoneBootCommand {
    /// Resolve final options by merging manifest values.
    func resolveOptions(
        defaultBackend: VPhoneBackend = .pv3,
        hypervisorHooks: VPhoneHypervisorHooks? = nil,
    ) throws -> VPhoneVirtualMachine.Options {
        // config.plist is rewritten on first boot; a symbolic link here would
        // be read from and written back through to a file outside the bundle.
        guard try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: config) else {
            throw VPhoneManifestError.loadFailed(path: config.path)
        }
        let manifest = try VPhoneVirtualMachineManifest.load(from: config)
        print("[vphone] Loaded VM manifest from \(config.path)")

        let vmDir = config.deletingLastPathComponent()
        let isVisionOSGuest = manifest.guestDevice.family == .vision
        let restoredVisionOSVersion = isVisionOSGuest
            ? VPhoneRestoreInfo.load(fromBundle: VPhoneBundle(url: vmDir, manifest: manifest))?.ios.version
            : nil

        return try VPhoneVirtualMachine.Options(
            configURL: config,
            romURL: manifest.romImages.map { try manifest.resolve(path: $0.avpBooter, in: vmDir) },
            nvramURL: manifest.resolve(path: manifest.nvramStorage, in: vmDir),
            diskURL: manifest.resolve(path: manifest.diskImage, in: vmDir),
            cpuCount: Int(manifest.cpuCount),
            memorySize: manifest.memorySize,
            minimumMemorySize: manifest.minimumMemorySize,
            sepStorageURL: manifest.resolve(path: manifest.sepStorage, in: vmDir),
            sepRomURL: manifest.romImages.map { try manifest.resolve(path: $0.avpSEPBooter, in: vmDir) },
            screenWidth: manifest.screenConfig.width,
            screenHeight: manifest.screenConfig.height,
            screenPPI: manifest.screenConfig.pixelsPerInch,
            screenScale: manifest.screenConfig.scale,
            kernelDebugPort: kernelDebugPort,
            isDFU: dfu,
            headless: noGraphics,
            backend: backend ?? defaultBackend,
            hypervisorHooks: hypervisorHooks,
            guestFamily: manifest.guestDevice.family,
            isPadGuest: manifest.guestDevice.isPad,
            usesTVOS: manifest.guestDevice.usesTVOS,
            isTVGuest: manifest.guestDevice.family == .appleTV,
            isHomePodGuest: manifest.guestDevice.family == .homePod,
            isHomeViewGuest: manifest.guestDevice.family == .homeView,
            isWatchGuest: manifest.guestDevice.family == .watch,
            isVisionOSGuest: isVisionOSGuest,
            restoredVisionOSVersion: restoredVisionOSVersion,
            isFoldableGuest: manifest.guestDevice == .iPhone19_4
        )
    }
}
