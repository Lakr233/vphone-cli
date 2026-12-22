import AppKit
import Observation
import UniformTypeIdentifiers
import VPhoneInterfaceKit

/// The patch editor: a preset, and a checkmark for every patch the bundle
/// declares. New Machine opens it for a machine that does not exist yet, and
/// the inspector for one that does.
///
/// For an existing machine the choice is read from and saved to that machine
/// (`fw patches <vm>`, `fw set-patches <vm>`) with its own Core Bundle, and
/// the status line says how each change reaches it: guest patches at the next
/// guest environment update, the boot chain only with a restore.
///
/// The list is never a copy of the catalogue — it is whatever
/// `vphone-cli fw patches --json` reports, so a patch set added to the bundle
/// shows up here without a change to Launchpad. Only the boxes that differ from
/// the preset are kept, and switching preset re-bases them, since a difference
/// from the preset that is no longer active means nothing.
final class VPhoneLaunchpadPatchSettingsController: VPhoneSheetController {
    private let editor: VPhoneLaunchpadPatchEditor
    /// Hands the edited choice back; New Machine holds it until the VM exists,
    /// the inspector saves it to the machine.
    private let onSave: (VPhoneLaunchpadPatchSelection) -> Void
    /// The inspector shows a created machine's choice without changing it:
    /// its boot chain was patched when it was restored.
    private let isReadOnly: Bool

    /// - Parameters:
    ///   - initial: what the boxes start from.
    ///   - bundleVersion: the Core Bundle New Machine creates with; its
    ///     `vphone-cli` lists the patches. Nil reads the default version's.
    ///   - machine: the existing machine being edited, or nil in New Machine.
    init(
        model: VPhoneLaunchpadModel,
        initial: VPhoneLaunchpadPatchSelection,
        bundleVersion: String? = nil,
        machine: VPhoneLaunchpadMachinePath? = nil,
        isReadOnly: Bool = false,
        onSave: @escaping (VPhoneLaunchpadPatchSelection) -> Void,
    ) {
        editor = VPhoneLaunchpadPatchEditor(model: model, initial: initial, bundleVersion: bundleVersion, machine: machine)
        self.isReadOnly = isReadOnly
        self.onSave = onSave
        super.init(title: String(localized: "Patches"), width: VPhoneLaunchpadSheetSize.wide)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let content = VPhoneStackView.vertical(spacing: 0, [])
        for part in [makeHeader(), VPhoneDivider(), list, VPhoneDivider(), makeDetail()] {
            content.addFullWidth(part)
        }
        // The footer stretches what it holds; the text stays in the middle.
        let status = VPhoneStackView.horizontal([statusLabel.fillingRow()])
        install(content: content, accessory: [status], actions: makeActions())
        view.height(680)
        observe { $0.updateHeader() }
        observe { $0.updateList() }
        observe { $0.updateDetail() }
        observe { controller in
            let editor = controller.editor
            controller.statusLabel.text = editor.status
            controller.exportButton.isEnabled = editor.catalog != nil && !editor.isLoading && editor.selection.hasOverrides
            controller.saveButton.isEnabled = editor.catalog != nil
        }
        task { [editor] in await editor.load(preset: editor.selection.presetArgument) }
    }

    // MARK: - Header

    private lazy var preset = VPhonePopUp<String> { [weak self] in self?.choosePreset($0) }
    private let spinner = NSProgressIndicator.spinner(.small)
    private let featureStack = VPhoneStackView.horizontal([])
    private var features: [(feature: VPhoneLaunchpadPatchCatalog.Feature, box: VPhoneCheckbox)] = []

    private lazy var searchField = VPhoneSearchField(
        placeholder: String(localized: "Filter patches"),
    ) { [editor] in editor.setFilter($0) }

    private func makeHeader() -> NSView {
        let title = VPhoneLabel(String(localized: "Preset"))
        title.fixedWidth()
        preset.setAccessibilityLabel(title.text)
        let header = VPhoneStackView.horizontal(
            insets: NSEdgeInsets(horizontal: 16, vertical: 12),
            [title, preset, spinner, featureStack, VPhoneSpacer(), searchField.width(220)],
        )
        // More than the list, and less than the label, which it would stretch.
        header.setHuggingPriority(.init(500), for: .vertical)
        return header
    }

