import AppKit

/// A scrolled table over identified rows, sorted by its headers.
///
/// The caller owns the rows, the selection and the sort order: it assigns
/// them, and is told when the user changes the last two. Assigning never
/// calls back. New rows keep the selection and the scroll position.
public final class VPhoneTableView<Row: Identifiable>: NSView, NSTableViewDataSource, NSTableViewDelegate {
    public let tableView: NSTableView
    public let scrollView = NSScrollView()

    public var onSelectionChange: @MainActor (Set<Row.ID>) -> Void = { _ in }
    public var onSortOrderChange: @MainActor ([KeyPathComparator<Row>]) -> Void = { _ in }
    /// The items for a right click: on a selected row, for the whole
    /// selection; on another row, for that one; past the rows, for none.
    public var contextMenu: (@MainActor (Set<Row.ID>) -> [NSMenuItem])?
    /// A double click on a row, or Return.
    public var primaryAction: (@MainActor (Set<Row.ID>) -> Void)?
    /// Handles a key pressed while the table has the keyboard; true consumes
    /// it.
    public var onKeyDown: (@MainActor (NSEvent) -> Bool)?
    /// Edit > Delete and the Delete key.
    public var onDelete: (@MainActor () -> Void)?
    /// What dragging a row out of the table carries; nil for a row that
    /// cannot be dragged.
    public var dragItem: (@MainActor (Row) -> (any NSPasteboardWriting)?)? {
        didSet { tableView.setDraggingSourceOperationMask(.copy, forLocal: false) }
    }

    private let columns: [VPhoneTableColumn<Row>]
    private var indexes: [Row.ID: Int] = [:]
    private var isUpdating = false

