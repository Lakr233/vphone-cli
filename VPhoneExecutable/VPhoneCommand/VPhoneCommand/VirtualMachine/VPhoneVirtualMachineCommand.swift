import ArgumentParser
import Foundation
import VPhoneCoreKit

// MARK: - Command group

struct VPhoneVirtualMachineCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vm",
        abstract: "Manage vphone VM bundles",
        subcommands: [
            VPhoneVirtualMachineListCommand.self,
            VPhoneVirtualMachineInfoCommand.self,
            VPhoneVirtualMachineNewCommand.self,
            VPhoneVirtualMachineConfigCommand.self,
            VPhoneVirtualMachineStorageCommand.self,
            VPhoneMemoryWarningCommand.self,
            VPhoneVirtualMachineNetworkCommand.self,
            VPhoneVirtualMachineUSBIPCommand.self,
            VPhoneVirtualMachinePauseCommand.self,
            VPhoneVirtualMachineResumeCommand.self,
            VPhoneVirtualMachineCACommand.self,
            VPhoneVirtualMachineLeasesCommand.self,
            VPhoneVirtualMachineRenameCommand.self,
            VPhoneVirtualMachineDeleteCommand.self,
            VPhoneVirtualMachineCloneCommand.self,
            VPhoneVirtualMachineRebaseCommand.self,
            VPhoneVirtualMachineSnapshotCommand.self,
            VPhoneVirtualMachineExportCommand.self,
            VPhoneVirtualMachineImportCommand.self,
            VPhoneVirtualMachineLaunchCommand.self,
            VPhoneVirtualMachineStopCommand.self,
            VPhoneVirtualMachineBenchmarkCommand.self,
            VPhoneVirtualMachineCreateCommand.self,
            VPhoneVirtualMachineCreateBulkCommand.self,
            VPhoneVirtualMachineTemplateCommand.self,
            VPhoneVirtualMachineWriteManifestCommand.self,
        ],
    )
}

/// Writes configuration for an existing bundle directory. New bundles should
/// normally use `vm new`, which owns all initial storage files.
struct VPhoneVirtualMachineWriteManifestCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "write-manifest",
        abstract: "Write a fresh config.plist into a VM directory",
    )

    @Option(
        name: .customLong("vm-dir"),
        help: "VM directory to write config.plist into",
        transform: URL.init(fileURLWithPath:),
    )
    var vmDirectory: URL = .init(fileURLWithPath: "vm")

    @Option(name: .customLong("cpu"), help: "CPU core count")
    var cpuCount: UInt = 8

    @Option(name: .customLong("memory"), help: "Memory size in MB")
    var memoryMB: UInt64 = 8192

    @Option(
        name: .customLong("platform-fusing"),
        help: "prod or dev. Omit to let the host OS decide.",
    )
    var platformFusing: VPhoneVirtualMachineManifest.PlatformFusing?

    func run() throws {
        var isDirectory: ObjCBool = false
        guard
            FileManager.default.fileExists(
                atPath: vmDirectory.path, isDirectory: &isDirectory,
            ), isDirectory.boolValue
        else {
            throw ValidationError("VM directory does not exist: \(vmDirectory.path)")
        }

        let manifest = VPhoneVirtualMachineManifest.newVM(
            cpuCount: cpuCount,
            memoryMB: memoryMB,
            platformFusing: platformFusing,
        )
        let configURL = vmDirectory.appendingPathComponent("config.plist")
        if FileManager.default.fileExists(atPath: configURL.path) {
            // An existing VM must already be v2; do not turn a legacy VM into
            // a v2 VM by replacing only its manifest.
            let existing = try VPhoneVirtualMachineManifest.load(from: configURL)
            try VPhoneBundle(url: vmDirectory, manifest: existing).requireLocalDisk(for: "writing a fresh config.plist")
        } else if try !((FileManager.default.contentsOfDirectory(atPath: vmDirectory.path)).isEmpty) {
            throw ValidationError(
                "This VM directory has data but no config.plist. write-manifest cannot upgrade an existing VM. Create the VM in a new directory.",
            )
        }
        try manifest.write(to: configURL)
        try VPhoneHostFilePermissions.makeAccessible(at: configURL)
        print("Created VM manifest: \(configURL.path)")
    }
}

