import AppKit
import Foundation
import VPhoneCoreKit

@MainActor
class VPhoneVirtualMachineWindowController: NSObject, NSWindowDelegate {
    var windowController: NSWindowController?
    weak var virtualMachine: VPhoneVirtualMachine?
    weak var control: VPhoneGuestControl?
    weak var virtualMachineView: VPhoneVirtualMachineView?
    private(set) var homePodDisplayView: VPhoneHomePodDisplayView?
    var homePodGuest = false
    var guestOSName = "iOS"
    var restoredVisionOSVersion: String?
    var homeButton: NSButton?
    var foldButton: NSButton?
    /// An Apple TV's TV button: holding the titlebar button holds it in the
    /// guest, so a click goes Home and a hold opens Control Center.
    var homeButtonHoldsInGuest = false {
        didSet { applyHomeButtonHold() }
    }
    var subtitleLabel: NSTextField?
    /// Set while `VPhoneVirtualMachine.pause()` holds the guest: the VM view
    /// takes no input and dims, and the subtitle says so first.
    var isGuestPaused = false {
        didSet {
            captureView?.isGuestPaused = isGuestPaused
            refreshSubtitle()
        }
    }
    var timers: [Timer] = []
    /// A foldable guest persists its selected posture; the
    /// machine directory beside config.plist, from `sceneIdentifier`.
    var foldableGuest = false
    var machineDirectory: URL?
    var keyStateObservers: [NSObjectProtocol] = []
    var frameRateTimer: Timer?
    var frameRateSampledAt: CFTimeInterval = 0
    var lastFrameCount: UInt64 = 0
    /// The guest's frame rate over the last second; nil while the display is off.
    var frameRate: Int?

    var captureView: VPhoneVirtualMachineView? {
        virtualMachineView
    }

    var displayWindow: NSWindow? { windowController?.window }

