import AppKit
import Observation
import VPhoneInterfaceKit

// MARK: - Downloaded Firmware

/// The IPSWs `fw prepare` has downloaded, with Delete. The files are those in
/// the shared IPSW cache and in the `ipsws` folder beside each library,
/// named by their BuildManifest and, when the default Core Bundle's `fw
/// catalog` lists them, by the catalog. A machine uses an IPSW when its
/// restore-info.json names that release (and its product type is among the
/// IPSW's), or when its creation was given the IPSW as a source.
final class VPhoneLaunchpadIPSWCacheController: VPhoneSheetController {
    @Observable
    final class State {
        /// Nil until the first scan answers.
        var scan: VPhoneLaunchpadIPSWCache.Scan?
        var catalog: VPhoneLaunchpadIPSWCatalogNames?
        var selection: Set<VPhoneLaunchpadIPSWRow.ID> = []
        /// Empty keeps the order the rows are built in; a header click replaces it.
        var sortOrder: [KeyPathComparator<VPhoneLaunchpadIPSWRow>] = []
        var isDeleting = false
        var actionError: VPhoneLaunchpadError?
    }

    private let model: VPhoneLaunchpadModel
    private let library: VPhoneLaunchpadMachineLibrary
    private let state = State()

    init(model: VPhoneLaunchpadModel) {
        self.model = model
        library = model.machines
        super.init(title: String(localized: "Downloaded Firmware"), width: VPhoneLaunchpadSheetSize.wide)
    }

    private var rows: [VPhoneLaunchpadIPSWRow] {
        guard let scan = state.scan else {
            return []
        }
        return VPhoneLaunchpadIPSWRows.rows(scan.ipsws, catalog: state.catalog, uses: uses(scan), isCreating: library.hasActiveCreation)
            .sorted(using: state.sortOrder)
    }

