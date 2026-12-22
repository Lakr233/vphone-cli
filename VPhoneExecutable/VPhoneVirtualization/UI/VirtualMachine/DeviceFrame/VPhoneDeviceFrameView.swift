import AppKit
import QuartzCore

// MARK: - Device Frame View

/// Draws a device's body with its buttons, and holds the guest's screen in it.
/// Portrait; the display container turns it with the guest's interface.
final class VPhoneDeviceFrameView: NSView {
    /// Its corners change as an iPhone Duo folds; its buttons stay.
    var deviceFrame: VPhoneDeviceFrame {
        didSet { needsLayout = true }
    }

    /// The guest's screen, cut to the panel's corners.
    let screenView = NSView()
    /// A button went down or came up.
    var onKey: ((VPhoneDeviceFrame.Key, _ down: Bool) -> Void)?

    /// The panel's size in points. The frame keeps its proportions to it.
    var panelSize: NSSize = .zero {
        didSet { needsLayout = true }
    }

    private let bodyView: VPhoneDeviceBodyView
    private let keyViews: [VPhoneDeviceKeyView]
    /// Cuts the screen of a closed iPhone Duo, whose corners differ.
    private let screenMask = CAShapeLayer()
    private var screenShape: CGPath?

    init(deviceFrame: VPhoneDeviceFrame) {
        self.deviceFrame = deviceFrame
        bodyView = VPhoneDeviceBodyView(finish: deviceFrame.finish)
        keyViews = deviceFrame.buttons.map { VPhoneDeviceKeyView(button: $0, finish: deviceFrame.finish) }
        super.init(frame: .zero)
        wantsLayer = true
        // Side buttons go under the body, which hides the part inside it.
        for view in keyViews where view.button.edge != .chin {
            addSubview(view)
        }
        addSubview(bodyView)
        screenView.wantsLayer = true
        screenView.layer?.backgroundColor = NSColor.black.cgColor
        screenView.layer?.masksToBounds = true
        screenView.layer?.cornerCurve = .continuous
        addSubview(screenView)
        for view in keyViews where view.button.edge == .chin {
            addSubview(view)
        }
        for view in keyViews {
            let key = view.button.key
            view.onPress = { [weak self] down in self?.onKey?(key, down) }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - Layout

    override func layout() {
        super.layout()
        let outer = deviceFrame.outerSize(panel: panelSize)
        guard outer.width > 0, bounds.width > 0 else { return }
        let scale = bounds.width / outer.width
        func scaled(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bodyView.frame = bounds
        bodyView.update(
            body: scaled(deviceFrame.bodyRect(panel: panelSize)),
            corners: deviceFrame.bodyCorners.scaled(by: scale),
            band: deviceFrame.band * scale,
            earpiece: deviceFrame.earpieceRect(panel: panelSize).map(scaled),
        )
        screenView.frame = backingAlignedRect(scaled(deviceFrame.screenRect(panel: panelSize)), options: .alignAllEdgesNearest)
        let corners = deviceFrame.screenCorners.scaled(by: scale)
        let shape = corners.path(in: screenView.bounds)
        screenShape = shape
        // The layer's own corners cost less over a live display than a mask.
        screenView.layer?.cornerRadius = corners.uniform ?? 0
        screenView.layer?.mask = corners.uniform == nil ? screenMask : nil
        screenMask.frame = screenView.bounds
        screenMask.path = shape
        screenMask.contentsScale = window?.backingScaleFactor ?? 2
        for view in keyViews {
            view.frame = scaled(deviceFrame.rect(of: view.button, panel: panelSize))
            view.scale = scale
        }
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    // MARK: - Mouse

    /// Only the device takes the mouse, not the margin around it, and the
    /// glass beside a rounded corner is not the screen.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        let point = convert(point, from: superview)
        if hit === self {
            return bodyView.contains(point) ? self : nil
        }
        if hit.isDescendant(of: screenView), screenShape?.contains(screenView.convert(point, from: self)) == false {
            return self
        }
        return hit
    }

    /// Lets go of a button whose release the mouse may never send, because an
    /// alert or another window took over.
    func releaseButtons() {
        keyViews.forEach { $0.release() }
    }

    /// A click on the device counts even when it brings the window forward, as
    /// one on the screen does.
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    /// The body moves the window, as the Simulator's does.
    override func mouseDown(with event: NSEvent) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        window.performDrag(with: event)
    }
}

// MARK: - Body

/// The metal band and the black glass inside it.
private final class VPhoneDeviceBodyView: NSView {
    private let metal = CAGradientLayer()
    private let metalMask = CAShapeLayer()
    private let edge = CAShapeLayer()
    private let shine = CAShapeLayer()
    private let glass = CAShapeLayer()
    private let glassEdge = CAShapeLayer()
    private let earpiece = CALayer()

    init(finish: VPhoneDeviceFrame.Finish) {
        super.init(frame: .zero)
        wantsLayer = true
        metal.colors = finish.sweep
        metal.locations = [0, 0.16, 0.34, 0.5, 0.68, 0.86, 1]
        metal.startPoint = CGPoint(x: 0, y: 1)
        metal.endPoint = CGPoint(x: 1, y: 0)
        metal.mask = metalMask
        for line in [edge, shine, glassEdge] {
            line.fillColor = nil
        }
        edge.strokeColor = NSColor.black.withAlphaComponent(0.45).cgColor
        shine.strokeColor = NSColor.white.withAlphaComponent(finish.shine).cgColor
        glass.fillColor = NSColor.black.cgColor
        glass.strokeColor = NSColor.black.cgColor
        glassEdge.strokeColor = NSColor.white.withAlphaComponent(0.1).cgColor
        earpiece.backgroundColor = NSColor(white: 0.13, alpha: 1).cgColor
        for sublayer in [metal, edge, shine, glass, glassEdge, earpiece] {
            layer?.addSublayer(sublayer)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func update(body: CGRect, corners: VPhoneDeviceFrame.Corners, band: CGFloat, earpiece slot: CGRect?) {
        func outline(inset: CGFloat) -> CGPath {
            corners.offset(by: -inset).path(in: body.insetBy(dx: inset, dy: inset))
        }
        metal.frame = bounds
        metalMask.frame = bounds
        metalMask.path = outline(inset: 0)
        edge.lineWidth = band * 0.24
        edge.path = outline(inset: band * 0.12)
        shine.lineWidth = band * 0.2
        shine.path = outline(inset: band * 0.42)
        // The dark seam between metal and glass.
        glass.lineWidth = band * 0.3
        glass.path = outline(inset: band)
        glassEdge.lineWidth = band * 0.14
        glassEdge.path = outline(inset: band * 1.25)
        earpiece.frame = slot ?? .zero
        earpiece.cornerRadius = earpiece.bounds.height / 2
        let scale = window?.backingScaleFactor ?? 2
        for sublayer in [edge, shine, glass, glassEdge, metalMask] {
            sublayer.contentsScale = scale
        }
    }

    func contains(_ point: NSPoint) -> Bool {
        metalMask.path?.contains(point) == true
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }
}

// MARK: - Button

/// One of the device's buttons. It is down in the guest for as long as the
/// mouse holds it, so a held side button does what holding a real one does.
private final class VPhoneDeviceKeyView: NSView {
    let button: VPhoneDeviceFrame.Button
    var onPress: ((Bool) -> Void)?
    var scale: CGFloat = 1 {
        didSet { needsLayout = true }
    }

    private let cap = CAGradientLayer()
    private let ring = CAShapeLayer()
    private var isPressed = false {
        didSet { updateAppearance() }
    }

    private var isHovered = false {
        didSet { updateAppearance() }
    }

    init(button: VPhoneDeviceFrame.Button, finish: VPhoneDeviceFrame.Finish) {
        self.button = button
        super.init(frame: .zero)
        wantsLayer = true
        if button.edge == .chin {
            ring.fillColor = NSColor(white: 0.05, alpha: 1).cgColor
            ring.strokeColor = NSColor(white: 0.32, alpha: 1).cgColor
            layer?.addSublayer(ring)
        } else {
            cap.colors = finish.cap
            cap.borderColor = NSColor.black.withAlphaComponent(0.4).cgColor
            // Light across the cap, from the outside in.
            cap.startPoint = button.edge == .top ? CGPoint(x: 0.5, y: 1) : CGPoint(x: button.edge == .left ? 0 : 1, y: 0.5)
            cap.endPoint = button.edge == .top ? CGPoint(x: 0.5, y: 0) : CGPoint(x: button.edge == .left ? 1 : 0, y: 0.5)
            layer?.addSublayer(cap)
        }
        toolTip = button.key.title
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(button.key.title)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.frame = bounds
        ring.lineWidth = 2.5 * scale
        ring.path = CGPath(ellipseIn: bounds.insetBy(dx: 2 * scale, dy: 2 * scale), transform: nil)
        ring.contentsScale = window?.backingScaleFactor ?? 2
        // `frame` is undefined under a transform, which a press sets.
        cap.bounds = bounds
        cap.position = CGPoint(x: bounds.midX, y: bounds.midY)
        cap.cornerRadius = min(1.8 * scale, bounds.width / 2)
        cap.borderWidth = 0.6 * scale
        CATransaction.commit()
    }

    private func updateAppearance() {
        let travel = isPressed ? button.height * scale * 0.5 : 0
        let offset: CGVector = switch button.edge {
        case .left: CGVector(dx: travel, dy: 0)
        case .right: CGVector(dx: -travel, dy: 0)
        case .top: CGVector(dx: 0, dy: -travel)
        case .chin: .zero
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.1)
        cap.setAffineTransform(CGAffineTransform(translationX: offset.dx, y: offset.dy))
        // Hovering lights the cap, so a button this thin can be told from the
        // body before it is pressed.
        cap.borderColor = isHovered
            ? NSColor.white.withAlphaComponent(0.75).cgColor
            : NSColor.black.withAlphaComponent(0.4).cgColor
        ring.fillColor = NSColor(white: isPressed ? 0.16 : isHovered ? 0.1 : 0.05, alpha: 1).cgColor
        CATransaction.commit()
    }

    // MARK: - Mouse

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
    }

    override func mouseDown(with _: NSEvent) {
        isPressed = true
        onPress?(true)
    }

    /// Sent to the view the mouse went down in, wherever it comes up.
    override func mouseUp(with _: NSEvent) {
        release()
    }

    func release() {
        guard isPressed else { return }
        isPressed = false
        onPress?(false)
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?(true)
        onPress?(false)
        return true
    }
}

// MARK: - Appearance

private extension VPhoneDeviceFrame.Key {
    var title: String {
        switch self {
        case .action: VPhoneLocalization.text("Action Button")
        case .ringSwitch: VPhoneLocalization.text("Ring/Silent Switch")
        case .volumeUp: VPhoneLocalization.text("Volume Up")
        case .volumeDown: VPhoneLocalization.text("Volume Down")
        case .side, .watchSide: VPhoneLocalization.text("Side Button")
        case .home: VPhoneLocalization.text("Home Button")
        case .crown: VPhoneLocalization.text("Digital Crown")
        }
    }
}

private extension VPhoneDeviceFrame.Finish {
    /// The metal around the body from its top left corner to its bottom right
    /// one: light falls on two opposite corners and fades between them.
    var sweep: [CGColor] {
        let shades: [CGFloat] = switch self {
        case .titanium: [0.80, 0.58, 0.50, 0.64, 0.48, 0.56, 0.74]
        case .graphite: [0.46, 0.28, 0.22, 0.32, 0.21, 0.27, 0.42]
        case .silver: [0.92, 0.76, 0.68, 0.80, 0.67, 0.75, 0.90]
        }
        return shades.map(color)
    }

    var cap: [CGColor] {
        switch self {
        case .titanium: [color(0.46), color(0.66)]
        case .graphite: [color(0.20), color(0.36)]
        case .silver: [color(0.62), color(0.84)]
        }
    }

    /// The bright line along the middle of the band.
    var shine: CGFloat {
        switch self {
        case .titanium: 0.42
        case .graphite: 0.26
        case .silver: 0.6
        }
    }

    private func color(_ shade: CGFloat) -> CGColor {
        switch self {
        // Natural titanium is a warm grey, graphite a cool one.
        case .titanium: CGColor(srgbRed: shade, green: shade * 0.975, blue: shade * 0.935, alpha: 1)
        case .graphite: CGColor(srgbRed: shade * 0.98, green: shade * 0.99, blue: shade * 1.03, alpha: 1)
        case .silver: CGColor(srgbRed: shade, green: shade, blue: shade * 1.01, alpha: 1)
        }
    }
}
