import AppKit
import VPhoneInterfaceKit

/// A new name for a machine, and for a clone whatever else it takes, in the
/// form sections of `options` under the name.
class VPhoneLaunchpadNameSheetController: VPhoneSheetController {
    /// The machine renamed or cloned. The new name stays in its library.
    private let machine: VPhoneLaunchpadMachinePath
    private let options: [VPhoneFormSection]
    private let onConfirm: (String) -> Void
    private let nameField: VPhoneTextField
    private let nameSection: VPhoneFormSection
    private let confirmButton: VPhoneButton

    /// - Parameters:
    ///   - title: the sheet's title, already localized.
    ///   - action: the confirm button's title, already localized.
    init(
        title: String,
        action: String,
        initial: String,
        machine: VPhoneLaunchpadMachinePath,
        options: [VPhoneFormSection] = [],
        onConfirm: @escaping (String) -> Void,
    ) {
        self.machine = machine
        self.options = options
        self.onConfirm = onConfirm
        let label = String(localized: "Name")
        nameField = VPhoneTextField(initial, look: .formRow)
        nameField.setAccessibilityLabel(label)
        nameSection = VPhoneFormSection(
            [VPhoneFormRow(content: VPhoneStackView.horizontal([VPhoneLabel(label).fixedWidth(), nameField]))],
            footer: String(localized: "Use letters, numbers, periods, hyphens, and underscores."),
            footerLines: 1,
        )
        confirmButton = VPhoneButton(action).asDefault()
        super.init(title: title, width: VPhoneLaunchpadSheetSize.width, keepsHeight: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        nameField.onChange = { [weak self] _ in self?.updateName() }
        confirmButton.onPress = { [weak self] in self?.confirm() }
        install(
            content: VPhoneFormView([nameSection] + options)
                .fittingContent(limit: VPhoneLaunchpadSheetSize.maximum - VPhoneLaunchpadSheetSize.chrome),
            actions: [
                VPhoneButton(String(localized: "Cancel")) { [weak self] in self?.dismissSheet() }.asCancel(),
                confirmButton,
            ],
        )
        updateName()
    }

    private func updateName() {
        let name = nameField.text
        let fitsLocation = VPhoneLaunchpadMachineLocations.socketPathFits(root: machine.libraryRoot, name: name)
        nameSection.message = fitsLocation ? nil : VPhoneFormMessage(
            String(localized: "The path is too long. Use a shorter name, or a location with a shorter path."),
            color: .errorText,
        )
        confirmButton.isEnabled = VPhoneLaunchpadNames.isValidMachineName(name) && name != machine.name && fitsLocation
    }

    private func confirm() {
        onConfirm(nameField.text)
        dismissSheet()
    }
}
