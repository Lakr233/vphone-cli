import Foundation

// MARK: - Errors

public enum VPhoneManifestError: Error {
    case loadFailed(path: String)
    case parseFailed(path: String)
    case unsupportedSchema(path: String, found: Int?)
    case unsupportedRuntimeVersion(String)
    case writeFailed(path: String)
    /// A file name in the manifest is not one plain name inside the VM folder.
    case invalidPath(path: String, field: String)
    /// A VM file exists but is a symbolic link or not a regular file.
    case notRegularFile(path: String)
}

extension VPhoneManifestError: CustomStringConvertible, LocalizedError {
    public var description: String {
        switch self {
        case let .loadFailed(path):
            "Unable to read the VM configuration at \(path). Check that the file exists and try again."
        case let .parseFailed(path):
            "The VM configuration at \(path) is not valid. Recreate the VM, or restore a backup of config.plist."
        case let .unsupportedSchema(path, found):
            "The VM configuration at \(path) has \(found.map { "schema version \($0)" } ?? "no valid schema version"). vphone 2.0 and later read schema version 2. Recreate this VM with `vphone-cli vm create`."
        case let .unsupportedRuntimeVersion(version):
            "This vphone build is version \(version). VMs with schema version 2 need vphone 2.0 or later. Install a current vphone before launching this VM."
        case let .writeFailed(path):
            "Unable to save the VM configuration to \(path). Check that the file is writable and try again."
        case let .invalidPath(path, field):
            "The VM configuration at \(path) has an invalid \(field). It must be a single file name inside the VM folder. Recreate the VM, or restore a backup of config.plist."
        case let .notRegularFile(path):
            "\(path) is a symbolic link or not a regular file. VM files must be regular files inside the VM folder. Recreate the VM, or restore the file from a backup."
        }
    }

    public var errorDescription: String? {
        description
    }
}

enum VPhoneRuntimeVersion {
    /// A plain `swift build` executable has no app bundle Info.plist.
    private static let unbundledVersion = "2.2.0"

    static var current: String {
        let contents = VPhoneResources.runningExecutable().deletingLastPathComponent().deletingLastPathComponent()
        guard contents.lastPathComponent == "Contents",
              contents.deletingLastPathComponent().pathExtension == "app"
        else { return unbundledVersion }

        let infoURL = contents.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: infoURL),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let version = plist["CFBundleShortVersionString"] as? String
        else { return "unknown" }
        return version
    }

    /// Schema version 2 is read by every vphone from 2.0 on. 3.0 dropped the
    /// settings it no longer has (the backend, bridged networking) without a
    /// new schema: a configuration that still carries them loads.
    static func requireSchema2Reader() throws {
        let parts = current.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, let major = Int(parts[0]), major >= 2,
              parts.dropFirst().allSatisfy({ Int($0) != nil })
        else {
            throw VPhoneManifestError.unsupportedRuntimeVersion(current)
        }
    }
}

/// VPhoneVirtualMachineManifest represents the on-disk VM configuration manifest.
/// Structure extends security-pcc's VMBundle.Config format with a vphone schema marker.
public struct VPhoneVirtualMachineManifest: Codable, Sendable {
    public static let currentSchemaVersion = 2

    /// The VM layout version. Old bundles without this marker cannot be booted.
    public let schemaVersion: Int

    // MARK: - Platform

    /// Platform type (fixed to vresearch101 for vphone)
    public let platformType: PlatformType

    /// Platform fusing mode (prod/dev) - determined by host OS capabilities
    public let platformFusing: PlatformFusing?

    /// Machine identifier (opaque ECID representation)
    public let machineIdentifier: Data

    // MARK: - Hardware

    /// CPU core count
    public let cpuCount: UInt

    /// Memory size in bytes (maximum / burst ceiling)
    public let memorySize: UInt64

    /// Elastic memory floor in bytes for VirtIO balloon boot-ceiling and
    /// steady-state reclaim. Missing (`nil`) in older manifests or when no
    /// persistent boot ceiling is set.
    public let minimumMemorySize: UInt64?

    /// Lowest allowed elastic memory floor (1.5 GiB), keeping XNU, SpringBoard,
    /// and trimmed system daemons above Jetsam thresholds while allowing small
    /// 2-4 GiB guests to reclaim idle RAM.
    public static let minimumAllowedElasticMemorySize: UInt64 = 1536 * 1024 * 1024

    /// Missing in older manifests, which keep the original USB keyboard.
    public let hardwareKeyboardEnabled: Bool?

    public var usesHardwareKeyboard: Bool {
        hardwareKeyboardEnabled ?? true
    }

    // MARK: - Startup

    /// Whether vphone-hv wakes the guest and dismisses its Lock Screen each
    /// time it connects to a freshly started vphoned. Missing in older
    /// manifests, which leave the guest at the Lock Screen.
    public let unlocksAtStartup: Bool?

    public var unlocksScreenAtStartup: Bool {
        unlocksAtStartup ?? false
    }

    /// Whether vphone-hv forwards the Mac's location to the guest while it
    /// runs. Missing in older manifests, which keep the Mac's location to
    /// itself.
    public let syncsHostLocation: Bool?

