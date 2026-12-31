import Foundation
import SystemConfiguration

// MARK: - Errors

public enum VPhoneNetworkingError: Error, Equatable {
    /// No mode realizes hostOnly.
    case hostOnlyUnsupported
    /// A field that must be a dotted IPv4 address is not one.
    case invalidAddress(field: String, value: String)
    case invalidPrefixLength(Int)
    /// The address is the subnet's network or broadcast address, or outside it.
    case addressNotAssignable(address: String, subnet: String)
    /// `nat` and `tunnel` hand out RFC 1918 space only.
    case addressNotPrivate(address: String, mode: String)
    case routerNotAssignable(router: String, subnet: String)
    case routerIsGuestAddress(String)
    case tooManyDNSServers(Int)
    /// `--gateway` or `--dns` was given while the address is left to DHCP.
    case settingWithoutAddress(String)
    case invalidMACAddress(String)
    case invalidPortForward(String)
    case duplicatePortForward(String)
    case portForwardNotFound(String)
    case portForwardUnsupported(mode: String)
    /// Not a usable mDNS host name label.
    case invalidLocalHostName(String)
    /// `intercept` / `interceptBlockQUIC` / `interceptUDP` / `interceptDNS` set outside tunnel mode.
    case interceptRequiresTunnel
    /// `interceptUDP` or `interceptDNS` set with no `intercept` proxy.
    case interceptUDPNeedsProxy
    /// `--intercept-dns` value that is not a dotted IPv4 address.
    case invalidInterceptDNS(String)
    /// A stored `interceptDNS` that is not a dotted IPv4 address.
    case invalidStoredInterceptDNS(String)
    /// `--intercept-udp` given together with `--no-intercept-udp`.
    case interceptUDPFlagsConflict
    /// `--intercept-dns` given together with `--no-intercept-dns`.
    case interceptDNSFlagsConflict
    case invalidHostLinkPort(String)
    case hostLinkUnsupported(mode: String)
    case hostLinkPortTaken(Int)
    case hostLinkNoAddress(subnet: String)
    case bridgeInterfaceRequired
}

extension VPhoneNetworkingError: CustomStringConvertible, LocalizedError {
    public var description: String {
        switch self {
        case .hostOnlyUnsupported:
            "Network mode 'hostOnly' is not supported. Use nat, tunnel, or none."
        case let .invalidAddress(field, value):
            "'\(value)' is not a valid IPv4 address for \(field). Use the dotted form, for example 192.168.70.10."
        case let .invalidPrefixLength(length):
            "Prefix length \(length) is not supported. Use a value from 8 to 30, for example /24."
        case let .addressNotAssignable(address, subnet):
            "\(address) cannot be given to the guest on \(subnet): it is outside the subnet, or its network or broadcast address."
        case let .addressNotPrivate(address, mode):
            "\(address) is not a private address. \(mode) mode hands out 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16 only."
        case let .routerNotAssignable(router, subnet):
            "Gateway \(router) is not a usable address on \(subnet)."
        case let .routerIsGuestAddress(address):
            "The gateway and the guest cannot both be \(address)."
        case let .tooManyDNSServers(count):
            "\(count) DNS servers is more than the guest takes. Give at most 4."
        case let .settingWithoutAddress(option):
            "\(option) needs a fixed address. Set one with --ip, for example --ip 192.168.127.50/24."
        case let .invalidMACAddress(value):
            "'\(value)' is not a usable MAC address. Use aa:bb:cc:dd:ee:ff with the multicast bit clear, or 'random'."
        case let .invalidPortForward(value):
            "'\(value)' is not a valid port forward. Use [tcp|udp:][host-address:]host-port:guest-port, for example tcp:8022:22."
        case let .duplicatePortForward(value):
            "Host port \(value) is forwarded more than once."
        case let .portForwardNotFound(value):
            "No port forward matches '\(value)'. Name it as listed by vm info, or by its host port."
        case let .portForwardUnsupported(mode):
            "Port forwarding works in nat and tunnel modes, not \(mode). Remove the forwards with --clear-forwards, or choose nat or tunnel."
        case let .invalidLocalHostName(name):
            "'\(name)' cannot be an mDNS name. Use 1 to 63 letters, digits and hyphens, not starting or ending with a hyphen, or 'on' for the VM's own name."
        case .interceptRequiresTunnel:
            "interception requires tunnel mode; set --network tunnel"
        case .interceptUDPNeedsProxy:
            "--intercept-udp and --intercept-dns require --intercept <proxy>; set one first"
        case let .invalidInterceptDNS(value):
            "--intercept-dns: '\(value)' is not a dotted IPv4 address; use e.g. 1.1.1.1"
        case let .invalidStoredInterceptDNS(value):
            "manifest interceptDNS: '\(value)' is not a dotted IPv4 address; fix it with vm config --intercept-dns or --no-intercept-dns"
        case .interceptUDPFlagsConflict:
            "--intercept-udp and --no-intercept-udp cannot be combined."
        case .interceptDNSFlagsConflict:
            "--intercept-dns and --no-intercept-dns cannot be combined."
        case let .invalidHostLinkPort(value):
            "'\(value)' is not a host link port. Use a TCP port from 1 to 65535, or off."
        case let .hostLinkUnsupported(mode):
            "The host link works in nat and tunnel modes, not \(mode). Turn it off with --host-link off, or choose nat or tunnel."
        case let .hostLinkPortTaken(port):
            "Host port \(port) cannot be both the host link's and a TCP forward's on 127.0.0.1."
        case let .hostLinkNoAddress(subnet):
            "\(subnet) has no address for this Mac beside the gateway and the guest. Use a prefix length of 29 or less."
        case .bridgeInterfaceRequired:
            "Bridged mode needs a host interface. Pass --bridge-interface, for example en0."
        }
    }

