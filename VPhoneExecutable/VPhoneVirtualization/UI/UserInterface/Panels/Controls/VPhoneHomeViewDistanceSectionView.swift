import AppKit
import VPhoneInterfaceKit

/// The Viewing Distance section of the Controls window, for a HomeView guest.
/// The page that shows it runs `connect` each time `isReachable` changes.
final class VPhoneHomeViewDistanceSectionView: NSView {
    private let control: VPhoneGuestControl
    private let model: VPhoneHomeViewDistanceModel

    private let currentRow = VPhoneFormRow.value(VPhoneLocalization.string("Current"))
    private lazy var modePopUp = VPhonePopUp(
        VPhoneHomeViewDistanceModel.Mode.allCases.map { ($0, $0.title) },
    ) { [model] in model.selection = $0 }
    private lazy var applyButton = VPhoneButton { [model] in Task { await model.apply() } }
    private lazy var refreshButton = VPhoneButton(VPhoneLocalization.string("Refresh")) { [model] in
        Task { await model.refresh() }
    }

    private let explanationLabel = VPhoneLabel.wrapping("", .caption)
    private let errorLabel = VPhoneLabel.wrapping(
        "",
        VPhoneTextStyle(font: .preferredFont(forTextStyle: .callout), color: .systemRed),
        selectable: true,
    )
    private lazy var errorRow = VPhoneFormRow(content: errorLabel)
    private let unsupportedRow = VPhoneFormRow.text(
        VPhoneLocalization.string("This guest environment does not support distance simulation."),
        .caption,
    )

    init(control: VPhoneGuestControl) {
        self.control = control
        model = VPhoneHomeViewDistanceModel { method, params in
            try await control.call(method, params: params)
        }
        super.init(frame: .zero)
        VPhoneControlsFormRow.shrink(modePopUp)
        embed(VPhoneFormSection(VPhoneLocalization.string("Viewing Distance"), [
            currentRow,
            VPhoneFormRow(VPhoneLocalization.string("Simulated Distance"), modePopUp),
            VPhoneFormRow(content: VPhoneStackView.horizontal([applyButton, VPhoneSpacer(), refreshButton])),
            VPhoneFormRow(content: explanationLabel),
            errorRow,
            unsupportedRow,
        ]))
        observe { $0.update() }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    // MARK: - Connection

    var isReachable: Bool {
        control.isConnected && control.guestCapabilities.contains("homeview_distance")
    }

    func connect() async {
        if isReachable {
            await model.refresh()
        } else {
            model.disconnected()
        }
    }

    // MARK: - Content

    private func update() {
        let isConnected = control.isConnected
        let isAutomatic = model.selection == .automatic
        let canApply = isConnected && model.isAvailable && !model.isBusy
        currentRow.value = model.mode?.title ?? VPhoneLocalization.string("Unknown")
        modePopUp.selected = model.selection
        modePopUp.isEnabled = canApply
        applyButton.title = isAutomatic
            ? VPhoneLocalization.string("Reset Environment Simulation")
            : VPhoneLocalization.string("Apply")
        applyButton.isEnabled = canApply
        refreshButton.isEnabled = isConnected && !model.isBusy
        explanationLabel.text = isAutomatic
            ? String(
                localized: "Resets all native environment simulation overrides, including persona, display style, detail, and backlight.",
                bundle: VPhoneLocalization.bundle,
                comment: "Explains HomeView distance simulation and the native app policy that defers lower detail until the app moves into the background.",
            )
            : String(
                localized: "Changes HomeView’s detail level. Apps can defer lower detail until you switch away. Some screens use a fixed detail level.",
                bundle: VPhoneLocalization.bundle,
                comment: "Explains HomeView distance simulation and the native app policy that defers lower detail until the app moves into the background.",
            )
        errorLabel.text = model.error ?? ""
        errorRow.isHidden = model.error == nil
        unsupportedRow.isHidden = !isConnected || isReachable
    }
}
