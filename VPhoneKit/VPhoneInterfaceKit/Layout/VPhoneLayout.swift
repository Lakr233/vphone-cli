import AppKit

// MARK: - Constraints

public extension NSView {
    /// Adds `child` with its edges on this view's, inset by `insets`.
    func embed(_ child: NSView, insets: NSEdgeInsets = NSEdgeInsets()) {
        child.translatesAutoresizingMaskIntoConstraints = false
        addSubview(child)
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            child.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.left),
            trailingAnchor.constraint(equalTo: child.trailingAnchor, constant: insets.right),
            bottomAnchor.constraint(equalTo: child.bottomAnchor, constant: insets.bottom),
        ])
    }

    /// Adds `child` in the middle, no closer to an edge than `margin`.
    func embedCentered(_ child: NSView, margin: CGFloat = 0) {
        child.translatesAutoresizingMaskIntoConstraints = false
        addSubview(child)
        NSLayoutConstraint.activate([
            child.centerXAnchor.constraint(equalTo: centerXAnchor),
            child.centerYAnchor.constraint(equalTo: centerYAnchor),
            child.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: margin),
            child.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: margin),
        ])
    }

    @discardableResult
    func width(_ width: CGFloat) -> Self {
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: width).isActive = true
        return self
    }

    @discardableResult
    func height(_ height: CGFloat) -> Self {
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: height).isActive = true
        return self
    }

    @discardableResult
    func minWidth(_ width: CGFloat) -> Self {
        widthAnchor.constraint(greaterThanOrEqualToConstant: width).isActive = true
        return self
    }

    @discardableResult
    func maxWidth(_ width: CGFloat) -> Self {
        widthAnchor.constraint(lessThanOrEqualToConstant: width).isActive = true
        return self
    }

    @discardableResult
    func minHeight(_ height: CGFloat) -> Self {
        heightAnchor.constraint(greaterThanOrEqualToConstant: height).isActive = true
        return self
    }

    @discardableResult
    func maxHeight(_ height: CGFloat) -> Self {
        heightAnchor.constraint(lessThanOrEqualToConstant: height).isActive = true
        return self
    }

    /// Keeps the view at its own width; its neighbours give way first.
    @discardableResult
    func fixedWidth() -> Self {
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        return self
    }

    /// Lets the view take the room its neighbours leave, and give it back.
    @discardableResult
    func flexibleWidth() -> Self {
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return self
    }

    @discardableResult
    func help(_ text: String?) -> Self {
        toolTip = text
        return self
    }
}

public extension NSEdgeInsets {
    init(all inset: CGFloat) {
        self.init(top: inset, left: inset, bottom: inset, right: inset)
    }

    init(horizontal: CGFloat, vertical: CGFloat) {
        self.init(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
    }
}

// MARK: - Stacks

/// A stack that leaves hidden views out of its layout.
public final class VPhoneStackView: NSStackView {
    public static func vertical(
        spacing: CGFloat = 8,
        alignment: NSLayoutConstraint.Attribute = .leading,
        insets: NSEdgeInsets = NSEdgeInsets(),
        _ views: [NSView],
    ) -> VPhoneStackView {
        make(.vertical, spacing, alignment, insets, views)
    }

    public static func horizontal(
        spacing: CGFloat = 8,
        alignment: NSLayoutConstraint.Attribute = .centerY,
        insets: NSEdgeInsets = NSEdgeInsets(),
        _ views: [NSView],
    ) -> VPhoneStackView {
        make(.horizontal, spacing, alignment, insets, views)
    }

    private static func make(
        _ orientation: NSUserInterfaceLayoutOrientation,
        _ spacing: CGFloat,
        _ alignment: NSLayoutConstraint.Attribute,
        _ insets: NSEdgeInsets,
        _ views: [NSView],
    ) -> VPhoneStackView {
        let stack = VPhoneStackView()
        stack.orientation = orientation
        stack.spacing = spacing
        stack.alignment = alignment
        stack.edgeInsets = insets
        stack.distribution = .fill
        stack.detachesHiddenViews = true
        for view in views {
            stack.addArrangedSubview(view)
        }
        return stack
    }

