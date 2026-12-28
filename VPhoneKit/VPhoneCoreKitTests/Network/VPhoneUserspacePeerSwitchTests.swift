import Darwin
import Foundation
import Testing
@testable import VPhoneCoreKit

/// End-to-end tests for `VPhoneUserspacePeerSwitch` and `VPhoneUserspacePeerLease`:
/// dynamic `flock` DHCP leases, L2 Ethernet frame switching (ARP, IPv4 mDNS,
/// IPv6 link-local/mDNS, unicast MAC learning), DHCP isolation, `--nat-peers off`,
/// dead-socket cleanup, and Network Conditioner bypass for peer traffic.
struct VPhoneUserspacePeerSwitchTests {
    private let broadcastMAC = VPhoneMACAddress([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    private let ipv4MDNSMAC = VPhoneMACAddress([0x01, 0x00, 0x5E, 0x00, 0x00, 0xFB])
    private let ipv6MDNSMAC = VPhoneMACAddress([0x33, 0x33, 0x00, 0x00, 0x00, 0xFB])
    private let macA = VPhoneMACAddress([0x02, 0x11, 0x22, 0x33, 0x44, 0x01])
    private let macB = VPhoneMACAddress([0x02, 0x11, 0x22, 0x33, 0x44, 0x02])
    private let macC = VPhoneMACAddress([0x02, 0x11, 0x22, 0x33, 0x44, 0x03])

    /// Short temporary directory under `/tmp` so `sockaddr_un.sun_path` stays
    /// far below Darwin's 104-byte limit.
    private func makeTempBaseDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp/vpt-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private final class PeerLink: @unchecked Sendable {
        let descriptor: Int32
        let network: VPhoneUserspaceNetwork

        init(
            configuration: VPhoneUserspaceNetworkConfiguration,
            replacing previous: VPhoneUserspaceNetwork? = nil,
        ) throws {
            var pair: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else {
                throw VPhoneUserspaceNetworkError.socketPairFailed(errno: errno)
            }
            descriptor = pair[0]
            network = try VPhoneUserspaceNetwork(
                configuration: configuration,
                replacing: previous,
                guestDescriptor: pair[0],
                hostDescriptor: pair[1],
            )
        }

        func start() { network.start() }
        func stop() { network.stop() }

        func write(_ frame: [UInt8]) {
            _ = frame.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
        }

        func read(timeout: TimeInterval = 2.0) -> [UInt8]? {
            var buffer = [UInt8](repeating: 0, count: 9216)
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                let count = recv(descriptor, &buffer, buffer.count, 0)
                if count > 0 {
                    return Array(buffer[0 ..< count])
                }
                usleep(5000)
            }
            return nil
        }

        /// Wait for a frame matching `predicate`, discarding unrelated frames.
        func readMatching(timeout: TimeInterval = 2.0, _ predicate: ([UInt8]) -> Bool) -> [UInt8]? {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                let remaining = max(0.01, deadline.timeIntervalSinceNow)
                guard let frame = read(timeout: min(remaining, 0.25)) else { continue }
                if predicate(frame) { return frame }
            }
            return nil
        }
    }

    private func makeConfig(
        baseDirectory: URL,
        guestAddress: VPhoneIPv4Address = VPhoneIPv4Address(192, 168, 127, 3),
        mac: VPhoneMACAddress? = nil,
        reachesPeers: Bool = true,
        hasFixedAddress: Bool = false,
    ) -> VPhoneUserspaceNetworkConfiguration {
        VPhoneUserspaceNetworkConfiguration(
            hostAddress: VPhoneIPv4Address(192, 168, 127, 1),
            guestAddress: guestAddress,
            guestMAC: mac,
            reachesPeers: reachesPeers,
            hasFixedAddress: hasFixedAddress,
            peerBaseDirectory: baseDirectory,
        )
    }

