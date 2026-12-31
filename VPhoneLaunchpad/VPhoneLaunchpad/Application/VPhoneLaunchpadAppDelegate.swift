import AppKit

/// Owns the model, the main window, the menus and the status item.
///
/// Guests keep running when Launchpad quits (their output goes to a log
/// file, not a pipe). A machine being created, an import and an export do
/// not survive, so quitting then asks first. Machines connected to this Mac
/// over USB are disconnected without asking.
@main
final class VPhoneLaunchpadAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model = VPhoneLaunchpadModel()
    private lazy var mainWindow = VPhoneLaunchpadMainWindowController(model: model)
    private lazy var statusItem = VPhoneLaunchpadStatusItem(model: model) { [weak self] in
        self?.openLaunchpad()
    }

    private let dockPolicy = VPhoneLaunchpadDockPolicy()
    private var isLaunched = false
    /// Files opened from Finder before the window was up.
    private var opened: [URL] = []
    /// Set once the user confirms closing the last window while a machine is
    /// being created, so the terminate path that follows does not ask again.
    private var confirmedClose = false

    static func main() {
        // AppKit must not restore saved window state: the window opens at
        // every launch by itself, and after a crash AppKit holds the launch
        // at an alert about reopening windows.
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
        let delegate = VPhoneLaunchpadAppDelegate()
        // The application does not keep its delegate.
        withExtendedLifetime(delegate) {
            NSApplication.shared.delegate = delegate
            NSApplication.shared.run()
        }
    }

    // MARK: - Launch

    func applicationWillFinishLaunching(_: Notification) {
        VPhoneLaunchpadMainMenu.install(model: model)
    }

    func applicationDidFinishLaunching(_: Notification) {
        dockPolicy.start()
        statusItem.start()
        mainWindow.window?.delegate = self
        mainWindow.open()
        isLaunched = true
        guard confirmLaunchOnCurrentMacOS() else {
            return
        }
        importOpened()
    }

    /// Shown on every launch after opening the main window (so the control
    /// socket for `vphone-launchpad-cli` is already up) when running on a
    /// macOS version older than 26, without a "do not show again" suppression,
    /// so users know older host OS releases are untested and unsupported.
    private func confirmLaunchOnCurrentMacOS() -> Bool {
        #if DEBUG
            if VPhoneLaunchpadPreview.isActive {
                return true
            }
        #endif
        let version = ProcessInfo.processInfo.operatingSystemVersion
        guard !VPhoneLaunchpadHostSetup.isSupportedMacOS(version) else {
            return true
        }
        let versionText = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Unsupported macOS Version")
        alert.informativeText = String(
            localized: "vphone is tested and supported on macOS 26 or later. This Mac runs macOS \(versionText). Errors and bug reports on older macOS versions are not supported.",
        )
        alert.addButton(withTitle: String(localized: "Continue"))
        alert.addButton(withTitle: String(localized: "Quit"))
        if alert.runModal() == .alertSecondButtonReturn {
            VPhoneLaunchpadRelaunch.quit()
            return false
        }
        return true
    }

    func applicationSupportsSecureRestorableState(_: NSApplication) -> Bool {
        true
    }

    // MARK: - Window

    /// The Dock icon, or Launchpad opened again in Finder, brings the window
    /// back after it was closed or minimized.
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows {
            openLaunchpad()
        }
        return false
    }

    private func openLaunchpad() {
        NSApp.setActivationPolicy(.regular)
        mainWindow.open()
        NSApp.activate()
    }

    /// In menu bar mode the app stays behind in the menu bar. Closing the
    /// window while a machine is being created is refused in
    /// `windowShouldClose`, so this is not asked until the window is gone.
    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        !VPhoneLaunchpadMenuBar.isEnabled
    }

    /// The close button, Close menu item and ⌘W all ask here, while the
    /// window is still up. Without the menu bar, closing the last window
    /// quits, so the alert says Quit. Cancel refuses the close. In menu bar
    /// mode closing only hides the window, so no confirmation is needed.
    func windowShouldClose(_: NSWindow) -> Bool {
        guard !VPhoneLaunchpadMenuBar.isEnabled,
              model.machines.hasActiveCreation || model.machines.hasActiveTransfer
        else {
            return true
        }
        guard confirmStopWork() else {
            return false
        }
        confirmedClose = true
        return true
    }

    // MARK: - Files

    /// A `.vpea` opened in Finder, or dropped on the Dock icon, is imported
    /// into the default library, as Import… would; an IPSW is added to the
    /// IPSW cache.
    func application(_: NSApplication, open urls: [URL]) {
        opened += urls.filter(\.isFileURL)
        // The window shows how each one goes.
        if isLaunched, !opened.isEmpty {
            openLaunchpad()
        }
        importOpened()
    }

    private func importOpened() {
        guard isLaunched, !opened.isEmpty else {
            return
        }
        let archives = opened.filter { !VPhoneLaunchpadIPSWImport.isIPSW($0) }
        model.ipswImport.register(opened, model: model)
        opened = []
        Task {
            for archive in archives {
                await model.machines.importArchive(archive)
            }
        }
    }

    // MARK: - Quit

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        #if DEBUG
            if VPhoneLaunchpadPreview.isActive {
                return .terminateNow
            }
        #endif
        if !confirmedClose, model.machines.hasActiveCreation || model.machines.hasActiveTransfer, !confirmStopWork() {
            return .terminateCancel
        }
        guard model.machines.hasActiveTransfer || model.usb.isBusy || model.machines.hasMountedDisks else {
            return .terminateNow
        }
        // A `vm import` or `vm export` left behind would go on writing with
        // nobody reading its output. Stopped, each removes what it wrote.
        // A USB client or mounted guest disk left behind would leave devices
        // attached with nothing to show them.
        Task {
            async let disconnected: Void = model.usb.disconnectAll()
            async let unmounted: Void = model.machines.unmountAllDisks()
            await model.machines.stopTransfers()
            await disconnected
            await unmounted
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_: Notification) {
        model.updater.openNewCopy()
    }

    private func confirmStopWork() -> Bool {
        let alert = NSAlert()
        if model.machines.hasActiveCreation {
            alert.messageText = String(localized: "Stop Creating Machine?")
            alert.informativeText = String(
                localized: "Quitting stops creating this machine. You can retry later from the step where it stopped.",
            )
        } else {
            alert.messageText = String(localized: "Stop Importing and Exporting?")
            alert.informativeText = String(
                localized: "Quitting stops every import and export under way and removes what they had written.",
            )
        }
        alert.addButton(withTitle: String(localized: "Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}
