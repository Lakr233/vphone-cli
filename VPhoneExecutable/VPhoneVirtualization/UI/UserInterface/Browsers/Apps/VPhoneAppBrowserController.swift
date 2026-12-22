import AppKit
import VPhoneCoreKit
import VPhoneInterfaceKit

/// The guest's apps, with an inspector for the selected one.
final class VPhoneAppBrowserController: VPhoneGuestToolController {
    private let model: VPhoneAppBrowserModel
    private let switcher = VPhoneSwitcherView()
    private let loading = VPhoneLoadingView()
    private let notConnected = VPhoneEmptyStateView(
        VPhoneLocalization.string("Guest Not Connected"),
        symbol: "bolt.horizontal.circle",
        message: VPhoneLocalization.string("Start the VM and wait for the guest to connect. The app list loads automatically."),
    )
    private let loadFailed = VPhoneEmptyStateView(
        VPhoneLocalization.string("Unable to Load Apps"),
        symbol: "exclamationmark.triangle",
        message: VPhoneLocalization.string("Check the guest connection, then choose Refresh."),
    )
    private let noMatch = VPhoneEmptyStateView()
    private let noMatchOverlay = VPhoneAppOverlayView()
    private let countLabel = VPhoneLabel("", .mono(color: .secondaryLabelColor))
    private let countBackground = VPhoneBackgroundView(.windowBackgroundColor)
    private lazy var table = makeTable()
    private lazy var inspectorItem = makeInspectorItem()
    private var inspectorObservation: NSKeyValueObservation?
    /// The model's selection as last shown, put back when new rows come in.
    private var selection = Set<VPhoneAppRecord.ID>()

    init(model: VPhoneAppBrowserModel) {
        self.model = model
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        layOut()

        observe { controller in
            controller.selection = controller.model.selection
            controller.table.selection = controller.selection
        }
        observe { $0.updateContent() }
        observe { $0.updateToolbar() }
        observe { controller in
            let model = controller.model
            controller.statusBar.update(
                isConnected: model.control.isConnected,
                activity: model.activity?.title,
                status: model.status,
            )
        }
        observe { controller in
            controller.countBackground.isHidden = !controller.model.hasLoaded
            controller.countLabel.text = controller.model.countText
        }
        observeChange(of: { $0.model.isInspectorPresented }) { controller, isPresented in
            controller.showInspector(isPresented)
        }
        observeChange(of: { $0.model.control.isConnected }) { controller, isConnected in
            if isConnected {
                Task { [model = controller.model] in await model.refresh() }
            }
        }
        observeChange(of: { $0.model.isSearchFocusRequested }, initial: true) { controller, _ in
            controller.applySearchFocusRequest()
        }
        observeChange(of: { $0.model.isConfirmingUninstall }) { controller, isConfirming in
            if isConfirming {
                controller.confirmUninstall()
            }
        }
        observeChange(of: { $0.model.openURLTarget?.id }) { controller, _ in controller.askForURL() }
        observeChange(of: { $0.model.isImportingPackage }) { controller, isImporting in
            if isImporting {
                controller.choosePackage()
            }
        }
        task { [model] in await model.refresh() }
        // The inspector follows the selection while it is open.
        let inspectedID = { @MainActor [model] in model.isInspectorPresented ? model.selectedApp?.id : nil }
        task(id: inspectedID) { [model] in
            guard model.isInspectorPresented else { return }
            await model.loadDetail(for: inspectedID())
        }
    }

    // MARK: - Layout

    private func layOut() {
        noMatchOverlay.embed(noMatch)
        table.embed(noMatchOverlay)
        countLabel.fixedWidth()
        countBackground.embed(countLabel, insets: NSEdgeInsets(horizontal: 8, vertical: 0))
        countBackground.translatesAutoresizingMaskIntoConstraints = false
        statusBar.addSubview(countBackground)
        NSLayoutConstraint.activate([
            countBackground.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor),
            countBackground.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
        ])

        let main = VPhoneStackView.vertical(spacing: 0, [])
        main.addFullWidth(switcher)
        main.addFullWidth(VPhoneDivider())
        main.addFullWidth(statusBar)
        let mainController = NSViewController()
        mainController.view = main
        let mainItem = NSSplitViewItem(viewController: mainController)
        mainItem.minimumThickness = 320

        let split = NSSplitViewController()
        split.addSplitViewItem(mainItem)
        split.addSplitViewItem(inspectorItem)
        addChild(split)
        install(split.view, showsStatusBar: false)