    private var selected: [VPhoneLaunchpadIPSWRow] {
        rows.filter { state.selection.contains($0.id) }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let content = VPhoneStackView.vertical(spacing: 0, [])
        content.addFullWidth(switcher)
        content.addFullWidth(warningNote)
        install(
            content: content,
            accessory: [deleteButton],
            actions: [VPhoneButton(String(localized: "Done")) { [weak self] in self?.dismissSheet() }.asDefault()],
        )
        view.height(440)

        observe { $0.updateList() }
        observe { $0.updateSelection() }
        alertErrors { [state] in state.actionError } clear: { [state] in state.actionError = nil }
        // Again whenever the machines or creations change, and every few
        // seconds while a creation runs, since its download grows.
        task(id: { [weak self] in self?.scanKey }) { [weak self, library] in
            await self?.rescan()
            while library.hasActiveCreation, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                await self?.rescan()
            }
        }
        task(id: { [model] in model.bundles.defaultVersion }) { [weak self] in await self?.loadCatalog() }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if switcher.current === table {
            table.focus()
        }
    }

    // MARK: - List

    private let switcher = VPhoneSwitcherView()
    private let loading = VPhoneLoadingView(size: .small)
    private let empty = VPhoneEmptyStateView(
        String(localized: "No Downloaded Firmware"),
        symbol: "briefcase",
        message: String(localized: "The IPSWs a machine is created from are downloaded into the IPSW cache and listed here."),
    )
    private lazy var table = makeTable()

    private func updateList() {
        guard state.scan != nil else {
            switcher.show(loading)
            return
        }
        let rows = rows
        guard !rows.isEmpty else {
            switcher.show(empty)
            return
        }
        table.setRows(rows)
        table.sortOrder = state.sortOrder
        table.selection = state.selection
        if switcher.current !== table {
            switcher.show(table)
            table.focus()
        }
    }

    private func makeTable() -> VPhoneTableView<VPhoneLaunchpadIPSWRow> {
        let table = VPhoneTableView<VPhoneLaunchpadIPSWRow>([
            .text(
                String(localized: "Image"), min: 140, ideal: 230,
                sort: KeyPathComparator(\.title),
                help: { $0.fileName },
            ) { $0.isDownloading ? String(localized: "\($0.title) (partial download)") : $0.title },
            .text(
                String(localized: "Kind"), min: 60, ideal: 80,
                sort: KeyPathComparator(\.kindLabel),
                truncation: .byTruncatingTail,
            ) { $0.kindLabel },
            .text(
                String(localized: "Device"), min: 70, ideal: 110,
                sort: KeyPathComparator(\.devices),
                truncation: .byTruncatingTail,
            ) { $0.devices },
            .text(
                String(localized: "Size"), min: 56, ideal: 64,
                sort: KeyPathComparator(\.size),
                alignment: .right,
                style: .digits(),
            ) { Self.size($0.size) },
            .custom("", min: 20, max: 20) {
                let button = VPhoneButton(
                    symbol: "arrow.up.right.circle.fill",
                    look: .borderless,
                    help: String(localized: "Show in Finder"),
                )
                button.contentTintColor = .secondaryLabelColor
                return button
            } update: { [weak self] (button: VPhoneButton, row) in
                button.onPress = { self?.showInFinder([row.id]) }
            },
        ])
        table.onSelectionChange = { [state] in state.selection = $0 }
        table.onSortOrderChange = { [state] in state.sortOrder = $0 }
        table.contextMenu = { [weak self] in self?.contextMenu(for: $0) ?? [] }
        table.onDelete = { [weak self] in self?.confirmDeletion() }
        return table
    }

    private func contextMenu(for ids: Set<VPhoneLaunchpadIPSWRow.ID>) -> [NSMenuItem] {
        [
            VPhoneMenuItem(String(localized: "Show in Finder"), isEnabled: !ids.isEmpty) { [weak self] in
                self?.showInFinder(ids)
            },
            .separator(),
            VPhoneMenuItem(
                String(localized: "Delete…"),
                isEnabled: !ids.isEmpty && !state.isDeleting,
                isDestructive: true,
            ) { [weak self] in
                self?.state.selection = ids
                self?.confirmDeletion()
            },
        ]
    }

    private func showInFinder(_ ids: Set<VPhoneLaunchpadIPSWRow.ID>) {
        let urls = (state.scan?.ipsws ?? []).filter { ids.contains($0.id) }.map(\.url)
        if !urls.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - Selection

    private lazy var deleteButton = VPhoneButton(
        String(localized: "Delete…"),
        help: String(localized: "Delete the selected IPSWs from the IPSW cache."),
    ) { [weak self] in self?.confirmDeletion() }

    private let warningNote = VPhoneLaunchpadSheetNoteView(symbol: "exclamationmark.triangle", label: .wrapping())

    private func updateSelection() {
        let selected = selected
        deleteButton.isEnabled = !selected.isEmpty && !state.isDeleting
        // What deleting the selection would break, for the first row it would.
        let warning = selected.lazy.compactMap(\.deletionWarning).first
        warningNote.label.text = warning ?? ""
        warningNote.isHidden = warning == nil
    }

    // MARK: - Data

    /// Changes when a scan, or the uses read from the library, would change.
    private var scanKey: [String] {
        let machines = library.machines.map { machine in
            "\(machine.libraryRoot)/\(machine.name):\(machine.restoreInfo.map { "\($0.ios.build)+\($0.cloudOS.build)" } ?? "")"
        }
        let creations = library.creations.map { path, creation in
            "\(path.libraryRoot)/\(path.name):\(creation.isRunning):\(creation.isFinished)"
        }
        return [library.hasListed ? "listed" : "unlisted"] + library.roots + machines + creations.sorted()
    }

    private func rescan() async {
        #if DEBUG
            if VPhoneLaunchpadPreview.isActive {
                state.scan = VPhoneLaunchpadPreview.ipswScan
                if state.selection.isEmpty, let preview = VPhoneLaunchpadPreview.ipswSelection {
                    state.selection = [preview]
                }
                return
            }
        #endif
        do {
            let scan = try await VPhoneLaunchpadIPSWCache.scan(
                libraryRoots: library.roots,
                machineFolders: library.machines.map(\.path.url),
            )
            state.scan = scan
            state.selection.formIntersection(scan.ipsws.map(\.id))
        } catch {
            // Cancelled: the sheet closed or the machines changed again.
        }
    }

    /// Each listed machine, with the sources of its creation if it has one,
    /// then each creation whose machine is not listed yet.
    private func uses(_ scan: VPhoneLaunchpadIPSWCache.Scan) -> [VPhoneLaunchpadIPSWUse] {
        var uses: [VPhoneLaunchpadIPSWUse] = []
        for machine in library.machines {
            let creation = library.creations[machine.path]
            uses.append(VPhoneLaunchpadIPSWUse(
                machine: machine.name,
                productType: scan.productTypes[machine.path.url.path],
                ios: machine.restoreInfo.map { .init(version: $0.ios.version, build: $0.ios.build) },
                cloudOS: machine.restoreInfo.map { .init(version: $0.cloudOS.version, build: $0.cloudOS.build) },
                sources: creation.map { [$0.options.iphoneSource, $0.options.cloudOSSource] } ?? [],
                isCreating: creation?.isRunning == true,
                needsSources: creation.map { !$0.isFinished } ?? false,
            ))
        }
        for (path, creation) in library.creations where !library.machines.contains(where: { $0.path == path }) {
            uses.append(VPhoneLaunchpadIPSWUse(
                machine: path.name,
                sources: [creation.options.iphoneSource, creation.options.cloudOSSource],
                isCreating: creation.isRunning,
                needsSources: !creation.isFinished,
            ))
        }
        return uses
    }

    // MARK: - Catalog

    /// The catalog names of each Core Bundle version, read once per session.
    private static var catalogs: [String: VPhoneLaunchpadIPSWCatalogNames] = [:]

    private func loadCatalog() async {
        #if DEBUG
            if VPhoneLaunchpadPreview.isActive {
                state.catalog = VPhoneLaunchpadPreview.catalog.map(VPhoneLaunchpadIPSWCatalogNames.init)
                return
            }
        #endif
        guard let version = model.bundles.defaultVersion,
              let commandLine = model.bundles.commandLine(version: version)
        else {
            return
        }
        if let known = Self.catalogs[version] {
            state.catalog = known
            return
        }
        // Without a catalog the rows are named from their manifests.
        guard let result = try? await commandLine.run(["fw", "catalog", "--json"], recordInHistory: false),
              result.succeeded, let data = result.jsonData,
              let report = try? JSONDecoder().decode(VPhoneLaunchpadFirmwareCatalog.self, from: data)
        else {
            return
        }
        let names = VPhoneLaunchpadIPSWCatalogNames(report)
        Self.catalogs[version] = names
        state.catalog = names
    }

    // MARK: - Deleting

    /// Always asks first; the confirmation says what the deletion breaks.
    private func confirmDeletion() {
        let rows = selected
        guard !rows.isEmpty, !state.isDeleting else {
            return
        }
        view.window?.confirm(
            rows.count == 1
                ? String(localized: "Delete \(rows[0].title)?")
                : String(localized: "Delete \(rows.count) IPSWs?"),
            rows.map(VPhoneLaunchpadIPSWRows.deletionMessage).joined(separator: "\n\n"),
            action: String(localized: "Delete \(Self.size(rows.reduce(0) { $0 + $1.size }))"),
            isDestructive: true,
            cancel: String(localized: "Cancel"),
        ) { [weak self] in Task { await self?.delete(rows) } }
    }

    /// Stops at the first IPSW that cannot be removed.
    private func delete(_ rows: [VPhoneLaunchpadIPSWRow]) async {
        guard !state.isDeleting, let scan = state.scan else {
            return
        }
        state.isDeleting = true
        defer { state.isDeleting = false }
        for row in rows {
            guard let file = scan.ipsws.first(where: { $0.id == row.id }) else {
                continue
            }
            let failure = String(localized: "Unable to Delete \(row.title)")
            do {
                try await VPhoneLaunchpadIPSWCache.removeIPSW(file.url, cacheDirectories: scan.cacheDirectories)
            } catch {
                state.actionError = VPhoneLaunchpadError(failure, detail: error.localizedDescription)
                break
            }
        }
        await rescan()
    }
}

extension VPhoneLaunchpadIPSWCatalogNames {
    /// Every iOS, iPadOS and cloudOS image the catalog names, the releases'
    /// own research board cloudOS included.
    init(_ catalog: VPhoneLaunchpadFirmwareCatalog) {
        self.init(images: catalog.guests.flatMap { device in
            device.pairings.flatMap { pairing in
                ([pairing.ios] + pairing.cloudOSImages).map { ($0.name, $0.url) }
            }
        })
    }
}
