import AppKit
import VPhoneInterfaceKit

/// The inspector for an import's row: what is being imported, how far it has
/// got, and a way to stop it.
final class VPhoneLaunchpadImportInspectorView: NSView {
    private let state = VPhoneLaunchpadMachineStateView(namesActivity: true)
    private let archive = VPhoneFormRow.value(String(localized: "Archive"))
    private let location = VPhoneFormRow.value(String(localized: "Location"))
    private let summary: VPhoneFormSection
    private let stopButton = VPhoneButton()

    init(model: VPhoneLaunchpadModel, item: VPhoneLaunchpadMachineLibrary.Import) {
        self.item = item
        summary = VPhoneFormSection([VPhoneFormRow(String(localized: "State"), state), archive, location])
        super.init(frame: .zero)
        stopButton.hasDestructiveAction = true
        stopButton.onPress = { [weak self, model] in
            if let self {
                model.machines.cancelImport(self.item.id)
            }
        }
        let stop = VPhoneFormSection(
            [VPhoneFormRow(content: VPhoneStackView.horizontal([stopButton, VPhoneSpacer()]))],
            footer: String(localized: "The machine appears in the list once its files are unpacked and checked. Stopping removes what was unpacked."),
        )
        embed(VPhoneFormView([summary, stop]))
        update()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var item: VPhoneLaunchpadMachineLibrary.Import {
        didSet { update() }
    }

    private func update() {
        summary.header = item.name
        state.show(item)
        archive.value = item.archive.lastPathComponent
        archive.help = VPhoneLaunchpadHostSetup.abbreviated(item.archive)
        location.value = VPhoneLaunchpadHostSetup.abbreviated(URL(fileURLWithPath: item.libraryRoot, isDirectory: true))
        stopButton.title = item.isWaiting ? String(localized: "Remove from Queue") : String(localized: "Stop Importing")
    }
}
