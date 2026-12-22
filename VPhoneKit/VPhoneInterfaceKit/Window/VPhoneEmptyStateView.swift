import AppKit

/// A large symbol, a title and a sentence in the middle of an empty area,
/// with buttons for what to do about it.
public final class VPhoneEmptyStateView: NSView {
    private let symbolView = VPhoneSymbolView()
    private let titleLabel: VPhoneLabel
    private let messageLabel: VPhoneLabel

    public init(_ title: String = "", symbol: String = "", message: String? = nil, actions: [NSView] = []) {
        titleLabel = VPhoneLabel.wrapping("", .system(17, weight: .bold))
        messageLabel = VPhoneLabel.wrapping("", .secondary)
        super.init(frame: .zero)
        titleLabel.alignment = .center
        titleLabel.isSelectable = false
        messageLabel.alignment = .center
        let stack = VPhoneStackView.vertical(spacing: 8, alignment: .centerX, [symbolView, titleLabel, messageLabel])
        stack.setCustomSpacing(12, after: symbolView)
        if !actions.isEmpty {
            stack.setCustomSpacing(16, after: messageLabel)
            stack.addArrangedSubview(VPhoneStackView.horizontal(actions))
        }
        stack.maxWidth(420)
        embedCentered(stack, margin: 20)
        set(title, symbol: symbol, message: message)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    public func set(_ title: String, symbol: String, message: String? = nil) {
        symbolView.set(symbol, size: 36, weight: .medium, color: .secondaryLabelColor)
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
