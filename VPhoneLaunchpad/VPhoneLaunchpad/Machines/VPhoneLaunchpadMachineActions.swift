import AppKit
import UniformTypeIdentifiers
import VPhoneInterfaceKit

/// The actions for one or more machines, shared by the toolbar's Actions
/// menu, the table's context menu, each machine's menu in the menu bar and
/// the main menu, where they carry keyboard shortcuts: Machine holds most,
/// Edit holds Rename and Clone (Delete is Edit's own, from the table).
/// Several machines get the batch actions: start and stop, one settings
/// edit, export and delete, which need every machine stopped.
///
/// Sheets and the delete confirmation belong to the machine list, so those
/// items leave a request on the model that the list presents. The menu bar
/// passes `willRequest` to open the window first.
struct VPhoneLaunchpadMachineActions {
    enum Placement {
        /// Every action, without shortcuts: the Actions menu, the context
        /// menu and the menu bar.
        case full
        /// The main menu's Machine menu: all but Rename, Clone and Delete.
        case machineMenu
        /// The main menu's Edit menu: Rename and Clone.
        case editMenu
    }

    static func items(
        model: VPhoneLaunchpadModel,
        machines: [VPhoneLaunchpadMachine],
        placement: Placement = .full,
        willRequest: @escaping () -> Void = {},
    ) -> [NSMenuItem] {
        Self(model: model, machines: machines, placement: placement, willRequest: willRequest).items
    }

    private let model: VPhoneLaunchpadModel
    private let machines: [VPhoneLaunchpadMachine]
    private let placement: Placement
    private let willRequest: () -> Void

    private var library: VPhoneLaunchpadMachineLibrary {
        model.machines
    }

    private var showsRunItems: Bool {
        placement != .editMenu
    }

    private var showsEditItems: Bool {
        placement != .machineMenu
    }

    private var items: [NSMenuItem] {
        var items: [NSMenuItem] = []
        if machines.isEmpty, placement == .machineMenu {
            items.append(.text(String(localized: "No Machine Selected")))
        }
        // Only while one of them is exporting or waiting to.
        let exporting = machines.filter { library.exports[$0.path] != nil }
        if !exporting.isEmpty, showsRunItems {
            items += [
                item(String(localized: "Cancel Export")) { [library] in
                    for machine in exporting {
                        library.cancelExport(machine.path)
                    }
                },
                .separator(),
            ]
        }
        if machines.count > 1 {
            if showsRunItems {
                items += multipleActions
            }
        } else if let machine = machines.first {
            items += singleActions(machine)
        }
        return items
    }

    /// `key` applies only in the main menu: the same items in the context
    /// menu and the menu bar would claim it twice.
    private func item(
        _ title: String,
        key: String = "",
        _ modifiers: NSEvent.ModifierFlags = .command,
        isEnabled: Bool = true,
        isDestructive: Bool = false,
        action: @escaping @MainActor () -> Void,
    ) -> NSMenuItem {
        VPhoneMenuItem(
            title,
            key: placement == .full ? "" : key,
            modifiers: modifiers,
            isEnabled: isEnabled,
            isDestructive: isDestructive,
            action: action,
        )
    }

    // MARK: - Several machines