    public var errorDescription: String? {
        description
    }
}

// MARK: - Guest IPv4

/// What vphoned should leave the guest's `en0` configured as.
public enum VPhoneGuestIPv4Setting: Equatable, Sendable, CustomStringConvertible {
    /// DHCP. Only undoes a manual configuration vphoned set itself; one the
    /// user made inside the guest is left alone.
    case dhcp
    case manual(address: VPhoneIPv4Address, subnet: VPhoneIPv4Subnet, router: VPhoneIPv4Address, dns: [VPhoneIPv4Address])

    /// The parameters of vphoned's `network.ipv4.set`.
    public var parameters: [String: Any] {
        switch self {
        case .dhcp:
            ["method": "dhcp"]
        case let .manual(address, subnet, router, dns):
            [
                "method": "manual",
                "address": address.description,
                "subnet_mask": subnet.mask.description,
                "router": router.description,
                "dns": dns.map(\.description),
            ]
        }
    }

    public var description: String {
        switch self {
        case .dhcp:
            "dhcp"
        case let .manual(address, subnet, router, dns):
            "\(address)/\(subnet.prefixLength) via \(router) dns \(dns.map(\.description).joined(separator: ","))"
        }
    }
}

// MARK: - Plan

/// Everything boot needs to build the guest's network, decided from the
/// manifest without starting anything so it can be tested.
public struct VPhoneNetworkPlan: Equatable, Sendable {
    public typealias PortForward = VPhoneVirtualMachineManifest.NetworkConfig.PortForward

    public enum Attachment: Equatable, Sendable {
        case none
        /// `nat`: the userspace network `VPhoneNetworking.userspaceConfiguration`
        /// describes, without interception.
        case sharedNAT
        case tunnel(VPhoneUserspaceNetworkConfiguration)
        /// Guest frames go to a root vmnet relay on this host interface.
        case bridged(interface: String)
    }

    public let attachment: Attachment
    /// Nil leaves the MAC to the VM process, which generates one.
    public let macAddress: VPhoneMACAddress?
    /// Nil when there is no NIC to configure.
    public let guestIPv4: VPhoneGuestIPv4Setting?
    public let portForwards: [PortForward]
    /// The guest's mDNS name, without `.local`; nil leaves the guest's own.
    /// The guest announces it on its own network inside `vphone-hv`, which
    /// the Mac does not join, so the name does not resolve on the Mac.
    public let localHostName: String?
    /// Whether vphoned registers this Mac's `.local` name with the guest's
    /// mDNSResponder, pointing at `macAddressForGuest`.
    public let resolvesMacName: Bool
    /// Whether this guest and other VMs on the same subnet reach each other
    /// over the userspace L2 peer switch.
    public let reachesPeers: Bool
    /// The address the guest reaches this Mac at: the gateway, which carries
    /// it to the Mac's loopback. Nil without a NIC.
    public let macAddressForGuest: VPhoneIPv4Address?
    /// Where forwarded ports go in `nat`: the fixed address, or nil to use
    /// whatever the guest reports. In `tunnel` the guest's lease.
    public let forwardingAddress: VPhoneIPv4Address?
    /// This Mac's own port on the guest network, or nil.
    public let hostLink: HostLink?

    /// A virtual USB network adapter `vphone-hv` offers a USB/IP client on
    /// 127.0.0.1:`port`. Plugged into macOS, it puts the Mac on the guest's
    /// subnet at `macAddress`, which a switch in `vphone-hv` hands out by DHCP
    /// as `serverAddress`, the gateway. The answer names no router and no DNS
    /// server, so the Mac keeps its own default route and resolvers.
    public struct HostLink: Equatable, Sendable {
        public let port: UInt16
        public let macAddress: VPhoneIPv4Address
        public let serverAddress: VPhoneIPv4Address
        public let prefixLength: Int
    }
}

// MARK: - Edits

/// A partial change to a `NetworkConfig`, as `vm config` and Launchpad make
/// it. Nil fields are left as they are.
public struct VPhoneNetworkEdit: Equatable, Sendable {
    public typealias NetworkMode = VPhoneVirtualMachineManifest.NetworkConfig.NetworkMode
    public typealias PortForward = VPhoneVirtualMachineManifest.NetworkConfig.PortForward

    public enum MACChange: Equatable, Sendable {
        /// Clear it; the next boot generates and saves a new one.
        case automatic
        /// Generate a new one now.
        case random
        case fixed(String)
    }

    public enum AddressChange: Equatable, Sendable {
        case dhcp
        case fixed(address: String, prefixLength: Int)
    }

    public var mode: NetworkMode?
    public var mac: MACChange?
    public var address: AddressChange?
    /// `.some(nil)` returns the gateway to its default.
    public var router: String??
    /// `.some(nil)` returns DNS to its default.
    public var dns: [String]??
    /// `.some(nil)` stops managing the guest's mDNS name.
    public var localHostName: String??
    /// Turn the guest's local record for the Mac's name on or off.
    public var resolvesMacName: Bool?
    /// Let this guest reach other machines on the same subnet, or isolate it.
    public var reachesPeers: Bool?
    /// `.some(nil)` clears interception; `.some("host:port")` sets it. The
    /// string's grammar is the CLI's to validate.
    public var intercept: String??
    /// Turn QUIC blocking on or off; nil leaves it.
    public var interceptBlockQUIC: Bool?
    /// Carry non-gateway guest UDP through the proxy; nil leaves it.
    public var interceptUDP: Bool?
    /// `.some(nil)` stops proxying guest DNS; `.some("a.b.c.d")` sets the
    /// resolver the proxy carries it to.
    public var interceptDNS: String??
    /// `.some(nil)` turns the host link off; `.some(port)` turns it on.
    public var hostLinkPort: Int??
    /// `.some(nil)` clears the stored interface; `.some(name)` sets it.
    public var bridgeInterface: String??
    public var addForwards: [PortForward]
    /// Forwards to drop, named as `vm info` lists them or by host port.
    public var removeForwards: [String]
    public var clearForwards: Bool

