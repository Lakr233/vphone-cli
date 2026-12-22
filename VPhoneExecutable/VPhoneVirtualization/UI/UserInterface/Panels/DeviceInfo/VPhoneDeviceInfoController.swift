import AppKit
import VPhoneInterfaceKit

final class VPhoneDeviceInfoController: VPhoneGuestToolController {
    private let model: VPhoneDeviceInfoModel
    private let switcher = VPhoneSwitcherView()
    private let loading = VPhoneLoadingView()
    private let empty = VPhoneEmptyStateView()
    private lazy var readout = VPhoneDeviceInfoReadoutView(network: networkView) { [model] in model.copyValue($0) }
    private lazy var networkView = VPhoneDeviceInfoNetworkView(model: model)

    init(model: VPhoneDeviceInfoModel) {
        self.model = model
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        install(switcher)
        observe { $0.updateContent() }
        observe { $0.readout.setSections($0.model.sections) }
        observe { $0.updateToolbar() }
        observe { controller in
            let model = controller.model
            controller.statusBar.update(
                isConnected: model.control.isConnected,
                activity: model.isLoading && !model.hasInfo
                    ? VPhoneLocalization.string("Reading device information…")
                    : nil,
                status: model.status,
            )
        }
        // Restarts when Auto Refresh changes and stops when the window closes.
        task(id: { [model] in model.autoRefresh }) { [model] in
            if !model.hasInfo, model.control.isConnected {
                await model.refresh()
            }
            while model.autoRefresh, !Task.isCancelled {
                try? await Task.sleep(for: VPhoneDeviceInfoModel.autoRefreshInterval)
                guard model.autoRefresh, !Task.isCancelled else { break }
                guard model.control.isConnected else { continue }
                await model.refresh(polling: model.hasInfo)
            }
        }
    }

    // MARK: - Toolbar

    private lazy var autoRefreshItem = VPhoneToolbarItem.toggle(
        "autoRefresh",
        VPhoneLocalization.string("Auto Refresh"),
        symbol: "timer",
        help: VPhoneLocalization.string("Refresh every 5 seconds while this window is open"),
    ) { [model] in model.autoRefresh = $0 }

    private lazy var copyItem = VPhoneToolbarItem.button(
        "copyJSON",
        VPhoneLocalization.string("Copy as JSON"),
        symbol: "curlybraces",
        help: VPhoneLocalization.string("Copy the raw device.info response as JSON (⇧⌘C)"),
    ) { [model] in model.copyJSON() }

    private lazy var refreshItem = VPhoneToolbarItem.button(
        "refresh",
        VPhoneLocalization.string("Refresh"),
        symbol: "arrow.clockwise",
        help: VPhoneLocalization.string("Read the device information again (⌘R)"),
    ) { [model] in Task { await model.refresh() } }

    override func makeToolbar() -> VPhoneToolbar? {
        VPhoneToolbar(identifier: "vphone-panel-device-info", [autoRefreshItem, copyItem, refreshItem])
    }

    private func updateToolbar() {
        autoRefreshItem.isOn = model.autoRefresh
        copyItem.isEnabled = model.canCopyJSON
        refreshItem.isEnabled = !model.isLoading
    }

    override var shortcuts: [VPhoneShortcut] {
        [
            VPhoneShortcut("r", isEnabled: !model.isLoading) { [model] in
                Task { await model.refresh() }
            },
            VPhoneShortcut("c", [.command, .shift], isEnabled: model.canCopyJSON) { [model] in
                model.copyJSON()
            },
        ]
    }

    // MARK: - Content

    private func updateContent() {
        if model.hasInfo {
            switcher.show(readout)
        } else if model.isLoading {
            switcher.show(loading)
        } else if !model.control.isConnected {
            empty.set(
                VPhoneLocalization.string("Guest Not Connected"),
                symbol: "iphone.slash",
                message: VPhoneLocalization.string("Device information appears once vphoned connects. Start the VM, then choose Refresh."),
            )
            switcher.show(empty)
        } else {
            empty.set(
                VPhoneLocalization.string("No Device Information"),
                symbol: "iphone",
                message: VPhoneLocalization.string("Choose Refresh to read the device again."),
            )
            switcher.show(empty)
        }
    }
}

// MARK: - Readout

/// Every section in one scrolled page, with the titles of all of them in one
/// column.
private final class VPhoneDeviceInfoReadoutView: NSView {
    private let gridHolder = VPhoneSwitcherView()
    private let copy: @MainActor (String) -> Void
    private var shape: [String] = []
    private var valueViews: [VPhoneDeviceInfoValueView] = []