    private func updateHeader() {
        let catalog = editor.catalog
        let isEditable = !editor.isLoading && !isReadOnly
        preset.setPresets(catalog?.presets ?? [])
        preset.selected = editor.selection.preset
        preset.isEnabled = catalog != nil && isEditable
        spinner.isHidden = !editor.isLoading
        setFeatures(catalog?.offeredFeatures ?? [])
        for (feature, box) in features {
            box.isOn = catalog.map { editor.selection.isOn(feature, in: $0) } ?? false
            box.isEnabled = isEditable
        }
    }

    private func setFeatures(_ offered: [VPhoneLaunchpadPatchCatalog.Feature]) {
        guard offered != features.map(\.feature) else { return }
        features = offered.map { feature in
            (feature, VPhoneCheckbox(feature.title, help: feature.summary) { [editor] in editor.set(feature, on: $0) })
        }
        featureStack.setViews(features.map(\.box))
        featureStack.isHidden = features.isEmpty
    }

    private func choosePreset(_ identifier: String) {
        guard identifier == VPhoneLaunchpadPatchSelection.otherPresetTag else {
            editor.choosePreset(identifier)
            return
        }
        // The preset stays the one in use until a file is chosen.
        preset.selected = editor.selection.preset
        VPhoneLaunchpadPresetFilePanel.choose { [weak self] path in
            Task {
                if let error = await self?.editor.usePresetFile(path) {
                    self?.inform(String(localized: "Unable to Use This Preset File"), error)
                }
            }
        }
    }

    private func inform(_ title: String, _ message: String) {
        view.window?.inform(title, message, ok: String(localized: "OK"))
    }

    // MARK: - Patches

    private let list = VPhoneSwitcherView()
    private let empty = VPhoneEmptyStateView()
    private let loading = VPhoneLaunchpadPatchLoadingView()
    private lazy var table = makeTable()
    private var hasFocusedTable = false

    private func updateList() {
        guard editor.catalog != nil else {
            if let error = editor.loadError {
                empty.set(String(localized: "No Patch List"), symbol: "exclamationmark.triangle", message: error)
                list.show(empty)
            } else {
                list.show(loading)
            }
            return
        }
        let rows = editor.rows
        guard !rows.isEmpty else {
            empty.set(
                String(localized: "No Results for “\(editor.filter)”"),
                symbol: "magnifyingglass",
                message: String(localized: "Check the spelling or try a new search."),
            )
            list.show(empty)
            return
        }
        // A click on a row only moves the selection.
        if rows != table.rows {
            table.setRows(rows)
        }
        table.selection = editor.highlighted
        table.sortOrder = editor.sortOrder
        list.show(table)
        if !hasFocusedTable, view.window != nil {
            // Once: a filter that brings the table back is still being typed.
            hasFocusedTable = true
            table.focus()
        }
    }

    /// A flat table sorted by the order the bundle applies the patches, which
    /// already runs one set after another. A header click regroups it.
    private func makeTable() -> VPhoneTableView<VPhoneLaunchpadPatchRow> {
        let table = VPhoneTableView(columns)
        table.onSelectionChange = { [editor] in editor.highlighted = $0 }
        table.onSortOrderChange = { [editor] in editor.sortOrder = $0 }
        table.contextMenu = { [editor, isReadOnly] ids in
            [
                VPhoneMenuItem(String(localized: "Turn On"), isEnabled: !isReadOnly) { editor.set(ids, on: true) },
                VPhoneMenuItem(String(localized: "Turn Off"), isEnabled: !isReadOnly) { editor.set(ids, on: false) },
            ]
        }
        table.tableView.setAccessibilityLabel(String(localized: "Patches"))
        return table
    }

    private var columns: [VPhoneTableColumn<VPhoneLaunchpadPatchRow>] {
        let mono = VPhoneTextStyle.mono(12)
        return [
            .custom(
                String(localized: "On"), min: 36, max: 36,
                sort: KeyPathComparator(\.on),
            ) {
                let box = VPhoneCheckbox()
                box.setAccessibilityLabel(String(localized: "On"))
                return box
            } update: { [editor, isReadOnly] (box: VPhoneCheckbox, row) in
                box.isOn = row.on == 1
                box.isEnabled = !isReadOnly && row.isCarried
                box.onChange = { editor.set([row.id], on: $0) }
            },
            .text(
                String(localized: "Component"), min: 80, ideal: 130,
                sort: KeyPathComparator(\.patch.component, comparator: .localizedStandard),
                style: mono,
            ) { $0.patch.component },
            .text(
                String(localized: "Effect"), min: 40, ideal: 50,
                sort: KeyPathComparator(\.patch.effect, comparator: .localizedStandard),
                style: mono.colored(.secondaryLabelColor),
            ) { $0.patch.effect },
            .text(
                String(localized: "Name"), min: 140, ideal: 220,
                sort: KeyPathComparator(\.patch.name, comparator: .localizedStandard),
                style: mono,
                help: { $0.patch.identifier },
            ) { $0.patch.name },
            .custom(
                String(localized: "Patch"), min: 140, ideal: 200,
                sort: KeyPathComparator(\.patch.title, comparator: .localizedStandard),
                make: VPhoneLaunchpadPatchTitleView.init,
            ) { $0.show($1) },
            .text(
                String(localized: "Applies To"), min: 80, ideal: 110,
                sort: KeyPathComparator(\.patch.applicability, comparator: .localizedStandard),
                color: { $0.patch.isVersionGated ? .labelColor : .tertiaryLabelColor },
            ) { $0.patch.isVersionGated ? $0.patch.applicability : String(localized: "All") },
        ]
    }