    public init(
        mode: NetworkMode? = nil,
        mac: MACChange? = nil,
        address: AddressChange? = nil,
        router: String?? = nil,
        dns: [String]?? = nil,
        localHostName: String?? = nil,
        resolvesMacName: Bool? = nil,
        reachesPeers: Bool? = nil,
        intercept: String?? = nil,
        interceptBlockQUIC: Bool? = nil,
        interceptUDP: Bool? = nil,
        interceptDNS: String?? = nil,
        hostLinkPort: Int?? = nil,
        bridgeInterface: String?? = nil,
        addForwards: [PortForward] = [],
        removeForwards: [String] = [],
        clearForwards: Bool = false,
    ) {
        self.mode = mode
        self.mac = mac
        self.address = address
        self.router = router
        self.dns = dns
        self.localHostName = localHostName
        self.resolvesMacName = resolvesMacName
        self.reachesPeers = reachesPeers
        self.intercept = intercept
        self.interceptBlockQUIC = interceptBlockQUIC
        self.interceptUDP = interceptUDP
        self.interceptDNS = interceptDNS
        self.hostLinkPort = hostLinkPort
        self.bridgeInterface = bridgeInterface
        self.addForwards = addForwards
        self.removeForwards = removeForwards
        self.clearForwards = clearForwards
    }

    public var isEmpty: Bool {
        self == VPhoneNetworkEdit()
    }
}

// MARK: - Networking helpers

/// Host-side helpers for validating and realizing a VM's `NetworkConfig`.
/// Shared between config-time editing (`VPhoneBundleOperations.updateConfig`)
/// and boot so both agree on validation.
public enum VPhoneNetworking {
    /// Reject `--intercept-udp`/`--no-intercept-udp` and
    /// `--intercept-dns`/`--no-intercept-dns` given together.
    public static func validateInterceptFlagPairs(
        interceptUDP: Bool, noInterceptUDP: Bool, interceptDNS: String?, noInterceptDNS: Bool,
    ) throws {
        if interceptUDP, noInterceptUDP {
            throw VPhoneNetworkingError.interceptUDPFlagsConflict
        }
        if interceptDNS != nil, noInterceptDNS {
            throw VPhoneNetworkingError.interceptDNSFlagsConflict
        }
    }

    public typealias NetworkConfig = VPhoneVirtualMachineManifest.NetworkConfig
    public typealias NetworkMode = NetworkConfig.NetworkMode
    public typealias IPv4Config = NetworkConfig.IPv4Config
    public typealias PortForward = NetworkConfig.PortForward

    /// More than iOS keeps, and more than one DHCP option carries comfortably.
    static let maximumDNSServers = 4

    // MARK: - Parsing

    /// `192.168.70.10/24`, or a bare address, which means /24.
    public static func parseAddress(_ text: String) throws -> (address: String, prefixLength: Int) {
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 2, let address = parts.first.flatMap({ VPhoneIPv4Address(dotted: String($0)) }) else {
            throw VPhoneNetworkingError.invalidAddress(field: "--ip", value: text)
        }
        guard parts.count == 2 else { return (address.description, 24) }
        guard let length = Int(parts[1]) else {
            throw VPhoneNetworkingError.invalidAddress(field: "--ip", value: text)
        }
        return (address.description, length)
    }

    /// `[tcp|udp:][host-address:]host-port:guest-port`.
    public static func parsePortForward(_ text: String) throws -> PortForward {
        var parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        var transport = PortForward.TransportProtocol.tcp
        if let first = parts.first, let named = PortForward.TransportProtocol(rawValue: first.lowercased()) {
            transport = named
            parts.removeFirst()
        }
        var hostAddress: String?
        if parts.count == 3 {
            guard let address = VPhoneIPv4Address(dotted: parts[0]) else {
                throw VPhoneNetworkingError.invalidPortForward(text)
            }
            hostAddress = address.description
            parts.removeFirst()
        }
        guard parts.count == 2,
              let hostPort = Int(parts[0]), (1 ... 65535).contains(hostPort),
              let guestPort = Int(parts[1]), (1 ... 65535).contains(guestPort)
        else {
            throw VPhoneNetworkingError.invalidPortForward(text)
        }
        return PortForward(transport: transport, hostAddress: hostAddress, hostPort: hostPort, guestPort: guestPort)
    }

    /// The canonical spelling of a MAC, or an error naming the value.
    public static func normalizeMACAddress(_ text: String) throws -> String {
        guard let mac = VPhoneMACAddress(string: text), mac.isUnicast, !mac.isZero, mac != .gateway else {
            throw VPhoneNetworkingError.invalidMACAddress(text)
        }
        return mac.description
    }

    // MARK: - mDNS names

