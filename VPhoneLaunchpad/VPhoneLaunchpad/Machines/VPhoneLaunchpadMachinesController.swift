import AppKit
import Observation
import VPhoneInterfaceKit

/// The main window's content: the machine list, the inspector beside it and
/// the window's toolbar, with the sheets and alerts that belong to machines.
final class VPhoneLaunchpadMachinesController: VPhoneViewController {
    typealias MachinePath = VPhoneLaunchpadMachinePath

    enum Sheet: Identifiable {
        case newMachine
        case creation(MachinePath)
        case settings([VPhoneLaunchpadMachine])
        case changeBundle([VPhoneLaunchpadMachine])
        case rename(MachinePath)
        case clone(MachinePath)
        case snapshots(MachinePath)
        case console(MachinePath)
        case maintenance(MachinePath)
        case guestSystem(MachinePath)
        case usbClient(MachinePath)
        case commands

        var id: String {
            switch self {
            case .newMachine: "new"
            case let .creation(machine): "creation-\(machine.url.path)"
            case let .settings(machines): "settings-\(machines.map(\.path.url.path).joined(separator: "|"))"
            case let .changeBundle(machines): "bundle-\(machines.map(\.path.url.path).joined(separator: "|"))"
            case let .rename(machine): "rename-\(machine.url.path)"
            case let .clone(machine): "clone-\(machine.url.path)"
            case let .snapshots(machine): "snapshots-\(machine.url.path)"
            case let .console(machine): "console-\(machine.url.path)"
            case let .maintenance(machine): "maintenance-\(machine.url.path)"
            case let .guestSystem(machine): "guest-system-\(machine.url.path)"
            case let .usbClient(machine): "usb-client-\(machine.url.path)"
            case .commands: "commands"
            }
        }
    }

    // `private` would keep the macro's extension from naming it.
    @Observable
    fileprivate final class State {
        var sheet: Sheet?
        /// The sheet to open once the current one has closed: New Machine's
        /// creation progress, after New Machine itself is gone.
        @ObservationIgnored var nextSheet: Sheet?
        /// The machines the delete confirmation is for; empty when it is
        /// closed.
        var deletion: [MachinePath] = []
    }

    private let model: VPhoneLaunchpadModel
    private let state = State()

    init(model: VPhoneLaunchpadModel) {
        self.model = model
        super.init()
    }

    private var library: VPhoneLaunchpadMachineLibrary {
        model.machines
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        installContent()
        observe { $0.updateList() }
        observe { $0.updateInspector() }
        observe { $0.updatePanelItems() }
        observe { $0.updateSelectionItems() }
        // So New Machine opens on the catalog rather than loading it.
        task(id: { [model] in model.bundles.defaultVersion }) { [model] in
            await VPhoneLaunchpadNewMachineController.prefetchCatalog(model)
        }
        followRequests()
        presentSheets()
        presentAlerts()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        focusTable()
    }

    // MARK: - Content

    private let list = VPhoneSwitcherView()
    private let inspector = VPhoneSwitcherView()

    private func installContent() {
        // An exported machine dropped on the window is imported, as Import…
        // does; an IPSW is added to the IPSW cache.
        let content = VPhoneLaunchpadDropView { url in
            VPhoneLaunchpadIPSWImport.isIPSW(url) || VPhoneLaunchpadMachineLibrary.isImportable(url)
        } onDrop: { [model] urls in
            let ipsws = urls.filter(VPhoneLaunchpadIPSWImport.isIPSW)
            model.ipswImport.register(ipsws, model: model)
            return model.machines.importDropped(urls) || !ipsws.isEmpty
        }
        // Up through the toolbar, as a split view's divider runs. The table
        // and the inspector go up there too, and scroll under it.
        let divider = VPhoneDivider(vertical: true)
        for part in [list, divider, inspector] {
            part.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(part)
            part.topAnchor.constraint(equalTo: content.topAnchor).isActive = true
            part.bottomAnchor.constraint(equalTo: content.bottomAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            list.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            divider.leadingAnchor.constraint(equalTo: list.trailingAnchor),
            inspector.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            inspector.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            inspector.widthAnchor.constraint(equalToConstant: 360),
        ])
        view.embed(content)
    }

    // MARK: - List

    private lazy var table = VPhoneLaunchpadMachineTableView(model: model) { [weak self] in
        self?.deleteSelection()
    }

