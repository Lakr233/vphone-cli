import AppKit
import Observation
import VPhoneInterfaceKit

/// The trailing inspector for the selected machine. Values are split into
/// short rows, since the column is narrow, and long ones truncate in the
/// middle.
final class VPhoneLaunchpadMachineInspectorView: NSView {
    fileprivate enum Page: Hashable {
        case general
        case hardware
        case patches
    }

    @Observable
    final class State {
        fileprivate(set) var machine: VPhoneLaunchpadMachine
        /// The page under the state summary. It stays as the selection moves
        /// to another machine.
        fileprivate var page = Page.general

        fileprivate init(_ machine: VPhoneLaunchpadMachine) {
            self.machine = machine
        }
    }

    private let model: VPhoneLaunchpadModel
    private let state: State
    private let onShowProgress: (VPhoneLaunchpadMachinePath) -> Void

    init(
        model: VPhoneLaunchpadModel,
        machine: VPhoneLaunchpadMachine,
        onShowProgress: @escaping (VPhoneLaunchpadMachinePath) -> Void,
    ) {
        self.model = model
        self.onShowProgress = onShowProgress
        state = State(machine)
        super.init(frame: .zero)
        embed(VPhoneFormView([summary, firmware, coreBundle, hardware, network, identity, patches]))
        observe { $0.updatePage() }
        observe { $0.updateSummary() }
        observe { $0.updateUSB() }
        observe { $0.updateMaintenance() }
        observe { $0.updateFirmware() }
        observe { $0.updateCoreBundle() }
        observe { $0.updateHardware() }
        observe { $0.updateNetwork() }
        observe { $0.updateIdentity() }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var machine: VPhoneLaunchpadMachine {
        get { state.machine }
        set {
            if state.machine != newValue {
                state.machine = newValue
            }
        }
    }

    private var library: VPhoneLaunchpadMachineLibrary {
        model.machines
    }

    // MARK: - Pages

    /// Beside the name: it switches the whole inspector, not a row. The
    /// console is in the Logs menu.
    private lazy var pages: VPhoneSegments<Page> = {
        let segments = VPhoneSegments(
            [
                (Page.general, String(localized: "General")),
                (Page.hardware, String(localized: "Hardware")),
                (Page.patches, String(localized: "Patches")),
            ],
            selected: state.page,
        ) { [state] in state.page = $0 }
        segments.controlSize = .small
        segments.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        segments.setAccessibilityLabel(String(localized: "Page"))
        return segments
    }()

    private func updatePage() {
        let page = state.page
        for section in [firmware, coreBundle] {
            section.isHidden = page != .general
        }
        for section in [hardware, network, identity] {
            section.isHidden = page != .hardware
        }
        patches.isHidden = page != .patches
    }

    // MARK: - State

    private lazy var summary = VPhoneFormSection(
        state.machine.name,
        headerAccessory: pages,
        [creationRow, stateRow, maintenanceRow, startedRow, usbRow, usbTrustRow],
    )

    private let creationStatus = VPhoneLaunchpadStatusView()
    private let creationLabel = VPhoneLabel.wrapping()
    private lazy var creationButton = VPhoneButton { [weak self] in
        guard let self, let creation = library.creation(for: machine.path) else { return }
        onShowProgress(creation.machine)
    }

    private lazy var creationRow = VPhoneFormRow(
        content: VPhoneStackView.horizontal([creationStatus, creationLabel, creationButton]),
    )

    private let stateView = VPhoneLaunchpadMachineStateView(namesActivity: true)
    private lazy var stateRow = VPhoneFormRow(String(localized: "State"), stateView)
    private let startedRow = VPhoneFormRow.value(String(localized: "Started"))

    private func updateSummary() {
        let path = state.machine.path
        let creation = library.creation(for: path)
        summary.header = state.machine.name
        creationRow.isHidden = creation == nil
        if let creation {
            creationButton.title = creation.isRunning
                ? String(localized: "Show Progress")
                : String(localized: "View Details")
            if creation.isRunning {
                creationStatus.status = .running
                creationLabel.text = creation.current?.title ?? ""
            } else if creation.isFinished {
                creationStatus.status = .passed
                creationLabel.text = String(localized: "Created")
            } else {
                creationStatus.status = .failed
                creationLabel.text = creation.failure?.message ?? String(localized: "Creation stopped")
            }
        }
        // A running creation's summary already says what is going on.
        stateRow.isHidden = creation?.isRunning == true
        stateView.show(
            library.state(of: path),
            progress: library.progress(of: path),
            isDamaged: library.isDamaged(path),
        )
        let started = library.startedAt[path]
        startedRow.isHidden = started == nil
        startedRow.value = started?.formatted(date: .omitted, time: .shortened) ?? ""
    }

    // MARK: - USB

    /// Whether Finder and Xcode on this Mac see the machine. Hidden until the
    /// guest has started.
    private lazy var usbRow = VPhoneFormRow(
        String(localized: "This Mac"),
        VPhoneStackView.horizontal(spacing: 6, [usbStatus, usbLabel, usbButton]),
        help: String(localized: "Connected over USB, the machine appears in Finder and Xcode like an iPhone on a cable."),
    )

    /// The guest asks once per Mac, in its own window.
    private let usbTrustRow = VPhoneFormRow.text(
        String(localized: "If the guest asks whether to trust this Mac, unlock it and tap Trust."),
    )

    private let usbStatus = VPhoneLaunchpadStatusView()
    private let usbLabel = VPhoneLabel("", .secondary)
    private lazy var usbButton = VPhoneButton { [state, model] in
        let machine = state.machine.path
        Task {
            if model.usb.state(of: machine) == .connected {
                await model.usb.disconnect(machine)
            } else if await model.usb.connect(machine) == .needsClient {
                model.machineSheetRequest = .usbClient(machine)
            }
        }
    }.small()

    private func updateUSB() {
        let state = model.usb.state(of: self.state.machine.path)
        usbTrustRow.isHidden = state != .connected
        if case .unavailable = state {
            usbRow.isHidden = true
            return
        }
        usbRow.isHidden = false
        usbStatus.isHidden = state == .disconnected || state == .unsupported
        usbStatus.status = state == .connected ? .passed : .running
        usbLabel.text = switch state {
        case .unavailable, .disconnected: String(localized: "Not Connected")
        case .unsupported: String(localized: "Needs a Newer Core Bundle")
        case .connecting: String(localized: "Connecting…")
        case .connected: String(localized: "Connected")
        case .disconnecting: String(localized: "Disconnecting…")
        }
        usbLabel.toolTip = state == .unsupported ? VPhoneLaunchpadUSBConnections.unsupportedMessage : nil
        usbButton.isHidden = state != .disconnected && state != .connected
        usbButton.title = state == .connected ? String(localized: "Disconnect") : String(localized: "Connect")
    }

    // MARK: - Maintenance

    /// The machine's latest CFW install or update this session: the step it
    /// is on, or how it ended, and a way back to its progress and output.
    private lazy var maintenanceRow = VPhoneFormRow(
        "",
        VPhoneStackView.horizontal(spacing: 6, [
            maintenanceElapsed,
            VPhoneButton(String(localized: "Show…")) { [state, model] in
                model.machineSheetRequest = .maintenance(state.machine.path)
            }.small(),
        ]),
        icon: maintenanceStatus,
    )

    private let maintenanceStatus = VPhoneLaunchpadStatusView()
    private let maintenanceElapsed = VPhoneSwitcherView()
    /// The run `maintenanceElapsed` counts for.
    private var maintenanceRun: VPhoneLaunchpadMaintenanceRun?

    private func updateMaintenance() {
        let run = library.maintenance[state.machine.path]
        maintenanceRow.isHidden = run == nil
        if run !== maintenanceRun {
            maintenanceRun = run
            maintenanceElapsed.show(run.map { VPhoneLaunchpadMaintenanceElapsedView(run: $0) })
        }
        guard let run else { return }
        maintenanceStatus.status = run.status
        maintenanceRow.title = run.kind.title
        if let line = run.isRunning ? run.progress.stage : run.failure?.message {
            maintenanceRow.subtitle = line
            maintenanceRow.toolTip = line
        } else {
            let count = run.progress.warningCount
            maintenanceRow.subtitle = count > 0
                ? AttributedString(localized: "^[\(count) warning](inflect: true)").plainText
                : nil
            maintenanceRow.toolTip = nil
        }
    }

    // MARK: - Firmware

    private lazy var firmware = VPhoneFormSection(
        String(localized: "Firmware"),
        [systemRow, cloudOSRow, notRestoredRow],
    )

    private let systemRow = VPhoneFormRow.value("")
    private let cloudOSRow = VPhoneFormRow.value(String(localized: "cloudOS"))
    private let notRestoredRow = VPhoneFormRow.text(String(localized: "Not restored"))

    private func updateFirmware() {
        let info = state.machine.restoreInfo
        systemRow.isHidden = info == nil
        cloudOSRow.isHidden = info == nil
        notRestoredRow.isHidden = info != nil
        if let info {
            systemRow.title = state.machine.osName
            systemRow.value = "\(info.ios.version) (\(info.ios.build))"
            cloudOSRow.value = "\(info.cloudOS.version) (\(info.cloudOS.build))"
        }
    }

    // MARK: - Core Bundle

    static var mixedHelp: String {
        String(localized: "The host programs and the guest environment come from different Core Bundles. Update the guest environment to match.")
    }

    /// The three layers a bundle provides, each from the bundle that last
    /// wrote it. A new binding reaches the host programs at the next start
    /// and the guest environment when it is updated, never the boot chain.
    private lazy var coreBundle = VPhoneFormSection(
        String(localized: "Core Bundle"),
        [
            VPhoneFormRow(String(localized: "Host Programs"), hostLayer),
            VPhoneFormRow(String(localized: "Guest Environment"), guestLayer),
            VPhoneFormRow(String(localized: "Boot Chain"), bootLayer),
            updateRow,
        ],
    )

    private let hostLayer = VPhoneLaunchpadWarningValueView(
        help: String(localized: "vphone-cli and vphone-hv come from this bundle at every start."),
    )
    private let guestLayer = VPhoneLaunchpadWarningValueView(
        help: String(localized: "vphoned and the hook libraries in the guest."),
    )
    private let bootLayer = VPhoneLaunchpadWarningValueView(
        help: String(localized: "The Core Bundle that built the boot chain when the machine was created."),
    )
    private lazy var updateRow = VPhoneFormRow(content: VPhoneStackView.horizontal([
        VPhoneSpacer(),
        VPhoneButton(
            String(localized: "Update…"),
            help: String(localized: "Update the guest environment to match the host programs"),
        ) { [state, model] in
            Task { await model.machines.updateGuestEnvironment(state.machine.path) }
        },
    ]))

    private func updateCoreBundle() {
        let machine = state.machine
        let binding = library.bindings[machine.path]
        let version = library.bundleVersion(for: machine.path)
        let isInstalled = version.map(model.bundles.selectableVersions.contains) ?? false
        let isMixed = binding?.hasMixedVersions == true
        let unknown = String(localized: "Unknown")
        hostLayer.show(
            version ?? unknown,
            warning: isInstalled ? nil : version.map { String(localized: "VPhone.bundle \($0) is not installed.") },
        )
        guestLayer.show(binding?.guestEnvironment ?? unknown, warning: isMixed ? Self.mixedHelp : nil)
        bootLayer.show(binding?.bootChain ?? unknown)
        // Only while the guest environment lags the host programs and an
        // update can run now; changing the version is in the actions menu.
        updateRow.isHidden = !(isMixed && isInstalled
            && library.state(of: machine.path) == .stopped
            && machine.restoreInfo != nil && machine.customFirmwareInstalled != false)
    }

    // MARK: - Hardware

    private lazy var hardware = VPhoneFormSection(
        String(localized: "Hardware"),
        [VPhoneFormRow(content: stats)],
    )
    private let stats = VPhoneLaunchpadStatGridView()

    private func updateHardware() {
        let machine = state.machine
        var stats: [VPhoneLaunchpadStatGridView.Stat] = [
            .init(title: String(localized: "CPU"), value: String(localized: "\(machine.cpuCount) cores")),
            .init(title: String(localized: "Memory"), value: Self.memory(machine.memoryMB)),
            .init(title: String(localized: "Disk"), value: Self.disk(machine.diskSizeBytes)),
        ]
        if let usage = library.diskUsage[machine.path] {
            if let exclusive = usage.exclusive {
                stats.append(.init(
                    title: String(localized: "Exclusive"),
                    value: VPhoneLaunchpadDiskUsage.format(exclusive),
                    help: String(localized: "The blocks no other machine or template holds: what deleting it frees, once no local Time Machine snapshot keeps them. The rest is shared with its template or clones."),
                ))
            }
            stats.append(.init(
                title: String(localized: "Allocated"),
                value: VPhoneLaunchpadDiskUsage.format(usage.allocated),
                help: String(localized: "Every block the machine's files hold, shared or not."),
            ))
        }
        if machine.unlocksAtStartup == true {
            stats.append(.init(title: String(localized: "Unlock at Startup"), value: String(localized: "On")))
        }
        if machine.syncsHostLocation == true {
            stats.append(.init(title: String(localized: "Sync Host Location"), value: String(localized: "On")))
        }
        self.stats.stats = stats
    }

    private static func memory(_ megabytes: Int) -> String {
        megabytes % 1024 == 0 ? "\(megabytes / 1024) GB" : "\(megabytes) MB"
    }

    private static func disk(_ bytes: Int64) -> String {
        // Decimal, as iOS and the creation stepper count it.
        "\(bytes / 1_000_000_000) GB"
    }

    // MARK: - Network

    private lazy var network = VPhoneFormSection(String(localized: "Network"), networkRows)
    private lazy var networkRows = [modeRow, addressRow, macAddressRow, localNameRow]
    private let modeRow = VPhoneFormRow.value(String(localized: "Mode"))
    private let addressRow = VPhoneFormRow.value(String(localized: "IPv4 Address"))
    private let macAddressRow = VPhoneFormRow.value(String(localized: "MAC Address"))
    private let localNameRow = VPhoneFormRow.value(String(localized: "mDNS Name"))
    /// What the rows under the fixed ones are for.
    private var portForwards: [VPhoneLaunchpadMachine.Network.PortForward] = []

    private func updateNetwork() {
        let machine = state.machine
        modeRow.value = machine.networkDescription
        addressRow.isHidden = machine.addressDescription == nil
        addressRow.value = machine.addressDescription ?? ""
        macAddressRow.isHidden = machine.network.macAddress.isEmpty
        macAddressRow.value = machine.network.macAddress
        localNameRow.isHidden = machine.network.localHostName == nil
        localNameRow.value = machine.network.localHostName.map { "\($0).local" } ?? ""
        let forwards = machine.network.portForwards ?? []
        if forwards != portForwards {
            portForwards = forwards
            network.rows = networkRows + forwards.map { forward in
                VPhoneFormRow.value(
                    String(localized: "Port Forward"),
                    "\(forward.transport.uppercased()) \(forward.hostAddress ?? "127.0.0.1"):\(forward.hostPort) → \(forward.guestPort)",
                )
            }
        }
    }

    // MARK: - Identity

    private lazy var identity = VPhoneFormSection(
        String(localized: "Identity"),
        [identifierRow, templateRow, locationRow],
    )

    private let identifierRow = VPhoneFormRow.value(String(localized: "UDID"))
    private let templateRow = VPhoneFormRow.value(String(localized: "Template"))
    private let locationRow = VPhoneFormRow.value(String(localized: "Location"))

    private func updateIdentity() {
        let machine = state.machine
        identifierRow.isHidden = machine.udid == nil
        identifierRow.value = machine.udid ?? ""
        identifierRow.help = machine.udid
        let origin = machine.templateOrigin
        templateRow.isHidden = origin == nil
        if let origin {
            showTemplate(origin)
        }
        let location = VPhoneLaunchpadHostSetup.abbreviated(machine.path.url)
        locationRow.value = location
        locationRow.help = location
    }

    /// The template's identifier. A clone of an earlier build of the same
    /// key, or of a deleted template, says so, and shares no key with the
    /// template that has the identifier now.
    private func showTemplate(_ origin: VPhoneLaunchpadTemplateOrigin) {
        switch origin.match {
        case .current:
            templateRow.value = origin.identifier
            templateRow.help = String(localized: "Created from this template. It shares the template's SEP root secret and Data volume keys with every machine created from it.")
        case .earlierBuild:
            templateRow.value = String(localized: "\(origin.identifier) (earlier build, deleted)")
            templateRow.help = String(localized: "Created from an earlier build of this template, since deleted. It shares its SEP root secret and Data volume keys only with the machines created from that build, not with the template that has this identifier now or the machines created from it.")
        case .deleted:
            templateRow.value = String(localized: "\(origin.identifier) (deleted)")
            templateRow.help = String(localized: "Created from this template, which was deleted. It shares the template's SEP root secret and Data volume keys with every machine created from it.")
        }
    }

    // MARK: - Patches

    private lazy var patches = VPhoneLaunchpadMachinePatchesView(model: model, inspector: state)
}

// MARK: - Value with a warning

/// A row's value with a warning mark before it, which also takes over its
/// help.
final class VPhoneLaunchpadWarningValueView: NSView {
    private let icon = VPhoneSymbolView("exclamationmark.triangle.fill", size: 11, color: .systemYellow)
    private let label = VPhoneLabel("", .secondary, truncation: .byTruncatingMiddle, selectable: true)
    private let help: String?