        // Dragging the divider to the edge closes the inspector too.
        inspectorObservation = inspectorItem.observe(\.isCollapsed, options: [.new]) { [weak self] _, change in
            guard let isCollapsed = change.newValue else { return }
            MainActor.assumeIsolated {
                guard let model = self?.model, model.isInspectorPresented == isCollapsed else { return }
                model.isInspectorPresented = !isCollapsed
            }
        }
    }

    private func makeInspectorItem() -> NSSplitViewItem {
        let controller = NSViewController()
        let info = VPhoneAppInfoView(model: model)
        info.frame.size.width = 320
        controller.view = info
        let item = NSSplitViewItem(inspectorWithViewController: controller)
        item.minimumThickness = 280
        item.maximumThickness = 520
        // The app list gives up the room; the window keeps its size.
        item.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        item.isCollapsed = !model.isInspectorPresented
        return item
    }

    private func showInspector(_ isPresented: Bool) {
        guard inspectorItem.isCollapsed == isPresented else { return }
        if view.window?.isVisible == true {
            inspectorItem.animator().isCollapsed = !isPresented
        } else {
            inspectorItem.isCollapsed = !isPresented
        }
    }

    // MARK: - Search

    private func applySearchFocusRequest() {
        guard model.isSearchFocusRequested else { return }
        model.isSearchFocusRequested = false
        // Opens the field first where the toolbar shows it as a button.
        (searchItem.item as? NSSearchToolbarItem)?.beginSearchInteraction()
    }

    // MARK: - Content

    private func updateContent() {
        guard model.hasLoaded else {
            if model.activity != nil {
                switcher.show(loading)
            } else if !model.control.isConnected {
                switcher.show(notConnected)
            } else if model.loadFailed {
                switcher.show(loadFailed)
            } else {
                switcher.show(loading)
            }
            return
        }
        let apps = model.filteredApps
        table.setRows(apps)
        table.selection = selection
        if table.sortOrder != model.sortOrder {
            table.sortOrder = model.sortOrder
        }
        noMatch.set(
            VPhoneLocalization.string("No Apps"),
            symbol: "app.dashed",
            message: model.searchText.isEmpty
                ? VPhoneLocalization.string("No apps match this filter.")
                : VPhoneLocalization.string("No apps match your search."),
        )
        noMatchOverlay.isHidden = !apps.isEmpty
        guard switcher.current !== table else { return }
        switcher.show(table)
        // The arrow keys and Return work before the first click.
        if let window = view.window, window.firstResponder === window {
            table.focus()
        }
    }

    private func makeTable() -> VPhoneTableView<VPhoneAppRecord> {
        let table = VPhoneTableView(Self.columns)
        table.onSelectionChange = { [model] in model.selection = $0 }
        table.onSortOrderChange = { [model] in model.sortOrder = $0 }
        table.contextMenu = { [weak self] in self?.contextMenu(for: $0) ?? [] }
        table.primaryAction = { [model] ids in
            guard ids.count == 1 else { return }
            model.selection = ids
            model.isInspectorPresented = true
        }
        return table
    }

    private static var columns: [VPhoneTableColumn<VPhoneAppRecord>] {
        [
            .text(
                VPhoneLocalization.string("Name"), min: 100, ideal: 120,
                sort: KeyPathComparator(\.displayName), truncation: .byTruncatingTail,
            ) { $0.displayName },
            .mono(
                VPhoneLocalization.string("Bundle ID"), min: 130, ideal: 160,
                sort: KeyPathComparator(\.bundleID),
            ) { $0.bundleID },
            .mono(
                VPhoneLocalization.string("Version"), min: 52, ideal: 64, max: 140,
                sort: KeyPathComparator(\.version),
                color: { $0.version.isEmpty ? .secondaryLabelColor : .labelColor },
            ) { $0.version.isEmpty ? "—" : $0.version },
            .text(
                VPhoneLocalization.string("Type"), min: 48, ideal: 56, max: 90,
                sort: KeyPathComparator(\.type), style: .secondary, truncation: .byTruncatingTail,
            ) { $0.typeTitle },
            .custom(
                VPhoneLocalization.string("PID"), min: 60, ideal: 64, max: 100,
                sort: KeyPathComparator(\.pid),
            ) {
                VPhoneAppPIDCellView()
            } update: { (cell: VPhoneAppPIDCellView, app) in
                cell.update(app)
            },
        ]
    }

    // MARK: - Row Menu

    private func contextMenu(for ids: Set<VPhoneAppRecord.ID>) -> [NSMenuItem] {
        let model = model
        let targets = model.apps(ids)
        let single = targets.count == 1 ? targets.first : nil
        return [
            VPhoneMenuItem(VPhoneLocalization.string("Launch"), isEnabled: model.canLaunch(ids)) {
                if let single {
                    Task { await model.launch(single) }
                }
            },
            VPhoneMenuItem(VPhoneLocalization.string("Terminate"), isEnabled: model.canTerminate(ids)) {
                Task { await model.terminate(targets) }
            },
            VPhoneMenuItem(VPhoneLocalization.string("Open URL…"), isEnabled: model.canLaunch(ids)) {
                if let single {
                    model.requestOpenURL(single)
                }
            },
            .separator(),
            VPhoneMenuItem(VPhoneLocalization.string("Show Info"), isEnabled: single != nil) {
                model.selection = ids
                model.isInspectorPresented = true
            },
            VPhoneMenuItem(
                VPhoneLocalization.string("Show Data Container"),
                isEnabled: single != nil && model.control.isConnected,
            ) {
                if let single {
                    Task { await model.showDataContainer(single) }
                }
            },
            .separator(),
            VPhoneMenuItem(VPhoneLocalization.string("Copy Bundle ID")) { model.copy(targets.map(\.bundleID)) },
            VPhoneMenuItem(
                VPhoneLocalization.string("Copy Path"),
                isEnabled: !targets.allSatisfy(\.bundlePath.isEmpty),
            ) { model.copy(targets.map(\.bundlePath)) },
            .separator(),
            VPhoneMenuItem(
                VPhoneLocalization.string("Uninstall…"),
                isEnabled: model.canUninstall(ids),
                isDestructive: true,
            ) { model.requestUninstall(targets) },
        ]
    }

    // MARK: - Toolbar

    private lazy var filterSegments = VPhoneSegments(
        VPhoneAppBrowserModel.Filter.allCases.map { ($0, $0.title) },
    ) { [model] in model.filter = $0 }

    private lazy var launchItem = VPhoneToolbarItem.button(
        "launch",
        VPhoneLocalization.string("Launch"),
        symbol: "play",
        help: VPhoneLocalization.string("Launch the selected app (⌘↩)"),
    ) { [weak self] in self?.launchSelected() }

    private lazy var terminateItem = VPhoneToolbarItem.button(
        "terminate",
        VPhoneLocalization.string("Terminate"),
        symbol: "stop",
        help: VPhoneLocalization.string("Terminate the selected apps (⌥⌘Q)"),
    ) { [weak self] in self?.terminateSelected() }

    private lazy var installItem = VPhoneToolbarItem.button(
        "install",
        VPhoneLocalization.string("Install App Package"),
        symbol: "square.and.arrow.down",
        help: VPhoneLocalization.string("Install an IPA or TIPA package (⌘O)"),
    ) { [model] in model.isImportingPackage = true }

    private lazy var refreshItem = VPhoneToolbarItem.button(
        "refresh",
        VPhoneLocalization.string("Refresh"),
        symbol: "arrow.clockwise",
        help: VPhoneLocalization.string("Reload the app list (⌘R)"),
    ) { [model] in Task { await model.refresh() } }

    private lazy var infoItem = VPhoneToolbarItem.button(
        "info",
        VPhoneLocalization.string("App Info"),
        symbol: "info.circle",
        help: VPhoneLocalization.string("Show or hide app info (⌘I)"),
    ) { [model] in model.isInspectorPresented.toggle() }

    private lazy var searchField = VPhoneSearchField(
        placeholder: VPhoneLocalization.string("Search Apps"),
    ) { [model] in model.searchText = $0 }

    private lazy var searchItem = VPhoneToolbarItem.search(searchField)

    override func makeToolbar() -> VPhoneToolbar? {
        VPhoneToolbar(identifier: "vphone-guest-apps", [
            .view(
                "filter",
                VPhoneLocalization.string("Filter"),
                filterSegments,
                help: VPhoneLocalization.string("Filter apps by type (⌘1, ⌘2, ⌘3, ⌘4)"),
                isNavigational: true,
            ),
            launchItem, terminateItem, installItem, refreshItem, infoItem,
            searchItem,
        ])
    }

    private func updateToolbar() {
        filterSegments.selected = model.filter
        launchItem.isEnabled = model.canLaunch(model.selection)
        terminateItem.isEnabled = model.canTerminate(model.selection)
        installItem.isEnabled = !model.isBusy && model.control.isConnected
        refreshItem.isEnabled = !model.isBusy
        searchField.text = model.searchText
    }

    override var shortcuts: [VPhoneShortcut] {
        let model = model
        return VPhoneAppBrowserModel.Filter.allCases.map { filter in
            VPhoneShortcut(filter.shortcut) { model.filter = filter }
        } + [
            VPhoneShortcut("r", isEnabled: !model.isBusy) { Task { await model.refresh() } },
            VPhoneShortcut("i") { model.isInspectorPresented.toggle() },
            VPhoneShortcut(VPhoneShortcut.returnKey, isEnabled: model.canLaunch(model.selection)) { [weak self] in
                self?.launchSelected()
            },
            VPhoneShortcut("q", [.command, .option], isEnabled: model.canTerminate(model.selection)) { [weak self] in
                self?.terminateSelected()
            },
            VPhoneShortcut(VPhoneShortcut.deleteKey, isEnabled: model.canUninstall(model.selection)) {
                model.requestUninstall(model.apps(model.selection))
            },
            VPhoneShortcut("o", isEnabled: !model.isBusy && model.control.isConnected) {
                model.isImportingPackage = true
            },
        ]
    }

    // MARK: - Actions

    private func launchSelected() {
        if let app = model.selectedApp {
            Task { [model] in await model.launch(app) }
        }
    }

    private func terminateSelected() {
        Task { [model] in await model.terminate(model.apps(model.selection)) }
    }

    private func confirmUninstall() {
        guard let window = view.window else { return }
        let targets = model.uninstallCandidates
        let title = if targets.count == 1, let app = targets.first {
            VPhoneLocalization.string("Uninstall “\(app.displayName)”?")
        } else {
            VPhoneLocalization.string("Uninstall \(targets.count) apps?")
        }
        window.confirm(
            title,
            VPhoneLocalization.string("The app, its data container and its plug-ins' data are removed from the guest. This cannot be undone."),
            action: VPhoneLocalization.string("Uninstall"),
            isDestructive: true,
            cancel: VPhoneLocalization.string("Cancel"),
            onCancel: { [model] in
                model.isConfirmingUninstall = false
                model.uninstallCandidates = []
            },
        ) { [model] in
            model.isConfirmingUninstall = false
            Task { await model.uninstallConfirmed() }
        }
    }

    private func askForURL() {
        guard let app = model.openURLTarget, let window = view.window else { return }
        window.present(VPhoneAppOpenURLSheetController(model: model, app: app)) { [model] in
            model.openURLTarget = nil
        }
    }

    private func choosePackage() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = VPhoneInstallPackage.allowedContentTypes
        VPhoneAlert.present(panel, on: view.window) { [model] response in
            model.isImportingPackage = false
            guard response == .OK, let url = panel.url else { return }
            Task { await model.install(packageAt: url) }
        }
    }
}

