import AppKit
import VPhoneInterfaceKit

private extension VPhoneCellularRadio {
    var title: String {
        switch self {
        case .off: VPhoneLocalization.text("No SIM")
        case .wcdma: "3G (WCDMA)"
        case .lte: "LTE"
        case .nrnsa: "5G NSA"
        case .nr: "5G SA"
        }
    }
}

final class VPhoneCellularController: VPhoneGuestToolController {
    private let model: VPhoneCellularModel

    init(control: VPhoneGuestControl) {
        model = VPhoneCellularModel(control: control)
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let form = VPhoneFormView([
            VPhoneFormSection(
                [VPhoneFormRow.toggle(VPhoneLocalization.string("Enable Simulation"), enabledSwitch)],
                footer: VPhoneLocalization.string("Relaunch Settings to show or hide Cellular."),
            ),
            line1.section,
            line2.section,
            VPhoneFormSection(VPhoneLocalization.string("Cellular Services"), [
                VPhoneFormRow(VPhoneLocalization.text("Default Voice Line"), voicePopUp),
                VPhoneFormRow(VPhoneLocalization.text("Cellular Data"), dataPopUp),
                VPhoneFormRow(content: VPhoneStackView.horizontal([resetButton, VPhoneSpacer()])),
            ]),
        ])
        voicePopUp.setAccessibilityLabel(VPhoneLocalization.text("Default Voice Line"))
        dataPopUp.setAccessibilityLabel(VPhoneLocalization.text("Cellular Data"))
        let content = VPhoneStackView.vertical(spacing: 0, [])
        content.addFullWidth(form)
        form.setContentHuggingPriority(.init(1), for: .vertical)
        content.addFullWidth(VPhoneDivider())
        content.addFullWidth(makeSyncBar())
        install(content, showsStatusBar: false)

        observe { $0.updateForm() }
        observe { $0.updateSyncBar() }
        task(id: { [model] in model.control.isConnected }) { [model] in await model.run() }
    }

    // MARK: - Form

    private lazy var enabledSwitch = VPhoneSwitch { [weak self] in self?.change(\.enabled, to: $0) }

    private lazy var line1 = makeLine("Line 1", radio: \.first, power: \.firstOn, line: \.line1)
    private lazy var line2 = makeLine("Line 2", radio: \.second, power: \.secondOn, line: \.line2)

    private lazy var voicePopUp = VPhonePopUp<Int> { [weak self] in self?.change(\.voice, to: $0) }
    private lazy var dataPopUp = VPhonePopUp<Int> { [weak self] in self?.change(\.data, to: $0) }

    private lazy var resetButton = VPhoneButton(
        VPhoneLocalization.string("Reset"),
        symbol: "arrow.counterclockwise",
    ) { [weak self] in
        self?.model.reset()
        // After the drafts are the defaults, so that leaving a field commits
        // those and not what was typed.
        self?.view.window?.makeFirstResponder(nil)
    }

    private func makeLine(
        _ title: String,
        radio: WritableKeyPath<VPhoneCellularConfiguration, VPhoneCellularRadio>,
        power: WritableKeyPath<VPhoneCellularConfiguration, Bool>,
        line: ReferenceWritableKeyPath<VPhoneCellularModel, VPhoneCellularModel.CarrierDraft>,
    ) -> VPhoneCellularLine {
        let made = VPhoneCellularLine(VPhoneLocalization.text(title), radio: radio, power: power, draft: line)
        made.radioPopUp.onChange = { [weak self, weak field = made.carrierField] in
            // Without a SIM the carrier's field is turned off, and then it does not
            // say that it was left.
            if field?.currentEditor() != nil {
                self?.view.window?.makeFirstResponder(nil)
            }
            self?.change(radio, to: $0)
        }
        made.powerSwitch.onChange = { [weak self] in self?.change(power, to: $0) }
        made.carrierField.onChange = { [model] in model[keyPath: line].text = $0 }
        made.carrierField.onSubmit = { [weak self] in self?.view.window?.makeFirstResponder(nil) }
        made.carrierField.onFocusChange = { [model] isEditing in
            model[keyPath: line].isEditing = isEditing
            if !isEditing {
                model.commitCarriers()
            }
        }
        return made
    }

