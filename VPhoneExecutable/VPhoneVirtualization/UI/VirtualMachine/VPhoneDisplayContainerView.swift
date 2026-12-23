import AppKit
import QuartzCore
import VPhoneCoreKit

// MARK: - Display Container

/// The window's content view. It holds the VM view turned to the guest's
/// interface orientation, at the panel's aspect ratio, as large as fits. The
/// device drawn around it, if any, turns with it.
///
/// The VM view keeps its portrait bounds under the turn, so touch mapping,
/// which converts window points into those bounds, needs no change: AppKit's
/// conversion undoes the rotation.
final class VPhoneDisplayContainerView: NSView {
    let displayView: NSView
    /// What turns: the screen, alone or in a device.
    let frameView = VPhoneDeviceFrameView()
    /// The screen.
    private var viewportView: NSView {
        frameView.screenView
    }

    var backingPanelSize: NSSize = .zero { didSet { needsLayout = true } }
    /// The guest panel's size in points, portrait.
    var panelSize: NSSize = .zero {
        didSet {
            frameView.panelSize = panelSize
            pinned = nil
            needsLayout = true
        }
    }

    /// The device around the screen; nil for none. Setting it draws it at
    /// once; `showDevice` moves the window along.
    var deviceFrame: VPhoneDeviceFrame? {
        get { device }
        set {
            finishReveal()
            guard newValue != device else { return }
            let outer = outerSize
            device = newValue
            // An iPhone Duo that opens or closes keeps its window, and with it
            // the way back to the one before. Its screen is at another place.
            if newValue != nil, outerSize == outer {
                pinned?.screen = nil
            } else {
                pinned = nil
            }
            draw(device, reveal: 1)
        }
    }

    /// What the window's content is sized to, portrait: the panel, or the
    /// device around it.
    var outerSize: NSSize {
        device?.outerSize(panel: panelSize) ?? panelSize
    }

    /// The size a panel point is shown at.
    var screenScale: CGFloat {
        let outer = frameView.outerSize
        return outer.width > 0 ? placement().size.width / outer.width : 1
    }

    private(set) var orientation: VPhoneDisplayOrientation = .portrait
    /// The drawn turn, counterclockwise in degrees. It differs from
    /// `orientation.viewRotation` only during a turn, and may leave 0...360.
    private var angle: CGFloat = 0
    private var turn: Turn?
    private var displayLink: CADisplayLink?

    /// The window's frame at the end of the running turn.
    var turnFrame: NSRect? {
        turn?.toFrame
    }

    private static let turnDuration: CFTimeInterval = 0.35

    /// Black over the panel, above the VM view's layer rather than in its
    /// place, so clicks still reach the VM view (a tap wakes the guest).
    private let darkLayer = CALayer()

    /// Covers the panel while the guest's screen is off: coming on, the
    /// guest's display shows its last frame from before until it draws again,
    /// which after a fold made asleep was the other panel's picture.
    var isScreenDark = false {
        didSet {
            guard isScreenDark != oldValue else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            darkLayer.opacity = isScreenDark ? 1 : 0
            CATransaction.commit()
        }
    }

    /// One animated turn: the panel's angle and the window frame move
    /// together, so the window reshapes as the panel turns.
    private struct Turn {
        let fromAngle: CGFloat
        let toAngle: CGFloat
        let fromFrame: NSRect?
        let toFrame: NSRect?
        let start: CFTimeInterval
    }

