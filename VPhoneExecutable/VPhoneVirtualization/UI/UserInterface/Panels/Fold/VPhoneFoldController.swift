import AppKit
import VPhoneInterfaceKit

/// The three-state fold control, the guest-side counterpart of Apple's
/// simulator fold chrome: one picker for the screen states, one sweep
/// setting, and the hinge state the guest answered with.
final class VPhoneFoldController: VPhoneGuestToolController {
    private let model: VPhoneFoldModel

    init(model: VPhoneFoldModel) {
        self.model = model
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        install(VPhoneFormView([
            VPhoneFormSection(VPhoneLocalization.string("Screen State"), [
                VPhoneFormRow(content: VPhoneStackView.horizontal([positionSegments, VPhoneSpacer()])),
                makeSliderRow(VPhoneLocalization.string("Hinge Angle"), angleSlider, from: "0°", to: "180°"),
                VPhoneFormRow(content: VPhoneStackView.horizontal([repeatButton, VPhoneSpacer()])),
            ]),
            VPhoneFormSection(VPhoneLocalization.string("Sweep"), [
                VPhoneFormRow(content: VPhoneStackView.horizontal([animateBox, VPhoneSpacer()])),
                profileRow,
                durationRow,
            ]),
            VPhoneFormSection(VPhoneLocalization.string("Hinge Sensor"), [
                angleRow,
                hingeStateRow,
                hingeServiceRow,
                sweepRow,
                .text(
                    VPhoneLocalization.string("Closed uses the cover screen. Book and Open use the inner screen. Screen changes apply while the device is running."),
                    .caption,
                ),
            ]),
        ]))
        positionSegments.setAccessibilityLabel(VPhoneLocalization.string("Screen State"))
        profileSegments.setAccessibilityLabel(VPhoneLocalization.string("Profile"))
        for (control, identifier) in [
            (positionSegments, "fold-position"),
            (angleSlider, "fold-angle"),
            (repeatButton, "fold-repeat"),
            (animateBox, "fold-animate"),
            (profileSegments, "fold-profile"),
            (durationSlider, "fold-duration"),
        ] as [(NSControl, String)] {
            control.setAccessibilityIdentifier(identifier)
        }

        observe { $0.updateScreenState() }
        observe { $0.updateSweep() }
        observe { $0.updateHingeSensor() }
        observe { controller in
            let model = controller.model
            controller.statusBar.update(
                isConnected: model.isConnected,
                activity: model.isSending ? VPhoneLocalization.string("Folding…") : nil,
                status: model.status,
            )
        }
        observeChange(of: { $0.model.control.foldAngle }) { controller, _ in controller.model.syncFromGuest() }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        model.syncFromGuest()
    }

    // MARK: - Screen State

    private lazy var positionSegments = VPhoneSegments(
        VPhoneFoldPosition.allCases.map { ($0, $0.title) },
    ) { [model] target in
        // A click on the segment that is already on also lands here.
        guard target != model.position else { return }
        model.position = target
        Task { await model.set(target) }
    }

    private lazy var angleSlider = VPhoneSlider(
        0 ... 180,
        step: 1,
        onChange: { [model] in model.angle = $0 },
        onCommit: { [model] target in Task { await model.setAngle(target) } },
    )

    private lazy var repeatButton = VPhoneButton(
        VPhoneLocalization.string("Sweep Again"),
        symbol: "arrow.triangle.2.circlepath",
    ) { [model] in Task { await model.set(model.position) } }

    private func updateScreenState() {
        positionSegments.selected = model.position
        angleSlider.value = model.angle
        repeatButton.title = model.animates
            ? VPhoneLocalization.string("Sweep Again")
            : VPhoneLocalization.string("Set Again")
        for control in [positionSegments, angleSlider, repeatButton] as [NSControl] {
            control.isEnabled = model.canFold
        }
    }

    // MARK: - Sweep

    private lazy var animateBox = VPhoneCheckbox(
        VPhoneLocalization.string("Animate the fold (sweep)"),
    ) { [model] in model.animates = $0 }

    private lazy var profileSegments = VPhoneSegments(
        VPhoneFoldProfile.allCases.map { ($0, $0.title) },
    ) { [model] in model.profile = $0 }

    private lazy var durationSlider = VPhoneSlider(
        0.5 ... 10,
        step: 0.5,
        onChange: { [model] in model.duration = $0 },
    )

    private lazy var profileRow = VPhoneFormRow(VPhoneLocalization.string("Profile"), profileSegments)
    private lazy var durationRow = makeSliderRow(
        VPhoneLocalization.string("Duration"),
        durationSlider,
        from: "0.5s",
        to: "10s",
    )

    private func updateSweep() {
        animateBox.isOn = model.animates
        profileSegments.selected = model.profile
        durationSlider.value = model.duration
        profileRow.isHidden = !model.animates
        durationRow.isHidden = !model.animates
        for control in [animateBox, profileSegments, durationSlider] as [NSControl] {
            control.isEnabled = model.isConnected
        }
    }

    // MARK: - Hinge Sensor

    private let angleRow = VPhoneFormRow.value(VPhoneLocalization.string("Angle"))
    private let hingeStateRow = VPhoneFormRow.value(VPhoneLocalization.string("Hinge State"))
    private let hingeServiceRow = VPhoneFormRow.value(VPhoneLocalization.string("Hinge Service"))
    private let sweepRow = VPhoneFormRow.value(VPhoneLocalization.string("Sweep"))

    private func updateHingeSensor() {
        let reply = model.reply
        show((reply?.angle ?? model.control.foldAngle).map { "\(Int($0.rounded()))°" }, in: angleRow)
        show(reply?.hinge.title, in: hingeStateRow)
        show(reply.map { serviceState($0) }, in: hingeServiceRow)
        show(
            reply?.sweepMilliseconds.map { milliseconds in
                milliseconds < 0 ? VPhoneLocalization.string("Guest default") : String(format: "%.1fs", milliseconds / 1000)
            },
            in: sweepRow,
        )
    }

    private func serviceState(_ reply: VPhoneFoldReply) -> String {
        if reply.providerRunning { return VPhoneLocalization.string("Running") }
        return reply.applied ? VPhoneLocalization.string("Not running") : VPhoneLocalization.string("Unavailable")
    }

    private func show(_ value: String?, in row: VPhoneFormValueRow) {
        row.value = value ?? "—"
        row.valueStyle = .mono(color: value == nil ? .secondaryLabelColor : .labelColor)
        row.help = row.value
    }

    // MARK: - Slider Row

    /// A title and a slider between its two ends.
    private func makeSliderRow(_ title: String, _ slider: VPhoneSlider, from low: String, to high: String) -> VPhoneFormRow {
        .slider(
            title,
            slider,
            before: VPhoneLabel(low, .caption).fixedWidth(),
            after: VPhoneLabel(high, .caption).fixedWidth(),
        )
    }
}
