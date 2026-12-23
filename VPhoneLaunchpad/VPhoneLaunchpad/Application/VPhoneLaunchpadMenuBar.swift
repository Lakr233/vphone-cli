import AppKit
import VPhoneInterfaceKit

// MARK: - Setting

/// Menu bar mode: closing the window keeps Launchpad running in the menu bar,
/// and the Dock icon follows what is on screen.
enum VPhoneLaunchpadMenuBar {
    static let key = "VPhoneLaunchpadShowsInMenuBar"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

// MARK: - Status item

/// Launchpad's icon in the menu bar, there while the setting is on: a menu to
/// open the window, and one with the actions of each machine.
final class VPhoneLaunchpadStatusItem: NSObject {
    private let model: VPhoneLaunchpadModel
    private let openLaunchpad: () -> Void
    private var item: NSStatusItem?
    private var visibility: NSKeyValueObservation?

    init(model: VPhoneLaunchpadModel, openLaunchpad: @escaping () -> Void) {
        self.model = model
        self.openLaunchpad = openLaunchpad
    }

    /// Follows the setting from now on, whoever changes it.
    func start() {
        UserDefaults.standard.addObserver(self, forKeyPath: VPhoneLaunchpadMenuBar.key, options: .initial, context: nil)
    }

    /// Called on the thread that changed the setting.
    override nonisolated func observeValue(
        forKeyPath _: String?,
        of _: Any?,
        change _: [NSKeyValueChangeKey: Any]?,
        context _: UnsafeMutableRawPointer?,
    ) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.update() }
        }
    }

    private func update() {
        if VPhoneLaunchpadMenuBar.isEnabled {
            show()
        } else {
            hide()
        }
    }

    private func show() {
        guard item == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = .symbol("iphone", label: "vphone-launchpad")
        item.button?.setAccessibilityTitle("vphone-launchpad")
        item.menu = VPhoneDynamicMenu { [weak self] in self?.menuItems() ?? [] }
        // macOS remembers a hidden item under its name, and the SwiftUI menu
        // bar item of earlier versions counted as hidden while it was off.
        item.isVisible = true
        // Dragged out of the menu bar, it turns the setting off, so closing
        // the window does not leave Launchpad running with no way back.
        item.behavior = .removalAllowed
        visibility = item.observe(\.isVisible) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.visibilityChanged() }
        }
        self.item = item
    }

    private func visibilityChanged() {
        if item?.isVisible == false {
            VPhoneLaunchpadMenuBar.isEnabled = false
        }
    }

    private func hide() {
        guard let item else { return }
        visibility = nil
        NSStatusBar.system.removeStatusItem(item)
        self.item = nil
    }

    /// Every machine with its actions, or once they are many, those that are up
    /// first and the stopped ones in a menu of their own.
    static func machineItems(_ model: VPhoneLaunchpadModel, willRequest: @escaping () -> Void) -> [NSMenuItem] {
        let library = model.machines
        func item(_ machine: VPhoneLaunchpadMachine) -> NSMenuItem {
            let state = library.state(of: machine.path)
            let actions = VPhoneLaunchpadMachineActions.items(model: model, machines: [machine], willRequest: willRequest)
            let item = NSMenuItem.submenu(machine.name, actions)
            item.image = .symbol(state == .running ? "circle.fill" : "circle")
            if case let .busy(activity) = state {
                item.subtitle = activity
            }
            return item
        }
        guard library.machines.count > 10 else {
            return library.machines.map(item)
        }
        let stopped = library.machines.filter { library.state(of: $0.path) == .stopped }
        let others = library.machines.filter { library.state(of: $0.path) != .stopped }
        return others.map(item) + (stopped.isEmpty ? [] : [.submenu(String(localized: "Stopped"), stopped.map(item))])
    }

    private func menuItems() -> [NSMenuItem] {
        let library = model.machines
        var items: [NSMenuItem] = [
            VPhoneMenuItem(String(localized: "Open Launchpad")) { [openLaunchpad] in openLaunchpad() },
            .separator(),
        ]
        if library.machines.isEmpty {
            items.append(.text(String(localized: "No Machines")))
        }
        items += Self.machineItems(model, willRequest: openLaunchpad)
        items += [
            .separator(),
            VPhoneMenuItem(String(localized: "Quit"), key: "q") { NSApp.terminate(nil) },
        ]
        return items
    }
}

// MARK: - Dock icon

/// Shows the Dock icon while a window, minimized or not, or a menu is open,
/// and hides it otherwise. Checked once a second, in every run loop mode so
/// it also runs while a menu is tracking.
@MainActor
final class VPhoneLaunchpadDockPolicy {
    private var timer: Timer?
    private var menusOpen = 0

    func start() {
        let center = NotificationCenter.default
        center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.menusOpen += 1
                self?.update()
            }
        }
        center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.menusOpen = max(0, self.menusOpen - 1)
            }
        }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func update() {
        guard VPhoneLaunchpadMenuBar.isEnabled else {
            setPolicy(.regular)
            return
        }
        // Titled windows only: the status item and open menus are windows too.
        let hasWindow = NSApp.windows.contains { window in
            window.styleMask.contains(.titled) && (window.isVisible || window.isMiniaturized)
        }
        setPolicy(hasWindow || menusOpen > 0 ? .regular : .accessory)
    }

    private func setPolicy(_ policy: NSApplication.ActivationPolicy) {
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
        }
    }
}
