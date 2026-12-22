import AppKit
import VPhoneInterfaceKit

final class VPhoneProcessesController: VPhoneGuestToolController {
    private let model: VPhoneProcessesModel
    private let switcher = VPhoneSwitcherView()
    private let loading = VPhoneLoadingView()
    private let empty = VPhoneEmptyStateView()
    private lazy var table = makeTable()

    init(model: VPhoneProcessesModel) {
        self.model = model
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        install(switcher)
        observe { $0.updateContent() }
        observe { $0.updateToolbar() }
        observe { controller in
            let model = controller.model
            controller.statusBar.update(
                isConnected: model.control.isConnected,
                activity: model.activity?.title,
                status: model.control.isConnected || model.status != nil ? model.displayedStatus : nil,
            )
        }
        observeChange(of: { $0.model.pendingSignal?.id }) { controller, _ in controller.confirmSignal() }
        task(id: { [model] in model.autoRefresh }) { [model] in
            await model.refresh()
            while model.autoRefresh, !Task.isCancelled {
                try? await Task.sleep(for: VPhoneProcessesModel.autoRefreshInterval)
                guard !Task.isCancelled else { return }
                await model.refresh(automatic: true)
            }
        }
    }

    // MARK: - Toolbar

    private lazy var autoRefreshItem = VPhoneToolbarItem.toggle(
        "autoRefresh",
        VPhoneLocalization.string("Auto Refresh"),
        symbol: "timer",
        help: VPhoneLocalization.string("Refresh every 3 seconds while this window is open"),
    ) { [model] in model.autoRefresh = $0 }

    private lazy var refreshItem = VPhoneToolbarItem.button(
        "refresh",
        VPhoneLocalization.string("Refresh"),
        symbol: "arrow.clockwise",
        help: VPhoneLocalization.string("Reload the process list (⌘R)"),
    ) { [model] in Task { await model.refresh() } }

    private lazy var terminateItem = VPhoneToolbarItem.button(
        "terminate",
        VPhoneLocalization.string("Terminate"),
        symbol: "xmark.octagon",
        help: VPhoneLocalization.string("Send SIGTERM to the selected processes (⌘⌫)"),
    ) { [model] in model.requestSignal(.term) }

    private lazy var signalItem = VPhoneToolbarItem.menu(
        "signal",
        VPhoneLocalization.string("Signal"),
        symbol: "bolt",
        help: VPhoneLocalization.string("Send another signal to the selected processes"),
    ) { [model] in
        VPhoneProcessSignal.menuSignals.map { signal in
            VPhoneMenuItem(signal.menuTitle) { model.requestSignal(signal) }
        }
    }

    private lazy var dumpItem = VPhoneToolbarItem.button(
        "dumpMemory",
        VPhoneLocalization.string("Save Memory Dump…"),
        symbol: "memorychip",
        help: VPhoneLocalization.string("Save the selected process's resident memory as a Mach-O core, read from the host"),
    ) { [model] in model.dumpMemory() }

    private lazy var searchField = VPhoneSearchField(
        placeholder: VPhoneLocalization.string("Search Processes"),
    ) { [model] in model.searchText = $0 }

    override func makeToolbar() -> VPhoneToolbar? {
        VPhoneToolbar(identifier: "vphone-panel-processes", [
            autoRefreshItem, refreshItem, terminateItem, signalItem, dumpItem,
            .flexibleSpace(), .search(searchField),
        ])
    }

    private func updateToolbar() {
        autoRefreshItem.isOn = model.autoRefresh
        refreshItem.isEnabled = !model.isBusy
        terminateItem.isEnabled = model.canSignal
        signalItem.isEnabled = model.canSignal
        dumpItem.isHidden = model.onDumpMemory == nil
        dumpItem.isEnabled = model.dumpTarget() != nil
        searchField.text = model.searchText
    }

    override var shortcuts: [VPhoneShortcut] {
        [
            VPhoneShortcut("r", isEnabled: !model.isBusy) { [model] in
                Task { await model.refresh() }
            },
            // ⌘⌫ stays with the search field while it is being edited.
            VPhoneShortcut(
                VPhoneShortcut.deleteKey,
                isEnabled: model.canSignal && searchField.currentEditor() == nil,
            ) { [model] in model.requestSignal(.term) },
        ]
    }

    // MARK: - Content

    private func updateContent() {
        guard model.hasLoaded else {
            if model.isBusy {
                switcher.show(loading)
            } else if !model.control.isConnected {
                showEmpty(
                    VPhoneLocalization.string("Guest Not Connected"),
                    symbol: "cpu",
                    message: VPhoneLocalization.string("Processes appear here once vphoned is running in the guest."),
                )
            } else {
                showEmpty(
                    VPhoneLocalization.string("No Processes Loaded"),
                    symbol: "cpu",
                    message: VPhoneLocalization.string("Choose Refresh to list the guest's processes."),
                )
            }
            return
        }
        let rows = model.visibleRows
        guard !rows.isEmpty else {
            if model.trimmedSearch.isEmpty {
                showEmpty(VPhoneLocalization.string("No Processes"), symbol: "cpu")
            } else {
                showEmpty(
                    VPhoneLocalization.string("No Matching Processes"),
                    symbol: "magnifyingglass",
                    message: VPhoneLocalization.string("No process name, bundle ID, path or PID matches the search."),
                )
            }
            return
        }
        table.setRows(rows)
        table.selection = model.selection
        table.sortOrder = model.sortOrder
        switcher.show(table)
    }

