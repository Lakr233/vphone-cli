import AppKit
import VPhoneInterfaceKit

/// The HomePod section of the Controls window: SoundBoard's debug operations,
/// one at a time. The page that shows it runs `connect` each time
/// `isReachable` changes.
final class VPhoneHomePodDebugSectionView: VPhoneFormSection {
    private let model: VPhoneHomePodDebugModel

    init(control: VPhoneGuestControl) {
        model = VPhoneHomePodDebugModel(control: control)
        super.init(VPhoneLocalization.string("HomePod"), footerLines: 2)
        rows = [
            VPhoneFormRow(content: VPhoneStackView.horizontal([defaultsButton, VPhoneSpacer(), restartButton])),
            VPhoneFormRow(VPhoneLocalization.string("SoundBoard Debug Control"), operationPopUp),
            selectorRow,
            argumentList,
            VPhoneFormRow(content: VPhoneStackView.horizontal([reloadButton, VPhoneSpacer(), spinner, sendButton])),
        ]
        replyText.setLabel(VPhoneLocalization.string("SoundBoard Reply"))
        observe { $0.updateActions() }
        observe { $0.updateOperation() }
        observe { $0.updateReply() }
        observe { $0.message = $0.note }
        observeChange(of: { ShownOperation($0.model) }, initial: true) { section, _ in section.showArguments() }
    }

    // MARK: - Connection

    var isReachable: Bool {
        model.isReachable
    }

    func connect() async {
        await model.load()
    }

    // MARK: - Actions

    private lazy var defaultsButton = VPhoneButton(VPhoneLocalization.string("User Defaults…")) { [weak self] in
        self?.showUserDefaults()
    }

    private lazy var restartButton = VPhoneButton(VPhoneLocalization.string("Restart SoundBoard")) { [model] in
        Task { await model.restartSoundBoard() }
    }

    private lazy var reloadButton = VPhoneButton(VPhoneLocalization.string("Reload Controls")) { [model] in
        Task { await model.load() }
    }

    private let spinner = NSProgressIndicator.spinner(.small)
    private lazy var sendButton = VPhoneButton(VPhoneLocalization.string("Send Command")) { [model] in
        Task { await model.execute() }
    }

    private func updateActions() {
        defaultsButton.isEnabled = model.canCall
        restartButton.isEnabled = model.canCall && model.control.guestCapabilities.contains("service_kickstart")
        reloadButton.isEnabled = !model.isBusy && model.control.isConnected
        spinner.isHidden = !model.isBusy
        sendButton.isEnabled = model.canCall && model.selected?.available == true
    }

    private func showUserDefaults() {
        window?.present(VPhoneHomePodDefaultsController { [model] operation, arguments in
            try await model.control.call(
                "homepod.debug.call",
                params: ["operation": operation, "arguments": arguments],
            )
        })
    }

    // MARK: - Operation

    private lazy var operationPopUp = VPhoneHomePodOperationPopUp { [model] id in
        guard id != model.selectedID else { return }
        model.selectedID = id
        model.resetArguments()
    }

    private let selectorRow = VPhoneFormRow.value(
        VPhoneLocalization.string("Selector"), "—", .mono(color: .secondaryLabelColor),
    )
    /// As tall as the operation with the most arguments needs it.
    private let argumentList = VPhoneFormListView(visibleRows: 3)

    private func updateOperation() {
        operationPopUp.setGroups(model.groups)
        operationPopUp.selectedID = model.selectedID
        operationPopUp.isEnabled = !model.isBusy && !model.operations.isEmpty && model.control.isConnected
        selectorRow.value = model.selected?.id ?? "—"
        let isAnswered = model.selected.map { $0.reply != "none" } ?? false
        sendButton.title = isAnswered ? VPhoneLocalization.string("Read") : VPhoneLocalization.string("Send Command")
    }

    /// Made again for another operation, or for another catalog's version of
    /// it. The arguments' values are the rows' own to follow.
    private func showArguments() {
        argumentList.empty = model.selected == nil ? "" : VPhoneLocalization.string("No Arguments")
        argumentList.rows = model.selected.map { VPhoneHomePodArgumentRows(model: model).make(for: $0) } ?? []
    }

