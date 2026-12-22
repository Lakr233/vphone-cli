import AppKit
import VPhoneInterfaceKit

// MARK: - Axes and Interaction

enum VPhoneAttitudeAxis: String, CaseIterable, Identifiable {
    case roll, pitch, yaw

    var id: Self { self }
    var title: String {
        switch self {
        case .roll: "Roll"
        case .pitch: "Pitch"
        case .yaw: "Yaw"
        }
    }

    var range: ClosedRange<Double> { self == .pitch ? -90 ... 90 : -180 ... 180 }
    var color: NSColor {
        switch self {
        case .roll: .systemGreen
        case .pitch: .systemRed
        case .yaw: .systemBlue
        }
    }

    var size: NSSize {
        switch self {
        case .roll: NSSize(width: 248, height: 80)
        case .pitch: NSSize(width: 80, height: 248)
        case .yaw: NSSize(width: 144, height: 144)
        }
    }

    @MainActor func value(in model: VPhoneMotionModel) -> Double {
        switch self {
        case .roll: model.xValue
        case .pitch: model.yValue
        case .yaw: model.zValue
        }
    }

    @MainActor func adjust(_ delta: Double, in model: VPhoneMotionModel) {
        guard model.canEdit, delta.isFinite else { return }
        let value = min(range.upperBound, max(range.lowerBound, value(in: model) + delta))
        switch self {
        case .roll: model.xValue = value
        case .pitch: model.yValue = value
        case .yaw: model.zValue = value
        }
    }

    /// The shortest signed turn avoids a jump when a circular drag crosses ±π.
    static func angularDelta(from: Double, to: Double) -> Double {
        atan2(sin(to - from), cos(to - from)) * 180 / .pi
    }

    func scrollDelta(x: Double, y: Double, precise: Bool) -> Double {
        let delta = self == .roll && abs(x) > abs(y) ? x : y
        let direction = self == .pitch ? 1.0 : -1.0
        return direction * delta * (precise ? 0.25 : 2)
    }
}

/// Turns wheel deltas and incremental drags into angles. It covers its own
/// panel only, so the guest's display keeps its mouse and trackpad events.
@MainActor
final class VPhoneAttitudeDialInputView: NSView {
    var axis = VPhoneAttitudeAxis.roll
    var enabled = false {
        didSet {
            if enabled != oldValue {
                window?.invalidateCursorRects(for: self)
            }
        }
    }

    var adjust: (@MainActor (Double) -> Void)?
    var hover: (@MainActor (Bool) -> Void)?
    private var lastPoint: NSPoint?
    private var tracking: NSTrackingArea?

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: enabled ? .openHand : .arrow)
    }

    override func mouseEntered(with _: NSEvent) { hover?(true) }
    override func mouseExited(with _: NSEvent) { hover?(false) }
    override func mouseDown(with event: NSEvent) {
        guard enabled else { return }
        lastPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        defer { lastPoint = point }
        guard enabled, let lastPoint else { return }
        let delta: Double
        switch axis {
        case .roll: delta = -Double(point.x - lastPoint.x) * 0.5
        case .pitch: delta = -Double(point.y - lastPoint.y) * 0.5
        case .yaw:
            let center = NSPoint(x: bounds.midX, y: bounds.midY)
            // Near the hub an angle is undefined; rebase instead of jumping.
            guard hypot(point.x - center.x, point.y - center.y) > 12,
                  hypot(lastPoint.x - center.x, lastPoint.y - center.y) > 12 else { return }
            delta = -VPhoneAttitudeAxis.angularDelta(
                from: atan2(lastPoint.y - center.y, lastPoint.x - center.x),
                to: atan2(point.y - center.y, point.x - center.x),
            )
        }
        adjust?(delta)
    }

    override func mouseUp(with _: NSEvent) { lastPoint = nil }

    override func scrollWheel(with event: NSEvent) {
        guard enabled else { return }
        adjust?(axis.scrollDelta(x: event.scrollingDeltaX, y: event.scrollingDeltaY, precise: event.hasPreciseScrollingDeltas))
    }
}

// MARK: - Dial Faces

/// One dial: a scale that moves under a fixed marker, with the angle over it.
///
/// Drawn with layers, so that the render server moves the scale. Coordinates
/// here have their origin at the bottom left.
final class VPhoneAttitudeDialView: NSView {
    private static let faceColor = NSColor(srgbRed: 0.102, green: 0.102, blue: 0.102, alpha: 1)

