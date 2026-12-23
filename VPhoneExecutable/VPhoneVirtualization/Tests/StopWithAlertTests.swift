import AppKit

/// Compiled with the real VPhoneAlert.swift. Each case is a process of its own,
/// as a quit ends it: `terminateUnasked` has to reach the delegate whatever is
/// open, and a plain quit must still wait for an answer.
enum VPhoneLocalization {
    static func text(_ key: String) -> String { key }
}

@MainActor
final class StopWithAlertCase: NSObject, NSApplicationDelegate {
    let name: String
    let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 420, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
    var answers: [NSApplication.ModalResponse] = []

    init(name: String) {
        self.name = name
    }

    func applicationDidFinishLaunching(_: Notification) {
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        if name != "app-modal" {
            VPhoneAlert.hostWindow = window
        }
        after(1) { [self] in name == "plain-quit" ? NSApp.terminate(nil) : VPhoneAlert.terminateUnasked() }
        after(4) { [self] in finish(name == "plain-quit" ? 0 : 1, "the quit was refused") }
        switch name {
        case "one-button": alert(["OK"])
        case "choice", "plain-quit", "app-modal": alert(["Show in Finder", "OK"])
        case "queue": for _ in 0 ..< 3 { alert(["Set", "Cancel"]) }
        case "panel": VPhoneAlert.present(NSOpenPanel()) { [self] in answers.append($0) }
        default: break
        }
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        if name == "plain-quit" {
            finish(1, "a quit someone is asked about closed the open alert")
        }
        if answers.contains(.alertFirstButtonReturn), name != "one-button" {
            finish(1, "an alert was answered instead of cancelled")
        }
        finish(0, "asked to quit")
    }

    private func alert(_ buttons: [String]) {
        VPhoneAlert.present(title: "Title", message: "Message", style: .informational, buttons: buttons) { [self] in answers.append($0) }
    }

    private func after(_ seconds: TimeInterval, _ body: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in MainActor.assumeIsolated(body) }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func finish(_ status: Int32, _ reason: String) -> Never {
        print("\(status == 0 ? "ok  " : "FAIL") \(name): \(reason)")
        exit(status)
    }
}

@main
enum StopWithAlertTests {
    @MainActor
    static func main() {
        let test = StopWithAlertCase(name: CommandLine.arguments.last ?? "")
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.delegate = test
        withExtendedLifetime(test) { NSApplication.shared.run() }
    }
}
