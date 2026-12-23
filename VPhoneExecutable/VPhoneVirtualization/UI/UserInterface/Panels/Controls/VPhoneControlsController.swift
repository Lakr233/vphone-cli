import AppKit
import VPhoneInterfaceKit

final class VPhoneControlsController: VPhoneGuestToolController {
    private let model: VPhoneControlsModel
    /// Sections of one kind of guest, which is settled before the VM starts.
    private let distanceSection: VPhoneHomeViewDistanceSectionView?
    private let homePodSection: VPhoneHomePodDebugSectionView?

    init(model: VPhoneControlsModel) {
        self.model = model
        let control = model.control
        distanceSection = control.isHomeViewGuest ? VPhoneHomeViewDistanceSectionView(control: control) : nil
        homePodSection = control.isHomePodGuest ? VPhoneHomePodDebugSectionView(control: control) : nil
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let sections: [NSView?] = [
            makeDisplaySection(),
            distanceSection,
            makeAudioSection(),
            homePodSection,
            homePodSection?.replySection,
            makePowerSection(),
            makeButtonsSection(),
            makeKeyboardSection(),
            makeNotificationSection(),
        ]
        install(VPhoneFormView(sections.compactMap(\.self)))

        observe { $0.updateDisplay() }
        observe { $0.updateAudio() }
        observe { $0.updatePowerAndButtons() }
        observe { $0.updateKeyboardText() }
        observe { $0.updateKeys() }
        observe { $0.updateNotification() }
        observe { controller in
            let model = controller.model
            controller.refreshItem.isEnabled = !model.isBusy
            controller.statusBar.update(
                isConnected: model.isConnected,
                activity: model.activity?.title,
                status: model.status,
            )
        }

        task(id: { [model] in model.control.isConnected }) { [model] in
            if model.control.isConnected {
                await model.refresh()
            }
        }
        if let distanceSection {
            task(id: { [weak distanceSection] in distanceSection?.isReachable }) { [weak distanceSection] in
                await distanceSection?.connect()
            }
        }
        if let homePodSection {
            task(id: { [weak homePodSection] in homePodSection?.isReachable }) { [weak homePodSection] in
                await homePodSection?.connect()
            }
        }
    }

    // MARK: - Toolbar

    private lazy var refreshItem = VPhoneToolbarItem.button(
        "refresh",
        VPhoneLocalization.string("Refresh"),
        symbol: "arrow.clockwise",
        help: VPhoneLocalization.string("Read the guest's current values again (⌘R)"),
    ) { [model] in Task { await model.refresh() } }

    override func makeToolbar() -> VPhoneToolbar? {
        VPhoneToolbar(identifier: "vphone-panel-controls", [refreshItem])
    }

    override var shortcuts: [VPhoneShortcut] {
        [
            VPhoneShortcut("r", isEnabled: !model.isBusy) { [model] in
                Task { await model.refresh() }
            },
            VPhoneShortcut(VPhoneShortcut.returnKey, isEnabled: model.canSendText) { [model] in
                Task { await model.typeText() }
            },
        ]
    }

    // MARK: - Display

    private lazy var brightnessSlider = VPhoneSlider(0 ... 1) { [model] in
        model.brightness = $0
    } onCommit: { [model] value in
        // An answer from the guest may have changed the model while the knob
        // was held; what was let go is what is written.
        model.brightness = value
        Task { await model.commitBrightness() }
    }

    private let brightnessLabel = VPhoneControlsController.makeValueLabel()
    private let autoBrightnessLabel = VPhoneControlsController.makeValueLabel()
    private lazy var orientationPopUp = VPhonePopUp<VPhoneControlsOrientation?> { [model] orientation in
        guard let orientation else { return }
        Task { await model.setOrientation(orientation) }
    }

    private lazy var rotationLockSwitch = VPhoneSwitch { [model] locked in
        Task { await model.setRotationLocked(locked) }
    }

