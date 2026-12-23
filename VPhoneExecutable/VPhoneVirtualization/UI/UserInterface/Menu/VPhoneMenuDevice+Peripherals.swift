import AppKit
import VPhoneCoreKit

// MARK: - Device Menu Peripherals & Lifecycle

extension VPhoneMenuController {
    /// Replays trackpad scroll and pinch inside the guest instead of letting
    /// AppKit scroll the window. Persisted, so the choice survives relaunches.
    @objc func toggleTrackpadGestures() {
        let enabled = !VPhoneTrackpadGestures.isEnabled
        VPhoneTrackpadGestures.isEnabled = enabled
        trackpadGesturesItem?.state = enabled ? .on : .off
        captureView?.trackpadGesturesEnabled = enabled
    }

    /// Restores the pre-secondary-click behaviour. Persisted, as the trackpad
    /// switch is.
    @objc func toggleRightClickHome(_ sender: NSMenuItem) {
        let enabled = !VPhoneSecondaryClickHome.isEnabled
        VPhoneSecondaryClickHome.isEnabled = enabled
        sender.state = enabled ? .on : .off
    }

    /// Saved for every window of every machine, as the trackpad switch is.
    @objc func setGuestMouseMode(_ sender: NSMenuItem) {
        guard let mode = (sender.representedObject as? String).flatMap(VPhoneGuestMouseMode.init(rawValue:)) else { return }
        VPhoneGuestMouseMode.current = mode
        for item in mouseModeItems {
            item.state = item.representedObject as? String == mode.rawValue ? .on : .off
        }
        captureView?.mouseMode = mode
    }

    @objc func toggleMouseCapture() {
        guard let captureView else { return }
        captureView.setMouseCaptured(!captureView.isMouseCaptured)
    }

    /// One row for both directions. Only Release Mouse has the shortcut: capture
    /// starts from the menu, never from a key.
    func updateMouseCaptureItem(captured: Bool) {
        mouseCaptureItem?.title = VPhoneLocalization.text(captured ? "Release Mouse" : "Capture Mouse")
        mouseCaptureItem?.keyEquivalent = captured ? "m" : ""
        mouseCaptureItem?.keyEquivalentModifierMask = [.control, .option]
    }

    func updateExternalDisplayAvailability(available: Bool) {
        externalDisplayItem?.isEnabled = available
        for item in externalDisplayItem?.submenu?.items ?? [] {
            item.isEnabled = available
        }
    }

    @objc func connectExternal1080p() { connectExternalDisplay(width: 1920, height: 1080) }
    @objc func connectExternal4K() { connectExternalDisplay(width: 3840, height: 2160) }
    private func connectExternalDisplay(width: Int, height: Int) {
        guard !externalDisplayWindow.isConfiguring else { return }
        Task {
            do { try await externalDisplayWindow.connect(width: width, height: height) }
            catch {
                VPhoneAlert.present(
                    title: "Unable to Connect External Display",
                    message: error.localizedDescription,
                    style: .warning,
                )
            }
        }
    }
    @objc func disconnectExternalDisplay() {
        if externalDisplayWindow.window?.isVisible == true { externalDisplayWindow.close() }
        else { externalDisplayWindow.disconnect() }
    }

    /// Saved to this machine's config.plist; it takes effect from the next
    /// guest start and does not unlock the guest now.
    @objc func toggleUnlockAtStartup() {
        let enabled = !control.unlocksAtStartup
        do {
            try onUnlockAtStartupChange?(enabled)
            control.unlocksAtStartup = enabled
            unlockAtStartupItem?.state = enabled ? .on : .off
        } catch {
            VPhoneAlert.present(
                title: "Unable to Change Unlock at Startup",
                message: error.localizedDescription,
                style: .warning,
            )
        }
    }

    /// Shows the guest's frame rate in the window subtitle. Persisted.
    @objc func toggleFrameRateDisplay(_ sender: NSMenuItem) {
        let enabled = !VPhoneFrameRateDisplay.isEnabled
        VPhoneFrameRateDisplay.isEnabled = enabled
        sender.state = enabled ? .on : .off
        onFrameRateDisplayChange?(enabled)
    }

    /// Draws the device around the guest's screen. Persisted.
    @objc func toggleDeviceFrameDisplay(_ sender: NSMenuItem) {
        // Another machine's window may have changed the setting since.
        let enabled = sender.state != .on
        VPhoneDeviceFrameDisplay.isEnabled = enabled
        sender.state = enabled ? .on : .off
        onDeviceFrameDisplayChange?(enabled)
    }

