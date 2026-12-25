import AppKit
import VPhoneCoreKit

// Builds the machine window's real menus for one guest of every family, in the
// language the process is started with, and checks their shape and titles.
// The texts of the windows they open are checked in the sources (WindowTexts).
// run-menu-tests.sh starts it once for each language.

// MARK: - Guests

private let testedGuests: [VPhoneGuestDevice] = [
    .iPhone17_3, .iPhone19_4, .iPad16_1, .watch7_18, .appleTV14_1, .audioAccessory5_1, .homeAccessory17_1, .realityDevice14_1,
]

// MARK: - Rows That Must Exist

/// An action and its shortcut as they were before the menus were grouped, and
/// the guests that can use it.
private struct ExpectedRow: Sendable {
    let action: String
    let shortcut: String
    let applies: @Sendable (VPhoneGuestDevice) -> Bool

    init(_ action: String, _ shortcut: String = "", on applies: @escaping @Sendable (VPhoneGuestDevice) -> Bool = { _ in true }) {
        self.action = action
        self.shortcut = shortcut
        self.applies = applies
    }
}

private func handheld(_ device: VPhoneGuestDevice) -> Bool {
    device.family == .iPhone || device.family == .iPad
}

/// What the visionOS agent lacks (`capabilityOfAction`).
private func full(_ device: VPhoneGuestDevice) -> Bool {
    device.family != .vision
}

/// Start and Stop Route Replay became `toggleLocationReplay`; Capture and
/// Release Mouse became `toggleMouseCapture`, whose shortcut only releases.
private let expectedRows: [ExpectedRow] = [
    // Edit, Window and the application menu
    .init("terminate:", "⌘Q"), .init("cut:", "⌘X"), .init("copy:", "⌘C"), .init("paste:", "⌘V"), .init("selectAll:", "⌘A"),
    .init("findKeychain", "⌘F"), .init("performClose:", "⌘W"), .init("performMiniaturize:", "⌘M"), .init("arrangeInFront:"),
    // Device
    .init("sendHome", "⇧⌘H"), .init("sendBack", "⎋"), .init("sendPower"), .init("sendVolumeUp"), .init("sendVolumeDown"),
    .init("sendTVControlCenter", "⇧⌘T") { $0.family == .appleTV }, .init("showTVRemote", "⌥⌘R") { $0.family == .appleTV },
    .init("sendWatchSideButton") { $0.family == .watch }, .init("setVisionOSImmersion:") { $0.family == .vision },
    .init("rotateLeft", "⌘←", on: handheld), .init("rotateRight", "⌘→", on: handheld), .init("chooseOrientation:", on: handheld),
    .init("connectExternal1080p", on: \.isFoldable), .init("connectExternal4K", on: \.isFoldable),
    .init("disconnectExternalDisplay", on: \.isFoldable),
    .init("toggleDeviceFrameDisplay:") { handheld($0) || $0.family == .watch }, .init("toggleFrameRateDisplay:"),
    .init("toggleHardwareKeyboard", "⇧⌘K"), .init("toggleSoftwareKeyboard", on: handheld), .init("sendGlobe"), .init("sendSpotlight"),
    .init("chooseBluetoothController"), .init("toggleTrackpadGestures"), .init("toggleRightClickHome:"),
    .init("setGuestMouseMode:") { $0.family == .iPad }, .init("toggleMouseCapture"),
    .init("setUDID", on: full), .init("resetUDID", on: full),
    .init("toggleUnlockAtStartup", on: full), .init("skipSetupAssistant", on: full), .init("togglePause"),
    .init("restartGuest", on: full), .init("shutDownGuest", on: full),
    // Features
    .init("toggleLocationSync", on: full), .init("setLocationPreset:", on: full), .init("showCustomLocation", on: full),
    .init("toggleLocationReplay", on: full), .init("toggleBatterySync:", on: \.hasInternalBattery),
    .init("setBatteryLevel:", on: \.hasInternalBattery), .init("setBatteryConnectivity:", on: \.hasInternalBattery),
    .init("assignFrontCamera:", on: handheld), .init("assignBackCamera:", on: handheld), .init("removeCameraSource:", on: handheld),
    .init("cycleCameraRotation:", "⌃⌘R", on: handheld), .init("selectCameraRotation:", on: handheld),
    .init("addSystemCameraSource", on: handheld), .init("addVideoFileSource", on: handheld), .init("addTestPatternSource", on: handheld),
    .init("toggleCameraStreaming", on: handheld), .init("selectNetworkMode:"), .init("openNetworkConditioner"),
    // Data
    .init("openFiles", "⇧⌘F"), .init("openKeychain", "⌃⌘K", on: full), .init("readSetting", "⇧⌘P"), .init("writeSetting"),
    .init("getClipboard", "⇧⌘C", on: full), .init("setClipboardText", on: full), .init("typeFromClipboard"),
    // Apps
    .init("openAppBrowser", "⇧⌘A"), .init("openURL"), .init("installIPAFromDisk"), .init("installCryptexFromDisk"), .init("showCryptexes"),
    .init("installBootstrap"), .init("installBootstrapFromFile"), .init("uninstallBootstrap"), .init("uninstallBootstrapWithoutRestart"),
    .init("rebuildAppRegistrations"),
    // Diagnostics
    .init("openSession", "⌥⌘T"), .init("saveMemoryDump"), .init("simulateMemoryWarning", on: full), .init("devModeStatus"),
    .init("toggleDeveloperTunnel"), .init("toggle"), .init("sendPing"), .init("queryGuestHash"),
    // Capture
    .init("toggleRecording", "⇧⌘R"), .init("copyScreenshotToClipboard", "⌃⌘C"), .init("saveScreenshotToFile", "⇧⌘S"),
]

