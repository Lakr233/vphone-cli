import Foundation

/// Display, audio, power, hardware button, keyboard and Darwin notification
/// controls for the guest.
/// Every write reads the guest's value back; a failed write restores the
/// control from the guest.
@MainActor
@Observable
final class VPhoneControlsModel {
    enum Activity: Equatable {
        case reading
        case setting(VPhoneControlsSetting)
        case pressing(VPhoneControlsButton)
        case sendingKey(String)
        case typing(Int)
        case pasting
        case posting(String)
        case readingNotification(String)

        var title: String {
            switch self {
            case .reading:
                String(localized: "Reading guest controls…", bundle: VPhoneLocalization.bundle)
            case let .setting(setting):
                String(localized: "Setting \(setting.title)…", bundle: VPhoneLocalization.bundle)
            case let .pressing(button):
                String(localized: "Pressing \(button.title)…", bundle: VPhoneLocalization.bundle)
            case let .sendingKey(name):
                String(localized: "Sending \(name)…", bundle: VPhoneLocalization.bundle)
            case let .typing(count):
                String(localized: "Typing \(count) characters…", bundle: VPhoneLocalization.bundle)
            case .pasting:
                String(localized: "Pasting text…", bundle: VPhoneLocalization.bundle)
            case let .posting(name):
                String(localized: "Posting \(name)…", bundle: VPhoneLocalization.bundle)
            case let .readingNotification(name):
                String(localized: "Reading \(name)…", bundle: VPhoneLocalization.bundle)
            }
        }
    }

    let control: VPhoneGuestControl
    var isConnected: Bool { control.isConnected }
    private(set) var activity: Activity?
    private(set) var status: VPhoneGuestToolStatus?

    // MARK: - Display State

    /// The slider position. It follows the guest except while the user drags.
    var brightness: Double = 0
    private(set) var guestBrightness: Double?
    private(set) var autoBrightness: Bool?
    private(set) var orientation: VPhoneControlsOrientation?
    private(set) var rotationLocked: Bool?

    // MARK: - Audio State

    var volume: Double = 0
    private(set) var guestVolume: Double?
    private(set) var volumeCategory: VPhoneControlsVolumeCategory = .media
    private(set) var activeAudioCategory: String?
    private(set) var activeAudioVolume: Double?
    private(set) var activeAudioMuted: Bool?
    private(set) var audioStateError: String?

    // MARK: - Power and Keyboard State

    private(set) var lowPowerMode: Bool?
    var keyboardText = ""
    var modifiers: Set<VPhoneControlsModifier> = []

    // MARK: - Notification State

    var notificationName = ""
    /// Empty posts without a state; otherwise a UInt64 in decimal.
    var notificationState = ""

    var isBusy: Bool {
        activity != nil
    }

    var canWrite: Bool {
        isConnected && !isBusy
    }

    var canSendText: Bool {
        canWrite && !keyboardText.isEmpty && keyboardText.utf8.count <= 64 * 1024
    }

    var canUseNotification: Bool {
        canWrite && !trimmedNotificationName.isEmpty
    }

