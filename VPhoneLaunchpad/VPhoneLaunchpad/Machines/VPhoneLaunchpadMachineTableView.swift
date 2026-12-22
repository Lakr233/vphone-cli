import AppKit
import VPhoneInterfaceKit

// MARK: - Row

/// One row of the machine table: a machine, or an import that has none yet,
/// with the values its columns show, so every column sorts and a refresh that
/// changes none of them leaves the table alone.
struct VPhoneLaunchpadMachineRow: Identifiable, Equatable {
    let id: VPhoneLaunchpadMachinePath
    let isImport: Bool
    // The columns sort by the `nonisolated` ones.
    nonisolated let name: String
    nonisolated let libraryRoot: String
    /// The iOS sort key; empty for a machine not yet restored, or an import.
    nonisolated let iosVersion: String
    /// The system and its build; nil for a machine not yet restored.
    var system: String?
    /// The Core Bundle version it runs with.
    nonisolated let bundle: String
    var bundleWarning: String?
    let runState: VPhoneLaunchpadMachineLibrary.RunState
    let progress: Double?
    var isDamaged = false
    /// Running, then busy, then stopped.
    nonisolated let state: Int
    var usage: VPhoneLaunchpadDiskUsage?
    /// Bytes only it holds; -1 while unknown.
    nonisolated let exclusive: Int64

    init(_ machine: VPhoneLaunchpadMachine, in model: VPhoneLaunchpadModel) {
        let library = model.machines
        let version = library.bundleVersion(for: machine.path)
        id = machine.path
        isImport = false
        name = machine.name
        libraryRoot = machine.libraryRoot
        iosVersion = machine.iosVersion
        system = machine.restoreInfo.map { "\(machine.osName) \($0.ios.version) (\($0.ios.build))" }
        bundle = version ?? ""
        bundleWarning = VPhoneLaunchpadMachineBundleView.warning(for: machine.path, version: version, in: model)
        runState = library.state(of: machine.path)
        progress = library.progress(of: machine.path)
        isDamaged = library.isDamaged(machine.path)
        state = Self.order(of: runState)
        usage = library.diskUsage[machine.path]
        exclusive = usage?.exclusive ?? -1
    }

    init(importing item: VPhoneLaunchpadMachineLibrary.Import) {
        id = item.row
        isImport = true
        name = item.name
        libraryRoot = item.libraryRoot
        iosVersion = ""
        bundle = ""
        runState = item.state
        progress = item.progress
        state = Self.order(of: runState)
        exclusive = -1
    }

    private static func order(of state: VPhoneLaunchpadMachineLibrary.RunState) -> Int {
        switch state {
        case .running: 0
        case .busy: 1
        case .stopped: 2
        }
    }
}

// MARK: - Table

/// The machines and, after them, the imports under way.
final class VPhoneLaunchpadMachineTableView: NSView {
    private static let locationColumn = 1

    private let model: VPhoneLaunchpadModel
    private let table: VPhoneTableView<VPhoneLaunchpadMachineRow>
    private var showsLocation = true

    /// - Parameter onDelete: Edit > Delete and the Delete key.
    init(model: VPhoneLaunchpadModel, onDelete: @escaping () -> Void) {
        self.model = model
        table = VPhoneTableView(Self.columns)
        super.init(frame: .zero)
        table.onSelectionChange = { [model] in model.machines.selection = $0 }
        // Empty keeps the order `vm list` returns; a header click replaces it.
        table.onSortOrderChange = { [weak self] _ in self?.update() }
        table.contextMenu = { [weak self] in self?.contextMenu(for: $0) ?? [] }
        table.primaryAction = { [model] paths in
            let library = model.machines
            library.start(library.machines.filter { paths.contains($0.path) && library.state(of: $0.path) == .stopped })
        }
        table.onDelete = { onDelete() }
        embed(table)
        observe { $0.update() }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func focus() {
        table.focus()
    }

    /// The machines in the header's order, then the imports, which have no
    /// machine yet, in the order they were queued.
    private func update() {
        let library = model.machines
        let rows = library.machines.map { VPhoneLaunchpadMachineRow($0, in: model) }.sorted(using: table.sortOrder)
            + library.imports.map(VPhoneLaunchpadMachineRow.init(importing:))
        if rows != table.rows {
            table.setRows(rows)
        }
        table.selection = library.selection
        if showsLocation != library.spansLibraries {
            showsLocation = library.spansLibraries
            table.setColumnHidden(Self.locationColumn, !showsLocation)
        }
    }

    private func contextMenu(for paths: Set<VPhoneLaunchpadMachinePath>) -> [NSMenuItem] {
        let library = model.machines
        let importing = library.imports.filter { paths.contains($0.row) }
        guard !importing.isEmpty else {
            return VPhoneLaunchpadMachineActions.items(
                model: model,
                machines: library.machines.filter { paths.contains($0.path) },
            )
        }
        let title = importing.count == 1
            ? String(localized: "Stop Importing")
            : String(localized: "Stop \(importing.count) Imports")
        return [
            VPhoneMenuItem(title) {
                for item in importing {
                    library.cancelImport(item.id)
                }
            },
        ]
    }

    // MARK: - Columns

    private static var columns: [VPhoneTableColumn<VPhoneLaunchpadMachineRow>] {
        [
            .text(
                String(localized: "Name"), min: 90, ideal: 140,
                sort: KeyPathComparator(\.name, comparator: .localizedStandard),
                truncation: .byTruncatingTail,
                color: { $0.isImport ? .secondaryLabelColor : .labelColor },
            ) { $0.name },
            .text(
                String(localized: "Location"), min: 80, ideal: 110,
                sort: KeyPathComparator(\.libraryRoot, comparator: .localizedStandard),
                help: { VPhoneLaunchpadHostSetup.abbreviated(URL(fileURLWithPath: $0.libraryRoot, isDirectory: true)) },
            ) { VPhoneLaunchpadMachineLocations.volumeName($0.libraryRoot) },
            // Standard comparison orders 18.10 after 18.9.
            .text(
                String(localized: "OS"), min: 130, ideal: 150,
                sort: KeyPathComparator(\.iosVersion, comparator: .localizedStandard),
                truncation: .byTruncatingTail,
            ) { $0.system ?? "—" },
            .custom(
                String(localized: "Core Bundle"), min: 60, ideal: 70,
                sort: KeyPathComparator(\.bundle, comparator: .localizedStandard),
            ) {
                VPhoneLaunchpadMachineBundleView()
            } update: { view, row in
                view.show(row.bundle.isEmpty ? nil : row.bundle, warning: row.bundleWarning)
            },
            .custom(
                String(localized: "State"), min: 100, ideal: 120,
                sort: KeyPathComparator(\.state),
            ) {
                VPhoneLaunchpadMachineStateView()
            } update: { view, row in
                view.show(row.runState, progress: row.progress, isDamaged: row.isDamaged)
            },
            // What deleting the machine frees: a clone of a template shares
            // the rest.
            .text(
                String(localized: "Exclusive"), min: 70, ideal: 80,
                sort: KeyPathComparator(\.exclusive),
                style: .digits(),
                color: { $0.usage?.exclusive == nil ? .secondaryLabelColor : .labelColor },
                help: { row in
                    row.usage.map {
                        String(localized: "\(VPhoneLaunchpadDiskUsage.format($0.allocated)) allocated; the rest is shared with its template or clones.")
                    }
                },
            ) { $0.usage?.exclusive.map { VPhoneLaunchpadDiskUsage.format($0) } ?? "—" },
        ]
    }
}
