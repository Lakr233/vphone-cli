import AppKit
import VPhoneInterfaceKit

final class VPhoneGuestPreferencesController: VPhoneGuestToolController {
    fileprivate static let style = VPhoneTextStyle.mono(NSFont.systemFontSize)

    private let model: VPhoneGuestPreferencesModel
    private let switcher = VPhoneSwitcherView()

    // MARK: - Domain Views

    private lazy var domainField = makeField(
        VPhoneLocalization.string("Domain"),
        placeholder: VPhoneLocalization.string("com.apple.springboard"),
    ) { [model] in model.domain = $0 }
    private let readKeyLabel = VPhoneLabel(VPhoneLocalization.string("Key"), style.colored(.secondaryLabelColor))
    private lazy var readKeyField = makeField(
        VPhoneLocalization.string("Key"),
        placeholder: VPhoneLocalization.string("All keys"),
    ) { [model] in model.readKey = $0 }

    // MARK: - Read Views

    private let resultPane = VPhoneSwitcherView()
    private let loading = VPhoneLoadingView()
    private let empty = VPhoneEmptyStateView(
        VPhoneLocalization.string("No Preferences Loaded"),
        symbol: "list.bullet.rectangle",
        message: VPhoneLocalization.string("Enter a domain, then choose Read. Leave Key empty to read every key in the domain."),
    )
    private let jsonView = VPhoneTextView(editable: false, font: style.font, inset: NSSize(width: 7, height: 12))
    private lazy var outline = makeOutline()

    // MARK: - Write Views

    private lazy var writeKeyField = makeField(
        VPhoneLocalization.string("Key"),
        placeholder: VPhoneLocalization.string("Preference key"),
        look: .formRow,
    ) { [model] in model.writeKey = $0 }
    private lazy var typePopUp = VPhonePopUp(
        VPhoneGuestPreferenceType.allCases.map { ($0, $0.title) },
    ) { [model] in model.writeType = $0 }
    private lazy var valueField = makeField(
        VPhoneLocalization.string("Value"),
        placeholder: "",
        look: .formRow,
    ) { [model] in model.writeValue = $0 }
    private lazy var boolControl = VPhoneSegments([
        ("true", VPhoneLocalization.string("true")),
        ("false", VPhoneLocalization.string("false")),
    ]) { [model] in model.writeValue = $0 }
    private lazy var valueRow = VPhoneFormRow(VPhoneLocalization.string("Value"), valueField)
    private lazy var boolRow = VPhoneFormRow(VPhoneLocalization.string("Value"), boolControl)
    private let currentValueRow = VPhoneFormRow.value(
        VPhoneLocalization.string("Current Value"),
        "",
        style.colored(.secondaryLabelColor),
    )
    private lazy var writeForm = makeWriteForm()

    init(model: VPhoneGuestPreferencesModel) {
        self.model = model
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let content = VPhoneStackView.vertical(spacing: 0, [])
        content.addFullWidth(makeDomainBar())
        content.addFullWidth(VPhoneDivider())
        content.addFullWidth(switcher)
        switcher.setContentHuggingPriority(.init(1), for: .vertical)
        install(content)

        observe { $0.updateMode() }
        observe { controller in
            controller.domainField.text = controller.model.domain
            controller.readKeyField.text = controller.model.readKey
        }
        observe { $0.outline.setEntries($0.model.readResult?.entries ?? []) }
        observe { $0.updateResult() }
        observe { $0.updateWriteForm() }
        observe { $0.updateToolbar() }
        observe { controller in
            let model = controller.model
            controller.statusBar.update(
                isConnected: model.control.isConnected,
                activity: model.activity?.title,
                status: model.status,
            )
        }
        observeChange(of: { $0.model.focusRequest }) { controller, _ in controller.applyFocusRequest() }
        // The Boolean switch shows a value from the start, so it has one.
        observeChange(
            of: { $0.model.mode == .write && $0.model.writeType == .bool },
            initial: true,
        ) { controller, isShown in
            let model = controller.model
            if isShown, case .failure = model.writeType.parse(model.writeValue) {
                model.writeValue = "true"
            }
        }
    }

