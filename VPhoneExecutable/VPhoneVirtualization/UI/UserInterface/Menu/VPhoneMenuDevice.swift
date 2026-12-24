import AppKit
import VPhoneCoreKit

// MARK: - Device Menu

/// The device's own buttons and turning it, what it shows, what reaches it from
/// the Mac's keyboard and mouse and the UDID it gives, then starting over and
/// stopping. What it senses is in the Features menu.
extension VPhoneMenuController {
    func buildDeviceMenu() -> NSMenuItem {
        makeSubmenu("Device", [
            buildButtonItems() + buildRotateItems(),
            [
                guest.family == .appleTV ? makeItem(
                    "Apple TV Remote", action: #selector(showTVRemote),
                    keyEquivalent: "r", modifiers: [.command, .option], symbol: "appletvremote.gen2",
                ) : nil,
                guest.hasFullAgent
                    ? makePanelItem(.controls, "Controls…", keyEquivalent: "k", symbol: "slider.horizontal.3")
                    : nil,
                buildDisplayMenu(),
                buildInputMenu(),
                guest.hasFullAgent ? buildUDIDMenu() : nil,
            ],
            [
                guest.hasFullAgent ? buildUnlockItem() : nil,
                guest.hasFullAgent ? buildSetupAssistantItem() : nil,
                buildPauseItem(),
                guest.hasFullAgent ? buildRestartItem() : nil,
                guest.hasFullAgent ? buildShutDownItem() : nil,
            ],
        ])
    }

    // MARK: - Buttons