    private func makeDisplaySection() -> VPhoneFormSection {
        VPhoneControlsFormRow.shrink(orientationPopUp)
        return VPhoneFormSection(VPhoneLocalization.string("Display"), [
            .slider(VPhoneLocalization.string("Brightness"), brightnessSlider, after: brightnessLabel),
            VPhoneFormRow(VPhoneLocalization.string("Auto-Brightness"), autoBrightnessLabel),
            VPhoneFormRow(
                VPhoneLocalization.string("Orientation"),
                orientationPopUp,
                help: VPhoneLocalization.string("Rotate the guest interface"),
            ),
            VPhoneFormRow.toggle(
                VPhoneLocalization.string("Rotation Lock"),
                rotationLockSwitch,
                help: VPhoneLocalization.string("Keep the guest interface from rotating with the device"),
            ),
        ])
    }

    private func updateDisplay() {
        let canWrite = model.canWrite
        brightnessSlider.isEnabled = canWrite && model.guestBrightness != nil
        brightnessSlider.value = model.brightness
        // The slider's own value: while it is held it does not take the model's.
        brightnessLabel.text = model.guestBrightness == nil ? "—" : VPhonePanelFormat.percent(brightnessSlider.value)
        autoBrightnessLabel.text = onOff(model.autoBrightness)

        var orientations: [(value: VPhoneControlsOrientation?, title: String)] = VPhoneControlsOrientation.allCases
            .map { ($0, $0.title) }
        if model.orientation == nil {
            orientations.insert((nil, VPhoneLocalization.string("Unknown")), at: 0)
        }
        orientationPopUp.setOptions(orientations)
        orientationPopUp.selected = .some(model.orientation)
        orientationPopUp.isEnabled = canWrite && model.orientation != nil

        rotationLockSwitch.isOn = model.rotationLocked ?? false
        rotationLockSwitch.isEnabled = canWrite && model.rotationLocked != nil
    }

    // MARK: - Audio

    private lazy var categoryPopUp = VPhonePopUp(
        VPhoneControlsVolumeCategory.allCases.map { ($0, $0.title) },
    ) { [weak self, model] category in
        Task {
            await model.selectVolumeCategory(category)
            // A choice the model turned down while busy changes nothing that
            // would be observed, so the pop-up is put back here.
            self?.updateAudio()
        }
    }

    private lazy var volumeSlider = VPhoneSlider(0 ... 1) { [model] in
        model.volume = $0
    } onCommit: { [model] value in
        model.volume = value
        Task { await model.commitVolume() }
    }

    private let volumeLabel = VPhoneControlsController.makeValueLabel()
    private let sessionLabel = VPhoneLabel("", .mono(), truncation: .byTruncatingMiddle)

    private func makeAudioSection() -> VPhoneFormSection {
        VPhoneControlsFormRow.shrink(categoryPopUp)
        return VPhoneFormSection(VPhoneLocalization.string("Audio"), [
            VPhoneFormRow(
                VPhoneLocalization.string("Category"),
                categoryPopUp,
                help: VPhoneLocalization.string("Choose which volume the slider below reads and sets"),
            ),
            .slider(VPhoneLocalization.string("Volume"), volumeSlider, after: volumeLabel),
            VPhoneFormRow(VPhoneLocalization.string("Active Session"), sessionLabel),
        ])
    }

    private func updateAudio() {
        categoryPopUp.selected = model.volumeCategory
        categoryPopUp.isEnabled = model.canWrite
        volumeSlider.isEnabled = model.canWrite && model.guestVolume != nil
        volumeSlider.value = model.volume
        volumeLabel.text = model.guestVolume == nil ? "—" : VPhonePanelFormat.percent(volumeSlider.value)

        if let error = model.audioStateError {
            sessionLabel.text = error
            sessionLabel.textColor = .secondaryLabelColor
            sessionLabel.toolTip = error
        } else if let category = model.activeAudioCategory {
            sessionLabel.text = activeSession(category)
            sessionLabel.textColor = .labelColor
            sessionLabel.toolTip = sessionLabel.text
        } else {
            sessionLabel.text = "—"
            sessionLabel.textColor = .secondaryLabelColor
            sessionLabel.toolTip = nil
        }
    }

    private func activeSession(_ category: String) -> String {
        let name = category.isEmpty ? VPhoneLocalization.string("None") : category
        let level = VPhonePanelFormat.percent(model.activeAudioVolume)
        if model.activeAudioMuted == true {
            return VPhoneLocalization.string("\(name), \(level), muted")
        }
        return VPhoneLocalization.string("\(name), \(level)")
    }

