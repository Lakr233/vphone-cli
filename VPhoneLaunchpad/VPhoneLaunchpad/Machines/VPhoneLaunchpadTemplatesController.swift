import AppKit
import Observation
import VPhoneInterfaceKit

// MARK: - Templates

/// Every library's machine templates, from `vm template list --json`, and what
/// is left of builds that stopped before they finished, with Delete. New
/// Machine builds a template the first time a combination of firmware, preset,
/// disk size and slimming is asked for, and clones every later machine with
/// that combination from it.
final class VPhoneLaunchpadTemplatesController: VPhoneSheetController {
    @Observable
    final class State {
        var selection: Set<VPhoneLaunchpadTemplateRow.ID> = []
        /// Empty keeps the order the rows are built in; a header click replaces it.
        var sortOrder: [KeyPathComparator<VPhoneLaunchpadTemplateRow>] = []
        var isDeleting = false
        var isUpgrading = false
        var actionError: VPhoneLaunchpadError?
    }

    private let library: VPhoneLaunchpadMachineLibrary
    private let state = State()

    init(model: VPhoneLaunchpadModel) {
        library = model.machines
        super.init(title: String(localized: "Templates"), width: VPhoneLaunchpadSheetSize.wide)
    }

    /// The builds no create holds any more come first: they only take space.
    private var rows: [VPhoneLaunchpadTemplateRow] {
        let builds = library.templateBuilds.filter { !$0.build.active }.map { leftover in
            VPhoneLaunchpadTemplateRow(name: leftover.build.name, path: leftover.build.path, libraryRoot: leftover.libraryRoot)
        }
        let templates = (library.templates ?? []).map { template in
            VPhoneLaunchpadTemplateRow(
                name: template.id, path: template.path, libraryRoot: template.libraryRoot, template: template,
            )
        }
        return (builds + templates).sorted(using: state.sortOrder)
    }

    private var selected: [VPhoneLaunchpadTemplateRow] {
        rows.filter { state.selection.contains($0.id) }
    }

    private var upgradableRows: [VPhoneLaunchpadTemplateRow] {
        rows.filter { $0.template?.canUpgrade == true }
    }

    private var selectedUpgradable: [VPhoneLaunchpadTemplateRow] {
        selected.filter { $0.template?.canUpgrade == true }
    }

    private var isBusy: Bool {
        state.isDeleting || state.isUpgrading
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let content = VPhoneStackView.vertical(spacing: 0, [])
        content.addFullWidth(switcher)
        content.addFullWidth(note)
        install(
            content: content,
            accessory: [upgradeButton, deleteButton],
            actions: [VPhoneButton(String(localized: "Done")) { [weak self] in self?.dismissSheet() }.asDefault()],
        )
        view.height(480)

        observe { $0.updateList() }
        observe { $0.updateSelection() }
        alertErrors { [state] in state.actionError } clear: { [state] in state.actionError = nil }
        task { [weak self] in await self?.reload() }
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
        String(localized: "No Templates"),
        symbol: "square.stack.3d.up",
        message: String(localized: "New Machine builds a template the first time it creates a machine from a firmware, and clones every later machine with the same options from it."),
    )
    private lazy var failure = VPhoneEmptyStateView(actions: [
        VPhoneButton(String(localized: "Try Again")) { [weak self] in
            Task { await self?.reload() }
        },
    ])
    private lazy var table = makeTable()

