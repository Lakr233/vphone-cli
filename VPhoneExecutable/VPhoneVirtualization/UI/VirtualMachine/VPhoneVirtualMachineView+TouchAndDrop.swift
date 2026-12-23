import AppKit
import Foundation
import QuartzCore
import VPhoneCoreKit

extension VPhoneVirtualMachineView {
    // MARK: - Clipboard

    /// The Edit menu's Copy, Cut and Paste reach the guest through here, so
    /// ⌘C, ⌘X and ⌘V sync the clipboard. Without a connected agent the items
    /// are disabled and the keys go to the guest unchanged. Select All is
    /// answered here too: the menu keeps ⌘A for itself otherwise.

    @objc func copy(_: Any?) {
        clipboardSync?.copy(cut: false)
    }

    @objc func cut(_: Any?) {
        clipboardSync?.copy(cut: true)
    }

    @objc func paste(_: Any?) {
        clipboardSync?.paste()
    }

    override func selectAll(_: Any?) {
        clipboardSync?.selectAll()
    }

    // MARK: - Drag and Drop

    /// Every dropped file goes through vphoned: an .ipa or .tipa is installed,
    /// anything else is saved to the Files app's On My iPhone › vphone-drop.
    /// Folders are not taken.
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !droppedFileURLs(from: sender).isEmpty else { return [] }
        updateDragHighlight(true)
        return .copy
    }

    override func draggingExited(_: (any NSDraggingInfo)?) {
        updateDragHighlight(false)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        !droppedFileURLs(from: sender).isEmpty
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        updateDragHighlight(false)
        let urls = droppedFileURLs(from: sender)
        guard !urls.isEmpty else { return false }
        let packagesOnly = urls.allSatisfy(VPhoneInstallPackage.isSupportedFile)
        let title = packagesOnly ? "Install App Package" : "Dropped Files"

        Task { @MainActor in
            guard let control, control.isConnected else {
                VPhoneAlert.present(
                    title: title,
                    message: "The guest agent is not connected. Wait for it to connect, then try again.",
                    style: .warning,
                )
                return
            }

            var lines: [String] = []
            var failed = false
            for url in urls {
                let name = url.lastPathComponent
                if VPhoneInstallPackage.isSupportedFile(url) {
                    do {
                        let result = try await control.installIPA(localURL: url)
                        print("[install] \(result)")
                        lines.append(VPhoneLocalization.installedMessage(for: name, detail: result))
                    } catch {
                        failed = true
                        lines.append(VPhoneLocalization.format("Unable to install %@.", name))
                    }
                } else {
                    do {
                        let saved = try await control.saveDroppedFile(localURL: url)
                        print("[drop] saved \(name) as \(saved)")
                        lines.append(VPhoneLocalization.format(
                            "Saved “%@” to On My iPhone › %@ in Files.", saved, VPhoneGuestControl.dropFolder,
                        ))
                    } catch {
                        failed = true
                        lines.append(VPhoneLocalization.format(
                            "Unable to upload “%@”. Check the connection, then try again.", name,
                        ))
                    }
                }
            }
            VPhoneAlert.present(
                title: title,
                message: lines.joined(separator: "\n"),
                style: failed ? .warning : .informational,
            )
        }
        return true
    }

    func droppedFileURLs(from sender: any NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
        ]
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
        return urls.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true }
    }

    func updateDragHighlight(_ visible: Bool) {
        guard isDragHighlightVisible != visible else { return }
        isDragHighlightVisible = visible
        wantsLayer = true
        layer?.borderWidth = visible ? 4 : 0
        // Along the rounded corners of a device's screen.
        layer?.cornerCurve = .continuous
        layer?.cornerRadius = visible ? superview?.layer?.cornerRadius ?? 0 : 0
        layer?.borderColor = visible ? NSColor.systemGreen.cgColor : NSColor.clear.cgColor
    }

    // MARK: - Programmatic Touch (for automation)

    var displayedOrientation: VPhoneDisplayOrientation { screenOrientation }

    /// Read-only diagnostic: use the same geometry as real mouse/touch input.
    func inputGeometryReport() -> [String: Any] {
        let pixels = displayPixelSize ?? .zero
        func rect(_ value: CGRect) -> [Double] {
            [Double(value.minX), Double(value.minY), Double(value.width), Double(value.height)]
        }
        return [
            "graphics_pixels": [Double(pixels.width), Double(pixels.height)],
            "view_bounds": rect(bounds), "display_rect": rect(displayGeometry.displayRect),
            "view_rotation": Double(enclosingDisplayRotation ?? frameCenterRotation), "screen_orientation": screenOrientation.rawValue,
            "is_flipped": isFlipped, "mouse_uses_pointer": clicksWithGuestPointer,
        ]
    }

    /// Convert screenshot pixel coordinates to NSView local coordinates.
    func pixelToLocal(pixelX: Double, pixelY: Double, screenWidth: Int, screenHeight: Int) -> NSPoint {
        displayGeometry.viewPoint(normalized: CGPoint(
            x: pixelX / Double(screenWidth),
            y: pixelY / Double(screenHeight),
        ))
    }

    /// Inject a tap at pixel coordinates (matching screenshot image dimensions).
    /// Always a touch, even where a Mac click is the guest pointer's: a tap
    /// stands for a finger, and the pointer shows only once the mouse moves.
    func injectTap(pixelX: Double, pixelY: Double, screenWidth: Int, screenHeight: Int) {
        let localPoint = pixelToLocal(
            pixelX: pixelX,
            pixelY: pixelY,
            screenWidth: screenWidth,
            screenHeight: screenHeight,
        )
        beginTouch(at: localPoint)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.endTouch(at: localPoint)
        }
    }

    /// Inject a swipe from one pixel coordinate to another, as a finger.
    func injectSwipe(
        fromX: Double,
        fromY: Double,
        toX: Double,
        toY: Double,
        screenWidth: Int,
        screenHeight: Int,
        durationMs: Int = 300,
    ) {
        let startLocal = pixelToLocal(
            pixelX: fromX,
            pixelY: fromY,
            screenWidth: screenWidth,
            screenHeight: screenHeight,
        )
        let endLocal = pixelToLocal(pixelX: toX, pixelY: toY, screenWidth: screenWidth, screenHeight: screenHeight)

        let steps = max(10, durationMs / 16)
        let stepInterval = Double(durationMs) / Double(steps) / 1000.0

        beginTouch(at: startLocal)

        for i in 1 ... steps {
            let t = Double(i) / Double(steps)
            let pt = NSPoint(
                x: startLocal.x + (endLocal.x - startLocal.x) * t,
                y: startLocal.y + (endLocal.y - startLocal.y) * t,
            )
            DispatchQueue.main.asyncAfter(deadline: .now() + stepInterval * Double(i)) { [weak self] in
                guard let self else { return }
                if i < steps {
                    sendTouchEvent(phase: 1, localPoint: pt)
                } else {
                    endTouch(at: pt)
                }
            }
        }
    }

    // MARK: - Back Gesture

    /// Replay the system back gesture: a drag from the interface's left edge
    /// toward the centre, which on a sideways guest is a long side of the
    /// panel.
    ///
    /// iOS has no back key. This is the gesture every app honours, so both the
    /// Esc key and the Device menu's Back item come through here.
    ///
    /// The touch starts a hair inside the left edge on purpose: the system only
    /// reads a drag as the back gesture when the touch *begins* in the
    /// screen-edge zone. It goes through `injectSwipe`, which is always a
    /// touch, even where a Mac click is the guest pointer's, and follows
    /// the same injection path as a click: vphoned, or the session's
    /// touchscreen while vphoned is not up.
    /// True while a back swipe is in flight. A second press during one cannot
    /// stack another gesture on top of it, which is what made a double press
    /// look like nothing happened.

    func performBackGesture() {
        if isTVGuest {
            keySender?.sendTVBack()
            return
        }
        guard !backGestureInFlight, let size = displayPixelSize else { return }
        guard size.width > 0, size.height > 0 else { return }

        backGestureInFlight = true
        let durationMS = 250
        // The swipe queues its steps on the main queue too, so clearing the flag
        // from there after the last step keeps the two in order.
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(durationMS) / 1000 + 0.05) {
            [weak self] in
            self?.backGestureInFlight = false
        }

        // Laid out on the interface, y up, then carried onto the panel's
        // pixels, y down.
        let orientation = screenOrientation
        let screen = orientation.displayedSize(panel: size)
        let from = orientation.panelPoint(fromScreen: CGPoint(x: screen.width * 0.004, y: screen.height * 0.5), panel: size)
        let to = orientation.panelPoint(fromScreen: CGPoint(x: screen.width * 0.85, y: screen.height * 0.5), panel: size)
        injectSwipe(
            fromX: from.x,
            fromY: size.height - from.y,
            toX: to.x,
            toY: size.height - to.y,
            screenWidth: Int(size.width),
            screenHeight: Int(size.height),
            durationMs: durationMS,
        )
    }

    // MARK: - Touch Injection

    @discardableResult
    func sendTouchEvent(
        phase: Int, localPoint: NSPoint, allowOutside: Bool = false,
    ) -> Bool {
        sendTouchEvent(
            phase: phase, localPoints: [localPoint], swipeAim: currentTouchSwipeAim,
            allowOutside: allowOutside,
        )
    }

    /// Inject one or more fingers at `localPoints` (view coordinates) in a single
    /// touch event. vphoned's injection carries at most two fingers; the
    /// session's touchscreen takes one.
    ///
    /// `allowOutside` forwards coordinates that fall beyond the view instead of
    /// clamping them, which the scroll gesture uses to keep a swipe alive after
    /// it has passed the window edge.
    @discardableResult
    func sendTouchEvent(
        phase: Int, localPoints: [NSPoint], swipeAim: Int, allowOutside: Bool = false,
    ) -> Bool {
        guard !localPoints.isEmpty else { return false }
        let normalized = localPoints.map { normalizeCoordinate($0, allowOutside: allowOutside) }

        // Every touch goes through vphoned once it answers, which injects it as
        // a digitizer event and can flag one that starts at a screen edge, as
        // UIKit's edge-pan recognizers (SpringBoard's home gesture) require.
        // The session's virtio touchscreen is left for a guest whose vphoned
        // is not up yet: iOS drives it as no touchscreen (see
        // `VPhoneGuestControl.supportsGuestTouch`), and its report has no
        // edge field either.
        if phase == 0 {
            touchViaGuest = control?.supportsGuestTouch == true
                || (localPoints.count == 1 && swipeAim != 0 && control?.supportsEdgeTouch == true)
        }
        defer {
            if phase == 3 { touchViaGuest = false }
        }

        if let control, touchViaGuest {
            if normalized.count >= 2, control.supportsMultiTouch {
                control.sendTouch2(
                    phase: phase,
                    x1: Double(normalized[0].x), y1: Double(normalized[0].y),
                    x2: Double(normalized[1].x), y2: Double(normalized[1].y),
                )
            } else {
                // Edge flags must not move an ordinary tap onto the edge.
                // Deliberate trackpad home gestures select their edge start
                // in snappedScrollStart; pointer/tap coordinates stay exact.
                let point = normalized[0]
                control.sendTouch(
                    phase: phase, x: Double(point.x), y: Double(point.y), edge: swipeAim,
                )
            }
            return true
        }

        guard let hv = hypervisorBackend else { return false }
        if normalized.count >= 2, let control, control.isConnected, control.supportsMultiTouch {
            control.sendTouch2(
                phase: phase,
                x1: Double(normalized[0].x), y1: Double(normalized[0].y),
                x2: Double(normalized[1].x), y2: Double(normalized[1].y),
            )
            return true
        }
        let point = normalized[0]
        let clampedX = min(max(Double(point.x), 0.0), 1.0)
        let clampedY = min(max(Double(point.y), 0.0), 1.0)
        let absX = UInt16((clampedX * 32767.0).rounded())
        let absY = UInt16((clampedY * 32767.0).rounded())
        let down = (phase != 3 && phase != 4)
        hv.sendTouch(absX: absX, absY: absY, down: down)
        return true
    }

    // MARK: - Coordinate Helpers

    func clampedTouchPoint(_ point: NSPoint) -> NSPoint {
        let inset: CGFloat = 1
        let maxX = max(inset, bounds.width - inset)
        let maxY = max(inset, bounds.height - inset)
        return NSPoint(
            x: min(max(point.x, inset), maxX),
            y: min(max(point.y, inset), maxY),
        )
    }

    /// Soft bound for a finger that is allowed past the window edge: wide enough
    /// that no single swipe reaches it, tight enough that a wedged gesture can
    /// not drift to absurd coordinates.
    func boundedScrollTouch(_ point: NSPoint) -> NSPoint {
        NSPoint(
            x: min(max(point.x, -bounds.width), bounds.width * 2),
            y: min(max(point.y, -bounds.height), bounds.height * 2),
        )
    }

    /// The guest display as drawn in this view. Full screen letterboxes it,
    /// so touches are measured against it rather than `bounds`.
    var displayGeometry: VPhoneDisplayGeometry {
        VPhoneDisplayGeometry(
            viewBounds: touchViewportBounds,
            displaySize: touchViewportSize,
            isFlipped: isFlipped,
        )
    }

    /// The visible activity surface inside the fixed backing framebuffer.
    /// Duo keeps one physical Main/backing surface and clips it to the current
    /// outer or inner viewport. Input must be measured against that clipped
    /// rectangle; using the full backing bounds makes outer-screen touches
    /// land in the hidden part of the framebuffer.
    /// Use the panel's fraction of the backing framebuffer in view coordinates
    /// (clamped to the view itself) to account for window scaling; the shared
    /// geometry helper owns the math and its tests.
    var touchViewportSize: CGSize { touchViewportBounds.size }

    var touchViewportBounds: CGRect {
        guard let active = activePanelPixels,
              let backing = displayPixelSize else { return bounds }
        return VPhoneDisplayGeometry.activeViewportBounds(
            viewBounds: bounds, activePixels: active, backingPixels: backing
        )
    }

    /// Map a view-local point into the guest's normalized touch space,
    /// measured against the drawn display rather than the view (a full-screen
    /// VM letterboxes it).
    ///
    /// `allowOutside` keeps coordinates that fall beyond the display instead of
    /// clamping them to its edge. The scroll gesture needs it: once the finger
    /// reaches the edge the guest stops receiving new positions, so a long
    /// swipe could not keep scrolling.
    func normalizeCoordinate(_ localPoint: NSPoint, allowOutside: Bool = false) -> CGPoint {
        displayGeometry.normalizedPoint(localPoint, clamped: !allowOutside)
    }

    func hitTestEdge(at point: CGPoint) -> Int {
        displayGeometry.edge(at: point).rawValue
    }
}