    // MARK: - Restart

    func updateRestartAvailability(available: Bool) {
        restartGuestItem?.isEnabled = available
    }

    @objc func chooseBluetoothController() {
        onBluetoothController?()
    }

    @objc func restartGuest() {
        VPhoneAlert.present(
            title: "Restart the guest?",
            message: "Apps in the guest quit. The guest agent reconnects after the guest starts up.",
            style: .warning,
            buttons: ["Restart Guest", "Cancel"],
        ) { response in
            guard response == .alertFirstButtonReturn else { return }
            Task {
                do {
                    try await self.resumeIfPaused()
                    try await self.control.restartGuest()
                } catch let VPhoneGuestControl.ControlError.guestError(message) {
                    print("[restart] guest refused: \(message)")
                    VPhoneAlert.present(
                        title: "Unable to Restart Guest",
                        message: "The guest refused the restart request.",
                        style: .warning,
                    )
                } catch {
                    // The guest restarts before it replies, so the connection
                    // drops. onDisconnect updates the menus.
                }
            }
        }
    }

    // MARK: - Shut Down

    func updateShutDownAvailability(available: Bool) {
        shutDownGuestItem?.isEnabled = available
    }

    @objc func shutDownGuest() {
        VPhoneAlert.present(
            title: "Shut down the guest?",
            message: "Apps in the guest quit and the virtual machine stops. This window closes when the guest has shut down.",
            style: .warning,
            buttons: ["Shut Down Guest", "Cancel"],
        ) { response in
            guard response == .alertFirstButtonReturn else { return }
            Task {
                do {
                    try await self.resumeIfPaused()
                    try await self.control.shutDownGuest()
                } catch let VPhoneGuestControl.ControlError.guestError(message) {
                    print("[shutdown] guest refused: \(message)")
                    VPhoneAlert.present(
                        title: "Unable to Shut Down Guest",
                        message: "The guest refused the shutdown request.",
                        style: .warning,
                    )
                } catch {
                    // The guest can stop before it replies, so the connection
                    // drops. The process exits when the virtual machine stops.
                }
            }
        }
    }

    // MARK: - visionOS Environment

    func buildVisionOSImmersionMenu() -> NSMenuItem {
        visionOSImmersionChoices = VPhoneVisionOSImmersionModel.Level.allCases.map { level in
            let choice = makeItem(level.title, action: #selector(setVisionOSImmersion(_:)))
            choice.representedObject = level.rawValue
            choice.isEnabled = false
            return choice
        }
        let item = makeSubmenu("Environment Immersion", symbol: "mountain.2", [visionOSImmersionChoices])
        item.isHidden = true
        item.isEnabled = false
        item.toolTip = VPhoneLocalization.text("Choose an environment in Home View, then adjust its immersion.")
        visionOSImmersionItem = item
        return item
    }

    func updateVisionOSImmersionAvailability(connected: Bool, capabilities: [String]) {
        visionOSImmersionModel.updateConnection(connected: connected, capabilities: capabilities)
        updateVisionOSImmersionMenuState()
    }

    private func updateVisionOSImmersionMenuState() {
        visionOSImmersionItem?.isHidden = !visionOSImmersionModel.isVisible
        visionOSImmersionItem?.isEnabled = visionOSImmersionModel.isEnabled
        for choice in visionOSImmersionChoices { choice.isEnabled = visionOSImmersionModel.isEnabled }
    }

    @objc func setVisionOSImmersion(_ sender: NSMenuItem) {
        guard control.isConnected, control.guestCapabilities.contains("visionos_immersion"),
              let value = sender.representedObject as? Double,
              let level = VPhoneVisionOSImmersionModel.Level(rawValue: value),
              visionOSImmersionModel.isEnabled else { return }
        // Disable the actions before scheduling the asynchronous request.
        visionOSImmersionItem?.isEnabled = false
        for choice in visionOSImmersionChoices { choice.isEnabled = false }
        Task {
            do {
                try await visionOSImmersionModel.setLevel(level)
            } catch {
                VPhoneAlert.present(
                    title: "Unable to Change Environment Immersion",
                    message: error.localizedDescription,
                    style: .warning,
                )
            }
            updateVisionOSImmersionMenuState()
        }
    }
}