    // MARK: - Detail

    private let detail = VPhoneLaunchpadNotesView(font: .preferredFont(forTextStyle: .caption1), spacing: 8)

    /// The footer's font and edges. As tall as the text: the table gives
    /// up the room.
    private func makeDetail() -> NSView {
        let pane = VPhoneStackView.vertical(insets: NSEdgeInsets(horizontal: 16, vertical: 12), [])
        pane.addFullWidth(detail)
        pane.setHuggingPriority(.required, for: .vertical)
        return pane
    }

    private func updateDetail() {
        let count = editor.highlighted.count
        let text = if count == 1, let patch = editor.catalog?.patch(editor.highlighted.first) {
            patch.summary
        } else if count > 1 {
            String(AttributedString(localized: "^[\(count) patch](inflect: true) selected. Control-click to turn them on or off together.").characters)
        } else {
            String(localized: "Select a patch to see what it changes.")
        }
        let warning = VPhoneLaunchpadNote.bootEssentialOff(editor.essentialOff, maxLines: 2)
        detail.notes = (warning.map { [$0] } ?? []) + [VPhoneLaunchpadNote(text: text)]
    }

    // MARK: - Actions

    private let statusLabel = VPhoneLabel.wrapping("", .caption, maxLines: 2)

    private lazy var exportButton = VPhoneButton(
        String(localized: "Export Preset…"),
        help: String(localized: "Save the preset with these changes, to choose later with Other…"),
    ) { [weak self] in self?.chooseExport() }

    private lazy var saveButton = VPhoneButton(String(localized: "Done")) { [weak self] in self?.commit() }.asDefault()

    private func makeActions() -> [NSView] {
        if isReadOnly {
            return [
                exportButton,
                VPhoneButton(String(localized: "Done")) { [weak self] in self?.dismissSheet() }.asDefault(),
            ]
        }
        return [
            exportButton,
            VPhoneButton(String(localized: "Cancel")) { [weak self] in self?.dismissSheet() }.asCancel(),
            saveButton,
        ]
    }

    /// Export Preset…: the preset with the boxes as they are now, saved or
    /// not, folded in by `fw export-preset`. The file's name is its identifier.
    private func chooseExport() {
        let arguments = editor.exportArguments
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Preset")
        panel.allowedContentTypes = [.propertyList]
        panel.nameFieldStringValue = "\(editor.selection.preset)-modified.plist"
        panel.isExtensionHidden = false
        panel.present { [weak self] url in
            Task {
                if let error = await self?.editor.export(arguments + ["--output", url.path]) {
                    self?.inform(String(localized: "Unable to Export the Preset"), error)
                }
            }
        }
    }

    private func commit() {
        let essentialOff = editor.essentialOff
        guard !essentialOff.isEmpty else {
            finish()
            return
        }
        view.window?.confirm(
            String(AttributedString(localized: "Leave ^[\(essentialOff.count) boot-essential patch](inflect: true) off?").characters),
            String(localized: "The machine may not boot without \(essentialOff.map(\.identifier).joined(separator: ", "))."),
            action: String(localized: "Leave Them Off"),
            isDestructive: true,
            cancel: String(localized: "Cancel"),
        ) { [weak self] in self?.finish() }
    }

    private func finish() {
        onSave(editor.selection)
        dismissSheet()
    }
}

// MARK: - Editor

/// The choice being edited, and the catalog its boxes are read against.
@Observable
private final class VPhoneLaunchpadPatchEditor {
    typealias Catalog = VPhoneLaunchpadPatchCatalog

