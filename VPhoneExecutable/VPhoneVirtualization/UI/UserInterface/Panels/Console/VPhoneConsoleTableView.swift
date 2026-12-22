import AppKit
import VPhoneInterfaceKit

/// The log table. `VPhoneTableView` reloads when its rows change; here every
/// capture adds some at one end and, once the log is full, drops as many at
/// the other, so the rows that stay are left alone.
///
/// Assigning the selection or the sort order does not call back.
final class VPhoneConsoleTableView: NSView {
    var onSelectionChange: @MainActor (Set<VPhoneConsoleEntry.ID>) -> Void = { _ in }
    var onSortOrderChange: @MainActor ([KeyPathComparator<VPhoneConsoleEntry>]) -> Void = { _ in }
    /// The items for a right click: on a selected row, for the whole
    /// selection; on another row, for that one; past the rows, for none.
    var contextMenu: @MainActor (Set<VPhoneConsoleEntry.ID>) -> [NSMenuItem] = { _ in [] }

    /// The most rows a batch adds and drops. More than that is another filter
    /// or sort order, for which a reload is quicker.
    private static let batchLimit = 2 * VPhoneConsoleModel.captureMaxLines

    private let tableView = VPhoneConsoleTable()
    private let scrollView = NSScrollView()
    private var rows: [VPhoneConsoleEntry] = []
    private var indexes: [VPhoneConsoleEntry.ID: Int] = [:]
    private var newestID: VPhoneConsoleEntry.ID?
    private var isUpdating = false
    /// Whether the user has left the newest entry in view. A scroll of their
    /// own decides it; one made here, or a resize, does not.
    private var isAtNewest = true
    private var scrolledTo: CGFloat = 0
    private var laidOutHeight: CGFloat = 0
    private var hasFittedColumns = false