// MARK: - Overlay

/// Lets clicks through to what is under it.
private final class VPhoneAppOverlayView: NSView {
    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }
}

// MARK: - PID Cell

/// A green dot and the PID of a running app, or a dash.
private final class VPhoneAppPIDCellView: NSTableCellView {
    private let dot = VPhoneDotView()
    private let label = VPhoneLabel("", .mono(), truncation: .byTruncatingMiddle)

    init() {
        super.init(frame: .zero)
        label.translatesAutoresizingMaskIntoConstraints = false
        dot.translatesAutoresizingMaskIntoConstraints = false
        // The label is a direct subview, which is what lets the row turn its
        // text light when it is selected.
        addSubview(dot)
        addSubview(label)
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.topAnchor.constraint(equalTo: topAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func update(_ app: VPhoneAppRecord) {
        dot.color = app.isRunning ? .systemGreen : nil
        label.text = app.isRunning ? String(app.pid) : "—"
        label.textColor = app.isRunning ? .labelColor : .secondaryLabelColor
        label.toolTip = label.text
        setAccessibilityLabel(app.isRunning
            ? VPhoneLocalization.string("Running, PID \(app.pid)")
            : VPhoneLocalization.string("Not running"))
    }
}

// MARK: - Open URL Sheet

/// Opens a URL in one app through `apps.open_url`.
final class VPhoneAppOpenURLSheetController: VPhoneSheetController {
    private let model: VPhoneAppBrowserModel
    private let app: VPhoneAppRecord
    private lazy var field = VPhoneTextField(
        model.openURLText,
        placeholder: "scheme://path",
        font: .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
    ) { [model] in model.openURLText = $0 }
    private lazy var openButton = VPhoneButton(VPhoneLocalization.string("Open")) { [weak self] in
        self?.open()
    }.asDefault()

    init(model: VPhoneAppBrowserModel, app: VPhoneAppRecord) {
        self.model = model
        self.app = app
        super.init(title: VPhoneLocalization.string("Open URL in \(app.displayName)"), width: 400)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let content = NSView()
        content.embed(field, insets: NSEdgeInsets(all: 16))
        field.setAccessibilityLabel(VPhoneLocalization.string("URL"))
        field.onSubmit = { [weak self] in self?.open() }
        install(content: content, actions: [
            VPhoneButton(VPhoneLocalization.string("Cancel")) { [weak self] in self?.dismissSheet() }.asCancel(),
            openButton,
        ])
        observe { $0.openButton.isEnabled = !$0.isBlank }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(field)
    }

    private var isBlank: Bool {
        model.openURLText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func open() {
        // Return in the empty field does what the disabled button would.
        guard !isBlank else { return }
        let url = model.openURLText
        dismissSheet()
        Task { [model, app] in await model.openURL(url, in: app) }
    }
}