    private lazy var noBundle = VPhoneLaunchpadBelowToolbarView(VPhoneEmptyStateView(
        String(localized: "No Core Bundle"),
        symbol: "shippingbox",
        message: String(localized: "Install a VPhone.bundle to create and run machines."),
        actions: [
            VPhoneButton(String(localized: "Set Up…"), look: .prominent) { [model] in
                model.present(model.host.requiredPassed ? .coreBundle : .hostSetup)
            },
        ],
    ))

    private let noMachines = VPhoneEmptyStateView()
    private lazy var noMachinesPage = VPhoneLaunchpadBelowToolbarView(noMachines)

    private func updateList() {
        if !library.machines.isEmpty || !library.imports.isEmpty {
            guard list.current !== table else { return }
            list.show(table)
            focusTable()
        } else if model.bundles.defaultVersion == nil {
            list.show(noBundle)
        } else if !library.hasListed {
            list.show(nil)
        } else {
            let title = String(localized: "No Machines")
            if let error = library.listError {
                noMachines.setFailure(title, symbol: "iphone", output: error)
            } else {
                let folder = VPhoneLaunchpadHostSetup.abbreviated(URL(fileURLWithPath: library.libraryRoot, isDirectory: true))
                noMachines.set(title, symbol: "iphone", message: String(localized: "Machines in \(folder) appear here."))
            }
            list.show(noMachinesPage)
        }
    }

    /// The table appears only once `vm list` returns, after the window has
    /// picked its first responder, so nothing focuses it by itself.
    /// Unfocused, AppKit draws the library's automatic selection in gray, not
    /// in the accent color.
    private func focusTable() {
        if list.current === table {
            table.focus()
        }
    }

    /// Edit > Delete and the Delete key, for the stopped selection.
    private func deleteSelection() {
        let paths = library.selectedMachines.map(\.path)
        if !paths.isEmpty, paths.allSatisfy({ library.state(of: $0) == .stopped }) {
            state.deletion = paths
        }
    }

    // MARK: - Inspector

    private var machineInspector: VPhoneLaunchpadMachineInspectorView?
    private var importInspector: VPhoneLaunchpadImportInspectorView?
    private let noSelection = VPhoneEmptyStateView()
    private lazy var noSelectionPage = VPhoneLaunchpadBelowToolbarView(noSelection)

    private func updateInspector() {
        let count = library.selection.count
        if count == 1, let item = library.selection.first.flatMap(library.importItem) {
            if let importInspector {
                importInspector.item = item
            } else {
                importInspector = VPhoneLaunchpadImportInspectorView(model: model, item: item)
            }
            inspector.show(importInspector)
        } else if let machine = library.selected {
            showMachine(machine)
        } else {
            noSelection.set(
                count > 1 ? String(localized: "\(count) Machines Selected") : String(localized: "No Selection"),
                symbol: "iphone",
            )
            inspector.show(noSelectionPage)
        }
    }

    private func showMachine(_ machine: VPhoneLaunchpadMachine) {
        if let machineInspector {
            machineInspector.machine = machine
        } else {
            machineInspector = VPhoneLaunchpadMachineInspectorView(model: model, machine: machine) { [state] path in
                state.sheet = .creation(path)
            }
        }
        inspector.show(machineInspector)
    }

    // MARK: - Toolbar

    /// The machine list's own tools. New Machine leads, in one group with
    /// Host Setup while a check fails (the app menu opens it otherwise); Core
    /// Bundle and Downloaded Firmware follow in a second group. Start or Stop
    /// and the actions menu for the selection are at the trailing edge.
    private(set) lazy var toolbar = VPhoneToolbar(identifier: "vphone-launchpad-machines", [
        newMachineItem, hostSetupItem,
        .space(),
        coreBundleItem, firmwareItem,
        .flexibleSpace(),
        runItem, actionsItem,
    ])

    private lazy var newMachineItem = VPhoneToolbarItem.button(
        "newMachine",
        String(localized: "New Machine"),
        symbol: "plus",
        help: String(localized: "Create a machine"),
        isNavigational: true,
    ) { [state] in state.sheet = .newMachine }

    private lazy var hostSetupItem = panelItem(.hostSetup, isNavigational: true)
    private lazy var coreBundleItem = panelItem(.coreBundle)
    private lazy var firmwareItem = panelItem(.ipswCache)

    private lazy var runItem = VPhoneToolbarItem.button(
        "run",
        String(localized: "Start"),
        symbol: "play.fill",
    ) { [weak self] in self?.startOrStop() }

    private lazy var actionsItem = VPhoneToolbarItem.menu(
        "actions",
        String(localized: "Actions"),
        symbol: "ellipsis",
        showsIndicator: false,
    ) { [model] in
        VPhoneLaunchpadMachineActions.items(model: model, machines: model.machines.selectedMachines)
    }

