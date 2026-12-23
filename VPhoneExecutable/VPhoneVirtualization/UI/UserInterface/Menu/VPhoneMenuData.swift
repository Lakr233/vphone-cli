import AppKit

// MARK: - Data Menu

/// Guest data the Mac reads and writes: files, Keychain, preference domains
/// and the clipboard.
extension VPhoneMenuController {
    func buildDataMenu() -> NSMenuItem {
        makeSubmenu("Data", [buildBrowserItems(), buildPreferenceItems(), buildClipboardItems()])
    }

    private func buildBrowserItems() -> [NSMenuItem?] {
        let fileBrowser = makeItem(
            "File Browser",
            action: #selector(openFiles),
            keyEquivalent: "f",
            modifiers: [.command, .shift],
            symbol: "folder",
        )
        fileBrowser.isEnabled = false
        connectFileBrowserItem = fileBrowser
        guard guest.hasFullAgent else { return [fileBrowser] }

        // Control-Command-K: Shift-Command-K is Use Hardware Keyboard in the
        // Device menu, which comes first in the menu bar and would take the key.
        let keychainBrowser = makeItem(
            "Keychain Browser",
            action: #selector(openKeychain),
            keyEquivalent: "k",
            modifiers: [.command, .control],
            symbol: "key",
        )
        keychainBrowser.isEnabled = false
        connectKeychainBrowserItem = keychainBrowser
        return [fileBrowser, keychainBrowser]
    }

    private func buildPreferenceItems() -> [NSMenuItem?] {
        let read = makeItem(
            "Preferences",
            action: #selector(readSetting),
            keyEquivalent: "p",
            modifiers: [.command, .shift],
            symbol: "gearshape",
        )
        read.isEnabled = false
        settingsGetItem = read

        let write = makeItem("Write Preference…", action: #selector(writeSetting), symbol: "pencil")
        write.isEnabled = false
        settingsSetItem = write
        return [read, write]
    }

    private func buildClipboardItems() -> [NSMenuItem?] {
        let type = makeItem(
            "Type ASCII from Mac Clipboard",
            action: #selector(typeFromClipboard),
            symbol: "keyboard",
        )
        guard guest.hasFullAgent else { return [type] }

        let get = makeItem(
            "Guest Clipboard",
            action: #selector(getClipboard),
            keyEquivalent: "c",
            modifiers: [.command, .shift],
            symbol: "doc.on.clipboard",
        )
        get.isEnabled = false
        clipboardGetItem = get

        let set = makeItem(
            "Set Clipboard Text…",
            action: #selector(setClipboardText),
            symbol: "character.cursor.ibeam",
        )
        set.isEnabled = false
        clipboardSetItem = set
        return [get, set, type]
    }

    func updateSettingsAvailability(available: Bool) {
        settingsGetItem?.isEnabled = available
        settingsSetItem?.isEnabled = available
    }

    func updateConnectAvailability(available: Bool) {
        connectSessionItem?.isEnabled = available
        connectFileBrowserItem?.isEnabled = available
        connectKeychainBrowserItem?.isEnabled = available
        connectDevModeStatusItem?.isEnabled = available
        connectPingItem?.isEnabled = available
        connectGuestHashItem?.isEnabled = available
    }

    func updateClipboardAvailability(available: Bool) {
        clipboardGetItem?.isEnabled = available
        clipboardSetItem?.isEnabled = available
    }

    @objc func openSession() {
        onSessionPressed?()
    }

    @objc func openFiles() {
        onFilesPressed?()
    }

    @objc func openKeychain() {
        onKeychainPressed?()
    }

    // MARK: - Clipboard & Preferences

    @objc func getClipboard() {
        guestToolsWindowController.show(.getClipboard)
    }

    @objc func setClipboardText() {
        guestToolsWindowController.show(.setClipboard)
    }

    @objc func typeFromClipboard() {
        keySender.typeFromClipboard()
    }

    @objc func readSetting() {
        guestToolsWindowController.show(.readSetting)
    }

    @objc func writeSetting() {
        guestToolsWindowController.show(.writeSetting)
    }
}
