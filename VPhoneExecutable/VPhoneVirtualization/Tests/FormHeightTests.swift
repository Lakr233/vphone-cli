import AppKit
import VPhoneInterfaceKit

/// Compiled with the real forms. Each one is taken through what it can show,
/// and no section or row of it may move.
@main
struct FormHeightTests {
    @MainActor static func main() {
        // AppKit goes on after an exception. One that leaves an `observe` breaks
        // whatever is observed next, so none may pass here.
        UserDefaults.standard.register(defaults: ["NSApplicationCrashOnExceptions": true])
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in
            await checkFold()
            await checkViewingDistance()
            await checkHomePod()
            await checkHomePodDefaults()
            await checkLongDefault()
            await checkCellular()
            await checkPreferences()
            await checkStartModes()
            exit(0)
        }
        // Not `dispatchMain`: layout has to stay on the main thread.
        NSApp.run()
    }

    // MARK: - Forms

    @MainActor private static func checkFold() async {
        let model = VPhoneFoldModel(control: VPhoneGuestControl())
        let form = ShownForm("Fold Posture", VPhoneFoldController(model: model))
        await form.check("the sweep off") { model.animates = false }
        await form.check("the sweep on") { model.animates = true }
        await form.check("an answer") { await model.set(.book) }
        assert(form.texts.contains("100°") && form.texts.contains("3.0s"), "\(form.texts)")
        form.passed()
    }

    @MainActor private static func checkViewingDistance() async {
        let control = VPhoneGuestControl(["homeview_distance"])
        control.replies["homeview.distance.get"] = ["available": true, "level_of_detail": 1, "mode": "standard", "override_active": true]
        let section = VPhoneHomeViewDistanceSectionView(control: control)
        let form = ShownForm("Viewing Distance", VPhoneFormView([section]))
        await form.check("a mode") { await section.connect() }
        await form.check("automatic") { form.choose("Automatic", of: 0) }
        assert(section.message?.text.hasPrefix("Resets all") == true)
        await form.check("an error") {
            control.replies = [:]
            await section.connect()
        }
        assert(section.message?.color == .errorText)
        await form.check("a guest without it") {
            control.guestCapabilities = []
            await section.connect()
        }
        assert(section.message?.text.contains("does not support") == true)
        form.passed()
    }

    @MainActor private static func checkHomePod() async {
        func argument(_ name: String, _ type: String, _ initial: Any) -> [String: Any] {
            ["name": name, "type": type, "initial": initial, "help": "About \(name)."]
        }
        func operation(_ title: String, _ arguments: [[String: Any]], reply: String = "none", available: Bool = true) -> [String: Any] {
            [
                "id": title == "Render" ? "render:" : "\(title):", "title": title, "group": "Group", "arguments": arguments,
                "reply": reply, "help": String(repeating: "What it does. ", count: arguments.count + 1), "available": available,
            ]
        }
        let control = VPhoneGuestControl(["homepod_debug", "service_kickstart"])
        control.replies["homepod.debug.catalog"] = [
            "operations": [
                operation("Info", [], reply: "object"),
                operation("Missing", [], available: false),
                operation("Switch", [argument("enabled", "bool", true)]),
                operation("Tuning", [argument("box", "string", ""), argument("parameter", "string", ""), argument("value", "float", 0)]),
                operation("Button", [argument("event", "button", ["button": 3, "action": 2, "numberOfTaps": 1, "coalesced": true])]),
                operation("Render", [argument("options", "dictionary", ["animation": "setup", "phase": "On"])]),
            ],
            "animations": ["setup", "siri"], "phases": ["On", "Off"],
        ]
        control.replies["homepod.debug.call"] = ["operation": "x", "value": Array(repeating: "a line", count: 60)]
        let section = VPhoneHomePodDebugSectionView(control: control)
        let form = ShownForm("HomePod", VPhoneFormView([section, section.replySection]))
        await form.check("the catalog") { await section.connect() }
        for title in ["Missing", "Switch", "Tuning", "Button", "Render", "Info"] {
            await form.check(title) { form.choose(title, of: 0) }
        }
        await form.check("an answer") { form.press("Read") }
        assert(control.requests.last?.1["operation"] as? String == "Info:")

        // What the rows make of the arguments is what they made before.
        await form.check("Render") { form.choose("Render", of: 0) }
        await form.check("another animation") { form.choose("siri", of: 1) }
        await form.check("sent") { form.press("Send Command") }
        assert(sent(control) as? [String: [String: String]] == ["options": ["animation": "siri", "phase": "On"]], "\(sent(control))")
        await form.check("Tuning") { form.choose("Tuning", of: 0) }
        await form.check("typed") {
            for (field, text) in zip(form.views(VPhoneTextField.self), ["main", "gain", "1.5"]) { field.onChange(text) }
        }
        await form.check("sent") { form.press("Send Command") }
        assert(sent(control) as NSDictionary == ["box": "main", "parameter": "gain", "value": 1.5], "\(sent(control))")
        await form.check("Button") { form.choose("Button", of: 0) }
        await form.check("sent") { form.press("Send Command") }
        assert(sent(control) as NSDictionary == ["event": ["button": 3, "action": 2, "numberOfTaps": 1, "coalesced": true]], "\(sent(control))")
        await form.check("Switch") { form.choose("Switch", of: 0) }
        await form.check("sent") { form.press("Send Command") }
        assert(sent(control) as NSDictionary == ["enabled": true], "\(sent(control))")
        await form.check("an error") {
            control.replies["homepod.debug.call"] = nil
            form.press("Send Command")
        }
        assert(section.message?.color == .errorText && section.message?.note != nil)
        form.passed()
    }

    @MainActor private static func sent(_ control: VPhoneGuestControl) -> [String: Any] {
        control.requests.last?.1["arguments"] as? [String: Any] ?? [:]
    }

    @MainActor private static func checkHomePodDefaults() async {
        let row: [String: Any] = [
            "info": ["decoded": [
                "stringForUserDefault": "Integer", "userDescription": "A number", "valueType": "int", "defaultValue": 10,
                "isBool": false, "isDouble": false, "rangeMin": 0, "rangeMax": NSNull(), "requiresReinit": true,
            ] as [String: Any]],
            "value": 10, "mod": false,
        ]
        let sheet = VPhoneHomePodDefaultsController { _, _ in ["value": ["array": [row]]] }
        _ = sheet.view
        sheet.viewWillAppear()
        try? await Task.sleep(for: .milliseconds(100))
        let form = ShownForm("HomePod defaults", sheet)
        if form.views(VPhoneFormSection.self).isEmpty {
            form.views(NSTableView.self).first?.selectRowIndexes([0], byExtendingSelection: false)
        }
        await form.check(nil) {}
        let sections = form.views(VPhoneFormSection.self)
        assert(sections.count == 3 && sections[1].message?.color == .secondaryLabelColor && form.texts.contains("—"), "\(form.texts)")
        let field = form.views(VPhoneTextField.self).last
        await form.check("no number") { field?.onChange("text") }
        assert(sections[1].message?.color == .errorText)
        await form.check("a number") { field?.onChange("20") }
        assert(sections[1].message?.color == .secondaryLabelColor)
        form.passed()
    }

    /// A text longer than its room is all there, and scrolls.
    @MainActor private static func checkLongDefault() async {
        let lines = (1 ... 30).map { "Line \($0)" }
        let row: [String: Any] = [
            "info": ["decoded": [
                "stringForUserDefault": "Text", "userDescription": "A text", "valueType": "string", "defaultValue": "",
                "isBool": false, "isDouble": false, "rangeMin": NSNull(), "rangeMax": NSNull(), "requiresReinit": false,
            ] as [String: Any]],
            "value": lines.joined(separator: "\n"), "mod": true,
        ]
        let sheet = VPhoneHomePodDefaultsController { _, _ in ["value": ["array": [row]]] }
        _ = sheet.view
        sheet.viewWillAppear()
        try? await Task.sleep(for: .milliseconds(100))
        let form = ShownForm("A long default", sheet)
        await form.check(nil) {}
        let field = form.views(VPhoneControlsMultilineField.self)[0]
        let line = VPhoneControlsMultilineField.lineHeight(field.font!)
        assert(field.enclosingScrollView?.frame.height == 3 * line && field.frame.height == 30 * line, "\(field.frame)")
        await form.check("a short text") { field.onChange("Text") }
        assert(field.text == "Text" && field.frame.height <= 3 * line, "\(field.frame)")
        form.passed()
    }

    /// The guest takes the SIM out of a line, and puts it back, while its carrier
    /// is being typed: what counts then is the guest's name.
    @MainActor private static func checkCellular() async {
        let control = VPhoneGuestControl()
        func answer(line1: String, carrier: String, state: Int) {
            let isOn = line1 != "off"
            let reply: [String: Any] = [
                "provider_running": true, "state": state, "enabled": true, "line1": line1, "line2": "off",
                "line1_enabled": isOn, "line2_enabled": false, "data_line": isOn ? 1 : 0, "voice_line": isOn ? 1 : 0,
                "carrier1": carrier, "carrier2": "Carrier 2",
            ]
            control.replies = ["cellular.get": reply, "cellular.set": reply]
        }
        // The form asks once a second.
        let nextAnswer = Duration.milliseconds(1300)
        answer(line1: "nr", carrier: "Carrier", state: 1)
        let controller = VPhoneCellularController(control: control)
        let form = ShownForm("Cellular", controller)
        let window = NSWindow(contentRect: controller.view.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        controller.viewWillAppear()
        controller.viewDidAppear()
        await form.check(nil) { try? await Task.sleep(for: nextAnswer) }
        let field = form.views(VPhoneTextField.self)[0]
        assert(field.isEnabled && field.text == "Carrier", field.text)

        assert(window.makeFirstResponder(field))
        let editor = field.currentEditor() as? NSTextView
        editor?.insertText("Typed", replacementRange: NSRange(location: 0, length: field.text.utf16.count))
        assert(field.text == "Typed", field.text)
        await form.check("the SIM taken out") {
            answer(line1: "off", carrier: "The guest's", state: 2)
            try? await Task.sleep(for: nextAnswer)
        }
        assert(!field.isEnabled && field.text == "—", field.text)
        await form.check("the SIM back") {
            answer(line1: "nr", carrier: "The guest's", state: 3)
            try? await Task.sleep(for: nextAnswer)
        }
        assert(field.isEnabled && field.text == "The guest's", field.text)
        control.requests = []
        form.views(VPhoneSwitch.self)[0].performClick(nil)
        try? await Task.sleep(for: .milliseconds(100))
        let sent = control.requests.first { $0.0 == "cellular.set" }?.1
        assert(sent?["carrier1"] as? String == "The guest's" && sent?["enabled"] as? Bool == false, "\(String(describing: sent))")
        form.passed()
    }

    @MainActor private static func checkPreferences() async {
        let control = VPhoneGuestControl()
        let model = VPhoneGuestPreferencesModel(control: control)
        model.domain = "com.example"
        model.mode = .write
        let form = ShownForm("Settings", VPhoneGuestPreferencesController(model: model))
        assert(form.texts.contains("—"), "\(form.texts)")
        for type in VPhoneGuestPreferenceType.allCases {
            await form.check(type.title) { model.writeType = type }
        }
        await form.check("a value read") {
            model.writeKey = "Key"
            await model.read()
        }
        assert(form.texts.contains { $0.hasPrefix("current") }, "\(form.texts)")
        form.passed()
    }

    /// A window opens in the mode its menu item asks for and makes the views of
    /// the other one later, so each is opened first once.
    @MainActor private static func checkStartModes() async {
        for first in [VPhoneGuestToolMode.read, .write] {
            let preferences = VPhoneGuestPreferencesModel(control: VPhoneGuestControl())
            let clipboard = VPhoneGuestClipboardModel(control: VPhoneGuestControl())
            preferences.mode = first
            clipboard.mode = first
            let windows = [
                ShownForm("Preferences", VPhoneGuestPreferencesController(model: preferences)),
                ShownForm("Clipboard", VPhoneGuestClipboardController(model: clipboard)),
            ]
            preferences.mode = first == .read ? .write : .read
            clipboard.mode = preferences.mode
            for window in windows {
                await window.check(nil) {}
                assert(!window.texts.isEmpty)
            }
        }
        print("Preferences and Clipboard: open in each mode passed")
    }
}

