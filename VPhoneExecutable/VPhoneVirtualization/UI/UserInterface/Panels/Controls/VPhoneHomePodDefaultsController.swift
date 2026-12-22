import AppKit
import VPhoneInterfaceKit

/// SoundBoard's user defaults: a searched list beside the editor of the one
/// selected. A sheet with a header and a footer of its own.
final class VPhoneHomePodDefaultsController: VPhoneSheetController {
    private static let size = NSSize(width: 760, height: 600)

    private let model: VPhoneHomePodDefaultsModel

    init(call: @escaping VPhoneHomePodDefaultsModel.Call) {
        model = VPhoneHomePodDefaultsModel(call: call)
        super.init(title: VPhoneLocalization.string("HomePod User Defaults"), width: Self.size.width)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let stack = VPhoneStackView.vertical(spacing: 0, [])
        let split = VPhoneSplitView(sideBySide: true, [
            .init(VPhoneHomePodDefaultsListView(model: model), min: 240, max: 400),
            .init(detail, min: 380, ideal: 380),
        ])
        for part in [makeHeader(), VPhoneDivider(), split, VPhoneDivider(), makeFooter()] {
            stack.addFullWidth(part)
        }
        split.setContentHuggingPriority(.init(1), for: .vertical)
        view.embed(stack)
        view.width(Self.size.width)
        view.height(Self.size.height)

        observe { $0.updateHeader() }
        observe { $0.updateFooter() }
        observe { controller in
            let hasLoaded = controller.model.hasLoaded
            controller.empty.set(
                hasLoaded
                    ? VPhoneLocalization.string("No Matching Defaults")
                    : VPhoneLocalization.string("User Defaults"),
                symbol: "slider.horizontal.3",
                message: hasLoaded
                    ? VPhoneLocalization.string("Change the search or filter to browse other defaults.")
                    : VPhoneLocalization.string("Reading defaults from SoundBoard…"),
            )
        }
        // The kind is part of it, as it decides the editor's control.
        observeChange(
            of: { controller in controller.model.selected.map { [$0.id, $0.kind.rawValue] } },
            initial: true,
        ) { controller, _ in controller.showDetail() }
        task { [model] in await model.load() }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        view.window?.initialFirstResponder = searchField
    }

    // MARK: - Header

    private let spinner = NSProgressIndicator.spinner(.small)
    private lazy var refreshButton = VPhoneButton(
        VPhoneLocalization.string("Refresh"),
        symbol: "arrow.clockwise",
        help: VPhoneLocalization.string("Read current values and metadata. Unsaved edits are preserved."),
    ) { [model] in Task { await model.load() } }

    private lazy var searchField = VPhoneTextField(
        placeholder: VPhoneLocalization.string("Search names and descriptions"),
    ) { [model] in model.searchText = $0 }

    private lazy var overridesCheckbox = VPhoneCheckbox(
        VPhoneLocalization.string("Overrides Only"),
    ) { [model] in model.overridesOnly = $0 }

    private func makeHeader() -> NSView {
        let header = VPhoneStackView.vertical(spacing: 12, insets: NSEdgeInsets(all: 16), [])
        header.addFullWidth(VPhoneStackView.horizontal([
            VPhoneLabel(title ?? "", .headline), VPhoneSpacer(), spinner, refreshButton,
        ]))
        header.addFullWidth(VPhoneStackView.horizontal(spacing: 16, [searchField, overridesCheckbox]))
        overridesCheckbox.fixedWidth()
        header.setHuggingPriority(.init(740), for: .vertical)
        return header
    }

    private func updateHeader() {
        spinner.isHidden = !model.isBusy
        refreshButton.isEnabled = !model.isBusy
        searchField.text = model.searchText
        overridesCheckbox.isOn = model.overridesOnly
    }

    // MARK: - Detail

    private let detail = VPhoneSwitcherView()
    private let empty = VPhoneEmptyStateView()

    private func showDetail() {
        if let entry = model.selected {
            detail.show(VPhoneHomePodDefaultEditorView(model: model, entry: entry))
        } else {
            detail.show(empty)
        }
    }

    // MARK: - Footer