    public var sharesHostLocation: Bool {
        syncsHostLocation ?? false
    }

    // MARK: - Developer

    /// Whether vphone-hv holds the guest's CoreDevice tunnel open while it
    /// runs, so Xcode and Instruments see the guest online. Missing in older
    /// manifests, which leave the tunnel to whoever asks for it.
    public let holdsDeveloperTunnel: Bool?

    public var keepsDeveloperTunnelOpen: Bool {
        holdsDeveloperTunnel ?? false
    }

    // MARK: - Bluetooth

    /// Whether vphone-hv gives the guest a USB Bluetooth dongle from the Mac
    /// at boot. Missing in older manifests, which leave it off.
    public let hardwareBluetooth: Bool?

    public var usesHardwareBluetooth: Bool {
        hardwareBluetooth ?? false
    }

    /// Whether vphone-hv records the guest's Bluetooth HCI traffic to
    /// `bluetooth-hci.btsnoop`. Missing in older manifests, which leave it off.
    public let bluetoothCapture: Bool?

    public var capturesBluetooth: Bool {
        bluetoothCapture ?? false
    }
    // MARK: - Camera

    /// The host camera sources and the guest camera sides each feeds. Nil
    /// in manifests that never saved camera sources; empty when the VM has
    /// none.
    @LossyCameraSources public private(set) var cameraSources: [VPhoneCameraSource]?

    // MARK: - Display

    /// Screen configuration
    public let screenConfig: ScreenConfig

    // MARK: - Network

    /// Network configuration (NAT mode for vphone)
    public let networkConfig: NetworkConfig

    // MARK: - Storage

    /// Disk image filename, or the `nbd://` URL of a remote disk
    /// (``VPhoneRemoteDisk``)
    public let diskImage: String

    /// How the remote disk is attached; nil with a disk image.
    public let remoteDisk: RemoteDiskOptions?

    /// NVRAM storage filename; in `MachineState/` with a remote disk
    /// (``VPhoneMachineState``)
    public let nvramStorage: String

    // MARK: - ROMs

    /// The boot and SEP ROM files in the VM folder. A 2.x machine may still
    /// name Apple's ROMs here; boot uses OpenAVB and OpenSEP either way (see
    /// `VPhoneHypervisorBootPlanner.resolveOpenAVB`).
    public let romImages: ROMImages?

    // MARK: - SEP

    /// SEP storage filename, beside `nvramStorage`
    public let sepStorage: String

    // MARK: - Guest Device

    /// Product type of the device whose IPSW supplied the guest OS, as
    /// `fw prepare` found it. Absent for an iPhone17,3 guest and for every VM
    /// made before iPad guests existed.
    public let guestProductType: String?

    /// The guest device `fw patch` presents in the device tree.
    public var guestDevice: VPhoneGuestDevice {
        VPhoneGuestDevice.named(guestProductType) ?? .default
    }

    // MARK: - Nested Types

    public enum PlatformType: String, Codable, Sendable {
        case vresearch101
    }

    public enum PlatformFusing: String, Codable, Sendable {
        case prod
        case dev
    }

    public struct ScreenConfig: Codable, Equatable, Sendable {
        public let width: Int
        public let height: Int
        public let pixelsPerInch: Int
        public let scale: Double

        public static let `default` = ScreenConfig(
            width: 1290,
            height: 2796,
            pixelsPerInch: 460,
            scale: 3.0,
        )

        public init(width: Int, height: Int, pixelsPerInch: Int, scale: Double) {
            self.width = width
            self.height = height
            self.pixelsPerInch = pixelsPerInch
            self.scale = scale
        }
    }

    public struct NetworkConfig: Codable, Equatable, Sendable {
        public let mode: NetworkMode
        /// The guest NIC's MAC, `aa:bb:cc:dd:ee:ff`. Empty until first boot
        /// generates one and saves it here, so the guest keeps one identity
        /// (and one DHCP lease) across launches.
        public let macAddress: String
        /// A fixed guest address; nil leaves the address to DHCP. How each mode
        /// realizes it is in `VPhoneNetworking.plan`.
        public let ipv4: IPv4Config?
        /// Host ports carried into the guest. Nil and empty both forward nothing.
        public let portForwards: [PortForward]?
        /// The name the guest answers to as `<name>.local` over mDNS. Nil, the
        /// default, leaves the guest's own name alone.
        public let localHostName: String?
        /// Whether the guest resolves this Mac's `.local` name to the address it
        /// reaches the Mac at, through a record vphoned registers with the
        /// guest's mDNSResponder. Nil means yes; see `VPhoneNetworking.plan`.
        public let resolvesMacName: Bool?
        /// Whether this guest and other VMs on the same subnet reach each other
        /// directly over the userspace L2 peer switch (including Bonjour and
        /// IPv6 link-local, as a virtual Apple Watch and iPhone require). Nil
        /// means yes; false isolates this VM from peers.
        public let reachesPeers: Bool?
        /// An explicit host SOCKS5 endpoint `host:port` that tunnel-mode guest
        /// TCP is transparently redirected through. Nil disables interception.
        /// Never sourced from the Mac's system proxy. Valid only in `tunnel`
        /// mode (`VPhoneNetworking.plan`); the CLI validates grammar and reject rules.
        public let intercept: String?
        /// When true, tunnel-mode guest UDP to port 443 is dropped, forcing
        /// QUIC apps onto interceptable TCP. Absent or null means false.
        public let interceptBlockQUIC: Bool?

