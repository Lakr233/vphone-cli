import AppKit
import VPhoneInterfaceKit

final class VPhoneServicesController: VPhoneGuestToolController {
    private let model: VPhoneServicesModel
    private let switcher = VPhoneSwitcherView()
    private let loading = VPhoneLoadingView()
    private let empty = VPhoneEmptyStateView()
    private let countLabel = VPhoneLabel("", .mono(color: .secondaryLabelColor))
    private lazy var filterControl = VPhoneSegments(
        VPhoneServicesModel.Filter.allCases.map { ($0, $0.title) },
        help: VPhoneLocalization.string("Show all, running, stopped, or disabled services (⌘1–⌘4)"),
    ) { [model] in model.filter = $0 }
    private lazy var table = makeTable()
    private let noMatch = VPhoneServicesNoMatchView()
    private lazy var split = makeSplit()

    init(model: VPhoneServicesModel) {
        self.model = model
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let content = VPhoneStackView.vertical(spacing: 0, [])
        content.addFullWidth(makeFilterBar())
        content.addFullWidth(VPhoneDivider())
        content.addFullWidth(switcher)
        switcher.setContentHuggingPriority(.init(1), for: .vertical)
        install(content)

        observe { $0.updateContent() }
        observe { $0.updateTable() }
        observe { $0.updateFilterBar() }
        observe { $0.updateToolbar() }
        observe { controller in
            let model = controller.model
            controller.statusBar.update(
                isConnected: model.isConnected,
                activity: model.activity,
                status: model.status,
            )
        }
        observeChange(of: { $0.model.pendingAction?.id }) { controller, _ in controller.confirmPendingAction() }
        task { [model] in await model.monitorConnection() }
        task(id: { [model] in model.selection }) { [model] in await model.loadDetail() }
    }

    // MARK: - Toolbar

    private lazy var startItem = VPhoneToolbarItem.button(
        "start",
        VPhoneLocalization.string("Start"),
        symbol: VPhoneServiceAction.start.systemImage,
        help: VPhoneLocalization.string("Start the selected service"),
    ) { [weak self] in self?.request(.start) }

    private lazy var stopItem = VPhoneToolbarItem.button(
        "stop",
        VPhoneLocalization.string("Stop"),
        symbol: VPhoneServiceAction.stop.systemImage,
        help: VPhoneLocalization.string("Stop the selected service"),
    ) { [weak self] in self?.request(.stop) }

    private lazy var restartItem = VPhoneToolbarItem.button(
        "restart",
        VPhoneLocalization.string("Restart"),
        symbol: VPhoneServiceAction.restart.systemImage,
        help: VPhoneLocalization.string("Stop the selected service, then start it again"),
    ) { [weak self] in self?.request(.restart) }

    private lazy var moreItem = VPhoneToolbarItem.menu(
        "more",
        VPhoneLocalization.string("More Actions"),
        symbol: "ellipsis.circle",
        help: VPhoneLocalization.string("Enable, disable, signal, or remove the selected service"),
    ) { [weak self] in
        guard let self, let row = model.selectedRow else { return [] }
        return actionItems(for: row, includeStartStop: false)
    }

    private lazy var refreshItem = VPhoneToolbarItem.button(
        "refresh",
        VPhoneLocalization.string("Refresh"),
        symbol: "arrow.clockwise",
        help: VPhoneLocalization.string("Reload the service list (⌘R)"),
    ) { [model] in Task { await model.refresh() } }

    private lazy var searchField = VPhoneSearchField(
        placeholder: VPhoneLocalization.string("Label or Program"),
    ) { [model] in model.searchText = $0 }

    override func makeToolbar() -> VPhoneToolbar? {
        VPhoneToolbar(identifier: "vphone-panel-services", [
            startItem, stopItem, restartItem, moreItem, refreshItem,
            .flexibleSpace(), .search(searchField),
        ])
    }

    private func updateToolbar() {
        let row = model.selectedRow
        startItem.isEnabled = model.canPerform(.start, on: row)
        stopItem.isEnabled = model.canPerform(.stop, on: row)
        restartItem.isEnabled = model.canPerform(.restart, on: row)
        moreItem.isEnabled = row != nil && !model.isBusy && model.isConnected
        refreshItem.isEnabled = !model.isBusy && model.isConnected
        searchField.text = model.searchText
    }

    override var shortcuts: [VPhoneShortcut] {
        let model = model
        var shortcuts = [
            VPhoneShortcut("r", isEnabled: !model.isBusy && model.isConnected) {
                Task { await model.refresh() }
            },
        ]
        for (index, filter) in VPhoneServicesModel.Filter.allCases.enumerated() {
            shortcuts.append(VPhoneShortcut(String(index + 1)) { model.filter = filter })
        }
        return shortcuts
    }

    // MARK: - Filter

