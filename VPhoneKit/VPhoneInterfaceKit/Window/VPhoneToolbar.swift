import AppKit

// MARK: - Toolbar

/// A window toolbar made of a fixed list of items, each kept by whoever made
/// it to enable, hide or relabel later.
@MainActor
public final class VPhoneToolbar: NSObject, NSToolbarDelegate {
    public let toolbar: NSToolbar
    private let items: [VPhoneToolbarItem]

    public init(identifier: String, _ items: [VPhoneToolbarItem]) {
        self.items = items
        toolbar = NSToolbar(identifier: identifier)
        super.init()
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.allowsDisplayModeCustomization = false
    }

    /// Puts the toolbar in `window`, which does not keep it.
    public func install(in window: NSWindow) {
        window.toolbar = toolbar
    }

    public func toolbarDefaultItemIdentifiers(_: NSToolbar) -> [NSToolbarItem.Identifier] {
        items.map(\.item.itemIdentifier)
    }

    public func toolbarAllowedItemIdentifiers(_: NSToolbar) -> [NSToolbarItem.Identifier] {
        items.map(\.item.itemIdentifier)
    }

    public func toolbar(
        _: NSToolbar,
        itemForItemIdentifier identifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar _: Bool,
    ) -> NSToolbarItem? {
        items.first { $0.item.itemIdentifier == identifier }?.item
    }
}

// MARK: - Item

/// One toolbar item. `isNavigational` puts it at the leading edge, before
/// the title.
@MainActor
public final class VPhoneToolbarItem: NSObject {
    public let item: NSToolbarItem
    private var onPress: (@MainActor () -> Void)?
    private var menu: VPhoneDynamicMenu?
    private var toggle: VPhoneCheckbox?

    private init(_ item: NSToolbarItem) {
        self.item = item
        super.init()
        item.autovalidates = false
    }

    /// A button with a symbol.
    public static func button(
        _ id: String,
        _ title: String,
        symbol: String,
        help: String? = nil,
        isNavigational: Bool = false,
        action: @escaping @MainActor () -> Void,
    ) -> VPhoneToolbarItem {
        let made = VPhoneToolbarItem(NSToolbarItem(itemIdentifier: .init(id)))
        made.item.isBordered = true
        made.item.isNavigational = isNavigational
        made.onPress = action
        made.item.target = made
        made.item.action = #selector(press)
        made.setLabel(title, symbol: symbol, help: help)
        return made
    }

    /// A button that stays down while it is on.
    public static func toggle(
        _ id: String,
        _ title: String,
        symbol: String,
        help: String? = nil,
        onChange: @escaping @MainActor (Bool) -> Void,
    ) -> VPhoneToolbarItem {
        let control = VPhoneCheckbox("", pushes: true, onChange: onChange)
        control.bezelStyle = .toolbar
        control.image = .symbol(symbol, label: title)
        control.imagePosition = .imageOnly
        let made = view(id, title, control, help: help)
        made.toggle = control
        return made
    }

    /// A button that opens a menu, whose items are made as it opens.
    public static func menu(
        _ id: String,
        _ title: String,
        symbol: String,
        help: String? = nil,
        showsIndicator: Bool = true,
        _ provider: @escaping @MainActor () -> [NSMenuItem],
    ) -> VPhoneToolbarItem {
        let item = NSMenuToolbarItem(itemIdentifier: .init(id))
        let made = VPhoneToolbarItem(item)
        let menu = VPhoneDynamicMenu(provider)
        made.menu = menu
        item.menu = menu
        item.showsIndicator = showsIndicator
        item.isBordered = true
        made.setLabel(title, symbol: symbol, help: help)
        return made
    }

    /// Any control: a pop-up, segments, a text field.
    public static func view(
        _ id: String,
        _ title: String,
        _ view: NSView,
        help: String? = nil,
        isNavigational: Bool = false,
    ) -> VPhoneToolbarItem {
        let made = VPhoneToolbarItem(NSToolbarItem(itemIdentifier: .init(id)))
        made.item.view = view
        made.item.label = title
        made.item.isNavigational = isNavigational
        made.item.toolTip = help
        view.setAccessibilityLabel(title)
        return made
    }

    /// A text field in the frame the toolbar gives its other items.
    public static func field(
        _ id: String,
        _ title: String,
        _ field: VPhoneTextField,
        width: CGFloat,
        help: String? = nil,
    ) -> VPhoneToolbarItem {
        let made = view(id, title, field.width(width), help: help)
        // Before macOS 26 a toolbar draws no frame around a view.
        if #available(macOS 26, *) {
            field.isBezeled = false
            field.drawsBackground = false
            field.focusRingType = .none
            made.item.isBordered = true
        }
        return made
    }

    /// The window's search field, at the trailing edge.
    public static func search(_ field: VPhoneSearchField, width: CGFloat = 200) -> VPhoneToolbarItem {
        let item = NSSearchToolbarItem(itemIdentifier: .init("search"))
        item.searchField = field
        item.preferredWidthForSearchField = width
        return VPhoneToolbarItem(item)
    }

    /// Room between two groups of items.
    public static func space() -> VPhoneToolbarItem {
        VPhoneToolbarItem(NSToolbarItem(itemIdentifier: .space))
    }

    /// Room that pushes what follows to the trailing edge.
    public static func flexibleSpace() -> VPhoneToolbarItem {
        VPhoneToolbarItem(NSToolbarItem(itemIdentifier: .flexibleSpace))
    }

    // MARK: - State

    public var isEnabled: Bool {
        get { item.isEnabled }
        set {
            item.isEnabled = newValue
            (item.view as? NSControl)?.isEnabled = newValue
        }
    }

    public var isHidden: Bool {
        get { item.isHidden }
        set {
            if item.isHidden != newValue {
                item.isHidden = newValue
            }
        }
    }

    /// Whether a toggle is down. Setting it does not call back.
    public var isOn: Bool {
        get { toggle?.isOn ?? false }
        set { toggle?.isOn = newValue }
    }

    public func setLabel(_ title: String, symbol: String, color: NSColor? = nil, help: String? = nil) {
        item.label = title
        item.paletteLabel = title
        item.image = .symbol(symbol, color: color, label: title)
        item.toolTip = help
    }

    @objc private func press() {
        onPress?()
    }
}