    private func change<Value>(_ key: WritableKeyPath<VPhoneCellularConfiguration, Value>, to value: Value) {
        model.change(key, to: value)
        // A change the model does not take would leave the control showing it.
        updateForm()
    }

    private func updateForm() {
        let configuration = model.currentConfiguration
        let isEnabled = model.control.isConnected && model.isLoaded
        enabledSwitch.isOn = configuration.enabled
        enabledSwitch.isEnabled = isEnabled
        for line in [line1, line2] {
            line.update(configuration, draft: model[keyPath: line.draft].text, isEnabled: isEnabled)
        }

        let registered = configuration.registered.map { index in
            (value: index, title: VPhoneLocalization.text(index == 1 ? "Line 1" : "Line 2"))
        }
        voicePopUp.setOptions(registered.isEmpty ? [(value: 0, title: VPhoneLocalization.text("None"))] : registered)
        voicePopUp.selected = configuration.voice
        voicePopUp.isEnabled = isEnabled && registered.count > 1
        dataPopUp.setOptions([(value: 0, title: VPhoneLocalization.text("Off"))] + registered)
        dataPopUp.selected = configuration.data
        dataPopUp.isEnabled = isEnabled && !registered.isEmpty
        resetButton.isEnabled = isEnabled
    }

    // MARK: - Sync Bar

    private let syncSpinner = NSProgressIndicator.spinner(.small)
    /// An error is the guest's own words, so it may take several lines.
    private let syncLabel = VPhoneLabel.wrapping("", .mono(VPhoneTextStyle.caption.font.pointSize), maxLines: 8)

    private lazy var retryButton = VPhoneButton(VPhoneLocalization.string("Retry")) { [model] in
        model.retry()
    }

    private func makeSyncBar() -> NSView {
        let bar = VPhoneBarView()
        let row = VPhoneStackView.horizontal(insets: NSEdgeInsets(all: 8), [syncSpinner, syncLabel, retryButton])
        row.setHuggingPriority(.init(740), for: .vertical)
        bar.embed(row)
        return bar
    }

    private func updateSyncBar() {
        let isConnected = model.control.isConnected
        let error = isConnected && !model.isSyncing ? model.error : nil
        syncSpinner.isHidden = !isConnected || !model.isSyncing
        retryButton.isHidden = error == nil
        syncLabel.textColor = error == nil ? .labelColor : .systemOrange
        if !isConnected {
            syncLabel.text = VPhoneLocalization.string("Guest not connected")
        } else if model.isSyncing {
            syncLabel.text = VPhoneLocalization.string("Syncing…")
        } else if let error {
            syncLabel.text = VPhoneLocalization.text(error)
        } else {
            syncLabel.text = model.isLoaded ? VPhoneLocalization.string("Synced") : ""
        }
        syncLabel.toolTip = error.map(VPhoneLocalization.text)
    }
}

// MARK: - Line

/// The controls of one line. Without a SIM only the first applies.
@MainActor
private final class VPhoneCellularLine {
    let radioPopUp = VPhonePopUp(VPhoneCellularRadio.allCases.map { ($0, $0.title) })
    let powerSwitch = VPhoneSwitch()
    let carrierField = VPhoneTextField(look: .formRow)
    let draft: ReferenceWritableKeyPath<VPhoneCellularModel, VPhoneCellularModel.CarrierDraft>
    let section: VPhoneFormSection

    private let radio: WritableKeyPath<VPhoneCellularConfiguration, VPhoneCellularRadio>
    private let power: WritableKeyPath<VPhoneCellularConfiguration, Bool>
    private let powerRow: VPhoneFormRow
    private let carrierRow: VPhoneFormRow