    public init(
        _ columns: [VPhoneTableColumn<Row>],
        multipleSelection: Bool = true,
        rowHeight: CGFloat = 24,
        bordered: Bool = false,
    ) {
        self.columns = columns
        let table = VPhoneTable()
        tableView = table
        super.init(frame: .zero)
        table.owner = VPhoneTableHooks(
            menu: { [weak self] event in self?.makeContextMenu(for: event) },
            keyDown: { [weak self] event in self?.handleKey(event) ?? false },
            delete: { [weak self] in
                guard let onDelete = self?.onDelete else { return false }
                onDelete()
                return true
            },
            canDelete: { [weak self] in self?.onDelete != nil },
        )
        table.style = bordered ? .fullWidth : .automatic
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = multipleSelection
        table.allowsEmptySelection = true
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.rowHeight = rowHeight
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClickedRow)
        for (index, column) in columns.enumerated() {
            let item = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
            item.title = column.title
            item.headerCell.alignment = column.alignment
            item.minWidth = column.minWidth
            item.maxWidth = column.maxWidth
            item.width = column.idealWidth
            item.resizingMask = column.minWidth == column.maxWidth
                ? []
                : [.autoresizingMask, .userResizingMask]
            if column.comparator != nil {
                item.sortDescriptorPrototype = NSSortDescriptor(key: String(index), ascending: true)
            }
            table.addTableColumn(item)
        }
        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = bordered ? .bezelBorder : .noBorder
        embed(scrollView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    // MARK: - Content

    public private(set) var rows: [Row] = []

    /// Shows `rows`, already in the order they appear. With the same rows as
    /// before only the cells that exist are filled again.
    public func setRows(_ newRows: [Row]) {
        let sameRows = newRows.count == rows.count && zip(newRows, rows).allSatisfy { $0.id == $1.id }
        let selected = selection
        rows = newRows
        guard !sameRows else {
            refreshVisibleRows()
            return
        }
        indexes = Dictionary(newRows.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        isUpdating = true
        tableView.reloadData()
        isUpdating = false
        selection = selected
    }

    /// Fills the cells that exist again, for state the rows do not carry. The
    /// table keeps some past the edge of the view, ready to be scrolled in, so
    /// the visible rows alone are not enough.
    public func refreshVisibleRows() {
        var existing = IndexSet()
        tableView.enumerateAvailableRowViews { _, row in existing.insert(row) }
        existing = existing.filteredIndexSet { rows.indices.contains($0) }
        guard !existing.isEmpty else { return }
        tableView.reloadData(
            forRowIndexes: existing,
            columnIndexes: IndexSet(integersIn: 0 ..< tableView.numberOfColumns),
        )
    }

    /// The selected rows. Identifiers with no row are left out.
    public var selection: Set<Row.ID> {
        get { Set(tableView.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil }) }
        set {
            let wanted = IndexSet(newValue.compactMap { indexes[$0] })
            guard wanted != tableView.selectedRowIndexes else { return }
            isUpdating = true
            tableView.selectRowIndexes(wanted, byExtendingSelection: false)
            isUpdating = false
        }
    }

    /// The comparators in use, the first the one its header shows.
    public var sortOrder: [KeyPathComparator<Row>] {
        get {
            tableView.sortDescriptors.compactMap { descriptor in
                guard let index = descriptor.key.flatMap(Int.init), columns.indices.contains(index),
                      var comparator = columns[index].comparator
                else { return nil }
                comparator.order = descriptor.ascending ? .forward : .reverse
                return comparator
            }
        }
        set {
            let descriptors = newValue.compactMap { comparator -> NSSortDescriptor? in
                guard let index = columns.firstIndex(where: { $0.comparator?.keyPath == comparator.keyPath }) else { return nil }
                return NSSortDescriptor(key: String(index), ascending: comparator.order == .forward)
            }
            guard descriptors != tableView.sortDescriptors else { return }
            isUpdating = true
            tableView.sortDescriptors = descriptors
            isUpdating = false
        }
    }

    public func setColumnHidden(_ index: Int, _ isHidden: Bool) {
        guard tableView.tableColumns.indices.contains(index) else { return }
        tableView.tableColumns[index].isHidden = isHidden
    }

    public func scrollToRow(_ id: Row.ID) {
        if let index = indexes[id] {
            tableView.scrollRowToVisible(index)
        }
    }

    /// Gives the table the keyboard. Without it, the selection is drawn in
    /// gray and the arrow keys do nothing.
    public func focus() {
        window?.makeFirstResponder(tableView)
    }

    public var isEnabled: Bool {
        get { tableView.isEnabled }
        set { tableView.isEnabled = newValue }
    }

    // MARK: - Data source and delegate

    public func numberOfRows(in _: NSTableView) -> Int {
        rows.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let index = Int(tableColumn.identifier.rawValue), rows.indices.contains(row) else { return nil }
        let column = columns[index]
        let cell = tableView.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? VPhoneTableCell
            ?? VPhoneTableCell(column.makeCell(), identifier: tableColumn.identifier)
        column.updateCell(cell.content, rows[row])
        return cell
    }

    public func tableViewSelectionDidChange(_: Notification) {
        if !isUpdating {
            onSelectionChange(selection)
        }
    }

    public func tableView(_: NSTableView, sortDescriptorsDidChange _: [NSSortDescriptor]) {
        if !isUpdating {
            onSortOrderChange(sortOrder)
        }
    }

    public func tableView(_: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        rows.indices.contains(row) ? dragItem?(rows[row]) : nil
    }

    // MARK: - Actions

    @objc private func openClickedRow() {
        let row = tableView.clickedRow
        guard rows.indices.contains(row) else { return }
        primaryAction?(actionTargets(row))
    }

    private func actionTargets(_ row: Int) -> Set<Row.ID> {
        guard rows.indices.contains(row) else { return [] }
        return tableView.selectedRowIndexes.contains(row) ? selection : [rows[row].id]
    }

    private func makeContextMenu(for event: NSEvent) -> NSMenu? {
        guard let contextMenu else { return nil }
        let items = contextMenu(actionTargets(tableView.row(at: tableView.convert(event.locationInWindow, from: nil))))
        return items.isEmpty ? nil : NSMenu(items: items)
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        if onKeyDown?(event) == true {
            return true
        }
        let plain = event.modifierFlags.isDisjoint(with: [.command, .option, .control])
        if plain, event.charactersIgnoringModifiers == "\r", let primaryAction, !selection.isEmpty {
            primaryAction(selection)
            return true
        }
        return false
    }
}

// MARK: - Table and Cell

@MainActor
private struct VPhoneTableHooks {
    let menu: (NSEvent) -> NSMenu?
    let keyDown: (NSEvent) -> Bool
    let delete: () -> Bool
    let canDelete: () -> Bool
}

private final class VPhoneTable: NSTableView {
    var owner: VPhoneTableHooks?

    override func menu(for event: NSEvent) -> NSMenu? {
        // `super` marks the clicked row, which draws the ring around it.
        _ = super.menu(for: event)
        return owner?.menu(event)
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled else { return }
        if owner?.keyDown(event) == true {
            return
        }
        let isDelete = event.specialKey == .delete || event.specialKey == .backspace || event.specialKey == .deleteForward
        if isDelete, event.modifierFlags.isDisjoint(with: [.command, .option, .control]), owner?.delete() == true {
            return
        }
        super.keyDown(with: event)
    }

    @objc func delete(_: Any?) {
        _ = owner?.delete()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(delete(_:)) {
            return owner?.canDelete() == true && !selectedRowIndexes.isEmpty
        }
        return super.validateUserInterfaceItem(item)
    }
}

/// Centers a column's view in its row, and turns its text light while the
/// row is selected in the accent color.
private final class VPhoneTableCell: NSTableCellView {
    let content: NSView

    init(_ content: NSView, identifier: NSUserInterfaceItemIdentifier) {
        self.content = content
        super.init(frame: .zero)
        self.identifier = identifier
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        textField = content as? NSTextField
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}
