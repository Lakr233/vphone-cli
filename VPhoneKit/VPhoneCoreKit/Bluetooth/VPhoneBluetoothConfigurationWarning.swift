import Foundation

/// The hardware Bluetooth host option and the guest patch that lets bluetoothd
/// use the dongle are set independently. When they disagree the dongle cannot
/// work (or the patch does nothing), so the CLI says so.
public enum VPhoneBluetoothConfigurationWarning {
    public static let patchID = "system-bluetoothd-exp-hci_transport"

    /// The one-line warning when the two settings disagree, else nil.
    public static func line(hardwareBluetooth: Bool, patchSelected: Bool, vmName: String) -> String? {
        switch (hardwareBluetooth, patchSelected) {
        case (true, false):
            "warning: hardware Bluetooth is on but guest patch \(patchID) is not selected; the guest cannot use the dongle. Select it with fw set-patches, then run cfw update-environment."
        case (false, true):
            "warning: guest patch \(patchID) is selected but hardware Bluetooth is off; turn it on with vm config \(vmName) --hardware-bluetooth."
        default:
            nil
        }
    }
}