// MARK: - Shared options

struct VPhoneLibraryOption: ParsableArguments {
    @Option(
        name: [.customShort("l"), .long], help: "VM library root (default: ~/.vphone/machines or $VPHONE_LIBRARY_ROOT)",
    )
    var libraryRoot: String?

    var library: VPhoneLibrary {
        let root =
            libraryRoot.map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? VPhoneLibrary.defaultRoot()
        return VPhoneLibrary(root: root)
    }
}

// MARK: - list

struct VPhoneVirtualMachineListCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List VM bundles")

    @OptionGroup var lib: VPhoneLibraryOption
    @Flag(name: .shortAndLong, help: "Emit JSON") var json = false

    func run() throws {
        let library = lib.library
        let scan = try library.scan()
        for skip in scan.skipped {
            FileHandle.standardError.write(Data("warning: skipping \(skip.name): \(skip.reason)\n".utf8))
        }
        let reports = scan.bundles.map(VPhoneBundleReport.init)
        if json {
            let data = try JSONEncoder().encode(reports)
            print(String(decoding: data, as: UTF8.self))
        } else if reports.isEmpty {
            print("No VMs in \(library.root.path). Create one with vm create.")
        } else {
            for r in reports {
                let disk = r.remoteDisk == nil ? "\(r.diskSizeBytes / 1_000_000_000) GB disk" : "remote disk"
                if let info = r.restoreInfo {
                    print(
                        "\(r.name)  \(r.cpuCount) CPU  \(r.memoryMB) MB  \(disk)  iOS \(info.ios.version) / cloudOS \(info.cloudOS.version)",
                    )
                } else {
                    print("\(r.name)  \(r.cpuCount) CPU  \(r.memoryMB) MB  \(disk)")
                }
            }
        }
    }
}

// MARK: - info

struct VPhoneVirtualMachineInfoCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "info", abstract: "Show one VM bundle")

    @OptionGroup var lib: VPhoneLibraryOption
    @Argument(help: "VM name") var name: String?
    @Flag(name: .shortAndLong, help: "Emit JSON") var json = false

    func run() throws {
        let name = try VPhoneVirtualMachineSelection.resolveExisting(name, in: lib.library)
        let bundle = try lib.library.bundle(named: name)
        let report = VPhoneBundleReport(bundle: bundle)
        if json {
            try print(String(decoding: JSONEncoder().encode(report), as: UTF8.self))
        } else {
            print("name:  \(report.name)")
            print("cpu:   \(report.cpuCount)")
            if let minMB = report.minimumMemoryMB {
                print("mem:   \(report.memoryMB) MB (elastic min \(minMB) MB)")
            } else {
                print("mem:   \(report.memoryMB) MB")
            }
            print("disk:  \(report.remoteDisk ?? "\(report.diskSizeBytes) bytes")")
            print("net:   \(VPhoneNetworking.describe(report.network))")
            print("unlock: \(report.unlocksAtStartup ? "on" : "off")")
            print("location: \(report.syncsHostLocation ? "on" : "off")")
            print("developer tunnel: \(report.holdsDeveloperTunnel ? "on" : "off")")
            print("hardware bluetooth: \(report.usesHardwareBluetooth ? "on" : "off")\(report.capturesBluetooth ? ", capture" : "")")
            if let snapshots = try? VPhoneMachineSnapshots.list(of: bundle), !snapshots.isEmpty {
                print("snapshots: \(snapshots.count)")
            }
            if let udid = report.udid {
                print("udid:  \(udid)")
            }
            if VPhoneHypervisorBootPlanner.liveUSBMuxdSocketURL(in: bundle.url) != nil {
                print("usbmuxd: \(VPhoneHypervisorBootPlanner.usbmuxdEnvironmentAssignment(in: bundle.url))")
            }
            if let usb = VPhoneHypervisorBootPlanner.liveUSBSocketURL(in: bundle.url) {
                print("usb:   \(VPhoneHypervisorBootPlanner.usbSocketEnvironmentVariable)=\(usb.path)")
            }
            if let ramdisk = report.ramdiskSession {
                print("ramdisk: 127.0.0.1:\(ramdisk.sshPort)")
                print("ssh:   \(ramdisk.sshCommandLine)")
            }
            if let template = report.template {
                print("template: \(template)")
            }
            if let info = report.restoreInfo {
                print("iOS:     \(info.ios.version) (\(info.ios.build))")
                print("cloudOS: \(info.cloudOS.version) (\(info.cloudOS.build))")
                if let variant = info.variant {
                    print("variant: \(variant)")
                }
                if let device = info.device {
                    print("device:  \(device)")
                }
            }
        }
    }
}

