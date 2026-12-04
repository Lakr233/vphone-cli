import Foundation
import Testing
@testable import VPhoneCoreKit

/// QUIC blocking in the UDP forwarder.
///
/// `blockQUIC` drops guest UDP to port 443 so a QUIC app falls back to the
/// interceptable TCP path; everything else is forwarded untouched. A dropped
/// datagram opens no session; a forwarded one does, and really reaches the
/// destination. The last test drives the manifest → configuration → forwarder
/// wiring so the flag set on a tunnel manifest actually blocks QUIC.
struct VPhoneUDPForwarderTests {
    private let guest = VPhoneIPv4Address(192, 168, 127, 3)
    private let guestMAC = VPhoneMACAddress([0x02, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE])

    private func flow(to port: UInt16, address: VPhoneIPv4Address = VPhoneIPv4Address(127, 0, 0, 1)) -> VPhoneUDPFlow {
        VPhoneUDPFlow(
            sourceAddress: guest,
            sourcePort: 40000,
            destinationAddress: address,
            destinationPort: port,
            guestHardware: guestMAC,
        )
    }

    /// Build a started forwarder, feed one datagram, return its session count.
    private func sessionCountAfterSend(
        to port: UInt16,
        blockQUIC: Bool,
        address: VPhoneIPv4Address = VPhoneIPv4Address(127, 0, 0, 1),
    ) -> Int {
        let queue = DispatchQueue(label: "udp.test")
        let forwarder = VPhoneUDPForwarder(
            configuration: .default,
            queue: queue,
            blockQUIC: blockQUIC,
        ) { _, _ in }
        queue.sync { forwarder.start() }
        defer { queue.sync { forwarder.stop() } }
        queue.sync { forwarder.send([0x01, 0x02, 0x03], for: flow(to: port, address: address)) }
        return forwarder.sessionCount
    }

    @Test func `UDP to port 443 is dropped when blockQUIC is set`() {
        #expect(sessionCountAfterSend(to: 443, blockQUIC: true) == 0)
    }

    @Test func `UDP to port 443 is forwarded when blockQUIC is unset`() {
        #expect(sessionCountAfterSend(to: 443, blockQUIC: false) == 1)
    }

    @Test func `UDP to port 53 is forwarded even when blockQUIC is set`() {
        #expect(sessionCountAfterSend(to: 53, blockQUIC: true) == 1)
    }

    /// A non-QUIC datagram relays to the real destination even with the flag on.
    @Test func `non-QUIC UDP relays end-to-end when blockQUIC is set`() throws {
        let receiver = try UDPReceiver()
        defer { receiver.close() }

        let queue = DispatchQueue(label: "udp.test.e2e")
        let forwarder = VPhoneUDPForwarder(
            configuration: .default,
            queue: queue,
            blockQUIC: true,
        ) { _, _ in }
        queue.sync { forwarder.start() }
        defer { queue.sync { forwarder.stop() } }

        let payload: [UInt8] = [0xCA, 0xFE, 0xBA, 0xBE]
        queue.sync { forwarder.send(payload, for: flow(to: receiver.port)) }

        #expect(receiver.waitForDatagram() == payload)
    }

    /// The full wiring: a tunnel manifest with `interceptBlockQUIC` yields a
    /// configuration whose forwarder drops guest QUIC.
    @Test func `a tunnel manifest with interceptBlockQUIC drops guest QUIC`() throws {
        let manifest = VPhoneVirtualMachineManifest.NetworkConfig(
            mode: .tunnel,
            macAddress: "",
            interceptBlockQUIC: true,
        )
        let plan = try VPhoneNetworking.plan(manifest)
        guard case let .tunnel(configuration) = plan.attachment else {
            Issue.record("expected a tunnel attachment")
            return
        }
        #expect(configuration.blockQUIC)

        let queue = DispatchQueue(label: "udp.test.wiring")
        let forwarder = VPhoneUDPForwarder(
            configuration: configuration,
            queue: queue,
            blockQUIC: configuration.blockQUIC,
        ) { _, _ in }
        queue.sync { forwarder.start() }
        defer { queue.sync { forwarder.stop() } }
        queue.sync { forwarder.send([0x00], for: flow(to: 443)) }
        #expect(forwarder.sessionCount == 0)
    }

    /// A loopback UDP socket that records the first datagram it receives.
    private final class UDPReceiver: @unchecked Sendable {
        enum Error: Swift.Error { case setupFailed }

        private let descriptor: Int32
        let port: UInt16