    private func buildButtonItems() -> [NSMenuItem?] {
        [
            makeItem(
                "Home Screen",
                action: #selector(sendHome),
                keyEquivalent: "h",
                modifiers: [.command, .shift],
                symbol: "house",
            ),
            // An Apple TV's TV button opens Control Center when held.
            guest.family == .appleTV ? makeItem(
                "Control Center",
                action: #selector(sendTVControlCenter),
                keyEquivalent: "t",
                modifiers: [.command, .shift],
                symbol: "switch.2",
            ) : nil,
            // iOS has no back key, so this item and the Esc key both replay the
            // system back gesture. The key equivalent is here so the menu can show
            // it; VPhoneApplication intercepts Esc before the menu is consulted,
            // because AppKit's matching for a bare Esc missed presses.
            makeItem(
                "Back",
                action: #selector(sendBack),
                keyEquivalent: "\u{1b}",
                modifiers: [],
                symbol: "arrow.uturn.backward",
            ),
            // Beside the Digital Crown of an Apple Watch.
            guest.family == .watch
                ? makeItem("Side Button", action: #selector(sendWatchSideButton), symbol: "button.vertical.right.press")
                : nil,
            guest.family == .vision ? buildVisionOSImmersionMenu() : nil,
            makeItem("Power", action: #selector(sendPower), symbol: "power"),
            makeItem("Volume Up", action: #selector(sendVolumeUp), symbol: "speaker.plus"),
            makeItem("Volume Down", action: #selector(sendVolumeDown), symbol: "speaker.minus"),
        ]
    }

    /// Disabled until the agent connects, so ⌘← and ⌘→ reach the guest.
    private func buildRotateItems() -> [NSMenuItem?] {
        guard guest.isHandheld else { return [] }
        let left = makeItem(
            "Rotate Left",
            action: #selector(rotateLeft),
            keyEquivalent: String(UnicodeScalar(NSLeftArrowFunctionKey)!),
            symbol: "rotate.left",
        )
        let right = makeItem(
            "Rotate Right",
            action: #selector(rotateRight),
            keyEquivalent: String(UnicodeScalar(NSRightArrowFunctionKey)!),
            symbol: "rotate.right",
        )
        left.isEnabled = false
        right.isEnabled = false
        rotateMenuItems += [left, right]
        return [left, right]
    }

    // MARK: - Display

    private func buildDisplayMenu() -> NSMenuItem? {
        // Off unless asked for: the window subtitle then carries the frames the
        // guest presented in the last second.
        let frameRate = makeItem("Show Frame Rate", action: #selector(toggleFrameRateDisplay), symbol: "speedometer")
        frameRate.state = VPhoneFrameRateDisplay.isEnabled ? .on : .off
        return makeSubmenuOrRow("Display", symbol: "display", [
            [guest.isHandheld ? buildOrientationMenu() : nil, guest.isFoldable ? buildExternalDisplayMenu() : nil],
            [guest.hasDeviceFrame ? buildDeviceFrameItem() : nil, frameRate],
        ])
    }

    /// The four interface orientations, checked by the one the window last
    /// read from the guest.
    private func buildOrientationMenu() -> NSMenuItem {
        let orientations: [(VPhoneDisplayOrientation, String)] = [
            (.portrait, "Portrait"),
            (.landscapeLeft, "Landscape Left"),
            (.landscapeRight, "Landscape Right"),
            (.upsideDown, "Upside Down"),
        ]
        let choices = orientations.map { orientation, title in
            let item = makeItem(title, action: #selector(chooseOrientation(_:)))
            item.representedObject = orientation.rawValue
            return item
        }
        control.observeInterfaceOrientation { orientation in
            for item in choices {
                item.state = (item.representedObject as? Int) == orientation?.rawValue ? .on : .off
            }
        }
        let item = makeSubmenu("Orientation", symbol: "rectangle.portrait.rotate", [choices])
        item.isEnabled = false
        rotateMenuItems.append(item)
        return item
    }

    /// Only the foldable iPhone's guest component makes these displays.
    private func buildExternalDisplayMenu() -> NSMenuItem {
        let item = makeSubmenu("External Display", symbol: "display.2", [[
            makeItem("Connect 1080p (1920 × 1080)", action: #selector(connectExternal1080p)),
            makeItem("Connect 4K (3840 × 2160)", action: #selector(connectExternal4K)),
            makeItem("Disconnect", action: #selector(disconnectExternalDisplay)),
        ]])
        externalDisplayItem = item
        updateExternalDisplayAvailability(available: false)
        return item
    }

    /// Off unless asked for: the device's rounded corners cut the screen's.
    private func buildDeviceFrameItem() -> NSMenuItem {
        let symbol = switch guest.family {
        case .iPad: "ipad"
        case .watch: "applewatch"
        default: "iphone"
        }
        let item = makeItem("Show Device Frame", action: #selector(toggleDeviceFrameDisplay), symbol: symbol)
        item.state = VPhoneDeviceFrameDisplay.isEnabled ? .on : .off
        deviceFrameItem = item
        return item
    }

    // MARK: - Input

    private func buildInputMenu() -> NSMenuItem {
        makeSubmenu("Input", symbol: "keyboard", [buildKeyboardItems(), buildMouseItems()])
    }

    private func buildKeyboardItems() -> [NSMenuItem?] {
        let hardware = makeItem(
            "Use Hardware Keyboard",
            action: #selector(toggleHardwareKeyboard),
            keyEquivalent: "k",
            modifiers: [.command, .shift],
            symbol: "keyboard",
        )
        hardware.isEnabled = false
        hardware.toolTip = VPhoneLocalization.text("Changing the hardware keyboard requires restarting the virtual machine.")
        hardwareKeyboardItem = hardware

        let bluetooth = makeItem("Bluetooth Controller…", action: #selector(chooseBluetoothController), symbol: "antenna.radiowaves.left.and.right")
        bluetooth.isHidden = true
        bluetoothControllerItem = bluetooth

        return [
            hardware,
            guest.isHandheld ? buildSoftwareKeyboardItem() : nil,
            makeItem("Switch Input Source", action: #selector(sendGlobe), symbol: "globe"),
            makeItem("Open Spotlight", action: #selector(sendSpotlight), symbol: "magnifyingglass"),
            bluetooth,
        ]
    }

    /// Simulator's I/O > Keyboard item, without its Command-K: a plain
    /// Command-letter is the guest's (Command-K is Add Link in Notes). It
    /// flips the guest's keyboard mode in place, so it needs no restart.
    ///
    /// Only iPhone and iPad guests were measured: tvOS draws its own on-screen
    /// keyboard, and a watch or HomePod guest was not tried.
    private func buildSoftwareKeyboardItem() -> NSMenuItem {
        let item = makeItem(
            "Toggle Software Keyboard",
            action: #selector(toggleSoftwareKeyboard),
            symbol: "keyboard.chevron.compact.down",
        )
        item.isEnabled = false
        item.toolTip = VPhoneLocalization.text(
            "Shows or hides the guest's software keyboard while the hardware keyboard stays attached. Restarting SpringBoard returns to the hardware keyboard.",
        )
        softwareKeyboardItem = item
        return item
    }

    private func buildMouseItems() -> [NSMenuItem?] {
        // Trackpad scroll and pinch arrive as ordinary NSEvents; the view turns
        // them into guest touches. Off hands both back to AppKit untouched.
        let trackpad = makeItem(
            "Trackpad Scroll & Pinch to Touch",
            action: #selector(toggleTrackpadGestures),
            symbol: "hand.draw",
        )
        trackpad.state = VPhoneTrackpadGestures.isEnabled ? .on : .off
        trackpadGesturesItem = trackpad

        let rightClickHome = makeItem(
            "Right Click Presses Home",
            action: #selector(toggleRightClickHome(_:)),
            symbol: "contextualmenu.and.cursorarrow",
        )
        rightClickHome.state = VPhoneSecondaryClickHome.isEnabled ? .on : .off

        let capture = makeItem("Capture Mouse", action: #selector(toggleMouseCapture), symbol: "computermouse")
        capture.toolTip = VPhoneLocalization.text(
            "Forward mouse movement and buttons to the guest. Control–Option–M releases capture.",
        )
        mouseCaptureItem = capture

        return [trackpad, rightClickHome, guest.family == .iPad ? buildMouseModeMenu() : nil, capture]
    }

    /// On a guest with a pointer of its own (an iPad) the mouse is that
    /// pointer or a finger; saved, like the trackpad switch, for every window.
    private func buildMouseModeMenu() -> NSMenuItem {
        let modes: [(VPhoneGuestMouseMode, String, String)] = [
            (.pointer, "Guest Pointer", "The guest's pointer follows the mouse over the display, and the Mac's cursor is hidden there."),
            (.touch, "Touch", "The mouse is a finger: a click is a tap, and the guest shows no pointer."),
        ]
        mouseModeItems = modes.map { mode, title, help in
            let item = makeItem(title, action: #selector(setGuestMouseMode(_:)))
            item.representedObject = mode.rawValue
            item.state = VPhoneGuestMouseMode.current == mode ? .on : .off
            item.toolTip = VPhoneLocalization.text(help)
            return item
        }
        return makeSubmenu("Mouse Over Display", symbol: "cursorarrow", [mouseModeItems])
    }

    // MARK: - Starting Over

    /// Saved to this machine and read when vphoned next starts in the guest.
    private func buildUnlockItem() -> NSMenuItem {
        let item = makeItem("Unlock at Startup", action: #selector(toggleUnlockAtStartup), symbol: "lock.open")
        item.state = control.unlocksAtStartup ? .on : .off
        item.toolTip = VPhoneLocalization.text(
            "Wake the guest and dismiss its Lock Screen each time it starts.",
        )
        unlockAtStartupItem = item
        return item
    }

    private func buildRestartItem() -> NSMenuItem {
        let item = makeItem("Restart Guest…", action: #selector(restartGuest), symbol: "arrow.clockwise.circle")
        item.isEnabled = false
        restartGuestItem = item
        return item
    }

    private func buildShutDownItem() -> NSMenuItem {
        let item = makeItem("Shut Down Guest…", action: #selector(shutDownGuest), symbol: "power.circle")
        item.isEnabled = false
        shutDownGuestItem = item
        return item
    }

    // MARK: - Actions

    @objc func showTVRemote() {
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
    /// keyboard, so the item only applies while one is attached.
    func updateSoftwareKeyboardAvailability(available: Bool) {
        softwareKeyboardItem?.isEnabled = available && vm?.usesHardwareKeyboard == true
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
                // An iPhone Duo cannot be held upside down, which is 180° on
                // its cover and 270° on its inner screen.
                let upsideDown = control.foldPosition.map { $0 == .closed ? VPhoneDisplayOrientation.upsideDown : .landscapeRight }
                let next = device.turned(clockwise: clockwise, passing: upsideDown)
                try? await control.rotate(toFirstOf: [next])
            } else if let current = control.interfaceOrientation {
                let next = current.turned(clockwise: clockwise)
                try? await control.rotate(toFirstOf: [next, next.turned(clockwise: clockwise)])
            }
        }
    }
}