        /// `interceptBlockQUIC` with absent meaning false.
        public var blockQUIC: Bool { interceptBlockQUIC ?? false }
        /// When true, tunnel-mode guest UDP that is not for the gateway is
        /// carried through the `intercept` proxy. Absent or null means false.
        public let interceptUDP: Bool?
        /// A dotted IPv4 resolver the guest's gateway DNS is carried to through
        /// the `intercept` proxy. Absent or null means the Mac's resolver.
        public let interceptDNS: String?

        /// `interceptUDP` with absent meaning false.
        public var udp: Bool { interceptUDP ?? false }
        /// The TCP port on 127.0.0.1 where `vphone-hv` offers a USB/IP client a
        /// virtual network adapter on the guest's subnet, which puts this Mac on
        /// that subnet so it reaches the guest at the guest's own address. Nil,
        /// the default, offers none. See `VPhoneNetworking.plan`.
        public let hostLinkPort: Int?

        /// Both modes with a NIC carry it in this process, as a userspace
        /// network whose egress leaves through ordinary host sockets, so it
        /// follows the host's routing table and therefore a VPN.
        public enum NetworkMode: String, Codable, Sendable {
            case nat
            /// Not supported: `VPhoneNetworking.plan` refuses it. It decodes so
            /// a configuration that names it still loads and says why it
            /// cannot boot.
            case hostOnly
            /// `nat` that can also carry the guest's traffic through a SOCKS5
            /// proxy (`intercept`).
            case tunnel
            /// No network device. Named `off` (not `none`) so a `NetworkMode?`
            /// literal `.none` can't silently bind to `Optional.none`.
            case off = "none"

            /// 2.x also had `bridged`, which needed Virtualization.framework.
            /// A configuration that still names it loads as `nat`.
            public init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                let raw = try container.decode(String.self)
                guard let mode = NetworkMode(rawValue: raw == "bridged" ? NetworkMode.nat.rawValue : raw) else {
                    throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown network mode '\(raw)'.")
                }
                self = mode
            }
        }

        public static let `default` = NetworkConfig(mode: .nat, macAddress: "")

        private enum CodingKeys: String, CodingKey {
            case mode, macAddress, ipv4, portForwards, localHostName, resolvesMacName, reachesPeers
            case intercept, interceptBlockQUIC, interceptUDP, interceptDNS
            case hostLinkPort
        }