// MARK: - Menu Validation

extension VPhoneVirtualMachineView: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)), #selector(cut(_:)), #selector(paste(_:)), #selector(selectAll(_:)):
            clipboardSync?.isAvailable == true
        default:
            true
        }
    }
}

// MARK: - Trackpad Gesture Preference

/// User preference for replaying trackpad scroll/pinch gestures as guest
/// touches. Enabled by default; the Device menu exposes the toggle.
enum VPhoneTrackpadGestures {
    private static let disabledKey = "trackpadGesturesDisabled"

    static var isEnabled: Bool {
        get { !UserDefaults.standard.bool(forKey: disabledKey) }
        set { UserDefaults.standard.set(!newValue, forKey: disabledKey) }
    }
}

// MARK: - Right Click Preference

/// User preference for pressing Home on a right click instead of replaying it
/// as the guest's secondary click. Off by default; the Device menu exposes the
/// toggle.
enum VPhoneSecondaryClickHome {
    private static let key = "rightClickSendsHome"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

// MARK: - Guest Mouse Mode

/// What the mouse is over the display of a guest with a pointer of its own
/// (an iPad) while it is not captured: that pointer, which follows the mouse
/// with the Mac's cursor hidden until it leaves the display, or a finger, as
/// on every other guest. Saved per Mac user for every machine; the Device
/// menu sets it, and `defaults write com.vphone.bundle guestMouseMode touch`
/// does too. Capture Mouse is apart from it and never saved.
enum VPhoneGuestMouseMode: String {
    case pointer
    case touch

    private static let key = "guestMouseMode"

    static var current: VPhoneGuestMouseMode {
        get { UserDefaults.standard.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .pointer }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}
