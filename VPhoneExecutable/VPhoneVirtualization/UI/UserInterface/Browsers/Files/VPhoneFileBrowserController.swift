import AppKit
import VPhoneCoreKit
import VPhoneInterfaceKit

/// The guest's files: a table of one folder over a bar with the path, and a
/// target for files dragged in from Finder.
final class VPhoneFileBrowserController: VPhoneGuestToolController {
    private let model: VPhoneFileBrowserModel
    private lazy var table = makeTable()
    private lazy var pathBar = VPhoneFilePathBarView(model: model)
    private let transfer = VPhoneFileTransferView()
    private let dropHighlight = VPhoneFileDropHighlightView()
    private let errorAlert = VPhoneBrowserErrorAlert()
    /// The model's selection as last shown, put back when new rows come in.
    private var selection = Set<VPhoneRemoteFile.ID>()

    init(model: VPhoneFileBrowserModel) {
        self.model = model
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let content = VPhoneStackView.vertical(spacing: 0, [])
        content.addFullWidth(table)
        content.addFullWidth(pathBar)
        let dropView = VPhoneFileDropView(
            canDrop: { [model] in !model.isTransferring },
            onTarget: { [dropHighlight] in dropHighlight.isHidden = !$0 },
            onDrop: { [model] in Self.upload($0, to: model) },
        )
        for part in [content, transfer, dropHighlight] {
            dropView.embed(part)
        }
        dropHighlight.isHidden = true
        install(dropView, showsStatusBar: false)

        observe { controller in
            controller.selection = controller.model.selection
            controller.table.selection = controller.selection
        }
        observe { $0.updateRows() }
        observe { $0.updateTransfer() }
        observe { $0.updateToolbar() }
        observe { $0.dropHighlight.path = $0.model.currentPath }
        observeChange(of: { $0.model.selection }) { controller, _ in controller.model.closeQuickLook() }
        observeChange(of: { $0.model.error }, initial: true) { controller, error in
            controller.errorAlert.update(error, over: controller.view.window) { [model = controller.model] in
                model.error = nil
            }
        }
        task { [model] in await model.refresh() }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        // Space, Return and the arrow keys work before the first click.
        if let window = view.window, window.firstResponder === window {
            table.focus()
        }
    }

    // MARK: - Toolbar

    private lazy var backItem = VPhoneToolbarItem.button(
        "back",
        VPhoneLocalization.string("Back"),
        symbol: "chevron.left",
        isNavigational: true,
    ) { [model] in model.goBack() }

    private lazy var forwardItem = VPhoneToolbarItem.button(
        "forward",
        VPhoneLocalization.string("Forward"),
        symbol: "chevron.right",
        isNavigational: true,
    ) { [model] in model.goForward() }

    private lazy var newFolderItem = VPhoneToolbarItem.button(
        "newFolder",
        VPhoneLocalization.string("New Folder"),
        symbol: "folder.badge.plus",
    ) { [weak self] in self?.askForNewFolder() }

    private lazy var uploadItem = VPhoneToolbarItem.button(
        "upload",
        VPhoneLocalization.string("Upload"),
        symbol: "square.and.arrow.up",
    ) { [weak self] in self?.chooseUpload() }

    private lazy var downloadItem = VPhoneToolbarItem.button(
        "download",
        VPhoneLocalization.string("Download"),
        symbol: "square.and.arrow.down",
    ) { [weak self] in self?.chooseDownload() }

    private lazy var deleteItem = VPhoneToolbarItem.button(
        "delete",
        VPhoneLocalization.string("Delete"),
        symbol: "trash",
    ) { [model] in Task { await model.deleteSelected() } }

    private lazy var refreshItem = VPhoneToolbarItem.button(
        "refresh",
        VPhoneLocalization.string("Refresh"),
        symbol: "arrow.clockwise",
    ) { [model] in Task { await model.refresh() } }

    private lazy var searchField = VPhoneSearchField(
        placeholder: VPhoneLocalization.string("Filter files"),
    ) { [model] in model.searchText = $0 }

