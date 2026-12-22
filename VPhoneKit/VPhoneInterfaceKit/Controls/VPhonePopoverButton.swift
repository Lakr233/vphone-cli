import AppKit

/// A borderless symbol that shows a view in a popover, and hides it again.
public final class VPhonePopoverButton: NSButton {
    private let edge: NSRectEdge
    private let makeContent: @MainActor () -> NSView
    private var popover: NSPopover?

    /// - Parameter edge: where the popover opens; the system moves it when
    ///   there is no room there.
    public init(
        _ symbol: String,
        help: String,
        color: NSColor = .secondaryLabelColor,
        edge: NSRectEdge = .minY,
        content: @escaping @MainActor () -> NSView,
    ) {
        self.edge = edge
        makeContent = content
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryChange)
        image = .symbol(symbol, label: help)
        imagePosition = .imageOnly
        contentTintColor = color
        toolTip = help
        setAccessibilityLabel(help)
        target = self
        action = #selector(togglePopover)
        fixedWidth()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    @objc private func togglePopover() {
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        let controller = NSViewController()
        controller.view = makeContent()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        popover.show(relativeTo: bounds, of: self, preferredEdge: edge)
        self.popover = popover
    }
}
