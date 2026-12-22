import AppKit
import VPhoneInterfaceKit

final class VPhoneCrashLogsController: VPhoneGuestToolController {
    private let model: VPhoneCrashLogsModel
    private let listSwitcher = VPhoneSwitcherView()
    private let listLoading = VPhoneLoadingView()
    private let listEmpty = VPhoneEmptyStateView()
    private lazy var table = makeTable()
    private let detailSwitcher = VPhoneSwitcherView()
    private let detailEmpty = VPhoneEmptyStateView()
    private lazy var detailView = VPhoneCrashReportDetailView(model: model)

    init(model: VPhoneCrashLogsModel) {
        self.model = model
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        install(VPhoneSplitView(sideBySide: true, [
            .init(listSwitcher, min: 470, ideal: 470),
            .init(detailSwitcher, min: 340),
        ]))
        observe { $0.updateList() }
        observe { $0.updateDetail() }
        observe { $0.updateToolbar() }
        observe { controller in
            let model = controller.model
            controller.statusBar.update(
                isConnected: model.control.isConnected,
                activity: model.activity?.title,
                status: model.status,
            )
        }
        observeChange(of: { $0.model.selection }) { controller, _ in controller.model.loadSelection() }
        observeChange(of: { $0.model.control.isConnected }) { controller, connected in
            let model = controller.model
            guard connected, !model.hasLoaded else { return }
            Task { await model.refresh() }
        }
        task { [model] in await model.refresh() }
    }

    // MARK: - Toolbar

    private lazy var copyItem = VPhoneToolbarItem.button(
        "copy",
        VPhoneLocalization.string("Copy"),
        symbol: "doc.on.doc",
        help: VPhoneLocalization.string("Copy the full report text (⇧⌘C)"),
    ) { [model] in model.copyFocusedReport() }

    private lazy var exportItem = VPhoneToolbarItem.button(
        "export",
        VPhoneLocalization.string("Export…"),
        symbol: "square.and.arrow.up",
        help: VPhoneLocalization.string("Save the selected reports to the Mac (⌘S)"),
    ) { [weak self] in self?.exportSelection() }

    private lazy var refreshItem = VPhoneToolbarItem.button(
        "refresh",
        VPhoneLocalization.string("Refresh"),
        symbol: "arrow.clockwise",
        help: VPhoneLocalization.string("Reload the list of crash reports (⌘R)"),
    ) { [model] in Task { await model.refresh() } }

    private lazy var searchField = VPhoneSearchField(
        placeholder: VPhoneLocalization.string("Filter by process or name"),
    ) { [model] in model.searchText = $0 }

    override func makeToolbar() -> VPhoneToolbar? {
        VPhoneToolbar(identifier: "vphone-panel-crash-logs", [
            copyItem, exportItem, refreshItem,
            .flexibleSpace(), .search(searchField),
        ])
    }

    private func updateToolbar() {
        copyItem.isEnabled = model.canCopy
        exportItem.isEnabled = model.canExport
        refreshItem.isEnabled = !model.isBusy
        searchField.text = model.searchText
    }

    override var shortcuts: [VPhoneShortcut] {
        [
            VPhoneShortcut("r", isEnabled: !model.isBusy) { [model] in
                Task { await model.refresh() }
            },
            VPhoneShortcut("c", [.command, .shift], isEnabled: model.canCopy) { [model] in
                model.copyFocusedReport()
            },
            VPhoneShortcut("s", isEnabled: model.canExport) { [weak self] in
                self?.exportSelection()
            },
        ]
    }

    // MARK: - List

    private func updateList() {
        guard model.hasLoaded else {
            if model.activity == .listing {
                listSwitcher.show(listLoading)
            } else if !model.control.isConnected {
                showListEmpty(
                    VPhoneLocalization.string("Guest Not Connected"),
                    symbol: "network.slash",
                    message: VPhoneLocalization.string("Crash reports appear here once the guest connects."),
                )
            } else {
                showListEmpty(
                    VPhoneLocalization.string("No Crash Reports Loaded"),
                    symbol: "exclamationmark.octagon",
                    message: VPhoneLocalization.string("Choose Refresh to list the guest's crash reports."),
                )
            }
            return
        }
        guard !model.reports.isEmpty else {
            showListEmpty(
                VPhoneLocalization.string("No Crash Reports"),
                symbol: "checkmark.seal",
                message: VPhoneLocalization.string("The guest has no reports in CrashReporter or DiagnosticReports."),
            )
            return
        }
        let rows = model.visibleReports
        guard !rows.isEmpty else {
            showListEmpty(
                VPhoneLocalization.string("No Matching Reports"),
                symbol: "magnifyingglass",
                message: VPhoneLocalization.string("No process or file name contains that text."),
            )
            return
        }
        // A click in the table changes only the selection; its cells stay.
        if rows != table.rows {
            table.setRows(rows)
        }
        table.selection = model.selection
        table.sortOrder = model.sortOrder
        listSwitcher.show(table)
    }

    private func showListEmpty(_ title: String, symbol: String, message: String) {
        listEmpty.set(title, symbol: symbol, message: message)
        listSwitcher.show(listEmpty)
    }