    init(
        _ title: String,
        radio: WritableKeyPath<VPhoneCellularConfiguration, VPhoneCellularRadio>,
        power: WritableKeyPath<VPhoneCellularConfiguration, Bool>,
        draft: ReferenceWritableKeyPath<VPhoneCellularModel, VPhoneCellularModel.CarrierDraft>,
    ) {
        self.radio = radio
        self.power = power
        self.draft = draft
        powerRow = .toggle(VPhoneLocalization.text("Turn On This Line"), powerSwitch)
        carrierRow = VPhoneFormRow(VPhoneLocalization.text("Carrier Name"), carrierField)
        section = VPhoneFormSection([VPhoneFormRow(title, radioPopUp), powerRow, carrierRow])
        radioPopUp.setAccessibilityLabel(title)
        carrierField.setAccessibilityLabel(VPhoneLocalization.text("Carrier Name"))
    }

    func update(_ configuration: VPhoneCellularConfiguration, draft: String, isEnabled: Bool) {
        let technology = configuration[keyPath: radio]
        let hasSIM = technology != .off
        radioPopUp.selected = technology
        radioPopUp.isEnabled = isEnabled
        // A row turns its control on with it, so the controls come after.
        powerRow.isEnabled = hasSIM
        carrierRow.isEnabled = hasSIM
        powerSwitch.isOn = hasSIM && configuration[keyPath: power]
        powerSwitch.isEnabled = hasSIM && isEnabled
        carrierField.text = hasSIM ? draft : "—"
        carrierField.isEnabled = hasSIM && isEnabled
    }
}

// MARK: - Model

/// The configuration the guest reports and the changes on their way to it.
/// Changes made while one is being sent wait and go out as one.
@MainActor
@Observable
private final class VPhoneCellularModel {
    /// A carrier name as typed; the configuration gets it when the field is
    /// left, and overwrites it only while nobody is typing.
    struct CarrierDraft {
        var text: String
        var isEditing = false
    }

    let control: VPhoneGuestControl
    var line1 = CarrierDraft(text: VPhoneCellularConfiguration.defaultCarrier1)
    var line2 = CarrierDraft(text: VPhoneCellularConfiguration.defaultCarrier2)

    private(set) var isLoaded = false {
        didSet {
            // The form is off without it, and a field that is turned off
            // gives up the keyboard without a word.
            if !isLoaded {
                line1.isEditing = false
                line2.isEditing = false
            }
        }
    }

    private(set) var isSyncing = false
    private(set) var error: String?

    private var configuration = VPhoneCellularConfiguration()
    private var inFlightConfiguration: VPhoneCellularConfiguration?
    private var pendingConfiguration: VPhoneCellularConfiguration?
    @ObservationIgnored private var stateToken: Int?
    /// Raised to disown the requests still on their way.
    @ObservationIgnored private var generation = 0

    init(control: VPhoneGuestControl) {
        self.control = control
    }

    var currentConfiguration: VPhoneCellularConfiguration {
        pendingConfiguration ?? inFlightConfiguration ?? configuration
    }

    // MARK: - Changes

    func change<Value>(_ key: WritableKeyPath<VPhoneCellularConfiguration, Value>, to value: Value) {
        save(flushingDrafts(into: currentConfiguration).changing(key, to: value))
    }

    func commitCarriers() {
        save(flushingDrafts(into: currentConfiguration))
    }

    func reset() {
        line1 = CarrierDraft(text: VPhoneCellularConfiguration.defaultCarrier1)
        line2 = CarrierDraft(text: VPhoneCellularConfiguration.defaultCarrier2)
        save(VPhoneCellularConfiguration.defaultConfiguration(enabled: currentConfiguration.enabled))
    }

    private func flushingDrafts(into base: VPhoneCellularConfiguration) -> VPhoneCellularConfiguration {
        var next = base
        next.carrier1 = VPhoneCellularConfiguration.sanitizedCarrierName(
            line1.text,
            fallback: base.carrier1.isEmpty ? VPhoneCellularConfiguration.defaultCarrier1 : base.carrier1,
        )
        next.carrier2 = VPhoneCellularConfiguration.sanitizedCarrierName(
            line2.text,
            fallback: base.carrier2.isEmpty ? VPhoneCellularConfiguration.defaultCarrier2 : base.carrier2,
        )
        showCarriers(of: next)
        return next
    }