        /// A 2.x `bridged` configuration loads as `nat` without its fixed
        /// address: that address, router and DNS were the LAN's, and on the
        /// in-process network they would take over the Mac's own subnet (or,
        /// when public, stop the machine from booting). DHCP hands out one
        /// instead.
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let bridged = (try? container.decode(String.self, forKey: .mode)) == "bridged"
            mode = try container.decode(NetworkMode.self, forKey: .mode)
            macAddress = try container.decode(String.self, forKey: .macAddress)
            ipv4 = bridged ? nil : try container.decodeIfPresent(IPv4Config.self, forKey: .ipv4)
            portForwards = try container.decodeIfPresent([PortForward].self, forKey: .portForwards)
            localHostName = try container.decodeIfPresent(String.self, forKey: .localHostName)
            resolvesMacName = try container.decodeIfPresent(Bool.self, forKey: .resolvesMacName)
            reachesPeers = try container.decodeIfPresent(Bool.self, forKey: .reachesPeers) == false ? false : nil
            intercept = try container.decodeIfPresent(String.self, forKey: .intercept)
            interceptBlockQUIC = try container.decodeIfPresent(Bool.self, forKey: .interceptBlockQUIC)
            interceptUDP = try container.decodeIfPresent(Bool.self, forKey: .interceptUDP)
            interceptDNS = try container.decodeIfPresent(String.self, forKey: .interceptDNS)
            hostLinkPort = try container.decodeIfPresent(Int.self, forKey: .hostLinkPort)
        }

        public init(
            mode: NetworkMode,
            macAddress: String,
            ipv4: IPv4Config? = nil,
            portForwards: [PortForward]? = nil,
            localHostName: String? = nil,
            resolvesMacName: Bool? = nil,
            reachesPeers: Bool? = nil,
            intercept: String? = nil,
            interceptBlockQUIC: Bool? = nil,
            interceptUDP: Bool? = nil,
            interceptDNS: String? = nil,
            hostLinkPort: Int? = nil,
        ) {
            self.mode = mode
            self.macAddress = macAddress
            self.ipv4 = ipv4
            self.portForwards = portForwards
            self.localHostName = localHostName
            self.resolvesMacName = resolvesMacName
            self.reachesPeers = reachesPeers
            self.intercept = intercept
            self.interceptBlockQUIC = interceptBlockQUIC
            self.interceptUDP = interceptUDP
            self.interceptDNS = interceptDNS
            self.hostLinkPort = hostLinkPort
        }

        /// The same configuration with one field replaced.
        public func with(
            mode: NetworkMode? = nil,
            macAddress: String? = nil,
            ipv4: IPv4Config?? = nil,
            portForwards: [PortForward]?? = nil,
            localHostName: String?? = nil,
            resolvesMacName: Bool?? = nil,
            reachesPeers: Bool?? = nil,
            intercept: String?? = nil,
            interceptBlockQUIC: Bool? = nil,
            interceptUDP: Bool? = nil,
            interceptDNS: String?? = nil,
            hostLinkPort: Int?? = nil,
        ) -> NetworkConfig {
            NetworkConfig(
                mode: mode ?? self.mode,
                macAddress: macAddress ?? self.macAddress,
                ipv4: ipv4 ?? self.ipv4,
                portForwards: portForwards ?? self.portForwards,
                localHostName: localHostName ?? self.localHostName,
                resolvesMacName: resolvesMacName ?? self.resolvesMacName,
                reachesPeers: reachesPeers ?? self.reachesPeers,
                intercept: intercept ?? self.intercept,
                interceptBlockQUIC: interceptBlockQUIC ?? self.interceptBlockQUIC,
                interceptUDP: interceptUDP ?? self.interceptUDP,
                interceptDNS: interceptDNS ?? self.interceptDNS,
                hostLinkPort: hostLinkPort ?? self.hostLinkPort,
            )
        }

        /// A rejected `intercept` value, carrying the validation message with the
        /// raw value already redacted so a literal password never leaks.
        public struct InterceptParseError: Error, CustomStringConvertible {
            public let reason: String
            public let redactedValue: String
            public var description: String {
                "networkConfig.intercept: \(reason), got \"\(redactedValue)\""
            }
        }

        /// Redact a raw `intercept` value for display: everything between the
        /// first `:` after the scheme (or after the start, if no scheme) and
        /// the last `@` becomes `***`. Textual and independent of whether
        /// `URLComponents` parses the value, so a literal password never
        /// reaches a message or log. Reused by the network plan and `vm config`.
        public static func redactIntercept(_ raw: String) -> String {
            let afterScheme = raw.range(of: "://").map(\.upperBound) ?? raw.startIndex
            guard let colon = raw[afterScheme...].firstIndex(of: ":"),
                  let at = raw.lastIndex(of: "@"), colon < at else { return raw }
            return "\(raw[..<raw.index(after: colon)])***\(raw[at...])"
        }

        /// Parse a SOCKS5 proxy spec and validate its grammar and `${…}`
        /// token set. Accepts a bare `host:port` (equivalent to
        /// `socks5://host:port`, no credentials) or
        /// `socks5://[user[:password]@]host:port`. The scheme, if present, must
        /// be `socks5`. Host is an IPv4 address, a bracketed IPv6 literal
        /// (`[::1]`, returned with the brackets stripped), or a hostname; port
        /// is 1-65535; userinfo is percent-decoded. The returned `user`/
        /// `password` are raw and may still carry a `${…}` token — substitution
        /// happens at VM start, not here. The single owner of the grammar,
        /// reused by the network plan and `vm config`; throws an
        /// `InterceptParseError` (message already redacted) on reject.
        public static func parseInterceptEndpoint(_ value: String) throws -> VPhoneInterceptEndpoint {
            func reject(_ reason: String) -> InterceptParseError {
                InterceptParseError(reason: reason, redactedValue: redactIntercept(value))
            }
            let normalized = value.contains("://") ? value : "socks5://\(value)"
            guard let components = URLComponents(string: normalized) else {
                throw reject("expected host:port with port 1-65535")
            }
            guard components.scheme == "socks5" else {
                throw reject("scheme must be socks5")
            }
            guard let rawHost = components.host, !rawHost.isEmpty else {
                throw reject("empty host")
            }
            guard let port = components.port, (1...65535).contains(port) else {
                throw reject("expected host:port with port 1-65535")
            }
            for field in [components.user, components.password] where field.map(hasOnlyInterceptTokens) == false {
                throw reject("unrecognized ${…} token in credentials")
            }
            let host = rawHost.hasPrefix("[") && rawHost.hasSuffix("]")
                ? String(rawHost.dropFirst().dropLast())
                : rawHost
            return VPhoneInterceptEndpoint(host: host, port: UInt16(port), user: components.user, password: components.password)
        }

        /// Whether a percent-decoded userinfo field contains only the three
        /// supported tokens (`${env:NAME}`, `${vm.name}`, `${vm.id}`) wherever
        /// `${` appears. A `${` that closes to anything else, or never closes,
        /// is rejected. Values are validated, never resolved, here.
        private static func hasOnlyInterceptTokens(_ field: String) -> Bool {
            expandInterceptTokens(field) { name in
                let valid = name == "vm.name" || name == "vm.id"
                    || (name.hasPrefix("env:") && name.count > 4 && !name.contains("{"))
                return valid ? "" : nil
            } != nil
        }

        /// The one `${…}` scanner, shared by validation and VM-start
        /// substitution: replaces each token with `resolve(name)`, or returns
        /// nil when `resolve` does or a `${` never closes.
        static func expandInterceptTokens(_ field: String, _ resolve: (String) -> String?) -> String? {
            var result = ""
            var index = field.startIndex
            while let open = field.range(of: "${", range: index ..< field.endIndex) {
                result += field[index ..< open.lowerBound]
                guard let close = field[open.upperBound...].firstIndex(of: "}"),
                      let value = resolve(String(field[open.upperBound ..< close])) else { return nil }
                result += value
                index = field.index(after: close)
            }
            return result + field[index...]
        }

        /// A fixed IPv4 configuration for the guest's NIC.
        ///
        /// Addresses are kept as dotted strings so `config.plist` stays readable
        /// and editable by hand. `VPhoneNetworking.validate` is what gives them
        /// meaning, and it runs both when the config is edited and at boot.
        public struct IPv4Config: Codable, Equatable, Sendable {
            public let address: String
            public let prefixLength: Int
            /// The default route. Nil means the first host of the subnet, which
            /// is where `nat` and `tunnel` put the host.
            public let router: String?
            /// Resolvers handed to the guest. Nil or empty means the router.
            public let dns: [String]?

            public init(address: String, prefixLength: Int, router: String? = nil, dns: [String]? = nil) {
                self.address = address
                self.prefixLength = prefixLength
                self.router = router
                self.dns = dns
            }
        }

        /// One host port carried to a guest port.
        public struct PortForward: Codable, Equatable, Hashable, Sendable, CustomStringConvertible {
            public enum TransportProtocol: String, Codable, Sendable, CaseIterable {
                case tcp
                case udp
            }

            public let transport: TransportProtocol
            /// The host address to listen on. Nil is loopback only, so a guest
            /// service is not on the LAN unless someone asks for that.
            public let hostAddress: String?
            public let hostPort: Int
            public let guestPort: Int

            private enum CodingKeys: String, CodingKey {
                case transport = "protocol"
                case hostAddress, hostPort, guestPort
            }

            public init(transport: TransportProtocol = .tcp, hostAddress: String? = nil, hostPort: Int, guestPort: Int) {
                self.transport = transport
                self.hostAddress = hostAddress
                self.hostPort = hostPort
                self.guestPort = guestPort
            }

            /// The address actually listened on.
            public var listenAddress: String {
                hostAddress ?? "127.0.0.1"
            }

            /// `tcp:127.0.0.1:8022:22`, the form `--forward` accepts.
            public var description: String {
                "\(transport.rawValue):\(listenAddress):\(hostPort):\(guestPort)"
            }
        }
    }

    public struct ROMImages: Codable, Sendable {
        public let avpBooter: String
        public let avpSEPBooter: String

        /// The names `vm create` copies the ROMs in as: the bundle's OpenAVB
        /// and OpenSEP.
        public static let `default` = ROMImages(
            avpBooter: VPhoneBootROM.openAVB.fileName,
            avpSEPBooter: VPhoneSEPROM.openSEP.fileName,
        )

        public init(avpBooter: String, avpSEPBooter: String) {
            self.avpBooter = avpBooter
            self.avpSEPBooter = avpSEPBooter
        }
    }

    // MARK: - Init from VM creation parameters

    public init(
        platformType: PlatformType = .vresearch101,
        platformFusing: PlatformFusing? = nil,
        machineIdentifier: Data = Data(),
        cpuCount: UInt,
        memorySize: UInt64,
        minimumMemorySize: UInt64? = nil,
        screenConfig: ScreenConfig = .default,
        networkConfig: NetworkConfig = .default,
        diskImage: String = "Disk.img",
        nvramStorage: String = "nvram.bin",
        romImages: ROMImages?,
        sepStorage: String = "SEPStorage",
        guestProductType: String? = nil,
        hardwareKeyboardEnabled: Bool? = nil,
        unlocksAtStartup: Bool? = nil,
        syncsHostLocation: Bool? = nil,
        holdsDeveloperTunnel: Bool? = nil,
        hardwareBluetooth: Bool? = nil,
        bluetoothCapture: Bool? = nil,
        cameraSources: [VPhoneCameraSource]? = nil,
        remoteDisk: RemoteDiskOptions? = nil,
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.platformType = platformType
        self.platformFusing = platformFusing
        self.machineIdentifier = machineIdentifier
        self.cpuCount = cpuCount
        self.memorySize = memorySize
        self.minimumMemorySize = minimumMemorySize
        self.screenConfig = screenConfig
        self.networkConfig = networkConfig
        self.diskImage = diskImage
        self.nvramStorage = nvramStorage
        self.romImages = romImages
        self.sepStorage = sepStorage
        self.guestProductType = guestProductType
        self.hardwareKeyboardEnabled = hardwareKeyboardEnabled
        self.unlocksAtStartup = unlocksAtStartup
        self.syncsHostLocation = syncsHostLocation
        self.holdsDeveloperTunnel = holdsDeveloperTunnel
        self.hardwareBluetooth = hardwareBluetooth
        self.bluetoothCapture = bluetoothCapture
        self.cameraSources = cameraSources
        self.remoteDisk = remoteDisk
    }

    // MARK: - Creation

    /// The manifest a freshly created VM starts with.
    ///
    /// Replaces `scripts/vm_manifest.py`. Everything not named here is a
    /// default that the guest or the framework fills in later:
    /// `machineIdentifier` and `macAddress` are empty until first boot
    /// generates and persists them.
    ///
    /// `platformFusing` stays nil unless asked for, which leaves the key out
    /// of the plist entirely and lets the host OS decide.
    public static func newVM(
        cpuCount: UInt = 8,
        memoryMB: UInt64 = 8192,
        platformFusing: PlatformFusing? = nil,
    ) -> VPhoneVirtualMachineManifest {
        VPhoneVirtualMachineManifest(
            platformFusing: platformFusing,
            cpuCount: cpuCount,
            memorySize: memoryMB * 1024 * 1024,
            romImages: .default,
        )
    }

    // MARK: - Load/Save

    /// Load manifest from a plist file
    public static func load(from url: URL) throws -> VPhoneVirtualMachineManifest {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw VPhoneManifestError.loadFailed(path: url.path)
        }

        let decoder = PropertyListDecoder()
        struct SchemaMarker: Decodable { let schemaVersion: Int? }
        let marker = try? decoder.decode(SchemaMarker.self, from: data)
        guard marker?.schemaVersion == Self.currentSchemaVersion else {
            throw VPhoneManifestError.unsupportedSchema(path: url.path, found: marker?.schemaVersion)
        }
        try VPhoneRuntimeVersion.requireSchema2Reader()
        let manifest: VPhoneVirtualMachineManifest
        do {
            manifest = try decoder.decode(VPhoneVirtualMachineManifest.self, from: data)
        } catch {
            throw VPhoneManifestError.parseFailed(path: url.path)
        }
        try manifest.validateFileNames(configPath: url.path)
        return manifest
    }

    /// Save manifest to a plist file.
    ///
    /// Atomic, so a config.plist that is a symbolic link is replaced by a new
    /// file rather than written through to wherever it points.
    public func write(to url: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml

        do {
            let data = try encoder.encode(self)
            try data.write(to: url, options: .atomic)
        } catch {
            throw VPhoneManifestError.writeFailed(path: url.path)
        }
    }

    // MARK: - File Names

    /// Whether `name` is one plain entry in a directory: not empty, not `.` or
    /// `..`, no `/`, no NUL, and within NAME_MAX bytes.
    public static func isPlainFileName(_ name: String) -> Bool {
        !name.isEmpty
            && name != "."
            && name != ".."
            && !name.contains("/")
            && !name.contains("\0")
            && name.utf8.count <= 255
    }

    /// The bundle files this manifest names, keyed by their plist field.
    public var bundleFileNames: [(field: String, name: String)] {
        var names = [
            (field: "diskImage", name: diskImage),
            (field: "nvramStorage", name: nvramStorage),
            (field: "sepStorage", name: sepStorage),
        ]
        if let romImages {
            names.append((field: "romImages.avpBooter", name: romImages.avpBooter))
            names.append((field: "romImages.avpSEPBooter", name: romImages.avpSEPBooter))
        }
        return names
    }

    /// Every file the manifest names must sit directly in the VM folder. An
    /// imported config.plist is untrusted, and vphone-hv overwrites the NVRAM
    /// file and attaches the disk read-write, so a `../` name would reach any
    /// file the user can write.
    ///
    /// A machine with a remote disk keeps NVRAM and SEP storage in
    /// `MachineState/` instead, and has no disk name to check.
    func validateFileNames(configPath: String) throws {
        for (field, name) in bundleFileNames {
            let isValid: Bool = switch field {
            case "diskImage" where hasRemoteDisk:
                (try? VPhoneRemoteDisk.validate(url: name)) != nil
            case "nvramStorage" where hasRemoteDisk, "sepStorage" where hasRemoteDisk:
                Self.isStateFileName(name)
            default:
                Self.isPlainFileName(name)
            }
            guard isValid else {
                throw VPhoneManifestError.invalidPath(path: configPath, field: field)
            }
        }
        // Left over from a remote disk, or edited by hand: which disk is
        // meant is not for a launch to guess.
        guard hasRemoteDisk || remoteDisk == nil else {
            throw VPhoneManifestError.invalidPath(path: configPath, field: "diskImage (it has remoteDisk settings)")
        }
    }

    /// `MachineState/` and one plain name.
    static func isStateFileName(_ name: String) -> Bool {
        let prefix = VPhoneMachineState.directoryName + "/"
        return name.hasPrefix(prefix) && isPlainFileName(String(name.dropFirst(prefix.count)))
    }

    // MARK: - Convenience

    /// Resolve a manifest file name to its URL directly inside the VM directory.
    ///
    /// `load(from:)` already rejects names that are not plain; this refuses
    /// them again so no caller can reach outside the bundle with a manifest
    /// built some other way. A name in `MachineState/` resolves inside it; the
    /// URL of a remote disk is refused.
    public func resolve(path: String, in vmDirectory: URL) throws -> URL {
        let configPath = vmDirectory.appendingPathComponent("config.plist").path
        let isStateFile = Self.isStateFileName(path)
        guard isStateFile || Self.isPlainFileName(path) else {
            throw VPhoneManifestError.invalidPath(path: configPath, field: "file name \"\(path)\"")
        }
        let url = vmDirectory.appendingPathComponent(path, isDirectory: false)
        let parent = isStateFile ? VPhoneMachineState.directory(in: vmDirectory) : vmDirectory
        guard url.deletingLastPathComponent().standardizedFileURL.path == parent.standardizedFileURL.path else {
            throw VPhoneManifestError.invalidPath(path: configPath, field: "file name \"\(path)\"")
        }
        return url
    }

    // MARK: - Bundle Files

    /// What `lstat` finds at a VM file's path. A symbolic link is never
    /// followed, so it counts as `.other`.
    public enum FileKind: Sendable {
        case missing
        case regularFile
        case other
    }

    public static func fileKind(at url: URL) -> FileKind {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            return errno == ENOENT ? .missing : .other
        }
        return info.st_mode & S_IFMT == S_IFREG ? .regularFile : .other
    }

    /// Throws unless the entry at `url` is missing or a regular file, and
    /// returns whether it exists. Checked before a VM file is handed to the
    /// VM process, which opens, creates and overwrites through symbolic links.
    @discardableResult
    public static func requireRegularFileIfPresent(at url: URL) throws -> Bool {
        switch fileKind(at: url) {
        case .missing: false
        case .regularFile: true
        case .other: throw VPhoneManifestError.notRegularFile(path: url.path)
        }
    }

    // MARK: - Editing

    public func updating(
        cpuCount: UInt? = nil,
        memorySize: UInt64? = nil,
        minimumMemorySize: UInt64?? = nil,
        machineIdentifier: Data? = nil,
        networkConfig: NetworkConfig? = nil,
        hardwareKeyboardEnabled: Bool? = nil,
        unlocksAtStartup: Bool? = nil,
        syncsHostLocation: Bool? = nil,
        holdsDeveloperTunnel: Bool? = nil,
        hardwareBluetooth: Bool? = nil,
        bluetoothCapture: Bool? = nil,
        cameraSources: [VPhoneCameraSource]? = nil,
    ) -> VPhoneVirtualMachineManifest {
        VPhoneVirtualMachineManifest(
            platformType: platformType,
            platformFusing: platformFusing,
            machineIdentifier: machineIdentifier ?? self.machineIdentifier,
            cpuCount: cpuCount ?? self.cpuCount,
            memorySize: memorySize ?? self.memorySize,
            minimumMemorySize: minimumMemorySize ?? self.minimumMemorySize,
            screenConfig: screenConfig,
            networkConfig: networkConfig ?? self.networkConfig,
            diskImage: diskImage,
            nvramStorage: nvramStorage,
            romImages: romImages,
            sepStorage: sepStorage,
            guestProductType: guestProductType,
            hardwareKeyboardEnabled: hardwareKeyboardEnabled ?? self.hardwareKeyboardEnabled,
            unlocksAtStartup: unlocksAtStartup ?? self.unlocksAtStartup,
            syncsHostLocation: syncsHostLocation ?? self.syncsHostLocation,
            holdsDeveloperTunnel: holdsDeveloperTunnel ?? self.holdsDeveloperTunnel,
            hardwareBluetooth: hardwareBluetooth ?? self.hardwareBluetooth,
            bluetoothCapture: bluetoothCapture ?? self.bluetoothCapture,
            cameraSources: cameraSources ?? self.cameraSources,
            remoteDisk: remoteDisk,
        )
    }

    /// This manifest on a remote disk, with its state files at other names.
    func updating(
        diskImage: String,
        remoteDisk: RemoteDiskOptions,
        nvramStorage: String,
        sepStorage: String,
    ) -> VPhoneVirtualMachineManifest {
        VPhoneVirtualMachineManifest(
            platformType: platformType,
            platformFusing: platformFusing,
            machineIdentifier: machineIdentifier,
            cpuCount: cpuCount,
            memorySize: memorySize,
            minimumMemorySize: minimumMemorySize,
            screenConfig: screenConfig,
            networkConfig: networkConfig,
            diskImage: diskImage,
            nvramStorage: nvramStorage,
            romImages: romImages,
            sepStorage: sepStorage,
            guestProductType: guestProductType,
            hardwareKeyboardEnabled: hardwareKeyboardEnabled,
            unlocksAtStartup: unlocksAtStartup,
            syncsHostLocation: syncsHostLocation,
            holdsDeveloperTunnel: holdsDeveloperTunnel,
            hardwareBluetooth: hardwareBluetooth,
            bluetoothCapture: bluetoothCapture,
            cameraSources: cameraSources,
            remoteDisk: remoteDisk,
        )
    }

    /// This manifest with other ROM file names.
    public func updating(romImages: ROMImages) -> VPhoneVirtualMachineManifest {
        VPhoneVirtualMachineManifest(
            platformType: platformType,
            platformFusing: platformFusing,
            machineIdentifier: machineIdentifier,
            cpuCount: cpuCount,
            memorySize: memorySize,
            minimumMemorySize: minimumMemorySize,
            screenConfig: screenConfig,
            networkConfig: networkConfig,
            diskImage: diskImage,
            nvramStorage: nvramStorage,
            romImages: romImages,
            sepStorage: sepStorage,
            guestProductType: guestProductType,
            hardwareKeyboardEnabled: hardwareKeyboardEnabled,
            unlocksAtStartup: unlocksAtStartup,
            syncsHostLocation: syncsHostLocation,
            holdsDeveloperTunnel: holdsDeveloperTunnel,
            hardwareBluetooth: hardwareBluetooth,
            bluetoothCapture: bluetoothCapture,
            cameraSources: cameraSources,
            remoteDisk: remoteDisk,
        )
    }

    /// This manifest for a guest running `device`'s OS: its product type and
    /// its display. An iPhone17,3 guest records no product type, so its
    /// configuration stays readable by bundles that predate iPad guests.
    public func updating(guestDevice device: VPhoneGuestDevice) -> VPhoneVirtualMachineManifest {
        VPhoneVirtualMachineManifest(
            platformType: platformType,
            platformFusing: platformFusing,
            machineIdentifier: machineIdentifier,
            cpuCount: cpuCount,
            memorySize: memorySize,
            minimumMemorySize: minimumMemorySize,
            screenConfig: device.screen,
            networkConfig: networkConfig,
            diskImage: diskImage,
            nvramStorage: nvramStorage,
            romImages: romImages,
            sepStorage: sepStorage,
            guestProductType: device == .default ? nil : device.productType,
            hardwareKeyboardEnabled: hardwareKeyboardEnabled,
            unlocksAtStartup: unlocksAtStartup,
            syncsHostLocation: syncsHostLocation,
            holdsDeveloperTunnel: holdsDeveloperTunnel,
            hardwareBluetooth: hardwareBluetooth,
            bluetoothCapture: bluetoothCapture,
            cameraSources: cameraSources,
            remoteDisk: remoteDisk,
        )
    }
}