        init() throws {
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { throw Error.setupFailed }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = 0
            address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else { Darwin.close(fd); throw Error.setupFailed }
            var assigned = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &assigned) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &length)
                }
            }
            descriptor = fd
            port = UInt16(bigEndian: assigned.sin_port)
        }

        func waitForDatagram(timeout: TimeInterval = 2) -> [UInt8]? {
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if poll(&poller, 1, 50) > 0 {
                    var buffer = [UInt8](repeating: 0, count: 2048)
                    let got = buffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
                    if got > 0 { return Array(buffer[0 ..< got]) }
                }
            }
            return nil
        }

        func close() { Darwin.close(descriptor) }
    }
}

// MARK: - SOCKS5 UDP association

/// Guest UDP and DNS through a SOCKS5 UDP association, against a scripted proxy.
///
/// Proxied flows that should fail are aimed at a local `UDPReceiver`, so any
/// direct-socket fallback would show up there as a datagram.
extension VPhoneUDPForwarderTests {
    private static let loopback = VPhoneIPv4Address(127, 0, 0, 1)
    private static let gateway = VPhoneUserspaceNetworkConfiguration.default.hostAddress

    /// A forwarder with its log lines, deliveries and host-resolver calls captured.
    private final class Harness: @unchecked Sendable {
        let queue = DispatchQueue(label: "udp.test.socks")
        let logs = Locked<[String]>([])
        let delivered = Locked<[(address: VPhoneIPv4Address, port: UInt16, payload: [UInt8])]>([])
        let resolverCalls = Locked(0)
        private(set) var forwarder: VPhoneUDPForwarder!

        init(
            upstream: VPhoneSOCKSUpstream?,
            proxyUDP: Bool = false,
            proxyDNS: VPhoneIPv4Address? = nil,
            blockQUIC: Bool = false,
            handshakeTimeout: TimeInterval = 10,
        ) {
            let logs = self.logs, delivered = self.delivered, resolverCalls = self.resolverCalls
            forwarder = VPhoneUDPForwarder(
                configuration: .default,
                queue: queue,
                blockQUIC: blockQUIC,
                upstream: upstream,
                proxyUDP: proxyUDP,
                proxyDNS: proxyDNS,
                handshakeTimeout: handshakeTimeout,
                socksLog: { line in logs.mutate { $0.append(line) } },
                hostResolver: {
                    resolverCalls.mutate { $0 += 1 }
                    return VPhoneUDPForwarderTests.loopback
                },
            ) { flow, payload in
                delivered.mutate { $0.append((flow.destinationAddress, flow.destinationPort, payload)) }
            }
            queue.sync { forwarder.start() }
        }

        func send(_ payload: [UInt8], _ flow: VPhoneUDPFlow) {
            queue.sync { forwarder.send(payload, for: flow) }
        }

        func stop() {
            queue.sync { forwarder.stop() }
        }

        /// Wait for at least one log line, then a little longer to catch extras.
        func settledLogs() -> [String] {
            _ = eventually { !self.logs.value.isEmpty }
            Thread.sleep(forTimeInterval: 0.2)
            return logs.value
        }
    }

    private func upstream(_ relay: FakeSOCKS5Relay, credentials: VPhoneSOCKSCredentials? = nil) -> VPhoneSOCKSUpstream {
        .resolved(Self.loopback, relay.port, credentials)
    }

    private func logLine(_ port: UInt16, _ text: String) -> String {
        "socks 127.0.0.1:\(port): \(text)"
    }

    // MARK: Carrying flows through the relay

    @Test func `a proxied datagram reaches the relay with the destination in its header`() throws {
        let relay = try FakeSOCKS5Relay()
        defer { relay.close() }
        let harness = Harness(upstream: upstream(relay), proxyUDP: true)
        defer { harness.stop() }

        harness.send([0xAB, 0xCD], flow(to: 123, address: VPhoneIPv4Address(203, 0, 113, 9)))

        #expect(relay.waitForAssociations(1))
        let association = relay.association(0)
        #expect(association.receive() == [0x00, 0x00, 0x00, 0x01, 203, 0, 113, 9, 0x00, 123, 0xAB, 0xCD])
        #expect(association.greeting == [0x05, 0x01, 0x00])
        #expect(association.request == [0x05, 0x03, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
    }

    @Test func `a relay reply reaches the guest as from the real destination`() throws {
        let relay = try FakeSOCKS5Relay()
        defer { relay.close() }
        let harness = Harness(upstream: upstream(relay), proxyUDP: true)
        defer { harness.stop() }
        let destination = VPhoneIPv4Address(203, 0, 113, 9)

        harness.send([0x01], flow(to: 123, address: destination))
        #expect(relay.waitForAssociations(1))
        #expect(relay.association(0).receive() != nil)
        relay.association(0).reply([0x00, 0x00, 0x00, 0x01, 203, 0, 113, 9, 0x00, 123, 0x42, 0x43])

        #expect(eventually { harness.delivered.value.count == 1 })
        let delivery = harness.delivered.value.first
        #expect(delivery?.address == destination)
        #expect(delivery?.port == 123)
        #expect(delivery?.payload == [0x42, 0x43])
    }

