import AppKit

// MARK: - Sheet

/// The frame every sheet shares: a title over a line, the content, and a line
/// over the buttons. The sheet is as tall as its content asks for. One made
/// with `keepsHeight` stays as tall as it opens: what comes later must have
/// its place already (`VPhoneFormView`), or it scrolls out of sight.
///
/// Subclasses build their content in `viewDidLoad` and hand it to `install`.
open class VPhoneSheetController: VPhoneViewController {
    private let titleLabel = VPhoneLabel("", .headline, truncation: .byTruncatingMiddle)
    private let width: CGFloat
    private let keepsHeight: Bool
    fileprivate var onDismiss: (@MainActor () -> Void)?

    public init(title: String = "", width: CGFloat, keepsHeight: Bool = false) {
        self.width = width
        self.keepsHeight = keepsHeight
        super.init()
        self.title = title
    }

    override open var title: String? {
        didSet { titleLabel.text = title ?? "" }
    }

    /// Lays the sheet out.
    ///
    /// - Parameters:
    ///   - accessory: secondary buttons or status, at the leading side of the
    ///     footer.
    ///   - actions: Cancel and confirm, at the trailing side.
    public func install(content: NSView, accessory: [NSView] = [], actions: [NSView]) {
        let insets = NSEdgeInsets(horizontal: 16, vertical: 12)
        let header = VPhoneStackView.horizontal(insets: insets, [titleLabel, VPhoneSpacer()])
        let footer = VPhoneStackView.horizontal(insets: insets, accessory + [VPhoneSpacer(minLength: 16)] + actions)
        let stack = VPhoneStackView.vertical(spacing: 0, [])
        for part in [header, VPhoneDivider(), content, VPhoneDivider(), footer] {
            stack.addFullWidth(part)
        }
        // Under the 750 with which their controls resist being cut; at required,
        // labels are stretched to the height of the buttons beside them.
        for part in [header, footer] {
            part.setHuggingPriority(.init(740), for: .vertical)
        }
        content.setContentHuggingPriority(.defaultLow, for: .vertical)
        view.embed(stack)
        view.width(width)
    }

    override open func viewWillAppear() {
        super.viewWillAppear()
        if keepsHeight {
            settleHeight()
        }
    }

    private var settledHeight: NSLayoutConstraint?

    private func settleHeight() {
        guard settledHeight == nil else { return }
        // Text that wraps has its height after the pass that gave it a width.
        for _ in 0 ..< 2 {
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
        }
        let height = view.heightAnchor.constraint(equalToConstant: view.fittingSize.height)
        // Over every wish of the content, under what holds a control together.
        height.priority = .init(900)
        height.isActive = true
        settledHeight = height
    }

    /// Closes the sheet.
    public func dismissSheet() {
        guard let window = view.window else { return }
        window.sheetParent?.endSheet(window)
    }

    /// Escape closes a sheet that has a cancel button, through that button;
    /// one without stays.
    override open func cancelOperation(_: Any?) {}
}

public extension NSWindow {
    /// Shows `controller` as a sheet over this window, or over the sheet
    /// already on it.
    func present(_ controller: VPhoneSheetController, onDismiss: @escaping @MainActor () -> Void = {}) {
        var parent = self
        while let sheet = parent.attachedSheet {
            parent = sheet
        }
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled]
        window.isReleasedWhenClosed = false
        // A window that closes leaves its sheet attached, and never reports the
        // end of it.
        let closing = VPhoneSheetParentObserver { [weak parent, weak window] in
            if let window {
                parent?.endSheet(window)
            }
        }
        closing.observe(self)
        // The sheet's views stop observing when it closes, so a model that
        // outlives it does not go on driving them.
        parent.beginSheet(window) { _ in
            closing.stop()
            window.contentViewController = nil
            onDismiss()
        }
    }
}

private final class VPhoneSheetParentObserver: NSObject {
    private let onClose: @MainActor () -> Void

    init(onClose: @escaping @MainActor () -> Void) {
        self.onClose = onClose
    }

    func observe(_ window: NSWindow) {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowWillClose),
            name: NSWindow.willCloseNotification,
            object: window,
        )
    }

    func stop() {
        NotificationCenter.default.removeObserver(self)
    }

    @MainActor @objc private func windowWillClose() {
        onClose()
    }
}

// MARK: - Alerts

public extension NSWindow {
    /// Tells the user something, with one button.
    func inform(_ title: String, _ message: String = "", ok: String, onDismiss: @escaping @MainActor () -> Void = {}) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: ok)
        alert.beginSheetModal(for: frontmostSheet) { _ in onDismiss() }
    }

    /// Asks before doing something. Cancel is the Escape key; a destructive
    /// action is not the Return key.
    func confirm(
        _ title: String,
        _ message: String = "",
        action: String,
        isDestructive: Bool = false,
        cancel: String,
        onCancel: @escaping @MainActor () -> Void = {},
        perform: @escaping @MainActor () -> Void,
    ) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let confirm = alert.addButton(withTitle: action)
        let cancelButton = alert.addButton(withTitle: cancel)
        cancelButton.keyEquivalent = "\u{1B}"
        if isDestructive {
            confirm.hasDestructiveAction = true
            confirm.keyEquivalent = ""
        }
        alert.beginSheetModal(for: frontmostSheet) { response in
            if response == .alertFirstButtonReturn {
                perform()
            } else {
                onCancel()
            }
        }
    }

    private var frontmostSheet: NSWindow {
        var window = self
        while let sheet = window.attachedSheet {
            window = sheet
        }
        return window
    }
}
