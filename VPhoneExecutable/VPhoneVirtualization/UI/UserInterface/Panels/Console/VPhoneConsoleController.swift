import AppKit
import VPhoneInterfaceKit

final class VPhoneConsoleController: VPhoneGuestToolController {
    private let model: VPhoneConsoleModel
    private let switcher = VPhoneSwitcherView()
    private let empty = VPhoneEmptyStateView()
    private let table = VPhoneConsoleTableView()
    private let detail = VPhoneConsoleDetailView()
    private lazy var split = VPhoneSplitView(sideBySide: false, [
        .init(table, min: 120),
        .init(detail, min: 64, ideal: 120, max: 360),
    ])

    init(model: VPhoneConsoleModel) {
        self.model = model
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let content = VPhoneStackView.vertical(spacing: 0, [])
        content.addFullWidth(switcher)
        switcher.setContentHuggingPriority(.init(1), for: .vertical)
        content.addFullWidth(VPhoneDivider())
        content.addFullWidth(makeStatusRow())
        install(content, showsStatusBar: false)

        table.onSelectionChange = { [model] in model.selection = $0 }
        table.onSortOrderChange = { [model] in model.sortOrder = $0 }
        table.contextMenu = { [weak self] in self?.contextMenu(for: $0) ?? [] }

        observe { controller in
            controller.table.followsWhenAtNewest = controller.model.autoScroll
            controller.autoScrollItem.isOn = controller.model.autoScroll
        }
        observe { $0.updateContent() }
        observe { $0.table.selection = $0.model.selection }
        observe { $0.table.sortOrder = $0.model.sortOrder }
        observe { $0.updateDetail() }
        observe { $0.updateRunItem() }
        observe { $0.updateToolbar() }
        observe { $0.updateStatusBar() }
        observe { $0.updateCounts() }
        task { [model] in await model.run() }
    }

    // MARK: - Toolbar

    private lazy var runItem = VPhoneToolbarItem.button(
        "run",
        VPhoneLocalization.string("Pause"),
        symbol: "pause.fill",
        isNavigational: true,
    ) { [model] in model.toggleRunning() }

    private lazy var refreshItem = VPhoneToolbarItem.button(
        "refresh",
        VPhoneLocalization.string("Refresh"),
        symbol: "arrow.clockwise",
        help: VPhoneLocalization.string("Capture 2 seconds of log while paused (⌘R)"),
        isNavigational: true,
    ) { [model] in Task { await model.captureOnce() } }

    private lazy var clearItem = VPhoneToolbarItem.button(
        "clear",
        VPhoneLocalization.string("Clear"),
        symbol: "trash",
        help: VPhoneLocalization.string("Clear all loaded entries (⌘K)"),
        isNavigational: true,
    ) { [model] in model.clear() }

    private lazy var processField = VPhoneTextField(
        placeholder: VPhoneLocalization.string("Process"),
        font: .monospacedSystemFont(ofSize: 11, weight: .regular),
    ) { [model] in model.processFilter = $0 }

    private lazy var levelPopUp = VPhonePopUp(
        VPhoneConsoleLevelFilter.allCases.map { ($0, $0.title) },
    ) { [model] in model.levelFilter = $0 }

    private lazy var autoScrollItem = VPhoneToolbarItem.toggle(
        "autoScroll",
        VPhoneLocalization.string("Auto-Scroll"),
        symbol: "arrow.down.to.line",
        help: VPhoneLocalization.string("Keep the newest entry visible"),
    ) { [model] in model.autoScroll = $0 }

    private lazy var saveItem = VPhoneToolbarItem.button(
        "save",
        VPhoneLocalization.string("Save…"),
        symbol: "square.and.arrow.down",
        help: VPhoneLocalization.string("Save the shown entries as a plain-text log (⌘S)"),
    ) { [model] in model.save() }

    private lazy var searchField = VPhoneSearchField(
        placeholder: VPhoneLocalization.string("Search"),
    ) { [model] in model.searchText = $0 }

    private lazy var searchItem = VPhoneToolbarItem.search(searchField)

    override func makeToolbar() -> VPhoneToolbar? {
        VPhoneToolbar(identifier: "vphone-panel-console", [
            runItem, refreshItem, clearItem,
            .field(
                "process",
                VPhoneLocalization.string("Process"),
                processField,
                width: 104,
                help: VPhoneLocalization.string("Capture only processes whose name contains this text. Applies to the next capture."),
            ),
            .view(
                "level",
                VPhoneLocalization.string("Level"),
                levelPopUp,
                help: VPhoneLocalization.string("Show all levels, errors and faults, or faults only"),
            ),
            autoScrollItem, saveItem, searchItem,
        ])
    }

