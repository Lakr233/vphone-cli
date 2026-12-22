import AppKit

// MARK: - Button

/// A push button with a closure for an action.
public final class VPhoneButton: NSButton {
    public enum Look {
        /// A bordered push button.
        case push
        /// No border: an icon or link beside other content.
        case borderless
        /// The one action a page leads with.
        case prominent
    }

    public var onPress: @MainActor () -> Void

    public init(
        _ title: String = "",
        symbol: String? = nil,
        look: Look = .push,
        help: String? = nil,
        action: @escaping @MainActor () -> Void = {},
    ) {
        onPress = action
        super.init(frame: .zero)
        self.title = title
        setButtonType(.momentaryPushIn)
        bezelStyle = .push
        toolTip = help
        target = self
        self.action = #selector(press)
        if let symbol {
            setSymbol(symbol, label: title.isEmpty ? help : title)
        }
        switch look {
        case .push: break
        case .borderless: isBordered = false
        case .prominent:
            bezelColor = .controlAccentColor
        }
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// The default button of a sheet or window: Return presses it.
    @discardableResult
    public func asDefault() -> Self {
        keyEquivalent = "\r"
        return self
    }

    /// The cancel button of a sheet: Escape presses it.
    @discardableResult
    public func asCancel() -> Self {
        keyEquivalent = "\u{1B}"
        return self
    }

    @discardableResult
    public func small() -> Self {
        controlSize = .small
        font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        return self
    }

    public func setSymbol(_ symbol: String, label: String? = nil, color: NSColor? = nil) {
        image = .symbol(symbol, label: label)
        imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        // In a button wider than its title the icon stays beside the text.
        imageHugsTitle = true
        contentTintColor = color
    }

    @objc private func press() {
        onPress()
    }
}

// MARK: - Toggles

/// A switch, as a grouped form draws a toggle.
public final class VPhoneSwitch: NSSwitch {
    public var onChange: @MainActor (Bool) -> Void

    public init(isOn: Bool = false, onChange: @escaping @MainActor (Bool) -> Void = { _ in }) {
        self.onChange = onChange
        super.init(frame: .zero)
        controlSize = .mini
        self.isOn = isOn
        target = self
        action = #selector(change)
        fixedWidth()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Setting it does not call `onChange`.
    public var isOn: Bool {
        get { state == .on }
        set {
            if isOn != newValue {
                state = newValue ? .on : .off
            }
        }
    }

    @objc private func change() {
        onChange(isOn)
    }
}

/// A checkbox, or with `pushes` a button that stays down while it is on.
public final class VPhoneCheckbox: NSButton {
    public var onChange: @MainActor (Bool) -> Void

    public init(
        _ title: String = "",
        isOn: Bool = false,
        pushes: Bool = false,
        help: String? = nil,
        onChange: @escaping @MainActor (Bool) -> Void = { _ in },
    ) {
        self.onChange = onChange
        super.init(frame: .zero)
        setButtonType(pushes ? .pushOnPushOff : .switch)
        if pushes {
            bezelStyle = .push
        }
        self.title = title
        toolTip = help
        self.isOn = isOn
        target = self
        action = #selector(change)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Setting it does not call `onChange`.
    public var isOn: Bool {
        get { state == .on }
        set {
            // Three states would let a later click stop at mixed again.
            allowsMixedState = false
            if isOn != newValue || state == .mixed {
                state = newValue ? .on : .off
            }
        }
    }

    @objc private func change() {
        // A click on a mixed box turns it on, never back to mixed.
        if state == .mixed {
            state = .on
        }
        allowsMixedState = false
        onChange(isOn)
    }

    /// Shows the box as partly on until it is clicked.
    public func showMixed() {
        allowsMixedState = true
        state = .mixed
    }
}