    @Test func `a wildcard BND address is replaced by the proxy address`() throws {
        var script = FakeSOCKS5Relay.Script()
        script.boundAddress = [0, 0, 0, 0]
        let relay = try FakeSOCKS5Relay(script: script)
        defer { relay.close() }
        let harness = Harness(upstream: upstream(relay), proxyUDP: true)
        defer { harness.stop() }

        harness.send([0x07], flow(to: 123, address: VPhoneIPv4Address(203, 0, 113, 9)))

        #expect(relay.waitForAssociations(1))
        #expect(relay.association(0).receive()?.last == 0x07)
    }

    @Test func `credentials offer username and password and send the RFC 1929 frame`() throws {
        var script = FakeSOCKS5Relay.Script()
        script.greetingReply = [0x05, 0x02]
        let relay = try FakeSOCKS5Relay(script: script)
        defer { relay.close() }
        let credentials = VPhoneSOCKSCredentials(username: "user", password: "pass")
        let harness = Harness(upstream: upstream(relay, credentials: credentials), proxyUDP: true)
        defer { harness.stop() }

        harness.send([0x09], flow(to: 123, address: VPhoneIPv4Address(203, 0, 113, 9)))

        #expect(relay.waitForAssociations(1))
        let association = relay.association(0)
        #expect(association.receive()?.last == 0x09)
        #expect(association.greeting == [0x05, 0x02, 0x00, 0x02])
        #expect(association.auth == [0x01, 0x04] + Array("user".utf8) + [0x04] + Array("pass".utf8))
        #expect(harness.logs.value.isEmpty)
    }

    @Test func `closing the flow closes the control connection and the relay socket`() throws {
        let relay = try FakeSOCKS5Relay()
        defer { relay.close() }
        let harness = Harness(upstream: upstream(relay), proxyUDP: true)

        harness.send([0x01], flow(to: 123, address: VPhoneIPv4Address(203, 0, 113, 9)))
        #expect(relay.waitForAssociations(1))
        let association = relay.association(0)
        #expect(association.receive() != nil)
        #expect(!association.isPeerSocketClosed(timeout: 0.3))

        harness.stop()

        #expect(eventually { association.controlClosedByPeer })
        #expect(association.isPeerSocketClosed())
    }

    @Test func `the proxy closing the control connection ends the association and the next datagram opens a new one`() throws {
        let receiver = try UDPReceiver()
        defer { receiver.close() }
        let relay = try FakeSOCKS5Relay()
        defer { relay.close() }
        let harness = Harness(upstream: upstream(relay), proxyUDP: true)
        defer { harness.stop() }
        let guestFlow = flow(to: receiver.port)

        harness.send([0x01], guestFlow)
        #expect(relay.waitForAssociations(1))
        let first = relay.association(0)
        #expect(first.receive() != nil)

        first.closeControl()

        #expect(harness.settledLogs() == [logLine(relay.port, "relay closed")])
        #expect(harness.forwarder.sessionCount == 0)
        #expect(first.isPeerSocketClosed())

        harness.send([0x02], guestFlow)
        #expect(relay.waitForAssociations(2))
        #expect(relay.association(1).receive()?.last == 0x02)
        #expect(receiver.waitForDatagram(timeout: 0.3) == nil)
    }

    @Test func `fragmented and short relay datagrams are not delivered`() throws {
        let relay = try FakeSOCKS5Relay()
        defer { relay.close() }
        let harness = Harness(upstream: upstream(relay), proxyUDP: true)
        defer { harness.stop() }

        harness.send([0x01], flow(to: 123, address: VPhoneIPv4Address(203, 0, 113, 9)))
        #expect(relay.waitForAssociations(1))
        let association = relay.association(0)
        #expect(association.receive() != nil)
        association.reply([0x00, 0x00, 0x01, 0x01, 203, 0, 113, 9, 0x00, 123, 0xEE]) // FRAG=1
        association.reply([0x00, 0x00, 0x00, 0x01, 203]) // 5 bytes
        association.reply([0x00, 0x00, 0x00, 0x01, 203, 0, 113, 9, 0x00, 123, 0x55])

        #expect(eventually { !harness.delivered.value.isEmpty })
        Thread.sleep(forTimeInterval: 0.1)
        let payloads = harness.delivered.value.map { $0.payload }
        #expect(payloads == [[0x55]])
    }

    // MARK: DNS and gateway routing

