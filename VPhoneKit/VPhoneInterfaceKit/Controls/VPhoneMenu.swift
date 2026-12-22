import AppKit

// MARK: - Items

/// A menu item with a closure for an action.
@MainActor
public final class VPhoneMenuItem: NSMenuItem {
    private let onSelect: @MainActor () -> Void

    public init(
        _ title: String,
        symbol: String? = nil,
        key: String = "",
        modifiers: NSEvent.ModifierFlags = .command,
        isEnabled: Bool = true,
        isOn: Bool = false,
        isDestructive: Bool = false,
        action: @escaping @MainActor () -> Void,
    ) {
        onSelect = action
        super.init(title: title, action: #selector(select), keyEquivalent: key)
        if !key.isEmpty {
            keyEquivalentModifierMask = modifiers
        }
        target = self
        self.isEnabled = isEnabled
        state = isOn ? .on : .off
        if let symbol {
            image = .symbol(symbol)
        }
        if isDestructive {
            attributedTitle = NSAttributedString(string: title, attributes: [
                .foregroundColor: NSColor.systemRed,
                .font: NSFont.menuFont(ofSize: 0),
            ])
        }
    }

    /// AppKit makes a copy with this one, for a toolbar's overflow menu. The
    /// copy's target is the item it was copied from.
    override public init(title: String, action: Selector?, keyEquivalent: String) {
        onSelect = {}
        super.init(title: title, action: action, keyEquivalent: keyEquivalent)
    }

    @available(*, unavailable)
    required init(coder _: NSCoder) {
        fatalError()
    }

    @MainActor @objc private func select() {
        onSelect()
    }
}

@MainActor
public extension NSMenuItem {
    /// A submenu; with no items it is disabled.
    static func submenu(_ title: String, isEnabled: Bool = true, _ items: [NSMenuItem]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = NSMenu(items: items)
        item.isEnabled = isEnabled && !items.isEmpty
        return item
    }

    /// Text that cannot be chosen.
    static func text(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }
}

@MainActor
public extension NSMenu {
    /// A menu of exactly these items, each enabled as it says it is.
    convenience init(title: String = "", items: [NSMenuItem]) {
        self.init(title: title)
        autoenablesItems = false
        setItems(items)
    }

    /// Replaces the items, without a separator at either end or two in a row.
    func setItems(_ items: [NSMenuItem]) {
        removeAllItems()
        for item in items {
            if item.isSeparatorItem, numberOfItems == 0 || self.items.last?.isSeparatorItem == true {
                continue
            }
            addItem(item)
        }
        if let last = self.items.last, last.isSeparatorItem {
            removeItem(last)
        }
    }
}

// MARK: - Dynamic Menu

/// A menu whose items are made each time it opens, or its key equivalents
/// are looked up.
public final class VPhoneDynamicMenu: NSMenu, NSMenuDelegate {
    private let provider: @MainActor () -> [NSMenuItem]

    public init(title: String = "", _ provider: @escaping @MainActor () -> [NSMenuItem]) {
        self.provider = provider
        super.init(title: title)
        autoenablesItems = false
        delegate = self
    }

    override public func copy(with _: NSZone? = nil) -> Any {
        VPhoneDynamicMenu(title: title, provider)
    }

    @available(*, unavailable)
    required init(coder _: NSCoder) {
        fatalError()
    }

    public func menuNeedsUpdate(_: NSMenu) {
        setItems(provider())
    }
}

// MARK: - Menu Button

/// A button that opens a menu, whose items are made as it opens.
public final class VPhoneMenuButton: NSPopUpButton {
    private let provider: @MainActor () -> [NSMenuItem]

    public init(_ title: String, help: String? = nil, _ provider: @escaping @MainActor () -> [NSMenuItem]) {
        self.provider = provider
        super.init(frame: .zero, pullsDown: true)
        autoenablesItems = false
        toolTip = help
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        // A pull-down's first item is its title.
        menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override public func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        while menu.numberOfItems > 1 {
            menu.removeItem(at: 1)
        }
        for item in provider() {
            menu.addItem(item)
        }
        super.willOpenMenu(menu, with: event)
    }
}