    func showWindow(
        for vm: VPhoneVirtualMachine,
        screenWidth: Int,
        screenHeight: Int,
        screenScale: Double,
        hardwareKeyboardEnabled: Bool,
        keySender: VPhoneVirtualMachineKeySender,
        control: VPhoneGuestControl,
        name: String,
        sceneIdentifier: String,
        guestFamily: VPhoneGuestDevice.Family = .iPhone,
        guestDevice: VPhoneGuestDevice? = nil,
        homePodGuest: Bool = false,
        usesTVOS: Bool = false,
        visionOSGuest: Bool = false,
        restoredVisionOSVersion: String? = nil,
        foldableGuest: Bool = false,
    ) {
        virtualMachine = vm
        self.control = control
        self.homePodGuest = homePodGuest
        if visionOSGuest {
            guestOSName = VPhoneGuestDevice.Family.vision.osName
        } else if homePodGuest {
            guestOSName = VPhoneGuestDevice.Family.homePod.osName
        } else if usesTVOS && guestFamily == .iPhone {
            guestOSName = VPhoneGuestDevice.Family.appleTV.osName
        } else {
            guestOSName = guestFamily.osName
        }
        self.restoredVisionOSVersion = restoredVisionOSVersion
        self.foldableGuest = foldableGuest
        machineDirectory = URL(fileURLWithPath: sceneIdentifier)
        homeButton = nil
        foldButton = nil

        let view = VPhoneVirtualMachineView()
        view.hypervisorBackend = vm.hypervisorBackend
        view.hardwareKeyboardEnabled = hardwareKeyboardEnabled
        view.keySender = keySender
        view.control = control
        view.screenScale = CGFloat(screenScale)
        view.clipboardSync = VPhoneClipboardSync(control: control)
        virtualMachineView = view
        let scale = CGFloat(screenScale)
        var windowSize = homePodGuest ? VPhoneHomePodDisplayView.defaultContentSize : NSSize(
            width: CGFloat(screenWidth) / scale,
            height: CGFloat(screenHeight) / scale,
        )
        let container: NSView
        if homePodGuest {
            let cap = VPhoneHomePodDisplayView()
            cap.onControlChange = { [weak self] event in
                guard let control = self?.control else { return }
                if event.down {
                    guard control.isConnected else { return }
                    control.sendHIDDown(page: 0x0C, usage: event.control.usage, longPress: event.longPress)
                } else {
                    control.sendHIDUp(page: 0x0C, usage: event.control.usage, minimumHold: event.minimumHold, longPress: event.longPress)
                }
            }
            // Keep the diagnostic framebuffer attached for host automation,
            // while the HomePod's visible output is its physical LED surface.
            view.frame = NSRect(origin: .zero, size: windowSize)
            view.isHidden = true
            cap.addSubview(view, positioned: .below, relativeTo: nil)
            homePodDisplayView = cap
            displayContainer = nil
            container = cap
        } else {
            let deviceFrame = guestDevice.flatMap { VPhoneDeviceFrame(device: $0, panel: windowSize) }
            let display = VPhoneDisplayContainerView(displayView: view, deviceFrame: deviceFrame)
            display.panelSize = windowSize
            display.backingPanelSize = windowSize
            display.frameView?.onKey = { [weak self] key, down in self?.deviceKeyChanged(key, down: down) }
            windowSize = display.outerSize
            displayContainer = display
            homePodDisplayView = nil
            container = display
        }
        panelSize = windowSize
        if foldableGuest {
            let duoWindowScale = 1 / CGFloat(sqrt(Double(screenScale)))
            minimumDuoPanelSize = CGSize(width: windowSize.width * duoWindowScale, height: windowSize.height * duoWindowScale)
        } else {
            minimumDuoPanelSize = nil
        }

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: windowSize),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false,
        )

        window.isReleasedWhenClosed = false
        window.delegate = self
        window.level = .normal
        VPhoneAlert.hostWindow = window
        window.contentAspectRatio = windowSize
        setMinimumContentSize(for: .portrait, on: window)
        window.title = name
        window.contentView = container

        // The scene belongs to the VM, not to the app: every VM directory keeps
        // its own window frame, and a newly created VM opens centered instead
        // of inheriting the last frame another VM saved.
        let sceneName = "vphone-scene-\(sceneIdentifier)"
        window.identifier = NSUserInterfaceItemIdentifier(sceneName)
        observeKeyState(of: window)

        // An empty unified toolbar gives the title bar its full height. The Home
        // button is a titlebar accessory rather than a toolbar item so that a
        // narrow window truncates the title instead of moving it to overflow.
        let toolbar = NSToolbar(identifier: "vphone-toolbar")
        toolbar.displayMode = .iconOnly
        toolbar.allowsDisplayModeCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        var trailingInset: CGFloat = 0
        if !homePodGuest {
            let homeAccessory = makeHomeAccessory()
            window.addTitlebarAccessoryViewController(homeAccessory)
            updateHomeButton(connected: false)
            trailingInset = homeAccessory.view.frame.width
        }
        pinWindowButtons(in: window)
        installTitle(name, in: window, trailingInset: trailingInset)
        titlebarPlate = displayContainer?.frameView == nil ? nil : VPhoneTitlebarPlate.install(in: window)

        // The saved frame includes the toolbar and titlebar accessory.
        // Restore it after those are installed so their height is accounted
        // for once, rather than being lost from the content on each launch.
        if !window.setFrameUsingName(sceneName) {
            window.center()
        }
        window.setFrameAutosaveName(sceneName)
        setMinimumContentSize(for: .portrait, on: window)

        let controller = NSWindowController(window: window)
        controller.showWindow(nil)
        windowController = controller
        // AppKit constrains the initial frame when showing it. Fit the panel
        // after the toolbar and actual screen are known, including a wide TV
        // panel whose saved frame may otherwise be clamped out of proportion.
        // The guest starts unturned; the orientation poll follows it later.
        if !homePodGuest { applyOrientation(.portrait, to: window, force: true) }

        keySender.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        placeWindowButtons()
        if let homePodDisplayView {
            homePodDisplayView.focusControls()
        } else {
            window.makeFirstResponder(view)
        }

        // Refresh the Home button and subtitle on connection changes right away.
        guestConnectionChanged(connected: control.isConnected)
        // Keep the subtitle fresh if the guest's IP address or version changes after connect.
        timers.append(Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let control = self.control else { return }
                self.updateSubtitle(control: control)
            }
        })

        // The menu sets the orientation before the guest turns, and the poll
        // after; either way the window follows it.
        if !homePodGuest {
            control.observeInterfaceOrientation { [weak self, weak window] orientation in
                guard let self, let window else { return }
                applyOrientation(orientation ?? .portrait, to: window)
            }
            // A foldable guest also folds by itself (Xcode DeviceHub), and its
            // panel shows sideways in the window until the poll catches up.
            timers.append(Timer.scheduledTimer(withTimeInterval: foldableGuest ? 0.25 : 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.pollOrientation() }
            })
            // A Duo guest shows its lit panel itself, so it takes no fold
            // chrome.
            control.observeFoldAngle { [weak self] angle, duration in
                guard let self, !self.foldableGuest else { return }
                self.displayContainer?.setFold(angle: angle ?? 180, duration: duration)
            }
            if foldableGuest {
                control.observeFoldPosition { [weak self] position in
                    self?.updateFoldButton(position: position, connected: self?.control?.isConnected == true)
                    self?.persistFoldPosition(position)
                    if let position { self?.displayContainer?.setDuoUnfolded(position != .closed) }
                }
            }
        }
        setFrameRateDisplay(VPhoneFrameRateDisplay.isEnabled)
    }

    // MARK: - Fold Panel Persistence

    /// Records the fold's position for the next start; nil (a disconnect)
    /// leaves whatever is recorded alone — a reboot does not unfold the
    /// guest's own persisted pose either.
    func persistFoldPosition(_ position: VPhoneFoldPosition?) {
        guard let position, let machineDirectory else { return }
        let url = machineDirectory.appendingPathComponent("display-posture.plist")
        let record = ["position": position.rawValue]
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: record, format: .binary, options: 0
        ) else { return }
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: url.path)
            print("[fold] next start on the \(position.rawValue) panel")
        } catch {
            print("[fold] could not record the posture: \(error)")
        }
    }

    // MARK: - HomePod Display

    func updateHomePodDisplay(geometry: VPhoneHomePodDisplayGeometry, frame: VPhoneHomePodDisplayFrame) {
        homePodDisplayView?.update(geometry: geometry, frame: frame)
    }

    func clearHomePodDisplay() {
        homePodDisplayView?.clearDisplay()
    }

    // MARK: - Device Buttons

    /// Presses a button of the device frame in the guest, for as long as the
    /// mouse holds it.
    func deviceKeyChanged(_ key: VPhoneDeviceFrame.Key, down: Bool) {
        guard let control else { return }
        let (page, usage) = key.usage
        if down {
            guard control.isConnected, !isGuestPaused, heldDeviceKey == nil else { return }
            heldDeviceKey = key
            control.sendHIDDown(page: page, usage: usage)
        } else if heldDeviceKey == key {
            heldDeviceKey = nil
            // A pause has already let go of it in the guest.
            guard !isGuestPaused else { return }
            // A click can be shorter than the guest takes for a press.
            control.sendHIDUp(page: page, usage: usage, minimumHold: .milliseconds(80))
        }
    }

    // MARK: - Close

    /// Closing the display window stops the VM, so the close button asks the
    /// same question as ⌘Q, with the window still up, instead of closing
    /// first. `closeForRestart` closes without asking.
    func windowShouldClose(_: NSWindow) -> Bool {
        homePodDisplayView?.releaseControls()
        displayContainer?.frameView?.releaseButtons()
        NSApp.terminate(nil)
        return false
    }

    func windowDidMiniaturize(_: Notification) {
        virtualMachine?.hypervisorBackend.setUIVisible(false)
    }

    func windowDidDeminiaturize(_: Notification) {
        virtualMachine?.hypervisorBackend.setUIVisible(true)
        pollOrientation()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        let visible = window.occlusionState.contains(.visible) && !window.isMiniaturized
        virtualMachine?.hypervisorBackend.setUIVisible(visible)
    }

    func windowDidResize(_: Notification) {
        virtualMachine?.hypervisorBackend.presentExistingFrame()
    }

    func windowWillEnterFullScreen(_: Notification) {
        windowedFrame = windowController?.window?.frame
        followFullScreen(true)
    }

    func windowDidExitFullScreen(_: Notification) {
        followFullScreen(false)
        // A guest that turned meanwhile has another shape than the window it
        // left, and AppKit shrinks the window to fit one in the other.
        guard titlebarPlate != nil, let displayContainer, let window = windowController?.window else { return }
        if let windowedFrame { window.setFrame(windowedFrame, display: false) }
        applyOrientation(displayContainer.orientation, to: window, force: true)
    }

    func windowDidFailToEnterFullScreen(_: NSWindow) {
        followFullScreen(false)
    }

    private func followFullScreen(_ fullScreen: Bool) {
        guard let titlebarPlate, let window = windowController?.window else { return }
        displayContainer?.isFullScreen = fullScreen
        titlebarPlate.follow(fullScreen: fullScreen, window: window)
    }

    /// Disconnect the old display and input devices before rebuilding the VM.
    func closeForRestart() {
        displayContainer?.frameView?.releaseButtons()
        clearHomePodDisplay()
        captureView?.setMouseCaptured(false)
        timers.forEach { $0.invalidate() }
        timers.removeAll()
        frameRateTimer?.invalidate()
        frameRateTimer = nil
        keyStateObservers.forEach { NotificationCenter.default.removeObserver($0) }
        keyStateObservers.removeAll()
        NotificationCenter.default.removeObserver(self)
        captureView?.hypervisorBackend = nil
        captureView?.keySender = nil
        captureView?.control = nil
        captureView?.clipboardSync = nil
        windowController?.close()
        windowController = nil
        homePodDisplayView = nil
        VPhoneHostHotKeys.shared.resume()
    }

    func guestConnectionChanged(connected: Bool) {
        updateHomeButton(connected: connected)
        if let control {
            updateSubtitle(control: control)
        }
        captureView?.clipboardSync?.connectionChanged(connected: connected)
    }

    // MARK: - Orientation

    weak var displayContainer: VPhoneDisplayContainerView?
    /// The window's background where a device frame leaves it clear.
    weak var titlebarPlate: VPhoneTitlebarPlate?
    var heldDeviceKey: VPhoneDeviceFrame.Key?
    /// The window's frame before it went full screen.
    var windowedFrame: NSRect?
    /// What the window shows, portrait: the guest's panel, or the device
    /// around it.
    var panelSize: NSSize = .zero
    /// The Duo's cover baseline after the host-window reduction. The inner
    /// panel can grow the window when it is active, but must not make the
    /// minimum larger than this compact physical-size baseline.
    var minimumDuoPanelSize: CGSize?
    var orientationPollInFlight = false
    var lastPolledFoldAngle: Double?
    var screenRevealWork: DispatchWorkItem?

    /// Covers a foldable guest's panel while its screen is off, and for a
    /// moment after it comes on: its display first shows the frame it showed
    /// before going off (after a fold made asleep, the other panel's picture,
    /// sideways), until the guest draws again.
    func followGuestScreen(off: Bool) {
        guard let container = displayContainer else { return }
        if off {
            screenRevealWork?.cancel()
            screenRevealWork = nil
            container.isScreenDark = true
            return
        }
        guard container.isScreenDark, screenRevealWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.displayContainer?.isScreenDark = false
            self?.screenRevealWork = nil
        }
        screenRevealWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    /// Asks vphoned for the interface orientation once a second (a foldable
    /// guest four times a second), and with it the way the device is held,
    /// which the interface takes up by itself once the app in front allows
    /// it. Guests without `display.orientation` stay portrait. A read that
    /// overlaps a rotation the menu started is dropped: it may predate the
    /// turn.
    func pollOrientation() {
        guard !orientationPollInFlight,
              let window = windowController?.window,
              window.occlusionState.contains(.visible),
              !window.isMiniaturized,
              let control, control.isConnected, !control.isChangingOrientation,
              control.guestCapabilities.contains("display_orientation")
        else { return }
        let connection = control.connectionGeneration
        orientationPollInFlight = true
        Task {
            defer { orientationPollInFlight = false }
            guard let result = try? await control.call("display.orientation"),
                  connection == control.connectionGeneration else { return }
            // A foldable guest reports where its hinge is. DeviceHub's slider
            // moves it as it animates, so the window takes a fold once two
            // reads agree, rather than reshaping at each step of a sweep.
            if let foldAngle = (result["fold_angle"] as? NSNumber)?.doubleValue {
                if foldAngle == lastPolledFoldAngle { control.followGuestFold(angle: foldAngle) }
                lastPolledFoldAngle = foldAngle
            }
            if let screenOff = result["screen_off"] as? Bool {
                followGuestScreen(off: screenOff)
            }
            guard !control.isChangingOrientation else { return }
            control.followOrientation(result)
        }
    }

    /// Turns the VM view and gives the window the turned panel's aspect
    /// ratio, in one animation. A windowed VM reshapes around its center; a
    /// full-screen one keeps the screen and letterboxes the turned panel.
    func applyOrientation(_ orientation: VPhoneDisplayOrientation, to window: NSWindow, force: Bool = false) {
        guard let container = displayContainer, force || container.orientation != orientation else { return }
        setMinimumContentSize(for: orientation, on: window)
        window.contentAspectRatio = orientation.displayedSize(panel: panelSize)
        var frame: NSRect?
        if !window.styleMask.contains(.fullScreen) {
            let current = window.contentRect(forFrameRect: window.frame)
            let visible = window.screen.map { window.contentRect(forFrameRect: $0.visibleFrame) } ?? .zero
            let target = orientation.contentRect(from: current, panel: panelSize, within: visible)
            if target != current {
                frame = window.frameRect(forContentRect: target)
            }
        }
        container.turn(to: orientation, windowFrame: frame, animated: !force)
    }

    /// Keep a Duo window at least as large as the compact cover baseline. The
    /// minimum follows the displayed orientation because AppKit's content
    /// minimum is expressed in the window's current axes.
    func setMinimumContentSize(for orientation: VPhoneDisplayOrientation, on window: NSWindow) {
        guard let minimumDuoPanelSize else { return }
        let minimum = orientation.displayedSize(panel: minimumDuoPanelSize)
        window.contentMinSize = minimum

        let current = window.contentRect(forFrameRect: window.frame)
        let target = CGSize(width: max(current.width, minimum.width), height: max(current.height, minimum.height))
        guard target != current.size else { return }
        let center = NSPoint(x: window.frame.midX, y: window.frame.midY)
        window.setContentSize(target)
        window.setFrameOrigin(NSPoint(
            x: center.x - window.frame.width / 2,
            y: center.y - window.frame.height / 2,
        ))
    }


    // MARK: - Titlebar State

    weak var buttonWindow: NSWindow?
    var observedButtons = Set<ObjectIdentifier>()
}
