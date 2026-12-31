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
    /// the window buttons (AppKit's is 9 pt), after the zoom button and before
    /// the Home button.
    static let titlebarSpacing: CGFloat = 12

    /// AppKit puts the window buttons back at its own gap whenever it lays out
    /// the title bar, and may replace them when the window is shown. They are
    /// placed again after each of those.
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
        hideUnreadableTitle(room: window.frame.width - titleTrailingInset - x)
    }

    /// The least of a name that still says something: a few letters and "…".
    static let minimumTitleWidth: CGFloat = 40

    /// A small window has no title rather than one of "…" alone. The Window
    /// menu and accessibility have the window's own.
    private func hideUnreadableTitle(room: CGFloat) {
        guard let titleLabel, let subtitleLabel else { return }
        let isReadable = room >= Self.minimumTitleWidth || room >= titleLabel.intrinsicContentSize.width
        titleLabel.isHidden = !isReadable
        subtitleLabel.isHidden = !isReadable || subtitleLabel.stringValue.isEmpty
    }

    /// The window's own title would sit AppKit's wider gap after the buttons,
    /// so the name and subtitle are drawn here. `window.title` and
    /// `window.subtitle` are still set for the Window menu and accessibility.
    /// `trailingInset` is the room kept free at the window's right edge.
    func installTitle(_ name: String, in window: NSWindow, trailingInset: CGFloat) {
        guard let zoom = window.standardWindowButton(.zoomButton),
              let titlebar = zoom.superview,
              let frame = window.contentView?.superview
        else { return }
        window.titleVisibility = .hidden

        // The sizes the system gives them: lines of 16 and 14 pt in a bar of 40.
        let title = NSTextField(labelWithString: name)
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .bold)
        let subtitle = NSTextField(labelWithString: "")
        subtitle.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        subtitle.textColor = .secondaryLabelColor
        subtitle.isHidden = true
        for label in [title, subtitle] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        titleLabel = title
        subtitleLabel = subtitle
        titleTrailingInset = trailingInset

        let stack = NSStackView(views: [title, subtitle])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        titlebar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: zoom.trailingAnchor, constant: Self.titlebarSpacing),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: frame.trailingAnchor, constant: -trailingInset),
            stack.centerYAnchor.constraint(equalTo: zoom.centerYAnchor),
        ])
        placeWindowButtons()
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
        if let vm = virtualMachine, !vm.isDFU {
            let mode: String? = switch vm.networkMode {
            case .nat: VPhoneLocalization.text("NAT")
            case .tunnel: VPhoneLocalization.text("Tunnel")
            case .bridged: VPhoneLocalization.text("Bridged")
            case .off: VPhoneLocalization.text("No Network")
            case .hostOnly: nil
            }
            if let mode {
                parts.append(mode)
            }
        }
        if let frameRate {
            parts.append(VPhoneLocalization.format("%ld fps", frameRate))
        }
        let subtitle = parts.joined(separator: " - ")
        if window.subtitle != subtitle {
            window.subtitle = subtitle
            subtitleLabel?.stringValue = subtitle
            // AppKit lays out the window buttons for it, and drops a new place
            // for a button until it is done.
            placeWindowButtons()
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

    // MARK: - Buttons

    /// As high as the system's toolbar buttons in a compact title bar.
    static let titlebarButtonSide: CGFloat = 24

    static let homeImage = VPhoneTitlebarSymbol.home.image(VPhoneLocalization.text("Home"))
    static let homeSlashImage = VPhoneTitlebarSymbol.homeSlash.image(VPhoneLocalization.text("Home"))
    private static let foldClosedImage = VPhoneTitlebarSymbol.panel.image(VPhoneLocalization.text("Fold Posture"))
    private static let foldOpenImage = VPhoneTitlebarSymbol.splitPanel.image(VPhoneLocalization.text("Fold Posture"))

    /// The panel the guest shows in this posture: the cover alone when
    /// closed, the inner panel otherwise.
    static func foldImage(for position: VPhoneFoldPosition?) -> NSImage {
        position == .closed ? foldClosedImage : foldOpenImage
    }

    func configureTitlebarButton(_ button: NSButton) {
        if #available(macOS 26.0, *) {
            button.bezelStyle = .glass
            button.borderShape = .circle
        } else {
            button.bezelStyle = .toolbar
        }
        button.imagePosition = .imageOnly
        // A glass circle shrinks its image to what its own padding leaves,
        // which in a large one was less than half of the button.
        button.imageScaling = .scaleNone
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: Self.titlebarButtonSide),
            button.heightAnchor.constraint(equalToConstant: Self.titlebarButtonSide),
        ])
    }

    /// The buttons at the window's right edge, as far from it and from each
    /// other as from its top.
    func makeHomeAccessory(in window: NSWindow) -> NSTitlebarAccessoryViewController {
        let button = VPhoneHomeButton(image: Self.homeImage, target: self, action: #selector(homePressed))
        configureTitlebarButton(button)
        button.toolTip = VPhoneLocalization.text("Home Button")
        homeButton = button
        applyHomeButtonHold()

        var buttons: [NSButton] = [button]
        if foldableGuest {
            let fold = NSButton(image: Self.foldImage(for: nil), target: self, action: #selector(foldPressed))
            configureTitlebarButton(fold)
            fold.toolTip = VPhoneLocalization.text("Fold Posture")
            fold.setAccessibilityLabel(VPhoneLocalization.text("Fold Posture"))
            foldButton = fold
            buttons.append(fold)
        }
        let side = Self.titlebarButtonSide
        let titlebarHeight = window.frame.height - window.contentRect(forFrameRect: window.frame).height
        let gap = ((titlebarHeight - side) / 2).rounded()
        let stack = NSStackView(views: buttons)
        stack.orientation = .horizontal
        stack.spacing = gap
        stack.translatesAutoresizingMaskIntoConstraints = false
        // A titlebar accessory takes its width from the view's frame, so the
        // container is sized explicitly; otherwise the button collapses to 0.
        // The accessory clips to that frame, and the glass bezel's shadow and
        // press highlight reach past the button's frame, so the leading edge
        // keeps room for them.
        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -gap),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        container.frame.size = NSSize(
            width: Self.titlebarSpacing + CGFloat(buttons.count) * (side + gap),
            height: side,
        )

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
        let title = position?.title
        foldButton.toolTip = title.map { VPhoneLocalization.format("Fold Posture: %@", $0) } ?? VPhoneLocalization.text("Fold Posture")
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
                VPhoneAlert.present(title: VPhoneLocalization.text("Fold Posture"), message: error.localizedDescription, style: .warning)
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

// MARK: - Symbols

/// The title bar's symbols: SF Symbols' `circle.circle`, that with a slash,
/// `rectangle.portrait` and `rectangle.split.2x1`, drawn here. SF Symbols has
/// no slashed `circle.circle`, and at one font size its split rectangle is a
/// fifth wider than the circle. These are all 16 points across with one line
/// width, so they look equally large and line up with the pixels of a 24-point
/// button. The system's own toolbar buttons of that height show the circle at
/// 16.5 points.
private enum VPhoneTitlebarSymbol {
    case home, homeSlash, panel, splitPanel

    private static let line: CGFloat = 1.5

    func image(_ description: String) -> NSImage {
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            NSColor.black.set()
            draw(in: rect)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }

    private func draw(in rect: NSRect) {
        switch self {
        case .home:
            outline(rect, radius: rect.width / 2)
            let button = rect.insetBy(dx: 4, dy: 4)
            outline(button, radius: button.width / 2)
        case .homeSlash:
            Self.home.draw(in: rect)
            // The slash cuts a gap in the circles like the system's own
            // slashed symbols.
            let slash = NSBezierPath()
            slash.move(to: NSPoint(x: rect.minX + 1, y: rect.maxY - 1))
            slash.line(to: NSPoint(x: rect.maxX - 1, y: rect.minY + 1))
            slash.lineCapStyle = .round
            NSGraphicsContext.current?.compositingOperation = .clear
            slash.lineWidth = Self.line * 3
            slash.stroke()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            slash.lineWidth = Self.line
            slash.stroke()
        case .panel:
            outline(rect.insetBy(dx: 2, dy: 0), radius: 2.5)
        case .splitPanel:
            let panel = rect.insetBy(dx: 0, dy: 2)
            outline(panel, radius: 2.5)
            NSRect(x: panel.midX - Self.line / 2, y: panel.minY, width: Self.line, height: panel.height).fill()
        }
    }

    /// Draws a line inside the edge of `rect`.
    private func outline(_ rect: NSRect, radius: CGFloat) {
        let half = Self.line / 2
        let path = NSBezierPath(roundedRect: rect.insetBy(dx: half, dy: half), xRadius: radius - half, yRadius: radius - half)
        path.lineWidth = Self.line
        path.stroke()
    }
}