    private let axis: VPhoneAttitudeAxis
    private let model: VPhoneMotionModel
    private weak var controller: VPhoneAttitudeDialsWindowController?
    private let input = VPhoneAttitudeDialInputView()

    /// Grows and fades in as the dial is shown, and back as it is hidden.
    private let stage = CALayer()
    /// The dial itself, dimmed while it cannot be turned.
    private let face = CALayer()
    private let scale = CALayer()
    private let marker = CALayer()
    private let readout = CALayer()
    private let titleLayer = CATextLayer()
    private let valueLayer = CATextLayer()
    private var angle = 0.0

    init(axis: VPhoneAttitudeAxis, controller: VPhoneAttitudeDialsWindowController) {
        self.axis = axis
        self.controller = controller
        model = controller.model
        super.init(frame: NSRect(origin: .zero, size: axis.size))
        // The dials are dark over any desktop, as the guest's display is.
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.addSublayer(stage)
        stage.addSublayer(face)
        face.masksToBounds = true
        face.borderWidth = 1
        for part in [scale, marker, readout] {
            face.addSublayer(part)
        }
        for text in [titleLayer, valueLayer] {
            text.alignmentMode = .center
            readout.addSublayer(text)
        }

        input.axis = axis
        input.adjust = { [axis, model] in axis.adjust($0, in: model) }
        input.hover = { [axis, weak controller] in controller?.setHovered($0 ? axis : nil) }
        input.setAccessibilityElement(false)
        addSubview(input)

        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel(VPhoneLocalization.text(axis.title))
        setAccessibilityIdentifier("attitude-dial-" + axis.rawValue)

        observe { view in
            let value = view.axis.value(in: view.model)
            view.show(value)
        }
        observe { view in
            let canEdit = view.model.canEdit
            view.input.enabled = canEdit
            view.setAccessibilityEnabled(canEdit)
            CATransaction.animate(nil) { view.face.opacity = canEdit ? 1 : 0.5 }
        }
        observe { view in
            let isPresented = view.controller?.isPresented == true
            CATransaction.animate(0.2) {
                view.stage.opacity = isPresented ? 1 : 0
                view.stage.transform = isPresented ? CATransform3DIdentity : CATransform3DMakeScale(0.85, 0.85, 1)
            }
        }
        observe { view in
            let isHovered = view.controller?.hoveredAxis == view.axis
            CATransaction.animate(0.15) { view.updateBorder(isHovered: isHovered) }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    // MARK: - Value

    private var valueText: String {
        angle.formatted(.number.precision(.fractionLength(0 ... 1))) + "°"
    }

    private func show(_ value: Double) {
        angle = value
        CATransaction.animate(nil) { updateReadout() }
        CATransaction.animate(0.12) { moveScale() }
        if accessibilityValue() as? String != valueText {
            setAccessibilityValue(valueText)
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }

    /// One degree is two points along a straight scale. The circular one turns
    /// clockwise as the angle grows.
    private func moveScale() {
        let center = CGPoint(x: face.bounds.midX, y: face.bounds.midY)
        switch axis {
        case .roll: scale.position = CGPoint(x: center.x - angle * 2, y: center.y)
        case .pitch: scale.position = CGPoint(x: center.x, y: center.y - angle * 2)
        case .yaw:
            scale.position = center
            scale.transform = CATransform3DMakeRotation(-angle * .pi / 180, 0, 0, 1)
        }
    }

    // MARK: - Layout

    override func layout() {
        super.layout()
        let frame = bounds.insetBy(dx: 2, dy: 2)
        input.frame = frame
        CATransaction.animate(nil) {
            let size = frame.size
            // Bounds and position, as a frame is undefined for a scaled layer.
            stage.bounds = CGRect(origin: .zero, size: size)
            stage.position = CGPoint(x: frame.midX, y: frame.midY)
            face.frame = stage.bounds
            face.cornerRadius = axis == .yaw ? min(size.width, size.height) / 2 : 8
            scale.bounds = CGRect(origin: .zero, size: scaleSize)
            switch axis {
            case .roll: marker.frame = CGRect(x: size.width / 2 - 1, y: size.height - 28, width: 2, height: 20)
            case .pitch: marker.frame = CGRect(x: 8, y: size.height / 2 - 1, width: 20, height: 2)
            case .yaw: marker.frame = CGRect(x: size.width / 2 - 1, y: size.height / 2 + 47, width: 2, height: 16)
            }
            moveScale()
            updateReadout()
        }
        needsDisplay = true
    }

    private var scaleSize: CGSize {
        let size = bounds.insetBy(dx: 2, dy: 2).size
        return switch axis {
        case .roll: CGSize(width: 720, height: size.height)
        case .pitch: CGSize(width: size.width, height: 720)
        case .yaw: size
        }
    }

    // MARK: - Drawing

    override var wantsUpdateLayer: Bool {
        true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    /// Resolves the colors and draws the scale, once and again for another
    /// appearance or display.
    override func updateLayer() {
        let density = window?.backingScaleFactor ?? 2
        let isHovered = controller?.hoveredAxis == axis
        CATransaction.animate(nil) {
            face.backgroundColor = Self.faceColor.cgColor
            readout.backgroundColor = Self.faceColor.cgColor
            effectiveAppearance.performAsCurrentDrawingAppearance {
                marker.backgroundColor = axis.color.cgColor
                scale.contentsScale = density
                scale.contents = VPhoneAttitudeScale.image(axis, size: scaleSize, density: density)
            }
            updateBorder(isHovered: isHovered)
            updateReadout()
            titleLayer.contentsScale = density
            valueLayer.contentsScale = density
        }
    }

    private func updateBorder(isHovered: Bool) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            face.borderColor = (isHovered ? axis.color : NSColor(white: 0.2, alpha: 1)).cgColor
        }
    }

    /// The axis over its angle, on a patch that keeps the scale off the text.
    private func updateReadout() {
        let font = NSFont.monospacedSystemFont(
            ofSize: NSFont.preferredFont(forTextStyle: .caption1).pointSize,
            weight: .regular,
        )
        effectiveAppearance.performAsCurrentDrawingAppearance {
            // A text layer keeps the colors it is given, so they are resolved.
            let secondary = NSColor(cgColor: NSColor.secondaryLabelColor.cgColor) ?? .gray
            let accent = NSColor(cgColor: axis.color.cgColor) ?? axis.color
            let title = NSAttributedString(
                string: VPhoneLocalization.text(axis.title),
                attributes: [.font: font, .foregroundColor: secondary],
            )
            let value = NSAttributedString(string: valueText, attributes: [.font: font, .foregroundColor: accent])
            titleLayer.string = title
            valueLayer.string = value
            let titleSize = title.size()
            let valueSize = value.size()
            let width = ceil(max(titleSize.width, valueSize.width))
            let line = ceil(max(titleSize.height, valueSize.height))
            readout.bounds = CGRect(x: 0, y: 0, width: width + 8, height: line * 2 + 12)
            readout.position = CGPoint(x: face.bounds.midX, y: face.bounds.midY)
            valueLayer.frame = CGRect(x: 4, y: 4, width: width, height: line)
            titleLayer.frame = CGRect(x: 4, y: line + 8, width: width, height: line)
        }
    }

    // MARK: - Accessibility

    override func accessibilityPerformIncrement() -> Bool {
        axis.adjust(1, in: model)
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        axis.adjust(-1, in: model)
        return true
    }
}

/// The marks and numbers of a scale, drawn from its top left corner.
private enum VPhoneAttitudeScale {
    @MainActor
    static func image(_ axis: VPhoneAttitudeAxis, size: CGSize, density: CGFloat) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil,
            width: Int(size.width * density),
            height: Int(size.height * density),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ) else { return nil }
        context.scaleBy(x: density, y: density)
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        if axis == .yaw {
            drawCircle(size, axis.color)
        } else {
            drawLine(size, axis.color, isVertical: axis == .pitch)
        }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    @MainActor
    private static func drawCircle(_ size: CGSize, _ color: NSColor) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let radius = min(size.width, size.height) / 2 - 12
        for tick in 0 ..< 72 {
            let angle = Double(tick) * .pi / 36
            func point(_ distance: CGFloat) -> CGPoint {
                CGPoint(x: center.x + sin(angle) * distance, y: center.y - cos(angle) * distance)
            }
            let isMajor = tick.isMultiple(of: 6)
            drawTick(from: point(radius - (isMajor ? 12 : 6)), to: point(radius), isZero: tick == 0, color)
            if isMajor {
                drawNumber((tick > 36 ? tick - 72 : tick) * 5, at: point(radius - 24), size: 9)
            }
        }
    }