    init(displayView: NSView) {
        self.displayView = displayView
        super.init(frame: .zero)
        wantsLayer = true
        // A device that comes in reaches past the window until that has grown.
        clipsToBounds = true
        updateBackground()
        displayView.autoresizingMask = []
        addSubview(frameView)
        viewportView.addSubview(displayView)
        darkLayer.backgroundColor = NSColor.black.cgColor
        darkLayer.opacity = 0
        darkLayer.zPosition = 1000
        viewportView.layer?.addSublayer(darkLayer)
        installFoldChrome()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Black around a screen alone; a device has the window's own background.
    private func updateBackground() {
        layer?.backgroundColor = frameView.deviceFrame == nil ? NSColor.black.cgColor : nil
    }

    // MARK: - Turning

    /// Turns to `orientation`, moving the window to `windowFrame` alongside.
    /// A turn already running continues from where it is drawn.
    func turn(to orientation: VPhoneDisplayOrientation, windowFrame: NSRect?, animated: Bool) {
        finishReveal()
        pinned = nil
        self.orientation = orientation
        let target = VPhoneDisplayOrientation.turnTarget(from: angle, to: orientation.viewRotation)
        guard animated, window?.isVisible == true else {
            turn = nil
            finishTurn(angle: target, windowFrame: windowFrame)
            return
        }
        turn = Turn(
            fromAngle: angle,
            toAngle: target,
            fromFrame: windowFrame == nil ? nil : window?.frame,
            toFrame: windowFrame,
            start: CACurrentMediaTime(),
        )
        startDisplayLink()
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func step(_ link: CADisplayLink) {
        // On a busy Mac the link comes late, with a time that has passed.
        let now = max(link.targetTimestamp, CACurrentMediaTime())
        let turning = stepTurn(now: now)
        let revealing = stepReveal(now: now)
        let folding = stepFold(now: now)
        guard turning || revealing || folding else {
            stopDisplayLink()
            return
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    /// Advances the running turn; returns whether one is still running.
    private func stepTurn(now: CFTimeInterval) -> Bool {
        guard let turn else { return false }
        let progress = (now - turn.start) / Self.turnDuration
        guard progress < 1 else {
            self.turn = nil
            finishTurn(angle: turn.toAngle, windowFrame: turn.toFrame)
            return false
        }
        let eased = CGFloat(VPhoneDisplayOrientation.easedProgress(progress))
        angle = turn.fromAngle + (turn.toAngle - turn.fromAngle) * eased
        if let from = turn.fromFrame, let to = turn.toFrame, let window {
            window.setFrame(Self.interpolate(from, to, eased), display: false)
        }
        return true
    }

    /// Ends a running turn where it was going.
    func finishTurn() {
        guard let turn else { return }
        self.turn = nil
        finishTurn(angle: turn.toAngle, windowFrame: turn.toFrame)
    }

    private func finishTurn(angle target: CGFloat, windowFrame: NSRect?) {
        angle = target.truncatingRemainder(dividingBy: 360)
        if angle < 0 {
            angle += 360
        }
        if let windowFrame, let window {
            window.setFrame(windowFrame, display: true)
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    /// Rounds the edges, not the size: an edge that hardly moves would jump
    /// back and forth by a point.
    private static func interpolate(_ from: NSRect, _ to: NSRect, _ t: CGFloat) -> NSRect {
        let minX = (from.minX + (to.minX - from.minX) * t).rounded(), maxX = (from.maxX + (to.maxX - from.maxX) * t).rounded()
        let minY = (from.minY + (to.minY - from.minY) * t).rounded(), maxY = (from.maxY + (to.maxY - from.maxY) * t).rounded()
        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    // MARK: - Showing the Device

    /// `deviceFrame`; the one drawn stays until it has faded out.
    private var device: VPhoneDeviceFrame?
    private var reveal: Reveal?
    /// Where the last change left the screen in this view. It counts for as long
    /// as the view has this size; otherwise the screen is fitted in.
    private var pinned: Pin?

    private static let revealDuration: CFTimeInterval = 0.3

    /// A window's frame, and the guest's screen in it on the Mac's.
    private struct Place {
        var window, screen: NSRect

        /// Less than a point is what whole pixels are off by.
        func hasScreen(of other: Place) -> Bool {
            abs(screen.minX - other.screen.minX) < 1 && abs(screen.minY - other.screen.minY) < 1
                && abs(screen.width - other.screen.width) < 1 && abs(screen.height - other.screen.height) < 1
        }
    }

    private struct Pin {
        /// Nil when the device changed since: the screen is fitted in then.
        var screen: NSRect?
        let size: NSSize
        /// The window's frame after the change, and where it set out from.
        let window: NSRect, origin: Place
    }

    /// One change between the screen alone and the screen in a device. The
    /// window's edges move while the guest's screen stays.
    private struct Reveal {
        let from, to: Place
        let fromAmount, toAmount: CGFloat
        let start: CFTimeInterval
        /// Where the change set out from, to go back to.
        let origin: Place
        /// Where the guest's screen is now.
        var screen: NSRect
    }

    /// Whether the device is coming or going.
    var isRevealing: Bool {
        reveal != nil
    }

    /// The device has come in, or has gone.
    var onRevealed: (() -> Void)?

    /// Draws `newDevice` around the screen, or takes the device away for nil,
    /// and gives the window the room for it. The guest's screen stays where it
    /// is, unless the window would not fit into `visible`. Called again before
    /// it is done, it turns back from where it is.
    func showDevice(_ newDevice: VPhoneDeviceFrame?, within visible: NSRect, animated: Bool) {
        guard let window else {
            deviceFrame = newDevice
            return
        }
        finishTurn()
        let shown = Place(window: window.frame, screen: screenOnMac(in: window))
        let running = reveal
        let to = running?.origin ?? (newDevice == nil ? placeBefore(shown) : nil)
            ?? place(of: newDevice, around: shown.screen, in: window, within: visible)
        let amount = running == nil ? (newDevice == nil ? 1 : 0) : frameView.reveal
        device = newDevice
        // A device that goes is drawn to the end.
        draw(newDevice ?? frameView.deviceFrame, reveal: amount)
        reveal = Reveal(
            from: shown,
            to: to,
            fromAmount: amount,
            toAmount: newDevice == nil ? 0 : 1,
            start: CACurrentMediaTime(),
            origin: running?.to ?? shown,
            screen: shown.screen,
        )
        if animated, window.isVisible {
            startDisplayLink()
        } else {
            finishReveal()
        }
    }

    private func draw(_ drawn: VPhoneDeviceFrame?, reveal amount: CGFloat) {
        frameView.deviceFrame = drawn
        frameView.reveal = amount
        updateBackground()
        needsLayout = true
    }

    /// Advances the running change; returns whether one is still running.
    private func stepReveal(now: CFTimeInterval) -> Bool {
        guard let reveal, let window else { return false }
        let progress = CGFloat(max(0, (now - reveal.start) / Self.revealDuration))
        guard progress < 1 else {
            finishReveal()
            return false
        }
        // As good as the system's ease in, ease out.
        let eased = progress * progress * (3 - 2 * progress)
        func between(_ from: CGFloat, _ to: CGFloat) -> CGFloat {
            from + (to - from) * eased
        }
        // It stands still for less than a point, and takes that up at the end.
        if !reveal.to.hasScreen(of: reveal.from) {
            let from = reveal.from.screen, to = reveal.to.screen
            self.reveal?.screen = NSRect(
                x: between(from.minX, to.minX), y: between(from.minY, to.minY),
                width: between(from.width, to.width), height: between(from.height, to.height),
            )
        }
        frameView.reveal = between(reveal.fromAmount, reveal.toAmount)
        window.setFrame(Self.interpolate(reveal.from.window, reveal.to.window, eased), display: false)
        return true
    }

    /// Ends a running change where it was going.
    func finishReveal() {
        guard let last = reveal else { return }
        reveal?.screen = last.to.screen
        draw(device, reveal: 1)
        if let window {
            window.setFrame(last.to.window, display: false)
            pinned = Pin(screen: screenHere(last.to.screen, in: window), size: bounds.size, window: window.frame, origin: last.origin)
        }
        reveal = nil
        layoutSubtreeIfNeeded()
        onRevealed?()
    }

    /// The window before the device came in, also if the screen had to move or
    /// shrink for it. After the window was moved, that one moved as far; nil if
    /// it had the screen at another place or size then, or if the window was
    /// resized. Reckoned from the screen, it would be off by a point now and
    /// then.
    private func placeBefore(_ shown: Place) -> Place? {
        guard let pinned, pinned.size == bounds.size else { return nil }
        if pinned.window == shown.window {
            return pinned.origin
        }
        let dx = shown.window.minX - pinned.window.minX, dy = shown.window.minY - pinned.window.minY
        let before = Place(window: pinned.origin.window.offsetBy(dx: dx, dy: dy), screen: pinned.origin.screen.offsetBy(dx: dx, dy: dy))
        return before.hasScreen(of: shown) ? before : nil
    }

    /// The window around `device` with the guest's screen at `screen`, or the
    /// nearest to that, and smaller if it has to be, inside `visible`.
    private func place(of device: VPhoneDeviceFrame?, around screen: NSRect, in window: NSWindow, within visible: NSRect) -> Place {
        let outer = device?.outerSize(panel: panelSize) ?? panelSize
        let shown = orientation.displayedSize(panel: outer), panel = orientation.displayedSize(panel: panelSize)
        guard panel.width > 0 else { return Place(window: window.frame, screen: screen) }
        let offset = screenOffset(in: device)
        func screenRect(in content: NSRect) -> NSRect {
            let scale = min(content.width / shown.width, content.height / shown.height)
            let size = NSSize(width: panel.width * scale, height: panel.height * scale)
            return NSRect(
                x: content.midX + offset.x * scale - size.width / 2, y: content.midY + offset.y * scale - size.height / 2,
                width: size.width, height: size.height,
            )
        }
        let scale = screen.width / panel.width
        let wanted = NSRect(
            x: screen.midX - (offset.x + shown.width / 2) * scale, y: screen.midY - (offset.y + shown.height / 2) * scale,
            width: shown.width * scale, height: shown.height * scale,
        )
        // A window that shrinks is no worse off for being past an edge.
        var content = orientation.contentRect(from: wanted, panel: outer, within: device == nil ? .zero : visible)
        content.origin = NSPoint(x: content.minX.rounded(), y: content.minY.rounded())
        let fits = abs(content.midX - wanted.midX) <= 1 && abs(content.midY - wanted.midY) <= 1
            && abs(content.width - wanted.width) <= 1 && abs(content.height - wanted.height) <= 1
        return Place(window: window.frameRect(forContentRect: content), screen: device != nil && fits ? screen : screenRect(in: content))
    }

    /// From the middle of the device to the middle of its screen as the window
    /// shows it, in panel points. A closed iPhone Duo's hinge stands out on one
    /// side.
    private func screenOffset(in device: VPhoneDeviceFrame?) -> CGPoint {
        guard let device else { return .zero }
        let screen = device.screenRect(panel: panelSize), outer = device.outerSize(panel: panelSize)
        return orientation.screenVector(fromPanel: CGPoint(x: screen.midX - outer.width / 2, y: screen.midY - outer.height / 2))
    }

    private func screenOnMac(in window: NSWindow) -> NSRect {
        layoutSubtreeIfNeeded()
        return window.convertToScreen(viewportView.convert(viewportView.bounds, to: nil))
    }

    private func screenHere(_ screen: NSRect, in window: NSWindow) -> NSRect {
        convert(window.convertFromScreen(screen), from: nil)
    }

    // MARK: - Folding

    /// The fold chrome a foldable guest drives through `display.posture`:
    /// the spine swallowing the screen. The guest's pixels are never scaled
    /// — a single-display guest has no second layout to switch to, and a
    /// host-side squeeze would read as a squashed wallpaper, not a fold.
    /// Instead an opaque spine band grows from the center by exactly the
    /// width a hinge at angle θ would hide from the viewer,
    /// 1 − cos((180−θ)/2): 180° leaves the panel untouched, 100° covers the
    /// middle ~23% (each visible half keeps its native scale, like a book's
    /// angled pages), and 0° closes the band over everything. Touches keep
    /// mapping through the band to the untouched panel underneath.
    private var foldAngle: CGFloat = 180
    private var fold: Fold?
    private let creaseLayer = CAGradientLayer()
    private static let foldDurationFallback: CFTimeInterval = 1.2

    private struct Fold {
        let fromAngle: CGFloat
        let toAngle: CGFloat
        let start: CFTimeInterval
        let duration: CFTimeInterval
    }

    private func installFoldChrome() {
        creaseLayer.frame = .zero
        creaseLayer.startPoint = CGPoint(x: 0, y: 0.5)
        creaseLayer.endPoint = CGPoint(x: 1, y: 0.5)
        // Soft shoulders into an opaque core, so the band reads as a fold
        // shadow rather than a rectangle.
        creaseLayer.colors = [
            NSColor.black.withAlphaComponent(0).cgColor,
            NSColor.black.withAlphaComponent(0.97).cgColor,
            NSColor.black.cgColor,
            NSColor.black.withAlphaComponent(0.97).cgColor,
            NSColor.black.withAlphaComponent(0).cgColor,
        ]
        creaseLayer.locations = [0, 0.3, 0.5, 0.7, 1]
        creaseLayer.opacity = 0
        creaseLayer.zPosition = 900
        viewportView.layer?.addSublayer(creaseLayer)
    }

    /// The fraction of the panel's width a hinge at `angle` hides from the
    /// viewer: one minus the cosine of each half's tilt.
    private static func hiddenFraction(for angle: CGFloat) -> CGFloat {
        let tilt = (180 - angle) * .pi / 180 / 2
        return 1 - max(cos(tilt), 0)
    }

    /// Folds the chrome to `angle` (0 closed … 180 open) over `duration`
    /// seconds, in step with the guest's own sweep.
    func setFold(angle: Double, duration: Double) {
        let target = CGFloat(min(max(angle, 0), 180))
        let seconds = duration > 0 ? duration : Self.foldDurationFallback
        guard window?.isVisible == true, seconds >= 0.15 else {
            foldAngle = target
            fold = nil
            applyFold()
            return
        }
        fold = Fold(
            fromAngle: foldAngle,
            toAngle: target,
            start: CACurrentMediaTime(),
            duration: seconds,
        )
        startDisplayLink()
    }

    /// Draws the current `foldAngle`: grow or shrink the spine band. The
    /// panel itself is never transformed.
    private func applyFold() {
        creaseLayer.opacity = foldAngle < 179.5 ? 1 : 0
        needsLayout = true
    }

    private func stepFold(now: CFTimeInterval) -> Bool {
        guard let fold else { return false }
        let progress = min(max((now - fold.start) / fold.duration, 0), 1)
        let eased = CGFloat(VPhoneDisplayOrientation.easedProgress(progress))
        foldAngle = fold.fromAngle + (fold.toAngle - fold.fromAngle) * eased
        applyFold()
        if progress >= 1 {
            self.fold = nil
            return false
        }
        return true
    }

    // MARK: - Layout

    /// The size of the device, or of the screen alone, and where its middle is.
    private func placement() -> (size: NSSize, center: NSPoint) {
        let outer = frameView.outerSize, middle = NSPoint(x: bounds.midX, y: bounds.midY)
        guard outer.width > 0 else { return (bounds.size, middle) }
        var kept: NSRect?
        if let reveal, let window {
            kept = screenHere(reveal.screen, in: window)
        } else if let pinned, pinned.size == bounds.size {
            kept = pinned.screen
        }
        guard let kept else {
            return (VPhoneDisplayOrientation.fittedSize(panel: outer, angle: angle, in: bounds.size), middle)
        }
        let scale = (orientation.isSideways ? kept.height : kept.width) / panelSize.width
        let offset = screenOffset(in: frameView.deviceFrame)
        return (
            NSSize(width: outer.width * scale, height: outer.height * scale),
            NSPoint(x: kept.midX - offset.x * scale, y: kept.midY - offset.y * scale),
        )
    }

    override func layout() {
        super.layout()
        let (size, center) = placement()
        // Sized unturned, then turned about its center.
        frameView.frameCenterRotation = 0
        frameView.frame = NSRect(
            x: center.x - size.width / 2,
            y: center.y - size.height / 2,
            width: size.width,
            height: size.height,
        )
        // Places the screen in the device before anything is laid out in it.
        frameView.layoutSubtreeIfNeeded()
        let screen = viewportView.bounds.size
        let backing = backingPanelSize.width > 0 ? backingPanelSize : panelSize
        let scale = panelSize.width > 0 ? screen.width / panelSize.width : 1
        // Without the last digits: the turn leaves 259.9999999999999 for 260,
        // and every other size draws the guest's screen again.
        func whole(_ length: CGFloat) -> CGFloat {
            (length * 1024).rounded() / 1024
        }
        let full = NSSize(width: whole(backing.width * scale), height: whole(backing.height * scale))
        displayView.frameCenterRotation = 0
        displayView.frame = NSRect(x: 0, y: screen.height - full.height, width: full.width, height: full.height)
        // The spine band hides the folded fraction of the panel. Keep a
        // hairline floor so it never flickers between zero width and the soft
        // shoulder.
        let bandWidth = max(screen.width * Self.hiddenFraction(for: foldAngle), 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        darkLayer.frame = viewportView.bounds
        creaseLayer.frame = NSRect(x: (screen.width - bandWidth) / 2, y: 0, width: bandWidth, height: screen.height)
        CATransaction.commit()
        frameView.frameCenterRotation = angle
        if let vmView = displayView as? VPhoneVirtualMachineView {
            vmView.enclosingDisplayRotation = angle
            vmView.activePanelPixels = NSSize(width: panelSize.width * vmView.screenScale,
                                               height: panelSize.height * vmView.screenScale)
        }
    }
}
