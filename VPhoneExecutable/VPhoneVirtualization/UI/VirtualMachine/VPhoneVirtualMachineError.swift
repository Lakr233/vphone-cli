import Foundation

enum VPhoneVirtualMachineError: Error, CustomStringConvertible {
    case hardwareModelNotSupported
    case romNotFound(String)
    case diskNotFound(String)
    case invalidKernelDebugPort(Int)
    case apiSocketUnavailable
    /// A dongle dialog was cancelled.
    case bluetoothBootDeclined(vmName: String)
    /// A headless VM found no free dongle.
    case bluetoothDongleUnavailable(_ reason: String, vmName: String)
    /// Capture is on and the capture file could not be created.
    case bluetoothCaptureUnavailable(path: String, reason: String, vmName: String)

    var description: String {
        switch self {
        case .hardwareModelNotSupported:
            """
            PV=3 hardware model not supported. Check:
              1. macOS >= 15.0 (Sequoia)
              2. Signed with com.apple.private.virtualization + \
            com.apple.private.virtualization.security-research
              3. SIP/AMFI disabled
            """
        case let .romNotFound(p):
            "ROM not found: \(p)"
        case let .diskNotFound(p):
            "Disk image not found: \(p)"
        case let .invalidKernelDebugPort(port):
            "Invalid kernel debug port: \(port) (expected 6000...65535)"
        case .apiSocketUnavailable:
            "VM has no VSOCK device for the API proxy"
        case let .bluetoothBootDeclined(vmName):
            "Hardware Bluetooth is on and the VM was not started. Turn it off with vm config \(vmName) --no-hardware-bluetooth to boot without one."
        case let .bluetoothDongleUnavailable(reason, vmName):
            "Hardware Bluetooth is on, but \(reason). Plug in a free USB Bluetooth dongle, or turn it off with vm config \(vmName) --no-hardware-bluetooth."
        case let .bluetoothCaptureUnavailable(path, reason, vmName):
            "Bluetooth capture is on, but \(path) cannot be created: \(reason). Fix the cause, or turn capture off with vm config \(vmName) --no-bluetooth-capture."
        }
    }
}
