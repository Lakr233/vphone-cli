import AppKit
import VPhoneInterfaceKit

/// The guest's keychain items, with an optional panel of what the guest
/// reported while reading them.
final class VPhoneKeychainBrowserController: VPhoneGuestToolController {
    private let model: VPhoneKeychainBrowserModel
    private lazy var table = makeTable()
    private let controlBar = VPhoneKeychainControlBarView()
    private let diagnosticsDivider = VPhoneDivider()
    private let diagnostics = VPhoneKeychainDiagnosticsView()
    private let errorAlert = VPhoneBrowserErrorAlert()
    private weak var editSheet: VPhoneKeychainEditSheetController?
    /// The model's selection as last shown, put back when new rows come in.
    private var selection = Set<VPhoneKeychainItem.ID>()

    init(model: VPhoneKeychainBrowserModel) {
        self.model = model
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let content = VPhoneStackView.vertical(spacing: 0, [])
        for part in [table, controlBar, diagnosticsDivider, diagnostics] {
            content.addFullWidth(part)
        }
        install(content, showsStatusBar: false)

        observe { controller in
            controller.selection = controller.model.selection
            controller.table.selection = controller.selection
        }
        observe { $0.updateRows() }
        observe { controller in
            let model = controller.model
            controller.controlBar.update(
                isConnected: model.control.isConnected,
                status: model.statusText,
                isLoading: model.isLoading,
            )
        }
        observe { controller in
            controller.diagnosticsDivider.isHidden = !controller.model.showDiagnostics
            controller.diagnostics.isHidden = !controller.model.showDiagnostics
            controller.diagnostics.update(controller.model.diagnostics)
        }
        observe { controller in
            let filter = controller.model.filterClass
            controller.classSegments.selected = VPhoneKeychainBrowserModel.classFilters.firstIndex { $0.value == filter }
            controller.searchField.text = controller.model.searchText
        }
        observeChange(of: { $0.model.control.isConnected }) { controller, isConnected in
            if isConnected, controller.model.items.isEmpty {
                Task { [model = controller.model] in await model.refresh() }
            }
        }
        observeChange(of: { $0.model.filterClass }) { controller, _ in controller.model.selection.removeAll() }
        observeChange(of: { $0.model.searchText }) { controller, _ in controller.model.selection.removeAll() }
        observeChange(of: { $0.model.error }, initial: true) { controller, error in
            controller.errorAlert.update(error, over: controller.view.window) { [model = controller.model] in
                model.error = nil
            }
        }
        observeChange(of: { $0.model.pendingDeletion }) { controller, ids in controller.confirmDeletion(of: ids) }
        observeChange(of: { $0.model.editing?.id }) { controller, _ in controller.showEditSheet() }
        task { [model] in await model.refresh() }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        // The arrow keys work before the first click.
        if let window = view.window, window.firstResponder === window {
            table.focus()
        }
    }

    // MARK: - Toolbar

    private lazy var classSegments = VPhoneSegments(
        VPhoneKeychainBrowserModel.classFilters.enumerated().map { ($0.offset, VPhoneLocalization.text($0.element.label)) },
        selected: 0,
    ) { [model] in model.filterClass = VPhoneKeychainBrowserModel.classFilters[$0].value }

    private lazy var searchField = VPhoneSearchField(
        placeholder: VPhoneLocalization.string("Search Keychain"),
    ) { [model] in model.searchText = $0 }

    private lazy var searchItem = VPhoneToolbarItem.search(searchField, width: 190)

    override func makeToolbar() -> VPhoneToolbar? {
        // Six titles of one width would leave the search field no room.
        classSegments.segmentDistribution = .fillProportionally
        classSegments.frame.size = NSSize(width: 420, height: 28)
        let classItem = VPhoneToolbarItem.view(
            "keychain-class",
            VPhoneLocalization.string("Item Type"),
            classSegments,
            help: VPhoneLocalization.string("Filter keychain items by type"),
        )
        searchItem.item.label = VPhoneLocalization.string("Search Keychain")
        // The actions give up their room before these two do.
        classItem.item.visibilityPriority = .high
        searchItem.item.visibilityPriority = .high
        let actionsItem = VPhoneToolbarItem.menu(
            "keychain-actions",
            VPhoneLocalization.string("Actions"),
            symbol: "ellipsis.circle",
        ) { [weak self] in self?.actions ?? [] }
        return VPhoneToolbar(identifier: "vphone-keychain-toolbar", [
            classItem, .flexibleSpace(), searchItem, actionsItem,
        ])
    }