    init(network: NSView, copy: @escaping @MainActor (String) -> Void) {
        self.copy = copy
        super.init(frame: .zero)
        let stack = VPhoneStackView.vertical(spacing: 16, [])
        stack.addFullWidth(gridHolder)
        stack.addFullWidth(network)
        embed(NSScrollView.vertical(stack, insets: NSEdgeInsets(all: 16)))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Fills the rows in place, so a refresh keeps the scroll position and
    /// selected text. The grid is made again only when a section or row comes
    /// or goes, as the environment report does once.
    func setSections(_ sections: [VPhoneDeviceInfoSection]) {
        let newShape = sections.flatMap { section in
            [section.kind.rawValue] + section.rows.map { "\(section.kind.rawValue)/\($0.id)" }
        }
        if newShape != shape {
            shape = newShape
            makeGrid(sections)
        }
        for (view, row) in zip(valueViews, sections.flatMap(\.rows)) {
            view.update(row)
        }
    }

    private func makeGrid(_ sections: [VPhoneDeviceInfoSection]) {
        let grid = NSGridView()
        grid.columnSpacing = 6
        grid.rowSpacing = 6
        grid.rowAlignment = .firstBaseline
        valueViews = []
        var titleWidth: CGFloat = 0
        for (index, section) in sections.enumerated() {
            let header = grid.addRow(with: [
                VPhoneDeviceInfoHeaderView(section.title, divided: index > 0),
                NSGridCell.emptyContentView,
            ])
            header.rowAlignment = .none
            header.mergeCells(in: NSRange(location: 0, length: 2))
            header.cell(at: 0).xPlacement = .fill
            for row in section.rows {
                let title = VPhoneLabel(row.label, .system(12, color: .secondaryLabelColor))
                titleWidth = max(titleWidth, title.intrinsicContentSize.width.rounded(.up))
                let value = VPhoneDeviceInfoValueView(truncatesMiddle: row.truncatesMiddle, copy: copy)
                valueViews.append(value)
                grid.addRow(with: [title, value])
            }
        }
        if grid.numberOfColumns == 2 {
            grid.column(at: 0).xPlacement = .trailing
            grid.column(at: 0).width = titleWidth
            grid.column(at: 1).xPlacement = .fill
        }
        gridHolder.show(grid)
    }
}

// MARK: - Section Header

private final class VPhoneDeviceInfoHeaderView: NSView {
    init(_ title: String, divided: Bool) {
        super.init(frame: .zero)
        let label = VPhoneLabel(title, .system(12, weight: .semibold))
        label.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading"))
        let stack = VPhoneStackView.vertical(spacing: 8, [])
        if divided {
            stack.addFullWidth(VPhoneDivider())
        }
        stack.addArrangedSubview(label)
        embed(stack, insets: NSEdgeInsets(top: divided ? 4 : 0, left: 0, bottom: 2, right: 0))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}

// MARK: - Value

/// A selectable monospace value after its status dot, with an optional
/// capacity bar under it. The dot's room is kept when there is none, so every
/// value starts at the same x.
private final class VPhoneDeviceInfoValueView: NSView {
    private let dot = VPhoneDotView()
    private let label: VPhoneLabel
    private let bar = VPhoneDeviceInfoCapacityBarView()
    private let truncatesMiddle: Bool

    init(truncatesMiddle: Bool, copy: @escaping @MainActor (String) -> Void) {
        self.truncatesMiddle = truncatesMiddle
        label = truncatesMiddle
            ? VPhoneLabel("", .mono(), truncation: .byTruncatingMiddle, selectable: true)
            : .wrapping("", .mono(), selectable: true)
        super.init(frame: .zero)
        menu = NSMenu(items: [
            VPhoneMenuItem(VPhoneLocalization.string("Copy")) { [weak label] in
                if let label {
                    copy(label.text)
                }
            },
        ])

        let stack = VPhoneStackView.vertical(spacing: 4, [])
        stack.addFullWidth(label)
        stack.addArrangedSubview(bar)
        embed(stack, insets: NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 0))
        dot.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dot)
        let barWidth = bar.widthAnchor.constraint(equalToConstant: 240)
        barWidth.priority = .defaultLow
        NSLayoutConstraint.activate([
            dot.centerXAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            dot.bottomAnchor.constraint(equalTo: label.firstBaselineAnchor, constant: 1),
            barWidth,
            bar.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func update(_ row: VPhoneDeviceInfoRow) {
        label.text = row.value
        label.toolTip = truncatesMiddle ? row.value : nil
        dot.color = row.tone?.color
        bar.isHidden = row.gauge == nil
        bar.fraction = row.gauge ?? 0
        bar.color = row.tone?.color ?? .controlAccentColor
    }

    /// The row's title lines up with the value, not with the bar.
    override var firstBaselineOffsetFromTop: CGFloat {
        label.firstBaselineOffsetFromTop
    }

    /// A selectable label would show the text system's menu; this view's own
    /// copies the whole value.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let view = super.hitTest(point) else { return nil }
        let event = NSApp.currentEvent
        let opensMenu = event?.type == .rightMouseDown
            || (event?.type == .leftMouseDown && event?.modifierFlags.contains(.control) == true)
        return opensMenu ? self : view
    }
}

// MARK: - Capacity Bar

private final class VPhoneDeviceInfoCapacityBarView: NSView {
    var fraction = 0.0 {
        didSet { needsDisplay = true }
    }

