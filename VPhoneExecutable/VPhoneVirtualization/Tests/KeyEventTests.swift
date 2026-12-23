import AppKit
import VPhoneCoreKit

// `VPhoneApplication` with stand-ins for the view and the guest connection:
// which key events reach the guest's keyboard, and that each press is released.

final class VPhoneGuestControl {
    var log: [String] = []
    func sendHIDDown(page: UInt32, usage: UInt32) { log.append("down \(page)/\(usage)") }
    func sendHIDUp(page: UInt32, usage: UInt32) { log.append("up \(page)/\(usage)") }
}

final class VPhoneTVRemoteView: NSView {
    func handleKey(_: NSEvent, down _: Bool) -> Bool { false }
}

final class VPhoneVirtualMachineView: NSView {
    var hardwareKeyboardEnabled = true
    var isGuestPaused = false
    var isTVGuest = false
    var escapeIsBackGesture = true
    var control: VPhoneGuestControl?
    var log: [String] = []
    func performBackGesture() { log.append("back") }

    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) { log.append("down \(event.keyCode)") }
    override func keyUp(with event: NSEvent) { log.append("up \(event.keyCode)") }
    override func flagsChanged(with event: NSEvent) { log.append("flags \(event.keyCode)") }
}

@MainActor
final class MenuTarget: NSObject {
    var count = 0
    @objc func run(_: Any?) { count += 1 }
}

@main
@MainActor
enum KeyEventTests {
    static let application = VPhoneApplication.shared as! VPhoneApplication
    static let view = VPhoneVirtualMachineView(frame: .zero)
    static let control = VPhoneGuestControl()
    static let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 80, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
    static var failures = 0

    static func send(_ type: NSEvent.EventType, _ keyCode: UInt16, _ flags: NSEvent.ModifierFlags = [], _ characters: String = "") {
        application.sendEvent(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode,
        )!)
    }

    static func check(_ name: String, view expectedView: [String], guest expectedGuest: [String] = []) {
        if view.log != expectedView || control.log != expectedGuest {
            failures += 1
            print("FAIL \(name)\n  view  \(view.log), want \(expectedView)\n  guest \(control.log), want \(expectedGuest)")
        } else {
            print("ok   \(name)")
        }
        view.log = []
        control.log = []
    }

    static func main() async throws {
        application.setActivationPolicy(.accessory)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.makeFirstResponder(view)
        // AppKit hands keys to a window on screen; this one stays invisible.
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        window.makeKey()
        view.control = control

        let target = MenuTarget()
        let menu = NSMenu(), item = NSMenuItem(), submenu = NSMenu()
        submenu.autoenablesItems = false
        let command = NSMenuItem(title: "Panel", action: #selector(MenuTarget.run(_:)), keyEquivalent: "k")
        command.target = target
        submenu.addItem(command)
        item.submenu = submenu
        menu.addItem(item)
        application.mainMenu = menu

        send(.keyDown, 0x09, .command, "v")
        send(.keyUp, 0x09, .command, "v")
        check("a key let go while ⌘ is down is released", view: ["down 9", "up 9"])

        send(.keyDown, 0x28, .command, "k")
        send(.keyUp, 0x28, .command, "k")
        check("a menu shortcut stays on the Mac, press and release", view: [])

        // The shortcut opens a window, which gets the key's release.
        send(.keyDown, 0x28, .command, "k")
        send(.keyDown, 0x28, [], "k")
        send(.keyUp, 0x28, [], "k")
        check("a shortcut's lost release does not swallow a later one", view: ["down 40", "up 40"])
        if target.count != 2 {
            failures += 1
            print("FAIL the menu item ran \(target.count) times, want 2")
        }

        send(.keyDown, 0x72) // Help / Insert, through vphoned.
        application.releaseHeldGuestKeys()
        send(.keyUp, 0x72)
        check("a key held through vphoned is released with the focus, once", view: ["up 114"], guest: ["down 7/73", "up 7/73"])

        send(.flagsChanged, 0x3F, .function)
        send(.keyDown, 0x04, .function, "h")
        application.releaseHeldGuestKeys()
        check("🌐 and its key are released with the focus, 🌐 last",
              view: ["flags 63"], guest: ["down 255/3", "down 7/11", "up 7/11", "up 255/3"])

        view.isTVGuest = true
        send(.keyDown, 0x73)
        application.releaseHeldGuestKeys()
        check("the TV button is released with the focus", view: [], guest: ["down 12/64", "up 12/64"])
        view.isTVGuest = false

        // macOS adds 🌐D and 🌐E to the Edit menu, for dictation and emoji.
        target.count = 0
        for (title, key) in [("Start Dictation", "d"), ("Emoji", "e")] {
            let item = NSMenuItem(title: title, action: #selector(MenuTarget.run(_:)), keyEquivalent: key)
            item.keyEquivalentModifierMask = .function
            item.target = target
            submenu.addItem(item)
        }
        for key in ["d", "e"] {
            try await VPhoneHostKeyEvents.press(key, hold: .zero, in: view)
        }
        check("a replayed letter does not run the 🌐 item of the same letter",
              view: ["down 2", "up 2", "down 14", "up 14"])
        try await VPhoneHostKeyEvents.press("cmd+k", hold: .zero, in: view)
        check("a replayed menu shortcut runs its item", view: ["flags 55", "flags 55"])
        if target.count != 1 {
            failures += 1
            print("FAIL the menu items ran \(target.count) times, want 1")
        }

        exit(failures == 0 ? 0 : 1)
    }
}