    override func makeToolbar() -> VPhoneToolbar? {
        VPhoneToolbar(identifier: "vphone-files", [
            backItem, forwardItem,
            newFolderItem, uploadItem, downloadItem, deleteItem, refreshItem,
            .flexibleSpace(), .search(searchField),
        ])
    }

    private func updateToolbar() {
        backItem.isEnabled = model.canGoBack
        forwardItem.isEnabled = model.canGoForward
        downloadItem.isEnabled = !model.selection.isEmpty
        deleteItem.isEnabled = !model.selection.isEmpty
        searchField.text = model.searchText
        searchField.isEnabled = !model.isTransferring
    }

    override var shortcuts: [VPhoneShortcut] {
        // ⌘← and ⌘→ move the insertion point while the filter is edited.
        let isEditing = searchField.currentEditor() != nil
        return [
            VPhoneShortcut(Self.leftArrow, isEnabled: model.canGoBack && !isEditing) { [model] in model.goBack() },
            VPhoneShortcut(Self.rightArrow, isEnabled: model.canGoForward && !isEditing) { [model] in model.goForward() },
            VPhoneShortcut("n") { [weak self] in self?.askForNewFolder() },
            VPhoneShortcut("r") { [model] in Task { await model.refresh() } },
        ]
    }

    private static let leftArrow = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
    private static let rightArrow = String(UnicodeScalar(NSRightArrowFunctionKey)!)

    // MARK: - Content

    private func updateRows() {
        table.setRows(model.filteredFiles)
        table.selection = selection
        if table.sortOrder != model.sortOrder {
            table.sortOrder = model.sortOrder
        }
    }

    private func updateTransfer() {
        let isTransferring = model.isTransferring
        table.isEnabled = !isTransferring
        table.alphaValue = isTransferring ? 0.25 : 1
        pathBar.isEnabled = !isTransferring
        pathBar.alphaValue = table.alphaValue
        transfer.isHidden = !isTransferring
        transfer.update(name: model.transferName, current: model.transferCurrent, total: model.transferTotal)
    }

    private func makeTable() -> VPhoneTableView<VPhoneRemoteFile> {
        let table = VPhoneTableView(Self.columns)
        table.onSelectionChange = { [model] in model.selection = $0 }
        table.onSortOrderChange = { [model] in model.sortOrder = $0 }
        table.contextMenu = { [weak self] in self?.contextMenu(for: $0) ?? [] }
        table.primaryAction = { [weak self] in self?.open($0) }
        table.dragItem = { [control = model.control] in VPhoneRemoteFilePromise.provider(for: $0, control: control) }
        table.onKeyDown = { [model] event in
            guard event.charactersIgnoringModifiers == " " else { return false }
            model.quickLookSelected()
            return true
        }
        return table
    }

    // MARK: - Context Menu

    private func contextMenu(for ids: Set<VPhoneRemoteFile.ID>) -> [NSMenuItem] {
        let model = model
        var items: [NSMenuItem] = [
            VPhoneMenuItem(VPhoneLocalization.string("Open")) { [weak self] in self?.open(ids) },
            VPhoneMenuItem(VPhoneLocalization.string("Download")) { [weak self] in
                model.selection = ids
                self?.chooseDownload()
            },
        ]
        if ids.count == 1, let file = model.files.first(where: { ids.contains($0.id) }) {
            items.append(VPhoneMenuItem(VPhoneLocalization.string("Rename…")) { [weak self] in
                self?.askForNewName(of: file)
            })
        }
        items += [
            VPhoneMenuItem(VPhoneLocalization.string("Delete")) {
                model.selection = ids
                Task { await model.deleteSelected() }
            },
            .separator(),
            VPhoneMenuItem(VPhoneLocalization.string("Refresh")) { Task { await model.refresh() } },
            .separator(),
            VPhoneMenuItem(VPhoneLocalization.string("Copy Name")) { [weak self] in self?.copy(\.name, ids: ids) },
            VPhoneMenuItem(VPhoneLocalization.string("Copy Path")) { [weak self] in self?.copy(\.path, ids: ids) },
            .separator(),
            VPhoneMenuItem(VPhoneLocalization.string("Upload…")) { [weak self] in self?.chooseUpload() },
            VPhoneMenuItem(VPhoneLocalization.string("New Folder…")) { [weak self] in self?.askForNewFolder() },
        ]
        return items
    }

