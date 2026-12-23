import AppKit

/// What an empty list or pane says in its middle: a symbol, a title, a line of
/// text and buttons. A text that does not fit, such as the end of a log, scrolls
/// between the title and the buttons.
public final class VPhoneEmptyStateView: NSView {
    private let symbolView = VPhoneSymbolView()
    private let titleLabel: VPhoneLabel
    private let messageLabel: VPhoneLabel
    private let messageScroll: NSScrollView
    private var opensAtEnd = false

    public init(_ title: String = "", symbol: String = "", message: String? = nil, actions: [NSView] = []) {
        titleLabel = VPhoneLabel.wrapping("", .system(15, weight: .semibold, color: .secondaryLabelColor))
        messageLabel = VPhoneLabel.wrapping("", .system(15, color: .secondaryLabelColor))
        messageScroll = NSScrollView.vertical(messageLabel)
        messageScroll.verticalScrollElasticity = .none
        super.init(frame: .zero)
        let stack = VPhoneStackView.vertical(spacing: 5, alignment: .centerX, [symbolView, titleLabel, messageScroll])
        for label in [titleLabel, messageLabel] {
            label.alignment = .center
            label.isSelectable = false
        }
        for view in [titleLabel, messageScroll] {
            // Wrapped text has no width of its own: without this it may get
            // one word a line. A narrower pane still wins.
            let width = view.widthAnchor.constraint(equalToConstant: 360)
            width.priority = .init(260)
            width.isActive = true
            view.maxWidth(360)
        }
        // As tall as the text. The pane keeps its height, and so does the
        // window, which would give in to more than this.
        let height = messageScroll.heightAnchor.constraint(equalTo: messageLabel.heightAnchor)
        height.priority = .init(490)
        height.isActive = true
        stack.setCustomSpacing(22, after: symbolView)
        if !actions.isEmpty {
            stack.setCustomSpacing(16, after: messageScroll)
            stack.addArrangedSubview(VPhoneStackView.horizontal(actions))
        }
        embedCentered(stack, margin: 20)
        // How much of the text fits is known once both have their size.
        for view in [messageScroll.contentView, messageScroll.documentView!] {
            view.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(keepEnd), name: NSView.frameDidChangeNotification, object: view)
        }
        set(title, symbol: symbol, message: message)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// - Parameter opensAtEnd: shows the end of a message that does not fit
    ///   first, not its beginning.
    public func set(_ title: String, symbol: String, message: String? = nil, opensAtEnd: Bool = false) {
        let isNew = messageLabel.text != message ?? "" || self.opensAtEnd != opensAtEnd
        self.opensAtEnd = opensAtEnd
        symbolView.set(symbol, size: 36, weight: .medium, color: .tertiaryLabelColor)
        titleLabel.text = title
        messageLabel.text = message ?? ""
        messageScroll.isHidden = (message ?? "").isEmpty
        if isNew {
            // Not where the last one was left.
            scroll(to: 0)
            keepEnd()
        }
    }

    @objc private func keepEnd() {
        if opensAtEnd, let text = messageScroll.documentView {
            scroll(to: max(text.frame.height - messageScroll.contentView.bounds.height, 0))
        }
    }

    private func scroll(to y: CGFloat) {
        messageScroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        messageScroll.reflectScrolledClipView(messageScroll.contentView)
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