private let panelShortcuts: [VPhoneGuestPanel: String] = [
    .deviceInfo: "⌥⌘I", .processes: "⌥⌘P", .services: "⌥⌘S", .console: "⌥⌘L", .crashLogs: "⌥⌘C", .controls: "⌥⌘K",
]

/// The capability behind each row that visionOS may lack.
private let capabilityOfAction: [String: String] = [
    "rotateLeft": "display", "toggleUnlockAtStartup": "screen_unlock", "skipSetupAssistant": "setup_skip",
    "restartGuest": "system_control", "shutDownGuest": "system_shutdown", "toggleLocationSync": "location",
    "assignFrontCamera:": "camera", "openFiles": "files", "openKeychain": "keychain", "getClipboard": "clipboard",
    "setClipboardText": "clipboard", "openAppBrowser": "apps", "openURL": "url", "installIPAFromDisk": "ipa_install",
    "installBootstrap": "bootstrap_install", "uninstallBootstrap": "bootstrap_uninstall", "setUDID": "udid_override",
    "simulateMemoryWarning": "memory_warning",
]

// MARK: - Titles

/// Whether a title came from the string catalog in the language of this run.
struct Translations {
    /// Names, and words a language took over as they are: their entry may repeat
    /// the English text.
    static let names: Set<String> = [
        "Ping", "UDID", "Apple Park (Cupertino)", "Apple TV Remote", "Camera",
        "Bundle ID", "HomePod", "JSON", "Mach-O", "NAT", "PID", "PPID", "Panic", "Return", "SDK", "Siri", "Stackshot", "Tab", "URL", "Wi-Fi",
        "jbroot", "roothide", "rootless",
    ]

    /// The same for one language.
    static let borrowed: [String: Set<String>] = [
        "zh-Hans": ["App", "Bundle"],
        "ja": ["App", "Null", "OK"],
        "ko": ["Null"],
        "vi": ["Boolean", "Bundle", "Home", "Internet", "Null", "OK", "Terminal"],
    ]

    let language: String
    private var titles: Set<String> = []
    /// The translated keys, every value in them written as `%@`.
    private var keys: Set<String> = []
    private var patterns: [NSRegularExpression] = []

