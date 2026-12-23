import Foundation

@main
struct VisionOSRuntimeTests {
    static func main() {
        for name in ["xrOS", "visionOS"] {
            precondition(GuestRuntimePlatform.isVisionOS(productName: name))
        }
        precondition(GuestRuntimePlatform.isVisionOS(productName: "iPhone OS", machine: "RealityDevice14,1"))
        precondition(!GuestRuntimePlatform.isVisionOS(productName: "iPhone OS", machine: "iPad16,1"))
        for name: String? in [nil, "iPhone OS", "iOS", "tvOS", "darwinOS", "visionOS Simulator"] {
            precondition(!GuestRuntimePlatform.isVisionOS(productName: name))
        }
        precondition(GuestRuntimePlatform.isIOS(productName: "iPhone OS"))
        precondition(GuestRuntimePlatform.isIOS(productName: "iPhone OS", isVisionOS: false))
        precondition(!GuestRuntimePlatform.isIOS(productName: "iPhone OS", isVisionOS: true))
        for name: String? in [nil, "", "Apple TVOS", "Watch OS", "AudioOS", "xrOS", "visionOS", "macOS"] {
            precondition(!GuestRuntimePlatform.isIOS(productName: name))
        }
        // The touchscreen vphoned registers, by the guest's ProductName. A Vision
        // Pro reports its own name or, through iPad compatibility, iPhone OS.
        for (name, isVisionOS, registers): (String?, Bool, Bool) in [
            ("iPhone OS", false, true),
            ("iPhone OS", true, true),
            ("xrOS", true, true),
            ("visionOS", true, true),
            ("Apple TVOS", false, false),
            ("Watch OS", false, false),
            ("AudioOS", false, false),
            (nil, false, false),
        ] {
            precondition(
                GuestRuntimePlatform.registersTouchscreen(productName: name, isVisionOS: isVisionOS) == registers,
                "touchscreen for \(name ?? "no name"), visionOS \(isVisionOS)",
            )
        }
        let capabilities = Set(GuestRuntimePlatform.visionOSCapabilities)
        precondition(capabilities.isSuperset(of: ["touch", "touch2", "hid", "apps", "url", "ipa_install", "bootstrap_install", "bootstrap_uninstall", "bootstrap_rootless_only"]))
        precondition(capabilities.isDisjoint(with: ["camera", "touch_edge", "keychain", "location", "screen_unlock", "environment_update"]))
        print("visionOS runtime classification and capability policy passed")
    }
}