    @Test func `gateway DNS goes through the proxy to the configured resolver`() throws {
        let relay = try FakeSOCKS5Relay()
        defer { relay.close() }
        let resolver = VPhoneIPv4Address(9, 9, 9, 9)
        let harness = Harness(upstream: upstream(relay), proxyUDP: false, proxyDNS: resolver)
        defer { harness.stop() }

        harness.send([0x12, 0x34], flow(to: 53, address: Self.gateway))

        #expect(relay.waitForAssociations(1))
        let association = relay.association(0)
        #expect(association.receive() == [0x00, 0x00, 0x00, 0x01, 9, 9, 9, 9, 0x00, 53, 0x12, 0x34])
        association.reply([0x00, 0x00, 0x00, 0x01, 9, 9, 9, 9, 0x00, 53, 0x56])
        #expect(eventually { harness.delivered.value.count == 1 })
        #expect(harness.delivered.value.first?.address == Self.gateway)
        #expect(harness.delivered.value.first?.port == 53)
        #expect(harness.resolverCalls.value == 0)
    }

    @Test func `gateway DNS without an intercept resolver uses the host resolver`() throws {
        let relay = try FakeSOCKS5Relay()
        defer { relay.close() }
        let harness = Harness(upstream: upstream(relay), proxyUDP: true, proxyDNS: nil)
        defer { harness.stop() }

        harness.send([0x12], flow(to: 53, address: Self.gateway))

        #expect(harness.resolverCalls.value == 1)
        #expect(harness.forwarder.sessionCount == 1)
        Thread.sleep(forTimeInterval: 0.2)
        #expect(relay.associationCount == 0)
    }

    @Test func `other gateway ports still go to the Mac loopback`() throws {
        let receiver = try UDPReceiver()
        defer { receiver.close() }
        let relay = try FakeSOCKS5Relay()
        defer { relay.close() }
        let harness = Harness(upstream: upstream(relay), proxyUDP: true, proxyDNS: VPhoneIPv4Address(9, 9, 9, 9))
        defer { harness.stop() }

        harness.send([0x53, 0x53], flow(to: receiver.port, address: Self.gateway))

        #expect(receiver.waitForDatagram() == [0x53, 0x53])
        #expect(relay.associationCount == 0)
    }

    @Test func `non-gateway UDP stays direct when only DNS is intercepted`() throws {
        let receiver = try UDPReceiver()
        defer { receiver.close() }
        let relay = try FakeSOCKS5Relay()
        defer { relay.close() }
        let harness = Harness(upstream: upstream(relay), proxyUDP: false, proxyDNS: VPhoneIPv4Address(9, 9, 9, 9))
        defer { harness.stop() }

        harness.send([0x0D], flow(to: receiver.port))

        #expect(receiver.waitForDatagram() == [0x0D])
        #expect(relay.associationCount == 0)
    }

    // MARK: Failing closed

    /// Send one datagram aimed at a local receiver through a proxy following
    /// `script`; return the log lines, having checked that nothing went direct
    /// and the session is gone.
    private func failureLogs(
        _ script: FakeSOCKS5Relay.Script,
        credentials: VPhoneSOCKSCredentials? = nil,
        handshakeTimeout: TimeInterval = 10,
    ) throws -> (lines: [String], port: UInt16) {
        let receiver = try UDPReceiver()
        defer { receiver.close() }
        let relay = try FakeSOCKS5Relay(script: script)
        defer { relay.close() }
        let harness = Harness(
            upstream: upstream(relay, credentials: credentials),
            proxyUDP: true,
            handshakeTimeout: handshakeTimeout,
        )
        defer { harness.stop() }

        harness.send([0x01], flow(to: receiver.port))
        let lines = harness.settledLogs()
        #expect(harness.forwarder.sessionCount == 0)
        #expect(receiver.waitForDatagram(timeout: 0.2) == nil)
        return (lines, relay.port)
    }

    @Test func `a refused ASSOCIATE fails closed`() throws {
        var script = FakeSOCKS5Relay.Script()
        script.replyCode = 0x07
        let result = try failureLogs(script)
        #expect(result.lines == [logLine(result.port, "associate reply 0x07")])
    }

    @Test func `a proxy that is not listening fails closed`() throws {
        let receiver = try UDPReceiver()
        defer { receiver.close() }
        let port = try FakeSOCKS5Relay.unusedPort()
        let harness = Harness(upstream: .resolved(Self.loopback, port, nil), proxyUDP: true)
        defer { harness.stop() }

        harness.send([0x01], flow(to: receiver.port))

        #expect(harness.settledLogs() == [logLine(port, "connect connect failed")])
        #expect(harness.forwarder.sessionCount == 0)
        #expect(receiver.waitForDatagram(timeout: 0.2) == nil)
    }

    @Test func `a proxy that stalls past the deadline fails closed`() throws {
        var script = FakeSOCKS5Relay.Script()
        script.stall = true
        let result = try failureLogs(script, handshakeTimeout: 0.3)
        #expect(result.lines == [logLine(result.port, "greeting timeout")])
    }