// MARK: - Elastic Balloon Watermarks

/// Adaptive closed-loop thresholds and step sizes for the VirtIO memory balloon
/// controller, scaled to the guest's current active target memory so small
/// 1.5-4 GiB guests settle cleanly at their floor without oscillating while
/// 6-8 GiB+ guests keep the original headroom margins.
public struct VPhoneBalloonWatermarks: Sendable, Equatable {
    public let criticalThresholdBytes: UInt64
    public let urgentDriftThresholdBytes: UInt64
    public let burstThresholdBytes: UInt64
    public let pressureReclaimThresholdBytes: UInt64
    public let settleReclaimThresholdBytes: UInt64

    public let criticalStepBytes: UInt64
    public let burstStepBytes: UInt64
    public let pressureStepBytes: UInt64
    public let reclaimStepBytes: UInt64

    public init(targetGuestMemoryBytes: UInt64, maxMemoryBytes: UInt64) {
        let mib: UInt64 = 1024 * 1024
        let smallTarget = targetGuestMemoryBytes <= 3072 * mib

        criticalStepBytes = (smallTarget ? 512 : 1024) * mib
        burstStepBytes = (smallTarget ? 256 : 512) * mib
        pressureStepBytes = (smallTarget ? 256 : 512) * mib
        reclaimStepBytes = (smallTarget ? 128 : 256) * mib

        criticalThresholdBytes = Self.clamp(
            (targetGuestMemoryBytes * 10) / 100,
            min: 192 * mib,
            max: 640 * mib,
        )
        urgentDriftThresholdBytes = Self.clamp(
            (targetGuestMemoryBytes * 14) / 100,
            min: 256 * mib,
            max: 896 * mib,
        )
        burstThresholdBytes = Self.clamp(
            (targetGuestMemoryBytes * 18) / 100,
            min: 320 * mib,
            max: 1152 * mib,
        )

        // Hysteresis margin absorbs integer-percent `kern.memorystatus_level`
        // quantization (1% of `maxMemoryBytes`) so reclaiming one step never
        // drops available RAM back into the burst-relief band.
        let hysteresisMarginBytes = Self.clamp(
            maxMemoryBytes / 32,
            min: 128 * mib,
            max: 256 * mib,
        )
        pressureReclaimThresholdBytes = burstThresholdBytes + pressureStepBytes + 128 * mib
        settleReclaimThresholdBytes = burstThresholdBytes + reclaimStepBytes + hysteresisMarginBytes
    }

    private static func clamp(_ value: UInt64, min lower: UInt64, max upper: UInt64) -> UInt64 {
        Swift.min(Swift.max(value, lower), upper)
    }

    /// Returns whether the host balloon controller needs periodic guest
    /// `memory.pressure` polling. When false (no elastic floor, normal host
    /// pressure, and zero inflated pages), the controller stays purely
    /// event-driven with zero idle VSOCK wakeups.
    public static func shouldPollGuestPressure(
        driverReady: Bool,
        autoMode: Bool,
        hostPressureActive: Bool,
        inflatedPages16K: Int,
        targetPFNs: UInt32,
        minimumFloorBytes: UInt64?,
        memorySizeBytes: UInt64,
    ) -> Bool {
        guard driverReady else { return false }
        if inflatedPages16K > 0 || targetPFNs > 0 { return true }
        guard autoMode else { return false }
        if hostPressureActive { return true }
        if let floor = minimumFloorBytes, floor < memorySizeBytes { return true }
        return false
    }
}
