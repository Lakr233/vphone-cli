import Foundation

// MARK: - USB/IP

/// Offers the guest's USB device to a USB/IP client on this Mac, which plugs it
/// into macOS, so Finder, Xcode and `devicectl` can use the guest. The server is
/// in `VPhoneHypervisor/vphone_hv_usb_export.c`. It listens only on request, on
/// 127.0.0.1, for one client, and never starts again by itself.
extension VPhoneVirtualMachine {
    enum USBIPUnavailable: String, Error, CustomStringConvertible {
        case dfu
        case paused
        case starting

        var description: String {
            switch self {
            case .dfu: "the machine is in DFU mode"
            case .paused: "the guest is paused"
            case .starting: "the guest has not finished starting"
            }
        }
    }

    /// Why the device cannot be offered now. Restores run in DFU mode, so they
    /// never get here, and the guest has to have started normally.
    private func usbIPObstacle(guestAnswers: Bool) -> USBIPUnavailable? {
        if hypervisorBackend.isDFU { return .dfu }
        if isPaused { return .paused }
        return guestAnswers && hypervisorBackend.usbIPState.isReady ? nil : .starting
    }

    func usbIPStatus(guestAnswers: Bool) -> [String: Any] {
        let state = hypervisorBackend.usbIPState
        var status: [String: Any] = [
            "listening": state.isListening,
            "attached": state.isAttached,
            "bus_id": "1-1",
            "available": true,
        ]
        if state.isListening { status["port"] = Int(state.port) }
        if !state.isListening, !state.isAttached, let obstacle = usbIPObstacle(guestAnswers: guestAnswers) {
            status["available"] = false
            status["reason"] = obstacle.rawValue
            status["message"] = obstacle.description
        }
        return status
    }

    func startUSBIP(guestAnswers: Bool) throws {
        let state = hypervisorBackend.usbIPState
        if state.isListening || state.isAttached { return }
        if let obstacle = usbIPObstacle(guestAnswers: guestAnswers) { throw obstacle }
        try hypervisorBackend.startUSBIP()
    }

    /// Waits until the client is gone, which takes the guest's answer to a bus reset.
    func stopUSBIP() async {
        hypervisorBackend.stopUSBIP()
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(6)
        while clock.now < deadline {
            let state = hypervisorBackend.usbIPState
            if !state.isListening, !state.isAttached { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
