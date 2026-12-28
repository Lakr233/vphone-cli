import Foundation
import Testing
@testable import VPhoneCoreKit

/// Editing, validating and planning a VM's network: fixed addresses, MACs and
/// port forwards, per mode.
struct NetworkPlanTests {
    typealias NetworkConfig = VPhoneVirtualMachineManifest.NetworkConfig
    typealias IPv4Config = NetworkConfig.IPv4Config
    typealias PortForward = NetworkConfig.PortForward

    private func config(_ mode: NetworkConfig.NetworkMode, ip: IPv4Config? = nil, forwards: [PortForward]? = nil, mac: String = "") -> NetworkConfig {
        NetworkConfig(mode: mode, macAddress: mac, ipv4: ip, portForwards: forwards)
    }

    // MARK: - Parsing

    @Test func `addresses parse with and without a prefix`() throws {
        #expect(try VPhoneNetworking.parseAddress("192.168.64.50") == ("192.168.64.50", 24))
        #expect(try VPhoneNetworking.parseAddress("10.0.5.9/16") == ("10.0.5.9", 16))
        #expect(throws: VPhoneNetworkingError.self) { _ = try VPhoneNetworking.parseAddress("192.168.64") }
        #expect(throws: VPhoneNetworkingError.self) { _ = try VPhoneNetworking.parseAddress("192.168.64.5/x") }
    }