    @MainActor
    private static func drawLine(_ size: CGSize, _ color: NSColor, isVertical: Bool) {
        let fontSize = NSFont.preferredFont(forTextStyle: .caption2).pointSize
        for degrees in stride(from: -180, through: 180, by: 5) {
            let position = CGFloat(isVertical ? 180 - degrees : degrees + 180) * 2
            func point(_ depth: CGFloat) -> CGPoint {
                isVertical ? CGPoint(x: depth, y: position) : CGPoint(x: position, y: depth)
            }
            let isMajor = degrees.isMultiple(of: 30)
            drawTick(from: point(8), to: point(8 + (isMajor ? 16 : 8)), isZero: degrees == 0, color)
            if isMajor {
                drawNumber(degrees, at: point(isVertical ? size.width - 20 : size.height - 16), size: fontSize)
            }
        }
    }

    @MainActor
    private static func drawTick(from start: CGPoint, to end: CGPoint, isZero: Bool, _ color: NSColor) {
        let path = NSBezierPath()
        path.move(to: start)
        path.line(to: end)
        path.lineWidth = isZero ? 2 : 1
        (isZero ? color : .systemGray).setStroke()
        path.stroke()
    }

    @MainActor
    private static func drawNumber(_ number: Int, at center: CGPoint, size: CGFloat) {
        let text = NSAttributedString(string: "\(number)", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular),
            .foregroundColor: NSColor.systemGray,
        ])
        let bounds = text.size()
        text.draw(at: CGPoint(x: center.x - bounds.width / 2, y: center.y - bounds.height / 2))
    }
}

