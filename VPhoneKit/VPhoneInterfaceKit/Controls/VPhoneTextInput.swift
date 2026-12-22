import AppKit

// MARK: - Text Field

/// An editable line of text that reports every keystroke.
public final class VPhoneTextField: NSTextField, NSTextFieldDelegate {
    public enum Look {
        /// The bordered field of a dialog.
        case bordered
        /// No border, text at the trailing edge, as a grouped form's row.
        case formRow
    }

    public var onChange: @MainActor (String) -> Void
    /// Return, while the field is being edited.
    public var onSubmit: (@MainActor () -> Void)?
    public var onFocusChange: (@MainActor (Bool) -> Void)?

    public init(
        _ text: String = "",
        placeholder: String = "",
        look: Look = .bordered,
        font: NSFont = .systemFont(ofSize: NSFont.systemFontSize),
        onChange: @escaping @MainActor (String) -> Void = { _ in },
    ) {
        self.onChange = onChange
        super.init(frame: .zero)
        stringValue = text
        placeholderString = placeholder
        self.font = font
        isEditable = true
        isSelectable = true
        cell?.isScrollable = true
        cell?.wraps = false
        cell?.usesSingleLineMode = true
        lineBreakMode = .byTruncatingTail
        delegate = self
        switch look {
        case .bordered:
            isBezeled = true
            bezelStyle = .roundedBezel
        case .formRow:
            isBordered = false
            drawsBackground = false
            alignment = .right
            focusRingType = .none
        }
        flexibleWidth()
        minWidth(60)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Setting it does not call `onChange`, and keeps the insertion point
    /// where the text is already the same.
    public var text: String {
        get { stringValue }
        set {
            if stringValue != newValue {
                stringValue = newValue
            }
        }
    }

    public func controlTextDidChange(_: Notification) {
        onChange(stringValue)
    }

    public func controlTextDidEndEditing(_: Notification) {
        onFocusChange?(false)
    }

    override public func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became {
            onFocusChange?(true)
        }
        return became
    }

    public func control(_: NSControl, textView _: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)), let onSubmit else { return false }
        onSubmit()
        return true
    }
}

// MARK: - Text View

/// A scrolled plain-text view, editable or for reading.
public final class VPhoneTextView: NSView, NSTextViewDelegate {
    public let scrollView: NSScrollView
    public let textView: NSTextView
    public var onChange: @MainActor (String) -> Void

    public init(
        editable: Bool,
        font: NSFont = .monospacedSystemFont(ofSize: 11, weight: .regular),
        inset: NSSize = NSSize(width: 8, height: 8),
        drawsBackground: Bool = true,
        onChange: @escaping @MainActor (String) -> Void = { _ in },
    ) {
        self.onChange = onChange
        scrollView = NSTextView.scrollableTextView()
        textView = scrollView.documentView as? NSTextView ?? NSTextView()
        super.init(frame: .zero)
        textView.isEditable = editable
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = editable
        textView.font = font
        textView.textColor = .textColor
        textView.textContainerInset = inset
        textView.drawsBackground = drawsBackground
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.delegate = self
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = drawsBackground
        scrollView.autohidesScrollers = true
        embed(scrollView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Setting it does not call `onChange`; the same text leaves the
    /// selection and the scroll position alone.
    public var text: String {
        get { textView.string }
        set {
            if textView.string != newValue {
                textView.string = newValue
            }
        }
    }

    public func textDidChange(_: Notification) {
        onChange(textView.string)
    }
}

// MARK: - Search Field

/// A search field that reports every keystroke and its clear button.
public final class VPhoneSearchField: NSSearchField, NSSearchFieldDelegate {
    public var onChange: @MainActor (String) -> Void

    public init(placeholder: String, onChange: @escaping @MainActor (String) -> Void) {
        self.onChange = onChange
        super.init(frame: .zero)
        placeholderString = placeholder
        sendsSearchStringImmediately = true
        delegate = self
        // The clear button sends the action, not a text change.
        target = self
        action = #selector(search)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    public var text: String {
        get { stringValue }
        set {
            if stringValue != newValue {
                stringValue = newValue
            }
        }
    }

    public func controlTextDidChange(_: Notification) {
        onChange(stringValue)
    }

    @objc private func search() {
        onChange(stringValue)
    }
}
