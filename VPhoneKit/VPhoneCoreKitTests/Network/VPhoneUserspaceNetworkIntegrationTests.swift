import Foundation
import Testing
@testable import VPhoneCoreKit

/// End-to-end tests for the frame loop.
///
/// Where `VPhoneUserspaceNetworkTests` feeds the responder directly, these drive
/// the real thing: a socket pair, a `DispatchSourceRead`, the shared serial
/// queue, and both forwarders behind it.
///
/// That distinction is the point. The frame-loop bugs found against a real guest
/// -- a blocking read that parked the queue so replies were never drained, a
/// `start()` that deadlocked the queue against the forwarders it owns -- passed
/// every direct test and appeared only once a real event loop was involved.
struct VPhoneUserspaceNetworkIntegrationTests {
    private let configuration = VPhoneUserspaceNetworkConfiguration.default
    private let guestMAC = VPhoneMACAddress([0x02, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE])
    private let broadcastMAC = VPhoneMACAddress([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])

    // MARK: - Standing in for the guest's NIC

    /// The guest's end of the socket pair, plus the network under test. Playing
    /// vphone-hv's VirtIO-net device is all this has to do: write frames in,
    /// read frames out.
    private final class GuestLink: @unchecked Sendable {
        let descriptor: Int32
        let network: VPhoneUserspaceNetwork

        init(configuration: VPhoneUserspaceNetworkConfiguration) throws {
            var pair: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else {
                throw GuestLinkError.socketPairFailed(errno: errno)
            }
            descriptor = pair[0]
            // The network owns the guest's end and closes it when it goes
            // away, not on stop(); we keep using the same descriptor.
            network = try VPhoneUserspaceNetwork(
                configuration: configuration,
                guestDescriptor: pair[0],
                hostDescriptor: pair[1],
            )
        }

        func start() {
            network.start()
        }

        func stop() {
            network.stop()
        }

        /// Put a frame on the wire the way the guest's NIC would.
        func write(_ frame: [UInt8]) {
            _ = frame.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
        }

        /// The next frame, or nil if one does not arrive in time.
        ///
        /// The descriptor is non-blocking, so this polls rather than parking.
        func read(timeout: TimeInterval = 3) -> [UInt8]? {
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

        enum GuestLinkError: Swift.Error { case socketPairFailed(errno: Int32) }
    }

    /// A mutex box, for state a background queue has to touch.
    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value

        init(_ value: Value) {
            self.value = value
        }