    // MARK: - Focus

    /// A window made for a request has no focus to give until it is on screen.
    override func viewDidAppear() {
        super.viewDidAppear()
        applyFocusRequest()
    }

    private func applyFocusRequest() {
        guard let request = model.focusRequest, let window = view.window else { return }
        // The mode and type may have changed in this same turn; a field that
        // is not shown yet cannot take the focus.
        updateMode()
        updateWriteForm()
        let field: NSView = switch request {
        case .domain: domainField
        case .readKey: readKeyField
        case .writeKey: writeKeyField
        case .value: model.writeType == .bool ? boolControl : valueField
        }
        if field.window === window {
            window.makeFirstResponder(field)
        }
        model.focusRequest = nil
    }

    // MARK: - Toolbar

    private lazy var modeControl = VPhoneGuestToolMode.segments { [model] in model.mode = $0 }
    private lazy var modeItem = VPhoneToolbarItem.view(
        "mode",
        VPhoneLocalization.string("Mode"),
        modeControl,
        help: modeControl.toolTip,
    )

    private lazy var styleControl = makeStyleControl()
    private lazy var styleItem = VPhoneToolbarItem.view(
        "resultStyle",
        VPhoneLocalization.string("Result Style"),
        styleControl,
        help: VPhoneLocalization.string("Show the result as an outline or as JSON"),
    )

    private lazy var copyItem = VPhoneToolbarItem.button(
        "copyJSON",
        VPhoneLocalization.string("Copy JSON"),
        symbol: "doc.on.doc",
        help: VPhoneLocalization.string("Copy the result as JSON"),
    ) { [model] in model.copyResult() }

    private lazy var readItem = VPhoneToolbarItem.button(
        "read",
        VPhoneLocalization.string("Read"),
        symbol: "arrow.clockwise",
        help: VPhoneLocalization.string("Read the key, or every key in the domain when Key is empty (⌘R)"),
    ) { [model] in Task { await model.read() } }

    private lazy var writeItem = VPhoneToolbarItem.button(
        "write",
        VPhoneLocalization.string("Write"),
        symbol: "square.and.arrow.down",
        help: VPhoneLocalization.string("Write this value to the guest (⌘↩)"),
    ) { [model] in Task { await model.write() } }

    override func makeToolbar() -> VPhoneToolbar? {
        let toolbar = VPhoneToolbar(identifier: "vphone-guest-preferences", [
            modeItem, .flexibleSpace(),
            styleItem, copyItem, readItem,
            writeItem,
        ])
        toolbar.toolbar.centeredItemIdentifiers = [modeItem.item.itemIdentifier]
        return toolbar
    }

    private func makeStyleControl() -> VPhoneSegments<VPhoneGuestPreferencesModel.ResultStyle> {
        let styles = VPhoneGuestPreferencesModel.ResultStyle.allCases
        let control = VPhoneSegments(styles.map { ($0, "") }) { [model] in model.resultStyle = $0 }
        for (index, style) in styles.enumerated() {
            control.setImage(.symbol(style.symbol, label: style.title), forSegment: index)
        }
        return control
    }

    private func updateToolbar() {
        let isReading = model.mode == .read
        modeControl.selected = model.mode
        for item in [styleItem, copyItem, readItem] {
            item.isHidden = !isReading
        }
        writeItem.isHidden = isReading
        styleControl.selected = model.resultStyle
        styleItem.isEnabled = model.readResult != nil
        copyItem.isEnabled = model.canCopyResult
        readItem.isEnabled = model.canRead
        writeItem.isEnabled = model.canWrite
    }

    override var shortcuts: [VPhoneShortcut] {
        let model = model
        return [
            VPhoneShortcut(VPhoneGuestToolMode.read.shortcut) { model.mode = .read },
            VPhoneShortcut(VPhoneGuestToolMode.write.shortcut) { model.mode = .write },
            VPhoneShortcut("r", isEnabled: model.mode == .read && model.canRead) {
                Task { await model.read() }
            },
            VPhoneShortcut(VPhoneShortcut.returnKey, isEnabled: model.mode == .write && model.canWrite) {
                Task { await model.write() }
            },
        ]
    }