    private func dhcpFrame(
        mac: VPhoneMACAddress,
        type: VPhoneDHCPMessage.MessageType,
        xid: UInt32 = 0x1122_3344,
        clientAddress: VPhoneIPv4Address = .any,
        requestedAddress: VPhoneIPv4Address? = nil,
    ) -> [UInt8] {
        var message = [UInt8](repeating: 0, count: 236)
        message[0] = 1
        message[1] = 1
        message[2] = 6
        message[4] = UInt8(truncatingIfNeeded: xid >> 24)
        message[5] = UInt8(truncatingIfNeeded: xid >> 16)
        message[6] = UInt8(truncatingIfNeeded: xid >> 8)
        message[7] = UInt8(truncatingIfNeeded: xid)
        message[10] = 0x80
        message[12 ..< 16] = clientAddress.bytes[...]
        message[28 ..< 34] = mac.bytes[...]
        message += [0x63, 0x82, 0x53, 0x63]
        message += [53, 1, type.rawValue]
        if let requestedAddress {
            message += [50, 4] + requestedAddress.bytes
        }
        message.append(255)
        let udp = VPhoneUDPDatagram(
            sourcePort: VPhoneDHCPMessage.clientPort,
            destinationPort: VPhoneDHCPMessage.serverPort,
            payload: message,
        )
        let ip = VPhoneIPv4Packet(
            source: clientAddress,
            destination: .broadcast,
            proto: .udp,
            payload: udp.bytes(source: clientAddress, destination: .broadcast),
        )
        return VPhoneEthernetFrame(destination: broadcastMAC, source: mac, etherType: .ipv4, payload: ip.bytes).bytes
    }

    private func dhcpMessage(from frame: [UInt8]) -> VPhoneDHCPMessage? {
        guard let eth = VPhoneEthernetFrame(bytes: frame),
              eth.etherType == VPhoneEtherType.ipv4.rawValue,
              let ip = VPhoneIPv4Packet(bytes: eth.payload),
              let udp = VPhoneUDPDatagram(bytes: ip.payload)
        else { return nil }
        return VPhoneDHCPMessage(bytes: udp.payload)
    }

    private func dhcpAssignedIP(from frame: [UInt8]) -> VPhoneIPv4Address? {
        guard let eth = VPhoneEthernetFrame(bytes: frame),
              eth.etherType == VPhoneEtherType.ipv4.rawValue,
              let ip = VPhoneIPv4Packet(bytes: eth.payload),
              let udp = VPhoneUDPDatagram(bytes: ip.payload),
              udp.payload.count >= 20
        else { return nil }
        return VPhoneIPv4Address(udp.payload[16], udp.payload[17], udp.payload[18], udp.payload[19])
    }

    private func arpFrame(
        operation: UInt16,
        dstMAC: VPhoneMACAddress,
        senderMAC: VPhoneMACAddress,
        senderIP: VPhoneIPv4Address,
        targetMAC: VPhoneMACAddress = VPhoneMACAddress([0, 0, 0, 0, 0, 0]),
        targetIP: VPhoneIPv4Address,
    ) -> [UInt8] {
        let arp = VPhoneARPMessage(
            operation: operation,
            senderHardware: senderMAC,
            senderProtocol: senderIP,
            targetHardware: targetMAC,
            targetProtocol: targetIP,
        )
        return VPhoneEthernetFrame(destination: dstMAC, source: senderMAC, etherType: .arp, payload: arp.bytes).bytes
    }

    private func rawEthernetFrame(dst: VPhoneMACAddress, src: VPhoneMACAddress, etherType: UInt16, payload: [UInt8]) -> [UInt8] {
        dst.bytes + src.bytes + [UInt8(etherType >> 8), UInt8(etherType & 0xFF)] + payload
    }

    // MARK: - 1. Dynamic DHCP leases, release/reuse & inbound port forward