    private func makeTable() -> VPhoneTableView<VPhoneCrashReport> {
        let table = VPhoneTableView(Self.columns)
        table.onSelectionChange = { [model] in model.selection = $0 }
        table.onSortOrderChange = { [model] in model.sortOrder = $0 }
        table.contextMenu = { [weak self] in self?.contextMenu(for: $0) ?? [] }
        table.tableView.setAccessibilityLabel(VPhoneLocalization.string("Crash reports"))
        return table
    }

    private func contextMenu(for ids: Set<VPhoneCrashReport.ID>) -> [NSMenuItem] {
        guard !ids.isEmpty else { return [] }
        let model = model
        let reports = model.reports(for: ids)
        return [
            VPhoneMenuItem(VPhoneLocalization.string("Copy Path")) { model.copy(reports.map(\.path)) },
            VPhoneMenuItem(VPhoneLocalization.string("Copy Name")) { model.copy(reports.map(\.name)) },
            .separator(),
            VPhoneMenuItem(VPhoneLocalization.string("Export…"), isEnabled: !model.isBusy) { [weak self] in
                self?.export(ids)
            },
        ]
    }

    private static var columns: [VPhoneTableColumn<VPhoneCrashReport>] {
        [
            .mono(
                VPhoneLocalization.string("Date"), min: 134, max: 134,
                sort: KeyPathComparator(\.mtime),
            ) { $0.dateText },
            .mono(
                VPhoneLocalization.string("Process"), min: 72, ideal: 88,
                sort: KeyPathComparator(\.process, comparator: .localizedStandard),
            ) { $0.process },
            .text(
                VPhoneLocalization.string("Type"), min: 76, ideal: 80, max: 130,
                sort: KeyPathComparator(\.kindTitle, comparator: .localizedStandard),
                style: .system(11, color: .secondaryLabelColor),
                truncation: .byTruncatingTail,
                help: { $0.name },
            ) { $0.kindTitle },
            .mono(
                VPhoneLocalization.string("File Size"), min: 60, max: 60,
                sort: KeyPathComparator(\.size), alignment: .right, secondary: true,
            ) { $0.sizeText },
        ]
    }

    // MARK: - Detail

    private func updateDetail() {
        if model.focusedReport != nil {
            detailSwitcher.show(detailView)
            return
        }
        if model.selection.count > 1 {
            detailEmpty.set(
                VPhoneLocalization.string("\(model.selection.count) Reports Selected"),
                symbol: "doc.on.doc",
                message: VPhoneLocalization.string("Choose Export to save each report to a folder."),
            )
        } else {
            detailEmpty.set(
                VPhoneLocalization.string("No Report Selected"),
                symbol: "doc.text.magnifyingglass",
                message: VPhoneLocalization.string("Select a report to read it."),
            )
        }
        detailSwitcher.show(detailEmpty)
    }

    // MARK: - Export

    private func exportSelection() {
        export(model.selection)
    }

    /// One report goes through a save panel under its guest file name;
    /// several go into a folder the user picks.
    private func export(_ ids: Set<VPhoneCrashReport.ID>) {
        let model = model
        let reports = model.reports(for: ids)
        guard !reports.isEmpty, !model.isBusy else { return }
        if reports.count == 1, let report = reports.first {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = report.name
            panel.canCreateDirectories = true
            VPhoneAlert.present(panel, on: NSApp.keyWindow) { response in
                guard response == .OK, let url = panel.url else { return }
                Task { await model.export(report, to: url) }
            }
        } else {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = VPhoneLocalization.text("Export Here")
            panel.message = VPhoneLocalization.text("Choose a folder for the selected reports.")
            VPhoneAlert.present(panel, on: NSApp.keyWindow) { response in
                guard response == .OK, let url = panel.url else { return }
                Task { await model.export(reports, toDirectory: url) }
            }
        }
    }
}

// MARK: - Report

/// The focused report: its name, path and header fields over its text.
private final class VPhoneCrashReportDetailView: NSView {
    private let model: VPhoneCrashLogsModel
    private let nameLabel = VPhoneLabel(
        "",
        .mono(12, weight: .semibold),
        truncation: .byTruncatingMiddle,
        selectable: true,
    )
    private let pathLabel = VPhoneLabel(
        "",
        .mono(color: .secondaryLabelColor),
        truncation: .byTruncatingHead,
        selectable: true,
    )
    private lazy var wrapToggle = VPhoneCheckbox(
        VPhoneLocalization.string("Wrap Lines"),
        help: VPhoneLocalization.string("Wrap long lines to the width of the pane"),
    ) { [model] in model.wrapLines = $0 }
    private let summary = VPhoneCrashReportSummaryView()
    private let truncatedNote = VPhoneIconLabel(
        symbol: "exclamationmark.triangle.fill",
        color: .systemOrange,
        text: VPhoneLocalization.string("The guest sent only part of this report."),
        .caption.colored(.systemOrange),
    )