    private func updateMode() {
        let isReading = model.mode == .read
        readKeyLabel.isHidden = !isReading
        readKeyField.isHidden = !isReading
        switcher.show(isReading ? resultPane : writeForm)
    }

    // MARK: - Domain

    private func makeDomainBar() -> NSView {
        let domainLabel = VPhoneLabel(VPhoneLocalization.string("Domain"), Self.style.colored(.secondaryLabelColor))
        for label in [domainLabel, readKeyLabel] {
            label.fixedWidth()
        }
        let bar = VPhoneStackView.horizontal(
            alignment: .firstBaseline,
            insets: NSEdgeInsets(all: 12),
            [domainLabel, domainField, makeDomainMenu(), readKeyLabel, readKeyField],
        )
        // The key takes up to 220 points, but no more than the domain has.
        readKeyField.maxWidth(220)
        let keyWidth = readKeyField.widthAnchor.constraint(equalToConstant: 220)
        keyWidth.priority = .init(200)
        let domainWidth = domainField.widthAnchor.constraint(greaterThanOrEqualTo: readKeyField.widthAnchor)
        domainWidth.priority = .init(201)
        NSLayoutConstraint.activate([keyWidth, domainWidth])
        return bar
    }

    private func makeDomainMenu() -> NSView {
        let items: @MainActor () -> [NSMenuItem] = { [model] in
            VPhoneGuestPreferencesModel.suggestedDomains.map { domain in
                VPhoneMenuItem(domain) { model.domain = domain }
            }
        }
        let button = VPhoneMenuButton("", help: VPhoneLocalization.string("Common preference domains"), items)
        button.isBordered = false
        button.imagePosition = .imageOnly
        (button.cell as? NSPopUpButtonCell)?.arrowPosition = .noArrow
        button.menu?.items.first?.image = .symbol("chevron.down")
        // A pull-down with nothing under its title does not open.
        for item in items() {
            button.menu?.addItem(item)
        }
        button.setAccessibilityLabel(VPhoneLocalization.string("Common domains"))
        // More to click than the symbol, which is nine points high.
        button.minHeight(16)
        return button
    }

    private func makeField(
        _ title: String,
        placeholder: String,
        look: VPhoneTextField.Look = .bordered,
        onChange: @escaping @MainActor (String) -> Void,
    ) -> VPhoneTextField {
        let field = VPhoneTextField(placeholder: placeholder, look: look, font: Self.style.font, onChange: onChange)
        field.onSubmit = { [weak self] in self?.submit() }
        field.setAccessibilityLabel(title)
        return field
    }

    private func submit() {
        let model = model
        switch model.mode {
        case .read: Task { await model.read() }
        case .write: Task { await model.write() }
        }
    }

    // MARK: - Read

    private func updateResult() {
        guard let result = model.readResult else {
            resultPane.show(model.activity == .reading ? loading : empty)
            return
        }
        guard model.resultStyle == .json || result.entries.isEmpty else {
            outline.setAccessibilityTitle(VPhoneLocalization.string("Preference values for \(result.title)"))
            resultPane.show(outline)
            return
        }
        jsonView.textView.textColor = result.text.isEmpty ? .secondaryLabelColor : .labelColor
        jsonView.text = result.text.isEmpty ? VPhoneLocalization.string("No value.") : result.text
        jsonView.textView.setAccessibilityLabel(VPhoneLocalization.string("Preference value for \(result.title)"))
        resultPane.show(jsonView)
    }

