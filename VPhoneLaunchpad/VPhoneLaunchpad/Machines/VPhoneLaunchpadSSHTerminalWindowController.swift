import AppKit
import VPhoneCoreKit
import VPhoneInterfaceKit

// MARK: - VPhoneLaunchpadSSHTerminalWindowController

/// Manages per-machine AppKit SSH Terminal windows for machines booted in SSH
/// Ramdisk mode. One window per machine: reopening focuses the existing window.
@MainActor
final class VPhoneLaunchpadSSHTerminalWindowController {
    static let shared = VPhoneLaunchpadSSHTerminalWindowController()

    private var windows: [VPhoneLaunchpadMachinePath: RamdiskTerminalWindow] = [:]

    private init() {}

    func open(machine: VPhoneLaunchpadMachinePath, session: VPhoneSSHRamdiskSession) {
        if let existing = windows[machine], existing.sshPort == session.sshPort {
            existing.focus()
            return
        }
        windows[machine]?.close()
        let entry = RamdiskTerminalWindow(machine: machine, session: session) { [weak self] in
            self?.windows.removeValue(forKey: machine)
        }
        windows[machine] = entry
        entry.show()
    }

    func close(machine: VPhoneLaunchpadMachinePath) {
        windows.removeValue(forKey: machine)?.close()
    }
}

// MARK: - RamdiskTerminalWindow

@MainActor
private final class RamdiskTerminalWindow: NSObject, NSWindowDelegate, NSToolbarDelegate {
    private static let reconnectItemID = NSToolbarItem.Identifier("reconnectSSH")
    private static let copyItemID = NSToolbarItem.Identifier("copySSH")

    let machine: VPhoneLaunchpadMachinePath
    let session: VPhoneSSHRamdiskSession
    var sshPort: UInt16 { session.sshPort }

    private let onClose: () -> Void
    private var window: NSWindow?
    private var terminalView: VPhoneLaunchpadSSHTerminalView?

    init(
        machine: VPhoneLaunchpadMachinePath,
        session: VPhoneSSHRamdiskSession,
        onClose: @escaping () -> Void,
    ) {
        self.machine = machine
        self.session = session
        self.onClose = onClose
        super.init()
    }

    func show() {
        let view = VPhoneLaunchpadSSHTerminalView(session: session)
        let vc = VPhoneViewController()
        vc.view.embed(view)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 520),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false,
        )
        window.title = String(localized: "\(machine.name) — SSH Ramdisk")
        window.subtitle = "127.0.0.1:\(session.sshPort)"
        window.contentViewController = vc
        window.contentMinSize = NSSize(width: 480, height: 280)
        window.setContentSize(NSSize(width: 820, height: 520))
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self

        let toolbar = NSToolbar(identifier: "VPhoneLaunchpadSSHTerminalToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        window.toolbar = toolbar

        self.window = window
        terminalView = view
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func focus() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func close() {
        terminalView?.stop()
        terminalView = nil
        window?.delegate = nil
        window?.close()
        window = nil
    }

    func windowWillClose(_: Notification) {
        terminalView?.stop()
        terminalView = nil
        window = nil
        onClose()
    }

    @objc private func copySSHCommand(_: Any?) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(session.sshCommandLine, forType: .string)
    }

    @objc private func reconnectSSH(_: Any?) {
        terminalView?.reconnect()
    }

    func toolbarAllowedItemIdentifiers(_: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.reconnectItemID, Self.copyItemID]
    }

    func toolbarDefaultItemIdentifiers(_: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.reconnectItemID, Self.copyItemID]
    }

    func toolbar(
        _: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar _: Bool,
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case Self.copyItemID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = String(localized: "Copy SSH Command")
            item.paletteLabel = item.label
            item.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: item.label)
            item.target = self
            item.action = #selector(copySSHCommand(_:))
            return item
        case Self.reconnectItemID:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = String(localized: "Reconnect")
            item.paletteLabel = item.label
            item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: item.label)
            item.target = self
            item.action = #selector(reconnectSSH(_:))
            return item
        default:
            return nil
        }
    }
}
