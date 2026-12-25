import AppKit
import VPhoneCoreKit
import VPhoneInterfaceKit

// MARK: - Session settings shared by the panel and vphone.sock

@MainActor
@Observable
final class VPhoneNetworkConditioner {
    @ObservationIgnored private weak var network: VPhoneUserspaceNetwork?
    private(set) var value = VPhoneNetworkCondition()
    @ObservationIgnored var onActivityChange: ((Bool) -> Void)?

    init(_ network: VPhoneUserspaceNetwork?) {
        self.network = network
        network?.setCondition(value)
    }

    /// Moves the settings to another network (or none). The value is kept for
    /// when a network comes back.
    func retarget(_ network: VPhoneUserspaceNetwork?) {
        self.network = network
        network?.setCondition(value)
    }

    var status: [String: Any] { value.status }

    @discardableResult
    func update(_ params: [String: Any]) -> Bool {
        guard let next = value.updating(params) else { return false }
        guard next != value else { return true }
        network?.setCondition(next)
        value = next
        onActivityChange?(next.enabled)
        return true
    }
}

// MARK: - Network Conditioner

final class VPhoneNetworkConditionerController: VPhoneGuestToolController {
    private let model: VPhoneNetworkConditioner

    init(model: VPhoneNetworkConditioner) {
        self.model = model
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let form = VPhoneFormView([
            VPhoneFormSection(
                footer: VPhoneLocalization.text("Applies only to this VM until restart. Zero Mbps means unlimited."),
                [
                    .toggle(VPhoneLocalization.text("Enable Network Conditioning"), enabledSwitch),
                    .toggle(VPhoneLocalization.text("Offline"), offlineSwitch),
                    VPhoneFormRow(VPhoneLocalization.text("Profile"), profilePopUp),
                ],
            ),
            makeSection("Bandwidth", [downloadField, uploadField]),
            makeSection("Latency", [inboundDelayField, outboundDelayField, jitterField]),
            makeSection("Packet Loss", [inboundLossField, outboundLossField]),
        ])
        for control in [enabledSwitch, offlineSwitch] {
            control.controlSize = .small
        }
        let content = VPhoneStackView.vertical(spacing: 0, [])
        content.addFullWidth(form)
        form.setContentHuggingPriority(.init(1), for: .vertical)
        content.addFullWidth(VPhoneDivider())
        content.addFullWidth(makeResetBar())
        install(content, showsStatusBar: false)
        observe { $0.updateForm() }
    }

    private func makeSection(_ title: String, _ fields: [VPhoneNetworkConditionerFieldView]) -> VPhoneFormSection {
        let stack = VPhoneStackView.vertical(spacing: 4, [])
        for (index, field) in fields.enumerated() {
            if index > 0 {
                stack.addFullWidth(VPhoneDivider(color: .quinaryLabelColor))
            }
            stack.addFullWidth(field)
        }
        return VPhoneFormSection(VPhoneLocalization.text(title), [VPhoneFormRow(content: stack)])
    }

    private func makeResetBar() -> NSView {
        let button = VPhoneButton(
            VPhoneLocalization.text("Reset"),
            symbol: "arrow.counterclockwise",
        ) { [model] in model.update(["reset": true]) }
        let bar = VPhoneBarView()
        let row = VPhoneStackView.horizontal(insets: NSEdgeInsets(all: 12), [button, VPhoneSpacer()])
        row.setHuggingPriority(.init(740), for: .vertical)
        bar.embed(row)
        return bar
    }

    // MARK: - Controls

    private lazy var enabledSwitch = VPhoneSwitch { [model] in model.update(["enabled": $0]) }
    private lazy var offlineSwitch = VPhoneSwitch { [model] in model.update(["offline": $0]) }

    private lazy var profilePopUp: VPhonePopUp<String> = {
        let presets = VPhoneNetworkCondition.presets.map { (value: $0.id, title: VPhoneLocalization.text($0.name)) }
        let popUp = VPhonePopUp(
            presets + [(value: "", title: ""), (value: "custom", title: VPhoneLocalization.text("Custom"))],
        ) { [model] in model.update(["profile": $0]) }
        // The line above Custom takes the place of an option, as the pop-up
        // finds a value by its place in the menu.
        popUp.menu?.removeItem(at: presets.count)
        popUp.menu?.insertItem(.separator(), at: presets.count)
        popUp.controlSize = .small
        popUp.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        return popUp
    }()