        func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }
    }

    // MARK: - Frames, from the guest's point of view

    private func dhcpFrame(type: VPhoneDHCPMessage.MessageType, transactionID: UInt32 = 0x1234_5678) -> [UInt8] {
        var message = [UInt8](repeating: 0, count: 236)
        message[0] = 1 // BOOTREQUEST
        message[1] = 1 // Ethernet
        message[2] = 6 // hardware address length
        message[4] = UInt8(truncatingIfNeeded: transactionID >> 24)
        message[5] = UInt8(truncatingIfNeeded: transactionID >> 16)
        message[6] = UInt8(truncatingIfNeeded: transactionID >> 8)
        message[7] = UInt8(truncatingIfNeeded: transactionID)
        message[10] = 0x80 // broadcast
        message[28 ..< 34] = guestMAC.bytes[...]
        message += [0x63, 0x82, 0x53, 0x63]
        message += [53, 1, type.rawValue, 255]
        let datagram = VPhoneUDPDatagram(
            sourcePort: VPhoneDHCPMessage.clientPort,
            destinationPort: VPhoneDHCPMessage.serverPort,
            payload: message,
        )
        return VPhoneEthernetFrame(
            destination: broadcastMAC,
            source: guestMAC,
            etherType: .ipv4,
            payload: VPhoneIPv4Packet(
                source: .any,
                destination: .broadcast,
                proto: .udp,
                payload: datagram.bytes(source: .any, destination: .broadcast),
            ).bytes,
        ).bytes
    }

    private func arpFrame() -> [UInt8] {
        let message = VPhoneARPMessage(
            operation: VPhoneARPMessage.request,
            senderHardware: guestMAC,
            senderProtocol: configuration.guestAddress,
            targetHardware: VPhoneMACAddress([0, 0, 0, 0, 0, 0]),
            targetProtocol: configuration.hostAddress,
        )
        return VPhoneEthernetFrame(
            destination: broadcastMAC,
            source: guestMAC,
            etherType: .arp,
            payload: message.bytes,
        ).bytes
    }

    private func icmpEchoFrame(identifier: UInt16 = 0xBEEF, sequence: UInt16 = 1) -> [UInt8] {
        var message: [UInt8] = [8, 0, 0, 0] // echo request, checksum placeholder
        message += [UInt8(identifier >> 8), UInt8(truncatingIfNeeded: identifier)]
        message += [UInt8(sequence >> 8), UInt8(truncatingIfNeeded: sequence)]
        message += Array("vphone".utf8)
        let sum = VPhoneInternetChecksum.compute(message)
        message[2] = UInt8(sum >> 8)
        message[3] = UInt8(sum & 0xFF)
        return VPhoneEthernetFrame(
            destination: .gateway,
            source: guestMAC,
            etherType: .ipv4,
            payload: VPhoneIPv4Packet(
                source: configuration.guestAddress,
                destination: configuration.hostAddress,
                proto: .icmp,
                payload: message,
            ).bytes,
        ).bytes
    }

    // MARK: - Tests

    @Test func `conditioner presets survive toggles and numeric overrides are atomic`() throws {
        let initial = VPhoneNetworkCondition()
        #expect(VPhoneNetworkCondition.presets.count == 9)
        for preset in VPhoneNetworkCondition.presets {
            let selected = try #require(initial.updating(["profile": preset.id]))
            #expect(selected.profile == preset.id)
            #expect(selected.isValid)
            #expect(selected.updating(selected.status) == selected)
            let toggled = try #require(selected.updating(["enabled": true, "offline": true]))
            #expect(toggled.profile == preset.id)
            #expect(toggled.updating(["enabled": true]) == toggled)
            #expect(toggled.updating(["reset": true]) == initial)
        }
        let edge = try #require(initial.updating(["profile": "edge"]))
        #expect(edge.updating(["download_mbps": 0.24]) == edge)
        let custom = try #require(initial.updating(["profile": "edge", "inbound_ms": 55]))
        #expect(custom.profile == "custom")
        #expect(custom.outboundMS == 300)
        #expect(custom.inboundMS == 55)
        let invalid: [[String: Any]] = [
            ["enabled": 1], ["jitter_ms": true], ["offline": "yes"], ["profile": "unknown"],
            ["reset": true, "enabled": true], ["profile": "lte", "outbound_loss": 101],
            ["upload_mbps": 10001], ["enabled": true, "typo": 0],
        ]
        for params in invalid {
            #expect(edge.updating(params) == nil)
        }
    }

    @Test func `selecting a preset clears offline mode unless offline is explicitly set`() throws {
        let offline = try #require(VPhoneNetworkCondition().updating(["enabled": true, "offline": true]))
        #expect(offline.offline)

        let cleared = try #require(offline.updating(["profile": "poor-wifi"]))
        #expect(cleared.profile == "poor-wifi")
        #expect(!cleared.offline)
        #expect(cleared.enabled)

        let keptOffline = try #require(VPhoneNetworkCondition().updating(["profile": "poor-wifi", "offline": true]))
        #expect(keptOffline.profile == "poor-wifi")
        #expect(keptOffline.offline)
    }

    @Test func `live rate edits preserve queued frames and delivery order`() throws {
        let queue = DispatchQueue(label: "condition.test")
        var frames: [UInt8] = []
        let fifo = VPhoneFrameQueue(queue: queue) { frames.append($0[0]) }
        queue.sync {
            fifo.submit([1], mbps: 0, latency: 100, jitter: 0, loss: 0)
            fifo.submit([2], mbps: 0, latency: 0, jitter: 0, loss: 0)
            #expect(frames.isEmpty)
        }
        usleep(250_000)
        queue.sync { #expect(frames == [1, 2]) }
    }

    @Test func `unrelated edits preserve delayed packets and disconnect clears them`() throws {
        let link = try GuestLink(configuration: configuration)
        link.start()
        defer { link.stop() }
        var profile = VPhoneNetworkCondition()
        profile.enabled = true
        profile.outboundMS = 200
        link.network.setCondition(profile)
        for disconnect in [false, true] {
            link.write(dhcpFrame(type: .discover))
            #expect(link.read(timeout: 0.06) == nil)
            profile.inboundMS += 5
            link.network.setCondition(profile)
            if disconnect { link.network.clearPendingFrames() }
            let reply = link.read(timeout: 0.5)
            #expect((reply == nil) == disconnect)
        }
    }

    @Test func `conditioning is directional and local to one NIC`() throws {
        let link = try GuestLink(configuration: configuration)
        let other = try GuestLink(configuration: configuration)
        link.start()
        other.start()
        defer { link.stop(); other.stop() }
        let frame = dhcpFrame(type: .discover)
        var profile = VPhoneNetworkCondition()
        profile.enabled = true
        for direction in [\VPhoneNetworkCondition.inboundLoss, \.outboundLoss] {
            profile[keyPath: direction] = 100
            link.network.setCondition(profile)
            link.write(frame)
            #expect(link.read(timeout: 0.1) == nil)
            profile[keyPath: direction] = 0
        }
        profile.offline = true
        link.network.setCondition(profile)
        link.write(frame)
        other.write(frame)
        #expect(other.read() != nil)
        #expect(link.read(timeout: 0.1) == nil)
        profile.enabled = false
        link.network.setCondition(profile)
        link.write(frame)
        #expect(link.read() != nil)
    }

    @Test func `both directions add delay and reset discards queued frames`() throws {
        let link = try GuestLink(configuration: configuration)
        link.start()
        defer { link.stop() }
        let frame = dhcpFrame(type: .discover)
        var profile = VPhoneNetworkCondition()
        profile.enabled = true
        profile.inboundMS = 60
        profile.outboundMS = 60
        profile.jitterMS = 5
        link.network.setCondition(profile)
        link.write(frame)
        #expect(link.read(timeout: 0.09) == nil)
        #expect(link.read() != nil)
        profile.uploadMbps = 0.01
        profile.inboundMS = 0
        profile.outboundMS = 0
        link.network.setCondition(profile)
        link.write(frame)
        #expect(link.read(timeout: 0.1) == nil)
        link.network.setCondition(.init())
        #expect(link.read(timeout: 0.35) == nil)
        link.write(frame)
        #expect(link.read() != nil)
    }

    @Test func `each rate limit accounts for frame size`() throws {
        let link = try GuestLink(configuration: configuration)
        link.start()
        defer { link.stop() }
        let frame = dhcpFrame(type: .discover)
        for rate in [\VPhoneNetworkCondition.downloadMbps, \.uploadMbps] {
            var profile = VPhoneNetworkCondition()
            profile.enabled = true
            profile[keyPath: rate] = 0.01
            link.network.setCondition(profile)
            link.write(frame)
            #expect(link.read(timeout: 0.1) == nil)
            #expect(link.read() != nil)
        }
    }

    @Test func `reject invalid rates delays and loss`() {
        var profile = VPhoneNetworkCondition()
        #expect(profile.isValid)
        for key in [\VPhoneNetworkCondition.downloadMbps, \.uploadMbps, \.inboundMS, \.outboundMS, \.jitterMS, \.inboundLoss, \.outboundLoss] {
            for invalid in [Double.nan, .infinity, -1, 10001] {
                profile[keyPath: key] = invalid
                #expect(!profile.isValid)
            }
            profile[keyPath: key] = 0
        }
        profile.uploadMbps = 0.0001
        #expect(!profile.isValid)
        profile.uploadMbps = 0
        profile.inboundLoss = 101
        #expect(!profile.isValid)
    }

    /// The whole DHCP exchange has to work through the loop, not just through
    /// the responder: the guest cannot reach anything until it has a lease.
    @Test func `a DHCP exchange completes through the real frame loop`() throws {
        let link = try GuestLink(configuration: configuration)
        link.start()
        defer { link.stop() }

        link.write(dhcpFrame(type: .discover))
        let offer = try #require(link.read(), "no offer came back through the loop")
        let offerEthernet = try #require(VPhoneEthernetFrame(bytes: offer))
        let offerPacket = try #require(VPhoneIPv4Packet(bytes: offerEthernet.payload))
        let offerDatagram = try #require(VPhoneUDPDatagram(bytes: offerPacket.payload))
        let offerMessage = try #require(VPhoneDHCPMessage(bytes: offerDatagram.payload))
        #expect(offerMessage.messageType == .offer)

        link.write(dhcpFrame(type: .request))
        let ack = try #require(link.read(), "no ack came back through the loop")
        let ackEthernet = try #require(VPhoneEthernetFrame(bytes: ack))
        let ackPacket = try #require(VPhoneIPv4Packet(bytes: ackEthernet.payload))
        let ackDatagram = try #require(VPhoneUDPDatagram(bytes: ackPacket.payload))
        let ackMessage = try #require(VPhoneDHCPMessage(bytes: ackDatagram.payload))
        #expect(ackMessage.messageType == .ack)
    }

    /// A VM's fixed address replaces the default: the lease, the mask and the
    /// resolvers all come from its configuration.
    @Test func `a configured address is what DHCP hands out`() throws {
        let custom = VPhoneUserspaceNetworkConfiguration(
            hostAddress: VPhoneIPv4Address(10, 20, 0, 1),
            guestAddress: VPhoneIPv4Address(10, 20, 0, 5),
            prefixLength: 16,
            dnsServers: [VPhoneIPv4Address(1, 1, 1, 1), VPhoneIPv4Address(9, 9, 9, 9)],
        )
        let link = try GuestLink(configuration: custom)
        link.start()
        defer { link.stop() }

        link.write(dhcpFrame(type: .discover))
        let offer = try #require(link.read(), "no offer came back through the loop")
        let ethernet = try #require(VPhoneEthernetFrame(bytes: offer))
        let packet = try #require(VPhoneIPv4Packet(bytes: ethernet.payload))
        let datagram = try #require(VPhoneUDPDatagram(bytes: packet.payload))
        #expect(Array(datagram.payload[16 ..< 20]) == [10, 20, 0, 5])
        let options = Array(datagram.payload[240...])
        func option(_ code: UInt8) -> [UInt8]? {
            var index = 0
            while index + 1 < options.count, options[index] != 255 {
                let length = Int(options[index + 1])
                if options[index] == code {
                    return Array(options[(index + 2) ..< (index + 2 + length)])
                }
                index += 2 + length
            }
            return nil
        }
        #expect(option(1) == [255, 255, 0, 0])
        #expect(option(3) == [10, 20, 0, 1])
        #expect(option(6) == [1, 1, 1, 1, 9, 9, 9, 9])
    }

    /// ARP and ICMP come back too -- they are the guest's other two ways of
    /// finding out whether the link is alive at all.
    @Test func `ARP and ping are answered through the real frame loop`() throws {
        let link = try GuestLink(configuration: configuration)
        link.start()
        defer { link.stop() }

        link.write(arpFrame())
        let arp = try #require(link.read(), "ARP went unanswered")
        let arpEthernet = try #require(VPhoneEthernetFrame(bytes: arp))
        #expect(arpEthernet.etherType == VPhoneEtherType.arp.rawValue)

        link.write(icmpEchoFrame())
        let ping = try #require(link.read(), "ping went unanswered")
        let pingEthernet = try #require(VPhoneEthernetFrame(bytes: ping))
        let pingPacket = try #require(VPhoneIPv4Packet(bytes: pingEthernet.payload))
        #expect(pingPacket.proto == VPhoneIPProtocol.icmp.rawValue)
    }

    /// The regression test for the blocking read.
    ///
    /// `drain` loops until `recv` reports EAGAIN and everything shares one serial
    /// queue. On a blocking socket the loop parks in `recv` the moment the guest
    /// goes quiet -- which is exactly when the guest is waiting for a reply, so
    /// the reply is never read. The guest saw DNS queries leave and no answers
    /// come back. Going quiet between exchanges is what makes this test read.
    @Test func `the loop keeps draining after the guest goes quiet`() async throws {
        let link = try GuestLink(configuration: configuration)
        link.start()
        defer { link.stop() }

        for round in 1 ... 3 {
            link.write(dhcpFrame(type: .discover))
            let reply = link.read()
            #expect(reply != nil, "round \(round) went unanswered after a period of silence")
            // Silence is the condition under test.
            try await Task.sleep(for: .milliseconds(700))
        }
    }

    /// The regression test for the start-up deadlock.
    ///
    /// `start()` runs on the network's serial queue and calls into the forwarders
    /// it owns. If any of those hops back onto the same queue with `sync`, the
    /// queue waits on itself and traps. Production hit this immediately; nothing
    /// that called the forwarders directly ever would.
    @Test func `start returns instead of deadlocking against its own forwarders`() throws {
        let link = try GuestLink(configuration: configuration)
        let returned = Box(false)
        // A thread of its own: the global queue has none free while other tests
        // block theirs, and a start that never ran would look like a deadlock.
        Thread.detachNewThread {
            link.start()
            returned.withLock { $0 = true }
        }

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, !returned.withLock({ $0 }) {
            usleep(10000)
        }
        #expect(
            returned.withLock { $0 },
            "start() never returned -- it deadlocked on the queue it shares with its forwarders",
        )
        link.stop()
    }

    /// A stopped network must not answer. Otherwise teardown leaves a source
    /// firing on a closed descriptor.
    @Test func `a stopped network stops answering`() throws {
        let link = try GuestLink(configuration: configuration)
        link.start()
        link.write(dhcpFrame(type: .discover))
        #expect(link.read() != nil, "not answering before stop()")

        link.stop()
        // Drain anything already in flight, then confirm nothing new arrives.
        _ = link.read(timeout: 0.2)
        link.write(dhcpFrame(type: .discover, transactionID: 0x9999))
        #expect(link.read(timeout: 0.5) == nil, "still answering after stop()")
    }

    /// The production path: the guest's end is the descriptor handed to
    /// vphone-hv, inheritable across `posix_spawn` and closed on `stop()`.
    @Test func `the descriptor handed to vphone-hv answers ARP and closes on stop`() throws {
        var guestFD: Int32 = -1
        let network = try VPhoneUserspaceNetwork(
            configuration: configuration,
            guestFileDescriptorOut: &guestFD,
        )
        defer { network.stop() }

        #expect(guestFD >= 0)
        #expect(network.guestSocketFileDescriptor == guestFD)
        #expect((fcntl(guestFD, F_GETFD, 0) & FD_CLOEXEC) == 0)

        network.start()
        let request = arpFrame()
        let sent = request.withUnsafeBytes { raw in
            send(guestFD, raw.baseAddress, raw.count, 0)
        }
        #expect(sent == request.count)

        var pfd = pollfd(fd: guestFD, events: Int16(POLLIN), revents: 0)
        #expect(poll(&pfd, 1, 1000) == 1)
        var buf = [UInt8](repeating: 0, count: 2048)
        let received = buf.withUnsafeMutableBytes { raw in
            recv(guestFD, raw.baseAddress, raw.count, 0)
        }
        #expect(received > 0)
        let ethernet = try #require(VPhoneEthernetFrame(bytes: Array(buf[0 ..< received])))
        #expect(ethernet.etherType == VPhoneEtherType.arp.rawValue)

        network.stop()
        // stop() closes the raw guest descriptor cleanly.
        #expect(fcntl(guestFD, F_GETFD, 0) == -1)
    }
}