    private func makeOutline() -> VPhoneGuestPreferenceOutlineView {
        let outline = VPhoneGuestPreferenceOutlineView()
        // A single click fills the write form; double-click also opens it.
        outline.onSelect = { [model] in model.edit($0, switchToWrite: false) }
        outline.primaryAction = { [model] in model.edit($0, switchToWrite: true) }
        outline.contextMenu = { [model] entry in
            [
                VPhoneMenuItem(VPhoneLocalization.string("Edit Value…"), isEnabled: model.canEdit(entry)) {
                    model.edit(entry, switchToWrite: true)
                },
                .separator(),
                VPhoneMenuItem(VPhoneLocalization.string("Copy Key")) { Self.copy(entry.key) },
                VPhoneMenuItem(VPhoneLocalization.string("Copy Value"), isEnabled: entry.children == nil) {
                    Self.copy(entry.summary)
                },
            ]
        }
        return outline
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Write

    private func updateWriteForm() {
        let isBool = model.writeType == .bool
        writeKeyField.text = model.writeKey
        typePopUp.selected = model.writeType
        valueField.text = model.writeValue
        valueField.placeholderString = model.writeType.prompt
        boolControl.selected = model.writeValue
        valueRow.isHidden = isBool
        boolRow.isHidden = !isBool
        let current = model.currentWriteValue
        currentValueRow.value = current.map { "\($0.summary)  (\($0.typeTitle))" } ?? ""
        currentValueRow.isHidden = current == nil
    }

    private func makeWriteForm() -> NSView {
        typePopUp.font = Self.style.font
        boolControl.font = Self.style.font
        typePopUp.setAccessibilityLabel(VPhoneLocalization.string("Type"))
        boolControl.setAccessibilityLabel(VPhoneLocalization.string("Value"))
        let rows = [
            VPhoneFormRow(VPhoneLocalization.string("Key"), writeKeyField),
            VPhoneFormRow(VPhoneLocalization.string("Type"), typePopUp),
            valueRow,
            boolRow,
            currentValueRow,
        ]
        for row in rows {
            row.titleLabel.style = Self.style
        }
        return VPhoneFormView([VPhoneFormSection(rows)])
    }
}

// MARK: - Outline

/// The entries of a preference domain, with dictionaries and arrays to open.
/// New entries keep the open rows and the selection by their path.
private final class VPhoneGuestPreferenceOutlineView: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    /// An entry with an identity, which an outline view tells its items by.
    private final class Node: NSObject {
        let entry: VPhoneGuestPreferenceEntry
        let children: [Node]

        init(_ entry: VPhoneGuestPreferenceEntry) {
            self.entry = entry
            children = (entry.children ?? []).map(Node.init)
        }
    }

    private enum Column: String, CaseIterable {
        case key, type, value

        @MainActor var title: String {
            switch self {
            case .key: VPhoneLocalization.string("Key")
            case .type: VPhoneLocalization.string("Type")
            case .value: VPhoneLocalization.string("Value")
            }
        }

        var widths: (min: CGFloat, ideal: CGFloat, max: CGFloat) {
            switch self {
            case .key: (140, 220, .greatestFiniteMagnitude)
            case .type: (70, 90, 110)
            case .value: (40, 100, .greatestFiniteMagnitude)
            }
        }

        @MainActor var style: VPhoneTextStyle {
            switch self {
            case .key, .value: VPhoneGuestPreferencesController.style
            case .type: .secondary
            }
        }
    }

    /// The user selected another entry.
    var onSelect: @MainActor (VPhoneGuestPreferenceEntry) -> Void = { _ in }
    /// A double click on an entry, or Return.
    var primaryAction: @MainActor (VPhoneGuestPreferenceEntry) -> Void = { _ in }
    var contextMenu: @MainActor (VPhoneGuestPreferenceEntry) -> [NSMenuItem] = { _ in [] }

    private let outline = VPhoneGuestPreferenceOutlineTable()
    private var roots: [Node] = []
    private var isUpdating = false

