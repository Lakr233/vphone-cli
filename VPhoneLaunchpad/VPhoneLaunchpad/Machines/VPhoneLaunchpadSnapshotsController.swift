import AppKit
import Observation
import VPhoneInterfaceKit

// MARK: - Snapshots

/// One machine's disk snapshots, from `vm snapshot list --json`, with Take,
/// Revert and Delete. The list can be read while the machine runs; the
/// actions wait for it to stop, since the disk, SEP storage and NVRAM are
/// copied or replaced together. The sheet reports its own errors.
final class VPhoneLaunchpadSnapshotsController: VPhoneSheetController {
    private let model: VPhoneLaunchpadModel
    private let machine: VPhoneLaunchpadMachinePath
    private let list = VPhoneLaunchpadSnapshotList()

    private let switcher = VPhoneSwitcherView()
    private let loading = VPhoneLoadingView(size: .small)
    private lazy var table = makeTable()

    init(model: VPhoneLaunchpadModel, machine: VPhoneLaunchpadMachinePath) {
        self.model = model
        self.machine = machine
        super.init(title: String(localized: "\(machine.name) Snapshots"), width: VPhoneLaunchpadSheetSize.width)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let content = VPhoneStackView.vertical(spacing: 0, [])
        for part in [switcher, statusDivider, statusRow] {
            content.addFullWidth(part)
        }
        switcher.setContentHuggingPriority(.init(1), for: .vertical)
        install(
            content: content,
            accessory: [takeButton, revertButton, deleteButton],
            actions: [VPhoneButton(String(localized: "Done")) { [weak self] in self?.dismissSheet() }.asDefault()],
        )
        view.height(420)

        observe { $0.updateContent() }
        observe { $0.updateButtons() }
        observe { $0.updateStatus() }
        task { [weak self] in await self?.reload() }
        alertErrors { [list] in list.actionError } clear: { [list] in list.actionError = nil }
    }

    private var library: VPhoneLaunchpadMachineLibrary {
        model.machines
    }

    private var isStopped: Bool {
        library.state(of: machine) == .stopped
    }

    // MARK: - Buttons

    private lazy var takeButton = VPhoneButton(
        String(localized: "Take Snapshot…"),
        help: String(localized: "Save the machine's disk, SEP storage and NVRAM as they are now."),
    ) { [weak self] in self?.takeSnapshot() }

    private lazy var revertButton = VPhoneButton(String(localized: "Revert…")) { [weak self] in
        if let self, let snapshot = list.single {
            confirmReversion(to: snapshot)
        }
    }

    private lazy var deleteButton = VPhoneButton(String(localized: "Delete…")) { [weak self] in
        if let self {
            confirmDeletion(of: list.selected)
        }
    }

    private func updateButtons() {
        let isStopped = isStopped
        takeButton.isEnabled = isStopped && list.snapshots != nil
        revertButton.isEnabled = isStopped && list.single != nil
        deleteButton.isEnabled = isStopped && !list.selected.isEmpty
    }

    // MARK: - List

    private lazy var empty = VPhoneEmptyStateView(
        String(localized: "No Snapshots"),
        symbol: "clock.arrow.circlepath",
        message: String(localized: "Take a snapshot before you change the guest, so you can put it back later. A snapshot keeps the disk, SEP storage and NVRAM; settings and the Core Bundle are not part of it."),
    )

    private lazy var failure = VPhoneEmptyStateView(actions: [
        VPhoneButton(String(localized: "Try Again")) { [weak self] in
            Task { await self?.reload() }
        },
    ])

    private func updateContent() {
        guard let snapshots = list.snapshots else {
            if let error = list.error {
                failure.set(
                    String(localized: "Unable to List Snapshots"),
                    symbol: "exclamationmark.triangle",
                    message: error,
                )
                switcher.show(failure)
            } else {
                switcher.show(loading)
            }
            return
        }
        guard !snapshots.isEmpty else {
            switcher.show(empty)
            return
        }
        table.setRows(snapshots.sorted(using: list.sortOrder))
        table.selection = list.selection
        table.sortOrder = list.sortOrder
        if switcher.current !== table {
            switcher.show(table)
            table.focus()
        }
    }

    private func makeTable() -> VPhoneTableView<VPhoneLaunchpadMachineSnapshot> {
        let table = VPhoneTableView<VPhoneLaunchpadMachineSnapshot>([
            .text(
                String(localized: "Name"), min: 90, ideal: 120, max: 160,
                sort: KeyPathComparator(\.name, comparator: .localizedStandard),
            ) { $0.name },
            .text(
                String(localized: "Date Created"), min: 120, ideal: 150, max: 170,
                sort: KeyPathComparator(\.created),
                style: .digits(),
            ) { $0.created.formatted(date: .abbreviated, time: .shortened) },
            .text(
                String(localized: "Note"),
                sort: KeyPathComparator(\.noteOrder, comparator: .localizedStandard),
                truncation: .byTruncatingTail,
            ) { $0.note ?? "" },
        ])
        table.onSelectionChange = { [list] in list.selection = $0 }
        table.onSortOrderChange = { [list] in list.sortOrder = $0 }
        table.contextMenu = { [weak self] in self?.contextMenu(for: $0) ?? [] }
        table.onDelete = { [weak self] in
            if let self, isStopped, !list.selected.isEmpty {
                confirmDeletion(of: list.selected)
            }
        }
        return table
    }