    private var multipleActions: [NSMenuItem] {
        let library = library
        let machines = machines
        let stopped = machines.filter { library.state(of: $0.path) == .stopped }
        let running = machines.filter { library.state(of: $0.path) == .running }
        let allStopped = stopped.count == machines.count
        // The order of one machine's menu, with what applies to several.
        var items = [
            item(String(localized: "Start"), key: VPhoneShortcut.returnKey, isEnabled: !stopped.isEmpty) {
                library.start(stopped)
            },
            item(
                String(localized: "Start Headless"),
                key: VPhoneShortcut.returnKey,
                [.command, .option],
                isEnabled: !stopped.isEmpty,
            ) { library.start(stopped, headless: true) },
            item(String(localized: "Stop"), key: ".", [.command, .shift], isEnabled: !running.isEmpty) {
                library.stop(running)
            },
            item(String(localized: "Terminate"), isEnabled: !running.isEmpty) {
                Task {
                    await withTaskGroup(of: Void.self) { group in
                        for machine in running {
                            group.addTask { await library.forceStop(machine.path) }
                        }
                    }
                }
            },
            .separator(),
            item(String(localized: "Settings…"), key: "i", isEnabled: allStopped) { request(.settings(machines)) },
            // The same place as for one machine; the other two are for one.
            .submenu(String(localized: "Maintenance"), maintenanceItems()),
            .separator(),
            item(String(localized: "Export…"), key: "e", isEnabled: allStopped) {
                library.chooseExport(machines.map(\.path))
            },
            item(String(localized: "Show in Finder"), key: "r", [.command, .shift]) {
                NSWorkspace.shared.activateFileViewerSelecting(machines.map(\.path.url))
            },
        ]
        if placement == .full {
            items.append(item(String(localized: "Delete…"), isEnabled: allStopped, isDestructive: true) { requestDeletion(machines.map(\.path)) })
        }
        return items
    }

    // MARK: - One machine

    /// What it does now, what is in it, and the machine as a whole. What it is
    /// busy with is not said here: the list and the menu bar show it.
    private func singleActions(_ machine: VPhoneLaunchpadMachine) -> [NSMenuItem] {
        let library = library
        let state = library.state(of: machine.path)
        let isStopped = state == .stopped
        let isBeingCreated = library.creation(for: machine.path)?.isRunning == true
        var items: [NSMenuItem] = []
        if showsRunItems {
            switch state {
            case .running:
                items += [
                    item(String(localized: "Stop"), key: ".", [.command, .shift]) { library.stop([machine]) },
                    // For a guest that hangs or ignores Stop.
                    item(String(localized: "Terminate")) { Task { await library.forceStop(machine.path) } },
                    runningConnectionItem(machine),
                ]
            case .stopped:
                if let version = library.bundleVersion(for: machine.path) {
                    model.bundles.probeLaunchFeatureSupportIfNeeded(version)
                }
                let supportsRamdisk = library.bundleVersion(for: machine.path).flatMap {
                    model.bundles.supportsRamdisk($0)
                }
                let ramdiskItem = item(
                    String(localized: "Start in SSH Ramdisk"),
                    key: VPhoneShortcut.returnKey,
                    [.command, .shift],
                    isEnabled: supportsRamdisk != false,
                ) {
                    Task { await library.startInSSHRamdisk(machine.path) }
                }
                if supportsRamdisk == false {
                    ramdiskItem.toolTip = VPhoneLaunchpadUSBConnections.unsupportedMessage
                }
                items += [
                    item(String(localized: "Start"), key: VPhoneShortcut.returnKey) { library.start([machine]) },
                    item(String(localized: "Start Headless"), key: VPhoneShortcut.returnKey, [.command, .option]) {
                        library.start([machine], headless: true)
                    },
                    ramdiskItem,
                ]
            case .busy:
                break
            }
            if !items.isEmpty {
                items.append(.separator())
            }
            items += [
                item(String(localized: "Settings…"), key: "i", isEnabled: isStopped) { request(.settings([machine])) },
                // It works on the running guest, and says so when it is not.
                item(String(localized: "Guest System…"), isEnabled: !isBeingCreated) {
                    request(.guestSystem(machine.path))
                },
                // Open while the machine runs too, to read the list; taking,
                // reverting and deleting wait for it to stop.
                item(String(localized: "Snapshots…"), key: "s", [.command, .shift], isEnabled: !isBeingCreated) {
                    request(.snapshots(machine.path))
                },
                .submenu(String(localized: "Maintenance"), maintenanceItems(isStopped ? machine : nil)),
                .submenu(String(localized: "Logs"), logItems(machine)),
                .separator(),
            ]
        }
        if showsEditItems {
            items += [
                item(String(localized: "Rename…"), isEnabled: isStopped) { request(.rename(machine.path)) },
                item(String(localized: "Clone…"), key: "d", isEnabled: isStopped) { request(.clone(machine.path)) },
            ]
        }
        if showsRunItems {
            items += [
                item(String(localized: "Export…"), key: "e", isEnabled: isStopped) {
                    library.chooseExport([machine.path])
                },
                item(String(localized: "Show in Finder"), key: "r", [.command, .shift]) {
                    NSWorkspace.shared.activateFileViewerSelecting([machine.path.url])
                },
            ]
        }
        if placement == .full {
            items.append(item(String(localized: "Delete…"), isEnabled: isStopped, isDestructive: true) { requestDeletion([machine.path]) })
        }
        return items
    }