    private lazy var downloadField = makeField("Download", "download_mbps", "Mbps")
    private lazy var uploadField = makeField("Upload", "upload_mbps", "Mbps")
    private lazy var inboundDelayField = makeField("Inbound", "inbound_ms", "ms")
    private lazy var outboundDelayField = makeField("Outbound", "outbound_ms", "ms")
    private lazy var jitterField = makeField("Jitter", "jitter_ms", "ms")
    private lazy var inboundLossField = makeField("Inbound", "inbound_loss", "%")
    private lazy var outboundLossField = makeField("Outbound", "outbound_loss", "%")

    private func makeField(_ title: String, _ key: String, _ unit: String) -> VPhoneNetworkConditionerFieldView {
        VPhoneNetworkConditionerFieldView(VPhoneLocalization.text(title), unit: unit) { [weak self] number in
            if self?.model.update([key: number]) == false {
                self?.reportInvalidSetting()
            }
        }
    }

    private func updateForm() {
        let value = model.value
        enabledSwitch.isOn = value.enabled
        offlineSwitch.isOn = value.offline
        offlineSwitch.isEnabled = value.enabled
        profilePopUp.selected = value.profile
        downloadField.value = value.downloadMbps
        uploadField.value = value.uploadMbps
        inboundDelayField.value = value.inboundMS
        outboundDelayField.value = value.outboundMS
        jitterField.value = value.jitterMS
        inboundLossField.value = value.inboundLoss
        outboundLossField.value = value.outboundLoss
    }

    /// A turn later: a field reports as it loses the keyboard, in the middle
    /// of the click that took it, or of the window closing.
    private func reportInvalidSetting() {
        DispatchQueue.main.async { [weak self] in
            guard let window = self?.view.window, window.isVisible, window.attachedSheet == nil else { return }
            window.inform(
                VPhoneLocalization.text("Invalid network setting"),
                VPhoneLocalization.text("Use 0 or 0.001–10000 Mbps, 0–10000 ms, or 0–100% loss."),
                ok: VPhoneLocalization.text("OK"),
            )
        }
    }
}

// MARK: - Number Field

/// A title, a number and its unit. Incomplete decimal input stays here until
/// Return or focus loss.
private final class VPhoneNetworkConditionerFieldView: NSView {
    private let field: VPhoneTextField
    private let submit: @MainActor (Double) -> Void
    private var draft: String?

    init(_ title: String, unit: String, submit: @escaping @MainActor (Double) -> Void) {
        let size = NSFont.smallSystemFontSize
        field = VPhoneTextField(font: .monospacedDigitSystemFont(ofSize: size, weight: .regular))
        self.submit = submit
        super.init(frame: .zero)
        field.controlSize = .small
        field.alignment = .right
        field.width(100)
        field.setAccessibilityLabel(title + " (" + unit + ")")
        embed(VPhoneStackView.horizontal([
            VPhoneLabel(title, .system(size)),
            VPhoneSpacer(),
            field,
            VPhoneLabel(unit, .system(size, color: .secondaryLabelColor)).width(42),
        ]))
        field.onChange = { [weak self] in self?.draft = $0 }
        field.onSubmit = { [weak self] in
            self?.commit()
            self?.field.currentEditor()?.selectAll(nil)
        }
        field.onFocusChange = { [weak self] isFocused in
            if !isFocused {
                self?.commit()
            }
        }
        showValue()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// The number in use. A new one replaces what is being typed.
    var value = 0.0 {
        didSet {
            if value != oldValue {
                draft = nil
                showValue()
            }
        }
    }

    private func showValue() {
        field.text = value.formatted(.number.grouping(.never).precision(.fractionLength(0 ... 6)))
    }

    private func commit() {
        guard let draft else { return }
        self.draft = nil
        let raw = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let separator = Locale.current.decimalSeparator ?? "."
        let normalized = raw.replacingOccurrences(of: separator, with: ".")
        submit(Double(normalized) ?? .nan)
        // The number may be the one from before, or refused: then no change
        // of `value` replaces the draft.
        showValue()
    }
}