    private func showEmpty(_ title: String, symbol: String, message: String? = nil) {
        empty.set(title, symbol: symbol, message: message)
        switcher.show(empty)
    }

    private func makeTable() -> VPhoneTableView<VPhoneProcessRow> {
        let table = VPhoneTableView(Self.columns)
        table.onSelectionChange = { [model] in model.selection = $0 }
        table.onSortOrderChange = { [model] in model.sortOrder = $0 }
        table.contextMenu = { [weak self] in self?.contextMenu(for: $0) ?? [] }
        table.tableView.setAccessibilityLabel(VPhoneLocalization.string("Guest processes"))
        return table
    }

    private func contextMenu(for pids: Set<VPhoneProcessRow.ID>) -> [NSMenuItem] {
        guard !pids.isEmpty else { return [] }
        let model = model
        var items: [NSMenuItem] = [
            VPhoneMenuItem(VPhoneLocalization.string("Copy PID")) { model.copy({ String($0.pid) }, pids: pids) },
            VPhoneMenuItem(VPhoneLocalization.string("Copy Name")) { model.copy(\.displayName, pids: pids) },
            VPhoneMenuItem(VPhoneLocalization.string("Copy Executable Path")) { model.copy(\.executable, pids: pids) },
            VPhoneMenuItem(VPhoneLocalization.string("Copy Bundle ID")) { model.copy(\.bundleID, pids: pids) },
            .separator(),
            VPhoneMenuItem(VPhoneLocalization.string("Terminate…"), isEnabled: !model.isBusy) {
                model.requestSignal(.term, pids: pids)
            },
            VPhoneMenuItem(VPhoneLocalization.string("Kill…"), isEnabled: !model.isBusy) {
                model.requestSignal(.kill, pids: pids)
            },
        ]
        if model.onDumpMemory != nil {
            items += [
                .separator(),
                VPhoneMenuItem(
                    VPhoneLocalization.string("Save Memory Dump…"),
                    isEnabled: model.dumpTarget(pids: pids) != nil,
                ) { model.dumpMemory(pids: pids) },
            ]
        }
        return items
    }

    private func confirmSignal() {
        guard let request = model.pendingSignal, let window = view.window else { return }
        window.confirm(
            request.title,
            request.message,
            action: request.confirmTitle,
            isDestructive: request.signal.isDestructive,
            cancel: VPhoneLocalization.string("Cancel"),
            onCancel: { [model] in model.pendingSignal = nil },
        ) { [model] in
            model.pendingSignal = nil
            Task { await model.send(request) }
        }
    }

    // MARK: - Columns

    private static var columns: [VPhoneTableColumn<VPhoneProcessRow>] {
        [
            .mono(
                VPhoneLocalization.string("PID"), min: 44, ideal: 44, max: 80,
                sort: KeyPathComparator(\.pid), alignment: .right,
            ) { String($0.pid) },
            .mono(
                VPhoneLocalization.string("Name"), min: 90, ideal: 150,
                sort: KeyPathComparator(\.nameSortKey),
            ) { $0.displayName },
            .mono(
                VPhoneLocalization.string("Bundle ID"), min: 70, ideal: 160,
                sort: KeyPathComparator(\.bundleSortKey),
                color: { $0.bundleID == nil ? .secondaryLabelColor : .labelColor },
            ) { $0.bundleTitle },
            .mono(
                VPhoneLocalization.string("User"), min: 40, ideal: 48, max: 90,
                sort: KeyPathComparator(\.uidSortKey),
            ) { $0.userTitle },
            .mono(
                VPhoneLocalization.string("PPID"), min: 36, ideal: 36, max: 80,
                sort: KeyPathComparator(\.ppidSortKey), alignment: .right, secondary: true,
            ) { $0.ppidTitle },
            .mono(
                VPhoneLocalization.string("Memory"), min: 60, ideal: 64, max: 120,
                sort: KeyPathComparator(\.footprintSortKey), alignment: .right,
            ) { $0.footprintTitle },
            .mono(
                VPhoneLocalization.string("Resident"), min: 52, ideal: 60, max: 120,
                sort: KeyPathComparator(\.residentSortKey), alignment: .right, secondary: true,
            ) { $0.residentTitle },
            .mono(
                VPhoneLocalization.string("CPU Time"), min: 56, ideal: 64, max: 120,
                sort: KeyPathComparator(\.cpuSortKey), alignment: .right,
            ) { $0.cpuTitle },
            .mono(
                VPhoneLocalization.string("Jetsam Priority"), min: 44, ideal: 84, max: 110,
                sort: KeyPathComparator(\.jetsamPrioritySortKey), alignment: .right,
            ) { $0.jetsamPriorityTitle },
            .mono(
                VPhoneLocalization.string("Limit"), min: 44, ideal: 60, max: 110,
                sort: KeyPathComparator(\.jetsamLimitSortKey), alignment: .right, secondary: true,
            ) { $0.jetsamLimitTitle },
            .mono(
                VPhoneLocalization.string("Started"), min: 44, ideal: 72, max: 140,
                sort: KeyPathComparator(\.startSortKey), secondary: true,
                help: { $0.startedHelp },
            ) { $0.startedTitle },
            .mono(
                VPhoneLocalization.string("Executable"), min: 120, ideal: 180,
                sort: KeyPathComparator(\.executableSortKey), secondary: true,
            ) { $0.executableTitle },
        ]
    }
}
