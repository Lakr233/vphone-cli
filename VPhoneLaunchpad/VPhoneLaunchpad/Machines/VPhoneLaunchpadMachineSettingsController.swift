import AppKit
import Observation
import VPhoneInterfaceKit

// MARK: - Settings

/// Hardware, network, startup and location for one machine, or for several at once. The
/// fields start from the first machine; only the ones edited are written, to
/// every machine, so values the machines do not share are left alone. A fixed
/// address, a MAC and forwarded ports belong to one machine, so they are only
/// offered when one is selected, on pages of their own.
final class VPhoneLaunchpadMachineSettingsController: VPhoneSheetController {
    enum Page: Hashable {
        case general, network, forwards
    }

    private let model: VPhoneLaunchpadModel
    private let draft: VPhoneLaunchpadMachineSettingsDraft

    init(model: VPhoneLaunchpadModel, machines: [VPhoneLaunchpadMachine]) {
        self.model = model
        draft = VPhoneLaunchpadMachineSettingsDraft(machines: machines)
        super.init(
            title: machines.count == 1
                ? String(localized: "\(machines[0].name) Settings")
                : String(localized: "Settings for \(machines.count) Machines"),
            width: VPhoneLaunchpadSheetSize.width,
            keepsHeight: true,
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        #if DEBUG
            if VPhoneLaunchpadPreview.isActive {
                draft.page = VPhoneLaunchpadPreview.machineSettingsPage
            }
        #endif
        install(content: content, actions: [
            VPhoneButton(String(localized: "Cancel")) { [weak self] in self?.dismissSheet() }.asCancel(),
            saveButton,
        ])
        observe { $0.updateGeneral() }
        observe { $0.updateNetwork() }
        if draft.isSingle {
            observe { controller in
                controller.segments.selected = controller.draft.page
                controller.pages.selected = controller.draft.page
            }
            observe { $0.updateAddress() }
            observe { $0.updateForwards() }
            observe { $0.updateNewForward() }
        }
        observe { $0.saveButton.isEnabled = $0.draft.canSave }
    }

    private var content: NSView {
        let limit = VPhoneLaunchpadSheetSize.maximum - VPhoneLaunchpadSheetSize.chrome
        // Several machines share only hardware, the network mode and the
        // guest's options, which fit on one page.
        guard draft.isSingle else {
            return VPhoneFormView([hardwareSection, networkSection, guestSection]).fittingContent(limit: limit)
        }
        return VPhoneLaunchpadSheetPagesView(
            segments,
            over: VPhoneFormView([pages]).fittingContent(limit: limit - VPhoneLaunchpadSheetSize.pages),
        )
    }

    private lazy var saveButton = VPhoneButton(String(localized: "Save")) { [weak self] in self?.save() }.asDefault()

    // MARK: - Pages

    private lazy var segments = VPhoneSegments<Page>([
        (.general, String(localized: "General")),
        (.network, String(localized: "Network")),
        (.forwards, String(localized: "Port Forwarding")),
    ]) { [draft] in draft.page = $0 }

    private lazy var pages = VPhoneFormPagesView<Page>([
        (.general, [hardwareSection, guestSection]),
        (.network, [networkSection, addressSection]),
        (.forwards, [forwardsSection, newForwardSection]),
    ], selected: draft.page)

    /// A row with a control VoiceOver calls by the row's title.
    private func row(_ title: String, _ control: NSView) -> VPhoneFormRow {
        control.setAccessibilityLabel(title)
        return VPhoneFormRow(title, control)
    }

    // MARK: - General

    private lazy var cpuStepper = VPhoneStepper(
        1 ... ProcessInfo.processInfo.activeProcessorCount,
        value: draft.cpu,
    ) { [draft] in draft.set(\.cpu, to: $0, .cpu) }

    private lazy var memoryStepper = VPhoneStepper(
        2048 ... 65536,
        step: 1024,
        value: draft.memoryMB,
    ) { [draft] in draft.set(\.memoryMB, to: $0, .memory) }

    private lazy var cpuRow = VPhoneFormRow.stepper("", cpuStepper)
    private lazy var memoryRow = VPhoneFormRow.stepper("", memoryStepper)
    private lazy var hardwareSection = VPhoneFormSection(
        String(localized: "Hardware"),
        footer: draft.isSingle ? nil : String(localized: "Only the settings you change are applied to each machine."),
        [cpuRow, memoryRow],
    )

    private lazy var guestSection = VPhoneFormSection(
        String(localized: "Guest"),
        footer: String(localized: "To use the location, apps in the guest also need Location Services turned on there."),
        [
            VPhoneFormRow.toggle(
                String(localized: "Unlock at startup"),
                VPhoneSwitch(isOn: draft.unlocksAtStartup) { [draft] in draft.set(\.unlocksAtStartup, to: $0, .unlock) },
                help: String(localized: "Each time the guest starts, its screen is turned on and the Lock Screen dismissed."),
            ),
            VPhoneFormRow.toggle(
                String(localized: "Sync this Mac's location"),
                VPhoneSwitch(isOn: draft.syncsHostLocation) { [draft] in draft.set(\.syncsHostLocation, to: $0, .location) },
                help: String(localized: "While the machine runs, the guest gets this Mac's location as a simulated location. macOS asks for permission the first time. Apps in the guest also need Location Services turned on in the guest's Settings."),
            ),
        ],
    )

    private func updateGeneral() {
        cpuRow.title = String(localized: "CPU: \(draft.cpu) cores")
        cpuStepper.setAccessibilityLabel(cpuRow.title)
        memoryRow.title = String(localized: "Memory: \(draft.memoryMB) MB")
        memoryStepper.setAccessibilityLabel(memoryRow.title)
    }

    // MARK: - Network

    private lazy var reachesPeersRow = VPhoneFormRow.toggle(
        String(localized: "Reach other machines"),
        VPhoneSwitch(isOn: draft.reachesPeers) { [draft] in draft.set(\.reachesPeers, to: $0, .natPeers) },
    )

    private lazy var networkSection = VPhoneFormSection(
        draft.isSingle ? nil : String(localized: "Network"),
        footerLines: 2,
        [
            row(
                String(localized: "Mode"),
                VPhonePopUp(
                    [
                        ("nat", String(localized: "NAT")),
                        ("tunnel", String(localized: "Tunnel")),
                        ("bridged", String(localized: "Bridged")),
                        ("none", String(localized: "None")),
                    ],
                    selected: draft.network,
                ) { [draft] in draft.set(\.network, to: $0, .network) },
            ),
            reachesPeersRow,
        ],
    )

    private func updateNetwork() {
        reachesPeersRow.isEnabled = draft.network != "none"
        networkSection.footer = VPhoneLaunchpadNewMachineAdvancedView.networkDescription(draft.network)
        networkSection.message = draft.dropsForwards ? droppedForwards : nil
    }

    private var droppedForwards: VPhoneFormMessage {
        .warning(
            String(localized: "This mode cannot forward ports, so saving removes the port forwards."),
        )
    }

    // MARK: - Address

    private lazy var addressField = VPhoneTextField(
        draft.address,
        placeholder: "192.168.127.3/24",
        look: .formRow,
    ) { [draft] in draft.set(\.address, to: $0, .address) }

    private lazy var gatewayField = VPhoneTextField(
        draft.gateway,
        placeholder: String(localized: "Automatic"),
        look: .formRow,
    ) { [draft] in draft.set(\.gateway, to: $0, .address) }

    private lazy var dnsField = VPhoneTextField(
        draft.dns,
        placeholder: String(localized: "Automatic"),
        look: .formRow,
    ) { [draft] in draft.set(\.dns, to: $0, .address) }

    private lazy var macField = VPhoneTextField(
        draft.macAddress,
        placeholder: String(localized: "Generated at next start"),
        look: .formRow,
    ) { [draft] in draft.set(\.macAddress, to: $0, .mac) }

    private lazy var configurationRow = row(
        String(localized: "Configure IPv4"),
        VPhonePopUp(
            [
                (false, String(localized: "Using DHCP")),
                (true, String(localized: "Manually")),
            ],
            selected: draft.manualAddress,
        ) { [draft] in draft.set(\.manualAddress, to: $0, .address) },
    )

    private lazy var manualRows = [
        fieldRow(String(localized: "Address"), addressField),
        fieldRow(String(localized: "Gateway"), gatewayField),
        fieldRow(String(localized: "DNS Servers"), dnsField),
    ]

    private lazy var macRow = fieldRow(
        String(localized: "MAC Address"),
        macField,
        VPhoneButton(String(localized: "Generate")) { [draft] in
            draft.set(\.macAddress, to: VPhoneLaunchpadMachineSettingsDraft.randomMACAddress(), .mac)
        },
    )

    private lazy var macNameRow = VPhoneFormRow.toggle(
        String(localized: "Resolve this Mac's name in the guest"),
        VPhoneSwitch(isOn: draft.resolvesMacName) { [draft] in draft.set(\.resolvesMacName, to: $0, .macName) },
    )

    /// The guest also announces over its USB link to the Mac, so this works
    /// without a network device too.
    private lazy var localHostNameRow = VPhoneFormRow.toggle(
        String(localized: "Reachable as \(draft.localHostName).local"),
        VPhoneSwitch(isOn: draft.advertisesName) { [draft] in draft.set(\.advertisesName, to: $0, .mdns) },
    )

    private lazy var addressSection = VPhoneFormSection(
        String(localized: "Address"),
        footerLines: 1,
        [configurationRow] + manualRows + [macRow, macNameRow, localHostNameRow],
    )

    private func updateAddress() {
        let hasNetwork = draft.network != "none"
        for row in [configurationRow, macRow, macNameRow] {
            row.isEnabled = hasNetwork
        }
        for row in manualRows {
            row.isEnabled = hasNetwork && draft.manualAddress
        }
        macField.text = draft.macAddress
        // The machine's own network hands it out, not the one the Mac is on.
        addressSection.footer = draft.network == "nat" && draft.manualAddress
            ? String(localized: "Any private subnet works.")
            : nil
    }

    /// A title and a field that takes the rest of the row, so a click anywhere
    /// after the title edits it.
    private func fieldRow(_ title: String, _ field: VPhoneTextField, _ button: VPhoneButton? = nil) -> VPhoneFormRow {
        field.setAccessibilityLabel(title)
        let label = VPhoneLabel(title).fixedWidth()
        return VPhoneFormRow(content: VPhoneStackView.horizontal([label, field] + (button.map { [$0] } ?? [])))
    }

    // MARK: - Port forwarding

    private lazy var hostPortField = VPhoneTextField(look: .formRow) { [draft] in draft.newHostPort = $0 }
    private lazy var guestPortField = VPhoneTextField(look: .formRow) { [draft] in draft.newGuestPort = $0 }

    private lazy var addForwardButton = VPhoneButton(
        symbol: "plus.circle",
        look: .borderless,
        help: String(localized: "Add"),
    ) { [draft] in draft.addForward() }

    private lazy var newForwardRow: VPhoneFormRow = {
        let transport = VPhonePopUp([("tcp", "TCP"), ("udp", "UDP")], selected: draft.newTransport) { [draft] in
            draft.newTransport = $0
        }
        transport.setAccessibilityLabel(String(localized: "Protocol"))
        let hostPort = String(localized: "Mac Port")
        let guestPort = String(localized: "Guest Port")
        hostPortField.setAccessibilityLabel(hostPort)
        guestPortField.setAccessibilityLabel(guestPort)
        let row = VPhoneFormRow(content: VPhoneStackView.horizontal([
            transport.fixedWidth(),
            VPhoneLabel(hostPort).fixedWidth(), hostPortField,
            VPhoneLabel(guestPort).fixedWidth(), guestPortField,
            addForwardButton,
        ]))
        hostPortField.widthAnchor.constraint(equalTo: guestPortField.widthAnchor).isActive = true
        return row
    }()

    private lazy var allAddressesRow = VPhoneFormRow.toggle(
        String(localized: "Reachable from other devices"),
        VPhoneSwitch(isOn: draft.newOnAllAddresses) { [draft] in draft.newOnAllAddresses = $0 },
    )

    private lazy var newForwardSection = VPhoneFormSection([newForwardRow, allAddressesRow], footerLines: 2)

    private let forwardList = VPhoneFormListView(visibleRows: 5, empty: String(localized: "No Port Forwards"))
    private lazy var forwardsSection = VPhoneFormSection([forwardList])

    private var listsForwards = false

    private func updateForwards() {
        let hadRows = forwardList.rows.count
        let isFirst = !listsForwards
        listsForwards = true
        forwardList.rows = draft.forwards.map { [draft] forward in
            VPhoneFormRow(
                VPhoneLaunchpadMachineSettingsDraft.forwardLabel(forward),
                VPhoneButton(
                    symbol: "minus.circle",
                    look: .borderless,
                    help: String(localized: "Remove"),
                ) { draft.removeForward(forward) },
            )
        }
        // An added one is the last, which may be out of sight.
        if !isFirst, forwardList.rows.count > hadRows, let added = forwardList.rows.last {
            forwardList.reveal(added)
        }
    }

    private func updateNewForward() {
        // The page says why it is off when the mode cannot forward.
        let isSupported = draft.forwardsSupported
        for row in [newForwardRow, allAddressesRow] {
            row.isEnabled = isSupported
        }
        hostPortField.text = draft.newHostPort
        guestPortField.text = draft.newGuestPort
        addForwardButton.isEnabled = isSupported && draft.newForward != nil
        newForwardSection.footer = isSupported
            ? String(localized: "Off, only this Mac can reach the port; on, every device on its network can.")
            : String(localized: "Port forwarding needs NAT or Tunnel. Change the mode in Network.")
        newForwardSection.message = draft.dropsForwards ? droppedForwards : nil
    }

    // MARK: - Save

    private func save() {
        let library = model.machines
        let paths = draft.machines.map(\.path)
        let cpu = draft.change(\.cpu, .cpu)
        let memoryMB = draft.change(\.memoryMB, .memory)
        let network = draft.change(\.network, .network)
        let networkArguments = draft.networkArguments
        let unlocksAtStartup = draft.change(\.unlocksAtStartup, .unlock)
        let syncsHostLocation = draft.change(\.syncsHostLocation, .location)
        Task {
            for path in paths {
                await library.configure(
                    path,
                    cpu: cpu,
                    memoryMB: memoryMB,
                    network: network,
                    networkArguments: networkArguments,
                    unlocksAtStartup: unlocksAtStartup,
                    syncsHostLocation: syncsHostLocation,
                )
            }
        }
        dismissSheet()
    }
}

// MARK: - Draft

/// What the sheet's controls hold, and which of them were changed.
@Observable
private final class VPhoneLaunchpadMachineSettingsDraft {
    typealias Page = VPhoneLaunchpadMachineSettingsController.Page

