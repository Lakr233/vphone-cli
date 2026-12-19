import Foundation

// MARK: - Frame Rate Display

/// Whether the window shows the guest's frame rate. Off unless asked for.
/// The rate is the frames the session presented over the last second.
enum VPhoneFrameRateDisplay {
    private static let enabledKey = "frameRateDisplayEnabled"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }
}