/// A form without a window, and where its sections and rows were at first.
@MainActor
private final class ShownForm {
    private let name: String
    private let view: NSView
    private var frames: [NSRect] = []
    /// What the view shows is up to its controller, which it does not hold.
    private let controller: NSViewController?

    convenience init(_ name: String, _ controller: NSViewController) {
        self.init(name, controller.view, controller)
    }

    init(_ name: String, _ view: NSView, _ controller: NSViewController? = nil) {
        self.name = name
        self.view = view
        self.controller = controller
        view.setFrameSize(view.fittingSize.width > 600 ? NSSize(width: 760, height: 600) : NSSize(width: 480, height: 600))
        frames = current
    }

    private var current: [NSRect] {
        view.layoutSubtreeIfNeeded()
        // The rows of a list are in a room of a fixed height, and may differ.
        return views(VPhoneFormSection.self).flatMap { section in
            ([section] + section.rows).map { $0.convert($0.bounds, to: view) }
        }
    }

    func check(_ step: String?, _ change: () async -> Void) async {
        await change()
        try? await Task.sleep(for: .milliseconds(50))
        if let step {
            assert(!frames.isEmpty && current == frames, "\(name), \(step): \(frames) became \(current)")
        } else {
            frames = current
        }
    }

    func passed() {
        print("\(name): nothing moves passed")
    }