    var color = NSColor.controlAccentColor {
        didSet { needsDisplay = true }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 4)
    }

    override func draw(_: NSRect) {
        let radius = bounds.height / 2
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        var filled = bounds
        filled.size.width *= max(0, min(1, fraction))
        color.setFill()
        NSBezierPath(roundedRect: filled, xRadius: min(radius, filled.width / 2), yRadius: radius).fill()
    }
}

// MARK: - Network

/// The guest's addresses under their own header, as tall as its rows so the
/// readout scrolls as one page; past twelve, the table scrolls inside.
private final class VPhoneDeviceInfoNetworkView: NSView {
    private static let visibleRowLimit = 12

    private let model: VPhoneDeviceInfoModel
    private let table = VPhoneTableView(columns, bordered: true)
    private let tableHolder = VPhoneDeviceInfoTableHolderView()
    private let emptyLabel = VPhoneLabel.wrapping(
        VPhoneLocalization.string("The guest reported no IPv4 or IPv6 addresses."),
        .system(12, color: .secondaryLabelColor),
    )

    init(model: VPhoneDeviceInfoModel) {
        self.model = model
        super.init(frame: .zero)
        table.onSelectionChange = { [model] in model.selectedAddresses = $0 }
        table.onSortOrderChange = { [model] in model.addressSortOrder = $0 }
        table.contextMenu = { [model] ids in
            [
                VPhoneMenuItem(VPhoneLocalization.string("Copy Address"), isEnabled: !ids.isEmpty) {
                    model.copyAddresses(ids, full: false)
                },
                VPhoneMenuItem(VPhoneLocalization.string("Copy Row"), isEnabled: !ids.isEmpty) {
                    model.copyAddresses(ids, full: true)
                },
            ]
        }
        table.tableView.setAccessibilityLabel(VPhoneLocalization.string("Network addresses"))

        tableHolder.embed(table)
        // The border, the header, and the rows.
        let height = tableHolder.heightAnchor.constraint(equalToConstant: 0)
        height.isActive = true
        let stack = VPhoneStackView.vertical(spacing: 8, [])
        stack.addFullWidth(VPhoneDeviceInfoHeaderView(VPhoneLocalization.string("Network"), divided: true))
        stack.addFullWidth(emptyLabel)
        stack.addFullWidth(tableHolder)
        embed(stack)

        observe { view in
            let rows = view.model.sortedAddresses
            view.emptyLabel.isHidden = !rows.isEmpty
            view.tableHolder.isHidden = rows.isEmpty
            view.tableHolder.scrollsInside = rows.count > Self.visibleRowLimit
            height.constant = 2 + 28 + 24 * CGFloat(min(rows.count, Self.visibleRowLimit))
            if rows != view.table.rows {
                view.table.setRows(rows)
            }
            view.table.selection = view.model.selectedAddresses
            view.table.sortOrder = view.model.addressSortOrder
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    private static var columns: [VPhoneTableColumn<VPhoneDeviceNetworkAddress>] {
        [
            .mono(
                VPhoneLocalization.string("Interface"), min: 56, ideal: 72, max: 96,
                sort: KeyPathComparator(\.interface),
            ) { $0.interface },
            .mono(
                VPhoneLocalization.string("Family"), min: 44, ideal: 52, max: 60,
                sort: KeyPathComparator(\.family), secondary: true,
            ) { $0.family },
            .mono(
                VPhoneLocalization.string("Address"), min: 140, ideal: 280,
                sort: KeyPathComparator(\.address),
            ) { $0.address },
        ]
    }
}

/// Leaves the scroll wheel to the page while every row of the table shows.
private final class VPhoneDeviceInfoTableHolderView: NSView {
    var scrollsInside = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let view = super.hitTest(point) else { return nil }
        return !scrollsInside && NSApp.currentEvent?.type == .scrollWheel ? self : view
    }
}