    // MARK: - Actions

    private func open(_ ids: Set<VPhoneRemoteFile.ID>) {
        guard let id = ids.first,
              let file = model.filteredFiles.first(where: { $0.id == id })
        else { return }
        model.openItem(file)
    }

    private func chooseUpload() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        VPhoneAlert.present(panel, on: view.window) { [model] response in
            guard response == .OK else { return }
            Task { await model.uploadFiles(urls: panel.urls) }
        }
    }

    private func chooseDownload() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = VPhoneLocalization.text("Save Here")
        VPhoneAlert.present(panel, on: view.window) { [model] response in
            guard response == .OK, let url = panel.url else { return }
            Task { await model.downloadSelected(to: url) }
        }
    }

    private static func upload(_ urls: [URL], to model: VPhoneFileBrowserModel) {
        guard !urls.isEmpty else {
            model.error = VPhoneLocalization.text(
                "Unable to read the dropped items. Drag files from Finder, then try again.",
            )
            return
        }
        Task { await model.uploadFiles(urls: urls) }
    }

    private func askForNewFolder() {
        view.window?.present(VPhoneFileNameSheetController(
            title: VPhoneLocalization.string("New Folder"),
            placeholder: VPhoneLocalization.string("Folder name"),
            action: VPhoneLocalization.string("Create"),
        ) { [model] name in
            Task { await model.createNewFolder(name: name) }
        })
    }

    private func askForNewName(of file: VPhoneRemoteFile) {
        view.window?.present(VPhoneFileNameSheetController(
            title: VPhoneLocalization.string("Rename"),
            placeholder: VPhoneLocalization.string("Name"),
            name: file.name,
            action: VPhoneLocalization.string("Rename"),
        ) { [model] name in
            Task { await model.renameFile(file, to: name) }
        })
    }

    private func copy(_ keyPath: KeyPath<VPhoneRemoteFile, String>, ids: Set<VPhoneRemoteFile.ID>) {
        let text = model.filteredFiles
            .filter { ids.contains($0.id) }
            .map { $0[keyPath: keyPath] }
            .joined(separator: "\n")
        NSPasteboard.general.prepareForNewContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Columns

    private static var columns: [VPhoneTableColumn<VPhoneRemoteFile>] {
        let mono = VPhoneTextStyle.mono(NSFont.systemFontSize)
        return [
            // By path, which in one folder is by name, so that sorting by name
            // shows its arrow over the Name column.
            .custom("", min: 28, max: 28, sort: KeyPathComparator(\.path)) {
                VPhoneSymbolView()
            } update: { (icon: VPhoneSymbolView, file) in
                icon.set(file.icon, color: file.isDirectoryLike ? .systemBlue : .secondaryLabelColor)
            },
            .text(
                VPhoneLocalization.string("Name"), min: 100, ideal: 200,
                sort: KeyPathComparator(\.name), truncation: .byTruncatingTail,
            ) { $0.name },
            .text(
                VPhoneLocalization.string("Permissions"), min: 80, max: 80,
                sort: KeyPathComparator(\.permissions), style: mono, truncation: .byTruncatingTail,
            ) { $0.permissions },
            .text(
                VPhoneLocalization.string("File Size"), min: 50, ideal: 80,
                sort: KeyPathComparator(\.size), style: mono, truncation: .byTruncatingTail,
                color: { $0.isDirectoryLike ? .secondaryLabelColor : .labelColor },
            ) { $0.displaySize },
            .text(
                VPhoneLocalization.string("Modified"), min: 80, ideal: 140,
                sort: KeyPathComparator(\.modified), truncation: .byTruncatingTail,
            ) { $0.displayDate },
        ]
    }
}