    init() {
        super.init(frame: .zero)
        tableView.makeContextMenu = { [weak self] event in self?.makeContextMenu(for: event) }
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = true
        tableView.allowsColumnReordering = false
        tableView.rowHeight = 24
        // The message, in the last column, takes the width the others leave,
        // and is the first to give it back.
        tableView.columnAutoresizingStyle = .sequentialColumnAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityLabel(VPhoneLocalization.string("Guest log entries"))
        for column in VPhoneConsoleColumn.allCases {
            tableView.addTableColumn(column.makeTableColumn())
        }
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        embed(scrollView)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipViewBoundsDidChange),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
        )
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    // MARK: - Rows

    /// Shows `newRows`, already filtered and in the order they appear.
    /// `newest` is the last of them to arrive.
    func setRows(_ newRows: [VPhoneConsoleEntry], newest: VPhoneConsoleEntry.ID?) {
        let isNewestChanged = newest != newestID
        newestID = newest
        isUpdating = true
        defer { isUpdating = false }
        if newRows.isEmpty {
            // What comes next is a new log, or another filter.
            isAtNewest = true
        }
        let newIndexes = Dictionary(uniqueKeysWithValues: newRows.indices.map { (newRows[$0].id, $0) })
        if let batch = batch(from: newRows, newIndexes) {
            guard !batch.removed.isEmpty || !batch.inserted.isEmpty else { return }
            let place = readingPlace(in: newIndexes)
            rows = newRows
            indexes = newIndexes
            tableView.beginUpdates()
            tableView.removeRows(at: batch.removed)
            tableView.insertRows(at: batch.inserted)
            tableView.endUpdates()
            if let place {
                scroll(to: place)
            }
        } else {
            rows = newRows
            indexes = newIndexes
            tableView.reloadData()
        }
        applySelection()
        if isNewestChanged {
            scrollToNewestIfFollowing()
        }
    }

    /// The rows to drop and to add when the rest stays as it is and in the
    /// same order; nil when a reload is due.
    private func batch(
        from newRows: [VPhoneConsoleEntry],
        _ newIndexes: [VPhoneConsoleEntry.ID: Int],
    ) -> (removed: IndexSet, inserted: IndexSet)? {
        var removed = IndexSet()
        var lastKept = -1
        for index in rows.indices {
            guard let newIndex = newIndexes[rows[index].id] else {
                removed.insert(index)
                continue
            }
            guard newIndex > lastKept else { return nil }
            lastKept = newIndex
        }
        guard lastKept >= 0 || newRows.isEmpty else { return nil }
        var inserted = IndexSet()
        for index in newRows.indices where indexes[newRows[index].id] == nil {
            inserted.insert(index)
        }
        return removed.count + inserted.count <= Self.batchLimit ? (removed, inserted) : nil
    }

    // MARK: - Scrolling

    /// Auto-Scroll: new entries scroll into view as long as the newest one was
    /// in view before them. Turning it on scrolls to the newest entry.
    var followsWhenAtNewest = true {
        didSet {
            guard followsWhenAtNewest != oldValue else { return }
            isAtNewest = true
            scrollToNewestIfFollowing()
        }
    }

    private func scrollToNewestIfFollowing() {
        guard followsWhenAtNewest, isAtNewest, let newestID, let index = indexes[newestID] else { return }
        let wasUpdating = isUpdating
        isUpdating = true
        tableView.scrollRowToVisible(index)
        isUpdating = wasUpdating
    }

    @objc private func clipViewBoundsDidChange() {
        let origin = scrollView.contentView.bounds.minY
        defer { scrolledTo = origin }
        guard !isUpdating, origin != scrolledTo else { return }
        guard let newestID, let index = indexes[newestID] else { return }
        isAtNewest = tableView.rect(ofRow: index).intersects(tableView.visibleRect)
    }

    override func layout() {
        isUpdating = true
        super.layout()
        fitColumns()
        isUpdating = false
        // The first layout, which rows given earlier wait for, and a drag of
        // the window's edge or the divider.
        if bounds.height != laidOutHeight {
            laidOutHeight = bounds.height
            scrollToNewestIfFollowing()
        }
    }

    /// Gives the columns their first widths. A window lays its content out once
    /// at the smallest size, before it has its own, which leaves every column
    /// at its narrowest.
    private func fitColumns() {
        let widths = VPhoneConsoleColumn.allCases.map(\.widths)
        guard !hasFittedColumns, bounds.width >= widths.map(\.min).reduce(0, +) else { return }
        hasFittedColumns = true
        for (column, width) in zip(tableView.tableColumns, widths) {
            column.width = width.ideal
        }
        tableView.sizeLastColumnToFit()
        if tableView.frame.width > scrollView.contentView.bounds.width {
            tableView.sizeToFit()
        }
    }

    /// A row the user is reading and its distance from the top of the view.
    private struct Place {
        let id: VPhoneConsoleEntry.ID
        let offset: CGFloat
    }

    /// The first row in view that stays, unless the table follows the newest.
    private func readingPlace(in newIndexes: [VPhoneConsoleEntry.ID: Int]) -> Place? {
        guard !followsWhenAtNewest || !isAtNewest else { return nil }
        let visible = tableView.rows(in: tableView.visibleRect)
        guard visible.length > 0 else { return nil }
        for index in visible.location ..< min(NSMaxRange(visible), rows.count) where newIndexes[rows[index].id] != nil {
            return Place(
                id: rows[index].id,
                offset: tableView.rect(ofRow: index).minY - scrollView.contentView.bounds.minY,
            )
        }
        return nil
    }

    private func scroll(to place: Place) {
        guard let index = indexes[place.id] else { return }
        let clipView = scrollView.contentView
        let origin = NSPoint(x: clipView.bounds.minX, y: tableView.rect(ofRow: index).minY - place.offset)
        guard origin.y != clipView.bounds.minY else { return }
        clipView.scroll(to: origin)
        scrollView.reflectScrolledClipView(clipView)
    }

    // MARK: - Selection

    /// The selected rows. One the filter hides stays selected.
    var selection: Set<VPhoneConsoleEntry.ID> = [] {
        didSet {
            if selection != oldValue {
                applySelection()
            }
        }
    }

    private func applySelection() {
        let wanted = IndexSet(selection.compactMap { indexes[$0] })
        guard wanted != tableView.selectedRowIndexes else { return }
        let wasUpdating = isUpdating
        isUpdating = true
        tableView.selectRowIndexes(wanted, byExtendingSelection: false)
        isUpdating = wasUpdating
    }

    private var shownSelection: Set<VPhoneConsoleEntry.ID> {
        Set(tableView.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
    }

    private func makeContextMenu(for event: NSEvent) -> NSMenu? {
        let row = tableView.row(at: tableView.convert(event.locationInWindow, from: nil))
        guard rows.indices.contains(row) else { return nil }
        let items = contextMenu(tableView.selectedRowIndexes.contains(row) ? shownSelection : [rows[row].id])
        return items.isEmpty ? nil : NSMenu(items: items)
    }

    // MARK: - Sort Order

    var sortOrder: [KeyPathComparator<VPhoneConsoleEntry>] {
        get {
            tableView.sortDescriptors.compactMap { descriptor in
                guard let column = descriptor.key.flatMap(VPhoneConsoleColumn.init) else { return nil }
                var comparator = column.comparator
                comparator.order = descriptor.ascending ? .forward : .reverse
                return comparator
            }
        }
        set {
            let descriptors = newValue.compactMap { comparator -> NSSortDescriptor? in
                VPhoneConsoleColumn.allCases
                    .first { $0.comparator.keyPath == comparator.keyPath }
                    .map { NSSortDescriptor(key: $0.rawValue, ascending: comparator.order == .forward) }
            }
            guard descriptors != tableView.sortDescriptors else { return }
            isUpdating = true
            tableView.sortDescriptors = descriptors
            isUpdating = false
        }
    }
}

// MARK: - Data Source and Delegate