    private var trimmedNotificationName: String {
        notificationName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(control: VPhoneGuestControl) {
        self.control = control
    }

    // MARK: - Read

    func refresh() async {
        guard activity == nil else { return }
        guard isConnected else {
            fail(
                String(
                    localized: "The guest is not connected. Wait for vphoned to start, then refresh.",
                    bundle: VPhoneLocalization.bundle
                )
            )
            return
        }
        activity = .reading
        defer { activity = nil }

        let category = volumeCategory.rawValue
        let brightnessTask = Task { @MainActor () -> Bool in
            do {
                self.apply(brightnessResult: try await self.control.call("display.brightness"))
                return true
            } catch {
                return false
            }
        }
        let rotationTask = Task { @MainActor () -> Bool in
            do {
                self.apply(rotationResult: try await self.control.call("display.rotation"))
                return true
            } catch {
                return false
            }
        }
        let volumeTask = Task { @MainActor () -> Bool in
            do {
                self.apply(volumeResult: try await self.control.call("audio.volume", params: ["category": category]))
                return true
            } catch {
                return false
            }
        }
        let lowPowerTask = Task { @MainActor () -> Bool in
            do {
                self.apply(lowPowerModeResult: try await self.control.call("power.low_power_mode"))
                return true
            } catch {
                return false
            }
        }
        // audio.state fails when no audio session is active; that is a readout, not a failure.
        let audioStateTask = Task { @MainActor in
            await self.readAudioState()
        }

        let succeeded = await [
            brightnessTask.value,
            rotationTask.value,
            volumeTask.value,
            lowPowerTask.value,
        ]
        await audioStateTask.value
        let failures = succeeded.filter { !$0 }.count

        if failures == succeeded.count {
            fail(
                String(
                    localized: "Unable to read the guest controls. Check the connection, then try again.",
                    bundle: VPhoneLocalization.bundle
                )
            )
        } else if failures > 0 {
            fail(
                String(
                    localized: "Unable to read some guest controls. Controls without a value are unavailable.",
                    bundle: VPhoneLocalization.bundle
                )
            )
        } else {
            status = nil
        }
    }

    private func readAudioState() async {
        do {
            try await apply(audioStateResult: control.call("audio.state"))
        } catch {
            activeAudioCategory = nil
            activeAudioVolume = nil
            activeAudioMuted = nil
            audioStateError = Self.guestMessage(error)
        }
    }

    // MARK: - Parse

    /// `display.brightness` → `{value, auto}`; `auto` is null when unknown.
    func apply(brightnessResult result: [String: Any]) {
        guestBrightness = result.double("value").map { min(max($0, 0), 1) }
        brightness = guestBrightness ?? 0
        autoBrightness = result.bool("auto")
    }

    /// `display.rotation` and `display.rotation_lock` → `{degrees, name, locked, device_orientation}`.
    func apply(rotationResult result: [String: Any]) {
        orientation = result.int("degrees").flatMap(VPhoneControlsOrientation.init(degrees:))
        rotationLocked = result.bool("locked")
    }

    /// `audio.volume` → `{volume, category}`; a negative volume means the category is unreadable.
    func apply(volumeResult result: [String: Any]) {
        if let category = result.string("category").flatMap(VPhoneControlsVolumeCategory.init(rawValue:)) {
            volumeCategory = category
        }
        guestVolume = result.double("volume").flatMap { $0 < 0 ? nil : min($0, 1) }
        volume = guestVolume ?? 0
    }

    /// `audio.state` → `{active_volume, active_category, active_muted}`. Also the
    /// shape `input.button` returns for volume-up, volume-down and mute.
    func apply(audioStateResult result: [String: Any]) {
        activeAudioCategory = result.string("active_category")
        activeAudioVolume = result.double("active_volume")
        activeAudioMuted = result.bool("active_muted")
        audioStateError = nil
    }

    /// `power.low_power_mode` → `{enabled, method}` (plus `changed` after a set).
    func apply(lowPowerModeResult result: [String: Any]) {
        lowPowerMode = result.bool("enabled")
    }

    // MARK: - Display

    func commitBrightness() async {
        let value = (brightness * 100).rounded() / 100
        guard value != guestBrightness else { return }
        await write(.brightness, method: "display.brightness", params: ["value": value]) { result in
            self.apply(brightnessResult: result)
            return String(
                localized: "Brightness set to \(VPhonePanelFormat.percent(self.guestBrightness)).",
                bundle: VPhoneLocalization.bundle
            )
        } revert: {
            self.brightness = self.guestBrightness ?? 0
        }
    }

    func setOrientation(_ target: VPhoneControlsOrientation) async {
        guard target != orientation else { return }
        let previous = orientation
        orientation = target
        await write(.orientation, method: "display.rotation", params: ["orientation": target.spec]) { result in
            self.apply(rotationResult: result)
            return String(localized: "Orientation set to \(target.title).", bundle: VPhoneLocalization.bundle)
        } revert: {
            self.orientation = previous
        }
    }

    func setRotationLocked(_ locked: Bool) async {
        let previous = rotationLocked
        rotationLocked = locked
        await write(.rotationLock, method: "display.rotation_lock", params: ["locked": locked]) { result in
            self.apply(rotationResult: result)
            return locked
                ? String(localized: "Rotation Lock is on.", bundle: VPhoneLocalization.bundle)
                : String(localized: "Rotation Lock is off.", bundle: VPhoneLocalization.bundle)
        } revert: {
            self.rotationLocked = previous
        }
    }

    // MARK: - Audio

    func commitVolume() async {
        let value = (volume * 100).rounded() / 100
        guard value != guestVolume else { return }
        let category = volumeCategory
        await write(
            .volume, method: "audio.volume", params: ["value": value, "category": category.rawValue]
        ) { result in
            self.apply(volumeResult: result)
            await self.readAudioState()
            return String(
                localized: "\(category.title) volume set to \(VPhonePanelFormat.percent(self.guestVolume)).",
                bundle: VPhoneLocalization.bundle
            )
        } revert: {
            self.volume = self.guestVolume ?? 0
        }
    }

    /// Switches the slider to another volume category and reads its level.
    func selectVolumeCategory(_ category: VPhoneControlsVolumeCategory) async {
        guard category != volumeCategory, !isBusy else { return }
        let previous = volumeCategory
        volumeCategory = category
        activity = .reading
        defer { activity = nil }
        do {
            try await apply(volumeResult: control.call("audio.volume", params: ["category": category.rawValue]))
            status = nil
        } catch {
            volumeCategory = previous
            fail(
                String(
                    localized: "Unable to read the \(category.title) volume. \(Self.guestMessage(error))",
                    bundle: VPhoneLocalization.bundle
                )
            )
        }
    }

    // MARK: - Power

    func setLowPowerMode(_ enabled: Bool) async {
        let previous = lowPowerMode
        lowPowerMode = enabled
        await write(.lowPowerMode, method: "power.low_power_mode", params: ["enabled": enabled]) { result in
            self.apply(lowPowerModeResult: result)
            return enabled
                ? String(localized: "Low Power Mode is on.", bundle: VPhoneLocalization.bundle)
                : String(localized: "Low Power Mode is off.", bundle: VPhoneLocalization.bundle)
        } revert: {
            self.lowPowerMode = previous
        }
    }

    // MARK: - Hardware Buttons

    func press(_ button: VPhoneControlsButton) async {
        guard canWrite else { return }
        activity = .pressing(button)
        do {
            let result = try await control.call("input.button", params: ["name": button.name])
            if button.isAudio {
                apply(audioStateResult: result)
                if let volume = try? await control.call("audio.volume", params: ["category": volumeCategory.rawValue]) {
                    apply(volumeResult: volume)
                }
            }
            activity = nil
            succeed(String(localized: "Pressed \(button.title).", bundle: VPhoneLocalization.bundle))
        } catch {
            activity = nil
            fail(
                String(
                    localized: "Unable to press \(button.title). \(Self.guestMessage(error))",
                    bundle: VPhoneLocalization.bundle
                )
            )
        }
    }

    // MARK: - Keyboard

    /// The `input.key` name for a key with the selected modifiers, such as `cmd+shift+left`.
    func keyName(_ key: VPhoneControlsKey) -> String {
        let prefix = VPhoneControlsModifier.allCases.filter(modifiers.contains).map(\.name)
        return (prefix + [key.name]).joined(separator: "+")
    }

    func send(_ key: VPhoneControlsKey) async {
        guard canWrite else { return }
        let name = keyName(key)
        activity = .sendingKey(name)
        do {
            _ = try await control.call("input.key", params: ["name": name])
            activity = nil
            succeed(String(localized: "Sent \(name).", bundle: VPhoneLocalization.bundle))
        } catch {
            activity = nil
            fail(
                String(
                    localized: "Unable to send \(name). \(Self.guestMessage(error))",
                    bundle: VPhoneLocalization.bundle
                )
            )
        }
    }

    /// Sends the text one character at a time, as a hardware keyboard would.
    func typeText() async {
        guard canSendText else { return }
        let text = keyboardText
        activity = .typing(text.count)
        do {
            let result = try await control.call("input.type", params: ["text": text, "delay_ms": 30])
            activity = nil
            succeed(
                String(
                    localized: "Typed \(result.int("sent") ?? text.count) characters.",
                    bundle: VPhoneLocalization.bundle
                )
            )
        } catch {
            activity = nil
            fail(
                String(
                    localized: "Unable to type the text. \(Self.guestMessage(error))",
                    bundle: VPhoneLocalization.bundle
                )
            )
        }
    }

    /// Inserts the whole text in one keyboard event.
    func pasteText() async {
        guard canSendText else { return }
        let text = keyboardText
        activity = .pasting
        do {
            let result = try await control.call("input.paste", params: ["text": text])
            activity = nil
            succeed(
                String(
                    localized: "Pasted \(result.int("sent") ?? text.count) characters.",
                    bundle: VPhoneLocalization.bundle
                )
            )
        } catch {
            activity = nil
            fail(
                String(
                    localized: "Unable to paste the text. \(Self.guestMessage(error))",
                    bundle: VPhoneLocalization.bundle
                )
            )
        }
    }

    // MARK: - Darwin Notification

    /// Posts the notification; with a state, the guest stores it first so
    /// observers read it through notify_get_state.
    func postNotification() async {
        guard canUseNotification else { return }
        let name = trimmedNotificationName
        let stateText = notificationState.trimmingCharacters(in: .whitespaces)
        guard stateText.isEmpty || UInt64(stateText) != nil else {
            fail(
                String(
                    localized: "The state must be a whole number from 0 to \(String(UInt64.max)).",
                    bundle: VPhoneLocalization.bundle
                )
            )
            return
        }
        var params: [String: Any] = ["name": name]
        if !stateText.isEmpty {
            // A decimal string keeps all 64 bits, which a JSON double does not.
            params["state"] = stateText
        }
        activity = .posting(name)
        do {
            _ = try await control.call("notify.post", params: params)
            activity = nil
            succeed(stateText.isEmpty
                ? String(localized: "Posted \(name).", bundle: VPhoneLocalization.bundle)
                : String(localized: "Posted \(name) with state \(stateText).", bundle: VPhoneLocalization.bundle))
        } catch {
            activity = nil
            fail(
                String(
                    localized: "Unable to post \(name). \(Self.guestMessage(error))",
                    bundle: VPhoneLocalization.bundle
                )
            )
        }
    }

    /// Reads the notification's current state into the state field.
    func readNotificationState() async {
        guard canUseNotification else { return }
        let name = trimmedNotificationName
        activity = .readingNotification(name)
        do {
            let result = try await control.call("notify.state", params: ["name": name])
            let state = (result["state"] as? NSNumber)?.stringValue ?? "0"
            notificationState = state
            activity = nil
            succeed(String(localized: "The state of \(name) is \(state).", bundle: VPhoneLocalization.bundle))
        } catch {
            activity = nil
            fail(
                String(
                    localized: "Unable to read \(name). \(Self.guestMessage(error))",
                    bundle: VPhoneLocalization.bundle
                )
            )
        }
    }

    // MARK: - Write

    /// Sends one setting, applies the guest's answer, and on failure restores
    /// the control from the guest (or from `revert` when the guest cannot answer).
    private func write(
        _ setting: VPhoneControlsSetting,
        method: String,
        params: [String: Any],
        apply: @MainActor ([String: Any]) async -> String,
        revert: @MainActor () -> Void,
    ) async {
        guard canWrite else {
            revert()
            return
        }
        activity = .setting(setting)
        do {
            let result = try await control.call(method, params: params)
            let message = await apply(result)
            activity = nil
            succeed(message)
        } catch {
            revert()
            let reason = Self.guestMessage(error)
            activity = nil
            await reread(setting)
            fail(String(localized: "Unable to set \(setting.title). \(reason)", bundle: VPhoneLocalization.bundle))
        }
    }

    private func reread(_ setting: VPhoneControlsSetting) async {
        do {
            switch setting {
            case .brightness:
                try await apply(brightnessResult: control.call("display.brightness"))
            case .orientation, .rotationLock:
                try await apply(rotationResult: control.call("display.rotation"))
            case .volume:
                try await apply(
                    volumeResult: control.call("audio.volume", params: ["category": volumeCategory.rawValue])
                )
            case .lowPowerMode:
                try await apply(lowPowerModeResult: control.call("power.low_power_mode"))
            }
        } catch {
            // The reverted local value stands.
        }
    }

    // MARK: - Status

    /// The guest's own error text, or what to do when there is none.
    static func guestMessage(_ error: Error) -> String {
        if case let VPhoneGuestControl.ControlError.guestError(message) = error, !message.isEmpty {
            let sentence = message.prefix(1).uppercased() + message.dropFirst()
            return sentence.hasSuffix(".") ? sentence : "\(sentence)."
        }
        return String(localized: "Check the connection, then try again.", bundle: VPhoneLocalization.bundle)
    }

    private func succeed(_ message: String) {
        status = VPhoneGuestToolStatus(message: message, isError: false)
    }

    private func fail(_ message: String) {
        status = VPhoneGuestToolStatus(message: message, isError: true)
    }
}