    /// What the rows of the arguments are made from.
    private struct ShownOperation: Equatable {
        let texts: [String]?
        let choices: [[String]]

        @MainActor
        init(_ model: VPhoneHomePodDebugModel) {
            texts = model.selected.map { operation in
                [operation.id] + operation.arguments.flatMap { [$0.name, $0.type, $0.help] }
            }
            choices = [model.animations, model.phases]
        }
    }

    /// What went wrong, what the operation does, and what to expect of it. What
    /// the catalog says about the arguments is behind the button at its end.
    private var note: VPhoneFormMessage {
        let operation = model.selected
        var texts = [model.error, operation?.help].compactMap(\.self)
        if operation?.available == false {
            texts.append(VPhoneLocalization.string("This operation's native signature is unavailable on the guest firmware."))
        } else if operation?.reply == "none" {
            texts.append(VPhoneLocalization.string("SoundBoard does not confirm this command."))
        }
        let arguments = (operation?.arguments ?? []).map { "\($0.name): \($0.help)" }
        var message = VPhoneFormMessage(
            texts.first ?? "",
            color: model.error == nil ? .secondaryLabelColor : .errorText,
        )
        message.note = texts.dropFirst().first
        if texts.count > 2 || !arguments.isEmpty {
            message.details = (texts + arguments).joined(separator: "\n")
        }
        return message
    }

    // MARK: - Reply

    /// The section under this one, with the last answer.
    private(set) lazy var replySection = VPhoneFormSection(
        VPhoneLocalization.string("SoundBoard Reply"),
        headerAccessory: copyButton,
        [VPhoneFormRow(content: replyText)],
    )

    private let replyText = VPhoneHomePodTextBox(editable: false, height: 160)
    private lazy var copyButton = VPhoneButton(VPhoneLocalization.string("Copy Reply")) { [model] in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(model.result, forType: .string)
    }.small()

    private func updateReply() {
        replyText.text = model.result.isEmpty ? "—" : model.result
        copyButton.isEnabled = !model.result.isEmpty
    }
}

private extension VPhoneHomePodDebugModel {
    var isReachable: Bool {
        control.isConnected && control.guestCapabilities.contains("homepod_debug")
    }

    var canCall: Bool {
        !isBusy && isReachable
    }
}

// MARK: - Operation Pop-up

/// The catalog's operations under the titles of their groups.
private final class VPhoneHomePodOperationPopUp: NSPopUpButton {
    private let onChange: @MainActor (String) -> Void
    private var contents: [[String]] = []

    init(onChange: @escaping @MainActor (String) -> Void) {
        self.onChange = onChange
        super.init(frame: .zero, pullsDown: false)
        autoenablesItems = false
        target = self
        action = #selector(change)
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
        VPhoneControlsFormRow.shrink(self)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func setGroups(_ groups: [VPhoneHomePodDebugModel.Group]) {
        let newContents = groups.map { [$0.id] + $0.operations.flatMap { [$0.id, $0.title] } }
        guard newContents != contents else { return }
        contents = newContents
        removeAllItems()
        for group in groups {
            menu?.addItem(.sectionHeader(title: group.id))
            for operation in group.operations {
                let item = NSMenuItem(title: operation.title, action: nil, keyEquivalent: "")
                item.representedObject = operation.id
                menu?.addItem(item)
            }
        }
    }

    /// Setting it does not call `onChange`.
    var selectedID: String {
        get { selectedItem?.representedObject as? String ?? "" }
        set {
            let index = indexOfItem(withRepresentedObject: newValue)
            if indexOfSelectedItem != index {
                selectItem(at: index)
            }
        }
    }

    @objc private func change() {
        onChange(selectedID)
    }
}

// MARK: - Arguments

/// The rows an operation's arguments are set in. The model keeps their texts
/// by name.
@MainActor
private struct VPhoneHomePodArgumentRows {
    typealias Argument = VPhoneHomePodDebugModel.Argument

    let model: VPhoneHomePodDebugModel

