import Foundation

/// What vphone-vm does at boot when capture is on and the capture file cannot be created.
public enum VPhoneBluetoothCaptureChoice: Sendable, Equatable {
    case continueWithoutCapture, cancel, fail

    /// A headless VM never asks and fails. A window continues only when the user confirmed;
    /// a declined or missing answer cancels the launch.
    public static func resolve(headless: Bool, confirmed: Bool?) -> Self {
        if headless { return .fail }
        return confirmed == true ? .continueWithoutCapture : .cancel
    }
}