    @Test func `a failed upstream drops without a log line or a direct socket`() throws {
        let receiver = try UDPReceiver()
        defer { receiver.close() }
        let harness = Harness(upstream: .failed, proxyUDP: true, proxyDNS: VPhoneIPv4Address(9, 9, 9, 9))
        defer { harness.stop() }

        harness.send([0x01], flow(to: receiver.port))
        harness.send([0x01], flow(to: 53, address: Self.gateway))

        #expect(harness.forwarder.sessionCount == 0)
        #expect(receiver.waitForDatagram(timeout: 0.3) == nil)
        #expect(harness.logs.value.isEmpty)
        #expect(harness.resolverCalls.value == 0)
    }

    @Test func `a greeting reply of no acceptable method fails closed`() throws {
        var script = FakeSOCKS5Relay.Script()
        script.greetingReply = [0x05, 0xFF]
        let result = try failureLogs(script)
        #expect(result.lines == [logLine(result.port, "greeting reply 0xff")])
    }

    @Test func `a username-password selection that was not offered fails closed`() throws {
        var script = FakeSOCKS5Relay.Script()
        script.greetingReply = [0x05, 0x02]
        let result = try failureLogs(script)
        #expect(result.lines == [logLine(result.port, "greeting reply 0x02")])
    }

    @Test func `a rejected RFC 1929 login fails closed`() throws {
        var script = FakeSOCKS5Relay.Script()
        script.greetingReply = [0x05, 0x02]
        script.authReply = [0x01, 0x01]
        let result = try failureLogs(script, credentials: VPhoneSOCKSCredentials(username: "user", password: "pass"))
        #expect(result.lines == [logLine(result.port, "auth reply 0x01")])
    }

    @Test func `a truncated ASSOCIATE reply fails closed`() throws {
        var script = FakeSOCKS5Relay.Script()
        script.associateReply = [0x05, 0x00, 0x00, 0x01, 0x7F]
        script.closeAfterReply = true
        let result = try failureLogs(script)
        #expect(result.lines == [logLine(result.port, "associate closed")])
    }

    @Test func `a wrong-version ASSOCIATE reply fails closed`() throws {
        var script = FakeSOCKS5Relay.Script()
        script.associateReply = [0x04, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0x30, 0x39]
        let result = try failureLogs(script)
        #expect(result.lines == [logLine(result.port, "associate malformed")])
    }

    @Test func `an ASSOCIATE reply with a domain BND fails closed`() throws {
        var script = FakeSOCKS5Relay.Script()
        script.associateReply = [0x05, 0x00, 0x00, 0x03, 0x03, 0x61, 0x62, 0x63, 0x30, 0x39]
        let result = try failureLogs(script)
        #expect(result.lines == [logLine(result.port, "associate malformed")])
    }

    @Test func `an ASSOCIATE reply with BND port 0 fails closed`() throws {
        var script = FakeSOCKS5Relay.Script()
        script.associateReply = [0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0x00, 0x00]
        let result = try failureLogs(script)
        #expect(result.lines == [logLine(result.port, "associate malformed")])
    }

    @Test func `more than 262 handshake bytes fail closed`() throws {
        var script = FakeSOCKS5Relay.Script()
        script.greetingReply = [UInt8](repeating: 0x05, count: 300)
        let result = try failureLogs(script)
        #expect(result.lines == [logLine(result.port, "greeting malformed")])
    }

    @Test func `a relay socket error after ready fails the flow and the next datagram reassociates`() throws {
        let receiver = try UDPReceiver()
        defer { receiver.close() }
        let relay = try FakeSOCKS5Relay()
        defer { relay.close() }
        let harness = Harness(upstream: upstream(relay), proxyUDP: true)
        defer { harness.stop() }
        let guestFlow = flow(to: receiver.port)

        harness.send([0x01], guestFlow)
        #expect(relay.waitForAssociations(1))
        #expect(relay.association(0).receive() != nil)

        // The relay's UDP socket goes away; ICMP port-unreachable comes back.
        relay.association(0).closeUDP()
        harness.send([0x02], guestFlow)

        #expect(harness.settledLogs() == [logLine(relay.port, "relay closed")])
        #expect(harness.forwarder.sessionCount == 0)

        harness.send([0x03], guestFlow)
        #expect(relay.waitForAssociations(2))
        #expect(relay.association(1).receive()?.last == 0x03)
        #expect(receiver.waitForDatagram(timeout: 0.3) == nil)
    }