    private func updateRunItem() {
        if model.isRunning {
            runItem.setLabel(
                VPhoneLocalization.string("Pause"),
                symbol: "pause.fill",
                help: VPhoneLocalization.string("Pause streaming (⌘P)"),
            )
        } else {
            runItem.setLabel(
                VPhoneLocalization.string("Start"),
                symbol: "play.fill",
                help: VPhoneLocalization.string("Start streaming (⌘P)"),
            )
        }
    }

    private func updateToolbar() {
        refreshItem.isEnabled = canCaptureOnce
        clearItem.isEnabled = !model.entries.isEmpty
        saveItem.isEnabled = !model.visibleEntries.isEmpty
        processField.text = model.processFilter
        levelPopUp.selected = model.levelFilter
        searchField.text = model.searchText
    }

    private var canCaptureOnce: Bool {
        !model.isRunning && !model.isCapturing && model.control.isConnected
    }

    override var shortcuts: [VPhoneShortcut] {
        [
            VPhoneShortcut("p") { [model] in model.toggleRunning() },
            VPhoneShortcut("r", isEnabled: canCaptureOnce) { [model] in
                Task { await model.captureOnce() }
            },
            VPhoneShortcut("k", isEnabled: !model.entries.isEmpty) { [model] in model.clear() },
            VPhoneShortcut("s", isEnabled: !model.visibleEntries.isEmpty) { [model] in model.save() },
            // Through the toolbar item, which opens a field it has folded away.
            VPhoneShortcut("f") { [weak self] in
                (self?.searchItem.item as? NSSearchToolbarItem)?.beginSearchInteraction()
            },
        ]
    }

    // MARK: - Content

    private func updateContent() {
        let rows = model.visibleEntries
        if !rows.isEmpty {
            // Before its rows, so that the table can scroll to the newest one.
            switcher.show(split)
        }
        table.setRows(rows, newest: model.newestVisibleID)
        guard rows.isEmpty else { return }
        if !model.entries.isEmpty {
            empty.set(
                VPhoneLocalization.string("No Matching Entries"),
                symbol: "line.3.horizontal.decrease.circle",
                message: VPhoneLocalization.string("No loaded entry matches the search or level filter."),
            )
        } else if !model.control.isConnected {
            empty.set(
                VPhoneLocalization.string("Guest Not Connected"),
                symbol: "bolt.horizontal.circle",
                message: VPhoneLocalization.string("The log streams once the guest connects."),
            )
        } else if model.isRunning {
            empty.set(
                VPhoneLocalization.string("Waiting for Log Entries"),
                symbol: "text.alignleft",
                message: VPhoneLocalization.string("Entries appear here as the guest logs them."),
            )
        } else {
            empty.set(
                VPhoneLocalization.string("Streaming Paused"),
                symbol: "pause.circle",
                message: VPhoneLocalization.string("Choose Start to stream the guest unified log."),
            )
        }
        switcher.show(empty)
    }

    private func contextMenu(for ids: Set<VPhoneConsoleEntry.ID>) -> [NSMenuItem] {
        let model = model
        let rows = model.selectedEntries(ids)
        guard let first = rows.first else { return [] }
        guard rows.count == 1 else {
            return [VPhoneMenuItem(VPhoneLocalization.string("Copy Lines")) { model.copy(model.logText(rows)) }]
        }
        var items: [NSMenuItem] = [
            VPhoneMenuItem(VPhoneLocalization.string("Copy Message")) { model.copy(first.message) },
            VPhoneMenuItem(VPhoneLocalization.string("Copy Line")) { model.copy(model.logText(rows)) },
        ]
        if !first.process.isEmpty {
            items += [
                .separator(),
                VPhoneMenuItem(VPhoneLocalization.string("Capture Only \(first.process)")) {
                    model.showOnlyProcess(of: first)
                },
            ]
        }
        return items
    }

    private func updateDetail() {
        if let entry = model.selectedEntry {
            detail.show(entry, date: model.fullDate(entry))
        } else if model.selection.count > 1 {
            detail.show(placeholder: VPhoneLocalization.string("\(model.selection.count) entries selected."))
        } else {
            detail.show(placeholder: VPhoneLocalization.string("Select an entry to see its full message."))
        }
    }

    // MARK: - Status

    private let truncatedLabel = VPhoneLabel(
        VPhoneLocalization.string("Truncated"),
        .mono(color: .systemOrange),
    )
    private let countLabel = VPhoneLabel("", .mono(color: .secondaryLabelColor))
    private let runningLabel = VPhoneLabel("", .mono())

