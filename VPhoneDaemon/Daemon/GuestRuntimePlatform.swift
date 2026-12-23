import Foundation
import Darwin

/// visionOS runs the iOS agent through its iPad compatibility environment.
/// Compile-time os(iOS) alone must not select iPhone startup policy there.
enum GuestRuntimePlatform {
    /// SystemVersion.plist's `ProductName`: "iPhone OS", "Apple TVOS", "xrOS", …
    /// Read without UIKit, so any thread may ask.
    static let productName: String =
        NSDictionary(contentsOfFile: "/System/Library/CoreServices/SystemVersion.plist")?["ProductName"] as? String ?? ""

    static let isVisionOS: Bool = {
        var size = 0
        var machine = ""
        if sysctlbyname("hw.machine", nil, &size, nil, 0) == 0, size > 0 {
            var bytes = [CChar](repeating: 0, count: size)
            if sysctlbyname("hw.machine", &bytes, &size, nil, 0) == 0 {
                machine = String(cString: bytes)
            }
        }
        return isVisionOS(productName: productName, machine: machine)
    }()

    static func isVisionOS(productName: String?, machine: String = "") -> Bool {
        productName == "xrOS" || productName == "visionOS" || machine.hasPrefix("RealityDevice")
    }

    /// True only on native iOS / iPadOS guests (not tvOS, HomePod, watchOS,
    /// or visionOS's iPad compatibility environment).
    static let isIOS: Bool = {
        #if !os(tvOS) && !os(watchOS)
        isIOS(productName: productName, isVisionOS: isVisionOS)
        #else
        false
        #endif
    }()

    static func isIOS(productName: String?, isVisionOS: Bool = false) -> Bool {
        !isVisionOS && productName == "iPhone OS"
    }

    /// Whether vphoned gives this guest a touchscreen (`vp_touchscreen_start`).
    /// vphone-hv has none, and backboardd drops injected touches without one.
    static let registersTouchscreen = registersTouchscreen(productName: productName, isVisionOS: isVisionOS)

    /// iPhone, iPad, Apple Watch and Vision Pro guests. Apple TV and HomePod
    /// have no touchscreen to stand in for; on HomeView guests, which had one
    /// from Virtualization.framework in 2.x, it is not checked yet.
    static func registersTouchscreen(productName: String?, isVisionOS: Bool = false) -> Bool {
        isVisionOS || productName == "iPhone OS" || productName == "Watch OS"
    }

    static let visionOSCapabilities = [
        "touch", "touch2", "hid", "apps", "url", "ipa_install", "bootstrap_install", "bootstrap_packages",
        "bootstrap_uninstall", "bootstrap_rootless_only", "files", "port_forward", "device_info", "processes", "services",
    ]
}