    func make(for operation: VPhoneHomePodDebugModel.Operation) -> [VPhoneFormRow] {
        operation.arguments.flatMap { argument -> [VPhoneFormRow] in
            switch argument.type {
            case _ where operation.id == "render:":
                // It takes both in one JSON object.
                [
                    makeChoice(VPhoneLocalization.string("Animation"), model.animations, "animation", initial: "setup", argument),
                    makeChoice(VPhoneLocalization.string("Phase"), model.phases, "phase", initial: "On", argument),
                ]
            case "bool":
                [makeSwitch(argument)]
            case "array", "dictionary", "button", "replay":
                [makeJSON(argument)]
            default:
                [makeText(argument)]
            }
        }
    }

    private func makeSwitch(_ argument: Argument) -> VPhoneFormRow {
        let control = VPhoneSwitch { [model] in model.values[argument.name] = $0 ? "true" : "false" }
        let row = VPhoneFormRow.toggle(argument.name, control, help: argument.help)
        row.observe { [model] _ in
            control.isOn = model.values[argument.name] == "true"
            control.isEnabled = model.canCall
        }
        return row
    }

    private func makeText(_ argument: Argument) -> VPhoneFormRow {
        let field = VPhoneTextField(
            look: .formRow,
            font: .monospacedSystemFont(ofSize: 11, weight: .regular),
        ) { [model] in model.values[argument.name] = $0 }
        let row = VPhoneFormRow(argument.name, field, help: argument.help)
        row.observe { [model] _ in
            field.text = model.values[argument.name] ?? ""
            field.isEnabled = model.canCall
        }
        return row
    }

    /// Takes the whole list; more text scrolls.
    private func makeJSON(_ argument: Argument) -> VPhoneFormRow {
        let box = VPhoneHomePodTextBox(editable: true, height: 90) { [model] in model.values[argument.name] = $0 }
        box.setLabel(argument.name)
        let line = VPhoneControlsFormRow.line(argument.name, [box])
        line.alignment = .top
        let row = VPhoneFormRow(content: line).help(argument.help)
        row.observe { [model] _ in
            box.text = model.values[argument.name] ?? ""
            box.isEditable = model.canCall
        }
        return row
    }

    private func makeChoice(
        _ title: String,
        _ choices: [String],
        _ key: String,
        initial: String,
        _ argument: Argument,
    ) -> VPhoneFormRow {
        let popUp = VPhonePopUp(choices.map { ($0, $0) }) { [model] choice in
            var options = Self.options(model.values[argument.name])
            options[key] = choice
            if let data = try? JSONSerialization.data(withJSONObject: options, options: [.sortedKeys]) {
                model.values[argument.name] = String(decoding: data, as: UTF8.self)
            }
        }
        VPhoneControlsFormRow.shrink(popUp)
        let row = VPhoneFormRow(title, popUp, help: argument.help)
        row.observe { [model] _ in
            popUp.selected = Self.options(model.values[argument.name])[key] ?? initial
            popUp.isEnabled = model.canCall
        }
        return row
    }

    private static func options(_ text: String?) -> [String: String] {
        (try? JSONSerialization.jsonObject(with: Data((text ?? "{}").utf8)) as? [String: String]) ?? [:]
    }
}

// MARK: - Text Box

/// Monospaced text in a scroller of a fixed height. What is typed wraps, and
/// what the guest answered keeps its lines.
private final class VPhoneHomePodTextBox: NSView {
    private let content: VPhoneTextView

    init(editable: Bool, height: CGFloat, onChange: @escaping @MainActor (String) -> Void = { _ in }) {
        content = VPhoneTextView(editable: editable, inset: .zero, drawsBackground: editable, onChange: onChange)
        super.init(frame: .zero)
        if editable {
            content.scrollView.borderType = .lineBorder
        } else {
            let unlimited = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            content.scrollView.hasHorizontalScroller = true
            content.textView.isHorizontallyResizable = true
            content.textView.maxSize = unlimited
            content.textView.textContainer?.widthTracksTextView = false
            content.textView.textContainer?.size = unlimited
        }
        embed(content)
        self.height(height)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var text: String {
        get { content.text }
        set { content.text = newValue }
    }

    var isEditable: Bool {
        get { content.textView.isEditable }
        set { content.textView.isEditable = newValue }
    }

    func setLabel(_ label: String) {
        content.textView.setAccessibilityLabel(label)
    }
}