    private let countLabel = VPhoneLabel("", .caption)
    private let statusLabel = VPhoneLabel.wrapping("", selectable: true)
    private lazy var doneButton = VPhoneButton(VPhoneLocalization.string("Done")) { [weak self] in
        self?.finish()
    }.asCancel()

    private func makeFooter() -> NSView {
        let texts = VPhoneStackView.vertical(spacing: 4, [])
        texts.addFullWidth(countLabel)
        texts.addFullWidth(statusLabel)
        texts.setContentHuggingPriority(.init(1), for: .horizontal)
        let footer = VPhoneStackView.horizontal(spacing: 16, insets: NSEdgeInsets(all: 16), [texts, doneButton])
        // Under the button's hold on its height: this pulls at each of the views
        // beside each other, and they differ in height.
        footer.setHuggingPriority(.init(700), for: .vertical)
        return footer
    }

    private func updateFooter() {
        let visible = model.visibleEntries.count
        let total = model.entries.count
        countLabel.text = VPhoneLocalization.string(
            "\(visible) of \(total) defaults · \(model.pendingCount) unsaved changes",
        )
        statusLabel.text = model.error ?? model.status ?? ""
        statusLabel.textColor = model.error == nil ? .secondaryLabelColor : .systemRed
        statusLabel.isHidden = statusLabel.text.isEmpty
        doneButton.isEnabled = !model.isBusy
    }

    private func finish() {
        guard model.pendingCount > 0 else {
            dismissSheet()
            return
        }
        view.window?.confirm(
            VPhoneLocalization.string("Discard unsaved changes?"),
            action: VPhoneLocalization.string("Discard Changes"),
            isDestructive: true,
            cancel: VPhoneLocalization.string("Cancel"),
        ) { [weak self] in self?.dismissSheet() }
    }
}

// MARK: - List

/// The defaults by name, each over its value. A name may take two lines, so
/// the rows differ in height.
private final class VPhoneHomePodDefaultsListView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let model: VPhoneHomePodDefaultsModel
    private let tableView = NSTableView()
    private let spinner = NSProgressIndicator.spinner()
    private var entries: [VPhoneHomePodUserDefault] = []
    private var isUpdating = false

    init(model: VPhoneHomePodDefaultsModel) {
        self.model = model
        super.init(frame: .zero)
        let column = NSTableColumn(identifier: .init("default"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .inset
        tableView.usesAutomaticRowHeights = true
        tableView.rowHeight = 47
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityLabel(VPhoneLocalization.string("HomePod user defaults"))
        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        embed(scroll)
        embedCentered(spinner)
        observe { $0.update() }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    private func update() {
        let newEntries = model.visibleEntries
        let drafts = model.drafts
        let sameRows = newEntries.map(\.id) == entries.map(\.id)
        entries = newEntries
        isUpdating = true
        if sameRows {
            tableView.enumerateAvailableRowViews { rowView, row in
                guard entries.indices.contains(row) else { return }
                (rowView.view(atColumn: 0) as? VPhoneHomePodDefaultCell)?.update(
                    entries[row],
                    hasDraft: drafts[entries[row].id] != nil,
                )
            }
        } else {
            tableView.reloadData()
        }
        let selected = entries.firstIndex { $0.id == model.selectedID }
        tableView.selectRowIndexes(selected.map { IndexSet(integer: $0) } ?? [], byExtendingSelection: false)
        isUpdating = false
        spinner.isHidden = model.hasLoaded || !model.isBusy
    }

    func numberOfRows(in _: NSTableView) -> Int {
        entries.count
    }

    func tableView(_ tableView: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
        guard entries.indices.contains(row) else { return nil }
        let cell = tableView.makeView(withIdentifier: VPhoneHomePodDefaultCell.identifier, owner: nil)
            as? VPhoneHomePodDefaultCell ?? VPhoneHomePodDefaultCell()
        cell.update(entries[row], hasDraft: model.drafts[entries[row].id] != nil)
        return cell
    }

    func tableViewSelectionDidChange(_: Notification) {
        guard !isUpdating else { return }
        let row = tableView.selectedRow
        model.selectedID = entries.indices.contains(row) ? entries[row].id : nil
    }
}

private final class VPhoneHomePodDefaultCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("default")

    private let nameLabel = VPhoneLabel.wrapping("", .mono(NSFont.systemFontSize), maxLines: 2)
    private let valueLabel = VPhoneLabel("", .caption, truncation: .byTruncatingMiddle)
    private let markLabel = VPhoneLabel("", .caption)

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        markLabel.fixedWidth()
        let stack = VPhoneStackView.vertical(spacing: 4, [])
        stack.addFullWidth(nameLabel)
        stack.addFullWidth(VPhoneStackView.horizontal([valueLabel, VPhoneSpacer(), markLabel]))
        embed(stack, insets: NSEdgeInsets(horizontal: 0, vertical: 7))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func update(_ entry: VPhoneHomePodUserDefault, hasDraft: Bool) {
        nameLabel.text = entry.id
        valueLabel.text = entry.currentValue.isEmpty ? "\"\"" : entry.currentValue
        markLabel.text = hasDraft
            ? VPhoneLocalization.string("Edited")
            : entry.isModified ? VPhoneLocalization.string("Override") : ""
        markLabel.isHidden = markLabel.text.isEmpty
    }

    /// The text turns light while the row is selected in the accent color.
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet {
            let isEmphasized = backgroundStyle == .emphasized
            nameLabel.textColor = isEmphasized ? .alternateSelectedControlTextColor : .labelColor
            for label in [valueLabel, markLabel] {
                label.textColor = isEmphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
            }
        }
    }
}

