import AppKit
import VPhoneInterfaceKit

/// The main menu: the menus every Mac app has, with Launchpad's commands in
/// them, and Machine for the selected machines.
enum VPhoneLaunchpadMainMenu {
    static func install(model: VPhoneLaunchpadModel) {
        let services = NSMenu(title: String(localized: "Services"))
        let window = windowMenu()
        let help = helpMenu()
        let menus = [
            appMenu(model, services: services),
            fileMenu(model),
            editMenu(model),
            viewMenu(model),
            machineMenu(model),
            window,
            help,
        ]
        let main = NSMenu()
        for menu in menus {
            let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
            item.submenu = menu
            main.addItem(item)
        }
        NSApp.mainMenu = main
        NSApp.servicesMenu = services
        NSApp.windowsMenu = window
        NSApp.helpMenu = help
    }

    /// As Finder and the Dock show it, which is not the bundle's file name.
    private static var appName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? ProcessInfo.processInfo.processName
    }

    // MARK: - Standard menus

    private static func appMenu(_ model: VPhoneLaunchpadModel, services: NSMenu) -> NSMenu {
        let menu = NSMenu(title: appName)
        let servicesItem = NSMenuItem(title: services.title, action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        let about = system(String(localized: "About \(appName)"), #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
        addCommands(to: menu, after: about) {
            let isChecking = model.updater.isChecking
            return [VPhoneMenuItem(
                isChecking ? String(localized: "Checking for Updates…") : String(localized: "Check for Updates…"),
                isEnabled: !isChecking && !model.updater.installation.isRunning,
            ) { Task { await model.updater.check() } }]
        }
        menu.items = [
            about,
            .separator(),
            VPhoneMenuItem(String(localized: "Host Setup…")) { model.present(.hostSetup) },
            VPhoneMenuItem(String(localized: "Core Bundle…")) { model.present(.coreBundle) },
            .separator(),
            servicesItem,
            .separator(),
            system(String(localized: "Hide \(appName)"), #selector(NSApplication.hide(_:)), "h"),
            system(
                String(localized: "Hide Others"),
                #selector(NSApplication.hideOtherApplications(_:)),
                "h",
                [.command, .option],
            ),
            system(String(localized: "Show All"), #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            system(String(localized: "Quit \(appName)"), #selector(NSApplication.terminate(_:)), "q"),
        ]
        return menu
    }

    private static func fileMenu(_ model: VPhoneLaunchpadModel) -> NSMenu {
        let menu = NSMenu(title: String(localized: "File"))
        addCommands(to: menu, after: nil) {
            var commands: [NSMenuItem] = [
                VPhoneMenuItem(String(localized: "New…"), key: "n", isEnabled: model.bundles.defaultVersion != nil) {
                    model.machineSheetRequest = .newMachine
                },
                VPhoneMenuItem(String(localized: "Import…"), key: "o") { model.machines.chooseImport() },
                .separator(),
                VPhoneMenuItem(String(localized: "Downloaded Firmware…")) { model.present(.ipswCache) },
            ]
            if model.machines.hasTemplates {
                commands.append(VPhoneMenuItem(String(localized: "Templates…")) { model.present(.templates) })
            }
            return commands
        }
        menu.addItem(.separator())
        menu.addItem(system(String(localized: "Close"), #selector(NSWindow.performClose(_:)), "w"))
        return menu
    }

    private static func editMenu(_ model: VPhoneLaunchpadModel) -> NSMenu {
        let selectAll = system(String(localized: "Select All"), #selector(NSResponder.selectAll(_:)), "a")
        // The selected machines' actions, as the toolbar's Actions menu has
        // them, with shortcuts.
        let menu = NSMenu(title: String(localized: "Edit"))
        addCommands(to: menu, after: selectAll) {
            let actions = VPhoneLaunchpadMachineActions.items(
                model: model,
                machines: model.machines.selectedMachines,
                placement: .editMenu,
            )
            return actions.isEmpty ? [] : [.separator()] + actions
        }
        menu.items = [
            system(String(localized: "Undo"), Selector(("undo:")), "z"),
            system(String(localized: "Redo"), Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            system(String(localized: "Cut"), #selector(NSText.cut(_:)), "x"),
            system(String(localized: "Copy"), #selector(NSText.copy(_:)), "c"),
            system(String(localized: "Paste"), #selector(NSText.paste(_:)), "v"),
            // The machine table's too: it asks before deleting the selection.
            system(String(localized: "Delete"), #selector(NSText.delete(_:))),
            selectAll,
        ]
        return menu
    }

    private static func viewMenu(_ model: VPhoneLaunchpadModel) -> NSMenu {
        let menu = NSMenu(title: String(localized: "View"))
        menu.items = [
            // Now rather than on the next five-second tick: the machine list,
            // then the templates, which also measures disk use again.
            VPhoneMenuItem(String(localized: "Refresh"), key: "r") {
                Task {
                    await model.machines.refresh()
                    await model.machines.refreshTemplates()
                }
            },
            // Every command Launchpad ran, not one machine's: here rather
            // than in a machine's menu.
            VPhoneMenuItem(String(localized: "Recent Commands"), key: "l", modifiers: [.command, .shift]) {
                model.machineSheetRequest = .commands
            },
        ]
        return menu
    }

    private static func machineMenu(_ model: VPhoneLaunchpadModel) -> NSMenu {
        VPhoneDynamicMenu(title: String(localized: "Machine")) {
            VPhoneLaunchpadMachineActions.items(
                model: model,
                machines: model.machines.selectedMachines,
                placement: .machineMenu,
            )
        }
    }

    private static func windowMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Window"))
        menu.items = [
            system(String(localized: "Minimize"), #selector(NSWindow.performMiniaturize(_:)), "m"),
            system(String(localized: "Zoom"), #selector(NSWindow.performZoom(_:))),
            .separator(),
            system(String(localized: "Bring All to Front"), #selector(NSApplication.arrangeInFront(_:))),
        ]
        return menu
    }

    private static func helpMenu() -> NSMenu {
        let menu = NSMenu(title: String(localized: "Help"))
        menu.items = [
            system(String(localized: "\(appName) Help"), #selector(NSApplication.showHelp(_:)), "?"),
        ]
        return menu
    }

    /// A menu does not keep its delegate.
    private static var commands: [VPhoneLaunchpadMenuCommands] = []

    private static func addCommands(
        to menu: NSMenu,
        after anchor: NSMenuItem?,
        _ make: @escaping () -> [NSMenuItem],
    ) {
        let delegate = VPhoneLaunchpadMenuCommands(after: anchor, make)
        commands.append(delegate)
        menu.delegate = delegate
    }

    /// An item whose action goes to whatever has the keyboard, which also
    /// decides whether it is enabled.
    private static func system(
        _ title: String,
        _ action: Selector,
        _ key: String = "",
        _ modifiers: NSEvent.ModifierFlags = .command,
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        if !key.isEmpty {
            item.keyEquivalentModifierMask = modifiers
        }
        return item
    }
}

// MARK: - Commands

/// Launchpad's commands among the system's items of a standard menu. They are
/// made again each time the menu opens or a shortcut is looked up; the other
/// items, and those AppKit adds by itself, stay.
private final class VPhoneLaunchpadMenuCommands: NSObject, NSMenuDelegate {
    private let anchor: NSMenuItem?
    private let commands: () -> [NSMenuItem]
    private var shown: [NSMenuItem] = []

    /// - Parameter anchor: the item the commands follow; nil puts them first.
    init(after anchor: NSMenuItem?, _ commands: @escaping () -> [NSMenuItem]) {
        self.anchor = anchor
        self.commands = commands
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        for item in shown where item.menu === menu {
            menu.removeItem(item)
        }
        shown = commands()
        var index = anchor.map { menu.index(of: $0) + 1 } ?? 0
        for item in shown {
            // The menu enables its items by asking their targets, as the
            // system's items need. One with no action is always disabled.
            if !item.isEnabled {
                item.action = nil
            }
            menu.insertItem(item, at: index)
            index += 1
        }
    }
}