    init(catalog: URL, language: String) throws {
        self.language = language
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: catalog)) as? [String: Any]
        let names = Self.names.union(Self.borrowed[language] ?? [])
        for (key, entry) in root?["strings"] as? [String: [String: Any]] ?? [:] {
            let unit = ((entry["localizations"] as? [String: Any])?[language] as? [String: Any])?["stringUnit"] as? [String: String]
            // English is the source, so it may leave its own text out.
            guard let value = unit?["value"] ?? (language == "en" ? key : nil) else { continue }
            // An entry that only repeats the English text is not a translation.
            guard language == "en" || value != key || names.contains(key) else { continue }
            titles.insert(value)
            keys.insert(Self.normalized(key))
            guard value.contains("%") else { continue }
            let pattern = NSRegularExpression.escapedPattern(for: value)
                .replacingOccurrences(of: #"%(\d+\\\$)?(@|l*d|l*u)"#, with: "(.+)", options: .regularExpression)
                .replacingOccurrences(of: "%%", with: "%")
            // A format of nothing but values would match any title.
            guard pattern.replacingOccurrences(of: "(.+)", with: "").contains(where: \.isLetter) else { continue }
            try patterns.append(NSRegularExpression(pattern: "^\(pattern)$"))
        }
    }

    /// Whether a text of the sources has a translation.
    func translate(_ key: String) -> Bool {
        keys.contains(Self.normalized(key))
    }

    private static func normalized(_ key: String) -> String {
        key.replacing(/%(?:\d+\$)?(?:@|l*[du])/, with: "%@").replacing("%%", with: "%")
    }

    func contain(_ title: String) -> Bool {
        if title == "VPhone" || titles.contains(title) { return true }
        if title.wholeMatch(of: /\d+%/) != nil { return true }
        return patterns.contains { $0.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)) != nil }
    }
}

// MARK: - Tests

@main
@MainActor
struct MenuTests {
    private static var failures: [String] = []
    private static var kept: [AnyObject] = []
    private static var hostHasBattery = true

    static func main() throws {
        _ = NSApplication.shared
        let arguments = CommandLine.arguments
        let translations = try Translations(
            catalog: URL(fileURLWithPath: arguments[1]),
            language: VPhoneLocalization.bundle.preferredLocalizations.first ?? "en",
        )
        let visionOSCapabilities = Set(arguments[2].split(separator: ",").map(String.init))
        check(visionOSCapabilities.contains("apps"), "the daemon's visionOS capabilities were not read")

        for device in testedGuests {
            let menus = makeMenus(for: device)
            checkRows(of: menus, device, visionOSCapabilities)
            for state in State.allCases {
                state.apply(to: menus)
                let place = "\(translations.language) \(device.productType) \(state)"
                checkShape(of: mainMenu, place)
                checkTitles(of: mainMenu, translations, place)
                checkShortcuts(place)
            }
        }
        failures += try WindowTexts.failures(in: URL(fileURLWithPath: arguments[3]), translations: translations)
            .map { "\(translations.language) \($0)" }
        if translations.language == "en" {
            // The catalogs hold all languages, so one run reads them all.
            let catalog = URL(fileURLWithPath: arguments[1])
            failures += try MiddleDots.failures(
                catalogs: [catalog, catalog.deletingLastPathComponent().appending(path: "InfoPlist.xcstrings")],
                sources: [URL(fileURLWithPath: arguments[3]).deletingLastPathComponent(), URL(fileURLWithPath: arguments[4])],
            )
        }
        for failure in failures { print("FAIL \(failure)") }
        print(failures.isEmpty ? "menus: ok (\(translations.language))" : "menus: \(failures.count) failures (\(translations.language))")
        exit(failures.isEmpty ? 0 : 1)
    }

    private static func check(_ condition: Bool, _ message: @autoclosure () -> String) {
        if !condition { failures.append(message()) }
    }

    private static var mainMenu: NSMenu {
        NSApp.mainMenu ?? NSMenu()
    }

    // MARK: - Setup