extension VPhoneConsoleTableView: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in _: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let identifier = tableColumn?.identifier,
              let column = VPhoneConsoleColumn(rawValue: identifier.rawValue),
              rows.indices.contains(row)
        else { return nil }
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? VPhoneConsoleCell
            ?? VPhoneConsoleCell(column)
        cell.show(rows[row])
        return cell
    }

    func tableViewSelectionDidChange(_: Notification) {
        guard !isUpdating else { return }
        selection = shownSelection
        onSelectionChange(selection)
    }

    func tableView(_: NSTableView, sortDescriptorsDidChange _: [NSSortDescriptor]) {
        if !isUpdating {
            onSortOrderChange(sortOrder)
        }
    }
}

// MARK: - Columns

private enum VPhoneConsoleColumn: String, CaseIterable {
    case time
    case level
    case process
    case pid
    case subsystem
    case category
    case message

    var title: String {
        switch self {
        case .time: VPhoneLocalization.string("Time")
        case .level: VPhoneLocalization.string("Level")
        case .process: VPhoneLocalization.string("Process")
        case .pid: VPhoneLocalization.string("PID")
        case .subsystem: VPhoneLocalization.string("Subsystem")
        case .category: VPhoneLocalization.string("Category")
        case .message: VPhoneLocalization.string("Message")
        }
    }

    var widths: (min: CGFloat, ideal: CGFloat, max: CGFloat) {
        switch self {
        case .time: (88, 92, 120)
        case .level: (56, 60, 84)
        case .process: (72, 128, 240)
        case .pid: (40, 48, 72)
        case .subsystem: (72, 152, 320)
        case .category: (56, 72, 200)
        case .message: (140, 140, .greatestFiniteMagnitude)
        }
    }

    /// Text sorts as Finder does, numbers in it by value.
    var comparator: KeyPathComparator<VPhoneConsoleEntry> {
        switch self {
        case .time: KeyPathComparator(\.id)
        case .level: KeyPathComparator(\.level)
        case .process: KeyPathComparator(\.process, comparator: .localizedStandard)
        case .pid: KeyPathComparator(\.pid)
        case .subsystem: KeyPathComparator(\.subsystem, comparator: .localizedStandard)
        case .category: KeyPathComparator(\.category, comparator: .localizedStandard)
        case .message: KeyPathComparator(\.message, comparator: .localizedStandard)
        }
    }

    @MainActor
    func makeTableColumn() -> NSTableColumn {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(rawValue))
        column.title = title
        column.headerCell.alignment = self == .pid ? .right : .natural
        column.minWidth = widths.min
        column.maxWidth = widths.max
        column.width = widths.ideal
        column.resizingMask = [.autoresizingMask, .userResizingMask]
        column.sortDescriptorPrototype = NSSortDescriptor(key: rawValue, ascending: true)
        return column
    }
}

// MARK: - Table and Cell

private final class VPhoneConsoleTable: NSTableView {
    var makeContextMenu: ((NSEvent) -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? {
        // `super` marks the clicked row, which draws the ring around it.
        _ = super.menu(for: event)
        return makeContextMenu?(event)
    }
}

private final class VPhoneConsoleCell: NSTableCellView {
    private static let tooltipLimit = 2000

    private let column: VPhoneConsoleColumn
    private let label: VPhoneLabel
    private let levelLabel: VPhoneConsoleLevelLabelView?

    init(_ column: VPhoneConsoleColumn) {
        self.column = column
        let content: NSView
        if column == .level {
            let levelLabel = VPhoneConsoleLevelLabelView()
            self.levelLabel = levelLabel
            label = levelLabel.label
            content = levelLabel
        } else {
            levelLabel = nil
            let isPrimary = column == .process || column == .message
            label = VPhoneLabel(
                "",
                .mono(color: isPrimary ? .labelColor : .secondaryLabelColor),
                truncation: column == .message ? .byTruncatingTail : .byTruncatingMiddle,
            )
            label.alignment = column == .pid ? .right : .natural
            content = label
        }
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier(column.rawValue)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        textField = label
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// The level's text is not a direct child, which is as far as the row
    /// passes on that it is selected.
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { label.cell?.backgroundStyle = backgroundStyle }
    }

    func show(_ entry: VPhoneConsoleEntry) {
        switch column {
        case .level:
            levelLabel?.level = entry.level
        case .message:
            label.text = entry.summary
            label.toolTip = entry.message.count > Self.tooltipLimit
                ? String(entry.message.prefix(Self.tooltipLimit)) + "…"
                : entry.message
        case .time: setText(entry.time)
        case .process: setText(entry.process)
        case .pid: label.text = String(entry.pid)
        case .subsystem: setText(entry.subsystem)
        case .category: setText(entry.category)
        }
    }

    /// A value that may be cut short, whole in its tooltip.
    private func setText(_ text: String) {
        label.text = text
        label.toolTip = text
    }
}