    private let model: VPhoneLaunchpadModel
    private let bundleVersion: String?
    private let machine: VPhoneLaunchpadMachinePath?

    private(set) var selection: VPhoneLaunchpadPatchSelection
    private(set) var catalog: Catalog?
    private(set) var loadError: String?
    private(set) var isLoading = false
    private(set) var filter = ""
    /// Empty keeps the order the bundle applies the patches in; a header click
    /// replaces it.
    var sortOrder: [KeyPathComparator<VPhoneLaunchpadPatchRow>] = []
    /// The selected rows; the detail pane reads the summary of one.
    var highlighted: Set<String> = []
    /// What was on when the editor opened, so the status line can count what
    /// an edit to an existing machine changes. Taken from the first read.
    private var initiallyOn: Set<String>?

    init(
        model: VPhoneLaunchpadModel,
        initial: VPhoneLaunchpadPatchSelection,
        bundleVersion: String?,
        machine: VPhoneLaunchpadMachinePath?,
    ) {
        self.model = model
        selection = initial
        self.bundleVersion = bundleVersion
        self.machine = machine
    }

    var essentialOff: [Catalog.Patch] {
        catalog.map { selection.bootEssentialOff(in: $0) } ?? []
    }

    /// The patches that match the filter, in the header's order.
    var rows: [VPhoneLaunchpadPatchRow] {
        guard let catalog else { return [] }
        return catalog.patches(matching: filter)
            .map { patch in
                let isCarried = catalog.carries(patch)
                return VPhoneLaunchpadPatchRow(
                    patch: patch,
                    on: selection.isOn(patch) ? 1 : 0,
                    isCarried: isCarried,
                    note: isCarried ? nil : notCarriedNote(patch, in: catalog),
                )
            }
            .sorted(using: sortOrder)
    }

    /// Says which presets carry the set of a patch the active preset does not.
    private func notCarriedNote(_ patch: Catalog.Patch, in catalog: Catalog) -> String {
        let presets = catalog.carryingPresets(of: patch)
        if presets.isEmpty {
            return String(format: String(localized: "No bundled preset carries %@"), patch.patchSetName)
        }
        let titles = presets.map(\.displayTitle).joined(separator: ", ")
        return String(format: String(localized: "Needs a preset that carries %1$@: %2$@"), patch.patchSetName, titles)
    }

