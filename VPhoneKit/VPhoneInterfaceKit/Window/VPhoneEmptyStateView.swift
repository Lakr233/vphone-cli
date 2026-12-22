import AppKit

/// What an empty list or pane says in its middle: a symbol, a title, a line of
/// text and buttons.
public final class VPhoneEmptyStateView: NSView {
    private let symbolView = VPhoneSymbolView()
    private let titleLabel: VPhoneLabel
    private let messageLabel: VPhoneLabel

    public init(_ title: String = "", symbol: String = "", message: String? = nil, actions: [NSView] = []) {
        titleLabel = VPhoneLabel.wrapping("", .system(15, weight: .semibold, color: .secondaryLabelColor))
        messageLabel = VPhoneLabel.wrapping("", .system(15, color: .secondaryLabelColor))
        super.init(frame: .zero)
        let stack = VPhoneStackView.vertical(spacing: 5, alignment: .centerX, [symbolView, titleLabel, messageLabel])
        for label in [titleLabel, messageLabel] {
            label.alignment = .center
            label.isSelectable = false
            // Wrapped text has no width of its own: without this it may get
            // one word a line. A narrower pane still wins.
            let width = label.widthAnchor.constraint(equalToConstant: 360)
            width.priority = .init(260)
            width.isActive = true
            label.maxWidth(360)
        }
        stack.setCustomSpacing(22, after: symbolView)
        if !actions.isEmpty {
            stack.setCustomSpacing(16, after: messageLabel)
            stack.addArrangedSubview(VPhoneStackView.horizontal(actions))
        }
        embedCentered(stack, margin: 20)
        set(title, symbol: symbol, message: message)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    public func set(_ title: String, symbol: String, message: String? = nil) {
        symbolView.set(symbol, size: 36, weight: .medium, color: .tertiaryLabelColor)
        titleLabel.text = title
        messageLabel.text = message ?? ""
        messageLabel.isHidden = (message ?? "").isEmpty
    }
}

/// A spinner in the middle of an area that is loading, with a line of text
/// under it.
public final class VPhoneLoadingView: NSView {
    public init(_ message: String? = nil, size: NSControl.ControlSize = .regular) {
        super.init(frame: .zero)
        var views: [NSView] = [NSProgressIndicator.spinner(size)]
        if let message {
            views.append(VPhoneLabel(message, .mono(color: .secondaryLabelColor)))
        }
        embedCentered(VPhoneStackView.vertical(spacing: 8, alignment: .centerX, views), margin: 12)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}
