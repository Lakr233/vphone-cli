import AppKit

// MARK: - Text Style

/// A font and a color for a label.
public struct VPhoneTextStyle {
    public var font: NSFont
    public var color: NSColor

    public init(font: NSFont, color: NSColor = .labelColor) {
        self.font = font
        self.color = color
    }

    public static var body: Self {
        Self(font: .systemFont(ofSize: NSFont.systemFontSize))
    }

    public static var secondary: Self {
        body.colored(.secondaryLabelColor)
    }

    public static var headline: Self {
        Self(font: .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold))
    }

    public static var caption: Self {
        Self(font: .preferredFont(forTextStyle: .caption1), color: .secondaryLabelColor)
    }

    public static func system(_ size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> Self {
        Self(font: .systemFont(ofSize: size, weight: weight), color: color)
    }

    public static func mono(_ size: CGFloat = 11, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> Self {
        Self(font: .monospacedSystemFont(ofSize: size, weight: weight), color: color)
    }

    /// The system font with digits of one width.
    public static func digits(_ size: CGFloat = NSFont.systemFontSize, color: NSColor = .labelColor) -> Self {
        Self(font: .monospacedDigitSystemFont(ofSize: size, weight: .regular), color: color)
    }

    public func colored(_ color: NSColor) -> Self {
        Self(font: font, color: color)
    }
}

// MARK: - Label

/// Static text on one line, or wrapped over as many as it needs.
public final class VPhoneLabel: NSTextField, NSTextFieldDelegate {
    private let wraps: Bool

    /// One line, truncated when there is no room for it.
    public convenience init(
        _ text: String = "",
        _ style: VPhoneTextStyle = .body,
        truncation: NSLineBreakMode = .byTruncatingTail,
        selectable: Bool = false,
    ) {
        self.init(text, style, wraps: false, selectable: selectable)
        lineBreakMode = truncation
        cell?.usesSingleLineMode = true
        // Pointing at a truncated line shows all of it.
        allowsExpansionToolTips = true
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    /// Text that wraps to the width it is given, up to `maxLines` (0 is no
    /// limit).
    public static func wrapping(
        _ text: String = "",
        _ style: VPhoneTextStyle = .body,
        maxLines: Int = 0,
        selectable: Bool = false,
    ) -> VPhoneLabel {
        let label = VPhoneLabel(text, style, wraps: true, selectable: selectable)
        label.maximumNumberOfLines = maxLines
        label.lineBreakMode = .byWordWrapping
        label.cell?.truncatesLastVisibleLine = maxLines > 0
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return label
    }

    private init(_ text: String, _ style: VPhoneTextStyle, wraps: Bool, selectable: Bool) {
        self.wraps = wraps
        super.init(frame: .zero)
        isEditable = false
        isBordered = false
        drawsBackground = false
        isSelectable = selectable
        font = style.font
        textColor = style.color
        stringValue = text
        cell?.wraps = wraps
        cell?.isScrollable = false
        if selectable {
            delegate = self
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Return still presses the window's default button after a click into
    /// text that can be selected.
    public func control(_: NSControl, textView _: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)),
              let button = window?.defaultButtonCell?.controlView as? NSButton, button.isEnabled
        else { return false }
        button.performClick(nil)
        return true
    }

    /// The text; setting the same text again costs nothing.
    public var text: String {
        get { stringValue }
        set {
            if stringValue != newValue {
                stringValue = newValue
            }
        }
    }

    public var style: VPhoneTextStyle {
        get { VPhoneTextStyle(font: font ?? .systemFont(ofSize: NSFont.systemFontSize), color: textColor ?? .labelColor) }
        set {
            font = newValue.font
            textColor = newValue.color
        }
    }

    /// A label measures itself for the width it was last laid out at, so
    /// wrapped text gets its height in the same pass.
    override public func layout() {
        // The text gets the alignment rect, a little narrower than the frame.
        let width = alignmentRect(forFrame: frame).width
        if wraps, abs(preferredMaxLayoutWidth - width) > 0.5, width > 0 {
            preferredMaxLayoutWidth = width
        }
        super.layout()
    }
}

// MARK: - Symbols

public extension NSImage {
    /// An SF Symbol; an unknown name gives an empty image in place of a crash.
    static func symbol(
        _ name: String,
        size: CGFloat? = nil,
        weight: NSFont.Weight = .regular,
        color: NSColor? = nil,
        label: String? = nil,
    ) -> NSImage {
        guard var image = NSImage(systemSymbolName: name, accessibilityDescription: label) else { return NSImage() }
        if let size {
            image = image.withSymbolConfiguration(.init(pointSize: size, weight: weight)) ?? image
        }
        if let color {
            // A palette of one color also fills the mark cut out of a symbol,
            // such as the one in a warning triangle.
            let symbol = image
            image = NSImage(size: symbol.size, flipped: false) { rect in
                symbol.draw(in: rect)
                color.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            image.accessibilityDescription = label
        }
        return image
    }
}

public final class VPhoneSymbolView: NSImageView {
    public init(_ name: String = "", size: CGFloat? = nil, weight: NSFont.Weight = .regular, color: NSColor? = nil) {
        super.init(frame: .zero)
        imageScaling = .scaleNone
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        // An image view takes dropped images, and with that every file dropped on
        // an icon, before the view under it.
        unregisterDraggedTypes()
        set(name, size: size, weight: weight, color: color)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    public func set(_ name: String, size: CGFloat? = nil, weight: NSFont.Weight = .regular, color: NSColor? = nil) {
        image = name.isEmpty ? nil : .symbol(name, size: size, weight: weight)
        contentTintColor = color
    }
}

// MARK: - Dot

/// A small filled circle in a status color; nil keeps its room but draws
/// nothing.
public final class VPhoneDotView: NSView {
    public var color: NSColor? {
        didSet { needsDisplay = true }
    }

    private let diameter: CGFloat

    public init(diameter: CGFloat = 6, color: NSColor? = nil) {
        self.diameter = diameter
        self.color = color
        super.init(frame: .zero)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override public var intrinsicContentSize: NSSize {
        NSSize(width: diameter, height: diameter)
    }

    override public func draw(_: NSRect) {
        guard let color else { return }
        color.setFill()
        NSBezierPath(ovalIn: NSRect(
            x: (bounds.width - diameter) / 2,
            y: (bounds.height - diameter) / 2,
            width: diameter,
            height: diameter,
        )).fill()
    }
}

// MARK: - Icon Label

/// A symbol, dot or spinner followed by text.
public final class VPhoneIconLabel: NSView {
    public let icon: NSView
    public let label: VPhoneLabel

    public init(icon: NSView, label: VPhoneLabel, spacing: CGFloat = 9) {
        self.icon = icon
        self.label = label
        super.init(frame: .zero)
        embed(VPhoneStackView.horizontal(spacing: spacing, [icon, label]))
    }

    public convenience init(symbol: String, color: NSColor? = nil, text: String = "", _ style: VPhoneTextStyle = .body) {
        self.init(icon: VPhoneSymbolView(symbol, size: style.font.pointSize, color: color), label: VPhoneLabel(text, style))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}

// MARK: - Progress

public extension NSProgressIndicator {
    /// A turning spinner that hides itself while it is stopped.
    static func spinner(_ size: NSControl.ControlSize = .regular) -> NSProgressIndicator {
        let indicator = NSProgressIndicator()
        indicator.style = .spinning
        indicator.controlSize = size
        indicator.isDisplayedWhenStopped = false
        indicator.startAnimation(nil)
        return indicator
    }

    /// A bar filled from 0 to 1.
    static func bar(_ size: NSControl.ControlSize = .regular) -> NSProgressIndicator {
        let indicator = NSProgressIndicator()
        indicator.style = .bar
        indicator.controlSize = size
        indicator.isIndeterminate = false
        indicator.minValue = 0
        indicator.maxValue = 1
        return indicator
    }
}