    @Test func `dynamic DHCP leases are unique, reused on stop, and used for inbound forwarding`() throws {
        let baseDir = try makeTempBaseDirectory()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let linkA = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macA))
        let linkB = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macB))
        defer {
            linkA.stop()
            linkB.stop()
        }
        linkA.start()
        linkB.start()

        #expect(linkA.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 3))
        #expect(linkB.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 4))

        // Verify DHCP OFFER and ACK hand out each VM's leased IP.
        linkA.write(dhcpFrame(mac: macA, type: .discover))
        let offerA = try #require(linkA.read())
        #expect(dhcpAssignedIP(from: offerA) == VPhoneIPv4Address(192, 168, 127, 3))

        linkB.write(dhcpFrame(mac: macB, type: .request))
        let ackB = try #require(linkB.read())
        #expect(dhcpAssignedIP(from: ackB) == VPhoneIPv4Address(192, 168, 127, 4))

        // Verify inbound UDP port forwarding targets linkB's leased .4 address.
        var client = sockaddr_in()
        client.sin_family = sa_family_t(AF_INET)
        client.sin_port = UInt16(54321).bigEndian
        client.sin_addr = in_addr(s_addr: VPhoneIPv4Address(127, 0, 0, 1).raw.bigEndian)
        linkB.network.receiveInbound(udp: Array("hello".utf8), from: client, listener: -1, guestPort: 9999)
        let forwarded = try #require(linkB.read())
        let forwardedEth = try #require(VPhoneEthernetFrame(bytes: forwarded))
        let forwardedIP = try #require(VPhoneIPv4Packet(bytes: forwardedEth.payload))
        #expect(forwardedIP.destination == VPhoneIPv4Address(192, 168, 127, 4))

        // Stopping linkA releases .3 so a third VM reclaims it immediately.
        linkA.stop()
        let linkC = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macC))
        defer { linkC.stop() }
        linkC.start()
        #expect(linkC.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 3))
    }

    // MARK: - 2. Fixed IP reservation

    @Test func `fixed IP reserves its lease slot so a DHCP peer skips it`() throws {
        let baseDir = try makeTempBaseDirectory()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let fixed = try PeerLink(configuration: makeConfig(
            baseDirectory: baseDir,
            guestAddress: VPhoneIPv4Address(192, 168, 127, 3),
            mac: macA,
            hasFixedAddress: true,
        ))
        let dhcp = try PeerLink(configuration: makeConfig(
            baseDirectory: baseDir,
            mac: macB,
            hasFixedAddress: false,
        ))
        let conflictingFixed = try PeerLink(configuration: makeConfig(
            baseDirectory: baseDir,
            guestAddress: VPhoneIPv4Address(192, 168, 127, 3),
            mac: macC,
            hasFixedAddress: true,
        ))
        defer {
            fixed.stop()
            dhcp.stop()
            conflictingFixed.stop()
        }

        #expect(fixed.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 3))
        #expect(dhcp.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 4))
        #expect(conflictingFixed.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 3))
    }

    // MARK: - 3. Cross-peer ARP without duplicate gateway reply

    @Test func `ARP resolves peer IP across instances and never double-answers gateway`() throws {
        let baseDir = try makeTempBaseDirectory()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let linkA = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macA))
        let linkB = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macB))
        defer {
            linkA.stop()
            linkB.stop()
        }
        linkA.start()
        linkB.start()

        let ipA = linkA.network.configuration.guestAddress
        let ipB = linkB.network.configuration.guestAddress

        // A asks who has B -> B receives ARP request and replies directly to A.
        linkA.write(arpFrame(
            operation: VPhoneARPMessage.request,
            dstMAC: broadcastMAC,
            senderMAC: macA,
            senderIP: ipA,
            targetIP: ipB,
        ))
        let receivedReq = try #require(linkB.read())
        let reqEth = try #require(VPhoneEthernetFrame(bytes: receivedReq))
        let reqARP = try #require(VPhoneARPMessage(bytes: reqEth.payload))
        #expect(reqARP.operation == VPhoneARPMessage.request)
        #expect(reqARP.senderHardware == macA)
        #expect(reqARP.targetProtocol == ipB)

        linkB.write(arpFrame(
            operation: VPhoneARPMessage.reply,
            dstMAC: macA,
            senderMAC: macB,
            senderIP: ipB,
            targetMAC: macA,
            targetIP: ipA,
        ))
        let receivedReply = try #require(linkA.read())
        let replyEth = try #require(VPhoneEthernetFrame(bytes: receivedReply))
        let replyARP = try #require(VPhoneARPMessage(bytes: replyEth.payload))
        #expect(replyEth.source == macB)
        #expect(replyARP.operation == VPhoneARPMessage.reply)
        #expect(replyARP.senderHardware == macB)
        #expect(replyARP.senderProtocol == ipB)

        // A asks who has gateway .1 -> only A's responder answers (no duplicate from B).
        linkA.write(arpFrame(
            operation: VPhoneARPMessage.request,
            dstMAC: broadcastMAC,
            senderMAC: macA,
            senderIP: ipA,
            targetIP: VPhoneIPv4Address(192, 168, 127, 1),
        ))
        let gwReply = try #require(linkA.read())
        let gwEth = try #require(VPhoneEthernetFrame(bytes: gwReply))
        #expect(gwEth.source == .gateway)
        #expect(linkA.read(timeout: 0.2) == nil)
    }

    // MARK: - 4. IPv4 mDNS & IPv6 link-local / mDNS

    @Test func `IPv4 mDNS and IPv6 link-local / mDNS frames cross between peers`() throws {
        let baseDir = try makeTempBaseDirectory()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let linkA = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macA))
        let linkB = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macB))
        defer {
            linkA.stop()
            linkB.stop()
        }
        linkA.start()
        linkB.start()

        // IPv4 mDNS (224.0.0.251:5353, _nrd._tcp)
        let mdnsPayload = Array("_nrd._tcp.local".utf8)
        let mdnsUDP = VPhoneUDPDatagram(sourcePort: 5353, destinationPort: 5353, payload: mdnsPayload)
        let mdnsIP = VPhoneIPv4Packet(
            source: linkA.network.configuration.guestAddress,
            destination: VPhoneIPv4Address(224, 0, 0, 251),
            proto: .udp,
            payload: mdnsUDP.bytes(source: linkA.network.configuration.guestAddress, destination: VPhoneIPv4Address(224, 0, 0, 251)),
        )
        let mdnsFrame = VPhoneEthernetFrame(destination: ipv4MDNSMAC, source: macA, etherType: .ipv4, payload: mdnsIP.bytes).bytes
        linkA.write(mdnsFrame)
        let gotMDNS = try #require(linkB.read())
        #expect(gotMDNS == mdnsFrame)

        // IPv6 mDNS multicast (EtherType 0x86DD, 33:33:00:00:00:fb, _btvc._tcp)
        let ipv6MulticastPayload = [UInt8](repeating: 0x60, count: 40) + Array("_btvc._tcp.local".utf8)
        let ipv6MulticastFrame = rawEthernetFrame(dst: ipv6MDNSMAC, src: macA, etherType: 0x86DD, payload: ipv6MulticastPayload)
        linkA.write(ipv6MulticastFrame)
        let gotIPv6Mcast = try #require(linkB.read())
        #expect(gotIPv6Mcast == ipv6MulticastFrame)

        // IPv6 link-local unicast (B -> A)
        let ipv6UnicastPayload = [UInt8](repeating: 0x60, count: 40) + Array("fe80-reply".utf8)
        let ipv6UnicastFrame = rawEthernetFrame(dst: macA, src: macB, etherType: 0x86DD, payload: ipv6UnicastPayload)
        linkB.write(ipv6UnicastFrame)
        let gotIPv6Unicast = try #require(linkA.read())
        #expect(gotIPv6Unicast == ipv6UnicastFrame)
    }

    // MARK: - 5. DHCP isolation

    @Test func `DHCP broadcasts never leak to other peers`() throws {
        let baseDir = try makeTempBaseDirectory()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let linkA = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macA))
        let linkB = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macB))
        defer {
            linkA.stop()
            linkB.stop()
        }
        linkA.start()
        linkB.start()

        linkA.write(dhcpFrame(mac: macA, type: .discover))
        let offerA = try #require(linkA.read())
        #expect(dhcpAssignedIP(from: offerA) == VPhoneIPv4Address(192, 168, 127, 3))
        #expect(linkB.read(timeout: 0.25) == nil)
    }

    // MARK: - 6. MAC learning & responder bypass

    @Test func `unicast TCP frames use MAC learning without flooding third peers or triggering local RST`() throws {
        let baseDir = try makeTempBaseDirectory()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let linkA = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macA))
        let linkB = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macB))
        let linkC = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macC))
        defer {
            linkA.stop()
            linkB.stop()
            linkC.stop()
        }
        linkA.start()
        linkB.start()
        linkC.start()

        // B announces itself via multicast so A learns macB -> peerB.
        let announce = rawEthernetFrame(dst: ipv6MDNSMAC, src: macB, etherType: 0x86DD, payload: [0x60, 0x00, 0x00, 0x00])
        linkB.write(announce)
        _ = try #require(linkA.read())
        _ = try #require(linkC.read())

        // A sends unicast TCP SYN directly to macB.
        let syn = VPhoneTCPSegment(
            sourcePort: 50000,
            destinationPort: 62078,
            sequenceNumber: 100,
            acknowledgmentNumber: 0,
            flags: VPhoneTCPFlags.syn,
            windowSize: 65535,
        )
        let ipA = linkA.network.configuration.guestAddress
        let ipB = linkB.network.configuration.guestAddress
        let synIP = VPhoneIPv4Packet(
            source: ipA,
            destination: ipB,
            proto: .tcp,
            payload: syn.bytes(source: ipA, destination: ipB),
        )
        let synFrame = VPhoneEthernetFrame(destination: macB, source: macA, etherType: .ipv4, payload: synIP.bytes).bytes
        linkA.write(synFrame)

        // B receives the TCP SYN intact.
        let gotB = try #require(linkB.read())
        #expect(gotB == synFrame)

        // C does NOT receive the learned unicast frame, and A gets no spurious RST.
        #expect(linkC.read(timeout: 0.25) == nil)
        #expect(linkA.read(timeout: 0.25) == nil)
    }

    // MARK: - 7. Opt-out isolation (--nat-peers off)

    @Test func `opt-out isolation prevents peer traffic while still avoiding DHCP IP conflicts`() throws {
        let baseDir = try makeTempBaseDirectory()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let linkA = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macA, reachesPeers: true))
        let isolated = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macB, reachesPeers: false))
        defer {
            linkA.stop()
            isolated.stop()
        }
        linkA.start()
        isolated.start()

        #expect(linkA.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 3))
        #expect(isolated.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 4))

        let frameFromA = rawEthernetFrame(dst: ipv6MDNSMAC, src: macA, etherType: 0x86DD, payload: [0x60, 1, 2, 3])
        linkA.write(frameFromA)
        #expect(isolated.read(timeout: 0.2) == nil)

        let frameFromIsolated = rawEthernetFrame(dst: ipv6MDNSMAC, src: macB, etherType: 0x86DD, payload: [0x60, 4, 5, 6])
        isolated.write(frameFromIsolated)
        #expect(linkA.read(timeout: 0.2) == nil)
    }

    // MARK: - 8. Dead socket cleanup & Network Conditioner bypass

    @Test func `dead peer sockets are cleaned up lazily and peer frames bypass offline conditioner`() throws {
        let baseDir = try makeTempBaseDirectory()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let linkA = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macA))
        let linkB = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macB))
        defer {
            linkA.stop()
            linkB.stop()
        }

        // Plant a dead bound AF_UNIX socket file (simulating a kill -9 VM crash).
        let subnetDir = VPhoneUserspacePeerDirectory.subnetDirectory(
            baseDirectory: baseDir,
            subnet: linkA.network.configuration.subnet,
        )
        try FileManager.default.createDirectory(at: subnetDir, withIntermediateDirectories: true)
        let stalePath = subnetDir.appendingPathComponent("dead-9999.s").path
        let staleFD = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
        #expect(staleFD >= 0)
        var staleAddr = sockaddr_un()
        staleAddr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(stalePath.utf8)
        withUnsafeMutableBytes(of: &staleAddr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in pathBytes.enumerated() { raw[i] = b }
        }
        let staleLen = socklen_t(MemoryLayout<sockaddr_un>.offset(of: \.sun_path)! + pathBytes.count + 1)
        staleAddr.sun_len = UInt8(staleLen)
        let bound = withUnsafePointer(to: &staleAddr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(staleFD, $0, staleLen)
            }
        }
        #expect(bound == 0)
        close(staleFD) // closed without unlink -> ECONNREFUSED on sendto
        #expect(FileManager.default.fileExists(atPath: stalePath))

        linkA.start()
        linkB.start()

        // Put linkA in offline conditioner mode: other VMs must still stay reachable.
        var offline = VPhoneNetworkCondition()
        offline.enabled = true
        offline.offline = true
        linkA.network.setCondition(offline)

        let probe = rawEthernetFrame(dst: ipv6MDNSMAC, src: macA, etherType: 0x86DD, payload: [0x60, 0xAA, 0xBB])
        linkA.write(probe)
        let gotB = try #require(linkB.read())
        #expect(gotB == probe)

        // The stale socket file should have been unlinked on ECONNREFUSED.
        #expect(!FileManager.default.fileExists(atPath: stalePath))

        // Return traffic from B to offline A also arrives.
        let reply = rawEthernetFrame(dst: macA, src: macB, etherType: 0x86DD, payload: [0x60, 0xCC, 0xDD])
        linkB.write(reply)
        let gotA = try #require(linkA.read())
        #expect(gotA == reply)
    }

    // MARK: - 9. Runtime mode switch lease handover & rollback

    @Test func `runtime replacement preserves DHCP lease, fixed IP lock, rollback safety, and peer switch`() throws {
        let baseDir = try makeTempBaseDirectory()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        // 1. Standalone DHCP VM starts at .3.
        let linkA = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macA))
        linkA.start()
        defer { linkA.stop() }
        #expect(linkA.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 3))

        // 2. Rollback path: aborting a replacement before commit must keep linkA's .3 lock intact.
        let aborted = try PeerLink(
            configuration: makeConfig(baseDirectory: baseDir, mac: macA),
            replacing: linkA.network,
        )
        #expect(aborted.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 3))
        aborted.start()
        aborted.stop()

        let linkB = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macB))
        linkB.start()
        defer { linkB.stop() }
        #expect(linkB.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 4))

        // 3. Committed DHCP replacement for linkA (simulating nat -> tunnel while linkB holds .4):
        //    address stays .3 (never hops to .5) and remains locked after linkA stops.
        let replacementA = try PeerLink(
            configuration: makeConfig(baseDirectory: baseDir, mac: macA),
            replacing: linkA.network,
        )
        defer { replacementA.stop() }
        #expect(replacementA.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 3))
        replacementA.start()
        VPhoneUserspaceNetwork.completeReplacement(old: linkA.network, new: replacementA.network)

        let linkC = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macC))
        defer { linkC.stop() }
        #expect(linkC.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 5))

        // Peer switch started cleanly after old stopped; L2 frames flow between replacementA and linkB.
        let probe = rawEthernetFrame(dst: ipv6MDNSMAC, src: macA, etherType: 0x86DD, payload: [0x60, 0x10, 0x20])
        replacementA.write(probe)
        let received = try #require(linkB.readMatching { $0 == probe })
        #expect(received == probe)

        // 4. Fixed --ip replacement keeps the same address and keeps its flock reserved
        //    so a subsequent DHCP peer starting at that address skips it.
        let fixedIP = VPhoneIPv4Address(192, 168, 127, 50)
        let fixedOld = try PeerLink(configuration: makeConfig(
            baseDirectory: baseDir,
            guestAddress: fixedIP,
            mac: macA,
            hasFixedAddress: true,
        ))
        fixedOld.start()
        defer { fixedOld.stop() }

        let fixedNew = try PeerLink(
            configuration: makeConfig(
                baseDirectory: baseDir,
                guestAddress: fixedIP,
                mac: macA,
                hasFixedAddress: true,
            ),
            replacing: fixedOld.network,
        )
        defer { fixedNew.stop() }
        #expect(fixedNew.network.configuration.guestAddress == fixedIP)
        fixedNew.start()
        VPhoneUserspaceNetwork.completeReplacement(old: fixedOld.network, new: fixedNew.network)

        let dhcpAt50 = try PeerLink(configuration: makeConfig(
            baseDirectory: baseDir,
            guestAddress: fixedIP,
            mac: macC,
            hasFixedAddress: false,
        ))
        defer { dhcpAt50.stop() }
        #expect(dhcpAt50.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 51))
    }

    // MARK: - 10. Warm snapshot lease shift -> DHCPNAK -> rebind + inbound forward

    @Test func `snapshot load with taken prior lease NAKs stale request and forwards to rebound guest`() throws {
        let baseDir = try makeTempBaseDirectory()
        defer { try? FileManager.default.removeItem(at: baseDir) }

        // Peer A holds .3. Peer B loads a snapshot that preferred .3 and therefore leases .4.
        let linkA = try PeerLink(configuration: makeConfig(baseDirectory: baseDir, mac: macA))
        let linkB = try PeerLink(configuration: makeConfig(
            baseDirectory: baseDir,
            guestAddress: VPhoneIPv4Address(192, 168, 127, 3),
            mac: macB,
            hasFixedAddress: false,
        ))
        defer {
            linkA.stop()
            linkB.stop()
        }
        linkA.start()
        linkB.start()
        #expect(linkA.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 3))
        #expect(linkB.network.configuration.guestAddress == VPhoneIPv4Address(192, 168, 127, 4))

        // Resumed guest in INIT-REBOOT requests its old .3 address -> must get DHCPNAK.
        linkB.write(dhcpFrame(
            mac: macB,
            type: .request,
            xid: 0xABCD_0001,
            requestedAddress: VPhoneIPv4Address(192, 168, 127, 3),
        ))
        let nakFrame = try #require(linkB.read())
        let nak = try #require(dhcpMessage(from: nakFrame))
        #expect(nak.messageType == .nak)
        #expect(dhcpAssignedIP(from: nakFrame) == .any)

        // Guest then discovers and requests the new .4 lease -> OFFER + ACK for .4.
        linkB.write(dhcpFrame(mac: macB, type: .discover, xid: 0xABCD_0002))
        let offerFrame = try #require(linkB.read())
        #expect(dhcpMessage(from: offerFrame)?.messageType == .offer)
        #expect(dhcpAssignedIP(from: offerFrame) == VPhoneIPv4Address(192, 168, 127, 4))

        linkB.write(dhcpFrame(
            mac: macB,
            type: .request,
            xid: 0xABCD_0002,
            requestedAddress: VPhoneIPv4Address(192, 168, 127, 4),
        ))
        let ackFrame = try #require(linkB.read())
        #expect(dhcpMessage(from: ackFrame)?.messageType == .ack)
        #expect(dhcpAssignedIP(from: ackFrame) == VPhoneIPv4Address(192, 168, 127, 4))

        // Inbound port-forwarded datagram targets the rebound .4 address.
        var client = sockaddr_in()
        client.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        client.sin_family = sa_family_t(AF_INET)
        client.sin_port = UInt16(54322).bigEndian
        client.sin_addr = in_addr(s_addr: VPhoneIPv4Address(127, 0, 0, 1).raw.bigEndian)
        linkB.network.receiveInbound(udp: Array("snap".utf8), from: client, listener: -1, guestPort: 8080)
        let forwarded = try #require(linkB.read())
        let forwardedEth = try #require(VPhoneEthernetFrame(bytes: forwarded))
        let forwardedIP = try #require(VPhoneIPv4Packet(bytes: forwardedEth.payload))
        #expect(forwardedIP.destination == VPhoneIPv4Address(192, 168, 127, 4))
    }
}
