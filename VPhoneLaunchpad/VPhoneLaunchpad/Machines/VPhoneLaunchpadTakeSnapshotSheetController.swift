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
        nameSection = VPhoneFormSection([VPhoneFormRow(content: VPhoneStackView.horizontal([
            VPhoneLabel(label).fixedWidth(), nameField,
        ]))])
        super.init(
            title: String(localized: "Take Snapshot of \(machine.name)"),
            width: VPhoneLaunchpadSheetSize.width,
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
            footer: String(localized: "The snapshot keeps the machine's disk, SEP storage and NVRAM as they are now. Its settings and Core Bundle are not part of it."),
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
        nameSection.footer = isTaken
            ? String(localized: "A snapshot with this name already exists.")
            : String(localized: "Use letters, numbers, periods, hyphens, and underscores.")
        nameSection.footerColor = isTaken ? .errorText : .secondaryLabelColor
        confirmButton.isEnabled = VPhoneLaunchpadNames.isValidMachineName(name) && !isTaken
    }
}

// MARK: - Note

/// A field two lines tall that grows to four as its text wraps, then
/// scrolls. Return is the sheet's default button and Option-Return a new line.
private final class VPhoneLaunchpadNoteField: NSTextField {
    private static let lines: ClosedRange<CGFloat> = 2 ... 4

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
        guard let cell, let font else { return super.intrinsicContentSize }
        let line = ceil(font.ascender - font.descender + font.leading)
        let width = bounds.width > 0 ? bounds.width : .greatestFiniteMagnitude
        let text = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height
        return NSSize(
            width: NSView.noIntrinsicMetric,
            height: min(max(text, line * Self.lines.lowerBound), line * Self.lines.upperBound),
        )
    }

    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        // Reading the value hands the cell the text being typed, which it
        // measures.
        _ = stringValue
        invalidateIntrinsicContentSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let isNewWidth = newSize.width != frame.width
        super.setFrameSize(newSize)
        if isNewWidth {
            invalidateIntrinsicContentSize()
        }
    }
}