    /// The mDNS name `--mdns on` gives a VM: its name with everything but
    /// letters and digits turned into hyphens, as a DNS label allows.
    public static func localHostName(forVMName name: String) -> String {
        var label = ""
        for scalar in name.unicodeScalars {
            let allowed = scalar.isASCII && CharacterSet.alphanumerics.contains(scalar)
            if allowed {
                label.unicodeScalars.append(scalar)
            } else if !label.hasSuffix("-") {
                label += "-"
            }
        }
        label = String(label.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(63))
        label = label.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return label.isEmpty ? "vphone" : label
    }

    /// `name`, if it is one DNS label: 1 to 63 letters, digits and hyphens,
    /// with no hyphen at either end. A trailing `.local` is dropped.
    public static func validLocalHostName(_ name: String) throws -> String {
        let label = name.lowercased().hasSuffix(".local") ? String(name.dropLast(6)) : name
        let allowed = label.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }
        guard (1 ... 63).contains(label.count), allowed, !label.hasPrefix("-"), !label.hasSuffix("-") else {
            throw VPhoneNetworkingError.invalidLocalHostName(name)
        }
        return label
    }

    // MARK: - The Mac's name in the guest

    /// A name vphoned has the guest resolve locally (`GuestStaticNames`).
    public struct StaticName: Equatable, Sendable {
        public let address: VPhoneIPv4Address
        public let names: [String]

        /// As vphoned's `network.static_names.set` takes it.
        public var parameters: [String: Any] {
            ["address": address.description, "names": names]
        }
    }

    /// This Mac's mDNS name, as `scutil --get LocalHostName` prints it.
    public static func macLocalHostName() -> String? {
        SCDynamicStoreCopyLocalHostName(nil) as String?
    }

    /// The names vphoned should have the guest resolve locally: this Mac's
    /// `<LocalHostName>.local` at the address the guest reaches it at. Empty
    /// when the plan does not resolve the Mac's name or no address is known,
    /// which withdraws them.
    ///
    /// Over mDNS alone an IPv4 lookup of the Mac's name can fail: the guest
    /// also hears the Mac on the virtual iPhone's USB link, where the Mac has
    /// no IPv4 address and answers "no such record", and the fastest answer
    /// wins. See Research/Host/network_fixed_address.md.
    public static func macStaticNames(plan: VPhoneNetworkPlan, macName: String?) -> [StaticName] {
        guard plan.resolvesMacName, let macName, !macName.isEmpty,
              let address = plan.macAddressForGuest
        else { return [] }
        return [StaticName(address: address, names: ["\(macName).local"])]
    }

    // MARK: - Editing

    /// Merge partial edits onto an existing config, validating the result.
    /// A nil field of `edit` leaves that field unchanged.
    public static func merge(into current: NetworkConfig, edit: VPhoneNetworkEdit) throws -> NetworkConfig {
        let newMode = edit.mode ?? current.mode
        if newMode == .hostOnly {
            throw VPhoneNetworkingError.hostOnlyUnsupported
        }

        let mac: String = switch edit.mac {
        case nil: current.macAddress
        case .automatic: ""
        case .random: VPhoneMACAddress.randomLocallyAdministered().description
        case let .fixed(value): try normalizeMACAddress(value)
        }

        var ipv4 = current.ipv4
        switch edit.address {
        case nil:
            break
        case .dhcp:
            ipv4 = nil
        case let .fixed(address, prefixLength):
            // A gateway or resolver chosen for the old subnet means nothing on
            // a new one, so they follow the address only while it stays put.
            let sameSubnet = ipv4.map { old in
                old.prefixLength == prefixLength
                    && subnet(of: old.address, prefixLength) == subnet(of: address, prefixLength)
            } ?? false
            ipv4 = IPv4Config(
                address: address,
                prefixLength: prefixLength,
                router: sameSubnet ? ipv4?.router : nil,
                dns: sameSubnet ? ipv4?.dns : nil,
            )
        }
        // Returning either to its default (`auto`) changes nothing without a
        // fixed address; naming one needs the address.
        if let router = edit.router {
            if let base = ipv4 {
                ipv4 = IPv4Config(address: base.address, prefixLength: base.prefixLength, router: router, dns: base.dns)
            } else if router != nil {
                throw VPhoneNetworkingError.settingWithoutAddress("--gateway")
            }
        }
        if let dns = edit.dns {
            let servers = dns.flatMap { $0.isEmpty ? nil : $0 }
            if let base = ipv4 {
                ipv4 = IPv4Config(address: base.address, prefixLength: base.prefixLength, router: base.router, dns: servers)
            } else if servers != nil {
                throw VPhoneNetworkingError.settingWithoutAddress("--dns")
            }
        }

        var forwards = edit.clearForwards ? [] : current.portForwards ?? []
        for name in edit.removeForwards {
            let before = forwards.count
            forwards.removeAll { forward in
                forward.description == name
                    || String(forward.hostPort) == name
                    || name == "\(forward.transport.rawValue):\(forward.hostPort)"
                    || (try? parsePortForward(name)) == forward
            }
            if forwards.count == before {
                throw VPhoneNetworkingError.portForwardNotFound(name)
            }
        }
        // Asking again for a forward that is already there changes nothing.
        for forward in edit.addForwards where !forwards.contains(forward) {
            forwards.append(forward)
        }

        // Interception's edit-path rules live in one place,
        // shared with `vm config`: a malformed `--intercept` is rejected
        // (redacted), setting it outside tunnel mode is rejected, and leaving
        // tunnel mode auto-clears a prior setting rather than failing validate.
        let interceptEdit = try resolveInterceptEdit(current: current, edit: edit, newMode: newMode)

        let merged = try NetworkConfig(
            mode: newMode,
            macAddress: mac,
            ipv4: ipv4,
            portForwards: forwards.isEmpty ? nil : forwards,
            localHostName: edit.localHostName.map { try $0.map(validLocalHostName) } ?? current.localHostName,
            // On is the default, so it is stored as an absent key.
            resolvesMacName: edit.resolvesMacName.map { $0 ? nil : false } ?? current.resolvesMacName,
            reachesPeers: edit.reachesPeers.map { $0 ? nil : false } ?? current.reachesPeers,
            intercept: interceptEdit.intercept,
            interceptBlockQUIC: interceptEdit.interceptBlockQUIC ? true : nil,
            interceptUDP: interceptEdit.interceptUDP ? true : nil,
            interceptDNS: interceptEdit.interceptDNS,
            hostLinkPort: edit.hostLinkPort ?? current.hostLinkPort,
            bridgeInterface: {
                let value = edit.bridgeInterface ?? current.bridgeInterface
                return newMode == .bridged ? value : nil
            }(),
        )
        try validate(merged)
        return merged
    }

    /// The outcome of resolving a `vm config` edit's interception fields: the
    /// `intercept`/`interceptBlockQUIC` to store, plus the stderr signals the
    /// CLI emits (`proxyingDisabled` → `proxying disabled (requires tunnel
    /// mode)`; `plaintextCredentialWarning` → the Secret-policy warning;
    /// `takesEffectNextStart` → an intercept field changed, so it applies from
    /// the next VM start).
    public struct InterceptResolution: Equatable, Sendable {
        public var intercept: String?
        public var interceptBlockQUIC: Bool
        public var interceptUDP: Bool
        public var interceptDNS: String?
        public var proxyingDisabled: Bool
        public var plaintextCredentialWarning: Bool
        public var takesEffectNextStart: Bool

        public init(
            intercept: String?,
            interceptBlockQUIC: Bool,
            interceptUDP: Bool = false,
            interceptDNS: String? = nil,
            proxyingDisabled: Bool,
            plaintextCredentialWarning: Bool,
            takesEffectNextStart: Bool = false,
        ) {
            self.intercept = intercept
            self.interceptBlockQUIC = interceptBlockQUIC
            self.interceptUDP = interceptUDP
            self.interceptDNS = interceptDNS
            self.proxyingDisabled = proxyingDisabled
            self.plaintextCredentialWarning = plaintextCredentialWarning
            self.takesEffectNextStart = takesEffectNextStart
        }
    }

    /// The Secret-policy warning `vm config` prints on stderr when
    /// `--intercept` carries a literal password: it names both exposures (the
    /// command line, and the manifest on disk) and the safer `${env:NAME}` form.
    public static let plaintextInterceptPasswordWarning =
        "warning: the proxy password is on this command line (visible to ps and shell history) "
            + "and is stored in plaintext in the VM manifest on disk. "
            + "Use a single-quoted '${env:NAME}' password so it is read from the environment at VM start instead."

    /// Resolve an edit's interception fields against the current config and the
    /// resulting network mode — the single owner of the edit-path
    /// rules, shared by `merge` and `vm config` so both agree. A nil
    /// `edit.intercept`/`edit.interceptBlockQUIC` leaves that field as it is.
    ///
    /// Throws the already-redacted `InterceptParseError` when a freshly-set
    /// `--intercept` fails the grammar (the same guard `plan()` uses), and
    /// `interceptRequiresTunnel` when interception is actively set outside
    /// tunnel mode. Leaving tunnel mode while a prior intercept/QUIC setting is
    /// in place (with none being set now) clears both and signals
    /// `proxyingDisabled` instead of rejecting.
    public static func resolveInterceptEdit(
        current: NetworkConfig,
        edit: VPhoneNetworkEdit,
        newMode: NetworkMode,
    ) throws -> InterceptResolution {
        // Validate a freshly-set endpoint and decide the plaintext-password
        // warning up front, with the edit path's own (redacted) usage error.
        var warning = false
        if case let .some(value?) = edit.intercept {
            let parsed = try NetworkConfig.parseInterceptEndpoint(value)
            warning = passwordIsPlaintext(parsed.password)
        }

        let settingIntercept: Bool
        if case .some(.some) = edit.intercept { settingIntercept = true } else { settingIntercept = false }
        let settingQUIC = edit.interceptBlockQUIC == true
        let settingUDP = edit.interceptUDP == true
        var settingDNS = false
        if case let .some(.some(value)) = edit.interceptDNS {
            guard VPhoneIPv4Address(dotted: value) != nil else {
                throw VPhoneNetworkingError.invalidInterceptDNS(value)
            }
            settingDNS = true
        }

        var intercept = edit.intercept ?? current.intercept
        var blockQUIC = edit.interceptBlockQUIC ?? current.blockQUIC
        var udp = edit.interceptUDP ?? current.udp
        var dns = edit.interceptDNS ?? current.interceptDNS
        var proxyingDisabled = false

        if newMode != .tunnel {
            if settingIntercept || settingQUIC || settingUDP || settingDNS {
                throw VPhoneNetworkingError.interceptRequiresTunnel
            }
            // A VM moved off tunnel keeps no interception: clear it rather than
            // leave a stale setting that would hard-fail at the next start.
            if intercept != nil || blockQUIC || udp || dns != nil {
                intercept = nil
                blockQUIC = false
                udp = false
                dns = nil
                proxyingDisabled = true
            }
        }
        if settingUDP || settingDNS, intercept == nil {
            throw VPhoneNetworkingError.interceptUDPNeedsProxy
        }
        // With no proxy there is nothing to carry UDP or DNS through.
        if intercept == nil {
            udp = false
            dns = nil
        }
        return InterceptResolution(
            intercept: intercept,
            interceptBlockQUIC: blockQUIC,
            interceptUDP: udp,
            interceptDNS: dns,
            proxyingDisabled: proxyingDisabled,
            plaintextCredentialWarning: warning,
            takesEffectNextStart: intercept != current.intercept || blockQUIC != current.blockQUIC
                || udp != current.udp || dns != current.interceptDNS,
        )
    }

    /// Whether a proxy `password` is a literal the Operator typed in the clear,
    /// rather than a single `${env:NAME}` indirection resolved at VM start. A
    /// nil or empty password carries no secret, so it never warns.
    static func passwordIsPlaintext(_ password: String?) -> Bool {
        guard let password, !password.isEmpty else { return false }
        guard password.hasPrefix("${env:"), password.hasSuffix("}") else { return true }
        let name = password.dropFirst(6).dropLast()
        return name.isEmpty || name.contains("{") || name.contains("}") || name.contains("$")
    }

    private static func subnet(of address: String, _ prefixLength: Int) -> VPhoneIPv4Subnet? {
        VPhoneIPv4Address(dotted: address).flatMap { VPhoneIPv4Subnet(containing: $0, prefixLength: prefixLength) }
    }

    // MARK: - Validation

    /// The guest's addressing once defaults are filled in.
    struct ResolvedIPv4: Equatable {
        let address: VPhoneIPv4Address
        let subnet: VPhoneIPv4Subnet
        let router: VPhoneIPv4Address
        /// Empty when none were configured, which each mode reads its own way.
        let dns: [VPhoneIPv4Address]
    }

    /// One line for `vm info` and the `vm config` summary: mode, then whatever
    /// is set beyond it. The intercept password is redacted. `block-quic` is
    /// shown whenever it is stored, with or without an intercept, because the
    /// UDP forwarder drops guest UDP/443 either way.
    public static func describe(_ net: NetworkConfig) -> String {
        var parts = [net.mode.rawValue]
        if !net.macAddress.isEmpty {
            parts.append("mac \(net.macAddress)")
        }
        if let ipv4 = net.ipv4 {
            var address = "ip \(ipv4.address)/\(ipv4.prefixLength)"
            if let router = ipv4.router {
                address += " gw \(router)"
            }
            if let dns = ipv4.dns, !dns.isEmpty {
                address += " dns \(dns.joined(separator: ","))"
            }
            parts.append(address)
        }
        if let forwards = net.portForwards, !forwards.isEmpty {
            parts.append("forward \(forwards.map(\.description).joined(separator: " "))")
        }
        if let name = net.localHostName {
            parts.append("mdns \(name).local")
        }
        if net.resolvesMacName == false {
            parts.append("mac-name off")
        }
        if (net.mode == .nat || net.mode == .tunnel), net.reachesPeers == false {
            parts.append("nat-peers off")
        }
        if let intercept = net.intercept {
            parts.append("intercept \(NetworkConfig.redactIntercept(intercept))")
        }
        if net.udp {
            parts.append("udp")
        }
        if let dns = net.interceptDNS {
            parts.append("dns \(dns)")
        }
        if net.blockQUIC {
            parts.append("block-quic")
        }
        if let port = net.hostLinkPort {
            parts.append("host-link 127.0.0.1:\(port)")
        }
        if net.mode == .bridged, let interface = net.bridgeInterface {
            parts.append("bridge \(interface)")
        }
        return parts.joined(separator: ", ")
    }

    public static func resolveBridgeInterface(requested: String?, current: String?) throws -> String {
        if let requested, !requested.isEmpty { return requested }
        if let current, !current.isEmpty { return current }
        if let fallback = VPhoneVmnetRelay.defaultInterface() { return fallback }
        throw VPhoneNetworkingError.bridgeInterfaceRequired
    }

    static func resolve(_ ipv4: IPv4Config, mode: NetworkMode) throws -> ResolvedIPv4 {
        guard let address = VPhoneIPv4Address(dotted: ipv4.address) else {
            throw VPhoneNetworkingError.invalidAddress(field: "the guest address", value: ipv4.address)
        }
        guard (8 ... 30).contains(ipv4.prefixLength),
              let subnet = VPhoneIPv4Subnet(containing: address, prefixLength: ipv4.prefixLength)
        else {
            throw VPhoneNetworkingError.invalidPrefixLength(ipv4.prefixLength)
        }
        guard subnet.isAssignable(address) else {
            throw VPhoneNetworkingError.addressNotAssignable(address: ipv4.address, subnet: subnet.description)
        }
        if mode == .nat || mode == .tunnel, !subnet.isPrivate {
            throw VPhoneNetworkingError.addressNotPrivate(address: ipv4.address, mode: mode.rawValue)
        }

        let router: VPhoneIPv4Address
        if let text = ipv4.router {
            guard let parsed = VPhoneIPv4Address(dotted: text) else {
                throw VPhoneNetworkingError.invalidAddress(field: "the gateway", value: text)
            }
            router = parsed
        } else {
            router = subnet.firstHost
        }
        guard subnet.isAssignable(router) else {
            throw VPhoneNetworkingError.routerNotAssignable(router: router.description, subnet: subnet.description)
        }
        guard router != address else {
            throw VPhoneNetworkingError.routerIsGuestAddress(address.description)
        }

        let dnsText = ipv4.dns ?? []
        guard dnsText.count <= maximumDNSServers else {
            throw VPhoneNetworkingError.tooManyDNSServers(dnsText.count)
        }
        let dns = try dnsText.map { text in
            guard let server = VPhoneIPv4Address(dotted: text) else {
                throw VPhoneNetworkingError.invalidAddress(field: "DNS", value: text)
            }
            return server
        }
        return ResolvedIPv4(address: address, subnet: subnet, router: router, dns: dns)
    }

    /// Throws when `cfg` cannot be realized. Runs when a config is edited and
    /// again at boot, because a hand-edited or imported `config.plist` reaches
    /// boot without going through an edit.
    public static func validate(_ cfg: NetworkConfig) throws {
        _ = try plan(cfg)
    }

    static func validatePortForwards(_ forwards: [PortForward], mode: NetworkMode) throws {
        guard !forwards.isEmpty else { return }
        // Mode none has no network to forward into, but keeps the configured
        // forwards (still validated below) so turning the network back on serves
        // them again.
        guard mode == .nat || mode == .tunnel || mode == .bridged || mode == .off else {
            throw VPhoneNetworkingError.portForwardUnsupported(mode: mode.rawValue)
        }
        var seen: [PortForward] = []
        for forward in forwards {
            guard (1 ... 65535).contains(forward.hostPort), (1 ... 65535).contains(forward.guestPort),
                  forward.hostAddress.map({ VPhoneIPv4Address(dotted: $0) != nil }) ?? true
            else {
                throw VPhoneNetworkingError.invalidPortForward(forward.description)
            }
            // Two listeners on one port clash when either takes every address.
            let clash = seen.contains { other in
                other.transport == forward.transport && other.hostPort == forward.hostPort
                    && (other.listenAddress == forward.listenAddress
                        || other.listenAddress == "0.0.0.0" || forward.listenAddress == "0.0.0.0")
            }
            if clash {
                throw VPhoneNetworkingError.duplicatePortForward("\(forward.transport.rawValue):\(forward.hostPort)")
            }
            seen.append(forward)
        }
    }

    /// Whether a guest of `cfg` joins the userspace L2 peer switch for its
    /// subnet. Enabled by default in `nat` and `tunnel` unless opted out.
    public static func reachesPeers(_ cfg: NetworkConfig) -> Bool {
        (cfg.mode == .nat || cfg.mode == .tunnel) && (cfg.reachesPeers ?? true)
    }

    // MARK: - Planning

    /// Decide how `cfg` is realized.
    ///
    /// Both modes with a NIC are a userspace network in the VM process
    /// (`userspaceConfiguration`), which serves a fixed address over its own
    /// DHCP. In `nat` vphoned also writes the address into the guest's
    /// network preferences (`guestIPv4`); `tunnel` leaves the guest on DHCP.
    public static func plan(
        _ cfg: NetworkConfig,
        vmName: String = "",
        vmID: String? = nil,
    ) throws -> VPhoneNetworkPlan {
        if cfg.mode == .hostOnly {
            throw VPhoneNetworkingError.hostOnlyUnsupported
        }
        if cfg.intercept != nil || cfg.blockQUIC || cfg.udp || cfg.interceptDNS != nil, cfg.mode != .tunnel {
            throw VPhoneNetworkingError.interceptRequiresTunnel
        }
        if cfg.udp || cfg.interceptDNS != nil, cfg.intercept == nil {
            throw VPhoneNetworkingError.interceptUDPNeedsProxy
        }
        let interceptDNS = try cfg.interceptDNS.map { raw -> VPhoneIPv4Address in
            guard let address = VPhoneIPv4Address(dotted: raw) else {
                throw VPhoneNetworkingError.invalidStoredInterceptDNS(raw)
            }
            return address
        }
        let mac: VPhoneMACAddress? = cfg.macAddress.isEmpty
            ? nil
            : try VPhoneMACAddress(string: normalizeMACAddress(cfg.macAddress))
        let resolved = try cfg.ipv4.map { try resolve($0, mode: cfg.mode) }
        let forwards = cfg.portForwards ?? []
        try validatePortForwards(forwards, mode: cfg.mode)
        let localHostName = try cfg.localHostName.map(validLocalHostName)
        let resolvesMacName = cfg.resolvesMacName ?? true
        let reachesPeers = Self.reachesPeers(cfg)
        try validateHostLinkPort(cfg.hostLinkPort, mode: cfg.mode, forwards: forwards)

        switch cfg.mode {
        case .hostOnly:
            throw VPhoneNetworkingError.hostOnlyUnsupported

        case .off:
            return VPhoneNetworkPlan(attachment: .none, macAddress: nil, guestIPv4: nil, portForwards: [], localHostName: localHostName,
                                     resolvesMacName: false, reachesPeers: false, macAddressForGuest: nil, forwardingAddress: nil, hostLink: nil)

        case .nat:
            let configuration = userspaceNetwork(resolved, mac: mac, reachesPeers: reachesPeers, vmName: vmName, vmID: vmID)
            let guestIPv4: VPhoneGuestIPv4Setting = resolved.map {
                .manual(address: $0.address, subnet: $0.subnet, router: $0.router, dns: $0.dns.isEmpty ? [$0.router] : $0.dns)
            } ?? .dhcp
            return VPhoneNetworkPlan(
                attachment: .sharedNAT, macAddress: mac, guestIPv4: guestIPv4,
                portForwards: forwards, localHostName: localHostName,
                resolvesMacName: resolvesMacName, reachesPeers: reachesPeers,
                macAddressForGuest: configuration.hostAddress, forwardingAddress: resolved?.address,
                hostLink: try hostLink(port: cfg.hostLinkPort, on: configuration),
            )

        case .bridged:
            let interface = try resolveBridgeInterface(requested: cfg.bridgeInterface, current: nil)
            let guestIPv4: VPhoneGuestIPv4Setting = resolved.map {
                .manual(address: $0.address, subnet: $0.subnet, router: $0.router, dns: $0.dns)
            } ?? .dhcp
            return VPhoneNetworkPlan(
                attachment: .bridged(interface: interface), macAddress: mac, guestIPv4: guestIPv4,
                portForwards: forwards, localHostName: localHostName,
                resolvesMacName: resolvesMacName, reachesPeers: false,
                macAddressForGuest: nil, forwardingAddress: resolved?.address,
                hostLink: nil,
            )

        case .tunnel:
            var configuration = userspaceNetwork(resolved, mac: mac, reachesPeers: reachesPeers, vmName: vmName, vmID: vmID)
            // A set intercept MUST parse: on any reject plan() throws the
            // already-redacted parse error rather than failing open.
            // A nil upstream means "intercept absent" only — a set-but-
            // unparseable value never yields a nil upstream / direct connect.
            if let raw = cfg.intercept {
                configuration.intercept = try NetworkConfig.parseInterceptEndpoint(raw)
            }
            configuration.blockQUIC = cfg.blockQUIC
            configuration.interceptUDP = cfg.udp
            configuration.interceptDNS = interceptDNS
            return VPhoneNetworkPlan(
                attachment: .tunnel(configuration), macAddress: mac, guestIPv4: .dhcp,
                portForwards: forwards, localHostName: localHostName,
                resolvesMacName: resolvesMacName, reachesPeers: reachesPeers,
                macAddressForGuest: configuration.hostAddress, forwardingAddress: configuration.guestAddress,
                hostLink: try hostLink(port: cfg.hostLinkPort, on: configuration),
            )
        }
    }

    static func validateHostLinkPort(_ port: Int?, mode: NetworkMode, forwards: [PortForward]) throws {
        guard let port else { return }
        guard (1 ... 65535).contains(port) else {
            throw VPhoneNetworkingError.invalidHostLinkPort(String(port))
        }
        // Mode none has no network for the adapter, but keeps the port so
        // turning the network back on plugs the adapter in again.
        guard mode == .nat || mode == .tunnel || mode == .off else {
            throw VPhoneNetworkingError.hostLinkUnsupported(mode: mode.rawValue)
        }
        // The adapter listens on 127.0.0.1, which a forward on every address takes too.
        let taken = forwards.contains { forward in
            forward.transport == .tcp && forward.hostPort == port
                && (forward.listenAddress == "127.0.0.1" || forward.listenAddress == "0.0.0.0")
        }
        if taken {
            throw VPhoneNetworkingError.hostLinkPortTaken(port)
        }
    }

    /// The host link on `network`, or nil without a port. The Mac gets the
    /// lowest host address of the subnet that is neither the gateway nor the
    /// guest: 192.168.127.2 on the default network.
    static func hostLink(port: Int?, on network: VPhoneUserspaceNetworkConfiguration) throws -> VPhoneNetworkPlan.HostLink? {
        guard let port else { return nil }
        let subnet = network.subnet
        var candidate = subnet.firstHost
        while subnet.isAssignable(candidate) {
            if candidate != network.hostAddress, candidate != network.guestAddress {
                return VPhoneNetworkPlan.HostLink(
                    port: UInt16(port), macAddress: candidate,
                    serverAddress: network.hostAddress, prefixLength: network.prefixLength,
                )
            }
            candidate = VPhoneIPv4Address(candidate.raw &+ 1)
        }
        throw VPhoneNetworkingError.hostLinkNoAddress(subnet: subnet.description)
    }

    /// The userspace network for a guest at `resolved`, or the default one for
    /// a guest on DHCP. `${vm.name}`/`${vm.id}` in an intercept are substituted
    /// at start() from the names; the caller holds the bundle, so they are
    /// threaded in here.
    private static func userspaceNetwork(
        _ resolved: ResolvedIPv4?,
        mac: VPhoneMACAddress? = nil,
        reachesPeers: Bool,
        vmName: String,
        vmID: String?,
        peerBaseDirectory: URL? = VPhoneUserspacePeerSwitch.defaultBaseDirectory,
    ) -> VPhoneUserspaceNetworkConfiguration {
        var configuration = resolved.map {
            VPhoneUserspaceNetworkConfiguration(
                hostAddress: $0.router,
                guestAddress: $0.address,
                prefixLength: $0.subnet.prefixLength,
                dnsServers: $0.dns,
            )
        } ?? .default
        configuration.vmName = vmName
        configuration.vmID = vmID
        configuration.guestMAC = mac
        configuration.reachesPeers = reachesPeers
        configuration.hasFixedAddress = resolved != nil
        configuration.peerBaseDirectory = peerBaseDirectory
        return configuration
    }

    /// The userspace network that carries the guest's NIC in `vphone-hv`, or
    /// nil for `.off`. Needs no root and no vmnet entitlement.
    public static func userspaceConfiguration(
        for cfg: NetworkConfig,
        vmName: String = "",
        vmID: String? = nil,
    ) throws -> VPhoneUserspaceNetworkConfiguration? {
        let planned = try plan(cfg, vmName: vmName, vmID: vmID)
        switch planned.attachment {
        case .none:
            return nil
        case .sharedNAT:
            return try userspaceNetwork(
                cfg.ipv4.map { try resolve($0, mode: .nat) },
                mac: planned.macAddress,
                reachesPeers: planned.reachesPeers,
                vmName: vmName,
                vmID: vmID,
            )
        case let .tunnel(configuration):
            return configuration
        case .bridged:
            return nil
        }
    }
}