// MARK: - Editor

/// One default: what it is, its value to edit, and its metadata.
private final class VPhoneHomePodDefaultEditorView: NSView {
    private let model: VPhoneHomePodDefaultsModel
    /// As last read from the guest; the identity never changes.
    private var entry: VPhoneHomePodUserDefault

    private let descriptionLabel = VPhoneLabel.wrapping("", .secondary, selectable: true)
    private lazy var reinitRow = VPhoneFormRow(content: VPhoneIconLabel(
        icon: VPhoneSymbolView("arrow.clockwise", size: 12, color: .secondaryLabelColor),
        label: VPhoneLabel.wrapping(
            VPhoneLocalization.string("Requires reinitialization; restart SoundBoard after applying this change."),
            VPhoneTextStyle(font: .preferredFont(forTextStyle: .callout), color: .secondaryLabelColor),
        ),
    ))

    private lazy var valueSwitch = VPhoneSwitch { [weak self] in self?.edit($0 ? "1" : "0") }
    private lazy var numberField: VPhoneTextField = {
        let field = VPhoneTextField(look: .formRow, font: Self.monoFont) { [weak self] in self?.edit($0) }
        field.onFocusChange = { [weak self] isFocused in
            if let self, !isFocused {
                numberField.text = model.text(for: entry)
            }
        }
        return field
    }()

    private lazy var stringField = VPhoneControlsMultilineField(
        lines: 1 ... 6,
        label: VPhoneLocalization.string("Value"),
        font: Self.monoFont,
        alignment: .right,
    ) { [weak self] in self?.edit($0) }

    private let unsupportedLabel = VPhoneLabel.wrapping("", selectable: true)

    private let errorLabel = VPhoneLabel.wrapping(
        "",
        VPhoneTextStyle(font: .preferredFont(forTextStyle: .callout), color: .systemRed),
    )
    private lazy var errorRow = VPhoneFormRow(content: errorLabel)
    private lazy var saveButton = VPhoneButton(VPhoneLocalization.string("Save")) { [weak self] in
        guard let self else { return }
        Task { [model, entry] in await model.save(entry) }
    }

    private lazy var discardButton = VPhoneButton(VPhoneLocalization.string("Discard Edit")) { [weak self] in
        guard let self else { return }
        model.discard(entry)
    }

    private lazy var resetButton = VPhoneButton(
        VPhoneLocalization.string("Reset to Default"),
        help: VPhoneLocalization.string("Remove this setting's override in SoundBoard."),
    ) { [weak self] in
        guard let self else { return }
        Task { [model, entry] in await model.reset(entry) }
    }

    private let typeRow = VPhoneHomePodMetadataRow("Type")
    private let currentRow = VPhoneHomePodMetadataRow("Current Value")
    private let defaultRow = VPhoneHomePodMetadataRow("Default Value")
    private let minimumRow = VPhoneHomePodMetadataRow("Minimum")
    private let maximumRow = VPhoneHomePodMetadataRow("Maximum")
    private let overrideRow = VPhoneHomePodMetadataRow("Stored Override")

