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
        embed(VPhoneFormView([summary, pagesView]))
        observe { $0.pagesView.selected = $0.state.page }
        observe { $0.updateState() }
        observe { $0.summary.message = $0.message }
        observe { $0.updateUSB() }
        observe { $0.updatePhysRW() }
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

    private lazy var pagesView = VPhoneFormPagesView<Page>([
        (.general, [firmware, coreBundle, identity, advanced]),
        (.hardware, [hardware, network]),
        (.patches, [VPhoneLaunchpadMachinePatchesView(model: model, inspector: state)]),
    ], selected: state.page)

    // MARK: - State

    /// A line is kept for what the machine has to say: how an operation
    /// ended, or what keeps it from starting.
    private lazy var summary = VPhoneFormSection(
        state.machine.name,
        footerLines: 1,
        headerAccessory: pages,
        [stateRow.row, usbRow],
    )

    private let stateRow = VPhoneLaunchpadMachineStateRow()

    private func updateState() {
        let path = state.machine.path
        summary.header = state.machine.name
        let run = library.maintenance[path].flatMap { $0.isRunning ? $0 : nil }
        let creation = library.creation(for: path).flatMap { $0.isRunning ? $0 : nil }
        let onShow: (@MainActor () -> Void)? = if run != nil {
            { [weak self] in self?.showMaintenance() }
        } else if creation != nil {
            { [weak self] in self?.showCreation() }
        } else {
            nil
        }
        stateRow.show(
            library.state(of: path),
            progress: library.progress(of: path),
            isDamaged: library.isDamaged(path),
            startedAt: library.startedAt[path],
            operationStartedAt: run?.startedAt,
            onShow: onShow,
        )
    }

    private func showCreation() {
        if let creation = library.creation(for: machine.path) {
            onShowProgress(creation.machine)
        }
    }

    private func showMaintenance() {
        model.machineSheetRequest = .maintenance(machine.path)
    }

    /// What there is to say about the machine. The menu's logs keep the way to
    /// the output of what it no longer names.
    private var message: VPhoneFormMessage? {
        let path = state.machine.path
        let latest = library.maintenance[path]
        let run = latest?.latestResult
        let creation = library.creation(for: path)
        let isWorking = latest?.isRunning == true || creation?.isRunning == true
        let notice = VPhoneLaunchpadMachineNotice.current(
            isDamaged: library.state(of: path) == .stopped && library.isDamaged(path),
            isConnected: model.usb.state(of: path) == .connected,
            creation: isWorking ? nil : creation?.end,
            maintenance: isWorking ? nil : run?.end,
        )
        switch notice {
        case nil:
            return nil
        case .damaged:
            return VPhoneFormMessage(VPhoneLaunchpadMachineStateView.damagedHelp, color: .errorText)
        case .trust:
            return VPhoneFormMessage(String(localized: "If the guest asks, unlock it and tap Trust."))
        case let .creation(result):
            let text = result == .succeeded ? nil : creation?.failure?.reason
            return VPhoneFormMessage(
                text ?? String(localized: "The machine was created."),
                color: Self.color(of: result),
                action: (String(localized: "Show…"), { [onShowProgress] in
                    if let creation {
                        onShowProgress(creation.machine)
                    }
                }),
            )
        case let .maintenance(result):
            guard let run else { return nil }
            var message = VPhoneFormMessage(
                result == .failed ? run.failure?.reason ?? run.kind.failure : run.outcome,
                color: Self.color(of: result),
            )
            message.isWarning = result == .warned
            // The log is that of the latest run, also of a cancelled one.
            if run === latest {
                message.action = (title: String(localized: "Show…"), perform: { [model] in
                    model.machineSheetRequest = .maintenance(path)
                })
            }
            return message
        }
    }

    private static func color(of result: VPhoneLaunchpadOperationEnd.Result) -> NSColor {
        switch result {
        case .failed: .errorText
        case .warned: .warningText
        case .succeeded, .cancelled: .secondaryLabelColor
        }
    }

    // MARK: - USB

    /// Whether Finder and Xcode on this Mac see the machine: only a guest that
    /// has started can be connected.
    private lazy var usbRow = VPhoneFormRow(
        String(localized: "USB Connection"),
        VPhoneStackView.horizontal(spacing: 6, [usbStatus, usbLabel, usbButton]),
        help: String(localized: "Connected over USB, the machine appears in Finder and Xcode like an iPhone on a cable."),
    )

    private let usbStatus = VPhoneLaunchpadStatusView()
    private let usbLabel = VPhoneLabel("", .secondary)
    private lazy var usbButton = VPhoneButton { [state, model] in
        let machine = state.machine.path
        if model.machines.state(of: machine) == .running,
           let session = model.machines.ramdiskSession(of: machine)
        {
            VPhoneLaunchpadSSHTerminalWindowController.shared.open(machine: machine, session: session)
            return
        }
        Task {
            if model.usb.state(of: machine) == .connected {
                await model.usb.disconnect(machine)
            } else if await model.usb.connect(machine) == .needsClient {
                model.machineSheetRequest = .usbClient(machine)
            }
        }
    }.small()

    private func updateUSB() {
        let path = self.state.machine.path
        if library.state(of: path) == .running, let session = library.ramdiskSession(of: path) {
            usbRow.title = String(localized: "SSH Ramdisk")
            usbRow.isEnabled = true
            usbLabel.toolTip = session.sshCommandLine
            usbStatus.isHidden = false
            usbStatus.status = .passed
            usbLabel.text = ":\(session.sshPort)"
            usbButton.isHidden = false
            usbButton.title = String(localized: "Open Terminal")
            return
        }
        usbRow.title = String(localized: "USB Connection")
        let state = model.usb.state(of: path)
        // A machine that is not running keeps the row, dimmed.
        if case let .unavailable(obstacle) = state {
            usbRow.isEnabled = false
            usbLabel.toolTip = obstacle?.message
        } else {
            usbRow.isEnabled = true
            usbLabel.toolTip = state == .unsupported ? VPhoneLaunchpadUSBConnections.unsupportedMessage : nil
        }
        usbStatus.isHidden = !(state == .connected || state == .connecting || state == .disconnecting)
        usbStatus.status = state == .connected ? .passed : .running
        usbLabel.text = switch state {
        case .unavailable, .disconnected: String(localized: "Not Connected")
        case .unsupported: String(localized: "Needs a Newer Core Bundle")
        case .connecting: String(localized: "Connecting…")
        case .connected: String(localized: "Connected")
        case .disconnecting: String(localized: "Disconnecting…")
        }
        usbButton.isHidden = state == .unsupported || state == .connecting || state == .disconnecting
        usbButton.title = state == .connected ? String(localized: "Disconnect") : String(localized: "Connect")
    }

    // MARK: - Advanced

    private lazy var advanced = VPhoneFormSection(
        String(localized: "Advanced"),
        [physRWRow],
    )

    private static var physRWHelp: String {
        String(localized: "Enable before starting to let guest tools (vmapplephyrw) read and write physical memory through HVC #0 for this boot only. Not saved to config.plist.")
    }

    private static var physRWUnknownHelp: String {
        String(localized: "Unable to determine whether Physical Memory Access is enabled for this running machine.")
    }

    private lazy var physRWSwitch = VPhoneSwitch { [state, model] isOn in
        model.machines.setPhysRWEnabled(isOn, for: state.machine.path)
    }

    private lazy var physRWRow = VPhoneFormRow.toggle(
        String(localized: "Physical Memory Access"),
        physRWSwitch,
        help: Self.physRWHelp,
    )

    private func updatePhysRW() {
        let path = state.machine.path
        let version = library.bundleVersion(for: path)
        let isInstalled = version.map(model.bundles.selectableVersions.contains) ?? false
        let supported: Bool? = if let version, isInstalled {
            model.bundles.supportsLaunchFeature(version)
        } else {
            false
        }
        if let version, isInstalled, supported == nil {
            model.bundles.probeLaunchFeatureSupportIfNeeded(version)
        }
        let runState = library.state(of: path)
        if runState == .running {
            let active = library.runningPhysRWState(path)
            physRWSwitch.isOn = active == true
            physRWRow.isEnabled = false
            physRWRow.toolTip = if active == nil {
                Self.physRWUnknownHelp
            } else if supported == false, isInstalled {
                String(localized: "Needs a Newer Core Bundle")
            } else {
                Self.physRWHelp
            }
        } else {
            let isSupported = supported == true
            physRWSwitch.isOn = isSupported && library.isPhysRWEnabled(path)
            physRWRow.isEnabled = runState == .stopped && isSupported
            physRWRow.toolTip = supported == false && isInstalled
                ? String(localized: "Needs a Newer Core Bundle")
                : Self.physRWHelp
        }
    }

    // MARK: - Firmware

    private lazy var firmware = VPhoneFormSection(
        String(localized: "Firmware"),
        [systemRow, cloudOSRow],
    )

    private let systemRow = VPhoneFormRow.value("")
    private let cloudOSRow = VPhoneFormRow.value(String(localized: "cloudOS"))

    private func updateFirmware() {
        let info = state.machine.restoreInfo
        systemRow.title = info == nil ? String(localized: "System") : state.machine.osName
        systemRow.show(info.map { "\($0.ios.version) (\($0.ios.build))" }, else: String(localized: "Not restored"))
        cloudOSRow.show(info.map { "\($0.cloudOS.version) (\($0.cloudOS.build))" }, else: String(localized: "None"))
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
            VPhoneFormRow(
                String(localized: "Guest Environment"),
                VPhoneStackView.horizontal([guestLayer, updateButton]),
            ),
            VPhoneFormRow(String(localized: "Boot Chain"), bootLayer),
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
    private lazy var updateButton = VPhoneButton(
        String(localized: "Update…"),
        help: String(localized: "Update the guest environment to match the host programs"),
    ) { [state, model] in
        Task { await model.machines.updateGuestEnvironment(state.machine.path) }
    }.small()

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
        updateButton.isHidden = !(isMixed && isInstalled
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
        let usage = library.diskUsage[machine.path]
        func onOff(_ isOn: Bool?) -> String {
            isOn == true ? String(localized: "On") : String(localized: "Off")
        }
        stats.stats = [
            .init(title: String(localized: "CPU"), value: String(localized: "\(machine.cpuCount) cores")),
            .init(title: String(localized: "Memory"), value: Self.memory(machine.memoryMB)),
            .init(title: String(localized: "Disk"), value: Self.disk(machine.diskSizeBytes)),
            // The part only this machine holds is a column of the list.
            .init(
                title: String(localized: "Allocated"),
                value: usage.map { VPhoneLaunchpadDiskUsage.format($0.allocated) } ?? "—",
                help: [
                    String(localized: "Every block the machine's files hold, shared or not."),
                    usage?.exclusive.map {
                        String(localized: "Deleting the machine frees \(VPhoneLaunchpadDiskUsage.format($0)), once no local Time Machine snapshot keeps it; its template or clones hold the rest.")
                    },
                ].compactMap(\.self).joined(separator: "\n"),
            ),
            .init(title: String(localized: "Unlock at Startup"), value: onOff(machine.unlocksAtStartup)),
            .init(title: String(localized: "Sync Host Location"), value: onOff(machine.syncsHostLocation)),
        ]
    }

    private static func memory(_ megabytes: Int) -> String {
        megabytes % 1024 == 0 ? "\(megabytes / 1024) GB" : "\(megabytes) MB"
    }

    private static func disk(_ bytes: Int64) -> String {
        // Decimal, as iOS and the creation stepper count it.
        "\(bytes / 1_000_000_000) GB"
    }

    // MARK: - Network

    private lazy var network = VPhoneFormSection(
        String(localized: "Network"),
        [modeRow, addressRow, macAddressRow, localNameRow, forwardsRow],
    )
    private let modeRow = VPhoneFormRow.value(String(localized: "Mode"))
    private let addressRow = VPhoneFormRow.value(String(localized: "IPv4 Address"))
    private let macAddressRow = VPhoneFormRow.value(String(localized: "MAC Address"))
    private let localNameRow = VPhoneFormRow.value(String(localized: "mDNS Name"))
    private lazy var forwardsRow = VPhoneFormRow(
        String(localized: "Port Forwards"),
        VPhoneStackView.horizontal(spacing: 6, [forwardsLabel, forwardsButton]),
    )
    private let forwardsLabel = VPhoneLabel("", .secondary, truncation: .byTruncatingMiddle, selectable: true)
    /// All of them, when there is more than the one the row has room for.
    private lazy var forwardsButton = VPhonePopoverButton(
        "info.circle",
        help: String(localized: "Port Forwards"),
    ) { [weak self] in
        let content = NSView()
        content.embed(
            VPhoneStackView.vertical((self?.forwards ?? []).map { VPhoneLabel($0, .digits(), selectable: true) }),
            insets: NSEdgeInsets(all: 12),
        )
        return content
    }

    private var forwards: [String] {
        (state.machine.network.portForwards ?? []).map { forward in
            "\(forward.transport.uppercased()) \(forward.hostAddress ?? "127.0.0.1"):\(forward.hostPort) → \(forward.guestPort)"
        }
    }

    private func updateNetwork() {
        let machine = state.machine
        let hasDevice = machine.network.mode != "none"
        modeRow.value = machine.networkDescription
        addressRow.show(
            machine.addressDescription,
            else: hasDevice ? String(localized: "Using DHCP") : String(localized: "None"),
        )
        macAddressRow.show(
            machine.network.macAddress.isEmpty ? nil : machine.network.macAddress,
            else: hasDevice ? String(localized: "Generated at next start") : String(localized: "None"),
        )
        localNameRow.show(machine.network.localHostName.map { "\($0).local" }, else: String(localized: "Off"))
        let forwards = forwards
        forwardsRow.isEnabled = !forwards.isEmpty
        forwardsLabel.text = switch forwards.count {
        case 0: String(localized: "None")
        case 1: forwards[0]
        default: forwards.count.formatted()
        }
        forwardsButton.isHidden = forwards.count < 2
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
        identifierRow.show(machine.udid, else: String(localized: "None"))
        identifierRow.help = machine.udid
        if let origin = machine.templateOrigin {
            showTemplate(origin)
        } else {
            // A bundle may name the template and not say which build it was.
            templateRow.show(machine.template, else: String(localized: "None"))
            templateRow.help = nil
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
            templateRow.show(origin.identifier)
            templateRow.help = String(localized: "Created from this template. It shares the template's SEP root secret and Data volume keys with every machine created from it.")
        case .earlierBuild:
            templateRow.show(String(localized: "\(origin.identifier) (earlier build, deleted)"))
            templateRow.help = String(localized: "Created from an earlier build of this template, since deleted. It shares its SEP root secret and Data volume keys only with the machines created from that build, not with the template that has this identifier now or the machines created from it.")
        case .deleted:
            templateRow.show(String(localized: "\(origin.identifier) (deleted)"))
            templateRow.help = String(localized: "Created from this template, which was deleted. It shares the template's SEP root secret and Data volume keys with every machine created from it.")
        }
    }
}

// MARK: - Value

extension VPhoneFormValueRow {
    /// A value, or, dimmed, what a machine without one has.
    func show(_ value: String?, else placeholder: String = "") {
        self.value = value ?? placeholder
        isEnabled = value != nil
    }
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

    /// A version, which may be too long for its row, so the help begins with it.
    func show(_ value: String, warning: String? = nil) {
        show(value, isWarning: warning != nil, help: [value, warning ?? help].compactMap(\.self).joined(separator: "\n"))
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