    enum Field {
        case cpu, memory, network, address, mac, forwards, mdns, macName, natPeers, unlock, location
    }

    let machines: [VPhoneLaunchpadMachine]
    var page = Page.general
    var cpu: Int
    var memoryMB: Int
    var network: String
    var manualAddress: Bool
    var address: String
    var gateway: String
    var dns: String
    var macAddress: String
    private(set) var forwards: [String]
    var advertisesName: Bool
    var resolvesMacName: Bool
    var reachesPeers: Bool
    var unlocksAtStartup: Bool
    var syncsHostLocation: Bool
    var newTransport = "tcp"
    var newHostPort = ""
    var newGuestPort = ""
    var newOnAllAddresses = false
    private var edited: Set<Field> = []

    init(machines: [VPhoneLaunchpadMachine]) {
        self.machines = machines
        let first = machines.first
        cpu = first?.cpuCount ?? 8
        memoryMB = first?.memoryMB ?? 8192
        network = first.map { $0.network.mode == "hostOnly" ? "none" : $0.network.mode } ?? "nat"
        let ipv4 = first?.network.ipv4
        manualAddress = ipv4 != nil
        address = ipv4.map { "\($0.address)/\($0.prefixLength)" } ?? ""
        gateway = ipv4?.router ?? ""
        dns = ipv4?.dns?.joined(separator: ", ") ?? ""
        macAddress = first?.network.macAddress ?? ""
        forwards = first?.network.portForwards?.map(\.argument) ?? []
        advertisesName = first?.network.localHostName != nil
        resolvesMacName = first?.network.resolvesMacName != false
        reachesPeers = first?.network.reachesPeers != false
        unlocksAtStartup = first?.unlocksAtStartup == true
        syncsHostLocation = first?.syncsHostLocation == true
    }