    private static let monoFont = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)

    init(model: VPhoneHomePodDefaultsModel, entry: VPhoneHomePodUserDefault) {
        self.model = model
        self.entry = entry
        super.init(frame: .zero)
        embed(VPhoneFormView([
            VPhoneFormSection([
                VPhoneFormRow(content: VPhoneLabel.wrapping(
                    entry.id,
                    .mono(NSFont.systemFontSize, weight: .bold),
                    selectable: true,
                )),
                VPhoneFormRow(content: descriptionLabel),
                reinitRow,
            ]),
            VPhoneFormSection(VPhoneLocalization.string("Value"), [
                makeValueRow(),
                errorRow,
                VPhoneFormRow(content: VPhoneStackView.horizontal([
                    saveButton, discardButton, VPhoneSpacer(), resetButton,
                ])),
            ]),
            VPhoneFormSection(VPhoneLocalization.string("Metadata"), [
                typeRow.row, currentRow.row, defaultRow.row, minimumRow.row, maximumRow.row, overrideRow.row,
            ]),
        ]))
        observe { $0.update() }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    private func makeValueRow() -> VPhoneFormRow {
        let value = VPhoneLocalization.string("Value")
        switch entry.kind {
        case .bool:
            return .toggle(VPhoneLocalization.string("Enabled"), valueSwitch)
        case .int, .float:
            numberField.setAccessibilityLabel(value)
            return VPhoneControlsFormRow.filling(value, [numberField])
        case .string:
            return VPhoneControlsFormRow.filling(value, [stringField])
        case .unsupported:
            let stack = VPhoneStackView.vertical([])
            stack.addFullWidth(unsupportedLabel)
            stack.addFullWidth(VPhoneLabel.wrapping(
                VPhoneLocalization.string("This value type is available for browsing only."),
                .secondary,
            ))
            return VPhoneFormRow(content: stack)
        }
    }

    private func edit(_ text: String) {
        model.edit(entry, text: text)
    }

    private func update() {
        if let current = model.entries.first(where: { $0.id == entry.id }) {
            entry = current
        }
        descriptionLabel.text = entry.description
        reinitRow.isHidden = !entry.requiresReinit

        let text = model.text(for: entry)
        valueSwitch.isOn = text == "1"
        // "1." on the way to "1.5" is still 1, which the model gives back as "1".
        if numberField.currentEditor() == nil || !entry.isSameValue(numberField.text, text) {
            numberField.text = text
        }
        stringField.text = text
        unsupportedLabel.text = text
        for control in [valueSwitch, numberField, stringField] as [NSControl] {
            control.isEnabled = !model.isBusy
        }

        let error = model.validationError(for: entry)
        errorLabel.text = error ?? ""
        errorRow.isHidden = error == nil
        let hasDraft = model.drafts[entry.id] != nil
        saveButton.isEnabled = !model.isBusy && hasDraft && error == nil
        discardButton.isEnabled = !model.isBusy && hasDraft
        resetButton.isEnabled = !model.isBusy && entry.isModified

        typeRow.value = entry.nativeType
        currentRow.value = display(entry.currentValue)
        defaultRow.value = display(entry.defaultValue)
        minimumRow.value = entry.rangeMin.map { String(describing: $0) }
        maximumRow.value = entry.rangeMax.map { String(describing: $0) }
        overrideRow.value = entry.isModified ? VPhoneLocalization.string("Yes") : VPhoneLocalization.string("No")
    }

    private func display(_ value: String) -> String {
        value.isEmpty ? "\"\"" : value
    }
}

/// A title and a value that wraps, as a default can hold a whole object. No
/// value hides the row.
@MainActor
private final class VPhoneHomePodMetadataRow {
    let row: VPhoneFormRow
    private let label = VPhoneLabel.wrapping("", .secondary, selectable: true)

    init(_ title: String.LocalizationValue) {
        label.alignment = .right
        row = VPhoneControlsFormRow.filling(VPhoneLocalization.string(title), [label])
    }

    var value: String? {
        didSet {
            label.text = value ?? ""
            row.isHidden = value == nil
        }
    }
}