    private func panelItem(_ panel: VPhoneLaunchpadModel.Panel, isNavigational: Bool = false) -> VPhoneToolbarItem {
        .button(panel.rawValue, panel.title, symbol: "", isNavigational: isNavigational) { [model] in
            model.present(panel)
        }
    }

    private func updatePanelItems() {
        newMachineItem.isEnabled = model.bundles.defaultVersion != nil
        hostSetupItem.isHidden = !model.hostNeedsAttention
        show(.hostSetup, in: hostSetupItem, symbol: "checklist", needsAttention: true)
        show(.coreBundle, in: coreBundleItem, symbol: "shippingbox", needsAttention: model.bundleNeedsAttention)
        show(.ipswCache, in: firmwareItem, symbol: "briefcase", needsAttention: false)
    }

    private func show(
        _ panel: VPhoneLaunchpadModel.Panel,
        in item: VPhoneToolbarItem,
        symbol: String,
        needsAttention: Bool,
    ) {
        item.setLabel(
            panel.title,
            symbol: needsAttention ? "exclamationmark.triangle.fill" : symbol,
            color: needsAttention ? .systemYellow : nil,
            help: needsAttention ? "\(panel.title) needs attention" : panel.title,
        )
    }

    private var selectedByState: (stopped: [VPhoneLaunchpadMachine], running: [VPhoneLaunchpadMachine]) {
        let selected = library.selectedMachines
        return (
            selected.filter { library.state(of: $0.path) == .stopped },
            selected.filter { library.state(of: $0.path) == .running },
        )
    }

    /// Start or Stop for the selection beside the actions menu.
    private func updateSelectionItems() {
        let (stopped, running) = selectedByState
        if stopped.isEmpty, !running.isEmpty {
            let names = running.map(\.name).joined(separator: ", ")
            runItem.setLabel(
                String(localized: "Stop"),
                symbol: "stop.fill",
                help: String(localized: "Stop \(names). Hold Option to force stop."),
            )
            runItem.isEnabled = true
        } else {
            runItem.setLabel(
                String(localized: "Start"),
                symbol: "play.fill",
                help: String(localized: "Start the selected machine"),
            )
            runItem.isEnabled = !stopped.isEmpty
        }
        actionsItem.isEnabled = !library.selectedMachines.isEmpty
    }

    private func startOrStop() {
        let (stopped, running) = selectedByState
        if stopped.isEmpty {
            library.stop(running)
        } else {
            library.start(stopped)
        }
    }

    // MARK: - Requests