    // MARK: - Edits

    /// Stores what a control now holds and marks `field` as edited. Once
    /// edited it stays so, even when the value goes back to the first one.
    func set<Value: Equatable>(
        _ value: ReferenceWritableKeyPath<VPhoneLaunchpadMachineSettingsDraft, Value>,
        to newValue: Value,
        _ field: Field,
    ) {
        guard self[keyPath: value] != newValue else { return }
        self[keyPath: value] = newValue
        edited.insert(field)
    }

    /// The value when `field` was edited; nil leaves a machine's own alone.
    func change<Value>(_ value: KeyPath<VPhoneLaunchpadMachineSettingsDraft, Value>, _ field: Field) -> Value? {
        edited.contains(field) ? self[keyPath: value] : nil
    }

    func addForward() {
        guard let newForward, !forwards.contains(newForward) else { return }
        set(\.forwards, to: forwards + [newForward], .forwards)
        newHostPort = ""
        newGuestPort = ""
    }

    func removeForward(_ forward: String) {
        set(\.forwards, to: forwards.filter { $0 != forward }, .forwards)
    }

    // MARK: - State

    var isSingle: Bool {
        machines.count == 1
    }

    var forwardsSupported: Bool {
        network == "nat" || network == "tunnel"
    }

    /// None has no port forwarding; switching to it drops it.
    var dropsForwards: Bool {
        isSingle && !forwardsSupported && !forwards.isEmpty
    }