    private var actions: [NSMenuItem] {
        let model = model
        return [
            VPhoneMenuItem(VPhoneLocalization.string("Refresh")) { Task { await model.refresh() } },
            VPhoneMenuItem(VPhoneLocalization.string("Copy Selected Rows")) { model.copyRows(ids: model.selection) },
            VPhoneMenuItem(VPhoneLocalization.string("Show Diagnostics")) { model.showDiagnostics.toggle() },
            .separator(),
            VPhoneMenuItem(VPhoneLocalization.string("Add Test Item")) { Task { await model.addTestItem() } },
            VPhoneMenuItem(VPhoneLocalization.string("Remove Test Item")) { Task { await model.removeTestItem() } },
        ]
    }

    func focusSearch() {
        (searchItem.item as? NSSearchToolbarItem)?.beginSearchInteraction()
    }

    // MARK: - Table

    private func updateRows() {
        table.setRows(model.filteredItems)
        table.selection = selection
        // Two columns sort by class; the header the user clicked keeps its
        // arrow.
        if table.sortOrder != model.sortOrder {
            table.sortOrder = model.sortOrder
        }
    }

    private func makeTable() -> VPhoneTableView<VPhoneKeychainItem> {
        let table = VPhoneTableView(Self.columns)
        table.onSelectionChange = { [model] in model.selection = $0 }
        table.onSortOrderChange = { [model] in model.sortOrder = $0 }
        table.contextMenu = { [weak self] in self?.contextMenu(for: $0) ?? [] }
        return table
    }

    private static var columns: [VPhoneTableColumn<VPhoneKeychainItem>] {
        let mono = VPhoneTextStyle.mono(NSFont.systemFontSize)
        return [
            .custom("", min: 28, max: 28, sort: KeyPathComparator(\.itemClass)) {
                VPhoneSymbolView()
            } update: { (icon: VPhoneSymbolView, item) in
                icon.set(item.classIcon, color: .secondaryLabelColor)
                icon.toolTip = item.displayClass
            },
            .text(
                VPhoneLocalization.string("Class"), min: 60, ideal: 80, max: 100,
                sort: KeyPathComparator(\.itemClass), style: mono, truncation: .byTruncatingTail,
            ) { $0.displayClass },
            .text(
                VPhoneLocalization.string("Account"), min: 80, ideal: 150,
                sort: KeyPathComparator(\.account), truncation: .byTruncatingTail, help: { $0.account },
            ) { text($0.account, of: $0) },
            .text(
                VPhoneLocalization.string("Service"), min: 80, ideal: 150,
                sort: KeyPathComparator(\.service), truncation: .byTruncatingTail, help: { $0.service },
            ) { text($0.service, of: $0) },
            .text(
                VPhoneLocalization.string("Access Group"), min: 80, ideal: 160,
                sort: KeyPathComparator(\.accessGroup), style: mono, truncation: .byTruncatingTail,
                help: { $0.accessGroup },
            ) { $0.accessGroup.isEmpty ? "-" : $0.accessGroup },
            .text(
                VPhoneLocalization.string("Protection"), min: 40, ideal: 60, max: 80,
                sort: KeyPathComparator(\.protection), style: mono, truncation: .byTruncatingTail,
                help: { $0.protectionDescription },
            ) { $0.protection.isEmpty ? "-" : $0.protection },
            .text(
                VPhoneLocalization.string("Value"), min: 60, ideal: 120,
                sort: KeyPathComparator(\.value), style: mono, truncation: .byTruncatingTail,
            ) { $0.displayValue },
            .text(
                VPhoneLocalization.string("Modified"), min: 80, ideal: 120,
                sort: KeyPathComparator(\.displayName), truncation: .byTruncatingTail,
            ) { $0.displayDate },
        ]
    }

