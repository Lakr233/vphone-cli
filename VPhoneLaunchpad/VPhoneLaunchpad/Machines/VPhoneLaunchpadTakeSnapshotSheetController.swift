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
        onConfirm(nameField.text, noteField.text)
        dismissSheet()
    }.asDefault()

    override func viewDidLoad() {
        super.viewDidLoad()
        nameField.onChange = { [weak self] _ in self?.updateName() }
        let note = String(localized: "Note")
        noteField.textView.setAccessibilityLabel(note)
        noteField.onReturn = { [weak self] in self?.confirmButton.performClick(nil) }
        noteField.onCancel = { [weak self] in self?.dismissSheet() }
        let noteSection = VPhoneFormSection(
            [VPhoneFormRow(content: VPhoneStackView.horizontal(
                spacing: 16,
                alignment: .top,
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

/// Text in a place three lines tall, which scrolls when there is more of it. It
/// begins at the left, unlike a value: lines set to the right are hard to read.
/// Return is the sheet's default button and Option-Return a new line.
final class VPhoneLaunchpadNoteField: NSView, NSTextViewDelegate {
    private static let lines: CGFloat = 3

    var onReturn: () -> Void = {}
    var onCancel: () -> Void = {}
    let textView = NSTextView()
    private let placeholder: VPhoneLabel

    init(placeholder: String) {
        self.placeholder = VPhoneLabel(placeholder, .body.colored(.placeholderTextColor))
        super.init(frame: .zero)
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        textView.font = font
        textView.isRichText = false
        textView.allowsUndo = true
        // A note can hold a command, which stays as it was typed.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.drawsBackground = false
        textView.focusRingType = .none
        textView.isVerticallyResizable = true
        textView.autoresizingMask = .width
        // The inset of a label, as the placeholder has it.
        textView.textContainer?.lineFragmentPadding = 2
        textView.textContainerInset = .zero
        textView.setAccessibilityPlaceholderValue(placeholder)
        textView.delegate = self

        let scrollView = NSScrollView()
        scrollView.documentView = textView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        embed(scrollView)
        self.placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(self.placeholder)
        NSLayoutConstraint.activate([
            self.placeholder.topAnchor.constraint(equalTo: topAnchor),
            self.placeholder.leadingAnchor.constraint(equalTo: leadingAnchor),
        ])
        height(ceil(font.ascender - font.descender + font.leading) * Self.lines)
        flexibleWidth()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var text: String {
        textView.string
    }

    func textDidChange(_: Notification) {
        placeholder.isHidden = !textView.string.isEmpty
    }

    /// Return, Tab and Escape do in it what they do in the field over it.
    func textView(_: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(insertNewline): onReturn()
        case #selector(insertTab): window?.selectNextKeyView(nil)
        case #selector(insertBacktab): window?.selectPreviousKeyView(nil)
        case #selector(cancelOperation): onCancel()
        default: return false
        }
        return true
    }
}