    private static func makeMenus(for device: VPhoneGuestDevice) -> VPhoneMenuController {
        hostHasBattery = true
        let battery = VPhoneBatteryController(
            hasInternalBattery: device.hasInternalBattery,
            supportsLowPowerModeSync: true,
            observeSystemNotifications: false,
            readHostBattery: { hostHasBattery ? .init(charge: 80, externalPower: true, isCharging: true) : nil },
            readHostLowPowerMode: { false },
        )
        let menus = VPhoneMenuController(
            keySender: VPhoneVirtualMachineKeySender(),
            control: VPhoneGuestControl(),
            machine: URL(fileURLWithPath: "/nonexistent/machine"),
            guest: VPhoneMenuGuest(
                family: device.family,
                isFoldable: device.isFoldable,
                hasDeviceFrame: handheld(device) || device.family == .watch,
            ),
            batteryController: battery,
        )
        let vm = VPhoneVirtualMachine()
        let view = VPhoneVirtualMachineView()
        // Recording asks for a view in a window; this one is never shown.
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        kept += [menus, vm, window]
        menus.vm = vm
        menus.captureView = view
        menus.locationProvider = VPhoneLocationProvider()
        menus.screenRecorder = VPhoneScreenRecorder()
        menus.developerTunnel = VPhoneDeveloperTunnel()
        if handheld(device) {
            let camera = VPhoneCameraServer()
            camera.sourceList = VPhoneCameraSourceList([
                VPhoneCameraSource(kind: .testPattern),
                VPhoneCameraSource(kind: .videoFile, videoPath: "/nonexistent/clip.mov"),
                VPhoneCameraSource(kind: .systemCamera),
                VPhoneCameraSource(kind: .systemCamera, cameraDeviceID: "gone"),
            ])
            menus.cameraServer = camera
            menus.updateCameraConnectionState(connected: false)
        }
        return menus
    }

    /// The states that add rows or change titles.
    private enum State: CaseIterable {
        case starting, connected, busy

        @MainActor
        func apply(to menus: VPhoneMenuController) {
            guard self != .starting else { return }
            menus.onBluetoothController = {}
            menus.updateCryptexAvailability(available: true)
            menus.control.interfaceOrientation = .portrait
            menus.cameraServer?.isConnected = true
            menus.updateCameraConnectionState(connected: true)
            guard self == .busy else { return }
            menus.control.isSetupAssistantPending = true
            menus.vm?.isPaused = true
            menus.updatePauseItem()
            menus.isSavingMemoryDump = true
            menus.updateMemoryDumpItem()
            menus.captureView?.setMouseCaptured(true)
            menus.locationProvider?.isReplaying = true
            menus.updateLocationCapability(available: true)
            menus.cameraServer?.isStreaming = true
            menus.cameraServer?.unavailable = [1: "No such file"]
            menus.rebuildCameraMenu()
            menus.toggleRecording()
            hostHasBattery = false
            menus.batteryController?.syncBatteryFromHost()
        }
    }

    // MARK: - Rows

    private static func checkRows(of menus: VPhoneMenuController, _ device: VPhoneGuestDevice, _ visionOSCapabilities: Set<String>) {
        let name = device.productType
        let rows = Dictionary(grouping: allRows(mainMenu)) { $0.action.map(NSStringFromSelector) ?? "" }
        for expected in expectedRows {
            let found = rows[expected.action] ?? []
            guard expected.applies(device) else {
                check(found.isEmpty, "\(name): \(expected.action) does nothing on this guest")
                continue
            }
            check(!found.isEmpty, "\(name): \(expected.action) is missing")
            if !found.isEmpty {
                check(found.contains { shortcut($0) == expected.shortcut }, "\(name): \(expected.action) lost its shortcut")
            }
        }

        for panel in VPhoneGuestPanel.allCases {
            let exists = menus.panelMenuItems[panel].map { allRows(mainMenu).contains($0) } ?? false
            let expected = panel == .foldPosture ? device.isFoldable
                : menus.guest.hasFullAgent || visionOSCapabilities.contains(panel.capability)
            check(exists == expected, "\(name): the \(panel) panel is \(exists ? "present" : "missing")")
            if let item = menus.panelMenuItems[panel] {
                check(shortcut(item) == panelShortcuts[panel] ?? "", "\(name): the \(panel) panel has another shortcut")
            }
        }
        menus.captureView?.setMouseCaptured(true)
        check(menus.mouseCaptureItem.map(shortcut) == "⌃⌥M", "\(name): no shortcut releases the mouse")
        menus.captureView?.setMouseCaptured(false)
        check(menus.mouseCaptureItem.map(shortcut) == "", "\(name): a shortcut captures the mouse")

        guard device.family == .vision else { return }
        for (action, capability) in capabilityOfAction {
            check(
                (rows[action] != nil) == visionOSCapabilities.contains(capability),
                "\(name): \(action) does not match the daemon's visionOS capabilities (\(capability))",
            )
        }
    }