    init() {
        super.init(frame: .zero)
        outline.style = .automatic
        outline.usesAlternatingRowBackgroundColors = true
        outline.allowsMultipleSelection = false
        outline.allowsEmptySelection = true
        outline.allowsColumnReordering = false
        outline.autoresizesOutlineColumn = false
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.rowHeight = 24
        for column in Column.allCases {
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            item.title = column.title
            item.minWidth = column.widths.min
            item.maxWidth = column.widths.max
            item.width = column.widths.ideal
            outline.addTableColumn(item)
        }
        outline.outlineTableColumn = outline.tableColumns.first
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(openClickedRow)
        outline.onContextMenu = { [weak self] row in
            guard let self, let entry = entry(at: row) else { return nil }
            return NSMenu(items: contextMenu(entry))
        }
        outline.onReturn = { [weak self] in
            guard let self, let entry = entry(at: outline.selectedRow) else { return false }
            primaryAction(entry)
            return true
        }

        let scrollView = NSScrollView()
        scrollView.documentView = outline
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        embed(scrollView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func setAccessibilityTitle(_ title: String) {
        outline.setAccessibilityLabel(title)
    }

    func setEntries(_ entries: [VPhoneGuestPreferenceEntry]) {
        let rows = (0 ..< outline.numberOfRows).compactMap { outline.item(atRow: $0) as? Node }
        let expanded = Set(rows.filter { outline.isItemExpanded($0) }.map(\.entry.id))
        let selected = entry(at: outline.selectedRow)?.id
        roots = entries.map(Node.init)
        isUpdating = true
        outline.reloadData()
        expand(roots, expanded)
        let row = selected.flatMap { id in
            (0 ..< outline.numberOfRows).first { entry(at: $0)?.id == id }
        }
        outline.selectRowIndexes(row.map { [$0] } ?? [], byExtendingSelection: false)
        isUpdating = false
    }

    private func expand(_ nodes: [Node], _ expanded: Set<String>) {
        for node in nodes where expanded.contains(node.entry.id) {
            outline.expandItem(node)
            expand(node.children, expanded)
        }
    }

    private func entry(at row: Int) -> VPhoneGuestPreferenceEntry? {
        row >= 0 ? (outline.item(atRow: row) as? Node)?.entry : nil
    }

    @objc private func openClickedRow() {
        if let entry = entry(at: outline.clickedRow) {
            primaryAction(entry)
        }
    }

    // MARK: - Data source and delegate

    func outlineView(_: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        ((item as? Node)?.children ?? roots).count
    }

    func outlineView(_: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? Node)?.children ?? roots)[index]
    }

    func outlineView(_: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Node)?.entry.children != nil
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue),
              let entry = (item as? Node)?.entry
        else { return nil }
        let cell = outlineView.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? VPhoneGuestPreferenceCell
            ?? VPhoneGuestPreferenceCell(column.style, identifier: tableColumn.identifier)
        switch column {
        case .key:
            cell.label.text = entry.key
            cell.label.toolTip = entry.key
        case .type:
            cell.label.text = entry.typeTitle
        case .value:
            cell.label.text = entry.summary
            cell.label.toolTip = entry.summary
            cell.label.textColor = entry.children == nil ? .labelColor : .secondaryLabelColor
        }
        return cell
    }

    func outlineViewSelectionDidChange(_: Notification) {
        if !isUpdating, let entry = entry(at: outline.selectedRow) {
            onSelect(entry)
        }
    }
}

private final class VPhoneGuestPreferenceOutlineTable: NSOutlineView {
    var onContextMenu: @MainActor (Int) -> NSMenu? = { _ in nil }
    var onReturn: @MainActor () -> Bool = { false }

    override func menu(for event: NSEvent) -> NSMenu? {
        // `super` marks the clicked row, which draws the ring around it.
        _ = super.menu(for: event)
        return onContextMenu(row(at: convert(event.locationInWindow, from: nil)))
    }

    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.isDisjoint(with: [.command, .option, .control])
        if plain, event.charactersIgnoringModifiers == "\r", onReturn() {
            return
        }
        super.keyDown(with: event)
    }
}

/// One line of text in the middle of its row. As the cell's text field it
/// turns light while the row is selected.
private final class VPhoneGuestPreferenceCell: NSTableCellView {
    let label: VPhoneLabel

    init(_ style: VPhoneTextStyle, identifier: NSUserInterfaceItemIdentifier) {
        label = VPhoneLabel("", style)
        super.init(frame: .zero)
        self.identifier = identifier
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        textField = label
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}
