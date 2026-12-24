import AppKit
import VPhoneInterfaceKit

/// The Viewing Distance section of the Controls window, for a HomeView guest.
/// The page that shows it runs `connect` each time `isReachable` changes.
final class VPhoneHomeViewDistanceSectionView: VPhoneFormSection {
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

    init(control: VPhoneGuestControl) {
        self.control = control
        model = VPhoneHomeViewDistanceModel { method, params in
            try await control.call(method, params: params)
        }
        super.init(VPhoneLocalization.string("Viewing Distance"), footerLines: 2)
        VPhoneControlsFormRow.shrink(modePopUp)
        rows = [
            currentRow,
            VPhoneFormRow(VPhoneLocalization.string("Simulated Distance"), modePopUp),
            VPhoneFormRow(content: VPhoneStackView.horizontal([applyButton, VPhoneSpacer(), refreshButton])),
        ]
        observe { $0.update() }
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
        let canApply = isConnected && model.isAvailable && !model.isBusy
        currentRow.value = model.mode?.title ?? VPhoneLocalization.string("Unknown")
        modePopUp.selected = model.selection
        modePopUp.isEnabled = canApply
        applyButton.title = model.selection == .automatic
            ? VPhoneLocalization.string("Reset Environment Simulation")
            : VPhoneLocalization.string("Apply")
        applyButton.isEnabled = canApply
        refreshButton.isEnabled = isConnected && !model.isBusy
        message = note
    }

    /// What went wrong, else what to know before the button is pressed.
    private var note: VPhoneFormMessage {
        if let error = model.error {
            return VPhoneFormMessage(error, color: .errorText)
        }
        if control.isConnected, !isReachable {
            return VPhoneFormMessage(VPhoneLocalization.string("This guest environment does not support distance simulation."))
        }
        return VPhoneFormMessage(
            model.selection == .automatic
                ? VPhoneLocalization.string("Resets all native environment simulation overrides, including persona, display style, detail, and backlight.")
                : VPhoneLocalization.string("Apps can defer lower detail until you switch away."),
        )
    }
}