    private static func text(_ attribute: String, of item: VPhoneKeychainItem) -> String {
        guard attribute.isEmpty else { return attribute }
        return item.protectedMetadata ? VPhoneLocalization.string("Protected") : "-"
    }

    // MARK: - Context Menu

    private func contextMenu(for ids: Set<VPhoneKeychainItem.ID>) -> [NSMenuItem] {
        let model = model
        let editable = model.editableItems(ids: ids)
        var items: [NSMenuItem] = []
        if model.canEdit, !editable.isEmpty {
            items = [
                VPhoneMenuItem(VPhoneLocalization.string("Reveal Value")) { Task { await model.reveal(ids: ids) } },
                VPhoneMenuItem(VPhoneLocalization.string("Edit Value…"), isEnabled: editable.count == 1) {
                    Task { await model.beginEditing(ids: ids) }
                },
                VPhoneMenuItem(VPhoneLocalization.string("Delete"), isDestructive: true) { model.pendingDeletion = ids },
                .separator(),
            ]
        }
        let copy = { @MainActor [weak self] (title: String, keyPath: KeyPath<VPhoneKeychainItem, String>) in
            VPhoneMenuItem(title) { self?.copy(keyPath, ids: ids) }
        }
        items += [
            copy(VPhoneLocalization.string("Copy Account"), \.account),
            copy(VPhoneLocalization.string("Copy Service"), \.service),
            copy(VPhoneLocalization.string("Copy Value"), \.value),
            copy(VPhoneLocalization.string("Copy Access Group"), \.accessGroup),
            copy(VPhoneLocalization.string("Copy Protection"), \.protection),
            .separator(),
            VPhoneMenuItem(VPhoneLocalization.string("Copy Row (TSV)")) { model.copyRows(ids: ids) },
            .separator(),
            VPhoneMenuItem(VPhoneLocalization.string("Refresh")) { Task { await model.refresh() } },
        ]
        return items
    }

    private func copy(_ keyPath: KeyPath<VPhoneKeychainItem, String>, ids: Set<VPhoneKeychainItem.ID>) {
        let values = model.filteredItems
            .filter { ids.contains($0.id) }
            .map { $0[keyPath: keyPath] }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !values.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(values, forType: .string)
    }

    // MARK: - Dialogs

    private func confirmDeletion(of ids: Set<VPhoneKeychainItem.ID>?) {
        guard let ids, let window = view.window else { return }
        window.confirm(
            VPhoneLocalization.string("Delete the selected keychain items?"),
            VPhoneLocalization.string("The guest removes them from its keychain. This cannot be undone."),
            action: VPhoneLocalization.string("Delete"),
            isDestructive: true,
            cancel: VPhoneLocalization.string("Cancel"),
            onCancel: { [model] in model.pendingDeletion = nil },
        ) { [model] in
            model.pendingDeletion = nil
            Task { await model.delete(ids: ids) }
        }
    }

    /// The sheet is up for as long as the model has a value being edited:
    /// saving and canceling both clear it.
    private func showEditSheet() {
        guard let editing = model.editing else {
            editSheet?.dismissSheet()
            editSheet = nil
            return
        }
        guard editSheet == nil else { return }
        let sheet = VPhoneKeychainEditSheetController(model: model, item: editing.item, value: editing.value)
        editSheet = sheet
        view.window?.present(sheet)
    }
}

// MARK: - Control Bar

/// The bar under the table: connection, the item count, and a spinner while
/// the items load.
private final class VPhoneKeychainControlBarView: NSView {
    private static let barHeight: CGFloat = 24

    private let dot = VPhoneDotView(diameter: 8)
    private let label = VPhoneLabel("", .mono(color: .secondaryLabelColor))
    private let spinner = NSProgressIndicator.spinner(.small)