    func views<View: NSView>(_ type: View.Type) -> [View] {
        Self.views(type, in: view)
    }

    private static func views<View: NSView>(_ type: View.Type, in view: NSView) -> [View] {
        view.subviews.filter { !$0.isHidden }.flatMap { (($0 as? View).map { [$0] } ?? []) + views(type, in: $0) }
    }

    var texts: [String] {
        views(NSTextField.self).map(\.stringValue)
    }

    /// As a click does.
    func choose(_ title: String, of index: Int) {
        let popUp = views(NSPopUpButton.self)[index]
        assert(popUp.isEnabled, "\(name): \(title) cannot be chosen")
        popUp.selectItem(withTitle: title)
        popUp.sendAction(popUp.action, to: popUp.target)
    }

    func press(_ title: String) {
        let button = views(NSButton.self).first { $0.title == title }
        assert(button?.isEnabled == true, "\(name): no \(title)")
        button?.performClick(nil)
    }
}

/// Only this harness links the models to a guest that answers from a list.
@MainActor
@Observable
final class VPhoneGuestControl {
    enum ControlError: Error {
        case protocolError(String)
    }

    var isConnected = true
    var guestCapabilities: [String]
    var foldAngle: Double?
    var foldPosition: VPhoneFoldPosition?
    @ObservationIgnored var requests: [(String, [String: Any])] = []
    @ObservationIgnored var replies: [String: [String: Any]] = [:]

