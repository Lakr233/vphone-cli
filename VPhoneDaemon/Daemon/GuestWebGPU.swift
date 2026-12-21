import Foundation
import IcliKit

/// Lets WebKit offer WebGPU inside the guest.
///
/// WebKit refuses a WebGPU adapter on a virtual machine: `isPhysicalHardware`
/// in `Source/WebGPU/WebGPU/HardwareCapabilities.mm` reads the sysctl
/// `kern.hv_vmm_present`, and only the user default `WebKitAllowWebGPUOnVMs`
/// lets a VM through. WebKit made that default YES in 317144@main
/// (2026-07-14); iOS 27.0.1 predates it, so `navigator.gpu.requestAdapter()`
/// resolves to null although the paravirtual GPU passes the other two gates
/// (it reports Apple1 to Apple5 and limits above WebGPU's defaults).
///
/// The adapter is created in the WebKit GPU process, an ExtensionKit extension
/// with a container of its own, so its own domain
/// (`com.apple.WebKit.GPU`) is never the file it reads. It does read the
/// global domain of user mobile, which is where the key goes.
///
/// Only on iOS/iPadOS guests with the paravirtual GPU driver installed:
/// tvOS, HomePod, watchOS, and visionOS do not ship MobileSafari WebGPU here.
/// A value already there is left alone, so writing NO by hand turns WebGPU off
/// again. The GPU process reads the key when it starts; one already running
/// keeps its answer until it exits.
///
/// Measured on iOS 27.0.1 (iPhone19,2): an adapter with vendor and
/// architecture `apple`, not a fallback adapter, maxBufferLength 4 GiB;
/// the WebGPU samples (helloTriangle, rotatingCube, computeBoids) render.
enum GuestWebGPU {
    private static let paravirtGPUDriver =
        "/System/Library/Extensions/AppleParavirtGPUMetalIOGPUFamily.bundle"
    private static let domain = ".GlobalPreferences"
    private static let key = "WebKitAllowWebGPUOnVMs"

    static func allowOnStartup() {
        #if !os(tvOS) && !os(watchOS)
        guard GuestRuntimePlatform.isIOS,
              FileManager.default.fileExists(atPath: paravirtGPUDriver)
        else { return }
        let stored = CFPreferencesCopyValue(
            key as CFString,
            domain as CFString,
            "mobile" as CFString,
            kCFPreferencesAnyHost,
        )
        guard stored == nil else { return }
        do {
            _ = try writePreference(domain: domain, key: key, value: .bool(true))
            NSLog(
                "vphoned: WebGPU: %@ stored YES; the WebKit GPU process reads it at its next launch",
                key,
            )
        } catch {
            NSLog("vphoned: WebGPU: %@: %@", key, String(describing: error))
        }
        #endif
    }
}
