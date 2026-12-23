import AppKit
import VPhoneCoreKit

// MARK: - Device Menu

/// The phone's buttons and input, the UDID it gives provisioning profile
/// checks, and restarting it. Sensor overrides live
/// in the Features menu.
extension VPhoneMenuController {
    func buildDeviceMenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Device", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Device")
        menu.autoenablesItems = false
        menu.addItem(makePanelItem(.controls, "Controls", keyEquivalent: "k", symbol: "slider.horizontal.3"))
        let remote = makeItem(
            "Apple TV Remote", action: #selector(showTVRemote),
            keyEquivalent: "r", modifiers: [.command, .option], symbol: "appletvremote.gen2",
        )
        remote.isHidden = true
        tvRemoteItem = remote
        menu.addItem(remote)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(makeItem(
            "Home Screen",
            action: #selector(sendHome),
            keyEquivalent: "h",
            modifiers: [.command, .shift],
            symbol: "house",
        ))
        // Shown only for an Apple TV guest; see `showsTVControls`.
        let controlCenter = makeItem(
            "Control Center",
            action: #selector(sendTVControlCenter),
            keyEquivalent: "t",
            modifiers: [.command, .shift],
            symbol: "switch.2",
        )
        controlCenter.isHidden = true
        tvControlCenterItem = controlCenter
        menu.addItem(controlCenter)
        // iOS has no back key, so this item and the Esc key both replay the
        // system back gesture. The key equivalent is here so the menu can show
        // it; VPhoneApplication intercepts Esc before the menu is consulted,
        // because AppKit's matching for a bare Esc missed presses.
        menu.addItem(makeItem(
            "Back",
            action: #selector(sendBack),
            keyEquivalent: "\u{1b}",
            modifiers: [],
            symbol: "arrow.uturn.backward",
        ))
        // Shown only for an Apple Watch guest; see `showsWatchControls`.
        let sideButton = makeItem("Side Button", action: #selector(sendWatchSideButton), symbol: "button.vertical.right.press")
        sideButton.isHidden = true
        watchSideButtonItem = sideButton
        menu.addItem(sideButton)
        menu.addItem(buildVisionOSImmersionMenu())
        menu.addItem(makeItem("Power", action: #selector(sendPower), symbol: "power"))
        menu.addItem(makeItem("Volume Up", action: #selector(sendVolumeUp), symbol: "speaker.plus"))
        menu.addItem(makeItem("Volume Down", action: #selector(sendVolumeDown), symbol: "speaker.minus"))
        menu.addItem(NSMenuItem.separator())
        let rotateLeft = makeItem(
            "Rotate Left",
            action: #selector(rotateLeft),
            keyEquivalent: String(UnicodeScalar(NSLeftArrowFunctionKey)!),
            symbol: "rotate.left",
        )
        let rotateRight = makeItem(
            "Rotate Right",
            action: #selector(rotateRight),
            keyEquivalent: String(UnicodeScalar(NSRightArrowFunctionKey)!),
            symbol: "rotate.right",
        )
        let orientationItem = NSMenuItem(title: "Orientation", action: nil, keyEquivalent: "")
        orientationItem.image = menuSymbol("rectangle.portrait.rotate")
        orientationItem.submenu = buildOrientationMenu()
        // Disabled until the agent connects, so ⌘← and ⌘→ reach the guest.
        for rotate in [rotateLeft, rotateRight, orientationItem] {
            rotate.isEnabled = false
            menu.addItem(rotate)
        }
        rotateMenuItems = [rotateLeft, rotateRight, orientationItem]
        control.observeInterfaceOrientation { [weak self] orientation in
            self?.updateOrientationChecks(orientation)
        }
        menu.addItem(NSMenuItem.separator())
        menu.addItem(makeItem("Open Guest Spotlight", action: #selector(sendSpotlight), symbol: "magnifyingglass"))
        menu.addItem(makeItem("Switch Guest Input Source", action: #selector(sendGlobe), symbol: "globe"))
        let keyboardItem = makeItem(
            "Use Hardware Keyboard",
            action: #selector(toggleHardwareKeyboard),
            keyEquivalent: "k",
            modifiers: [.command, .shift],
            symbol: "keyboard",
        )
        keyboardItem.isEnabled = false
        keyboardItem.toolTip = VPhoneLocalization.text("Changing the hardware keyboard requires restarting the virtual machine.")
        hardwareKeyboardItem = keyboardItem
        menu.addItem(keyboardItem)
        let bluetooth = makeItem("Bluetooth Controller…", action: #selector(chooseBluetoothController), symbol: "antenna.radiowaves.left.and.right")
        bluetooth.isHidden = true
        bluetoothControllerItem = bluetooth
        menu.addItem(bluetooth)
        // Simulator's I/O > Keyboard item, without its Command-K: a plain
        // Command-letter is the guest's (Command-K is Add Link in Notes). It
        // flips the guest's keyboard mode in place, so it needs no restart.
        let softwareKeyboard = makeItem(
            "Toggle Software Keyboard",
            action: #selector(toggleSoftwareKeyboard),
            symbol: "keyboard.chevron.compact.down",
        )
        softwareKeyboard.isEnabled = false
        softwareKeyboard.toolTip = VPhoneLocalization.text(
            "Shows or hides the guest's software keyboard while the hardware keyboard stays attached. Restarting SpringBoard returns to the hardware keyboard.",
        )
        softwareKeyboardItem = softwareKeyboard
        menu.addItem(softwareKeyboard)
        // Trackpad scroll and pinch arrive as ordinary NSEvents; the view turns
        // them into guest touches. Off hands both back to AppKit untouched.
        let trackpadItem = makeItem(
            "Trackpad Scroll & Pinch to Touch",
            action: #selector(toggleTrackpadGestures),
            symbol: "hand.draw",
        )
        trackpadItem.state = VPhoneTrackpadGestures.isEnabled ? .on : .off
        trackpadGesturesItem = trackpadItem
        menu.addItem(trackpadItem)
        let rightClickHomeItem = makeItem("Right Click Presses Home", action: #selector(toggleRightClickHome(_:)))
        rightClickHomeItem.state = VPhoneSecondaryClickHome.isEnabled ? .on : .off
        menu.addItem(rightClickHomeItem)
        // On a guest with a pointer of its own (an iPad) the mouse is that
        // pointer or a finger; saved, like the trackpad switch, for every window.
        let mouseModeItem = NSMenuItem(title: "Mouse Over Display", action: nil, keyEquivalent: "")
        mouseModeItem.image = menuSymbol("cursorarrow")
        let mouseModeMenu = NSMenu(title: "Mouse Over Display")
        for (title, mode) in [("Guest Pointer", VPhoneGuestMouseMode.pointer), ("Touch", .touch)] {
            let item = makeItem(title, action: #selector(setGuestMouseMode(_:)))
            item.representedObject = mode.rawValue
            item.state = VPhoneGuestMouseMode.current == mode ? .on : .off
            mouseModeMenu.addItem(item)
            mouseModeItems.append(item)
        }
        mouseModeMenu.items.first?.toolTip = VPhoneLocalization.text(
            "The guest's pointer follows the mouse over the display, and the Mac's cursor is hidden there.",
        )
        mouseModeMenu.items.last?.toolTip = VPhoneLocalization.text(
            "The mouse is a finger: a click is a tap, and the guest shows no pointer.",
        )
        mouseModeItem.submenu = mouseModeMenu
        menu.addItem(mouseModeItem)
        let captureItem = makeItem("Capture Mouse", action: #selector(toggleMouseCapture), symbol: "computermouse")
        captureItem.toolTip = VPhoneLocalization.text(
            "Forward mouse movement and buttons to the guest. Control–Option–M releases capture.",
        )
        captureItem.state = .off
        mouseCaptureItem = captureItem
        menu.addItem(captureItem)
        menu.addItem(makeItem("Release Mouse", action: #selector(releaseMouseCapture),
            keyEquivalent: "m", modifiers: [.control, .option]))
        let externalItem = NSMenuItem(title: "External Display", action: nil, keyEquivalent: "")
        let externalMenu = NSMenu(title: "External Display")
        externalMenu.autoenablesItems = false
        for child in [
            makeItem("Connect 1080p (1920 × 1080)", action: #selector(connectExternal1080p)),
            makeItem("Connect 4K (3840 × 2160)", action: #selector(connectExternal4K)),
            makeItem("Disconnect", action: #selector(disconnectExternalDisplay)),
        ] {
            child.isEnabled = false
            externalMenu.addItem(child)
        }
        externalItem.submenu = externalMenu
        externalItem.isEnabled = false
        externalDisplayItem = externalItem
        menu.addItem(externalItem)
        // Off unless asked for: the device's rounded corners cut the screen's.
        let deviceFrameItem = makeItem("Show Device Frame", action: #selector(toggleDeviceFrameDisplay))
        deviceFrameItem.state = VPhoneDeviceFrameDisplay.isEnabled ? .on : .off
        deviceFrameItem.isHidden = !supportsDeviceFrame
        self.deviceFrameItem = deviceFrameItem
        menu.addItem(deviceFrameItem)
        // Off unless asked for: the window subtitle then carries the frames the
        // guest presented in the last second.
        let frameRateItem = makeItem("Show Frame Rate", action: #selector(toggleFrameRateDisplay))
        frameRateItem.state = VPhoneFrameRateDisplay.isEnabled ? .on : .off
        menu.addItem(frameRateItem)
        menu.addItem(NSMenuItem.separator())
        addUDIDItems(to: menu)
        menu.addItem(NSMenuItem.separator())
        addSetupAssistantItem(to: menu)
        let warning = makeItem("Simulate Memory Warning", action: #selector(simulateMemoryWarning), symbol: "memorychip")
        warning.isEnabled = false
        memoryWarningItem = warning
        menu.addItem(warning)
        // Saved to this machine and read when vphoned next starts in the guest.
        let unlockItem = makeItem("Unlock at Startup", action: #selector(toggleUnlockAtStartup), symbol: "lock.open")
        unlockItem.state = control.unlocksAtStartup ? .on : .off
        unlockItem.toolTip = VPhoneLocalization.text(
            "Wake the guest and dismiss its Lock Screen each time it starts.",
        )
        unlockAtStartupItem = unlockItem
        menu.addItem(unlockItem)
        menu.addItem(buildPauseItem())
        let restart = makeItem("Restart Guest…", action: #selector(restartGuest), symbol: "arrow.clockwise")
        restart.isEnabled = false
        restartGuestItem = restart
        menu.addItem(restart)
        let shutDown = makeItem("Shut Down Guest…", action: #selector(shutDownGuest), symbol: "power")
        shutDown.isEnabled = false
        shutDownGuestItem = shutDown
        menu.addItem(shutDown)
        item.submenu = menu
        return item
    }

    @objc func showTVRemote() {
        guard showsTVControls else { return }
        tvRemoteWindowController.show()
    }

    @objc func sendHome() {
        keySender.sendHome()
    }

    @objc func sendTVControlCenter() {
        keySender.sendTVControlCenter()
    }

    /// iOS has no back key. Esc and this item both replay the system back
    /// gesture instead of forwarding a keystroke the guest would only read as
    /// "cancel" (or, in Safari, "stop loading").
    @objc func sendBack() {
        captureView?.performBackGesture()
    }

    @objc func sendWatchSideButton() {
        keySender.sendWatchSideButton()
    }

    @objc func sendPower() {
        keySender.sendPower()
    }

    @objc func sendVolumeUp() {
        keySender.sendVolumeUp()
    }

    @objc func sendVolumeDown() {
        keySender.sendVolumeDown()
    }

    @objc func sendSpotlight() {
        keySender.sendSpotlight()
    }

    @objc func sendGlobe() {
        keySender.sendGlobe()
    }

    @objc func toggleHardwareKeyboard() {
        guard let vm, let change = onHardwareKeyboardChange,
              hardwareKeyboardItem?.isEnabled == true else { return }
        guard screenRecorder?.isRecording != true else {
            VPhoneAlert.present(
                title: "Recording in Progress",
                message: "Stop the screen recording before changing the hardware keyboard.",
                style: .warning,
            )
            return
        }
        let enabled = !vm.usesHardwareKeyboard
        hardwareKeyboardItem?.isEnabled = false
        VPhoneAlert.present(
            title: enabled ? "Enable Hardware Keyboard?" : "Disable Hardware Keyboard?",
            message: "Changing the hardware keyboard requires restarting the virtual machine. Save your work in the guest first. The setting is saved for this machine. With the hardware keyboard disabled, tap a text field to use the guest's software keyboard.",
            style: .warning,
            buttons: ["Restart and Apply", "Cancel"],
        ) { [weak self] response in
            guard let self else { return }
            guard response == .alertFirstButtonReturn else {
                hardwareKeyboardItem?.isEnabled = true
                return
            }
            Task { [weak self] in
                do {
                    try await change(enabled)
                } catch {
                    self?.hardwareKeyboardItem?.isEnabled = true
                    VPhoneAlert.present(
                        title: "Unable to Change Hardware Keyboard",
                        message: error.localizedDescription,
                        style: .warning,
                    )
                }
            }
        }
    }

    // MARK: - Software Keyboard

    /// Without a virtual keyboard the guest already uses its software
    /// keyboard, so the item only applies while one is attached. Only iPhone and
    /// iPad guests were measured: tvOS draws its own on-screen keyboard, and a
    /// watch or HomePod guest was not tried, so those never get it.
    func updateSoftwareKeyboardAvailability(available: Bool) {
        let measured = !showsTVControls && !showsWatchControls && !control.isHomePodGuest
        softwareKeyboardItem?.isEnabled = available && measured && vm?.usesHardwareKeyboard == true
    }

    /// GraphicsServices keeps the guest's hardware keyboard in the state of the
    /// `GSEventHardwareKeyboardAttached` Darwin notification: bit 0 attached,
    /// bits 8–15 the country code, bits 16 and up the keyboard type. Posting it
    /// with bit 0 flipped is what the guest does when a keyboard comes or goes,
    /// so the guest switches to or from its software keyboard while the virtual
    /// keyboard stays attached. SpringBoard sets bit 0 again when it restarts.
    @objc func toggleSoftwareKeyboard() {
        guard softwareKeyboardItem?.isEnabled == true else { return }
        let name = "GSEventHardwareKeyboardAttached"
        Task {
            do {
                let reply = try await control.call("notify.state", params: ["name": name])
                guard let state = (reply["state"] as? NSNumber)?.uint64Value else {
                    throw VPhoneGuestControl.ControlError.protocolError("notify.state returned no state for \(name)")
                }
                let toggled = state ^ 1
                // A decimal string keeps all 64 bits, which a JSON double does not.
                _ = try await control.call("notify.post", params: ["name": name, "state": String(toggled)])
                print("[keyboard] Software keyboard \(toggled & 1 == 0 ? "shown" : "hidden"), state 0x\(String(toggled, radix: 16))")
            } catch {
                print("[keyboard] Software keyboard toggle failed: \(error)")
                VPhoneAlert.present(
                    title: "Unable to Toggle Software Keyboard",
                    message: "Check that the guest agent is connected, then try again.",
                    style: .warning,
                )
            }
        }
    }

    // MARK: - Rotate

    /// The four interface orientations, checked by the one the window last
    /// read from the guest.
    private func buildOrientationMenu() -> NSMenu {
        let menu = NSMenu(title: "Orientation")
        let orientations: [(VPhoneDisplayOrientation, String)] = [
            (.portrait, "Portrait"),
            (.landscapeLeft, "Landscape Left"),
            (.landscapeRight, "Landscape Right"),
            (.upsideDown, "Upside Down"),
        ]
        for (orientation, title) in orientations {
            let item = makeItem(title, action: #selector(chooseOrientation(_:)))
            item.representedObject = orientation.rawValue
            menu.addItem(item)
        }
        return menu
    }

    private func updateOrientationChecks(_ orientation: VPhoneDisplayOrientation?) {
        guard let menu = rotateMenuItems.last?.submenu else { return }
        for item in menu.items {
            item.state = (item.representedObject as? Int) == orientation?.rawValue ? .on : .off
        }
    }

    @objc func chooseOrientation(_ sender: NSMenuItem) {
        guard let degrees = sender.representedObject as? Int,
              let orientation = VPhoneDisplayOrientation(degrees: degrees)
        else { return }
        Task {
            do {
                try await control.rotate(toFirstOf: [orientation])
            } catch {
                // A guest that keeps the device turned turns its screen by
                // itself once the app in front or the lock allows it.
                VPhoneAlert.present(
                    title: "Unable to Rotate",
                    message: control.deviceOrientation == orientation
                        ? "The app in front does not support this orientation, or rotation is locked. The device stays turned, so the screen turns when that changes."
                        : "The app in front does not support this orientation.",
                    style: .warning,
                )
            }
        }
    }

    @objc func rotateLeft() {
        rotate(clockwise: false)
    }

    @objc func rotateRight() {
        rotate(clockwise: true)
    }

    /// Turns the guest device a quarter turn from the way it is held, the
    /// one already turning to when pressed again, as turning a real one in
    /// the hand does: the interface follows where the app in front allows it
    /// and otherwise when an app that does comes to the front, and the window
    /// turns with the interface. A guest that does not publish its device
    /// orientation turns from its interface orientation instead, an
    /// orientation the app in front refuses (such as upside down on the Home
    /// Screen) being skipped for the one after it.
    private func rotate(clockwise: Bool) {
        Task {
            guard control.isConnected else { return }
            let connection = control.connectionGeneration
            if control.deviceOrientation == nil, control.interfaceOrientation == nil {
                if control.guestCapabilities.contains("display_orientation") {
                    if let reading = try? await control.call("display.orientation"),
                       connection == control.connectionGeneration {
                        control.followOrientation(reading)
                    }
                } else if let degrees = try? await (control.call("display.rotation")["degrees"] as? NSNumber)?.intValue,
                          connection == control.connectionGeneration {
                    control.interfaceOrientation = VPhoneDisplayOrientation(degrees: degrees)
                }
            }
            guard connection == control.connectionGeneration else { return }
            if let device = control.deviceOrientation {
                try? await control.rotate(toFirstOf: [device.turned(clockwise: clockwise)])
            } else if let current = control.interfaceOrientation {
                let next = current.turned(clockwise: clockwise)
                try? await control.rotate(toFirstOf: [next, next.turned(clockwise: clockwise)])
            }
        }
    }
    @objc func simulateMemoryWarning() {
        guard memoryWarningItem?.isEnabled == true else { return }
        memoryWarningItem?.isEnabled = false
        Task {
            defer { memoryWarningItem?.isEnabled = control.isConnected && control.guestCapabilities.contains("memory_warning") }
            do {
                _ = try await control.call("memory.warning")
            } catch {
                VPhoneAlert.present(title: "Simulate Memory Warning", message: error.localizedDescription, style: .warning)
            }
        }
    }
}

// CI trigger test, not for merging
