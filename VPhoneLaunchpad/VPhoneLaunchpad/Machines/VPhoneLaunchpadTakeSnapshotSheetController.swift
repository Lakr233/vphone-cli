import AppKit
import VPhoneInterfaceKit

/// A name for the new snapshot, by default the date and time, and an
/// optional note. Names follow the machine name rules.
final class VPhoneLaunchpadTakeSnapshotSheetController: VPhoneSheetController {
    /// The names already used, which a new snapshot cannot take.
    private let taken: Set<String>
    private let onConfirm: (_ name: String, _ note: String?) -> Void
    private let nameField: VPhoneTextField
    private let nameSection: VPhoneFormSection
    private let noteField = VPhoneLaunchpadNoteField(placeholder: String(localized: "Optional"))

    init(
        machine: VPhoneLaunchpadMachinePath,
        taken: Set<String>,
        onConfirm: @escaping (_ name: String, _ note: String?) -> Void,
    ) {
        self.taken = taken
        self.onConfirm = onConfirm
        let label = String(localized: "Name")
        nameField = VPhoneTextField(
            VPhoneLaunchpadMachineSnapshot.defaultName(at: Date(), taken: taken),
            look: .formRow,
        )
        nameField.setAccessibilityLabel(label)
        nameSection = VPhoneFormSection(
            [VPhoneFormRow(content: VPhoneStackView.horizontal([VPhoneLabel(label).fixedWidth(), nameField]))],
            footer: String(localized: "Use letters, numbers, periods, hyphens, and underscores."),
            footerLines: 1,
        )
        super.init(
            title: String(localized: "Take Snapshot of \(machine.name)"),
            width: VPhoneLaunchpadSheetSize.width,
            keepsHeight: true,
        )
    }

    private lazy var confirmButton = VPhoneButton(String(localized: "Take Snapshot")) { [weak self] in
        guard let self else { return }
        onConfirm(nameField.text, noteField.stringValue)
        dismissSheet()
    }.asDefault()

    override func viewDidLoad() {
        super.viewDidLoad()
        nameField.onChange = { [weak self] _ in self?.updateName() }
        let note = String(localized: "Note")
        noteField.setAccessibilityLabel(note)
        let noteSection = VPhoneFormSection(
            [VPhoneFormRow(content: VPhoneStackView.horizontal(
                alignment: .firstBaseline,
                [VPhoneLabel(note).fixedWidth(), noteField],
            ))],
            footer: String(localized: "The machine's settings and Core Bundle are not part of the snapshot."),
        )
        install(
            content: VPhoneFormView([nameSection, noteSection])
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
        let isTaken = taken.contains(name)
        nameSection.message = isTaken
            ? VPhoneFormMessage(String(localized: "A snapshot with this name already exists."), color: .errorText)
            : nil
        confirmButton.isEnabled = VPhoneLaunchpadNames.isValidMachineName(name) && !isTaken
    }
}

// MARK: - Note

/// A field three lines tall, which scrolls when its text needs more. Return is
/// the sheet's default button and Option-Return a new line.
private final class VPhoneLaunchpadNoteField: NSTextField {
    private static let lines: CGFloat = 3

    init(placeholder: String) {
        super.init(frame: .zero)
        font = .systemFont(ofSize: NSFont.systemFontSize)
        placeholderString = placeholder
        isEditable = true
        isSelectable = true
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        alignment = .right
        cell?.wraps = true
        cell?.isScrollable = false
        cell?.usesSingleLineMode = false
        lineBreakMode = .byWordWrapping
        flexibleWidth()
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override var intrinsicContentSize: NSSize {
        guard let font else { return super.intrinsicContentSize }
        let line = ceil(font.ascender - font.descender + font.leading)
        return NSSize(width: NSView.noIntrinsicMetric, height: line * Self.lines)
    }
}
