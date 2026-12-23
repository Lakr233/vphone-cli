import AppKit
import VPhoneInterfaceKit

/// An editable field that wraps its text and is as tall as it, within a range
/// of lines. Option-Return starts a new line; Return and Tab leave the field.
final class VPhoneControlsMultilineField: NSTextField {
    var onChange: @MainActor (String) -> Void
    private let lines: ClosedRange<Int>
    private var measuredWidth: CGFloat = 0

    init(
        lines: ClosedRange<Int>,
        label: String,
        placeholder: String = "",
        font: NSFont,
        alignment: NSTextAlignment = .natural,
        onChange: @escaping @MainActor (String) -> Void,
    ) {
        self.lines = lines
        self.onChange = onChange
        super.init(frame: .zero)
        self.font = font
        self.alignment = alignment
        placeholderString = placeholder
        isEditable = true
        isSelectable = true
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        cell?.wraps = true
        cell?.isScrollable = false
        cell?.usesSingleLineMode = false
        lineBreakMode = .byWordWrapping
        setAccessibilityLabel(label)
        flexibleWidth()
        minWidth(60)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setContentHuggingPriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Setting it does not call `onChange`, and keeps the insertion point
    /// where the text is already the same.
    var text: String {
        get { stringValue }
        set {
            if stringValue != newValue {
                stringValue = newValue
                invalidateIntrinsicContentSize()
            }
        }
    }

    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        onChange(stringValue)
        invalidateIntrinsicContentSize()
    }

    // MARK: - Height

    override var intrinsicContentSize: NSSize {
        guard let font else { return super.intrinsicContentSize }
        let line = Self.lineHeight(font)
        // Where the field stops growing, only the start of a long text counts.
        let text = lines.upperBound == .max ? stringValue : String(stringValue.prefix(2000))
        let height = Self.textHeight(text, font: font, width: bounds.width - 4)
        return NSSize(
            width: NSView.noIntrinsicMetric,
            height: min(max(height, line * CGFloat(lines.lowerBound)), line * CGFloat(lines.upperBound)),
        )
    }

    override func layout() {
        if measuredWidth != bounds.width {
            measuredWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
        super.layout()
    }

    static func lineHeight(_ font: NSFont) -> CGFloat {
        NSLayoutManager().defaultLineHeight(for: font)
    }

    /// The height of `text` wrapped to `width`.
    static func textHeight(_ text: String, font: NSFont, width: CGFloat) -> CGFloat {
        func measure(_ text: String) -> CGFloat {
            NSAttributedString(string: text, attributes: [.font: font]).boundingRect(
                with: NSSize(width: max(width, 60), height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin],
            ).height
        }
        // Measured text has taller lines than a field sets, so it only counts
        // them. A break at the end opens a line that is not measured by itself.
        let lines = (measure(text + " ") / measure(" ")).rounded()
        return lines * lineHeight(font)
    }
}