    /// What is on, what differs from the preset, and when the choice takes effect.
    var status: String {
        guard let catalog else {
            return ""
        }
        let on = catalog.patches.count(where: { selection.isOn($0) })
        var parts = [String(localized: "\(on) of \(catalog.patches.count) on")]
        if selection.hasOverrides {
            parts.append(String(localized: "\(selection.blocked.count) turned off, \(selection.allowed.count) turned on from the preset"))
        }
        if machine == nil {
            parts.append(String(localized: "Applied when the machine is installed"))
        } else if let initiallyOn {
            let changed = catalog.patches.filter { selection.isOn($0) != initiallyOn.contains($0.identifier) }
            let bootChain = changed.count(where: \.isBootChain)
            let guest = changed.count - bootChain
            if changed.isEmpty {
                parts.append(String(localized: "No change"))
            }
            if guest > 0 {
                parts.append(String(AttributedString(localized: "^[\(guest) guest patch](inflect: true) to apply with a guest environment update").characters))
            }
            if bootChain > 0 {
                parts.append(String(AttributedString(localized: "^[\(bootChain) boot chain patch](inflect: true) that only a restore applies").characters))
            }
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Editing

    /// A hidden patch leaves the selection, so the detail pane reads only
    /// a row the table shows.
    func setFilter(_ text: String) {
        guard text != filter else { return }
        filter = text
        if let catalog {
            highlighted.formIntersection(catalog.patches(matching: text).map(\.identifier))
        }
    }

    /// Turns each of the patches with these identifiers on or off. One the
    /// active preset does not carry stays as it is.
    func set(_ ids: Set<String>, on: Bool) {
        guard let catalog else {
            return
        }
        for patch in catalog.patches where ids.contains(patch.identifier) {
            selection.set(patch, on: on, in: catalog)
        }
    }

    func set(_ feature: Catalog.Feature, on: Bool) {
        if let catalog {
            selection.set(feature, on: on, in: catalog)
        }
    }

    /// Switching preset clears both override lists: the checkmarks are read as a
    /// difference from the preset, so a difference from the one just left behind
    /// would silently change meaning.
    func choosePreset(_ identifier: String) {
        guard identifier != selection.preset else {
            return
        }
        selection = VPhoneLaunchpadPatchSelection(preset: identifier)
        Task { await load(preset: identifier) }
    }

    /// Returns why the file could not be read. The choice is then as it was.
    func usePresetFile(_ path: String) async -> String? {
        let previous = selection
        selection = VPhoneLaunchpadPatchSelection(presetFile: path)
        guard let error = await load(preset: path, showsError: false), selection.presetFile == path else {
            return nil
        }
        selection = previous
        return error
    }

    // MARK: - vphone-cli

    private var commandLine: VPhoneLaunchpadCommandLine? {
        bundleVersion.map(model.bundles.commandLine(version:)) ?? model.bundles.commandLine()
    }

    /// Returns why the read failed. `showsError` false leaves that to the
    /// caller instead of replacing the list with it.
    @discardableResult
    func load(preset: String, showsError: Bool = true) async -> String? {
        isLoading = true
        defer { isLoading = false }
        do {
            let catalog = try await Catalog.read(using: commandLine, machine: machine, preset: preset)
            // A second switch of the picker may have overtaken this read.
            guard preset == selection.presetArgument else {
                return nil
            }
            if selection.presetFile != nil {
                selection.adoptFile(from: catalog)
            } else {
                selection.preset = catalog.activePreset
            }
            selection.normalize(against: catalog)
            if initiallyOn == nil {
                initiallyOn = Set(catalog.patches.filter { selection.isOn($0) }.map(\.identifier))
            }
            self.catalog = catalog
            // The detail pane reserves its space either way, so it starts with
            // something to read rather than a gap.
            if highlighted.isEmpty, let first = catalog.patches.first {
                highlighted = [first.identifier]
            }
            loadError = nil
            return nil
        } catch {
            let message = VPhoneLaunchpadError.message(for: error)
            if showsError {
                loadError = message
            }
            return message
        }
    }

    /// `fw export-preset`, without where to write it. With the machine
    /// named, a preset only it keeps a copy of resolves.
    var exportArguments: [String] {
        ["fw", "export-preset"] + (machine.map { [$0.name] } ?? [])
            + selection.setPatchesArguments + (machine?.libraryArguments ?? [])
    }

    /// Returns why the export failed.
    func export(_ arguments: [String]) async -> String? {
        guard let commandLine else {
            return String(localized: "No Core Bundle version is in use. Choose a version in Core Bundle.")
        }
        do {
            try await commandLine.runChecked(arguments)
            return nil
        } catch {
            return VPhoneLaunchpadError.message(for: error)
        }
    }
}

// MARK: - Rows

/// One row of the patch table: the patch, with whether it is on, so the On
/// column sorts like the others.
nonisolated struct VPhoneLaunchpadPatchRow: Identifiable, Equatable {
    let patch: VPhoneLaunchpadPatchCatalog.Patch
    /// 1 when on.
    let on: Int
    /// Whether the active preset carries the patch's set.
    let isCarried: Bool
    /// Which presets do, when it does not.
    let note: String?

    var id: String {
        patch.identifier
    }
}

/// A patch's title. Most patches are boot-essential, so a mark on each would
/// say nothing. It shows only on one that is off.
private final class VPhoneLaunchpadPatchTitleView: NSView {
    private let title = VPhoneLabel()
    private let warning = VPhoneSymbolView(
        "exclamationmark.triangle.fill",
        size: NSFont.systemFontSize,
        color: .systemOrange,
    )
    private let note = VPhoneLabel("", .caption)

    init() {
        super.init(frame: .zero)
        warning.toolTip = String(localized: "The machine may not boot without this patch.")
        warning.setAccessibilityLabel(warning.toolTip)
        // The note gives way before the title does.
        note.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        embed(VPhoneStackView.horizontal(spacing: 4, [title, warning, note, VPhoneSpacer()]))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func show(_ row: VPhoneLaunchpadPatchRow) {
        title.text = row.patch.title
        warning.isHidden = !(row.patch.bootEssential && row.on == 0 && row.isCarried)
        note.text = row.note ?? ""
        note.isHidden = row.note == nil
        toolTip = row.patch.summary
    }
}

private final class VPhoneLaunchpadPatchLoadingView: NSView {
    init() {
        super.init(frame: .zero)
        embedCentered(VPhoneStackView.vertical(spacing: 8, alignment: .centerX, [
            NSProgressIndicator.spinner(),
            VPhoneLabel(String(localized: "Reading the bundle's patches…"), .secondary),
        ]))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}