    init(_ capabilities: [String] = []) {
        guestCapabilities = capabilities
    }

    func call(_ method: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        requests.append((method, params))
        guard let reply = replies[method] else {
            throw VPhoneHomePodDefaultsError("The guest refused it, and says so in more words than one line has room for.")
        }
        return reply
    }

    func setFoldPosition(_ position: VPhoneFoldPosition, duration: Double?, profile _: VPhoneFoldProfile?) async throws -> VPhoneFoldReply {
        VPhoneFoldReply(
            position: position, angle: position.angle, hingeState: 2, providerRunning: true, applied: true,
            sweepMilliseconds: duration.map { $0 * 1000 },
        )
    }

    func setFoldAngle(_: Double, duration: Double?, profile: VPhoneFoldProfile?) async throws -> VPhoneFoldReply {
        try await setFoldPosition(.book, duration: duration, profile: profile)
    }

    struct ClipboardContent {
        let text: String?
        let types: [String]
        let hasImage: Bool
        let changeCount: Int
        let imageData: Data?
    }

    func clipboardGet() async throws -> ClipboardContent {
        ClipboardContent(text: "text", types: ["public.utf8-plain-text"], hasImage: false, changeCount: 1, imageData: nil)
    }

    func clipboardSet(text _: String) async throws {}

    func settingsGet(domain _: String, key _: String?) async throws -> Any? {
        ["Key": "current"]
    }

    func settingsSet(domain _: String, key _: String, value _: Any, type _: String?) async throws {}
}

extension [String: Any] {
    func bool(_ key: String) -> Bool? { self[key] as? Bool }
    func int(_ key: String) -> Int? { self[key] as? Int }
    func string(_ key: String) -> String? { self[key] as? String }
}

enum VPhoneControlsModel {
    static func guestMessage(_ error: Error) -> String { String(describing: error) }
}
