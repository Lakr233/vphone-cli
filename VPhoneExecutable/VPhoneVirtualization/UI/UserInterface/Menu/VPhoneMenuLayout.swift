import AppKit
import VPhoneCoreKit

// MARK: - Guest

/// What decides which rows a guest's menus have. It is settled before the VM
/// starts, so a row this guest can never use is not made; one it cannot use at
/// the moment is made and disabled.
struct VPhoneMenuGuest {
    let family: VPhoneGuestDevice.Family
    /// An iPhone that folds, the only guest with an external display and a
    /// fold posture.
    var isFoldable = false
    /// Whether there is a device to draw around this guest's screen.
    var hasDeviceFrame = false

    /// iPhone and iPad: cameras, a software keyboard to toggle, and a screen
    /// that turns with the device.
    var isHandheld: Bool {
        family == .iPhone || family == .iPad
    }

    /// False for visionOS, whose agent offers only
    /// `GuestRuntimePlatform.visionOSCapabilities`: no display, location, logs,
    /// motion, clipboard, Keychain or power control. MenuTests compares this
    /// with that list.
    var hasFullAgent: Bool {
        family != .vision
    }
}

// MARK: - Groups

/// The menus are written as groups of rows. A row the guest lacks is nil, and a
/// group left without rows leaves no separator behind.
extension VPhoneMenuController {
    func makeMenu(_ title: String, _ groups: [[NSMenuItem?]]) -> NSMenu {
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        menu.items = grouped(groups)
        return menu
    }

    func grouped(_ groups: [[NSMenuItem?]]) -> [NSMenuItem] {
        groups.map { $0.compactMap(\.self) }.filter { !$0.isEmpty }.reduce(into: []) { items, group in
            items += items.isEmpty ? group : [.separator()] + group
        }
    }

    /// A row that opens a menu of `groups`.
    func makeSubmenu(_ title: String, symbol: String? = nil, _ groups: [[NSMenuItem?]]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = symbol.flatMap(menuSymbol)
        item.submenu = makeMenu(title, groups)
        return item
    }

    /// The same, but a menu that would hold one row only is that row.
    func makeSubmenuOrRow(_ title: String, symbol: String? = nil, _ groups: [[NSMenuItem?]]) -> NSMenuItem? {
        let rows = groups.joined().compactMap(\.self)
        return rows.count > 1 ? makeSubmenu(title, symbol: symbol, groups) : rows.first
    }
}
