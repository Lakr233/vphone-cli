import AppKit
import Foundation
import VPhoneCoreKit

extension VPhoneVirtualMachineWindowController {
    // MARK: - Mac Shortcuts

    /// The Mac's own shortcuts on keys the guest uses are off while this window
    /// is key; see `VPhoneHostHotKeys`.
    func observeKeyState(of window: NSWindow) {
        let center = NotificationCenter.default
        keyStateObservers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.homePodGuest == false, self?.captureView?.hardwareKeyboardEnabled == true {
                    VPhoneHostHotKeys.shared.suspend()
                }
            }
        })
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            keyStateObservers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.captureView?.setMouseCaptured(false)
                    self?.displayContainer?.frameView.releaseButtons()
                    self?.captureView?.releaseHeldKeys()
                    (NSApp as? VPhoneApplication)?.releaseHeldGuestKeys()
                    VPhoneHostHotKeys.shared.resume()
                }
            })
        }
        if window.isKeyWindow, !homePodGuest, captureView?.hardwareKeyboardEnabled == true {
            VPhoneHostHotKeys.shared.suspend()
        }

        // A guest copy made while this window is key reaches the Mac when it
        // resigns key; see `VPhoneClipboardSync`.
        keyStateObservers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.captureView?.clipboardSync?.adoptGuestClipboard() }
        })
        keyStateObservers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.captureView?.clipboardSync?.bringGuestCopyToMac() }
        })
    }

    // MARK: - Title

    /// The title bar uses one gap everywhere: before the close button, between
    /// the window buttons (AppKit's is 9 pt), after the zoom button and after
    /// the Home button.
    static let titlebarSpacing: CGFloat = 12


    /// AppKit insets the close button 19 pt, puts the buttons back there
    /// whenever it lays out the title bar, and may replace them when the
    /// window is shown. They are placed again after each of those.
    func pinWindowButtons(in window: NSWindow) {
        buttonWindow = window
        let names: [Notification.Name] = [
            NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
            NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification, NSWindow.didBecomeMainNotification,
            NSWindow.didChangeScreenNotification, NSWindow.didUpdateNotification,
        ]
        for name in names {
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowButtonMoved), name: name, object: window,
            )
        }
        placeWindowButtons()
    }

    @objc private func windowButtonMoved() {
        placeWindowButtons()
    }

    func placeWindowButtons() {
        guard let window = buttonWindow else { return }
        var x = Self.titlebarSpacing
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(kind) else { continue }
            if observedButtons.insert(ObjectIdentifier(button)).inserted {
                button.postsFrameChangedNotifications = true
                NotificationCenter.default.addObserver(
                    self, selector: #selector(windowButtonMoved), name: NSView.frameDidChangeNotification,
                    object: button,
                )
            }
            if button.frame.minX != x {
                button.setFrameOrigin(NSPoint(x: x, y: button.frame.minY))
            }
            x = button.frame.maxX + Self.titlebarSpacing
        }
    }

    /// The window's own title would sit AppKit's wider gap after the buttons,
    /// so the name and subtitle are drawn here. `window.title` and
    /// `window.subtitle` are still set for the Window menu and accessibility.
    func installTitle(_ name: String, in window: NSWindow, trailingInset: CGFloat) {
        guard let zoom = window.standardWindowButton(.zoomButton),
              let titlebar = zoom.superview,
              let frame = window.contentView?.superview
        else { return }
        window.titleVisibility = .hidden

        let title = NSTextField(labelWithString: name)
        title.font = .systemFont(ofSize: NSFont.systemFontSize + 2, weight: .bold)
        let subtitle = NSTextField(labelWithString: "")
        subtitle.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        subtitle.textColor = .secondaryLabelColor
        subtitle.isHidden = true
        for label in [title, subtitle] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        subtitleLabel = subtitle

        let stack = NSStackView(views: [title, subtitle])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        titlebar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: zoom.trailingAnchor, constant: Self.titlebarSpacing),
            stack.trailingAnchor.constraint(
                lessThanOrEqualTo: frame.trailingAnchor, constant: -trailingInset - Self.titlebarSpacing,
            ),
            stack.centerYAnchor.constraint(equalTo: zoom.centerYAnchor),
        ])
    }

    /// At once, not at the next status poll: a captured mouse is said there.
    func refreshSubtitle() {
        if let control {
            updateSubtitle(control: control)
        }
    }

    /// OS version and address from vphoned's health report, which picks
    /// the IPv4 address first and falls back to IPv6; hidden until it connects.
    /// A paused guest comes first, then a captured mouse with the keys that
    /// release it: the Mac's cursor is hidden and held in the window until then.
    func updateSubtitle(control: VPhoneGuestControl) {
        guard let window = windowController?.window else { return }
        var parts: [String] = []
        if isGuestPaused {
            parts.append(VPhoneLocalization.text("Paused"))
        }
        if captureView?.isMouseCaptured == true {
            parts.append(VPhoneLocalization.text("Mouse captured: Control–Option–M releases it"))
        }
        if control.isConnected {
            if let version = restoredVisionOSVersion ?? control.guestIOSVersion, !version.isEmpty {
                parts.append("\(guestOSName) \(version)")
            }
            if let address = control.guestIPAddress, !address.isEmpty {
                parts.append(address)
            }
        }
        if let frameRate {
            parts.append(VPhoneLocalization.format("%ld fps", frameRate))
        }
        let subtitle = parts.joined(separator: " - ")
        if window.subtitle != subtitle {
            window.subtitle = subtitle
            subtitleLabel?.stringValue = subtitle
            subtitleLabel?.isHidden = subtitle.isEmpty
        }
    }

    // MARK: - Frame Rate

    /// Shows the guest's frame rate in the subtitle, sampled once a second.
    func setFrameRateDisplay(_ enabled: Bool) {
        frameRateTimer?.invalidate()
        frameRateTimer = nil
        frameRate = nil
        if enabled, !homePodGuest, let hv = virtualMachine?.hypervisorBackend {
            lastFrameCount = hv.frameCount
            frameRateSampledAt = CACurrentMediaTime()
            frameRate = 0
            frameRateTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.sampleFrameRate() }
            }
        }
        if let control {
            updateSubtitle(control: control)
        }
    }

    func sampleFrameRate() {
        guard frameRate != nil, let control, let hv = virtualMachine?.hypervisorBackend else { return }
        let now = CACurrentMediaTime()
        let elapsed = now - frameRateSampledAt
        guard elapsed > 0 else { return }
        let current = hv.frameCount
        let delta = Double(current >= lastFrameCount ? current - lastFrameCount : 0)
        lastFrameCount = current
        frameRate = Int((delta / elapsed).rounded())
        frameRateSampledAt = now
        updateSubtitle(control: control)
    }

    // MARK: - Home Button

    static let homeImage = NSImage(
        systemSymbolName: "circle.circle",
        accessibilityDescription: VPhoneLocalization.text("Home"),
    ) ?? NSImage()

    /// The panel the guest shows in this posture: the cover alone when
    /// closed, the inner panel otherwise.
    static func foldImage(for position: VPhoneFoldPosition?) -> NSImage {
        NSImage(
            systemSymbolName: position == .closed ? "rectangle.portrait" : "rectangle.split.2x1",
            accessibilityDescription: VPhoneLocalization.text("Duo Fold Posture"),
        ) ?? NSImage()
    }

    /// Both title bar buttons draw their symbol at one weight and size, and
    /// sit in one square: a circle bezel otherwise grows to its symbol, so a
    /// wide symbol made the fold button larger than Home.
    static let titlebarSymbol = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)

    func configureTitlebarButton(_ button: NSButton) {
        if #available(macOS 26.0, *) {
            button.bezelStyle = .glass
            button.borderShape = .circle
        } else {
            button.bezelStyle = .toolbar
        }
        button.controlSize = .large
        button.imagePosition = .imageOnly
        button.symbolConfiguration = Self.titlebarSymbol
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    /// `circle.circle` with a slash drawn across it; SF Symbols has no
    /// `circle.circle.slash`. The slash cuts a gap in the circles like the
    /// system's own slashed symbols.
    static let homeSlashImage: NSImage = {
        let base = homeImage
        let image = NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect)
            let slash = NSBezierPath()
            slash.move(to: NSPoint(x: rect.minX + 1, y: rect.maxY - 1))
            slash.line(to: NSPoint(x: rect.maxX - 1, y: rect.minY + 1))
            slash.lineCapStyle = .round
            NSGraphicsContext.current?.compositingOperation = .clear
            slash.lineWidth = 4
            slash.stroke()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.black.setStroke()
            slash.lineWidth = 1.5
            slash.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = base.accessibilityDescription
        return image
    }()

    func makeHomeAccessory() -> NSTitlebarAccessoryViewController {
        let button = VPhoneHomeButton(image: Self.homeImage, target: self, action: #selector(homePressed))
        configureTitlebarButton(button)
        button.toolTip = VPhoneLocalization.text("Home Button")
        homeButton = button
        applyHomeButtonHold()

        // A titlebar accessory takes its width from the view's frame, so the
        // container is sized explicitly; otherwise the button collapses to 0.
        // The accessory clips to that frame, and the glass bezel's shadow and
        // press highlight reach past the button's frame, so the leading edge
        // keeps room for them.
        let leadingInset: CGFloat = 6
        let trailingInset = Self.titlebarSpacing
        let container = NSView()
        var buttons: [NSButton] = [button]
        if foldableGuest {
            let fold = NSButton(image: Self.foldImage(for: nil), target: self, action: #selector(foldPressed))
            configureTitlebarButton(fold)
            fold.toolTip = VPhoneLocalization.text("Duo Fold Posture")
            fold.setAccessibilityLabel(VPhoneLocalization.text("Duo Fold Posture"))
            foldButton = fold
            buttons.append(fold)
        }
        // The square a large circle bezel takes around Home's square symbol.
        let side = button.fittingSize.height
        for each in buttons {
            NSLayoutConstraint.activate([
                each.widthAnchor.constraint(equalToConstant: side),
                each.heightAnchor.constraint(equalToConstant: side),
            ])
        }
        let stack = NSStackView(views: buttons)
        stack.orientation = .horizontal
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: leadingInset),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -trailingInset),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        container.frame.size = NSSize(width: leadingInset + CGFloat(buttons.count) * side + CGFloat(max(0, buttons.count - 1) * 4) + trailingInset, height: side)

        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = container
        accessory.layoutAttribute = .trailing
        return accessory
    }

    /// The button presses Home through vphoned, so it is disabled and slashed
    /// while vphoned is not connected.
    func updateHomeButton(connected: Bool) {
        guard let homeButton else { return }
        homeButton.isEnabled = connected
        homeButton.image = connected ? Self.homeImage : Self.homeSlashImage
        updateFoldButton(position: control?.foldPosition, connected: connected)
    }

    func updateFoldButton(position: VPhoneFoldPosition?, connected: Bool) {
        guard let foldButton else { return }
        foldButton.isEnabled = connected
        foldButton.image = Self.foldImage(for: position)
        let title = position?.title ?? VPhoneLocalization.text("Duo Fold Posture")
        foldButton.toolTip = VPhoneLocalization.format("Duo Fold Posture: %@", title)
        foldButton.setAccessibilityValue(title)
    }

    // MARK: - Actions

    @objc private func homePressed() {
        // A held button already sent its press and release.
        guard !homeButtonHoldsInGuest else { return }
        control?.sendHIDPress(page: 0x0C, usage: 0x40)
    }

    @objc private func foldPressed() {
        guard let control, control.isConnected, foldableGuest else { return }
        // The product's two stable endpoints. The transitional book posture
        // stays reachable from the Fold panel; this button only toggles.
        let next: VPhoneFoldPosition = control.foldPosition == .closed ? .open : .closed
        foldButton?.isEnabled = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await control.setFoldPosition(next, duration: 0)
            } catch {
                VPhoneAlert.present(title: VPhoneLocalization.text("Duo Fold Posture"), message: error.localizedDescription, style: .warning)
            }
            // The posture can turn the interface; read it now rather than on
            // the next poll.
            self.pollOrientation()
            self.updateFoldButton(position: control.foldPosition, connected: control.isConnected)
        }
    }

    func applyHomeButtonHold() {
        (homeButton as? VPhoneHomeButton)?.onHold = homeButtonHoldsInGuest
            ? { [weak self] down in
                if down {
                    self?.control?.sendHIDDown(page: 0x0C, usage: 0x40)
                } else {
                    self?.control?.sendHIDUp(page: 0x0C, usage: 0x40)
                }
            }
            : nil
    }
}


// MARK: - Home Button

/// Reports the press and the release around AppKit's tracking loop, which
/// returns only when the mouse is released, inside the button or not.
private final class VPhoneHomeButton: NSButton {
    var onHold: ((Bool) -> Void)?

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let onHold else {
            super.mouseDown(with: event)
            return
        }
        onHold(true)
        super.mouseDown(with: event)
        onHold(false)
    }
}
