import AppKit
import VPhoneInterfaceKit

/// The HomePod section of the Controls window. The page that shows it runs
/// `connect` each time `isReachable` changes.
final class VPhoneHomePodDebugSectionView: NSView {
    private let model: VPhoneHomePodDebugModel

    init(control: VPhoneGuestControl) {
        model = VPhoneHomePodDebugModel(control: control)
        super.init(frame: .zero)
        embed(VPhoneFormSection(VPhoneLocalization.string("HomePod"), [
            VPhoneFormRow(content: VPhoneStackView.horizontal([defaultsButton, VPhoneSpacer(), restartButton])),
            VPhoneFormRow(VPhoneLocalization.string("SoundBoard Debug Control"), operationPopUp),
            editorRow,
            errorRow,
            replyRow,
            replyTextRow,
            copyRow,
            VPhoneFormRow(content: VPhoneStackView.horizontal([
                VPhoneLabel.wrapping(
                    VPhoneLocalization.string("Commands without a reply report submission. SoundBoard applies them asynchronously."),
                    .caption,
                ),
                reloadButton,
            ])),
        ]))
        observe { $0.updateActions() }
        observe { $0.updateOperations() }
        observe { $0.updateReply() }
        observeChange(of: { ShownOperation($0.model) }, initial: true) { view, _ in view.showEditor() }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    // MARK: - Connection

    var isReachable: Bool {
        model.control.isConnected && model.control.guestCapabilities.contains("homepod_debug")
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

    private func updateActions() {
        let canCall = !model.isBusy && isReachable
        defaultsButton.isEnabled = canCall
        restartButton.isEnabled = canCall && model.control.guestCapabilities.contains("service_kickstart")
        reloadButton.isEnabled = !model.isBusy && model.control.isConnected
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

    private let editor = VPhoneSwitcherView()
    private lazy var editorRow = VPhoneFormRow(content: editor)

    private func updateOperations() {
        operationPopUp.setGroups(model.groups)
        operationPopUp.selectedID = model.selectedID
        operationPopUp.isEnabled = !model.isBusy && !model.operations.isEmpty && model.control.isConnected
    }

    /// Made again for another operation, or for another catalog's version of
    /// it. The arguments' values are the editor's own to follow.
    private func showEditor() {
        editor.show(model.selected.map { VPhoneHomePodDebugOperationView(model: model, operation: $0) })
        editorRow.isHidden = model.selected == nil
    }

    /// What an operation's editor is built from.
    private struct ShownOperation: Equatable {
        let texts: [String]?
        let isAvailable: Bool?
        let choices: [[String]]

        @MainActor
        init(_ model: VPhoneHomePodDebugModel) {
            let operation = model.selected
            texts = operation.map { operation in
                [operation.id, operation.help, operation.reply]
                    + operation.arguments.flatMap { [$0.name, $0.type, $0.help] }
            }
            isAvailable = operation?.available
            choices = [model.animations, model.phases]
        }
    }

    // MARK: - Reply

    private let errorLabel = VPhoneLabel.wrapping(
        "",
        VPhoneTextStyle(font: .preferredFont(forTextStyle: .callout), color: .systemRed),
        selectable: true,
    )
    private lazy var errorRow = VPhoneFormRow(content: errorLabel)

    private lazy var replyDisclosure = makeReplyDisclosure()
    private lazy var replyRow = VPhoneFormRow(content: VPhoneStackView.horizontal(spacing: 4, [
        replyDisclosure, VPhoneLabel(VPhoneLocalization.string("SoundBoard Reply")), VPhoneSpacer(),
    ]))
    private let replyText = VPhoneHomePodTextBox(editable: false, wraps: false, heights: 80 ... 280)
    private lazy var replyTextRow = VPhoneFormRow(content: replyText)
    private lazy var copyButton = VPhoneButton(VPhoneLocalization.string("Copy Reply")) { [model] in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(model.result, forType: .string)
    }

    private lazy var copyRow = VPhoneFormRow(content: VPhoneStackView.horizontal([VPhoneSpacer(), copyButton]))

    private func makeReplyDisclosure() -> VPhoneCheckbox {
        let button = VPhoneCheckbox { [weak self] _ in self?.updateReply() }
        button.setButtonType(.pushOnPushOff)
        button.bezelStyle = .disclosure
        button.setAccessibilityLabel(VPhoneLocalization.string("SoundBoard Reply"))
        return button.fixedWidth()
    }

    private func updateReply() {
        errorLabel.text = model.error ?? ""
        errorRow.isHidden = model.error == nil
        let showsText = !model.result.isEmpty && replyDisclosure.isOn
        replyText.text = model.result
        replyRow.isHidden = model.result.isEmpty
        replyTextRow.isHidden = !showsText
        copyRow.isHidden = !showsText
        replyDisclosure.isEnabled = model.control.isConnected
        copyButton.isEnabled = model.control.isConnected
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

// MARK: - Operation

/// What an operation does, its arguments, and the button that sends it.
private final class VPhoneHomePodDebugOperationView: NSView {
    private let model: VPhoneHomePodDebugModel
    private let operation: VPhoneHomePodDebugModel.Operation
    private let argumentViews: [VPhoneHomePodDebugArgumentView]
    private let spinner = NSProgressIndicator.spinner(.small)
    private lazy var sendButton = VPhoneButton(
        operation.reply == "none" ? VPhoneLocalization.string("Send Command") : VPhoneLocalization.string("Read"),
    ) { [model] in Task { await model.execute() } }

    init(model: VPhoneHomePodDebugModel, operation: VPhoneHomePodDebugModel.Operation) {
        self.model = model
        self.operation = operation
        argumentViews = operation.arguments.map { argument in
            operation.id == "render:"
                ? VPhoneHomePodAnimationArgumentView(model: model, argument: argument)
                : VPhoneHomePodDebugArgumentView.make(model: model, argument: argument)
        }
        super.init(frame: .zero)
        let callout = VPhoneTextStyle(font: .preferredFont(forTextStyle: .callout), color: .secondaryLabelColor)
        let stack = VPhoneStackView.vertical(spacing: 8, [])
        stack.addFullWidth(VPhoneLabel.wrapping(operation.help, callout))
        stack.addFullWidth(VPhoneLabel.wrapping(operation.id, .mono(color: .secondaryLabelColor), selectable: true))
        for view in argumentViews {
            stack.addFullWidth(view)
        }
        if !operation.available {
            stack.addFullWidth(VPhoneLabel.wrapping(
                VPhoneLocalization.string("This operation's native signature is unavailable on the guest firmware."),
                .secondary,
            ))
        }
        stack.addFullWidth(VPhoneStackView.horizontal([VPhoneSpacer(), spinner, sendButton]))
        embed(stack)
        observe { $0.update() }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    private func update() {
        let control = model.control
        let isEnabled = !model.isBusy && control.isConnected && control.guestCapabilities.contains("homepod_debug")
        spinner.isHidden = !model.isBusy
        sendButton.isEnabled = isEnabled && operation.available
        for view in argumentViews {
            view.isEnabled = isEnabled
        }
    }
}

// MARK: - Arguments

/// The editor of one argument, whose text the model keeps by name.
private class VPhoneHomePodDebugArgumentView: NSView {
    let model: VPhoneHomePodDebugModel
    let argument: VPhoneHomePodDebugModel.Argument

    static func make(
        model: VPhoneHomePodDebugModel,
        argument: VPhoneHomePodDebugModel.Argument,
    ) -> VPhoneHomePodDebugArgumentView {
        switch argument.type {
        case "bool":
            VPhoneHomePodSwitchArgumentView(model: model, argument: argument)
        case "array", "dictionary", "button", "replay":
            VPhoneHomePodJSONArgumentView(model: model, argument: argument)
        default:
            VPhoneHomePodTextArgumentView(model: model, argument: argument)
        }
    }

    init(model: VPhoneHomePodDebugModel, argument: VPhoneHomePodDebugModel.Argument) {
        self.model = model
        self.argument = argument
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var isEnabled = true

    /// Lays the editor over the catalog's note on the argument.
    func install(_ views: [NSView]) {
        let stack = VPhoneStackView.vertical(spacing: 4, [])
        for view in views {
            stack.addFullWidth(view)
        }
        stack.addFullWidth(VPhoneLabel.wrapping(argument.help, .caption))
        embed(stack)
    }
}

private final class VPhoneHomePodSwitchArgumentView: VPhoneHomePodDebugArgumentView {
    private lazy var control = VPhoneSwitch { [model, name = argument.name] in
        model.values[name] = $0 ? "true" : "false"
    }

    override init(model: VPhoneHomePodDebugModel, argument: VPhoneHomePodDebugModel.Argument) {
        super.init(model: model, argument: argument)
        control.setAccessibilityLabel(argument.name)
        install([VPhoneControlsFormRow.line(argument.name, [VPhoneSpacer(), control])])
        observe { $0.control.isOn = $0.model.values[$0.argument.name] == "true" }
    }

    override var isEnabled: Bool {
        didSet { control.isEnabled = isEnabled }
    }
}

private final class VPhoneHomePodTextArgumentView: VPhoneHomePodDebugArgumentView {
    private lazy var field = VPhoneTextField(
        look: .formRow,
        font: .monospacedSystemFont(ofSize: 11, weight: .regular),
    ) { [model, name = argument.name] in model.values[name] = $0 }

    override init(model: VPhoneHomePodDebugModel, argument: VPhoneHomePodDebugModel.Argument) {
        super.init(model: model, argument: argument)
        field.setAccessibilityLabel(argument.name)
        install([VPhoneControlsFormRow.line(argument.name, [field])])
        observe { $0.field.text = $0.model.values[$0.argument.name] ?? "" }
    }

    override var isEnabled: Bool {
        didSet { field.isEnabled = isEnabled }
    }
}

private final class VPhoneHomePodJSONArgumentView: VPhoneHomePodDebugArgumentView {
    private lazy var box = VPhoneHomePodTextBox(
        editable: true,
        wraps: true,
        heights: 80 ... 180,
    ) { [model, name = argument.name] in model.values[name] = $0 }

    override init(model: VPhoneHomePodDebugModel, argument: VPhoneHomePodDebugModel.Argument) {
        super.init(model: model, argument: argument)
        box.setLabel(argument.name)
        install([VPhoneLabel(argument.name), box])
        observe { $0.box.text = $0.model.values[$0.argument.name] ?? "" }
    }

    override var isEnabled: Bool {
        didSet { box.isEditable = isEnabled }
    }
}

/// The animation and phase of `render:`, which takes both in one JSON object.
private final class VPhoneHomePodAnimationArgumentView: VPhoneHomePodDebugArgumentView {
    private lazy var animationPopUp = makePopUp(model.animations, "animation")
    private lazy var phasePopUp = makePopUp(model.phases, "phase")

    override init(model: VPhoneHomePodDebugModel, argument: VPhoneHomePodDebugModel.Argument) {
        super.init(model: model, argument: argument)
        let animation = VPhoneLocalization.string("Animation")
        let phase = VPhoneLocalization.string("Phase")
        animationPopUp.setAccessibilityLabel(animation)
        phasePopUp.setAccessibilityLabel(phase)
        let stack = VPhoneStackView.vertical(spacing: 8, [])
        stack.addFullWidth(VPhoneControlsFormRow.line(animation, [VPhoneSpacer(), animationPopUp]))
        stack.addFullWidth(VPhoneControlsFormRow.line(phase, [VPhoneSpacer(), phasePopUp]))
        embed(stack)
        observe { view in
            view.animationPopUp.selected = view.options["animation"] ?? "setup"
            view.phasePopUp.selected = view.options["phase"] ?? "On"
        }
    }

    override var isEnabled: Bool {
        didSet {
            animationPopUp.isEnabled = isEnabled
            phasePopUp.isEnabled = isEnabled
        }
    }

    private var options: [String: String] {
        let text = model.values[argument.name] ?? "{}"
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String]) ?? [:]
    }

    private func makePopUp(_ choices: [String], _ key: String) -> VPhonePopUp<String> {
        let popUp = VPhonePopUp(choices.map { ($0, $0) }) { [weak self] choice in
            guard let self else { return }
            var options = options
            options[key] = choice
            if let data = try? JSONSerialization.data(withJSONObject: options, options: [.sortedKeys]) {
                model.values[argument.name] = String(decoding: data, as: UTF8.self)
            }
        }
        VPhoneControlsFormRow.shrink(popUp)
        return popUp
    }
}

// MARK: - Text Box

/// Monospaced text in a scroller that is as tall as the text, within limits.
private final class VPhoneHomePodTextBox: NSView {
    private let content: VPhoneTextView
    private let wraps: Bool
    private let heights: ClosedRange<CGFloat>
    private lazy var height = heightAnchor.constraint(equalToConstant: heights.lowerBound)

    init(
        editable: Bool,
        wraps: Bool,
        heights: ClosedRange<CGFloat>,
        onChange: @escaping @MainActor (String) -> Void = { _ in },
    ) {
        self.wraps = wraps
        self.heights = heights
        content = VPhoneTextView(
            editable: editable,
            inset: editable ? NSSize(width: 0, height: 0) : NSSize(width: 8, height: 8),
            drawsBackground: editable,
        )
        super.init(frame: .zero)
        content.onChange = { [weak self] text in
            onChange(text)
            self?.fitHeight()
        }
        if editable {
            content.scrollView.borderType = .lineBorder
        }
        if !wraps {
            let unlimited = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            content.scrollView.hasHorizontalScroller = true
            content.textView.isHorizontallyResizable = true
            content.textView.maxSize = unlimited
            content.textView.textContainer?.widthTracksTextView = false
            content.textView.textContainer?.size = unlimited
        }
        embed(content)
        height.isActive = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var text: String {
        get { content.text }
        set {
            content.text = newValue
            fitHeight()
        }
    }

    var isEditable: Bool {
        get { content.textView.isEditable }
        set { content.textView.isEditable = newValue }
    }

    func setLabel(_ label: String) {
        content.textView.setAccessibilityLabel(label)
    }

    override func layout() {
        super.layout()
        fitHeight()
    }

    private func fitHeight() {
        guard let font = content.textView.font else { return }
        let inset = content.textView.textContainerInset
        let width = wraps ? bounds.width - inset.width * 2 - 12 : .greatestFiniteMagnitude
        let wanted = VPhoneControlsMultilineField.textHeight(content.text, font: font, width: width) + inset.height * 2
        let fitted = min(max(wanted, heights.lowerBound), heights.upperBound)
        if height.constant != fitted {
            height.constant = fitted
        }
    }
}
