import Foundation
import Darwin

/// visionOS runs the iOS agent through its iPad compatibility environment.
/// Compile-time os(iOS) alone must not select iPhone startup policy there.
enum GuestRuntimePlatform {
    /// SystemVersion.plist's `ProductName`: "iPhone OS", "Apple TVOS", "xrOS", …
    /// Read without UIKit, so any thread may ask.
    static let productName: String =
        NSDictionary(contentsOfFile: "/System/Library/CoreServices/SystemVersion.plist")?["ProductName"] as? String ?? ""

    /// `hw.machine`, such as `RealityDevice14,1`; empty when the kernel does not say.
    static let machine: String = {
        var size = 0
        guard sysctlbyname("hw.machine", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.machine", &bytes, &size, nil, 0) == 0 else { return "" }
        return String(cString: bytes)
    }()

    static let isVisionOS: Bool = isVisionOS(productName: productName, machine: machine)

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

    /// A HomeView guest runs tvOS and the tvOS agent, like Apple TV and HomePod,
    /// but is worked by touch. Only its machine name tells it apart.
    static let isHomeView: Bool = isHomeView(machine: machine)

    static func isHomeView(machine: String) -> Bool {
        machine.hasPrefix("HomeAccessory")
    }

    /// Whether vphoned gives this guest a touchscreen (`vp_touchscreen_start`).
    /// vphone-hv has none, and backboardd drops injected touches without one.
    static let registersTouchscreen = registersTouchscreen(productName: productName, isVisionOS: isVisionOS, isHomeView: isHomeView)

    /// iPhone, iPad, HomeView and Vision Pro guests. Apple TV and HomePod have
    /// no touchscreen to stand in for; on Apple Watch guests, which had one from
    /// Virtualization.framework in 2.x, it is not checked yet.
    static func registersTouchscreen(productName: String?, isVisionOS: Bool = false, isHomeView: Bool = false) -> Bool {
        isVisionOS || isHomeView || productName == "iPhone OS"
    }

    static let visionOSCapabilities = [
        "touch", "touch2", "hid", "apps", "url", "ipa_install", "bootstrap_install", "bootstrap_packages",
        "bootstrap_uninstall", "bootstrap_rootless_only", "files", "port_forward", "device_info", "processes", "services",
    ]
}