    // MARK: - Power

    private lazy var lowPowerSwitch = VPhoneSwitch { [model] enabled in
        Task { await model.setLowPowerMode(enabled) }
    }

    private func makePowerSection() -> VPhoneFormSection {
        VPhoneFormSection(VPhoneLocalization.string("Power"), [
            VPhoneFormRow.toggle(
                VPhoneLocalization.string("Low Power Mode"),
                lowPowerSwitch,
                help: VPhoneLocalization.string("Turn Low Power Mode on or off"),
            ),
        ])
    }

    private func updatePowerAndButtons() {
        let canWrite = model.canWrite
        lowPowerSwitch.isOn = model.lowPowerMode ?? false
        lowPowerSwitch.isEnabled = canWrite && model.lowPowerMode != nil
        for button in hardwareButtons {
            button.isEnabled = canWrite
        }
    }

    // MARK: - Hardware Buttons

    private lazy var hardwareButtons = VPhoneControlsButton.allCases.map { button in
        VPhoneButton(button.title, symbol: button.systemImage, help: button.help) { [model] in
            Task { await model.press(button) }
        }
    }

    /// Home, Lock and Wake over the three audio buttons.
    private func makeButtonsSection() -> VPhoneFormSection {
        VPhoneFormSection(VPhoneLocalization.string("Hardware Buttons"), [
            Self.makeEvenRow(Array(hardwareButtons.prefix(3))),
            Self.makeEvenRow(Array(hardwareButtons.dropFirst(3))),
        ])
    }

    // MARK: - Keyboard

    private lazy var textField = VPhoneControlsMultilineField(
        lines: 3 ... 6,
        label: VPhoneLocalization.string("Text"),
        placeholder: VPhoneLocalization.string("Text to send to the guest"),
        font: Self.monoFont,
    ) { [model] in model.keyboardText = $0 }

    private let countLabel = VPhoneLabel("", .mono(color: .secondaryLabelColor))
    private lazy var pasteButton = VPhoneButton(
        VPhoneLocalization.string("Paste"),
        help: VPhoneLocalization.string("Insert the whole text at once"),
    ) { [model] in Task { await model.pasteText() } }
    private lazy var typeButton = VPhoneButton(
        String(localized: "keyboard.type", defaultValue: "Type", bundle: VPhoneLocalization.bundle),
        help: VPhoneLocalization.string("Type the text one character at a time (⌘↩)"),
    ) { [model] in Task { await model.typeText() } }

    private lazy var keyButtons = VPhoneControlsKey.allCases.map { key in
        let button = VPhoneButton(key.isArrow ? "" : key.title, symbol: key.systemImage) { [model] in
            Task { await model.send(key) }
        }
        button.setAccessibilityLabel(key.title)
        return (key: key, button: button)
    }

    private lazy var modifierButtons = VPhoneControlsModifier.allCases.map { modifier in
        let button = VPhoneCheckbox(modifier.symbol, pushes: true, help: modifier.help) { [model] isOn in
            if isOn {
                model.modifiers.insert(modifier)
            } else {
                model.modifiers.remove(modifier)
            }
        }
        return (modifier: modifier, button: button)
    }

    private func makeKeyboardSection() -> VPhoneFormSection {
        let arrows: [NSView] = keyButtons.filter(\.key.isArrow).map(\.button)
        return VPhoneFormSection(VPhoneLocalization.string("Keyboard"), [
            VPhoneFormRow(content: textField),
            VPhoneFormRow(content: VPhoneStackView.horizontal([
                countLabel, VPhoneSpacer(minLength: 8), pasteButton, typeButton,
            ])),
            Self.makeEvenRow(keyButtons.filter { !$0.key.isArrow }.map(\.button)),
            VPhoneFormRow(content: VPhoneStackView.horizontal(
                arrows + [VPhoneSpacer(minLength: 8)] + modifierButtons.map(\.button),
            )),
        ])
    }

    private func updateKeyboardText() {
        let count = model.keyboardText.count
        textField.text = model.keyboardText
        textField.isEnabled = model.isConnected
        countLabel.text = count == 1
            ? VPhoneLocalization.string("1 character")
            : VPhoneLocalization.string("\(count) characters")
        pasteButton.isEnabled = model.canSendText
        typeButton.isEnabled = model.canSendText
    }