    /// Connects the machine over USB in normal mode, or opens the SSH Terminal
    /// when running in SSH Ramdisk mode (keeping the menu at 13 rows).
    private func runningConnectionItem(_ machine: VPhoneLaunchpadMachine) -> NSMenuItem {
        if let session = library.ramdiskSession(of: machine.path) {
            return item(String(localized: "Open SSH Terminal")) {
                VPhoneLaunchpadSSHTerminalWindowController.shared.open(machine: machine.path, session: session)
            }
        }
        return connectItem(machine)
    }

    /// Connects the machine to this Mac over USB, or disconnects it. Not
    /// available until the guest has started, nor with an older Core Bundle.
    private func connectItem(_ machine: VPhoneLaunchpadMachine) -> NSMenuItem {
        let state = model.usb.state(of: machine.path)
        if state == .connected || state == .disconnecting {
            return item(String(localized: "Disconnect USB"), isEnabled: state == .connected) {
                Task { await model.usb.disconnect(machine.path) }
            }
        }
        let item = item(String(localized: "Connect over USB"), isEnabled: state == .disconnected) {
            Task {
                if await model.usb.connect(machine.path) == .needsClient {
                    request(.usbClient(machine.path))
                }
            }
        }
        item.toolTip = switch state {
        case .unsupported: VPhoneLaunchpadUSBConnections.unsupportedMessage
        case let .unavailable(obstacle): obstacle?.message
        default: nil
        }
        return item
    }

    /// - Parameter machine: the one stopped machine they are for; nil dims
    ///   all but Change Core Bundle.
    private func maintenanceItems(_ machine: VPhoneLaunchpadMachine? = nil) -> [NSMenuItem] {
        func run(_ title: String, isEnabled: Bool, _ action: @escaping (VPhoneLaunchpadMachinePath) async -> Void) -> NSMenuItem {
            item(title, isEnabled: isEnabled) {
                if let machine {
                    Task { await action(machine.path) }
                }
            }
        }
        return [
            changeBundleItem,
            // Only for an unfinished install: that is when the restore tree it
            // reads is still there. A finished one removes it.
            run(
                String(localized: "Install Custom Firmware"),
                isEnabled: machine?.customFirmwareInstalled == false,
            ) { [library] in await library.installCustomFirmware($0) },
            // The finished-install counterpart: redeploys the machine's own
            // bundle's guest resources without the restore tree.
            run(
                String(localized: "Update Guest Environment"),
                isEnabled: machine?.restoreInfo != nil && machine?.customFirmwareInstalled != false,
            ) { [library] in await library.updateGuestEnvironment($0) },
        ]
    }

    private func logItems(_ machine: VPhoneLaunchpadMachine) -> [NSMenuItem] {
        let patchLog = VPhoneLaunchpadMachineLibrary.consoleLog(machine.path, suffix: "-patch")
        let maintenanceLog = VPhoneLaunchpadMachineLibrary.consoleLog(machine.path, suffix: "-maintenance")
        let creation = library.creation(for: machine.path)
        return [
            item(String(localized: "Open Console"), key: "l", [.command, .option]) { request(.console(machine.path)) },
            item(String(localized: "Show Console Log")) {
                NSWorkspace.shared.open(VPhoneLaunchpadMachineLibrary.consoleLog(machine.path))
            },
            item(
                String(localized: "Show Patch Log"),
                isEnabled: FileManager.default.fileExists(atPath: patchLog.path),
            ) { NSWorkspace.shared.open(patchLog) },
            // The inspector offers these two only until something newer ends.
            item(
                String(localized: "Show Maintenance Log"),
                isEnabled: FileManager.default.fileExists(atPath: maintenanceLog.path),
            ) { request(.maintenance(machine.path)) },
            item(String(localized: "Show Creation Steps"), isEnabled: creation != nil) {
                if let creation {
                    request(.creation(creation.machine))
                }
            },
        ]
    }