    var newForward: String? {
        guard let host = Int(newHostPort), (1 ... 65535).contains(host),
              let guest = Int(newGuestPort), (1 ... 65535).contains(guest)
        else { return nil }
        return "\(newTransport):\(newOnAllAddresses ? "0.0.0.0" : "127.0.0.1"):\(host):\(guest)"
    }

    var canSave: Bool {
        !edited.isEmpty && !lacksAddress
    }

    /// Manually is chosen and nothing entered. Without a network there is no
    /// address to enter, and the one the machine has stays.
    private var lacksAddress: Bool {
        network != "none" && manualAddress && address.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The mDNS name the machine has, or the one `--mdns on` would give it:
    /// its name with everything but letters and digits turned into hyphens.
    var localHostName: String {
        if let name = machines.first?.network.localHostName {
            return name
        }
        let name = machines.first?.name ?? ""
        var label = ""
        for character in name {
            if character.isASCII, character.isLetter || character.isNumber {
                label.append(character)
            } else if !label.hasSuffix("-") {
                label.append("-")
            }
        }
        label = String(label.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(63))
        label = label.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return label.isEmpty ? "vphone" : label
    }

    /// `tcp:127.0.0.1:8022:22` as `TCP 127.0.0.1:8022 → 22`.
    static func forwardLabel(_ argument: String) -> String {
        let parts = argument.split(separator: ":")
        guard parts.count == 4 else { return argument }
        return "\(parts[0].uppercased()) \(parts[1]):\(parts[2]) → \(parts[3])"
    }

    /// A unicast, locally administered address, the kind no vendor assigns.
    static func randomMACAddress() -> String {
        var bytes = (0 ..< 6).map { _ in UInt8.random(in: 0 ... 255) }
        bytes[0] = (bytes[0] & 0xFC) | 0x02
        return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    // MARK: - Arguments

    /// What `vm config` takes for the network settings of the selected machines.
    var networkArguments: [String] {
        var arguments: [String] = []
        if edited.contains(.natPeers) {
            arguments += ["--nat-peers", reachesPeers ? "on" : "off"]
        }
        guard isSingle else { return arguments }
        let trimmedAddress = address.trimmingCharacters(in: .whitespaces)
        if edited.contains(.address), !manualAddress || !trimmedAddress.isEmpty {
            if manualAddress {
                let trimmedGateway = gateway.trimmingCharacters(in: .whitespaces)
                let trimmedDNS = dns.replacingOccurrences(of: " ", with: "")
                arguments += [
                    "--ip", trimmedAddress,
                    "--gateway", trimmedGateway.isEmpty ? "auto" : trimmedGateway,
                    "--dns", trimmedDNS.isEmpty ? "auto" : trimmedDNS,
                ]
            } else {
                arguments += ["--ip", "dhcp"]
            }
        }
        if edited.contains(.macName) {
            arguments += ["--mac-name", resolvesMacName ? "on" : "off"]
        }
        if edited.contains(.mdns) {
            arguments += ["--mdns", advertisesName ? "on" : "off"]
        }
        if edited.contains(.mac) {
            let trimmed = macAddress.trimmingCharacters(in: .whitespaces)
            arguments += ["--mac", trimmed.isEmpty ? "auto" : trimmed]
        }
        if dropsForwards {
            arguments += ["--clear-forwards"]
        } else if edited.contains(.forwards) {
            arguments += ["--clear-forwards"] + forwards.flatMap { ["--forward", $0] }
        }
        return arguments
    }
}