// MARK: - Hover Axes

/// The axis a dial turns the device around, drawn over the guest's display
/// while the pointer is on that dial.
final class VPhoneAttitudeAxesOverlayView: NSView {
    private weak var controller: VPhoneAttitudeDialsWindowController?
    private let rollAxis = CALayer()
    private let pitchAxis = CALayer()
    /// Turns with the yaw angle; the dot shows how far.
    private let yawAxis = CALayer()
    private let yawCircle = CAShapeLayer()
    private let yawDot = CALayer()

    init(controller: VPhoneAttitudeDialsWindowController) {
        self.controller = controller
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        for part in [rollAxis, pitchAxis, yawAxis] {
            layer?.addSublayer(part)
        }
        yawAxis.addSublayer(yawCircle)
        yawAxis.addSublayer(yawDot)
        yawCircle.fillColor = nil
        yawCircle.lineWidth = 2
        yawDot.cornerRadius = 3
        setAccessibilityElement(false)
        observe { view in
            let hovered = view.controller?.hoveredAxis
            CATransaction.animate(0.15) {
                view.rollAxis.opacity = hovered == .roll ? 0.85 : 0
                view.pitchAxis.opacity = hovered == .pitch ? 0.85 : 0
                view.yawAxis.opacity = hovered == .yaw ? 0.85 : 0
            }
        }
        observe { view in
            let angle = view.controller?.model.zValue ?? 0
            CATransaction.animate(0.12) {
                view.yawAxis.transform = CATransform3DMakeRotation(-angle * .pi / 180, 0, 0, 1)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let diameter = max(min(bounds.width, bounds.height) - 24, 0)
        CATransaction.animate(nil) {
            rollAxis.bounds = CGRect(x: 0, y: 0, width: 2, height: max(bounds.height - 24, 0))
            pitchAxis.bounds = CGRect(x: 0, y: 0, width: max(bounds.width - 24, 0), height: 2)
            yawAxis.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
            for part in [rollAxis, pitchAxis, yawAxis] {
                part.position = center
            }
            yawCircle.frame = yawAxis.bounds
            yawCircle.path = CGPath(ellipseIn: yawAxis.bounds, transform: nil)
            yawDot.frame = CGRect(x: diameter / 2 - 3, y: diameter - 6, width: 6, height: 6)
        }
    }

    override var wantsUpdateLayer: Bool {
        true
    }

    override func updateLayer() {
        CATransaction.animate(nil) {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                rollAxis.backgroundColor = VPhoneAttitudeAxis.roll.color.cgColor
                pitchAxis.backgroundColor = VPhoneAttitudeAxis.pitch.color.cgColor
                yawCircle.strokeColor = VPhoneAttitudeAxis.yaw.color.cgColor
                yawDot.backgroundColor = VPhoneAttitudeAxis.yaw.color.cgColor
            }
        }
    }
}

// MARK: - Animation

private extension CATransaction {
    /// Applies layer changes over `duration`, easing out, or at once: without
    /// a duration, or while Reduce Motion is on.
    @MainActor
    static func animate(_ duration: CFTimeInterval?, _ change: () -> Void) {
        begin()
        if let duration, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            setAnimationDuration(duration)
            setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            setDisableActions(true)
        }
        change()
        commit()
    }
}