    @Test func `a relay send error after ready fails the flow without a direct socket`() throws {
        let receiver = try UDPReceiver()
        defer { receiver.close() }
        let relay = try FakeSOCKS5Relay()
        defer { relay.close() }
        let harness = Harness(upstream: upstream(relay), proxyUDP: true)
        defer { harness.stop() }
        let guestFlow = flow(to: receiver.port)

        harness.send([0x01], guestFlow)
        #expect(relay.waitForAssociations(1))
        #expect(relay.association(0).receive() != nil)

        // Larger than any UDP datagram: send(2) fails with EMSGSIZE, not EAGAIN.
        harness.send([UInt8](repeating: 0x7F, count: 70000), guestFlow)

        #expect(harness.settledLogs() == [logLine(relay.port, "relay closed")])
        #expect(harness.forwarder.sessionCount == 0)
        #expect(receiver.waitForDatagram(timeout: 0.3) == nil)
    }

    @Test func `a refused ASSOCIATE for gateway DNS never uses the host resolver`() throws {
        var script = FakeSOCKS5Relay.Script()
        script.replyCode = 0x07
        let relay = try FakeSOCKS5Relay(script: script)
        defer { relay.close() }
        let harness = Harness(upstream: upstream(relay), proxyUDP: false, proxyDNS: VPhoneIPv4Address(9, 9, 9, 9))
        defer { harness.stop() }

        harness.send([0x12], flow(to: 53, address: Self.gateway))

        #expect(harness.settledLogs() == [logLine(relay.port, "associate reply 0x07")])
        #expect(harness.resolverCalls.value == 0)
        #expect(harness.forwarder.sessionCount == 0)
    }

    @Test func `control bytes after ready are discarded and the flow keeps working`() throws {
        var script = FakeSOCKS5Relay.Script()
        script.controlBytesAfterReady = [0xDE, 0xAD, 0xBE, 0xEF]
        let relay = try FakeSOCKS5Relay(script: script)
        defer { relay.close() }
        let harness = Harness(upstream: upstream(relay), proxyUDP: true)
        defer { harness.stop() }
        let guestFlow = flow(to: 123, address: VPhoneIPv4Address(203, 0, 113, 9))

        harness.send([0x01], guestFlow)
        #expect(relay.waitForAssociations(1))
        let association = relay.association(0)
        #expect(association.receive()?.last == 0x01)
        Thread.sleep(forTimeInterval: 0.1)
        harness.send([0x02], guestFlow)
        #expect(association.receive()?.last == 0x02)
        association.reply([0x00, 0x00, 0x00, 0x01, 203, 0, 113, 9, 0x00, 123, 0x03])
        #expect(eventually { harness.delivered.value.count == 1 })
        #expect(harness.logs.value.isEmpty)
        #expect(harness.forwarder.sessionCount == 1)
    }

    @Test func `datagrams sent before ready deliver the last 16 in order`() throws {
        var script = FakeSOCKS5Relay.Script()
        script.associateDelay = 0.3
        let relay = try FakeSOCKS5Relay(script: script)
        defer { relay.close() }
        let harness = Harness(upstream: upstream(relay), proxyUDP: true)
        defer { harness.stop() }
        let guestFlow = flow(to: 123, address: VPhoneIPv4Address(203, 0, 113, 9))

        harness.queue.sync {
            for index in 0 ..< 20 {
                harness.forwarder.send([UInt8(index)], for: guestFlow)
            }
        }

        #expect(relay.waitForAssociations(1))
        let association = relay.association(0)
        var received: [UInt8] = []
        while let datagram = association.receive(timeout: 0.5 + script.associateDelay) {
            received.append(datagram.last ?? 0xFF)
        }
        #expect(received == (4 ..< 20).map { UInt8($0) })
    }

    // MARK: QUIC blocking first

    @Test func `blockQUIC drops UDP 443 before the proxy and lets 444 associate`() throws {
        let relay = try FakeSOCKS5Relay()
        defer { relay.close() }
        let harness = Harness(upstream: upstream(relay), proxyUDP: true, blockQUIC: true)
        defer { harness.stop() }
        let destination = VPhoneIPv4Address(198, 51, 100, 1)

        harness.send([0x01], flow(to: 443, address: destination))
        #expect(harness.forwarder.sessionCount == 0)
        Thread.sleep(forTimeInterval: 0.2)
        #expect(relay.associationCount == 0)

        harness.send([0x01], flow(to: 444, address: destination))
        #expect(relay.waitForAssociations(1))
        #expect(relay.association(0).receive()?.last == 0x01)
    }
}

// MARK: - Test support

/// A value shared between test and background threads.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func mutate(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&stored)
    }
}

/// Poll `condition` until it holds or `timeout` passes.
private func eventually(timeout: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}