    private let body = VPhoneSwitcherView()
    private let textView = VPhoneCrashReportTextView()
    private let loading = VPhoneLoadingView(VPhoneLocalization.string("Loading report…"), size: .small)
    private lazy var failure = VPhoneEmptyStateView(actions: [
        VPhoneButton(VPhoneLocalization.string("Try Again")) { [model] in model.retryFocusedReport() },
    ])

    init(model: VPhoneCrashLogsModel) {
        self.model = model
        super.init(frame: .zero)
        let stack = VPhoneStackView.vertical(spacing: 0, [])
        stack.addFullWidth(makeHeader())
        stack.addFullWidth(VPhoneDivider())
        stack.addFullWidth(body)
        body.setContentHuggingPriority(.init(1), for: .vertical)
        embed(stack)
        observe { $0.updateHeader() }
        observe { $0.updateBody() }
        observe { view in
            view.wrapToggle.isOn = view.model.wrapLines
            view.textView.wrapsLines = view.model.wrapLines
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    // MARK: - Header

    private func makeHeader() -> NSView {
        let titles = VPhoneStackView.vertical(spacing: 2, [])
        titles.addFullWidth(nameLabel)
        titles.addFullWidth(pathLabel)
        let titleRow = NSView()
        for part in [titles, wrapToggle] {
            part.translatesAutoresizingMaskIntoConstraints = false
            titleRow.addSubview(part)
        }
        wrapToggle.fixedWidth()
        NSLayoutConstraint.activate([
            titles.topAnchor.constraint(equalTo: titleRow.topAnchor),
            titles.bottomAnchor.constraint(equalTo: titleRow.bottomAnchor),
            titles.leadingAnchor.constraint(equalTo: titleRow.leadingAnchor),
            wrapToggle.leadingAnchor.constraint(equalTo: titles.trailingAnchor, constant: 8),
            wrapToggle.trailingAnchor.constraint(equalTo: titleRow.trailingAnchor),
            wrapToggle.firstBaselineAnchor.constraint(equalTo: nameLabel.firstBaselineAnchor),
        ])

        let header = VPhoneStackView.vertical(spacing: 8, insets: NSEdgeInsets(all: 12), [])
        header.addFullWidth(titleRow)
        header.addFullWidth(summary)
        header.addFullWidth(truncatedNote)
        return header
    }

    private func updateHeader() {
        guard let report = model.focusedReport else { return }
        nameLabel.text = report.name
        nameLabel.toolTip = report.name
        pathLabel.text = report.path
        pathLabel.toolTip = report.path
        let content = model.contents[report.path]
        summary.update(content?.header)
        truncatedNote.isHidden = content?.truncated != true
    }

    // MARK: - Body

    private func updateBody() {
        guard let report = model.focusedReport else { return }
        if let content = model.contents[report.path] {
            textView.show(content.displayText, identity: content.path)
            body.show(textView)
        } else if let message = model.loadErrors[report.path], !model.loadingPaths.contains(report.path) {
            failure.set(
                VPhoneLocalization.string("Unable to Load Report"),
                symbol: "exclamationmark.triangle",
                message: message,
            )
            body.show(failure)
        } else {
            body.show(loading)
        }
    }
}

// MARK: - Summary

/// The fields of a report's header line, without the ones it leaves out.
private final class VPhoneCrashReportSummaryView: NSView {
    private struct Row {
        let title: VPhoneLabel
        let value: VPhoneLabel
        let field: KeyPath<VPhoneCrashReportContent.Header, String?>

        @MainActor
        init(_ title: String, _ field: KeyPath<VPhoneCrashReportContent.Header, String?>) {
            self.title = VPhoneLabel(title, .system(11, color: .secondaryLabelColor))
            value = VPhoneLabel("", .mono(), truncation: .byTruncatingMiddle, selectable: true)
            self.field = field
        }
    }

    private let rows = [
        Row(VPhoneLocalization.string("App"), \.appName),
        Row(VPhoneLocalization.string("Bug Type"), \.bugType),
        Row(VPhoneLocalization.string("OS Version"), \.osVersion),
        Row(VPhoneLocalization.string("Timestamp"), \.timestamp),
        Row(VPhoneLocalization.string("Incident ID"), \.incidentID),
    ]
    private let grid: NSGridView

    init() {
        grid = NSGridView(views: rows.map { [$0.title, $0.value] })
        super.init(frame: .zero)
        grid.columnSpacing = 12
        grid.rowSpacing = 2
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        embed(grid)
        update(nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func update(_ header: VPhoneCrashReportContent.Header?) {
        // A grid with every row hidden pulls itself, and with it the pane, to
        // no width, also while it is hidden itself. Its rows stay as they are.
        isHidden = !rows.contains { header?[keyPath: $0.field] != nil }
        guard !isHidden else { return }
        var titleWidth: CGFloat = 0
        for (index, row) in rows.enumerated() {
            let value = header?[keyPath: row.field]
            row.value.text = value ?? ""
            row.value.toolTip = value
            grid.row(at: index).isHidden = value == nil
            if value != nil {
                titleWidth = max(titleWidth, row.title.intrinsicContentSize.width.rounded(.up))
            }
        }
        grid.column(at: 0).width = titleWidth
    }
}