    private func makeFilterBar() -> NSView {
        filterControl.setAccessibilityLabel(VPhoneLocalization.string("Filter"))
        let bar = VPhoneStackView.horizontal(
            insets: NSEdgeInsets(horizontal: 12, vertical: 8),
            [filterControl, VPhoneSpacer(), countLabel],
        )
        // The panes below hold on to their heights as the window grows, and the
        // bar would take the new room instead.
        bar.heightAnchor.constraint(equalTo: filterControl.heightAnchor, constant: 16).isActive = true
        return bar
    }

    private func updateFilterBar() {
        filterControl.selected = model.filter
        countLabel.isHidden = !model.hasLoaded
        countLabel.text = VPhoneLocalization.string(
            "\(model.visibleRows.count) of \(model.rows.count) services, \(model.runningCount) running",
        )
    }

    // MARK: - Content

    private func updateContent() {
        guard model.rows.isEmpty else {
            switcher.show(split)
            return
        }
        if model.isBusy, !model.hasLoaded {
            switcher.show(loading)
        } else if !model.isConnected {
            showEmpty(
                VPhoneLocalization.string("Guest Not Connected"),
                symbol: "bolt.horizontal.circle",
                message: VPhoneLocalization.string("The service list loads when vphoned connects."),
            )
        } else if model.hasLoaded {
            showEmpty(
                VPhoneLocalization.string("No Services"),
                symbol: "gearshape.2",
                message: VPhoneLocalization.string("launchd reported no services."),
            )
        } else {
            showEmpty(
                VPhoneLocalization.string("Services Not Loaded"),
                symbol: "gearshape.2",
                message: VPhoneLocalization.string("Choose Refresh to load the service list."),
            )
        }
    }

    private func showEmpty(_ title: String, symbol: String, message: String) {
        empty.set(title, symbol: symbol, message: message)
        switcher.show(empty)
    }

    private func makeSplit() -> NSView {
        let tablePane = NSView()
        tablePane.embed(table)
        tablePane.embed(noMatch)
        return VPhoneSplitView(sideBySide: false, [
            .init(tablePane, min: 160),
            .init(VPhoneServiceDetailView(model: model), min: 190, ideal: 190),
        ])
    }

    // MARK: - Table

    private func updateTable() {
        let rows = model.visibleRows
        // A click in the table changes only the selection; its cells stay.
        if rows != table.rows {
            table.setRows(rows)
        }
        table.selection = model.selection.map { [$0] } ?? []
        table.sortOrder = model.sortOrder
        noMatch.isHidden = !rows.isEmpty
    }

    private func makeTable() -> VPhoneTableView<VPhoneServiceRow> {
        let table = VPhoneTableView(Self.columns, multipleSelection: false)
        table.onSelectionChange = { [model] in model.selection = $0.first }
        table.onSortOrderChange = { [model] in model.sortOrder = $0 }
        table.contextMenu = { [weak self] in self?.contextMenu(for: $0) ?? [] }
        table.tableView.setAccessibilityLabel(VPhoneLocalization.string("launchd services"))
        return table
    }

    private func contextMenu(for labels: Set<VPhoneServiceRow.ID>) -> [NSMenuItem] {
        guard let label = labels.first, let row = model.row(label) else { return [] }
        let model = model
        return [
            VPhoneMenuItem(VPhoneLocalization.string("Copy Label")) { model.copy(row.label) },
            VPhoneMenuItem(VPhoneLocalization.string("Copy Program Path"), isEnabled: row.program != nil) {
                model.copy(row.program ?? "")
            },
            .separator(),
        ] + actionItems(for: row, includeStartStop: true)
    }

    private static var columns: [VPhoneTableColumn<VPhoneServiceRow>] {
        [
            .mono(
                VPhoneLocalization.string("Label"), min: 160, ideal: 180,
                sort: KeyPathComparator(\.label, comparator: .localizedStandard),
            ) { $0.label },
            .custom(
                VPhoneLocalization.string("State"), min: 72, ideal: 72, max: 88,
                sort: KeyPathComparator(\.stateRank),
                make: { VPhoneServiceStateLabelView() },
                update: { $0.isRunning = $1.isRunning },
            ),
            .mono(
                VPhoneLocalization.string("PID"), min: 44, ideal: 48, max: 64,
                sort: KeyPathComparator(\.pidValue),
                color: { $0.pid == nil ? .secondaryLabelColor : .labelColor },
            ) { $0.pidText },
            .mono(
                VPhoneLocalization.string("Last Exit"), min: 56, ideal: 60, max: 84,
                sort: KeyPathComparator(\.lastExitValue),
                color: { $0.lastExit.isAbnormal ? .systemOrange : .secondaryLabelColor },
                help: { $0.lastExit.help },
            ) { $0.lastExit.text },
            .mono(
                VPhoneLocalization.string("Disabled"), min: 56, ideal: 60, max: 72,
                sort: KeyPathComparator(\.disabledRank),
                color: { $0.disabled == true ? .systemOrange : .secondaryLabelColor },
                help: { _ in nil },
            ) { $0.disabledText },
            .mono(
                VPhoneLocalization.string("Domains"), min: 64, ideal: 88, max: 110,
                sort: KeyPathComparator(\.domainText, comparator: .localizedStandard), secondary: true,
            ) { $0.domainText },
            .mono(
                VPhoneLocalization.string("Program"), min: 100, ideal: 120,
                sort: KeyPathComparator(\.programText, comparator: .localizedStandard),
                color: { $0.program == nil ? .secondaryLabelColor : .labelColor },
            ) { $0.program ?? "—" },
        ]
    }