/// A scripted SOCKS5 proxy on loopback: a TCP listener that answers the
/// greeting, RFC 1929 auth and UDP ASSOCIATE, and gives each accepted control
/// connection its own UDP socket on 127.0.0.1 as the relay.
///
/// Each control connection is served on its own thread, which alone closes
/// that connection's descriptor; the UDP sockets belong to the test thread.
/// Shared state sits behind locks.
final class FakeSOCKS5Relay: @unchecked Sendable {
    struct Script {
        /// Sent after the greeting. `05 02` makes the fake read an RFC 1929 frame.
        var greetingReply: [UInt8] = [0x05, 0x00]
        var authReply: [UInt8] = [0x01, 0x00]
        /// REP in the ASSOCIATE reply.
        var replyCode: UInt8 = 0x00
        /// BND.ADDR octets; nil names 127.0.0.1, where the relay socket is.
        var boundAddress: [UInt8]?
        /// Replaces the whole ASSOCIATE reply.
        var associateReply: [UInt8]?
        /// Read the greeting and never answer.
        var stall = false
        /// Close the control connection right after the ASSOCIATE reply.
        var closeAfterReply = false
        /// Wait this long before the ASSOCIATE reply.
        var associateDelay: TimeInterval = 0
        /// Written on the control connection right after the ASSOCIATE reply.
        var controlBytesAfterReady: [UInt8] = []
    }

    enum Error: Swift.Error { case setupFailed }

    /// One accepted control connection and its relay socket.
    final class Association: @unchecked Sendable {
        private let lock = NSLock()
        let udp: Int32
        let udpPort: UInt16
        private var control: Int32
        private var closeRequested = false
        private var peerClosed = false
        private var udpClosed = false
        private var peer: sockaddr_in?
        private var recordedGreeting: [UInt8] = []
        private var recordedAuth: [UInt8] = []
        private var recordedRequest: [UInt8] = []

        init(control: Int32, udp: Int32, udpPort: UInt16) {
            self.control = control
            self.udp = udp
            self.udpPort = udpPort
        }

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }

        var greeting: [UInt8] { locked { recordedGreeting } }
        var auth: [UInt8] { locked { recordedAuth } }
        var request: [UInt8] { locked { recordedRequest } }
        /// The forwarder closed the control connection (not us).
        var controlClosedByPeer: Bool { locked { peerClosed } }

        fileprivate func record(greeting: [UInt8]? = nil, auth: [UInt8]? = nil, request: [UInt8]? = nil) {
            locked {
                if let greeting { recordedGreeting = greeting }
                if let auth { recordedAuth = auth }
                if let request { recordedRequest = request }
            }
        }

        /// Called by the serving thread when the control connection ends.
        fileprivate func controlEnded(byPeer: Bool) {
            locked {
                peerClosed = byPeer && !closeRequested
                Darwin.close(control)
                control = -1
            }
        }

        /// Close the control connection from the proxy's side.
        func closeControl() {
            locked {
                closeRequested = true
                if control >= 0 { _ = shutdown(control, SHUT_RDWR) }
            }
        }

        /// Close the relay's UDP socket.
        func closeUDP() {
            locked {
                guard !udpClosed else { return }
                udpClosed = true
                Darwin.close(udp)
            }
        }