    private func contextMenu(for names: Set<VPhoneLaunchpadMachineSnapshot.ID>) -> [NSMenuItem] {
        let chosen = (list.snapshots ?? []).filter { names.contains($0.id) }
        return [
            VPhoneMenuItem(String(localized: "Revert…"), isEnabled: isStopped && chosen.count == 1) { [weak self] in
                if let snapshot = chosen.first {
                    self?.confirmReversion(to: snapshot)
                }
            },
            VPhoneMenuItem(
                String(localized: "Delete…"),
                isEnabled: isStopped && !chosen.isEmpty,
                isDestructive: true,
            ) { [weak self] in
                self?.confirmDeletion(of: chosen)
            },
        ]
    }

    // MARK: - Status

    private let statusDivider = VPhoneDivider()
    private let statusSpinner = NSProgressIndicator.spinner(.small)
    private let statusSymbol = VPhoneSymbolView("info.circle", size: 12, color: .secondaryLabelColor)
    private let statusLabel = VPhoneLabel("", .system(12, color: .secondaryLabelColor))

    private lazy var statusRow = VPhoneStackView.horizontal(
        spacing: 6,
        insets: NSEdgeInsets(horizontal: 16, vertical: 8),
        [statusSpinner, statusSymbol, statusLabel, VPhoneSpacer()],
    )

    /// What the actions are waiting for: the command under way, or the
    /// machine to stop.
    private func updateStatus() {
        let state = library.state(of: machine)
        statusDivider.isHidden = state == .stopped
        statusRow.isHidden = state == .stopped
        statusSymbol.isHidden = state != .running
        statusSpinner.isHidden = state == .running
        switch state {
        case let .busy(activity):
            statusLabel.text = activity
        case .running:
            statusLabel.text = String(localized: "Stop the machine to take, revert to or delete a snapshot.")
        case .stopped:
            break
        }
    }

    // MARK: - Actions

    private func takeSnapshot() {
        let machine = machine
        let library = library
        view.window?.present(VPhoneLaunchpadTakeSnapshotSheetController(
            machine: machine,
            taken: Set((list.snapshots ?? []).map(\.name)),
        ) { [weak self] name, note in
            guard let self else { return }
            run { try await library.createSnapshot(of: machine, name: name, note: note) }
            // The new row, once the list is read again.
            list.selection = [name]
        })
    }

    private func confirmReversion(to snapshot: VPhoneLaunchpadMachineSnapshot) {
        let machine = machine
        let library = library
        view.window?.confirm(
            String(localized: "Revert \(machine.name) to “\(snapshot.name)”?"),
            String(localized: "The machine's current disk, SEP storage and NVRAM are replaced with the snapshot's. Anything changed since then is lost unless you take a snapshot first."),
            action: String(localized: "Revert"),
            isDestructive: true,
            cancel: String(localized: "Cancel"),
        ) { [weak self] in
            self?.run { try await library.revertSnapshot(of: machine, to: snapshot.name) }
        }
    }

    private func confirmDeletion(of snapshots: [VPhoneLaunchpadMachineSnapshot]) {
        guard !snapshots.isEmpty else { return }
        let machine = machine
        let library = library
        view.window?.confirm(
            snapshots.count == 1
                ? String(localized: "Delete Snapshot “\(snapshots[0].name)”?")
                : String(localized: "Delete \(snapshots.count) Snapshots?"),
            snapshots.count == 1
                ? String(localized: "The snapshot's files are removed. The machine itself is not changed. This cannot be undone.")
                : String(localized: "Their files are removed. The machine itself is not changed. This cannot be undone."),
            action: String(localized: "Delete"),
            isDestructive: true,
            cancel: String(localized: "Cancel"),
        ) { [weak self] in
            self?.run {
                for snapshot in snapshots {
                    try await library.deleteSnapshot(of: machine, name: snapshot.name)
                }
            }
        }
    }

    private func reload() async {
        #if DEBUG
            if VPhoneLaunchpadPreview.isActive {
                let snapshots = VPhoneLaunchpadPreview.snapshots
                list.snapshots = snapshots
                list.selection = Set(snapshots.last.map { [$0.id] } ?? [])
                return
            }
        #endif
        do {
            let loaded = try await library.snapshots(of: machine)
            list.snapshots = loaded
            list.error = nil
            list.selection.formIntersection(loaded.map(\.id))
        } catch {
            list.error = VPhoneLaunchpadError.message(for: error)
        }
    }

    /// Runs one snapshot command, then reads the list again whatever it did.
    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await action()
            } catch is CancellationError {
            } catch {
                list.actionError = VPhoneLaunchpadError(actionFailure: error)
            }
            await reload()
        }
    }
}

// MARK: - State

/// The list as last read, and what is chosen in it.
@Observable
private final class VPhoneLaunchpadSnapshotList {
    /// Nil until the first list answers.
    var snapshots: [VPhoneLaunchpadMachineSnapshot]?
    var error: String?
    var selection: Set<VPhoneLaunchpadMachineSnapshot.ID> = []
    /// Empty keeps the order `vm snapshot list` returns; a header click replaces it.
    var sortOrder: [KeyPathComparator<VPhoneLaunchpadMachineSnapshot>] = []
    var actionError: VPhoneLaunchpadError?

    var selected: [VPhoneLaunchpadMachineSnapshot] {
        (snapshots ?? []).filter { selection.contains($0.id) }
    }

    /// Revert takes exactly one.
    var single: VPhoneLaunchpadMachineSnapshot? {
        selected.count == 1 ? selected[0] : nil
    }
}

nonisolated extension VPhoneLaunchpadMachineSnapshot {
    /// The Note column's order: snapshots without one first.
    var noteOrder: String {
        note ?? ""
    }
}