    private func showCarriers(of configuration: VPhoneCellularConfiguration) {
        // The guest can take the SIM out of a line while its carrier is being typed,
        // and the field is then turned off without a word.
        if configuration.first == .off, line1.isEditing { line1.isEditing = false }
        if configuration.second == .off, line2.isEditing { line2.isEditing = false }
        if !line1.isEditing, line1.text != configuration.carrier1 {
            line1.text = configuration.carrier1
        }
        if !line2.isEditing, line2.text != configuration.carrier2 {
            line2.text = configuration.carrier2
        }
    }

    private func save(_ next: VPhoneCellularConfiguration) {
        guard isLoaded, stateToken != nil, next != currentConfiguration else { return }
        if isSyncing {
            pendingConfiguration = next
            return
        }
        generation += 1
        isSyncing = true
        inFlightConfiguration = next
        let request = generation
        Task { await sync(next, request: request) }
    }

    // MARK: - Sync

    /// Runs while the panel is open, again from the start each time the guest
    /// connects or goes away.
    func run() async {
        generation += 1
        isLoaded = false
        stateToken = nil
        isSyncing = false
        inFlightConfiguration = nil
        pendingConfiguration = nil
        guard control.isConnected else { return }
        await sync(nil, request: generation)
        // Settings can edit the lines while this panel stays open.
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            if isLoaded, !isSyncing, pendingConfiguration == nil {
                await sync(nil, request: generation, background: true)
            }
        }
    }

    func retry() {
        generation += 1
        let request = generation
        Task { await sync(nil, request: request) }
    }

    private func sync(_ next: VPhoneCellularConfiguration?, request: Int, background: Bool = false) async {
        guard generation == request else { return }
        if !background {
            isSyncing = true
            error = nil
        }
        var currentNext = next
        while true {
            guard generation == request else { return }
            do {
                var params = currentNext?.parameters ?? [:]
                if currentNext != nil { params["expected_state"] = stateToken }
                let result = try await control.call(currentNext == nil ? "cellular.get" : "cellular.set", params: params)
                guard generation == request else { return }
                guard result.bool("provider_running") == true else {
                    isLoaded = false
                    inFlightConfiguration = nil
                    pendingConfiguration = nil
                    if !background { isSyncing = false }
                    error = "Enable the Cellular Services patch and relaunch the guest app."
                    return
                }
                guard let token = result.int("state"), let value = Self.configuration(from: result) else {
                    throw VPhoneGuestControl.ControlError.protocolError("Invalid cellular configuration")
                }
                stateToken = token
                if configuration != value {
                    configuration = value
                    error = nil
                }
                isLoaded = true
                if !background, let queued = pendingConfiguration {
                    pendingConfiguration = nil
                    if queued != value {
                        inFlightConfiguration = queued
                        currentNext = queued
                        continue
                    }
                }
                inFlightConfiguration = nil
                showCarriers(of: value)
                if !background { isSyncing = false }
                return
            } catch {
                guard generation == request else { return }
                isLoaded = false
                inFlightConfiguration = nil
                pendingConfiguration = nil
                if currentNext != nil {
                    await sync(nil, request: request)
                    guard generation == request else { return }
                }
                if !background { isSyncing = false }
                self.error = String(describing: error)
                return
            }
        }
    }

    /// The configuration in a reply; nil when a field is missing or the data
    /// line is not one that is on.
    private static func configuration(from result: [String: Any]) -> VPhoneCellularConfiguration? {
        guard let enabled = result.bool("enabled"),
              let data = result.int("data_line"),
              let voice = result.int("voice_line"),
              let firstOn = result.bool("line1_enabled"),
              let secondOn = result.bool("line2_enabled"),
              let carrier1 = result.string("carrier1"),
              let carrier2 = result.string("carrier2"),
              let first = VPhoneCellularRadio(rawValue: result.string("line1") ?? ""),
              let second = VPhoneCellularRadio(rawValue: result.string("line2") ?? "")
        else { return nil }
        let value = VPhoneCellularConfiguration(
            enabled: enabled,
            first: first,
            second: second,
            data: data,
            voice: voice,
            firstOn: firstOn,
            secondOn: secondOn,
            carrier1: carrier1,
            carrier2: carrier2,
        )
        return data == 0 || value.registered.contains(data) ? value : nil
    }
}