    /// Replaces every view.
    public func setViews(_ views: [NSView]) {
        for view in arrangedSubviews {
            view.removeFromSuperview()
        }
        for view in views {
            addArrangedSubview(view)
        }
    }

    /// Makes an arranged view as wide as a vertical stack's content.
    public func addFullWidth(_ view: NSView) {
        addArrangedSubview(view)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalTo: widthAnchor, constant: -(edgeInsets.left + edgeInsets.right)).isActive = true
    }
}

/// Empty room that grows before anything beside it does.
public final class VPhoneSpacer: NSView {
    public init(minLength: CGFloat = 0) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.init(1), for: .vertical)
        widthAnchor.constraint(greaterThanOrEqualToConstant: minLength).isActive = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}

/// A one-point line in the separator color.
public final class VPhoneDivider: NSBox {
    public init(vertical: Bool = false, color: NSColor = .separatorColor) {
        super.init(frame: .zero)
        boxType = .custom
        borderWidth = 0
        fillColor = color
        translatesAutoresizingMaskIntoConstraints = false
        (vertical ? widthAnchor : heightAnchor).constraint(equalToConstant: 1).isActive = true
        setContentHuggingPriority(.required, for: vertical ? .horizontal : .vertical)
    }

    @available(*, unavailable)
    public required init?(coder _: NSCoder) {
        nil
    }
}

// MARK: - Containers

/// Shows one child at a time, filling the container.
public final class VPhoneSwitcherView: NSView {
    public private(set) var current: NSView?

    /// Swaps in `view`; showing the one already on screen does nothing.
    public func show(_ view: NSView?) {
        guard view !== current else { return }
        current?.removeFromSuperview()
        current = view
        if let view {
            embed(view)
        }
    }
}

/// A view filled with a color or material-like system color that follows the
/// appearance.
public final class VPhoneBackgroundView: NSView {
    public var color: NSColor {
        didSet { needsDisplay = true }
    }

    public init(_ color: NSColor) {
        self.color = color
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override public var isOpaque: Bool {
        color.alphaComponent == 1
    }

    override public func draw(_: NSRect) {
        color.setFill()
        bounds.fill()
    }
}

/// The background of a bar along the edge of a window or pane.
public final class VPhoneBarView: NSVisualEffectView {
    public init() {
        super.init(frame: .zero)
        material = .headerView
        blendingMode = .withinWindow
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}

/// A view whose origin is its top left corner, for scrolled documents.
public class VPhoneFlippedView: NSView {
    override public var isFlipped: Bool {
        true
    }
}

/// AppKit sets the style again when the system's preference changes.
private final class VPhoneOverlayScrollView: NSScrollView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        scrollerStyle = .overlay
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override var scrollerStyle: NSScroller.Style {
        get { super.scrollerStyle }
        set { super.scrollerStyle = .overlay }
    }
}

public extension NSScrollView {
    /// A vertical scroller over `document`, which keeps the scroller's width
    /// and grows to the height it needs.
    ///
    /// - Parameter overlaysScroller: keeps the scroller over the document also
    ///   where the system gives scrollers room of their own.
    static func vertical(
        _ document: NSView,
        insets: NSEdgeInsets = NSEdgeInsets(),
        overlaysScroller: Bool = false,
    ) -> NSScrollView {
        let scroll = overlaysScroller ? VPhoneOverlayScrollView() : NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let flipped = VPhoneFlippedView()
        flipped.translatesAutoresizingMaskIntoConstraints = false
        flipped.embed(document, insets: insets)
        scroll.documentView = flipped
        let clip = scroll.contentView
        NSLayoutConstraint.activate([
            flipped.topAnchor.constraint(equalTo: clip.topAnchor),
            flipped.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            flipped.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
        ])
        return scroll
    }
}