    @Test func `port forwards parse in every spelling`() throws {
        #expect(try VPhoneNetworking.parsePortForward("8022:22") == PortForward(hostPort: 8022, guestPort: 22))
        #expect(try VPhoneNetworking.parsePortForward("udp:5353:53") == PortForward(transport: .udp, hostPort: 5353, guestPort: 53))
        #expect(
            try VPhoneNetworking.parsePortForward("tcp:0.0.0.0:8080:80")
                == PortForward(transport: .tcp, hostAddress: "0.0.0.0", hostPort: 8080, guestPort: 80),
        )
        #expect(try VPhoneNetworking.parsePortForward("8022:22").description == "tcp:127.0.0.1:8022:22")
        for bad in ["22", "tcp:0:22", "tcp:8022:70000", "sctp:1:2", "x.y:1:2"] {
            #expect(throws: VPhoneNetworkingError.self) { _ = try VPhoneNetworking.parsePortForward(bad) }
        }
    }

    @Test func `MAC addresses are normalized and screened`() throws {
        #expect(try VPhoneNetworking.normalizeMACAddress("02-AA-bb-0C-dd-EE") == "02:aa:bb:0c:dd:ee")
        // Multicast, all zero, malformed, and the tunnel gateway's own.
        for bad in ["01:00:5e:00:00:01", "00:00:00:00:00:00", "02:aa:bb", "02:00:00:00:00:01"] {
            #expect(throws: VPhoneNetworkingError.self) { _ = try VPhoneNetworking.normalizeMACAddress(bad) }
        }
        let random = VPhoneMACAddress.randomLocallyAdministered()
        #expect(random.isUnicast)
        #expect(random.bytes[0] & 0x02 == 0x02)
    }

    @Test func `subnets know their edges`() throws {
        let subnet = try #require(VPhoneIPv4Subnet(containing: VPhoneIPv4Address(10, 1, 2, 3), prefixLength: 16))
        #expect(subnet.description == "10.1.0.0/16")
        #expect(subnet.mask == VPhoneIPv4Address(255, 255, 0, 0))
        #expect(subnet.broadcast == VPhoneIPv4Address(10, 1, 255, 255))
        #expect(subnet.firstHost == VPhoneIPv4Address(10, 1, 0, 1))
        #expect(!subnet.isAssignable(subnet.network))
        #expect(!subnet.isAssignable(subnet.broadcast))
        #expect(subnet.isPrivate)
        #expect(VPhoneIPv4Subnet(containing: VPhoneIPv4Address(8, 8, 8, 8), prefixLength: 24)?.isPrivate == false)
        #expect(VPhoneIPv4Subnet(containing: .any, mask: VPhoneIPv4Address(255, 0, 255, 0)) == nil)
    }

    // MARK: - nat

    /// The userspace network serves the address over its own DHCP, and
    /// vphoned is asked to hold it in the guest as well.
    @Test func `a fixed nat address is set in the guest`() throws {
        let plan = try VPhoneNetworking.plan(config(.nat, ip: IPv4Config(address: "192.168.70.10", prefixLength: 24)))
        #expect(plan.attachment == .sharedNAT)
        #expect(plan.forwardingAddress == VPhoneIPv4Address(192, 168, 70, 10))
        guard case let .manual(address, subnet, router, dns) = plan.guestIPv4 else {
            Issue.record("expected a manual setting, got \(String(describing: plan.guestIPv4))")
            return
        }
        #expect(address == VPhoneIPv4Address(192, 168, 70, 10))
        #expect(subnet.mask == VPhoneIPv4Address(255, 255, 255, 0))
        #expect(router == VPhoneIPv4Address(192, 168, 70, 1))
        #expect(dns == [router])
    }

    /// No vmnet shared network to stay on: any private subnet will do, with
    /// the gateway at its first host.
    @Test func `a nat address may be on any private subnet`() throws {
        #expect(throws: Never.self) {
            try VPhoneNetworking.validate(config(.nat, ip: IPv4Config(address: "10.0.0.5", prefixLength: 24)))
        }
        let plan = try VPhoneNetworking.plan(config(.nat, ip: IPv4Config(address: "192.168.64.50", prefixLength: 16)))
        guard case let .manual(_, subnet, router, _) = plan.guestIPv4 else {
            Issue.record("expected a manual setting")
            return
        }
        #expect(subnet.description == "192.168.0.0/16")
        #expect(router == VPhoneIPv4Address(192, 168, 0, 1))
    }

    /// The gateway is the userspace network's own address, so any usable one
    /// on the subnet will do.
    @Test func `nat takes the gateway it is given`() throws {
        let cfg = config(.nat, ip: IPv4Config(address: "192.168.70.10", prefixLength: 24, router: "192.168.70.2"))
        let plan = try VPhoneNetworking.plan(cfg)
        guard case let .manual(_, _, router, dns) = plan.guestIPv4 else {
            Issue.record("expected a manual setting")
            return
        }
        #expect(router == VPhoneIPv4Address(192, 168, 70, 2))
        #expect(dns == [router])
        #expect(try VPhoneNetworking.userspaceConfiguration(for: cfg)?.hostAddress == router)
    }

    /// The guest reaches the Mac at the userspace network's gateway, which
    /// carries it to the Mac's loopback.
    @Test func `a nat guest reaches the Mac at the userspace gateway`() throws {
        let dhcp = try VPhoneNetworking.plan(config(.nat))
        #expect(dhcp.macAddressForGuest == VPhoneUserspaceNetworkConfiguration.default.hostAddress)
        #expect(dhcp.macAddressForGuest == VPhoneIPv4Address(192, 168, 127, 1))
        let fixed = try VPhoneNetworking.plan(config(.nat, ip: IPv4Config(address: "10.0.0.5", prefixLength: 24)))
        #expect(fixed.macAddressForGuest == VPhoneIPv4Address(10, 0, 0, 1))
    }

    @Test func `nat refuses public and unusable addresses`() {
        #expect(throws: VPhoneNetworkingError.addressNotPrivate(address: "8.8.8.8", mode: "nat")) {
            _ = try VPhoneNetworking.plan(config(.nat, ip: IPv4Config(address: "8.8.8.8", prefixLength: 24)))
        }
        #expect(throws: VPhoneNetworkingError.addressNotAssignable(address: "192.168.64.255", subnet: "192.168.64.0/24")) {
            _ = try VPhoneNetworking.plan(config(.nat, ip: IPv4Config(address: "192.168.64.255", prefixLength: 24)))
        }
        #expect(throws: VPhoneNetworkingError.routerIsGuestAddress("192.168.64.1")) {
            _ = try VPhoneNetworking.plan(config(.nat, ip: IPv4Config(address: "192.168.64.1", prefixLength: 24)))
        }
    }

    @Test func `nat without an address stays on DHCP`() throws {
        let plan = try VPhoneNetworking.plan(config(.nat, forwards: [PortForward(hostPort: 8022, guestPort: 22)]))
        #expect(plan.attachment == .sharedNAT)
        #expect(plan.guestIPv4 == .dhcp)
        // Forwards follow the address the guest reports.
        #expect(plan.forwardingAddress == nil)
        #expect(plan.portForwards.count == 1)
    }

    // MARK: - tunnel, none

    /// The tunnel serves the address itself, so the guest stays on DHCP.
    @Test func `a tunnel address is served by the tunnel's DHCP`() throws {
        let plan = try VPhoneNetworking.plan(
            config(.tunnel, ip: IPv4Config(address: "10.20.0.5", prefixLength: 16, dns: ["1.1.1.1"])),
        )
        guard case let .tunnel(configuration) = plan.attachment else {
            Issue.record("expected tunnel")
            return
        }
        #expect(configuration.guestAddress == VPhoneIPv4Address(10, 20, 0, 5))
        #expect(configuration.hostAddress == VPhoneIPv4Address(10, 20, 0, 1))
        #expect(configuration.subnet.mask == VPhoneIPv4Address(255, 255, 0, 0))
        #expect(configuration.advertisedDNSServers == [VPhoneIPv4Address(1, 1, 1, 1)])
        #expect(plan.guestIPv4 == .dhcp)
        #expect(plan.forwardingAddress == configuration.guestAddress)
    }

    @Test func `a tunnel without an address keeps the default`() throws {
        let plan = try VPhoneNetworking.plan(config(.tunnel))
        guard case let .tunnel(configuration) = plan.attachment else {
            Issue.record("expected tunnel")
            return
        }
        #expect(configuration.hostAddress == VPhoneUserspaceNetworkConfiguration.default.hostAddress)
        #expect(configuration.guestAddress == VPhoneUserspaceNetworkConfiguration.default.guestAddress)
        #expect(configuration.prefixLength == VPhoneUserspaceNetworkConfiguration.default.prefixLength)
        #expect(configuration.mtu == VPhoneUserspaceNetworkConfiguration.default.mtu)
        #expect(configuration.reachesPeers)
        #expect(!configuration.hasFixedAddress)
        #expect(VPhoneUserspaceNetworkConfiguration.default.advertisedDNSServers == [VPhoneIPv4Address(192, 168, 127, 1)])
    }

    @Test func `forwards wait while the network is off`() throws {
        let forward = [PortForward(hostPort: 8022, guestPort: 22)]
        let plan = try VPhoneNetworking.plan(config(.off, forwards: forward))
        #expect(plan.attachment == .none)
        #expect(plan.portForwards.isEmpty)
        let nat = try VPhoneNetworking.plan(config(.nat, forwards: forward))
        #expect(nat.portForwards == forward)
    }

    @Test func `switching to none keeps the configured forwards`() throws {
        let forwards = [PortForward(hostPort: 8022, guestPort: 22)]
        let current = config(.nat, forwards: forwards)
        let next = try VPhoneNetworking.merge(into: current, edit: VPhoneNetworkEdit(mode: .off))
        #expect(next.mode == .off)
        #expect(next.portForwards == forwards)
    }

    @Test func `forwards are still validated while the network is off`() {
        let invalid = [PortForward(hostPort: 0, guestPort: 22)]
        #expect(throws: VPhoneNetworkingError.invalidPortForward(invalid[0].description)) {
            _ = try VPhoneNetworking.plan(config(.off, forwards: invalid))
        }
        let clashing = [
            PortForward(hostPort: 8022, guestPort: 22),
            PortForward(hostAddress: "0.0.0.0", hostPort: 8022, guestPort: 2222),
        ]
        #expect(throws: VPhoneNetworkingError.duplicatePortForward("tcp:8022")) {
            _ = try VPhoneNetworking.plan(config(.off, forwards: clashing))
        }
    }

    @Test func `userspace configuration seeds the guest MAC when configured`() throws {
        let mac = "02:11:22:33:44:55"
        let nat = try #require(try VPhoneNetworking.userspaceConfiguration(for: config(.nat, mac: mac)))
        #expect(nat.guestMAC?.description == mac)
        let tunnel = try #require(try VPhoneNetworking.userspaceConfiguration(for: config(.tunnel, mac: mac)))
        #expect(tunnel.guestMAC?.description == mac)
    }

    @Test func `a host port is forwarded once per address`() {
        let clashing = [
            PortForward(hostPort: 8022, guestPort: 22),
            PortForward(hostAddress: "0.0.0.0", hostPort: 8022, guestPort: 2222),
        ]
        #expect(throws: VPhoneNetworkingError.duplicatePortForward("tcp:8022")) {
            _ = try VPhoneNetworking.plan(config(.nat, forwards: clashing))
        }
        let distinct = [
            PortForward(hostPort: 8022, guestPort: 22),
            PortForward(transport: .udp, hostPort: 8022, guestPort: 22),
        ]
        #expect(throws: Never.self) { _ = try VPhoneNetworking.plan(config(.nat, forwards: distinct)) }
    }

    @Test func `none plans no device`() throws {
        let plan = try VPhoneNetworking.plan(config(.off, ip: IPv4Config(address: "192.168.64.50", prefixLength: 24)))
        #expect(plan.attachment == .none)
        #expect(plan.guestIPv4 == nil)
    }

    // MARK: - Editing

    @Test func `edits set, keep and clear the address`() throws {
        var current = try VPhoneNetworking.merge(
            into: .default,
            edit: VPhoneNetworkEdit(address: .fixed(address: "192.168.64.50", prefixLength: 24), dns: .some(["1.1.1.1"])),
        )
        #expect(current.ipv4 == IPv4Config(address: "192.168.64.50", prefixLength: 24, dns: ["1.1.1.1"]))

        // A new address on the same subnet keeps the resolvers.
        current = try VPhoneNetworking.merge(
            into: current,
            edit: VPhoneNetworkEdit(address: .fixed(address: "192.168.64.60", prefixLength: 24)),
        )
        #expect(current.ipv4?.dns == ["1.1.1.1"])

        // A new subnet drops them.
        current = try VPhoneNetworking.merge(
            into: current,
            edit: VPhoneNetworkEdit(address: .fixed(address: "192.168.70.10", prefixLength: 24)),
        )
        #expect(current.ipv4?.dns == nil)

        current = try VPhoneNetworking.merge(into: current, edit: VPhoneNetworkEdit(address: .dhcp))
        #expect(current.ipv4 == nil)
    }

    @Test func `gateway and DNS need an address`() {
        #expect(throws: VPhoneNetworkingError.settingWithoutAddress("--gateway")) {
            _ = try VPhoneNetworking.merge(into: .default, edit: VPhoneNetworkEdit(router: .some("192.168.64.1")))
        }
        #expect(throws: VPhoneNetworkingError.settingWithoutAddress("--dns")) {
            _ = try VPhoneNetworking.merge(into: .default, edit: VPhoneNetworkEdit(dns: .some(["1.1.1.1"])))
        }
    }

    /// `--gateway auto` and `--dns auto` on a DHCP machine have nothing to undo.
    @Test func `returning the gateway and DNS to their defaults needs no address`() throws {
        let edit = VPhoneNetworkEdit(router: .some(nil), dns: .some(nil))
        #expect(try VPhoneNetworking.merge(into: .default, edit: edit) == .default)
    }

    @Test func `a forward that is already there is not added again`() throws {
        let forward = PortForward(hostPort: 8022, guestPort: 22)
        let once = try VPhoneNetworking.merge(into: .default, edit: VPhoneNetworkEdit(addForwards: [forward]))
        let twice = try VPhoneNetworking.merge(into: once, edit: VPhoneNetworkEdit(addForwards: [forward, forward]))
        #expect(twice.portForwards == [forward])
    }

    @Test func `edits add, remove and clear forwards`() throws {
        var current = try VPhoneNetworking.merge(
            into: .default,
            edit: VPhoneNetworkEdit(addForwards: [
                PortForward(hostPort: 8022, guestPort: 22),
                PortForward(transport: .udp, hostPort: 5353, guestPort: 53),
            ]),
        )
        #expect(current.portForwards?.count == 2)

        current = try VPhoneNetworking.merge(into: current, edit: VPhoneNetworkEdit(removeForwards: ["8022"]))
        #expect(current.portForwards == [PortForward(transport: .udp, hostPort: 5353, guestPort: 53)])

        #expect(throws: VPhoneNetworkingError.portForwardNotFound("9999")) {
            _ = try VPhoneNetworking.merge(into: current, edit: VPhoneNetworkEdit(removeForwards: ["9999"]))
        }

        current = try VPhoneNetworking.merge(into: current, edit: VPhoneNetworkEdit(clearForwards: true))
        #expect(current.portForwards == nil)
    }

    @Test func `edits set and reset the MAC`() throws {
        var current = try VPhoneNetworking.merge(into: .default, edit: VPhoneNetworkEdit(mac: .fixed("02:AA:BB:CC:DD:EE")))
        #expect(current.macAddress == "02:aa:bb:cc:dd:ee")
        current = try VPhoneNetworking.merge(into: current, edit: VPhoneNetworkEdit(mac: .random))
        #expect(current.macAddress != "02:aa:bb:cc:dd:ee")
        #expect(VPhoneMACAddress(string: current.macAddress)?.isUnicast == true)
        current = try VPhoneNetworking.merge(into: current, edit: VPhoneNetworkEdit(mac: .automatic))
        #expect(current.macAddress.isEmpty)
    }

    // MARK: - mDNS name

    @Test func `VM names become DNS labels`() {
        #expect(VPhoneNetworking.localHostName(forVMName: "pcc-research-01") == "pcc-research-01")
        #expect(VPhoneNetworking.localHostName(forVMName: "ipad_pro.13") == "ipad-pro-13")
        #expect(VPhoneNetworking.localHostName(forVMName: "__lab__vm__") == "lab-vm")
        #expect(VPhoneNetworking.localHostName(forVMName: "___") == "vphone")
        #expect(VPhoneNetworking.localHostName(forVMName: String(repeating: "a", count: 80)).count == 63)
    }

    @Test func `mDNS names are single labels`() throws {
        #expect(try VPhoneNetworking.validLocalHostName("lab-phone") == "lab-phone")
        #expect(try VPhoneNetworking.validLocalHostName("lab-phone.local") == "lab-phone")
        for bad in ["", "-lab", "lab-", "lab.phone", "lab_phone", String(repeating: "a", count: 64)] {
            #expect(throws: VPhoneNetworkingError.invalidLocalHostName(bad)) {
                _ = try VPhoneNetworking.validLocalHostName(bad)
            }
        }
    }

    @Test func `edits set and clear the mDNS name`() throws {
        var current = try VPhoneNetworking.merge(into: .default, edit: VPhoneNetworkEdit(localHostName: .some("lab-phone.local")))
        #expect(current.localHostName == "lab-phone")
        let plan = try VPhoneNetworking.plan(current)
        #expect(plan.localHostName == "lab-phone")
        current = try VPhoneNetworking.merge(into: current, edit: VPhoneNetworkEdit(localHostName: .some(nil)))
        #expect(current.localHostName == nil)
        #expect(throws: VPhoneNetworkingError.invalidLocalHostName("lab_phone")) {
            _ = try VPhoneNetworking.merge(into: .default, edit: VPhoneNetworkEdit(localHostName: .some("lab_phone")))
        }
    }

    /// The guest also announces over its USB link to the Mac, so the name
    /// applies without a NIC too.
    @Test func `a VM without a NIC keeps its mDNS name`() throws {
        let plan = try VPhoneNetworking.plan(NetworkConfig(mode: .off, macAddress: "", localHostName: "lab-phone"))
        #expect(plan.localHostName == "lab-phone")
    }

    // MARK: - The Mac's name in the guest

    @Test func `the Mac's name points where the guest reaches the Mac`() throws {
        let nat = try VPhoneNetworking.plan(config(.nat))
        #expect(VPhoneNetworking.macStaticNames(plan: nat, macName: "Lab-Mac") == [
            .init(address: VPhoneIPv4Address(192, 168, 127, 1), names: ["Lab-Mac.local"]),
        ])
        let tunnel = try VPhoneNetworking.plan(config(.tunnel))
        #expect(VPhoneNetworking.macStaticNames(plan: tunnel, macName: "Lab-Mac").first?.address == VPhoneIPv4Address(192, 168, 127, 1))
        let none = try VPhoneNetworking.plan(config(.off))
        #expect(VPhoneNetworking.macStaticNames(plan: none, macName: "Lab-Mac").isEmpty)
        #expect(VPhoneNetworking.macStaticNames(plan: nat, macName: nil).isEmpty)
    }

    /// On by default and stored as an absent key, so only `off` reaches the plist.
    @Test func `the Mac's name can be turned off`() throws {
        let off = try VPhoneNetworking.merge(into: .default, edit: VPhoneNetworkEdit(resolvesMacName: false))
        #expect(off.resolvesMacName == false)
        #expect(try VPhoneNetworking.macStaticNames(plan: VPhoneNetworking.plan(off), macName: "Lab-Mac").isEmpty)
        let on = try VPhoneNetworking.merge(into: off, edit: VPhoneNetworkEdit(resolvesMacName: true))
        #expect(on.resolvesMacName == nil)
        #expect(try VPhoneNetworking.plan(on).resolvesMacName)
    }

    // MARK: - Guest setting

    @Test func `the guest setting carries what vphoned needs`() throws {
        let subnet = try #require(VPhoneIPv4Subnet(containing: VPhoneIPv4Address(192, 168, 64, 0), prefixLength: 24))
        let setting = VPhoneGuestIPv4Setting.manual(
            address: VPhoneIPv4Address(192, 168, 64, 50),
            subnet: subnet,
            router: VPhoneIPv4Address(192, 168, 64, 1),
            dns: [VPhoneIPv4Address(1, 1, 1, 1)],
        )
        let parameters = setting.parameters
        #expect(parameters["method"] as? String == "manual")
        #expect(parameters["address"] as? String == "192.168.64.50")
        #expect(parameters["subnet_mask"] as? String == "255.255.255.0")
        #expect(parameters["router"] as? String == "192.168.64.1")
        #expect(parameters["dns"] as? [String] == ["1.1.1.1"])
        #expect(VPhoneGuestIPv4Setting.dhcp.parameters["method"] as? String == "dhcp")
    }

    // MARK: - Manifest

    /// A config.plist from before these fields loads, and writes them back
    /// only once they are set.
    @Test func `older network configs still decode`() throws {
        let old = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>mode</key><string>nat</string><key>macAddress</key><string></string></dict></plist>
        """.utf8)
        let decoded = try PropertyListDecoder().decode(NetworkConfig.self, from: old)
        #expect(decoded == .default)

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let plain = try String(decoding: encoder.encode(decoded), as: UTF8.self)
        #expect(!plain.contains("ipv4"))
        #expect(!plain.contains("portForwards"))

        let full = NetworkConfig(
            mode: .nat,
            macAddress: "02:aa:bb:cc:dd:ee",
            ipv4: IPv4Config(address: "192.168.64.50", prefixLength: 24),
            portForwards: [PortForward(transport: .udp, hostPort: 5353, guestPort: 53)],
        )
        let written = try encoder.encode(full)
        #expect(String(decoding: written, as: UTF8.self).contains("<key>protocol</key>"))
        #expect(try PropertyListDecoder().decode(NetworkConfig.self, from: written) == full)
    }

    // MARK: - intercept is tunnel-only

    @Test func `intercept outside tunnel mode is rejected`() throws {
        for mode in [NetworkConfig.NetworkMode.nat, .off] {
            let withEndpoint = config(mode).with(intercept: "127.0.0.1:1080")
            #expect(throws: VPhoneNetworkingError.self) {
                _ = try VPhoneNetworking.plan(withEndpoint)
            }
            do {
                _ = try VPhoneNetworking.plan(withEndpoint)
                Issue.record("expected plan() to throw for intercept in \(mode)")
            } catch let error as VPhoneNetworkingError {
                #expect(error.description.contains("tunnel mode"))
                #expect(error.description.contains("--network tunnel"))
            }
            // interceptBlockQUIC alone (no intercept) is equally tunnel-only.
            let withQUIC = config(mode).with(interceptBlockQUIC: true)
            do {
                _ = try VPhoneNetworking.plan(withQUIC)
                Issue.record("expected plan() to throw for interceptBlockQUIC in \(mode)")
            } catch let error as VPhoneNetworkingError {
                #expect(error.description.contains("tunnel mode"))
                #expect(error.description.contains("--network tunnel"))
            }
        }
    }

    @Test func `intercept in tunnel mode is accepted`() throws {
        let cfg = config(.tunnel).with(intercept: "127.0.0.1:1080", interceptBlockQUIC: true)
        #expect(throws: Never.self) { _ = try VPhoneNetworking.plan(cfg) }
    }

    /// A set-but-unparseable `intercept` on a tunnel manifest throws the
    /// already-redacted `networkConfig.intercept:` error — it NEVER fails open
    /// to a nil upstream / direct connect, and yields no userspace network.
    /// The redacted message never leaks a literal password (`s3cret`).
    @Test func `unparseable intercept in tunnel mode fails closed`() throws {
        for bad in ["http://h:1", "socks5://${bogus}@h:1", "socks5://u:s3cret@h:0"] {
            let cfg = config(.tunnel).with(intercept: bad)
            do {
                _ = try VPhoneNetworking.plan(cfg)
                Issue.record("expected plan() to throw for intercept \"\(bad)\"")
            } catch let error as VPhoneVirtualMachineManifest.NetworkConfig.InterceptParseError {
                #expect(error.description.contains("networkConfig.intercept:"))
                #expect(!error.description.contains("s3cret"))
            }
            // A fail-open path would still hand vphone-hv a userspace network;
            // assert it throws instead, so no network / forwarder is created.
            #expect(throws: VPhoneVirtualMachineManifest.NetworkConfig.InterceptParseError.self) {
                _ = try VPhoneNetworking.userspaceConfiguration(for: cfg)
            }
        }
    }

    // MARK: - interception edits

    /// `--intercept host:port` sets the endpoint, `--no-intercept` clears it,
    /// and an edit that touches neither leaves it as it was.
    @Test func `an edit sets and clears the intercept endpoint`() throws {
        let base = config(.tunnel)
        let set = try VPhoneNetworking.merge(into: base, edit: VPhoneNetworkEdit(intercept: .some("127.0.0.1:1080")))
        #expect(set.intercept == "127.0.0.1:1080")

        let cleared = try VPhoneNetworking.merge(into: set, edit: VPhoneNetworkEdit(intercept: .some(nil)))
        #expect(cleared.intercept == nil)

        let untouched = try VPhoneNetworking.merge(into: set, edit: VPhoneNetworkEdit())
        #expect(untouched.intercept == "127.0.0.1:1080")
    }

    /// `--intercept-block-quic` / `--no-intercept-block-quic` toggle the flag; an
    /// edit that touches neither leaves it.
    @Test func `an edit toggles QUIC blocking`() throws {
        let base = config(.tunnel)
        let on = try VPhoneNetworking.merge(into: base, edit: VPhoneNetworkEdit(interceptBlockQUIC: true))
        #expect(on.blockQUIC)

        let off = try VPhoneNetworking.merge(into: on, edit: VPhoneNetworkEdit(interceptBlockQUIC: false))
        #expect(!off.blockQUIC)

        let untouched = try VPhoneNetworking.merge(into: on, edit: VPhoneNetworkEdit())
        #expect(untouched.blockQUIC)
    }

    /// The summary shows `block-quic` whenever it is stored: `--no-intercept`
    /// leaves it on and the forwarder still drops UDP/443 without an intercept.
    @Test func `the summary shows block-quic with or without an intercept`() {
        typealias Cfg = VPhoneVirtualMachineManifest.NetworkConfig
        #expect(VPhoneNetworking.describe(Cfg(mode: .tunnel, macAddress: "", interceptBlockQUIC: true))
            == "tunnel, block-quic")
        #expect(VPhoneNetworking.describe(Cfg(
            mode: .tunnel, macAddress: "", intercept: "socks5://u:p@h:1080", interceptBlockQUIC: true,
        )) == "tunnel, intercept socks5://u:***@h:1080, block-quic")
        #expect(VPhoneNetworking.describe(Cfg(mode: .tunnel, macAddress: "")) == "tunnel")
    }

    /// The grammar the CLI validates `--intercept` against: host:port with a
    /// 1-65535 port, IPv6 in brackets; everything else is rejected.
    @Test func `the intercept grammar accepts host colon port and rejects the rest`() throws {
        typealias Cfg = VPhoneVirtualMachineManifest.NetworkConfig
        #expect(try Cfg.parseInterceptEndpoint("127.0.0.1:1080").port == 1080)
        #expect(try Cfg.parseInterceptEndpoint("[::1]:8080").host == "::1")
        for bad in ["bad", "host:", ":80", "host:0", "host:70000", "host:-1", "host:x"] {
            #expect(throws: (any Error).self) { try Cfg.parseInterceptEndpoint(bad) }
        }
    }

    // MARK: - edit-path validation, redaction, tunnel-exit, secret warning

    /// The edit path validates `--intercept` with the same guard `plan()` uses:
    /// a `socks5://` URL with credentials is accepted; a non-socks5 scheme and
    /// an unrecognised `${…}` token are rejected, leaving the config unchanged.
    @Test func `the edit path accepts a credentialed URL and rejects bad schemes and tokens`() throws {
        let base = config(.tunnel)
        let set = try VPhoneNetworking.merge(
            into: base, edit: VPhoneNetworkEdit(intercept: .some("socks5://u:p@127.0.0.1:1080")),
        )
        #expect(set.intercept == "socks5://u:p@127.0.0.1:1080")

        for bad in ["http://h:1", "socks5://${bogus}@h:1"] {
            #expect(throws: (any Error).self) {
                _ = try VPhoneNetworking.merge(into: base, edit: VPhoneNetworkEdit(intercept: .some(bad)))
            }
            // The config is unchanged: the throwing merge produced no value.
            #expect(base.intercept == nil)
        }
    }

    /// The edit path builds its own usage error, and it is redacted: a literal
    /// password never reaches the message (asserted here independently of the
    /// standalone parse test).
    @Test func `the edit path redacts the password in its usage error`() throws {
        for bad in ["socks5://u:s3cret@h:abc", "socks5://u:s3cret@:1080"] {
            do {
                _ = try VPhoneNetworking.resolveInterceptEdit(
                    current: config(.tunnel), edit: VPhoneNetworkEdit(intercept: .some(bad)), newMode: .tunnel,
                )
                Issue.record("expected resolveInterceptEdit to throw for \"\(bad)\"")
            } catch {
                #expect("\(error)".contains("***"))
                #expect(!"\(error)".contains("s3cret"))
            }
        }
    }

    /// A literal password is accepted but flags the Secret-policy warning, which
    /// names both exposures and the safer form; a `${env:NAME}` password does not.
    @Test func `a literal password warns and an env token does not`() throws {
        let literal = try VPhoneNetworking.resolveInterceptEdit(
            current: config(.tunnel), edit: VPhoneNetworkEdit(intercept: .some("socks5://u:s3cret@127.0.0.1:1080")),
            newMode: .tunnel,
        )
        #expect(literal.plaintextCredentialWarning)

        let token = try VPhoneNetworking.resolveInterceptEdit(
            current: config(.tunnel), edit: VPhoneNetworkEdit(intercept: .some("socks5://u:${env:PW}@127.0.0.1:1080")),
            newMode: .tunnel,
        )
        #expect(!token.plaintextCredentialWarning)

        let noPassword = try VPhoneNetworking.resolveInterceptEdit(
            current: config(.tunnel), edit: VPhoneNetworkEdit(intercept: .some("socks5://u@127.0.0.1:1080")),
            newMode: .tunnel,
        )
        #expect(!noPassword.plaintextCredentialWarning)

        let warning = VPhoneNetworking.plaintextInterceptPasswordWarning
        #expect(warning.contains("command line"))
        #expect(warning.contains("manifest"))
        #expect(warning.contains("${env:NAME}"))
    }

    /// Moving a VM with `intercept` set from tunnel to nat clears both intercept
    /// fields and signals proxying-disabled; a tunnel→tunnel edit keeps them.
    @Test func `leaving tunnel mode clears interception and signals it`() throws {
        let set = config(.tunnel).with(intercept: "127.0.0.1:1080", interceptBlockQUIC: true)

        let toNat = try VPhoneNetworking.merge(into: set, edit: VPhoneNetworkEdit(mode: .nat))
        #expect(toNat.intercept == nil)
        #expect(!toNat.blockQUIC)

        let signal = try VPhoneNetworking.resolveInterceptEdit(
            current: set, edit: VPhoneNetworkEdit(mode: .nat), newMode: .nat,
        )
        #expect(signal.proxyingDisabled)
        #expect(signal.intercept == nil)
        #expect(!signal.interceptBlockQUIC)

        let stayTunnel = try VPhoneNetworking.merge(into: set, edit: VPhoneNetworkEdit(mode: .tunnel))
        #expect(stayTunnel.intercept == "127.0.0.1:1080")
        #expect(stayTunnel.blockQUIC)
    }

    /// Setting `--intercept` or `--intercept-block-quic` while the resulting mode
    /// is not tunnel is a usage error naming the remedy; on tunnel it is accepted.
    @Test func `setting interception off tunnel is rejected and on tunnel accepted`() throws {
        for mode in [NetworkConfig.NetworkMode.nat, .off] {
            let base = config(mode)
            for edit in [VPhoneNetworkEdit(intercept: .some("127.0.0.1:1080")), VPhoneNetworkEdit(interceptBlockQUIC: true)] {
                do {
                    _ = try VPhoneNetworking.resolveInterceptEdit(current: base, edit: edit, newMode: mode)
                    Issue.record("expected a tunnel-only rejection in \(mode)")
                } catch let error as VPhoneNetworkingError {
                    #expect(error.description.contains("tunnel mode"))
                    #expect(error.description.contains("--network tunnel"))
                }
                // merge rejects the same way, leaving the config untouched.
                #expect(throws: VPhoneNetworkingError.self) {
                    _ = try VPhoneNetworking.merge(into: base, edit: edit)
                }
                #expect(base.intercept == nil)
                #expect(!base.blockQUIC)
            }
        }

        let tunnel = config(.tunnel)
        let withEndpoint = try VPhoneNetworking.merge(
            into: tunnel, edit: VPhoneNetworkEdit(intercept: .some("127.0.0.1:1080")),
        )
        #expect(withEndpoint.intercept == "127.0.0.1:1080")
        let withQUIC = try VPhoneNetworking.merge(into: tunnel, edit: VPhoneNetworkEdit(interceptBlockQUIC: true))
        #expect(withQUIC.blockQUIC)
    }

    /// The edit layer's conflict is the same usage error `plan()` guards, and a
    /// changed intercept field signals that it takes effect on the next VM start.
    @Test func `the edit layer reports the tunnel conflict and the next-start signal`() throws {
        let conflict = "interception requires tunnel mode; set --network tunnel"
        for mode in [NetworkConfig.NetworkMode.nat, .off] {
            do {
                _ = try VPhoneNetworking.resolveInterceptEdit(
                    current: config(mode), edit: VPhoneNetworkEdit(intercept: .some("127.0.0.1:1080")), newMode: mode,
                )
                Issue.record("expected a tunnel-only rejection in \(mode)")
            } catch let error as VPhoneNetworkingError {
                #expect(error.description == conflict)
            }
        }

        let base = config(.tunnel)
        let changed = try VPhoneNetworking.resolveInterceptEdit(
            current: base, edit: VPhoneNetworkEdit(intercept: .some("127.0.0.1:1080")), newMode: .tunnel,
        )
        #expect(changed.takesEffectNextStart)

        let same = try VPhoneNetworking.resolveInterceptEdit(
            current: base.with(intercept: "127.0.0.1:1080"),
            edit: VPhoneNetworkEdit(intercept: .some("127.0.0.1:1080")), newMode: .tunnel,
        )
        #expect(!same.takesEffectNextStart)
    }

    /// `--no-intercept` clears only `intercept` and leaves `interceptBlockQUIC`.
    @Test func `clearing intercept leaves QUIC blocking alone`() throws {
        let set = config(.tunnel).with(intercept: "127.0.0.1:1080", interceptBlockQUIC: true)
        let cleared = try VPhoneNetworking.merge(into: set, edit: VPhoneNetworkEdit(intercept: .some(nil)))
        #expect(cleared.intercept == nil)
        #expect(cleared.blockQUIC)
    }

    // MARK: - UDP and DNS interception

    private let needsProxy = "--intercept-udp and --intercept-dns require --intercept <proxy>; set one first"

    @Test func `UDP and DNS flags round-trip through the edit layer`() throws {
        let tunnel = config(.tunnel).with(intercept: "127.0.0.1:1080")
        let on = try VPhoneNetworking.merge(
            into: tunnel, edit: VPhoneNetworkEdit(interceptUDP: true, interceptDNS: .some("1.1.1.1")),
        )
        #expect(on.udp)
        #expect(on.interceptDNS == "1.1.1.1")
        let resolution = try VPhoneNetworking.resolveInterceptEdit(
            current: tunnel, edit: VPhoneNetworkEdit(interceptUDP: true, interceptDNS: .some("1.1.1.1")), newMode: .tunnel,
        )
        #expect(resolution.interceptUDP)
        #expect(resolution.interceptDNS == "1.1.1.1")
        #expect(resolution.takesEffectNextStart)

        let untouched = try VPhoneNetworking.merge(into: on, edit: VPhoneNetworkEdit())
        #expect(untouched.udp)
        #expect(untouched.interceptDNS == "1.1.1.1")

        let off = try VPhoneNetworking.merge(
            into: on, edit: VPhoneNetworkEdit(interceptUDP: false, interceptDNS: .some(nil)),
        )
        #expect(!off.udp)
        #expect(off.interceptUDP == nil)
        #expect(off.interceptDNS == nil)
        #expect(off.intercept == "127.0.0.1:1080")
    }

    @Test func `a non-IPv4 intercept-dns value is rejected with the exact message`() {
        for bad in ["example.com", "::1", "1.1.1"] {
            do {
                _ = try VPhoneNetworking.resolveInterceptEdit(
                    current: config(.tunnel).with(intercept: "127.0.0.1:1080"),
                    edit: VPhoneNetworkEdit(interceptDNS: .some(bad)), newMode: .tunnel,
                )
                Issue.record("expected \(bad) to be rejected")
            } catch let error as VPhoneNetworkingError {
                #expect(error.description == "--intercept-dns: '\(bad)' is not a dotted IPv4 address; use e.g. 1.1.1.1")
            } catch {
                Issue.record("unexpected error \(error)")
            }
        }
    }

    @Test func `UDP or DNS without an intercept proxy is rejected`() {
        let edits = [VPhoneNetworkEdit(interceptUDP: true), VPhoneNetworkEdit(interceptDNS: .some("1.1.1.1"))]
        for edit in edits {
            do {
                _ = try VPhoneNetworking.resolveInterceptEdit(current: config(.tunnel), edit: edit, newMode: .tunnel)
                Issue.record("expected the missing-proxy rejection")
            } catch let error as VPhoneNetworkingError {
                #expect(error.description == needsProxy)
            } catch {
                Issue.record("unexpected error \(error)")
            }
            #expect(throws: VPhoneNetworkingError.self) {
                _ = try VPhoneNetworking.merge(into: config(.tunnel), edit: edit)
            }
        }
        // Setting them in the same edit as --no-intercept has no proxy either.
        let set = config(.tunnel).with(intercept: "127.0.0.1:1080")
        #expect(throws: VPhoneNetworkingError.self) {
            _ = try VPhoneNetworking.resolveInterceptEdit(
                current: set, edit: VPhoneNetworkEdit(intercept: .some(nil), interceptUDP: true), newMode: .tunnel,
            )
        }
    }

    @Test func `UDP or DNS outside tunnel mode is rejected by the edit layer and plan`() {
        for mode in [NetworkConfig.NetworkMode.nat, .off] {
            for edit in [VPhoneNetworkEdit(interceptUDP: true), VPhoneNetworkEdit(interceptDNS: .some("1.1.1.1"))] {
                do {
                    _ = try VPhoneNetworking.resolveInterceptEdit(current: config(mode), edit: edit, newMode: mode)
                    Issue.record("expected a tunnel-only rejection in \(mode)")
                } catch let error as VPhoneNetworkingError {
                    #expect(error.description == "interception requires tunnel mode; set --network tunnel")
                } catch {
                    Issue.record("unexpected error \(error)")
                }
            }
            for cfg in [config(mode).with(interceptUDP: true), config(mode).with(interceptDNS: .some("1.1.1.1"))] {
                do {
                    _ = try VPhoneNetworking.plan(cfg)
                    Issue.record("expected plan() to throw in \(mode)")
                } catch let error as VPhoneNetworkingError {
                    #expect(error.description == "interception requires tunnel mode; set --network tunnel")
                } catch {
                    Issue.record("unexpected error \(error)")
                }
            }
        }
    }

    @Test func `plan rejects UDP or DNS without a proxy and a stored non-IPv4 resolver`() throws {
        do {
            _ = try VPhoneNetworking.plan(config(.tunnel).with(interceptUDP: true))
            Issue.record("expected plan() to throw without a proxy")
        } catch let error as VPhoneNetworkingError {
            #expect(error.description == needsProxy)
        }
        do {
            _ = try VPhoneNetworking.plan(
                config(.tunnel).with(intercept: "127.0.0.1:1080", interceptDNS: .some("banana")),
            )
            Issue.record("expected plan() to throw for a bad stored resolver")
        } catch let error as VPhoneNetworkingError {
            #expect(error.description == "manifest interceptDNS: 'banana' is not a dotted IPv4 address; fix it with vm config --intercept-dns or --no-intercept-dns")
        }
    }

    @Test func `plan hands UDP and DNS to the userspace configuration`() throws {
        let cfg = config(.tunnel).with(intercept: "127.0.0.1:1080", interceptUDP: true, interceptDNS: .some("1.1.1.1"))
        guard case let .tunnel(configuration) = try VPhoneNetworking.plan(cfg).attachment else {
            Issue.record("expected a tunnel attachment")
            return
        }
        #expect(configuration.interceptUDP)
        #expect(configuration.interceptDNS == VPhoneIPv4Address(1, 1, 1, 1))

        guard case let .tunnel(plain) = try VPhoneNetworking.plan(config(.tunnel)).attachment else {
            Issue.record("expected a tunnel attachment")
            return
        }
        #expect(!plain.interceptUDP)
        #expect(plain.interceptDNS == nil)
    }

    @Test func `no-intercept and leaving tunnel clear UDP and DNS`() throws {
        let set = config(.tunnel).with(intercept: "127.0.0.1:1080", interceptBlockQUIC: true, interceptUDP: true, interceptDNS: .some("1.1.1.1"))

        let cleared = try VPhoneNetworking.merge(into: set, edit: VPhoneNetworkEdit(intercept: .some(nil)))
        #expect(cleared.intercept == nil)
        #expect(!cleared.udp)
        #expect(cleared.interceptDNS == nil)
        #expect(cleared.blockQUIC)

        let toNat = try VPhoneNetworking.merge(into: set, edit: VPhoneNetworkEdit(mode: .nat))
        #expect(!toNat.udp)
        #expect(toNat.interceptDNS == nil)
    }

    @Test func `contradictory UDP and DNS flag pairs are rejected with exact messages`() {
        #expect(throws: VPhoneNetworkingError.interceptUDPFlagsConflict) {
            try VPhoneNetworking.validateInterceptFlagPairs(interceptUDP: true, noInterceptUDP: true, interceptDNS: nil, noInterceptDNS: false)
        }
        #expect(throws: VPhoneNetworkingError.interceptDNSFlagsConflict) {
            try VPhoneNetworking.validateInterceptFlagPairs(interceptUDP: false, noInterceptUDP: false, interceptDNS: "1.1.1.1", noInterceptDNS: true)
        }
        func message(udp: Bool, noUDP: Bool, dns: String?, noDNS: Bool) -> String? {
            do {
                try VPhoneNetworking.validateInterceptFlagPairs(interceptUDP: udp, noInterceptUDP: noUDP, interceptDNS: dns, noInterceptDNS: noDNS)
                return nil
            } catch { return "\(error)" }
        }
        #expect(message(udp: true, noUDP: true, dns: nil, noDNS: false) == "--intercept-udp and --no-intercept-udp cannot be combined.")
        #expect(message(udp: false, noUDP: false, dns: "1.1.1.1", noDNS: true) == "--intercept-dns and --no-intercept-dns cannot be combined.")
        #expect(message(udp: true, noUDP: false, dns: "1.1.1.1", noDNS: false) == nil)
    }

    @Test func `the summary lists udp and dns between intercept and block-quic`() {
        typealias Cfg = VPhoneVirtualMachineManifest.NetworkConfig
        #expect(VPhoneNetworking.describe(Cfg(
            mode: .tunnel, macAddress: "", intercept: "socks5://h:1080", interceptBlockQUIC: true,
            interceptUDP: true, interceptDNS: "1.1.1.1",
        )) == "tunnel, intercept socks5://h:1080, udp, dns 1.1.1.1, block-quic")
        #expect(VPhoneNetworking.describe(Cfg(mode: .tunnel, macAddress: "", intercept: "socks5://h:1080"))
            == "tunnel, intercept socks5://h:1080")
    }

    // MARK: - Host link

    private func hostLink(_ cfg: NetworkConfig) throws -> VPhoneNetworkPlan.HostLink? {
        try VPhoneNetworking.plan(cfg).hostLink
    }

    @Test func `the host link gives the Mac the subnet's first free address`() throws {
        let link = try #require(try hostLink(NetworkConfig(mode: .nat, macAddress: "", hostLinkPort: 3241)))
        #expect(link == VPhoneNetworkPlan.HostLink(
            port: 3241, macAddress: VPhoneIPv4Address(192, 168, 127, 2),
            serverAddress: VPhoneIPv4Address(192, 168, 127, 1), prefixLength: 24,
        ))
        // It follows a fixed subnet and steps over the guest and a moved gateway.
        let moved = NetworkConfig(mode: .nat, macAddress: "", ipv4: IPv4Config(address: "10.20.0.2", prefixLength: 16), hostLinkPort: 3241)
        #expect(try hostLink(moved)?.macAddress == VPhoneIPv4Address(10, 20, 0, 3))
        #expect(try hostLink(moved)?.prefixLength == 16)
        let gateway = NetworkConfig(
            mode: .tunnel, macAddress: "",
            ipv4: IPv4Config(address: "192.168.70.10", prefixLength: 24, router: "192.168.70.254"), hostLinkPort: 3241,
        )
        #expect(try hostLink(gateway)?.macAddress == VPhoneIPv4Address(192, 168, 70, 1))
        #expect(try hostLink(gateway)?.serverAddress == VPhoneIPv4Address(192, 168, 70, 254))
        #expect(try hostLink(NetworkConfig(mode: .nat, macAddress: "")) == nil)
    }

    @Test func `the host link waits while the network is off`() throws {
        let off = NetworkConfig(mode: .off, macAddress: "", hostLinkPort: 3241)
        #expect(try hostLink(off) == nil)
        let back = try VPhoneNetworking.merge(into: off, edit: VPhoneNetworkEdit(mode: .tunnel))
        #expect(try hostLink(back)?.port == 3241)
        // Its port is still checked while the network is off.
        #expect(throws: VPhoneNetworkingError.hostLinkPortTaken(3241)) {
            _ = try VPhoneNetworking.plan(NetworkConfig(
                mode: .off, macAddress: "", portForwards: [VPhoneNetworking.parsePortForward("tcp:3241:22")], hostLinkPort: 3241,
            ))
        }
    }

    @Test func `the host link is refused where it cannot work`() throws {
        #expect(throws: VPhoneNetworkingError.invalidHostLinkPort("70000")) {
            _ = try VPhoneNetworking.plan(NetworkConfig(mode: .nat, macAddress: "", hostLinkPort: 70000))
        }
        // A /30 holds only the gateway and the guest.
        #expect(throws: VPhoneNetworkingError.hostLinkNoAddress(subnet: "10.0.0.0/30")) {
            _ = try VPhoneNetworking.plan(NetworkConfig(
                mode: .nat, macAddress: "", ipv4: IPv4Config(address: "10.0.0.2", prefixLength: 30), hostLinkPort: 3241,
            ))
        }
        for forward in ["tcp:3241:22", "tcp:0.0.0.0:3241:22"] {
            #expect(throws: VPhoneNetworkingError.hostLinkPortTaken(3241)) {
                _ = try VPhoneNetworking.plan(NetworkConfig(
                    mode: .nat, macAddress: "", portForwards: [VPhoneNetworking.parsePortForward(forward)], hostLinkPort: 3241,
                ))
            }
        }
        // UDP, and TCP on another listening address, leave the port to the link.
        for forward in ["udp:3241:53", "tcp:192.168.1.5:3241:22"] {
            _ = try VPhoneNetworking.plan(NetworkConfig(
                mode: .nat, macAddress: "", portForwards: [VPhoneNetworking.parsePortForward(forward)], hostLinkPort: 3241,
            ))
        }
    }

    @Test func `the host link is edited, kept, summarized and stored`() throws {
        let on = try VPhoneNetworking.merge(into: .default, edit: VPhoneNetworkEdit(hostLinkPort: .some(3241)))
        #expect(on.hostLinkPort == 3241)
        #expect(VPhoneNetworking.describe(on) == "nat, host-link 127.0.0.1:3241")
        // Other edits leave it alone, a switch to none too.
        let forwarded = try VPhoneNetworking.merge(into: on, edit: VPhoneNetworkEdit(addForwards: [PortForward(hostPort: 8022, guestPort: 22)]))
        #expect(forwarded.hostLinkPort == 3241)
        let none = try VPhoneNetworking.merge(into: on, edit: VPhoneNetworkEdit(mode: .off))
        #expect(none.hostLinkPort == 3241)
        let off = try VPhoneNetworking.merge(into: on, edit: VPhoneNetworkEdit(hostLinkPort: .some(nil)))
        #expect(off.hostLinkPort == nil)
        let written = try PropertyListEncoder().encode(on)
        #expect(try PropertyListDecoder().decode(NetworkConfig.self, from: written) == on)
        #expect(try PropertyListDecoder().decode(NetworkConfig.self, from: PropertyListEncoder().encode(off)).hostLinkPort == nil)
    }

    // MARK: - Peer networking (--nat-peers)

    @Test func `nat and tunnel guests reach peers by default unless opted out`() throws {
        #expect(try VPhoneNetworking.plan(.default).reachesPeers)
        let natCfg = try #require(try VPhoneNetworking.userspaceConfiguration(for: .default))
        #expect(natCfg.reachesPeers)
        #expect(!natCfg.hasFixedAddress)
        #expect(natCfg.peerBaseDirectory != nil)

        let tunnelDefault = NetworkConfig(mode: .tunnel, macAddress: "")
        #expect(try VPhoneNetworking.plan(tunnelDefault).reachesPeers)
        let tunnelCfg = try #require(try VPhoneNetworking.userspaceConfiguration(for: tunnelDefault))
        #expect(tunnelCfg.reachesPeers)
        #expect(!tunnelCfg.hasFixedAddress)

        let isolated = try VPhoneNetworking.merge(into: .default, edit: VPhoneNetworkEdit(reachesPeers: false))
        #expect(isolated.reachesPeers == false)
        #expect(try !VPhoneNetworking.plan(isolated).reachesPeers)
        #expect(VPhoneNetworking.describe(isolated) == "nat, nat-peers off")
        let isolatedUserspace = try #require(try VPhoneNetworking.userspaceConfiguration(for: isolated))
        #expect(!isolatedUserspace.reachesPeers)

        let tunnelIsolated = try VPhoneNetworking.merge(into: tunnelDefault, edit: VPhoneNetworkEdit(reachesPeers: false))
        #expect(try !VPhoneNetworking.plan(tunnelIsolated).reachesPeers)
        #expect(VPhoneNetworking.describe(tunnelIsolated) == "tunnel, nat-peers off")

        let restored = try VPhoneNetworking.merge(into: isolated, edit: VPhoneNetworkEdit(reachesPeers: true))
        #expect(restored.reachesPeers == nil)
        #expect(try VPhoneNetworking.plan(restored).reachesPeers)
        #expect(VPhoneNetworking.describe(restored) == "nat")

        let off = NetworkConfig(mode: .off, macAddress: "")
        #expect(try !VPhoneNetworking.plan(off).reachesPeers)
    }
}
