import AppKit
import QuartzCore

/// An arc that turns without end, drawn by the render server.
///
/// For a row that is filled again while it shows: a progress indicator there
/// starts over at every refresh, so a long step looks stuck.
public final class VPhoneSpinnerView: NSView {
    private let arc = CAShapeLayer()
    private let diameter: CGFloat

    public init(diameter: CGFloat = 12, label: String? = nil) {
        self.diameter = diameter
        super.init(frame: .zero)
        wantsLayer = true
        arc.fillColor = nil
        arc.lineWidth = 2
        arc.lineCap = .round
        arc.strokeEnd = 0.7
        layer?.addSublayer(arc)
        fixedWidth()
        setAccessibilityElement(true)
        setAccessibilityRole(.busyIndicator)
        setAccessibilityLabel(label)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override public var intrinsicContentSize: NSSize {
        NSSize(width: diameter, height: diameter)
    }

    override public var wantsUpdateLayer: Bool {
        true
    }

    override public func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            arc.strokeColor = NSColor.secondaryLabelColor.cgColor
        }
    }

    override public func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        arc.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        arc.position = CGPoint(x: bounds.midX, y: bounds.midY)
        arc.path = CGPath(ellipseIn: arc.bounds.insetBy(dx: 1, dy: 1), transform: nil)
        CATransaction.commit()
    }

    /// A layer loses its animations with its window, so they start again here.
    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, arc.animation(forKey: "turn") == nil else { return }
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        turn.fromValue = 0
        turn.toValue = -2 * Double.pi
        turn.duration = 1
        turn.repeatCount = .infinity
        turn.isRemovedOnCompletion = false
        arc.add(turn, forKey: "turn")
    }
}
