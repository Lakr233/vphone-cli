import ArgumentParser
import Foundation
import VPhoneCoreKit

/// The half of VPhoneBootCommand that needs the VM process. The options
/// themselves live in VPhoneCoreKit so vphone-cli can parse and forward them
/// without linking any of this.
extension VPhoneBootCommand {
    /// Resolve final options by merging manifest values.
    func resolveOptions() throws -> VPhoneVirtualMachine.Options {
        // config.plist is rewritten on first boot; a symbolic link here would
        // be read from and written back through to a file outside the bundle.
        guard try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: config) else {
            throw VPhoneManifestError.loadFailed(path: config.path)
        }
        let manifest = try VPhoneVirtualMachineManifest.load(from: config)
        print("[vphone] Loaded VM manifest from \(config.path)")

        let vmDir = config.deletingLastPathComponent()
        if let snapDir = snapshotLoad, !snapDir.isEmpty {
            let bundle = VPhoneBundle(url: vmDir, manifest: manifest)
            try VPhoneBundleActivity.requireStopped(bundle)
        }
        let enabledFeatures = try parsedEnabledFeatures()
        if dfu, !enabledFeatures.isEmpty {
            throw ValidationError("`--enable-feature` is unavailable with `--dfu`.")
        }
        let isVisionOSGuest = manifest.guestDevice.family == .vision
        let restoredVisionOSVersion = isVisionOSGuest
            ? VPhoneRestoreInfo.load(fromBundle: VPhoneBundle(url: vmDir, manifest: manifest))?.ios.version
            : nil

        return try VPhoneVirtualMachine.Options(
            configURL: config,
            nvramURL: manifest.resolve(path: manifest.nvramStorage, in: vmDir),
            disk: VPhoneMachineDisk(of: VPhoneBundle(url: vmDir, manifest: manifest)),
            cpuCount: Int(manifest.cpuCount),
            memorySize: manifest.memorySize,
            minimumMemorySize: manifest.minimumMemorySize,
            sepStorageURL: manifest.resolve(path: manifest.sepStorage, in: vmDir),
            screenWidth: manifest.screenConfig.width,
            screenHeight: manifest.screenConfig.height,
            screenPPI: manifest.screenConfig.pixelsPerInch,
            screenScale: manifest.screenConfig.scale,
            screenRefreshRate: VPhoneDisplayRefreshRate.hertz(forMachineAt: vmDir, family: manifest.guestDevice.family),
            kernelDebugPort: kernelDebugPort,
            isDFU: dfu,
            isRamdisk: ramdisk,
            headless: noGraphics,
            snapshotLoadDir: snapshotLoad,
            enabledFeatures: enabledFeatures,
            guestFamily: manifest.guestDevice.family,
            guestDevice: manifest.guestDevice,
            isPadGuest: manifest.guestDevice.isPad,
            usesTVOS: manifest.guestDevice.usesTVOS,
            isTVGuest: manifest.guestDevice.family == .appleTV,
            isHomePodGuest: manifest.guestDevice.family == .homePod,
            isHomeViewGuest: manifest.guestDevice.family == .homeView,
            isWatchGuest: manifest.guestDevice.family == .watch,
            isVisionOSGuest: isVisionOSGuest,
            restoredVisionOSVersion: restoredVisionOSVersion,
            isFoldableGuest: manifest.guestDevice.isFoldable
        )
    }
}
