import AppKit
import VPhoneInterfaceKit

@MainActor
class VPhoneKeychainWindowController {
    private var window: NSWindow?
    private var controller: VPhoneKeychainBrowserController?

    var isKeyWindow: Bool {
        window?.isKeyWindow == true
    }

    func showWindow(control: VPhoneGuestControl) {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let controller = VPhoneKeychainBrowserController(model: VPhoneKeychainBrowserModel(control: control))
        self.controller = controller

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false,
        )
        window.title = VPhoneLocalization.text("Keychain")
        window.contentViewController = controller
        window.contentMinSize = NSSize(width: 700, height: 300)
        window.setContentSize(NSSize(width: 900, height: 500))
        window.center()
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.level = .normal
        controller.toolbar?.install(in: window)

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        self.window = window

        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main,
        ) { [weak self] _ in
            Task { @MainActor in
                self?.window = nil
                self?.controller = nil
            }
        }
    }

    func focusSearch() {
        controller?.focusSearch()
    }
}
