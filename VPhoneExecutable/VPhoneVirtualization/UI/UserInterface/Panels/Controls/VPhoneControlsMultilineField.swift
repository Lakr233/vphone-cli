import AppKit
import VPhoneInterfaceKit

/// Text in a room of three lines, where a longer one scrolls. Option-Return
/// starts a new line; Return and Tab leave the field. The text begins at the
/// left, also beside values set to the right: a text view set to the right does
/// not keep its insertion point in view.
final class VPhoneControlsMultilineField: NSView, NSTextViewDelegate {
    private static let lines: CGFloat = 3
    /// Room for the insertion point beside the text, outside the field, so that
    /// the text itself stands in line with the labels.
    private static let margin: CGFloat = 2

    private let content: VPhoneTextView
    private let placeholder: VPhoneLabel
    private let onChange: @MainActor (String) -> Void
    /// Of its own, because what was typed is gone when the text is set.
    private let undo = UndoManager()

    init(
        label: String,
        placeholder: String = "",
        font: NSFont,
        onChange: @escaping @MainActor (String) -> Void,
    ) {
        self.onChange = onChange
        self.placeholder = VPhoneLabel(placeholder, VPhoneTextStyle(font: font, color: .placeholderTextColor))
        content = VPhoneTextView(editable: true, font: font, inset: .zero, drawsBackground: false)
        super.init(frame: .zero)
        // Under the text, so that a click on it lands in the text.
        self.placeholder.setAccessibilityElement(false)
        self.placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(self.placeholder)
        embed(content, insets: NSEdgeInsets(top: 0, left: -Self.margin, bottom: 0, right: -Self.margin))
        // One with room of its own would wrap the text anew when it appears.
        content.scrollView.scrollerStyle = .overlay

        let textView = content.textView
        textView.textContainer?.lineFragmentPadding = Self.margin
        textView.textColor = .controlTextColor
        textView.usesFindBar = false
        textView.setAccessibilityLabel(label)
        textView.setAccessibilityPlaceholderValue(placeholder)
        textView.delegate = self
        NSLayoutConstraint.activate([
            self.placeholder.topAnchor.constraint(equalTo: topAnchor),
            self.placeholder.leadingAnchor.constraint(equalTo: leadingAnchor),
            self.placeholder.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        height(NSLayoutManager().defaultLineHeight(for: font) * Self.lines)
        minWidth(60)
        flexibleWidth()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Setting it does not call `onChange`, and keeps the insertion point
    /// where the text is already the same.
    var text: String {
        get { content.text }
        set {
            guard content.text != newValue else { return }
            undo.removeAllActions()
            content.text = newValue
            placeholder.isHidden = !newValue.isEmpty
        }
    }

    var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            content.textView.isEditable = isEnabled
            content.textView.textColor = isEnabled ? .controlTextColor : .disabledControlTextColor
        }
    }

    // MARK: - Text View

    func textDidChange(_: Notification) {
        placeholder.isHidden = !content.text.isEmpty
        onChange(content.text)
    }

    func undoManager(for _: NSTextView) -> UndoManager? {
        undo
    }

    /// The keys do what they do in the fields around it.
    func textView(_: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(insertNewline): window?.makeFirstResponder(nil)
        case #selector(insertTab): window?.selectNextKeyView(nil)
        case #selector(insertBacktab): window?.selectPreviousKeyView(nil)
        case #selector(cancelOperation): nextResponder?.tryToPerform(command, with: nil)
        default: return false
        }
        return true
    }
}