    /// Sheets and deletions asked for by the shared actions menu, here or
    /// from the menu bar.
    private func followRequests() {
        task(id: { [model] in model.machineSheetRequest?.id }) { [model, state] in
            if let request = model.machineSheetRequest {
                model.machineSheetRequest = nil
                state.sheet = request
            }
        }
        task(id: { [model] in model.deletionRequest }) { [model, state] in
            if !model.deletionRequest.isEmpty {
                state.deletion = model.deletionRequest
                model.deletionRequest = []
            }
        }
        #if DEBUG
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(showPreviewSheet),
                name: VPhoneLaunchpadPreview.sheetNotification,
                object: nil,
            )
        #endif
    }

    #if DEBUG
        @objc private func showPreviewSheet(_ note: Notification) {
            state.sheet = note.object as? Sheet
        }
    #endif

    // MARK: - Sheets

    private func presentSheets() {
        let state = state
        present(VPhoneLaunchpadPresentation(item: { state.sheet }, id: { $0.id }) { [weak self] sheet, window, done in
            if let controller = self?.controller(for: sheet) {
                window.present(controller, onDismiss: done)
            } else {
                state.sheet = nil
            }
        } onDismiss: { sheet in
            if state.sheet?.id == sheet.id {
                state.sheet = nil
            }
            if let next = state.nextSheet {
                state.nextSheet = nil
                state.sheet = next
            }
        })
    }

    private func controller(for sheet: Sheet) -> VPhoneSheetController? {
        switch sheet {
        case .newMachine:
            VPhoneLaunchpadNewMachineController(model: model) { [state] path in
                state.nextSheet = .creation(path)
                state.sheet = nil
            }
        case let .creation(path):
            library.creation(for: path).map { VPhoneLaunchpadCreationController(model: model, creation: $0) }
        case let .settings(machines):
            VPhoneLaunchpadMachineSettingsController(model: model, machines: machines)
        case let .changeBundle(machines):
            VPhoneLaunchpadChangeBundleController(model: model, machines: machines)
        case let .rename(path):
            VPhoneLaunchpadNameSheetController(
                title: String(localized: "Rename \(path.name)"),
                action: String(localized: "Rename"),
                initial: path.name,
                machine: path,
            ) { [library] newName in
                Task { await library.rename(path, to: newName) }
            }
        case let .clone(path):
            VPhoneLaunchpadCloneSheetController(model: model, machine: path) { [library] newName, newIdentity in
                Task { await library.clone(path, as: newName, newIdentity: newIdentity) }
            }
        case let .snapshots(path):
            VPhoneLaunchpadSnapshotsController(model: model, machine: path)
        case let .console(path):
            VPhoneLaunchpadConsoleController(
                title: String(localized: "\(path.name) Console"),
                url: VPhoneLaunchpadMachineLibrary.consoleLog(path),
            )
        case let .maintenance(path):
            VPhoneLaunchpadMaintenanceController(model: model, machine: path)
        case let .guestSystem(path):
            VPhoneLaunchpadGuestSystemController(model: model, machine: path)
        case let .usbClient(path):
            VPhoneLaunchpadUSBClientController(model: model, machine: path)
        case .commands:
            VPhoneLaunchpadCommandHistoryController(model: model)
        }
    }

    // MARK: - Alerts

    private func presentAlerts() {
        let (model, library, state) = (model, library, state)
        present(VPhoneLaunchpadPresentation(
            item: { state.deletion.isEmpty ? nil : state.deletion },
            id: { $0 },
        ) { machines, window, done in
            window.confirm(
                machines.count == 1
                    ? String(localized: "Delete \(machines[0].name)?")
                    : String(localized: "Delete \(machines.count) Machines?"),
                machines.count == 1
                    ? String(localized: "The machine's disk, firmware and settings are removed. This cannot be undone.")
                    : String(localized: "Their disks, firmware and settings are removed. This cannot be undone."),
                action: String(localized: "Delete"),
                isDestructive: true,
                cancel: String(localized: "Cancel"),
                onCancel: done,
            ) {
                done()
                Task {
                    for machine in machines {
                        await library.delete(machine)
                    }
                }
            }
        } onDismiss: { machines in
            if state.deletion == machines {
                state.deletion = []
            }
        })
        alertErrors {
            library.actionError
        } clear: {
            library.actionError = nil
        }
        // `vm delete` of the last machine cloned from a template keeps the
        // template and says so; so does this.
        present(VPhoneLaunchpadPresentation(
            item: { library.actionError == nil ? library.templateNotice : nil },
            id: { $0 },
        ) { notice, window, done in
            window.confirm(
                String(localized: "Template No Longer Used"),
                String(localized: "No machine uses template \(notice.id) any more. It stays, taking about \(notice.size), so the next machine with its options is created in seconds. Delete it in Templates once it is no longer needed."),
                action: String(localized: "Show Templates"),
                cancel: String(localized: "OK"),
                onCancel: done,
            ) {
                done()
                model.present(.templates)
            }
        } onDismiss: { notice in
            if library.templateNotice == notice {
                library.templateNotice = nil
            }
        })
    }
}

// MARK: - Page under the toolbar

/// Keeps a page out of the toolbar, which lies over the window's content.
private final class VPhoneLaunchpadBelowToolbarView: NSView {
    init(_ page: NSView) {
        super.init(frame: .zero)
        page.translatesAutoresizingMaskIntoConstraints = false
        addSubview(page)
        let area = safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            page.topAnchor.constraint(equalTo: area.topAnchor),
            page.leadingAnchor.constraint(equalTo: area.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: area.trailingAnchor),
            page.bottomAnchor.constraint(equalTo: area.bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}

// MARK: - Drop

/// Takes files dropped anywhere on it.
private final class VPhoneLaunchpadDropView: NSView {
    private let accepts: (URL) -> Bool
    private let onDrop: ([URL]) -> Bool

    /// - Parameters:
    ///   - accepts: whether a file is one to take; a drag with none is
    ///     refused as it enters.
    ///   - onDrop: takes the files; false refuses them.
    init(accepts: @escaping (URL) -> Bool, onDrop: @escaping ([URL]) -> Bool) {
        self.accepts = accepts
        self.onDrop = onDrop
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Self.files(sender).contains(where: accepts) ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onDrop(Self.files(sender))
    }

    private static func files(_ sender: any NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true],
        ) as? [URL] ?? []
    }
}
