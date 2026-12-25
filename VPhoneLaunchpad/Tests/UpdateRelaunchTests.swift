import AppKit

/// Stands in for Launchpad at the end of an update: a sheet is open, and the
/// quit waits for a task on the main actor, as it does with a machine on USB.
@main
final class UpdateRelaunchTests: NSObject, NSApplicationDelegate {
    private let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
    private let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)

    static func main() {
        let delegate = UpdateRelaunchTests()
        withExtendedLifetime(delegate) {
            NSApplication.shared.delegate = delegate
            NSApplication.shared.run()
        }
    }

    private static func property(_ key: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: key) as? String ?? ""
    }

    private static func note(_ text: String) {
        guard let log = FileHandle(forWritingAtPath: property("RelaunchLog")) else { exit(1) }
        log.seekToEndOfFile()
        log.write(Data("\(text)\n".utf8))
    }

    func applicationDidFinishLaunching(_: Notification) {
        let version = Self.property("CFBundleShortVersionString")
        Self.note("opened \(version)")
        guard version == "1" else { exit(0) }
        // One that never quits must not hang the test.
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { exit(1) }
        window.beginSheet(sheet) { _ in }
        Task {
            let app = Bundle.main.bundleURL
            let next = app.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("2/Relaunch.app")
            guard renamex_np(next.path, app.path, UInt32(RENAME_SWAP)) == 0 else { exit(1) }
            VPhoneLaunchpadRelaunch.quit()
        }
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        Task { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    func applicationWillTerminate(_: Notification) {
        Self.note("quits")
        VPhoneLaunchpadRelaunch.open(Bundle.main.bundleURL)
    }
}