// MARK: - Path Bar

/// The bar under the table: connection, the path as buttons, the item count.
private final class VPhoneFilePathBarView: NSView {
    private static let barHeight: CGFloat = 24

    private let model: VPhoneFileBrowserModel
    private let dot = VPhoneDotView(diameter: 8)
    private let crumbs = VPhoneStackView.horizontal(spacing: 4, [])
    private let countLabel = VPhoneLabel("", .mono(color: .secondaryLabelColor))

    init(model: VPhoneFileBrowserModel) {
        self.model = model
        super.init(frame: .zero)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.verticalScrollElasticity = .none
        scroll.documentView = crumbs
        crumbs.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            crumbs.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            crumbs.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            crumbs.heightAnchor.constraint(equalTo: scroll.contentView.heightAnchor),
        ])
        countLabel.alignment = .center
        countLabel.fixedWidth()
        countLabel.minWidth(60)

        embed(VPhoneBackgroundView(.windowBackgroundColor))
        embed(VPhoneStackView.horizontal(
            spacing: 6,
            insets: NSEdgeInsets(horizontal: 8, vertical: 0),
            [
                dot,
                VPhoneDivider(vertical: true).height(Self.barHeight),
                scroll.height(Self.barHeight).flexibleWidth(),
                VPhoneDivider(vertical: true).height(Self.barHeight),
                countLabel,
            ],
        ))
        height(Self.barHeight)

        observe { $0.dot.color = $0.model.control.isConnected ? .systemGreen : .systemOrange }
        observe { $0.showCrumbs($0.model.breadcrumbs) }
        observe { $0.countLabel.text = $0.model.statusText }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var isEnabled = true {
        didSet { enableCrumbs() }
    }

    private func showCrumbs(_ breadcrumbs: [(name: String, path: String)]) {
        var views: [NSView] = []
        for crumb in breadcrumbs {
            if crumb.path != "/" || breadcrumbs.count == 1 {
                views.append(VPhoneSymbolView("chevron.right", size: 8, weight: .semibold, color: .tertiaryLabelColor))
            }
            let button = VPhoneButton(crumb.name, look: .borderless) { [model] in model.goToBreadcrumb(crumb.path) }
            button.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
            views.append(button)
        }
        crumbs.setViews(views)
        enableCrumbs()
    }

    private func enableCrumbs() {
        for case let button as NSButton in crumbs.arrangedSubviews {
            button.isEnabled = isEnabled
        }
    }
}

// MARK: - Transfer Progress

/// Covers the browser while a file is on its way in either direction.
private final class VPhoneFileTransferView: NSVisualEffectView {
    private let bar = NSProgressIndicator.bar()
    private let nameLabel: VPhoneLabel
    private let amountLabel: VPhoneLabel