    /// Rebinding applies at the next start, so running machines may change
    /// too. A machine still being created gets its bundle from the pipeline.
    private var changeBundleItem: NSMenuItem {
        item(
            String(localized: "Change Core Bundle…"),
            isEnabled: !model.bundles.selectableVersions.isEmpty
                && !machines.contains { library.creation(for: $0.path)?.isRunning == true },
        ) { request(.changeBundle(machines)) }
    }

    private func request(_ sheet: VPhoneLaunchpadMachinesController.Sheet) {
        willRequest()
        model.machineSheetRequest = sheet
    }

    private func requestDeletion(_ paths: [VPhoneLaunchpadMachinePath]) {
        willRequest()
        model.deletionRequest = paths
    }
}

// MARK: - Start and stop

extension VPhoneLaunchpadMachineLibrary {
    /// Starts the machines one after another, without waiting.
    func start(_ machines: [VPhoneLaunchpadMachine], headless: Bool = false) {
        Task {
            for machine in machines {
                await start(machine.path, headless: headless)
            }
        }
    }

    /// Stops the machines together, without waiting. With Option held at the
    /// click, every Stop button force stops instead.
    func stop(_ machines: [VPhoneLaunchpadMachine]) {
        let force = NSEvent.modifierFlags.contains(.option)
        Task {
            await withTaskGroup(of: Void.self) { group in
                for machine in machines {
                    group.addTask { force ? await self.forceStop(machine.path) : await self.stop(machine.path) }
                }
            }
        }
    }
}

// MARK: - Export

extension VPhoneLaunchpadMachineLibrary {
    /// Export…: straight to the save panel, `<name>.vpea`; several machines
    /// go into one folder, one archive each. The restore IPSWs are never
    /// included: they belong to the IPSW cache, and a machine runs without
    /// them.
    func chooseExport(_ machines: [VPhoneLaunchpadMachinePath]) {
        if machines.count == 1 {
            let machine = machines[0]
            let panel = NSSavePanel()
            panel.title = String(localized: "Export \(machine.name)")
            panel.allowedContentTypes = [.vphoneExportedArchive]
            panel.nameFieldStringValue = Self.exportFileName(machine)
            // Saving as Mulberry.vpea, not Mulberry: the archive type is
            // what Import… and a double-click recognize.
            panel.isExtensionHidden = false
            panel.present { url in
                Task { await self.export([(machine, url)]) }
            }
            return
        }
        let panel = NSOpenPanel()
        panel.title = String(localized: "Export \(machines.count) Machines")
        panel.prompt = String(localized: "Export")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.present { folder in
            let items = machines.map { ($0, folder.appendingPathComponent(Self.exportFileName($0))) }
            Task { await self.export(items) }
        }
    }

    private static func exportFileName(_ machine: VPhoneLaunchpadMachinePath) -> String {
        "\(machine.name).vpea"
    }
}

// MARK: - Import

extension VPhoneLaunchpadMachineLibrary {
    /// File > Import… and the empty list's Import…: one archive at a time.
    func chooseImport() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import Machine")
        panel.message = String(localized: "Choose an exported machine archive (.vpea).")
        panel.allowedContentTypes = Self.importableTypes
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.present { url in
            Task { await self.importArchive(url) }
        }
    }

    /// True for a file Import… would accept.
    static func isImportable(_ url: URL) -> Bool {
        url.isFileURL && importableTypes.contains { type in
            UTType(filenameExtension: url.pathExtension)?.conforms(to: type) == true
        }
    }

    /// Imports the dropped files Import… would accept, one after another.
    /// False when there are none, so the drop is refused.
    func importDropped(_ urls: [URL]) -> Bool {
        let archives = urls.filter(Self.isImportable)
        guard !archives.isEmpty else {
            return false
        }
        Task {
            for archive in archives {
                await importArchive(archive)
            }
        }
        return true
    }
}