    // MARK: - Shape

    /// Two levels of submenus, up to twelve rows and two separators each. The
    /// Device menu's first level has three rows more: the buttons that must stay
    /// one step away; Skip Setup Assistant… is there only before first use.
    private static func checkShape(of menu: NSMenu, _ place: String, depth: Int = 0) {
        let here = "\(place): \(menu.title)"
        let items = menu.items.filter { !$0.isHidden }
        let rows = items.filter { !$0.isSeparatorItem && !$0.isAlternate }
        let isDeviceMenu = items.contains { $0.action.map(NSStringFromSelector) == "sendHome" }
        let limit = isDeviceMenu ? 15 + rows.count { $0.action.map(NSStringFromSelector) == "skipSetupAssistant" } : 12
        check(rows.count <= limit, "\(here) has \(rows.count) rows")
        check(rows.count > 1, "\(here) has a single row")
        check(depth <= 3, "\(here) is on a third level")
        check(items.first?.isSeparatorItem != true && items.last?.isSeparatorItem != true, "\(here) starts or ends with a separator")
        check(!zip(items, items.dropFirst()).contains { $0.isSeparatorItem && $1.isSeparatorItem }, "\(here) has two separators in a row")
        check(items.count { $0.isSeparatorItem } <= 2, "\(here) has more than two separators")
        check(!items.contains(where: \.isSectionHeader), "\(here) has a section header")
        let symbols = rows.count { $0.image != nil }
        check(symbols == 0 || symbols == rows.count, "\(here) has symbols on \(symbols) of \(rows.count) rows")
        for submenu in items.compactMap(\.submenu) {
            checkShape(of: submenu, place, depth: depth + 1)
        }
    }

    private static func checkShortcuts(_ place: String) {
        let used = Dictionary(grouping: allRows(mainMenu).filter { !shortcut($0).isEmpty }, by: shortcut)
        for (key, rows) in used where rows.count > 1 {
            check(false, "\(place): \(key) is used by \(rows.map(\.title))")
        }
    }

    // MARK: - Titles

    private static func checkTitles(of menu: NSMenu, _ translations: Translations, _ place: String) {
        for item in allRows(menu) where !item.isSeparatorItem {
            // The menu bar shows the title of the submenu, not of its item.
            let isInMenuBar = menu.items.contains(item)
            check(isInMenuBar || translations.contain(item.title), "\(place): no translation for the title \"\(item.title)\"")
            check(!MiddleDots.isJoined(item.title), "\(place): a middle dot in \"\(item.title)\"")
            if let submenu = item.submenu {
                check(translations.contain(submenu.title), "\(place): no translation for the submenu title \"\(submenu.title)\"")
            }
            if let help = item.toolTip, help != "No such file" {
                check(translations.contain(help), "\(place): no translation for the help \"\(help)\"")
            }
        }
    }

    // MARK: - Rows

    /// Every row at every level, the hidden ones too.
    private static func allRows(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { [$0] + ($0.submenu.map(allRows) ?? []) }
    }

    private static func shortcut(_ item: NSMenuItem) -> String {
        guard let key = item.keyEquivalent.unicodeScalars.first else { return "" }
        let modifiers = item.keyEquivalentModifierMask
        let symbols: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        let name = switch Int(key.value) {
        case 0x1B: "⎋"
        case NSLeftArrowFunctionKey: "←"
        case NSRightArrowFunctionKey: "→"
        default: item.keyEquivalent.uppercased()
        }
        return symbols.filter { modifiers.contains($0.0) }.map(\.1).joined() + name
    }
}