    private func updateList() {
        let rows = rows
        guard !rows.isEmpty else {
            if let error = library.templatesError {
                failure.setFailure(String(localized: "Unable to List Templates"), output: error)
                switcher.show(failure)
            } else if library.templates == nil {
                switcher.show(loading)
            } else {
                switcher.show(empty)
            }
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

    /// One line per template. Machines do not depend on their template, so
    /// no column looks them up. The widths together fit the sheet, or the state
    /// would be past its edge.
    private func makeTable() -> VPhoneTableView<VPhoneLaunchpadTemplateRow> {
        let table = VPhoneTableView<VPhoneLaunchpadTemplateRow>([
            .text(
                String(localized: "Device"), min: 70, ideal: 72,
                sort: KeyPathComparator(\.template?.key.device),
                truncation: .byTruncatingTail,
            ) { $0.template?.key.device ?? "" },
            .text(
                String(localized: "Template"), min: 90, ideal: 98,
                sort: KeyPathComparator(\.name),
                style: .mono(NSFont.systemFontSize, color: .secondaryLabelColor),
                truncation: .byTruncatingTail,
                help: { $0.template.map(Self.origin) ?? $0.path },
            ) { $0.name },
            .text(
                String(localized: "OS"), min: 110, ideal: 136,
                sort: KeyPathComparator(\.template?.key.iOSVersion),
                truncation: .byTruncatingTail,
                help: { $0.template.map { "cloudOS \($0.key.cloudOSVersion) (\($0.key.cloudOSBuild))" } ?? String(localized: "Unfinished build") },
            ) { row in
                row.template.map { "\($0.key.osName) \($0.key.iOSVersion) (\($0.key.iOSBuild))" }
                    ?? String(localized: "Unfinished build")
            },
            .text(
                String(localized: "Preset"), min: 60, ideal: 60,
                sort: KeyPathComparator(\.template?.key.patchPreset),
                truncation: .byTruncatingTail,
            ) { $0.template?.key.patchPreset ?? "" },
            .text(
                String(localized: "Disk"), min: 50, ideal: 50,
                sort: KeyPathComparator(\.template?.key.diskSizeGB),
                alignment: .right,
                style: .digits(),
            ) { $0.template.map { "\($0.key.diskSizeGB) GB" } ?? "" },
            .text(
                String(localized: "Slimming"), min: 100, ideal: 116,
                sort: KeyPathComparator(\.template?.key.slimming.summary),
                truncation: .byTruncatingTail,
                help: { $0.template.map { Self.slimmingHelp($0.key.slimming) } },
            ) { $0.template?.key.slimming.summary ?? "" },
            .text(
                String(localized: "Size"), min: 50, ideal: 60,
                sort: KeyPathComparator(\.template?.allocatedBytes),
                alignment: .right,
                style: .digits(),
                help: { [weak self] in $0.template.flatMap { self?.sizeHelp($0) } },
            ) { $0.template.map { VPhoneLaunchpadDiskUsage.format($0.allocatedBytes) } ?? "" },
            // The icon alone: the line below the table says what it stands for.
            .custom(
                String(localized: "State"), min: 40, max: 40,
                sort: KeyPathComparator(\.staleOrder),
            ) {
                VPhoneStackView.horizontal(spacing: 0, [VPhoneLaunchpadStatusView(), VPhoneSpacer()])
            } update: { (cell: VPhoneStackView, row) in
                let state = Self.stateHelp(row)
                cell.toolTip = state
                guard let icon = cell.arrangedSubviews.first as? VPhoneLaunchpadStatusView else { return }
                icon.status = row.staleOrder == 0 ? .passed : .warning
                icon.label = state
            },
        ])
        table.onSelectionChange = { [state] in state.selection = $0 }
        table.onSortOrderChange = { [state] in state.sortOrder = $0 }
        table.contextMenu = { [weak self] in self?.contextMenu(for: $0) ?? [] }
        table.onDelete = { [weak self] in
            if let self {
                confirmDeletion(of: selected)
            }
        }
        return table
    }

    private func contextMenu(for ids: Set<VPhoneLaunchpadTemplateRow.ID>) -> [NSMenuItem] {
        let targets = rows.filter { ids.contains($0.id) }
        let upgradable = targets.filter { $0.template?.canUpgrade == true }
        return [
            VPhoneMenuItem(String(localized: "Show in Finder"), isEnabled: !ids.isEmpty) {
                NSWorkspace.shared.activateFileViewerSelecting(targets.map { URL(fileURLWithPath: $0.path, isDirectory: true) })
            },
            VPhoneMenuItem(
                String(localized: "Upgrade"),
                isEnabled: !upgradable.isEmpty && !isBusy,
            ) { [weak self] in
                Task { await self?.upgrade(upgradable) }
            },
            .separator(),
            VPhoneMenuItem(
                String(localized: "Delete…"),
                isEnabled: !ids.isEmpty && !isBusy,
                isDestructive: true,
            ) { [weak self] in self?.confirmDeletion(of: targets) },
        ]
    }

    /// What the identifier's tooltip says: when, from what and with which
    /// bundle the template was built.
    private static func origin(_ template: VPhoneLaunchpadTemplate) -> String {
        var lines = [String(localized: "Created \(template.created.formatted(date: .abbreviated, time: .shortened))")]
        if let sources = template.sources {
            lines.append(String(localized: "Built from \(URL(string: sources.iPhone)?.lastPathComponent ?? sources.iPhone) and cloudOS \(template.key.cloudOSVersion) (\(template.key.cloudOSBuild))."))
        }
        lines.append(String(localized: "Built with Core Bundle \(template.builtWithBundleVersion ?? "—"); every machine from it shares its SEP root secret and Data volume keys."))
        lines.append(template.path)
        return lines.joined(separator: "\n")
    }

    // MARK: - Selection

    private lazy var upgradeButton = VPhoneButton(
        String(localized: "Upgrade"),
        help: String(localized: "Refresh upgradable templates offline to match the current Core Bundle without a restore."),
    ) { [weak self] in
        guard let self else { return }
        let targets = selectedUpgradable.isEmpty ? upgradableRows : selectedUpgradable
        Task { await self.upgrade(targets) }
    }

    private lazy var deleteButton = VPhoneButton(
        String(localized: "Delete…"),
        help: String(localized: "Delete the selected templates. Machines created from them keep working."),
    ) { [weak self] in
        if let self {
            confirmDeletion(of: selected)
        }
    }

    private let note = VPhoneLaunchpadSheetNoteView()

    /// What the state of the one that is selected means.
    private func updateSelection() {
        let selected = selected
        let upgradable = upgradableRows
        let selectedUpgradable = selectedUpgradable
        upgradeButton.title = !selectedUpgradable.isEmpty || upgradable.count <= 1
            ? String(localized: "Upgrade")
            : String(localized: "Upgrade All")
        upgradeButton.isEnabled = !upgradable.isEmpty && !isBusy
        deleteButton.isEnabled = !selected.isEmpty && !isBusy
        note.show(selected.count == 1 ? Self.stateNote(selected[0]) : nil)
    }

    private static func stateNote(_ row: VPhoneLaunchpadTemplateRow) -> VPhoneFormMessage {
        guard let template = row.template else {
            return .warning(String(localized: "A template build stopped before it finished: \(row.name)"))
        }
        if template.canUpgrade {
            return .warning(String(localized: "Offline upgrade available: \(template.upgradeReasons.joined(separator: "; ")). Upgrade refreshes this template without a restore."))
        }
        guard template.stale else {
            return VPhoneFormMessage(String(localized: "Current: new machines with the same options are cloned from it."))
        }
        return .warning(String(localized: "Outdated: \(template.staleReasons.joined(separator: "; ")). New machines get a new template; this one only takes space."))
    }

    // MARK: - Confirmations

    private func confirmDeletion(of rows: [VPhoneLaunchpadTemplateRow]) {
        guard !rows.isEmpty, !isBusy else {
            return
        }
        view.window?.confirm(
            rows.count > 1
                ? String(localized: "Delete \(rows.count) Templates?")
                : rows[0].template == nil
                ? String(localized: "Delete the unfinished template build?")
                : String(localized: "Delete template \(rows[0].name)?"),
            rows.map(deletionMessage).joined(separator: "\n\n"),
            action: String(localized: "Delete"),
            isDestructive: true,
            cancel: String(localized: "Cancel"),
        ) { [weak self] in
            guard let self else {
                return
            }
            // Every one is deleted, also when the sheet closes meanwhile.
            Task {
                for row in rows {
                    guard await self.delete(row.name, in: row.libraryRoot) else {
                        break
                    }
                }
            }
        }
    }

    // MARK: - Text

    /// What the icon in the State column says when asked.
    private static func stateHelp(_ row: VPhoneLaunchpadTemplateRow) -> String {
        guard let template = row.template else {
            return String(localized: "Unfinished build")
        }
        if template.canUpgrade {
            return String(localized: "Upgrade Available") + "\n" + template.upgradeReasons.joined(separator: "\n")
        }
        return template.stale
            ? String(localized: "Outdated") + "\n" + template.staleReasons.joined(separator: "\n")
            : String(localized: "Current")
    }

    private static func slimmingHelp(_ slimming: VPhoneLaunchpadTemplate.Slimming) -> String {
        var lines: [String] = []
        if slimming.tier != "none" {
            lines.append(String(localized: "Trim: \(slimming.trimTier)"))
        }
        lines.append(String(localized: "Service profile: \(slimming.serviceProfile)"))
        if !slimming.removedApps.isEmpty {
            lines.append(String(localized: "Removed: \(slimming.removedApps.map(VPhoneLaunchpadSlimming.appName).joined(separator: ", "))"))
        }
        return lines.joined(separator: "\n")
    }

    private func sizeHelp(_ template: VPhoneLaunchpadTemplate) -> String {
        guard let exclusive = library.usage(of: template)?.exclusive else {
            return String(localized: "Allocated on disk.")
        }
        return String(localized: "Allocated on disk; deleting it frees about \(VPhoneLaunchpadDiskUsage.format(exclusive)), the blocks no machine shares, once no local Time Machine snapshot keeps them.")
    }

    private func deletionMessage(_ row: VPhoneLaunchpadTemplateRow) -> String {
        guard let template = row.template else {
            return String(localized: "Its restored disk is deleted. A machine that needs this template builds it again.")
        }
        var parts: [String] = []
        parts.append(String(localized: "Machines created from it keep working: they share its blocks but do not need it."))
        if let exclusive = library.usage(of: template)?.exclusive {
            parts.append(String(localized: "Deleting it frees about \(VPhoneLaunchpadDiskUsage.format(exclusive)), once no local Time Machine snapshot keeps those blocks; the blocks its machines share are freed once they change or are deleted."))
        }
        parts.append(String(localized: "The next machine with its options builds a new template, which takes a restore."))
        return String(sentences: parts)
    }

    // MARK: - Actions

    private func reload() async {
        #if DEBUG
            if VPhoneLaunchpadPreview.isActive {
                library.applyPreviewTemplates()
                if state.selection.isEmpty, let first = VPhoneLaunchpadPreview.templates.first {
                    state.selection = [first.path]
                }
                return
            }
        #endif
        await library.refreshTemplates()
        state.selection.formIntersection(rows.map(\.id))
    }

    /// False when it failed, so a batch stops there.
    private func delete(_ name: String, in root: String) async -> Bool {
        guard !isBusy else {
            return false
        }
        state.isDeleting = true
        defer { state.isDeleting = false }
        do {
            try await library.deleteTemplate(name, in: root)
        } catch is CancellationError {
            return false
        } catch {
            state.actionError = VPhoneLaunchpadError(actionFailure: error)
            await reload()
            return false
        }
        await reload()
        return true
    }

    private func upgrade(_ targets: [VPhoneLaunchpadTemplateRow]) async {
        guard !targets.isEmpty, !isBusy else {
            return
        }
        state.isUpgrading = true
        defer { state.isUpgrading = false }
        for row in targets {
            do {
                try await library.upgradeTemplate(row.name, in: row.libraryRoot)
            } catch is CancellationError {
                break
            } catch {
                state.actionError = VPhoneLaunchpadError(actionFailure: error)
                break
            }
        }
        await reload()
    }
}

// MARK: - Row

/// A line of the table: a template, or what is left of a build that stopped
/// before it finished.
nonisolated struct VPhoneLaunchpadTemplateRow: Identifiable {
    /// The template's identifier, or the name of the build's folder.
    let name: String
    let path: String
    let libraryRoot: String
    /// Nil for a build.
    var template: VPhoneLaunchpadTemplate?

    var id: String {
        path
    }

    /// The State column's order: current, then upgradable, then outdated and unfinished.
    var staleOrder: Int {
        guard let template else { return 2 }
        if template.canUpgrade { return 1 }
        return template.stale ? 2 : 0
    }
}