    init() {
        super.init(frame: .zero)
        label.alignment = .center
        label.minWidth(60)
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        embed(VPhoneBackgroundView(.windowBackgroundColor))
        embed(VPhoneStackView.horizontal(
            spacing: 6,
            insets: NSEdgeInsets(horizontal: 8, vertical: 0),
            [dot, VPhoneDivider(vertical: true).height(Self.barHeight), label, VPhoneSpacer(), spinner],
        ))
        height(Self.barHeight)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func update(isConnected: Bool, status: String, isLoading: Bool) {
        dot.color = isConnected ? .systemGreen : .systemOrange
        label.text = status
        spinner.isHidden = !isLoading
    }
}

// MARK: - Diagnostics

/// What the guest reported while it read the keychain, one entry a line.
private final class VPhoneKeychainDiagnosticsView: NSView {
    private let countLabel = VPhoneLabel("", .mono(10, color: .tertiaryLabelColor))
    private let textView = VPhoneTextView(
        editable: false,
        inset: NSSize(width: 3, height: 2),
        drawsBackground: false,
    )
    private var lines: [String] = []

    init() {
        super.init(frame: .zero)
        let copyButton = VPhoneButton(
            symbol: "doc.on.doc",
            look: .borderless,
            help: VPhoneLocalization.string("Copy diagnostics to clipboard"),
        ) { [weak self] in self?.copyLines() }
        copyButton.image = .symbol("doc.on.doc", size: 10, label: copyButton.toolTip)
        countLabel.fixedWidth()

        let header = NSView()
        header.embed(VPhoneBackgroundView(.windowBackgroundColor))
        header.embed(VPhoneStackView.horizontal(insets: NSEdgeInsets(horizontal: 8, vertical: 4), [
            VPhoneLabel(
                VPhoneLocalization.string("Diagnostics"),
                .mono(weight: .semibold, color: .secondaryLabelColor),
            ),
            VPhoneSpacer(),
            countLabel,
            copyButton,
        ]))

        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 3
        textView.textView.defaultParagraphStyle = paragraph
        textView.textView.typingAttributes[.paragraphStyle] = paragraph
        textView.textView.textColor = .secondaryLabelColor
        textView.height(140)

        let background = VPhoneBackgroundView(.textBackgroundColor.withAlphaComponent(0.5))
        background.embed(textView)
        let stack = VPhoneStackView.vertical(spacing: 0, [])
        stack.addFullWidth(header)
        stack.addFullWidth(background)
        embed(stack)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func update(_ newLines: [String]) {
        countLabel.text = VPhoneLocalization.format("%@ entries", String(newLines.count))
        guard newLines != lines else { return }
        let countChanged = newLines.count != lines.count
        lines = newLines
        textView.text = newLines.joined(separator: "\n")
        if countChanged {
            textView.textView.scrollToEndOfDocument(nil)
        }
    }

    private func copyLines() {
        let text = lines.joined(separator: "\n")
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - Edit Sheet

private final class VPhoneKeychainEditSheetController: VPhoneSheetController {
    private let model: VPhoneKeychainBrowserModel
    private let item: VPhoneKeychainItem
    private let editor: VPhoneTextView

    init(model: VPhoneKeychainBrowserModel, item: VPhoneKeychainItem, value: String) {
        self.model = model
        self.item = item
        editor = VPhoneTextView(
            editable: true,
            font: .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
            inset: NSSize(width: 0, height: 0),
        ) { model.editing?.value = $0 }
        editor.text = value
        super.init(title: VPhoneLocalization.string("Edit Value"), width: 412)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        editor.scrollView.borderType = .lineBorder
        let content = VPhoneStackView.vertical(spacing: 12, insets: NSEdgeInsets(all: 16), [])
        content.addFullWidth(VPhoneLabel.wrapping(
            item.displayName,
            .mono(NSFont.systemFontSize, color: .secondaryLabelColor),
            maxLines: 2,
        ))
        content.addFullWidth(editor.height(120))
        content.addFullWidth(VPhoneLabel(VPhoneLocalization.string("The value is stored as its UTF-8 bytes."), .caption))
        install(content: content, actions: [
            VPhoneButton(VPhoneLocalization.string("Cancel")) { [model] in model.editing = nil }.asCancel(),
            VPhoneButton(VPhoneLocalization.string("Save")) { [model] in
                Task { await model.commitEditing() }
            }.asDefault(),
        ])
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(editor.textView)
    }
}