        /// The next datagram the relay socket receives; remembers its sender.
        func receive(timeout: TimeInterval = 2) -> [UInt8]? {
            var poller = pollfd(fd: udp, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, Int32(timeout * 1000)) > 0 else { return nil }
            var buffer = [UInt8](repeating: 0, count: 2048)
            var sender = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let got = buffer.withUnsafeMutableBytes { raw in
                withUnsafeMutablePointer(to: &sender) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(udp, raw.baseAddress, raw.count, 0, $0, &length)
                    }
                }
            }
            guard got >= 0 else { return nil }
            locked { peer = sender }
            return Array(buffer[0 ..< got])
        }

        /// Send a datagram to the last sender.
        func reply(_ bytes: [UInt8]) {
            guard var target = locked({ peer }) else { return }
            _ = bytes.withUnsafeBytes { raw in
                withUnsafePointer(to: &target) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(udp, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        /// Whether the forwarder's relay socket is gone. A probe from the
        /// relay socket, connected to the forwarder's, gets ECONNREFUSED (ICMP
        /// port-unreachable) when it is gone and silence while it is open.
        func isPeerSocketClosed(timeout: TimeInterval = 1) -> Bool {
            guard var target = locked({ peer }) else { return false }
            let connected = withUnsafePointer(to: &target) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(udp, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { return false }
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                var probe: UInt8 = 0
                if Darwin.send(udp, &probe, 1, 0) < 0, errno == ECONNREFUSED { return true }
                var poller = pollfd(fd: udp, events: Int16(POLLIN), revents: 0)
                if poll(&poller, 1, 100) > 0 {
                    var buffer = [UInt8](repeating: 0, count: 64)
                    let got = buffer.withUnsafeMutableBytes { recv(udp, $0.baseAddress, $0.count, 0) }
                    if got < 0, errno == ECONNREFUSED { return true }
                }
            }
            return false
        }
    }

    let port: UInt16
    private let script: Script
    private let listener: Int32
    private let stopped = Locked(false)
    private let associations = Locked<[Association]>([])

    init(script: Script = Script()) throws {
        self.script = script
        let (listener, port) = try Self.loopbackSocket(SOCK_STREAM)
        guard listen(listener, 16) == 0 else { Darwin.close(listener); throw Error.setupFailed }
        self.listener = listener
        self.port = port
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    /// A loopback TCP port with nothing listening on it.
    static func unusedPort() throws -> UInt16 {
        let (descriptor, port) = try loopbackSocket(SOCK_STREAM)
        Darwin.close(descriptor)
        return port
    }

    var associationCount: Int { associations.value.count }

    func association(_ index: Int) -> Association { associations.value[index] }

    func waitForAssociations(_ count: Int, timeout: TimeInterval = 3) -> Bool {
        eventually(timeout: timeout) { associationCount >= count }
    }

    /// Stop serving. The serving threads close their own control connections.
    func close() {
        stopped.mutate { $0 = true }
        for association in associations.value {
            association.closeUDP()
        }
    }

    private var isStopped: Bool { stopped.value }

    private static func loopbackSocket(_ type: Int32) throws -> (Int32, UInt16) {
        let descriptor = socket(AF_INET, type, 0)
        guard descriptor >= 0 else { throw Error.setupFailed }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { Darwin.close(descriptor); throw Error.setupFailed }
        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &assigned) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        return (descriptor, UInt16(bigEndian: assigned.sin_port))
    }

    private func acceptLoop() {
        defer { Darwin.close(listener) }
        while !isStopped {
            var poller = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 50) > 0 else { continue }
            let control = accept(listener, nil, nil)
            guard control >= 0 else { continue }
            _ = fcntl(control, F_SETNOSIGPIPE, 1)
            guard let relaySocket = try? Self.loopbackSocket(SOCK_DGRAM) else {
                Darwin.close(control)
                continue
            }
            let association = Association(control: control, udp: relaySocket.0, udpPort: relaySocket.1)
            associations.mutate { $0.append(association) }
            Thread.detachNewThread { [self] in
                let byPeer = serve(association, control: control)
                association.controlEnded(byPeer: byPeer)
            }
        }
    }

    /// Run the script on one control connection. True when it ended because
    /// the forwarder closed it.
    private func serve(_ association: Association, control: Int32) -> Bool {
        guard let head = readBytes(control, 2), let methods = readBytes(control, Int(head[1])) else { return !isStopped }
        association.record(greeting: head + methods)
        if script.stall {
            return waitForClose(control)
        }
        writeBytes(control, script.greetingReply)
        if script.greetingReply == [0x05, 0x02] {
            guard let authHead = readBytes(control, 2),
                  let user = readBytes(control, Int(authHead[1])),
                  let passwordLength = readBytes(control, 1),
                  let password = readBytes(control, Int(passwordLength[0]))
            else { return !isStopped }
            association.record(auth: authHead + user + passwordLength + password)
            writeBytes(control, script.authReply)
            guard script.authReply == [0x01, 0x00] else { return waitForClose(control) }
        } else if script.greetingReply != [0x05, 0x00] {
            return waitForClose(control)
        }
        guard let request = readBytes(control, 10) else { return !isStopped }
        association.record(request: request)
        if script.associateDelay > 0 {
            Thread.sleep(forTimeInterval: script.associateDelay)
        }
        let bound = script.boundAddress ?? [127, 0, 0, 1]
        let portBytes = [UInt8(association.udpPort >> 8), UInt8(association.udpPort & 0xFF)]
        writeBytes(control, script.associateReply ?? [0x05, script.replyCode, 0x00, 0x01] + bound + portBytes)
        if script.closeAfterReply { return false }
        if !script.controlBytesAfterReady.isEmpty {
            writeBytes(control, script.controlBytesAfterReady)
        }
        return waitForClose(control)
    }

    /// Read exactly `count` bytes, or nil on close, error, or stop.
    private func readBytes(_ descriptor: Int32, _ count: Int) -> [UInt8]? {
        var result: [UInt8] = []
        while result.count < count {
            guard !isStopped else { return nil }
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 50) > 0 else { continue }
            var buffer = [UInt8](repeating: 0, count: count - result.count)
            let got = buffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
            guard got > 0 else { return nil }
            result += buffer[0 ..< got]
        }
        return result
    }

    private func writeBytes(_ descriptor: Int32, _ bytes: [UInt8]) {
        _ = bytes.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
    }

    /// Discard whatever arrives until the peer closes (true) or we stop (false).
    private func waitForClose(_ descriptor: Int32) -> Bool {
        while !isStopped {
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, 50) > 0 else { continue }
            var buffer = [UInt8](repeating: 0, count: 512)
            let got = buffer.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress, $0.count, 0) }
            if got <= 0 { return true }
        }
        return false
    }
}