// MARK: - new

struct VPhoneVirtualMachineNewCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "new", abstract: "Create a VM bundle")

    @OptionGroup var lib: VPhoneLibraryOption
    @Argument(help: "VM name") var name: String
    @Option(name: .shortAndLong, help: "CPU cores") var cpu: UInt = 8
    @Option(name: .shortAndLong, help: "Memory (MB)") var memory: UInt64 = 8192
    @Option(name: .shortAndLong, help: "Disk size (GB)") var diskSize: UInt64 = 64

    func run() throws {
        let spec = VPhoneBundleOperations.NewBundleConfiguration(
            name: name,
            cpuCount: cpu,
            memoryMB: memory,
            diskSizeGB: diskSize,
        )
        let bundle = try VPhoneBundleOperations.create(spec, in: lib.library)
        print("created \(bundle.url.path)")
    }
}

// MARK: - config

struct VPhoneVirtualMachineConfigCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Edit VM manifest fields (cpu/memory/network/startup)",
        discussion: """
        Network settings are read when the VM starts, so a change applies from the next launch.

        --ip fixes the guest's address: any private subnet, handed out by the VM's own DHCP.

        --forward carries a host port into the guest (nat and tunnel): tcp:8022:22 listens on \
        127.0.0.1:8022, tcp:0.0.0.0:8022:22 on every address. Repeat it for more ports.

        --mdns on makes the guest answer to <vm-name>.local over mDNS (or --mdns <name> for \
        another name), in every network mode: the guest also announces it over its USB link to \
        this Mac. --mdns off puts the guest's own name back.

        --host-link <port> has vphone-hv offer a virtual network adapter to a USB/IP client on \
        127.0.0.1:<port> (nat and tunnel), and plug it in with usbip-macos 0.1.0 when it finds \
        that client (Launchpad's copy, or usbip.app in /Applications or ~/Applications). It puts \
        this Mac on the guest's subnet (at 192.168.127.2 on the default network), so the Mac \
        reaches the guest at its own address on any port. Mode none keeps the setting for when \
        the network is back. --host-link off removes it.

        --mac-name (on by default) has the guest resolve this Mac's <LocalHostName>.local \
        at once, to the address the guest reaches the Mac at (the gateway, which leads to the \
        Mac's loopback), instead of racing mDNS answers. --mac-name off withdraws it. Applied \
        each time vphone-hv connects to the guest.

        --nat-peers (on by default) lets a nat or tunnel guest and other machines on the same \
        subnet on this Mac reach each other directly (including Bonjour and IPv6 link-local), \
        as an Apple Watch and the iPhone it pairs with must. --nat-peers off keeps the guest \
        isolated: it reaches only this Mac and beyond. Applies from the next launch.

        --unlock-at-startup on has vphone-hv wake the guest and dismiss its Lock Screen each time \
        vphoned starts in it: after the VM starts and after the guest reboots. Applies from the \
        next connect.

        --sync-host-location on has vphone-hv forward this Mac's location to the guest while it \
        runs, as a simulated location; macOS asks once for permission. The guest's own Location \
        Services switch is left alone: with it off, apps in the guest get no location. Applies \
        from the next start; in a VM window, Features > Location > Sync with Host changes it at once.

        --developer-tunnel on has vphone-hv hold the guest's CoreDevice tunnel open while it runs, \
        by running /usr/bin/devicectl against it, so Xcode and Instruments list the guest as \
        online instead of offline. Applies from the next start; in a VM window, Diagnostics > \
        Keep Developer Tunnel Open changes it at once.
        """,
    )

    @OptionGroup var lib: VPhoneLibraryOption
    @Argument(help: "VM name") var name: String?
    @Option(name: .shortAndLong, help: "CPU cores") var cpu: UInt?
    @Option(name: .shortAndLong, help: "Memory (MB)") var memory: UInt64?
    @Option(name: .long, help: "Elastic VirtIO balloon memory floor in MB (>= 2048, <= memory), or off")
    var memoryMin: String?
    @Option(name: [.customShort("n"), .long], help: "Network mode: nat | tunnel | none") var network: String?
    @Option(name: .long, help: "Guest NIC MAC address: aa:bb:cc:dd:ee:ff | random | auto (a new one at next boot)")
    var mac: String?
    @Option(name: .long, help: "Fixed guest IPv4 address, address[/prefix] (default /24), or dhcp")
    var ip: String?
    @Option(name: .long, help: "Guest default gateway with a fixed address, or auto")
    var gateway: String?
    @Option(name: .long, help: "Guest DNS servers with a fixed address, comma separated, or auto")
    var dns: String?
    @Option(name: .long, help: "Forward a host port: [tcp|udp:][host-address:]host-port:guest-port (repeatable)")
    var forward: [String] = []
    @Option(name: .long, help: "Remove a forward, as vm info lists it or by host port (repeatable)")
    var removeForward: [String] = []
    @Flag(name: .long, help: "Remove every port forward")
    var clearForwards = false
    @Option(name: .long, help: "mDNS name: on (<vm-name>.local), off, or a name")
    var mdns: String?
    @Option(name: .long, help: "Offer this Mac a network adapter on the guest's subnet over USB/IP: a port on 127.0.0.1, or off")
    var hostLink: String?
    @Option(name: .long, help: "Have the guest resolve this Mac's .local name locally: on (default) | off")
    var macName: String?
    @Option(name: .long, help: "Let this guest and other machines on the same subnet reach each other: on (default) | off")
    var natPeers: String?
    @Option(name: .long, help: "Unlock the guest when it starts: on | off (default)")
    var unlockAtStartup: String?
    @Option(name: .long, help: "Forward this Mac's location to the guest: on | off (default)")
    var syncHostLocation: String?
    @Option(name: .long, help: "Hold the guest's CoreDevice tunnel open for Xcode and Instruments: on | off (default)")
    var developerTunnel: String?
    @Option(name: .long, help: "Redirect tunnel-mode guest TCP through a SOCKS5 proxy: socks5://user:pass@host:port")
    var intercept: String?
    @Flag(name: .long, help: "Stop redirecting guest TCP through a proxy")
    var noIntercept = false
    @Flag(name: .long, help: "Drop guest UDP/443 so QUIC apps fall back to interceptable TCP")
    var interceptBlockQuic = false
    @Flag(name: .long, help: "Stop dropping guest UDP/443")
    var noInterceptBlockQuic = false
    @Flag(name: .long, help: "Carry guest UDP through the --intercept proxy (needs UDP ASSOCIATE)")
    var interceptUdp = false
    @Flag(name: .long, help: "Stop carrying guest UDP through the proxy")
    var noInterceptUdp = false
    @Option(name: .long, help: "Carry guest DNS through the --intercept proxy to this resolver, e.g. 1.1.1.1")
    var interceptDns: String?
    @Flag(name: .long, help: "Stop carrying guest DNS through the proxy")
    var noInterceptDns = false
    @Flag(name: .long, help: "Give the guest a USB Bluetooth dongle from the Mac at boot")
    var hardwareBluetooth = false
    @Flag(name: .long, help: "Stop giving the guest a USB Bluetooth dongle")
    var noHardwareBluetooth = false
    @Flag(name: .long, help: "Record the guest's Bluetooth HCI traffic to bluetooth-hci.btsnoop")
    var bluetoothCapture = false
    @Flag(name: .long, help: "Stop recording the guest's Bluetooth HCI traffic")
    var noBluetoothCapture = false

    func run() throws {
        let name = try VPhoneVirtualMachineSelection.resolveExisting(name, in: lib.library)
        let currentBundle = try lib.library.bundle(named: name)
        let priorManifest = currentBundle.manifest
        let priorNetwork = priorManifest.networkConfig
        let parsedMinMemory = try memoryMin.map { try Self.parseMinimumMemoryMB($0) }
        let effectiveMemoryMB = memory ?? (priorManifest.memorySize / (1024 * 1024))
        let effectiveMinMemoryMB: UInt64? = if let parsedMinMemory {
            parsedMinMemory
        } else {
            priorManifest.minimumMemorySize.map { $0 / (1024 * 1024) }
        }
        if let effectiveMinMemoryMB, effectiveMinMemoryMB > effectiveMemoryMB {
            throw ValidationError("--memory-min (\(effectiveMinMemoryMB) MB) cannot exceed --memory (\(effectiveMemoryMB) MB).")
        }
        let edit = try networkEdit(vmName: name)
        let bluetooth = try bluetoothEdit()
        // Resolve interception in the edit layer so a bad value or a tunnel-only
        // violation is a usage error (exit 2) before any write, and so the
        // proxying-disabled / plaintext-credential signals are available below.
        var interceptResult = VPhoneNetworking.InterceptResolution(
            intercept: priorNetwork.intercept, interceptBlockQUIC: priorNetwork.blockQUIC,
            interceptUDP: priorNetwork.udp, interceptDNS: priorNetwork.interceptDNS,
            proxyingDisabled: false, plaintextCredentialWarning: false,
        )
        if !edit.isEmpty {
            do {
                interceptResult = try VPhoneNetworking.resolveInterceptEdit(
                    current: priorNetwork, edit: edit, newMode: edit.mode ?? priorNetwork.mode,
                )
            } catch let error as VPhoneNetworkingError {
                throw ValidationError(error.description)
            } catch let error as VPhoneVirtualMachineManifest.NetworkConfig.InterceptParseError {
                throw ValidationError(error.description)
            }
        }
        let unlocks = try unlockAtStartup.map { try Self.parseSwitch($0, option: "--unlock-at-startup") }
        let syncsLocation = try syncHostLocation.map { try Self.parseSwitch($0, option: "--sync-host-location") }
        let holdsTunnel = try developerTunnel.map { try Self.parseSwitch($0, option: "--developer-tunnel") }
        let updated = try VPhoneBundleOperations.updateConfig(
            bundleNamed: name,
            in: lib.library,
            cpuCount: cpu,
            memoryMB: memory,
            minimumMemoryMB: parsedMinMemory,
            networkEdit: edit,
            unlocksAtStartup: unlocks,
            syncsHostLocation: syncsLocation,
            holdsDeveloperTunnel: holdsTunnel,
            hardwareBluetooth: bluetooth.hardware,
            bluetoothCapture: bluetooth.capture,
        )
        let m = updated.manifest
        // Leaving tunnel mode dropped a prior intercept rather than failing.
        if interceptResult.proxyingDisabled {
            FileHandle.standardError.write(Data("proxying disabled (requires tunnel mode)\n".utf8))
        }
        // A literal proxy password is accepted, but warn about its exposure.
        if interceptResult.plaintextCredentialWarning {
            FileHandle.standardError.write(Data((VPhoneNetworking.plaintextInterceptPasswordWarning + "\n").utf8))
        }
        // An intercept-field change needs a restart to take effect; note it on
        // stderr so stdout stays the machine-readable summary.
        if interceptResult.takesEffectNextStart {
            FileHandle.standardError.write(Data("intercept settings take effect on next VM start\n".utf8))
        }
        if bluetooth.capture != nil {
            FileHandle.standardError.write(Data("bluetooth capture takes effect on next VM start\n".utf8))
        }
        VPhonePatchPresetStore.warnOnBluetoothMismatch(updated)
        let memDesc = if let minBytes = m.minimumMemorySize {
            "\(m.memorySize / (1024 * 1024)) MB (elastic min \(minBytes / (1024 * 1024)) MB)"
        } else {
            "\(m.memorySize / (1024 * 1024)) MB"
        }
        print(
            "updated \(updated.name): \(m.cpuCount) CPU, \(memDesc), "
                + "net=\(VPhoneNetworking.describe(m.networkConfig))",
        )
    }

    private func networkEdit(vmName: String) throws -> VPhoneNetworkEdit {
        var edit = try VPhoneNetworkEdit(
            mode: network.map(Self.parseMode),
            removeForwards: removeForward,
            clearForwards: clearForwards,
        )
        switch mac?.lowercased() {
        case nil: break
        case "auto": edit.mac = .automatic
        case "random": edit.mac = .random
        case let value?: edit.mac = .fixed(value)
        }
        if let ip {
            if ip.lowercased() == "dhcp" {
                edit.address = .dhcp
            } else {
                let parsed = try VPhoneNetworking.parseAddress(ip)
                edit.address = .fixed(address: parsed.address, prefixLength: parsed.prefixLength)
            }
        }
        if let gateway {
            edit.router = .some(gateway.lowercased() == "auto" ? nil : gateway)
        }
        if let dns {
            edit.dns = .some(
                dns.lowercased() == "auto"
                    ? nil
                    : dns.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) },
            )
        }
        edit.addForwards = try forward.map(VPhoneNetworking.parsePortForward)
        switch macName?.lowercased() {
        case nil: break
        case "on": edit.resolvesMacName = true
        case "off": edit.resolvesMacName = false
        default: throw ValidationError("--mac-name takes on or off.")
        }
        switch natPeers?.lowercased() {
        case nil: break
        case "on": edit.reachesPeers = true
        case "off": edit.reachesPeers = false
        default: throw ValidationError("--nat-peers takes on or off.")
        }
        switch mdns?.lowercased() {
        case nil: break
        case "off": edit.localHostName = .some(nil)
        case "on": edit.localHostName = .some(VPhoneNetworking.localHostName(forVMName: vmName))
        default: edit.localHostName = .some(mdns)
        }
        switch hostLink?.lowercased() {
        case nil: break
        case "off": edit.hostLinkPort = .some(nil)
        case let value?:
            guard let port = Int(value), (1 ... 65535).contains(port) else {
                throw ValidationError(VPhoneNetworkingError.invalidHostLinkPort(value).description)
            }
            edit.hostLinkPort = .some(port)
        }
        if intercept != nil, noIntercept {
            throw ValidationError("--intercept and --no-intercept cannot be combined.")
        }
        // The value's grammar, tunnel-only rule and redacted usage error are
        // the edit layer's (VPhoneNetworking.resolveInterceptEdit, the same
        // guard plan() uses); run() surfaces them. Here we only record intent.
        if let intercept {
            edit.intercept = .some(intercept)
        } else if noIntercept {
            edit.intercept = .some(nil)
        }
        if interceptBlockQuic, noInterceptBlockQuic {
            throw ValidationError("--intercept-block-quic and --no-intercept-block-quic cannot be combined.")
        }
        if interceptBlockQuic {
            edit.interceptBlockQUIC = true
        } else if noInterceptBlockQuic {
            edit.interceptBlockQUIC = false
        }
        do {
            try VPhoneNetworking.validateInterceptFlagPairs(
                interceptUDP: interceptUdp, noInterceptUDP: noInterceptUdp,
                interceptDNS: interceptDns, noInterceptDNS: noInterceptDns,
            )
        } catch let error as VPhoneNetworkingError {
            throw ValidationError(error.description)
        }
        if interceptUdp {
            edit.interceptUDP = true
        } else if noInterceptUdp {
            edit.interceptUDP = false
        }
        if let interceptDns {
            edit.interceptDNS = .some(interceptDns)
        } else if noInterceptDns {
            edit.interceptDNS = .some(nil)
        }
        return edit
    }

    /// The hardware Bluetooth and capture switches: true, false, or nil when
    /// neither flag of a pair is given.
    private func bluetoothEdit() throws -> (hardware: Bool?, capture: Bool?) {
        do {
            return try VPhoneBluetoothFlags.resolve(
                hardware: hardwareBluetooth, noHardware: noHardwareBluetooth,
                capture: bluetoothCapture, noCapture: noBluetoothCapture)
        } catch let conflict as VPhoneBluetoothFlags.Conflict {
            throw ValidationError(conflict.description)
        }
    }

    static func parseMinimumMemoryMB(_ raw: String) throws -> UInt64? {
        switch raw.lowercased() {
        case "off", "none", "0":
            return nil
        default:
            guard let mb = UInt64(raw) else {
                throw ValidationError("--memory-min expects a size in MB (e.g. 4096) or off.")
            }
            let minAllowedMB = VPhoneVirtualMachineManifest.minimumAllowedElasticMemorySize / (1024 * 1024)
            guard mb >= minAllowedMB else {
                throw ValidationError("--memory-min must be at least \(minAllowedMB) MB, or off.")
            }
            return mb
        }
    }

    static func parseSwitch(_ value: String, option: String) throws -> Bool {
        switch value.lowercased() {
        case "on": return true
        case "off": return false
        default: throw ValidationError("\(option) takes on or off.")
        }
    }

    static func parseMode(_ s: String)
        throws -> VPhoneVirtualMachineManifest.NetworkConfig.NetworkMode
    {
        switch s.lowercased() {
        case "nat": return .nat
        case "tunnel": return .tunnel
        case "none", "off": return .off
        case "hostonly", "host-only":
            throw ValidationError("Host-only networking is not supported. Use nat, tunnel, or none.")
        case "bridged":
            throw ValidationError("Bridged networking was removed in vphone 3.0. Use nat, which reaches the network through the Mac and any VPN, with --forward for ports.")
        default:
            throw ValidationError("Unknown network mode '\(s)'. Use nat, tunnel, or none.")
        }
    }
}