    init(help: String? = nil) {
        self.help = help
        super.init(frame: .zero)
        embed(VPhoneStackView.horizontal(spacing: 4, [icon, label]))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func show(_ value: String, warning: String? = nil) {
        show(value, isWarning: warning != nil, help: warning ?? help)
    }

    func show(_ value: String, isWarning: Bool, help: String?) {
        label.text = value
        icon.isHidden = !isWarning
        toolTip = help
    }
}

// MARK: - Hardware grid

/// Short values two to a row, each a caption over its value, so the section
/// takes half the height of one row per value.
private final class VPhoneLaunchpadStatGridView: NSView {
    struct Stat: Equatable {
        let title: String
        let value: String
        var help: String?
    }

    /// One value; without one, the room it would take.
    private final class Cell: NSView {
        private let title = VPhoneLabel("", .caption)
        private let value = VPhoneLabel("", .digits())

        init() {
            super.init(frame: .zero)
            embed(VPhoneStackView.vertical(spacing: 2, [title, value]))
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            nil
        }

        func show(_ stat: Stat?) {
            title.text = stat?.title ?? ""
            value.text = stat?.value ?? ""
            toolTip = stat?.help
        }
    }

    private let stack = VPhoneStackView.vertical(spacing: 10, [])
    private var cells: [Cell] = []

    init() {
        super.init(frame: .zero)
        embed(stack)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var stats: [Stat] = [] {
        didSet {
            if stats != oldValue {
                update()
            }
        }
    }

    private func update() {
        while cells.count < stats.count {
            let pair = [Cell(), Cell()]
            let row = VPhoneStackView.horizontal(spacing: 16, pair)
            row.distribution = .fillEqually
            stack.addFullWidth(row)
            cells += pair
        }
        for (index, cell) in cells.enumerated() {
            cell.show(stats.indices.contains(index) ? stats[index] : nil)
        }
        for (index, row) in stack.arrangedSubviews.enumerated() {
            row.isHidden = index * 2 >= stats.count
        }
    }
}

// MARK: - Inflected text

extension AttributedString {
    /// The text of a localized string with its counts inflected, which
    /// `String(localized:)` leaves as markup.
    var plainText: String {
        String(characters)
    }
}