    // MARK: - Actions

    private func actionItems(for row: VPhoneServiceRow, includeStartStop: Bool) -> [NSMenuItem] {
        let model = model
        func item(_ title: String, _ action: VPhoneServiceAction, isDestructive: Bool = false) -> NSMenuItem {
            let isEnabled = model.canPerform(action, on: row)
            // A colored title does not turn gray when its item is disabled.
            return VPhoneMenuItem(title, isEnabled: isEnabled, isDestructive: isDestructive && isEnabled) {
                model.request(action, on: row.label)
            }
        }
        var items: [NSMenuItem] = []
        if includeStartStop {
            items += [
                item(VPhoneLocalization.string("Start"), .start),
                item(VPhoneLocalization.string("Stop…"), .stop),
                item(VPhoneLocalization.string("Restart…"), .restart),
                .separator(),
            ]
        }
        items += [
            item(VPhoneLocalization.string("Enable"), .enable),
            item(VPhoneLocalization.string("Disable…"), .disable),
            .submenu(
                VPhoneLocalization.string("Send Signal"),
                isEnabled: model.canPerform(.signal(.term), on: row),
                VPhoneServiceSignal.allCases.map { signal in
                    VPhoneMenuItem("\(signal.title)…") { model.request(.signal(signal), on: row.label) }
                },
            ),
            .separator(),
            item(VPhoneLocalization.string("Remove…"), .remove, isDestructive: true),
        ]
        return items
    }

    private func request(_ action: VPhoneServiceAction) {
        guard let label = model.selection else { return }
        model.request(action, on: label)
    }

    private func confirmPendingAction() {
        guard let pending = model.pendingAction, let window = view.window else { return }
        window.confirm(
            pending.action.confirmationTitle(pending.label),
            pending.action.confirmationMessage,
            action: pending.action.confirmationButton,
            isDestructive: true,
            cancel: VPhoneLocalization.string("Cancel"),
            onCancel: { [model] in model.pendingAction = nil },
        ) { [model] in
            model.pendingAction = nil
            Task { await model.perform(pending.action, on: pending.label) }
        }
    }
}

// MARK: - No Match

/// Lies over the emptied table. Clicks pass through it, so the headers under
/// it go on sorting.
private final class VPhoneServicesNoMatchView: NSView {
    init() {
        super.init(frame: .zero)
        embed(VPhoneEmptyStateView(
            VPhoneLocalization.string("No Matching Services"),
            symbol: "magnifyingglass",
            message: VPhoneLocalization.string("No service matches the filter and search."),
        ))
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }
}

// MARK: - State Label

/// Running or Stopped with a small status dot.
final class VPhoneServiceStateLabelView: NSView {
    private let dot = VPhoneDotView()
    private let label: VPhoneLabel

    init(selectable: Bool = false) {
        label = VPhoneLabel("", .mono(), selectable: selectable)
        super.init(frame: .zero)
        embed(VPhoneStackView.horizontal(spacing: 6, [dot, label]))
        update()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var isRunning = false {
        didSet { update() }
    }

    private var styleObservation: NSKeyValueObservation?

    /// A table turns only the cell's own text field light in a selected row, so
    /// this view follows the cell it is in.
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        styleObservation = (superview as? NSTableCellView)?.observe(\.backgroundStyle, options: .initial) { [weak self] cell, _ in
            MainActor.assumeIsolated { self?.backgroundStyle = cell.backgroundStyle }
        }
    }

    private(set) var backgroundStyle: NSView.BackgroundStyle = .normal {
        didSet {
            label.cell?.backgroundStyle = backgroundStyle
            update()
        }
    }

    private func update() {
        label.text = isRunning ? VPhoneLocalization.string("Running") : VPhoneLocalization.string("Stopped")
        label.textColor = isRunning ? .labelColor : .secondaryLabelColor
        dot.color = if isRunning {
            .systemGreen
        } else if backgroundStyle == .emphasized {
            .alternateSelectedControlTextColor
        } else {
            .secondaryLabelColor
        }
    }

    /// In the facts beside the description, the title lines up with the text.
    override var firstBaselineOffsetFromTop: CGFloat {
        label.firstBaselineOffsetFromTop
    }
}