    private func updateKeys() {
        for (key, button) in keyButtons {
            button.toolTip = VPhoneLocalization.string("Send \(model.keyName(key)) to the guest")
            button.isEnabled = model.canWrite
        }
        for (modifier, button) in modifierButtons {
            button.isOn = model.modifiers.contains(modifier)
            button.isEnabled = model.isConnected
        }
    }

    // MARK: - Darwin Notification

    private lazy var nameField = VPhoneTextField(
        placeholder: "com.apple.springboard.lockcomplete",
        look: .formRow,
        font: Self.monoFont,
    ) { [model] in model.notificationName = $0 }

    private lazy var presetsButton = VPhoneMenuButton(
        VPhoneLocalization.string("Presets"),
        help: VPhoneLocalization.string("Choose a notification name the system posts or observes"),
    ) { [model] in
        Array(VPhoneControlsNotification.presets.map { group in
            group.map { name in VPhoneMenuItem(name) { model.notificationName = name } }
        }.joined(separator: [NSMenuItem.separator()]))
    }

    private lazy var stateField = VPhoneTextField(
        placeholder: VPhoneLocalization.string("None"),
        look: .formRow,
        font: Self.monoFont,
    ) { [model] in model.notificationState = $0 }

    private lazy var readStateButton = VPhoneButton(
        VPhoneLocalization.string("Read State"),
        help: VPhoneLocalization.string("Read the notification's current state from the guest"),
    ) { [model] in Task { await model.readNotificationState() } }
    private lazy var postButton = VPhoneButton(
        VPhoneLocalization.string("Post"),
        help: VPhoneLocalization.string("Post the notification in the guest"),
    ) { [model] in Task { await model.postNotification() } }

    private func makeNotificationSection() -> VPhoneFormSection {
        let name = VPhoneLocalization.string("Name")
        let state = VPhoneLocalization.string("State")
        nameField.setAccessibilityLabel(name)
        stateField.setAccessibilityLabel(state)
        return VPhoneFormSection(VPhoneLocalization.string("Darwin Notification"), [
            VPhoneControlsFormRow.filling(name, [nameField, presetsButton]),
            VPhoneControlsFormRow.filling(
                state,
                [stateField],
                help: VPhoneLocalization.string("A UInt64 the guest stores before posting, read by observers through notify_get_state. Leave empty to post without a state."),
            ),
            VPhoneFormRow(content: VPhoneStackView.horizontal([
                VPhoneSpacer(minLength: 8), readStateButton, postButton,
            ])),
        ])
    }

    private func updateNotification() {
        nameField.text = model.notificationName
        stateField.text = model.notificationState
        nameField.isEnabled = model.isConnected
        presetsButton.isEnabled = model.isConnected
        stateField.isEnabled = model.isConnected
        readStateButton.isEnabled = model.canUseNotification
        postButton.isEnabled = model.canUseNotification
    }

    // MARK: - Pieces

    private static let monoFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)

    /// A readout at the trailing edge, wide enough that a slider beside it
    /// does not move as the digits change.
    private static func makeValueLabel() -> VPhoneLabel {
        let label = VPhoneLabel("—", .mono(color: .secondaryLabelColor))
        label.alignment = .right
        label.minWidth(36)
        return label.fixedWidth()
    }

    /// Buttons of one width across the row, until a title needs more than its
    /// share. One with no room left is cut short; it does not widen the window.
    private static func makeEvenRow(_ buttons: [VPhoneButton]) -> VPhoneFormRow {
        let row = VPhoneFormRow(content: VPhoneStackView.horizontal(buttons))
        for button in buttons {
            button.lineBreakMode = .byTruncatingTail
            button.flexibleWidth()
            button.setContentCompressionResistancePriority(.init(450), for: .horizontal)
            let even = button.widthAnchor.constraint(equalTo: buttons[0].widthAnchor)
            even.priority = .init(400)
            even.isActive = true
        }
        return row
    }

    private func onOff(_ value: Bool?) -> String {
        switch value {
        case true?: VPhoneLocalization.string("On")
        case false?: VPhoneLocalization.string("Off")
        case nil: "—"
        }
    }
}