    init() {
        let style = VPhoneTextStyle.mono(NSFont.preferredFont(forTextStyle: .footnote).pointSize)
        nameLabel = VPhoneLabel("", style)
        amountLabel = VPhoneLabel("", style)
        amountLabel.fixedWidth()
        super.init(frame: .zero)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        let stack = VPhoneStackView.vertical(spacing: 12, alignment: .centerX, [NSProgressIndicator.spinner()])
        stack.addFullWidth(bar)
        stack.addFullWidth(VPhoneStackView.horizontal([nameLabel, VPhoneSpacer(), amountLabel]))
        embedCentered(stack, margin: 24)
        let width = stack.widthAnchor.constraint(equalToConstant: 300)
        width.priority = .defaultHigh
        width.isActive = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func update(name: String?, current: Int64, total: Int64) {
        bar.isHidden = total <= 0
        bar.doubleValue = total > 0 ? Double(current) / Double(total) : 0
        nameLabel.text = name ?? VPhoneLocalization.string("Transferring…")
        amountLabel.isHidden = total <= 0
        amountLabel.text = VPhoneLocalization.format("%@ / %@", Self.format(current), Self.format(total))
    }

    private static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - Drop Target

/// Takes files dragged from Finder anywhere over what it holds.
private final class VPhoneFileDropView: NSView {
    private let canDrop: () -> Bool
    private let onTarget: (Bool) -> Void
    private let onDrop: ([URL]) -> Void

    init(
        canDrop: @escaping () -> Bool,
        onTarget: @escaping (Bool) -> Void,
        onDrop: @escaping ([URL]) -> Void,
    ) {
        self.canDrop = canDrop
        self.onTarget = onTarget
        self.onDrop = onDrop
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        draggingUpdated(sender)
    }

    override func draggingUpdated(_: any NSDraggingInfo) -> NSDragOperation {
        let accepts = canDrop()
        onTarget(accepts)
        return accepts ? .copy : []
    }

    override func draggingExited(_: (any NSDraggingInfo)?) {
        onTarget(false)
    }

    override func draggingEnded(_: any NSDraggingInfo) {
        onTarget(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onTarget(false)
        guard canDrop() else { return false }
        let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true],
        ) as? [URL]
        onDrop(urls ?? [])
        return true
    }
}

/// Drawn over the whole window while files are dragged in from Finder.
private final class VPhoneFileDropHighlightView: NSView {
    private let label = VPhoneIconLabel(symbol: "square.and.arrow.up", text: "", .headline)

    init() {
        super.init(frame: .zero)
        label.label.lineBreakMode = .byTruncatingMiddle
        let capsule = VPhoneFileDropCapsuleView()
        capsule.embed(label, insets: NSEdgeInsets(horizontal: 14, vertical: 8))
        embedCentered(capsule, margin: 12)
        setAccessibilityHidden(true)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var path = "" {
        didSet { label.label.text = VPhoneLocalization.string("Drop to Upload to \(path)") }
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    override func draw(_: NSRect) {
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 5), xRadius: 7, yRadius: 7)
        NSColor.controlAccentColor.withAlphaComponent(0.08).setFill()
        outline.fill()
        NSColor.controlAccentColor.setStroke()
        outline.lineWidth = 2
        outline.stroke()
    }
}

private final class VPhoneFileDropCapsuleView: NSVisualEffectView {
    init() {
        super.init(frame: .zero)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }
}

// MARK: - Name Sheet

/// Asks for the name of a new folder, or a new name for `name`.
private final class VPhoneFileNameSheetController: VPhoneSheetController {
    private let originalName: String
    private let onSubmit: @MainActor (String) -> Void
    private let field: VPhoneTextField
    private let submitButton: VPhoneButton

    init(
        title: String,
        placeholder: String,
        name: String = "",
        action: String,
        onSubmit: @escaping @MainActor (String) -> Void,
    ) {
        originalName = name
        self.onSubmit = onSubmit
        field = VPhoneTextField(name, placeholder: placeholder)
        submitButton = VPhoneButton(action).asDefault()
        super.init(title: title, width: 300)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let content = NSView()
        content.embed(field, insets: NSEdgeInsets(all: 16))
        install(content: content, actions: [
            VPhoneButton(VPhoneLocalization.string("Cancel")) { [weak self] in self?.dismissSheet() }.asCancel(),
            submitButton,
        ])
        field.onChange = { [weak self] _ in self?.updateButton() }
        field.onSubmit = { [weak self] in self?.submit() }
        submitButton.onPress = { [weak self] in self?.submit() }
        updateButton()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(field)
    }

    /// What was typed, when it can be used.
    private var validName: String? {
        let name = field.text.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name != ".", name != "..", name != originalName,
              !name.contains("/"), !name.contains("\0")
        else { return nil }
        return name
    }

    private func updateButton() {
        submitButton.isEnabled = validName != nil
    }

    private func submit() {
        guard let name = validName else { return }
        dismissSheet()
        onSubmit(name)
    }
}