    /// The shared status bar with the counts beside it, which keep their
    /// width; a long message gives way.
    private func makeStatusRow() -> NSView {
        truncatedLabel.toolTip = VPhoneLocalization.string(
            "The last capture reached \(VPhoneConsoleModel.captureMaxLines) entries; the guest dropped the rest.",
        )
        let labels = [truncatedLabel, countLabel, runningLabel]
        for label in labels {
            label.fixedWidth()
        }
        let counts = VPhoneStackView.horizontal(insets: NSEdgeInsets(horizontal: 8, vertical: 0), labels)
        counts.setHuggingPriority(.required, for: .horizontal)
        let bar = VPhoneBackgroundView(.windowBackgroundColor)
        bar.embed(counts)
        bar.fixedWidth()
        statusBar.flexibleWidth()
        let row = VPhoneStackView.horizontal(spacing: 0, [statusBar, bar])
        bar.heightAnchor.constraint(equalTo: statusBar.heightAnchor).isActive = true
        // The split view resists growing about as much as a stack does.
        row.setHuggingPriority(.init(740), for: .vertical)
        return row
    }

    private func updateStatusBar() {
        let isConnected = model.control.isConnected
        statusBar.update(
            isConnected: isConnected,
            activity: model.isRunning && isConnected && model.status == nil
                ? VPhoneLocalization.string("Streaming…")
                : nil,
            status: model.status,
        )
    }

    private func updateCounts() {
        let loaded = model.entries.count
        truncatedLabel.isHidden = !model.lastCaptureTruncated
        countLabel.text = model.isFiltered
            ? VPhoneLocalization.string("\(model.visibleEntries.count) of \(loaded) entries")
            : VPhoneLocalization.string("\(loaded) entries")
        runningLabel.text = model.isRunning
            ? VPhoneLocalization.string("Running")
            : VPhoneLocalization.string("Paused")
        runningLabel.textColor = model.isRunning ? .systemGreen : .secondaryLabelColor
    }
}

// MARK: - Detail

/// The selected entry with its whole message, or a line saying what to select.
private final class VPhoneConsoleDetailView: NSView {
    private let levelLabel = VPhoneConsoleLevelLabelView(selectable: true)
    private let dateLabel = VPhoneLabel("", .mono(), truncation: .byTruncatingMiddle, selectable: true)
    private let processLabel = VPhoneLabel("", .mono(), truncation: .byTruncatingMiddle, selectable: true)
    private let originLabel = VPhoneLabel(
        "",
        .mono(color: .secondaryLabelColor),
        truncation: .byTruncatingMiddle,
        selectable: true,
    )
    // With the text container's own padding of 5, 12 points on every side.
    private let messageView = VPhoneTextView(editable: false, inset: NSSize(width: 7, height: 12))
    private let placeholderLabel = VPhoneLabel("", .system(11, color: .secondaryLabelColor))
    private let content = VPhoneStackView.vertical(spacing: 0, [])
    private let placeholder = NSView()
    private var shownID: VPhoneConsoleEntry.ID?

    init() {
        super.init(frame: .zero)
        embed(VPhoneBackgroundView(.textBackgroundColor))
        // The origin gives way first, then the process.
        levelLabel.fixedWidth()
        dateLabel.setContentCompressionResistancePriority(.init(740), for: .horizontal)
        processLabel.setContentCompressionResistancePriority(.init(500), for: .horizontal)
        let header = VPhoneStackView.horizontal(
            insets: NSEdgeInsets(horizontal: 12, vertical: 8),
            [levelLabel, dateLabel, processLabel, originLabel, VPhoneSpacer()],
        )
        header.setHuggingPriority(.init(740), for: .vertical)
        content.addFullWidth(header)
        content.addFullWidth(VPhoneDivider())
        content.addFullWidth(messageView)
        messageView.setContentHuggingPriority(.init(1), for: .vertical)
        embed(content)
        placeholder.embedCentered(placeholderLabel, margin: 12)
        embed(placeholder)
        content.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func show(_ entry: VPhoneConsoleEntry, date: String) {
        content.isHidden = false
        placeholder.isHidden = true
        // An entry never changes, and filling it again would drop the text
        // the user has selected in it.
        guard entry.id != shownID else { return }
        shownID = entry.id
        levelLabel.level = entry.level
        dateLabel.text = date
        processLabel.text = "\(entry.process)[\(entry.pid)]"
        originLabel.text = entry.origin ?? ""
        originLabel.isHidden = entry.origin == nil
        messageView.text = entry.message
        messageView.textView.scroll(.zero)
    }

    func show(placeholder text: String) {
        shownID = nil
        content.isHidden = true
        placeholder.isHidden = false
        placeholderLabel.text = text
    }
}

// MARK: - Level Label

/// A colored dot and the level name: fault red, error orange, others secondary.
final class VPhoneConsoleLevelLabelView: NSView {
    private let dot = VPhoneDotView()
    let label: VPhoneLabel

    init(selectable: Bool = false) {
        label = VPhoneLabel("", .mono(), selectable: selectable)
        super.init(frame: .zero)
        embed(VPhoneStackView.horizontal(spacing: 4, [dot, label]))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var level: VPhoneConsoleLevel = .notice {
        didSet {
            dot.color = level.color
            label.text = level.title
            label.textColor = level.color
        }
    }
}
