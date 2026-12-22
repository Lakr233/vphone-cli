import Foundation

// MARK: - Device Frame Display

/// Whether the window draws the device around the guest's screen, which cuts
/// the screen to the device's rounded corners. Off unless asked for.
enum VPhoneDeviceFrameDisplay {
    private static let enabledKey = "deviceFrameDisplayEnabled"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }
}