// MARK: - rename

struct VPhoneVirtualMachineRenameCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "rename", abstract: "Rename a VM bundle")

    @OptionGroup var lib: VPhoneLibraryOption
    @Argument(help: "current name") var name: String?
    @Argument(help: "new name") var newName: String?

    func run() throws {
        let name = try VPhoneVirtualMachineSelection.resolveExisting(name, in: lib.library)
        let newName = try VPhoneVirtualMachineSelection.resolveNewName(newName, prompt: "New VM name:")
        let b = try VPhoneBundleOperations.rename(bundleNamed: name, to: newName, in: lib.library)
        print("renamed to \(b.name)")
    }
}

// MARK: - delete

struct VPhoneVirtualMachineDeleteCommand: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete a VM bundle")

    @OptionGroup var lib: VPhoneLibraryOption
    @Argument(help: "VM name") var name: String?
    @Flag(name: .shortAndLong, help: "Do not prompt") var force = false

    func run() throws {
        let name = try VPhoneVirtualMachineSelection.resolveExisting(name, in: lib.library)
        if !force {
            print("Delete '\(name)' and all its files? [y/N] ", terminator: "")
            guard (readLine() ?? "").lowercased() == "y" else {
                print("Canceled. Nothing was deleted.")
                return
            }
        }
        let bundle = try lib.library.bundle(named: name)
        let source = VPhoneMachineTemplates.readSource(inBundle: bundle.url)
        try VPhoneBundleOperations.delete(bundleNamed: name, in: lib.library)
        print("deleted \(name)")
        if bundle.manifest.hasRemoteDisk {
            print("note: its remote disk \(bundle.manifest.diskImage) was not touched")
        }
        // Never deleted here: another create may want it, and rebuilding it
        // takes a restore.
        if let template = VPhoneMachineTemplates.unusedTemplate(after: source, in: lib.library) {
            let size = VPhoneSystemTrim.formatBytes(VPhoneMachineTemplates.allocatedBytes(of: template.url))
            print("note: template \(template.identifier) (~\(size)) is no longer used by any machine; "
                + "remove it with `vphone-cli vm template delete \(template.identifier)`")
        }
    }
}
