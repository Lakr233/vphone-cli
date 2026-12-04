import Foundation
import os
import SystemConfiguration

// MARK: - Host resolver lookup

/// The host's own DNS servers, so the guest's lookups can be forwarded to the
/// same place the host would use.
///
/// Read through `SystemConfiguration` rather than a file because that is what
/// changes when the VPN connects: the point of `tunnel` is that the guest's
/// egress follows the host's, and the resolver follows the same switch.
enum VPhoneHostResolver {
    static func addresses() -> [VPhoneIPv4Address] {
        guard
            let store = SCDynamicStoreCreate(nil, "com.vphone.tunnel" as CFString, nil, nil),
            let value = SCDynamicStoreCopyValue(store, "State:/Network/Global/DNS" as CFString),
            let dictionary = value as? [String: Any],
            let servers = dictionary[kSCPropNetDNSServerAddresses as String] as? [String]
        else { return [] }
        return servers.compactMap(VPhoneIPv4Address.init(dotted:))
    }

    /// The first usable resolver, or nil when the host has none configured.
    static func preferred() -> VPhoneIPv4Address? {
        addresses().first
    }

    /// Resolve a host (a dotted-IPv4 literal or a name) to its IPv4 addresses,
    /// in the order `getaddrinfo` returns them. The SOCKS upstream stack is
    /// IPv4-only, so a bracketed-IPv6 literal or an IPv6-only name resolves to an
    /// empty list and the caller fails closed. The default production proxy
    /// resolver for `VPhoneUserspaceNetwork`.
    @Sendable
    static func resolveIPv4(_ host: String) -> [VPhoneIPv4Address] {
        if let literal = VPhoneIPv4Address(dotted: host) {
            return [literal]
        }
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0 else { return [] }
        defer { freeaddrinfo(result) }
        var addresses: [VPhoneIPv4Address] = []
        var node = result
        while let current = node {
            if current.pointee.ai_family == AF_INET, let sa = current.pointee.ai_addr {
                sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    // sin_addr is network order; VPhoneIPv4Address holds host order.
                    addresses.append(VPhoneIPv4Address(UInt32(bigEndian: sin.pointee.sin_addr.s_addr)))
                }
            }
            node = current.pointee.ai_next
        }
        return addresses
    }
}

public extension VPhoneIPv4Address {
    /// Parse `a.b.c.d`, or nil for anything else (including IPv6, which this
    /// stack deliberately does not carry).
    init?(dotted: String) {
        let parts = dotted.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        for part in parts {
            guard let value = UInt8(part) else { return nil }
            octets.append(value)
        }
        self.init(octets[0], octets[1], octets[2], octets[3])
    }
}

// MARK: - Forwarder

/// Carries the guest's UDP to the host and the answers back.
///
/// One connected `SOCK_DGRAM` socket per flow, so the kernel does the demultiplex
/// for us: a reply can only arrive from the address we sent to, which is the
/// whole of the security story for an unprivileged forwarder. The socket is
/// non-blocking and drained on the same serial queue as the frame loop, so
/// nothing here needs its own locking.
///
/// A flow routed through the SOCKS5 proxy instead holds a UDP association: a
/// TCP control connection to the proxy (greeting, optional username/password,
/// UDP ASSOCIATE) and a UDP socket connected to the relay it names. A proxied
/// flow fails closed: a refused or broken association drops the flow's
/// datagrams, never falling back to a direct socket or the host's resolver.
///
/// Threading: every field is touched only on `queue`, which the owner supplies.
/// That is the invariant behind `@unchecked Sendable`.
final class VPhoneUDPForwarder: @unchecked Sendable {
    /// Delivers one datagram back toward the guest.
    typealias Deliver = (VPhoneUDPFlow, [UInt8]) -> Void

    /// Where one flow's datagrams go.
    enum Route: Equatable {
        /// A host socket connected straight to this address.
        case direct(VPhoneIPv4Address, UInt16)
        /// Through the SOCKS5 proxy's UDP relay, to this address.
        case proxied(VPhoneIPv4Address, UInt16)
        /// Nowhere: the datagram is dropped and no session opens.
        case drop
    }

    /// Flows are forgotten after this long without traffic. UDP has no teardown,
    /// so this is the only thing that bounds the session table.
    private static let idleTimeout: TimeInterval = 30
    /// Largest datagram read from the host in one call. Responses that exceed the
    /// guest's MTU are fragmented on the way in (see `VPhoneUserspaceNetwork`),
    /// so nothing is dropped for size here.
    private static let datagramCapacity = 65535
    /// Guest datagrams held while an association is still being set up. Beyond
    /// this the oldest is dropped: UDP senders retry, and stale datagrams are
    /// worth less than fresh ones.
    private static let pendingCapacity = 16
    /// The largest SOCKS5 reply (ATYP 3 with a 255-byte name). More unconsumed
    /// handshake bytes than this is a proxy that is not speaking SOCKS5.
    private static let handshakeBufferLimit = 262

    private final class Session {
        enum Transport {
            case direct(socket: Int32, source: DispatchSourceRead)
            case proxied(ProxiedAssociation)
        }

        let transport: Transport
        let flow: VPhoneUDPFlow
        var lastActivity: Date

        init(transport: Transport, flow: VPhoneUDPFlow, lastActivity: Date) {
            self.transport = transport
            self.flow = flow
            self.lastActivity = lastActivity
        }
    }

    /// One flow's SOCKS5 UDP association. State only; the forwarder drives it.
    private final class ProxiedAssociation {
        enum Phase: String {
            case connect, greeting, auth, associate, ready
        }

        /// The TCP control connection to the proxy. It must stay open for the
        /// association to live (RFC 1928 §7).
        let control: Int32
        /// Waits for the non-blocking connect to finish. Nil once it has.
        var connectSource: DispatchSourceWrite?
        /// Reads the control connection; created once it is connected.
        var controlSource: DispatchSourceRead?
        /// The UDP socket connected to the relay. Nil until ready.
        var relaySource: DispatchSourceRead?
        var relaySocket: Int32 = -1
        var phase: Phase = .connect
        /// Handshake bytes received and not yet consumed.
        var inbound: [UInt8] = []
        /// Guest datagrams waiting for the association to become ready.
        var pending: [[UInt8]] = []
        /// One deadline from connect initiation to ready.
        var deadline: DispatchSourceTimer?
        /// The address and port named in every relayed datagram's header.
        let destination: (address: VPhoneIPv4Address, port: UInt16)
        private(set) var isClosed = false

        init(control: Int32, destination: (VPhoneIPv4Address, UInt16)) {
            self.control = control
            self.destination = destination
        }

        /// Close both sockets. Idempotent.
        func close() {
            guard !isClosed else { return }
            isClosed = true
            deadline?.cancel()
            deadline = nil
            pending = []
            relaySource?.cancel() // its cancel handler closes the relay socket
            relaySource = nil
            if let controlSource {
                controlSource.cancel() // its cancel handler closes the control socket
            } else if let connectSource {
                let descriptor = control
                connectSource.setCancelHandler { Darwin.close(descriptor) }
                connectSource.cancel()
            } else {
                Darwin.close(control)
            }
            connectSource = nil
            controlSource = nil
        }
    }

    private let queue: DispatchQueue
    private let configuration: VPhoneUserspaceNetworkConfiguration
    private let deliver: Deliver
    /// When set, guest UDP to port 443 is dropped so QUIC apps fall back to the
    /// interceptable TCP path. Only consulted on `queue`.
    private let blockQUIC: Bool
    /// The SOCKS5 upstream, or nil when no proxy is configured. Final from init,
    /// as for the TCP forwarder.
    private let upstream: VPhoneSOCKSUpstream?
    /// Carry non-gateway flows through the proxy.
    private let proxyUDP: Bool
    /// Carry gateway:53 through the proxy to this resolver.
    private let proxyDNS: VPhoneIPv4Address?
    /// One deadline covering connect + greeting + auth + ASSOCIATE reply.
    /// Production is 10 s, as for TCP; tests scale it.
    private let handshakeTimeout: TimeInterval
    /// Sink for the per-flow SOCKS failure line. Tests inject a collector.
    private let socksLog: @Sendable (String) -> Void
    /// The host's resolver for direct DNS. Injected so tests can observe it.
    private let hostResolver: () -> VPhoneIPv4Address?
    private var sessions: [VPhoneUDPFlowKey: Session] = [:]
    private var reaper: DispatchSourceTimer?
    private var isStopped = false
    /// Reused for every read. Allocating and zeroing a maximum-sized datagram on
    /// each burst is real work at QUIC rates, where hundreds of packets a second
    /// is ordinary. Only touched on `queue`.
    private var readBuffer = [UInt8](repeating: 0, count: VPhoneUDPForwarder.datagramCapacity)

    /// Marks `queue` as ours, so `sessionCount` can tell whether it is already on
    /// it rather than deadlocking against itself.
    private static let queueKey = DispatchSpecificKey<Void>()
    private static let log = Logger(subsystem: "com.vphone.tunnel", category: "udp")

    init(
        configuration: VPhoneUserspaceNetworkConfiguration,
        queue: DispatchQueue,
        blockQUIC: Bool = false,
        upstream: VPhoneSOCKSUpstream? = nil,
        proxyUDP: Bool = false,
        proxyDNS: VPhoneIPv4Address? = nil,
        handshakeTimeout: TimeInterval = 10,
        socksLog: (@Sendable (String) -> Void)? = nil,
        hostResolver: @escaping () -> VPhoneIPv4Address? = VPhoneHostResolver.preferred,
        deliver: @escaping Deliver,
    ) {
        self.configuration = configuration
        self.queue = queue
        self.blockQUIC = blockQUIC
        self.upstream = upstream
        self.proxyUDP = proxyUDP
        self.proxyDNS = proxyDNS
        self.handshakeTimeout = handshakeTimeout
        self.socksLog = socksLog ?? { line in Self.log.error("\(line, privacy: .public)") }
        self.hostResolver = hostResolver
        self.deliver = deliver
        queue.setSpecific(key: Self.queueKey, value: ())
    }

    /// Number of live flows. Exposed for tests and diagnostics.
    ///
    /// The only member callable from any thread: off the queue it hops on, on the
    /// queue it reads directly. Hopping unconditionally would deadlock, which is
    /// exactly the bug `start()` had.
    var sessionCount: Int {
        if DispatchQueue.getSpecific(key: Self.queueKey) != nil {
            return sessions.count
        }
        return queue.sync { sessions.count }
    }

    func start() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isStopped, reaper == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.idleTimeout, repeating: Self.idleTimeout)
        timer.setEventHandler { [weak self] in self?.reapIdleSessions() }
        timer.resume()
        reaper = timer
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isStopped else { return }
        isStopped = true
        reaper?.cancel()
        reaper = nil
        for session in sessions.values {
            closeSession(session)
        }
        sessions.removeAll()
    }

    /// Send one guest datagram onward. `flow` names both ends. On `queue`.
    func send(_ payload: [UInt8], for flow: VPhoneUDPFlow) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isStopped else { return }
        guard let session = session(for: flow) else { return }
        session.lastActivity = Date()
        switch session.transport {
        case let .direct(socket, _):
            let sent = payload.withUnsafeBytes { raw in
                // Qualified: the type has its own `send` for guest payloads.
                Darwin.send(socket, raw.baseAddress, raw.count, 0)
            }
            if sent != payload.count {
                // EAGAIN (the host's buffer is full) or EMSGSIZE (the datagram is
                // larger than this socket will carry). Either way the datagram is
                // gone, and a silent drop here looks like the network misbehaving.
                Self.log.error("udp to host failed: \(sent, privacy: .public)/\(payload.count, privacy: .public)B errno \(errno, privacy: .public)")
            }
        case let .proxied(association):
            if association.phase == .ready {
                sendToRelay(payload, session: session, association: association)
            } else {
                if association.pending.count >= Self.pendingCapacity {
                    association.pending.removeFirst()
                }
                association.pending.append(payload)
            }
        }
    }

    // MARK: - Sessions

    private func session(for flow: VPhoneUDPFlow) -> Session? {
        let key = flow.key
        if let existing = sessions[key] {
            // A new request on the same flow is what keeps it alive.
            if existing.flow.guestHardware.bytes != flow.guestHardware.bytes {
                // The guest came back with a different MAC (a re-created NIC).
                // Rebuild rather than answer to the wrong address.
                closeSession(existing)
                sessions[key] = nil
            } else {
                return existing
            }
        }
        switch resolveDestination(for: flow) {
        case .drop:
            return nil
        case let .direct(address, port):
            return createDirectSession(for: flow, key: key, address: address, port: port)
        case let .proxied(address, port):
            return createProxiedSession(for: flow, key: key, destination: (address, port))
        }
    }

    private func createDirectSession(for flow: VPhoneUDPFlow, key: VPhoneUDPFlowKey, address: VPhoneIPv4Address, port: UInt16) -> Session? {
        guard let descriptor = Self.connectedUDPSocket(to: address, port: port) else { return nil }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        let session = Session(
            transport: .direct(socket: descriptor, source: source),
            flow: flow,
            lastActivity: Date(),
        )
        source.setEventHandler { [weak self] in self?.drain(session, socket: descriptor) }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        sessions[key] = session
        return session
    }

    /// A non-blocking UDP socket connected to `address:port`, or nil.
    private static func connectedUDPSocket(to address: VPhoneIPv4Address, port: UInt16) -> Int32? {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return nil }
        _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)

        // A connected UDP socket: the kernel drops datagrams from anyone else, so
        // the guest cannot be reached by an unrelated sender.
        var socketAddress = Self.socketAddress(address, port)
        let connected = withUnsafePointer(to: &socketAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            close(descriptor)
            return nil
        }

        let flags = fcntl(descriptor, F_GETFL, 0)
        _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK)
        var bufferSize: Int32 = 256 << 10
        _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &bufferSize, socklen_t(MemoryLayout<Int32>.size))
        return descriptor
    }

    private static func socketAddress(_ address: VPhoneIPv4Address, _ port: UInt16) -> sockaddr_in {
        var result = sockaddr_in()
        result.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        result.sin_family = sa_family_t(AF_INET)
        result.sin_port = port.bigEndian
        let octets = address.bytes
        // Both fields are network order: leaving sin_addr in host order asks for
        // a different address entirely (EADDRNOTAVAIL on 127.0.0.1).
        let hostOrder = UInt32(octets[0]) << 24 | UInt32(octets[1]) << 16 | UInt32(octets[2]) << 8 | UInt32(octets[3])
        result.sin_addr = in_addr(s_addr: hostOrder.bigEndian)
        return result
    }

    /// Where a flow's datagrams go, checked in this order:
    ///
    /// 1. With `blockQUIC`, UDP/443 is dropped before anything else, proxied or not.
    /// 2. The guest is told its resolver is the gateway (`192.168.127.1`), so a
    ///    lookup arrives addressed to us. With `proxyDNS` it goes through the
    ///    proxy to that resolver, and the host's resolver is never consulted.
    /// 3. Otherwise a gateway lookup goes to the host's resolver — the same one
    ///    the host itself would use, VPN or not — and anything else sent to the
    ///    gateway goes to the Mac's loopback, as TCP does (see
    ///    `VPhoneTCPForwarder.gatewayAddress`).
    /// 4. With `proxyUDP`, every other flow goes through the proxy.
    /// 5. Everything else goes straight to its destination.
    private func resolveDestination(for flow: VPhoneUDPFlow) -> Route {
        // QUIC rides UDP/443. Dropping it forces the app onto TCP, which the
        // SOCKS path can intercept.
        if blockQUIC, flow.destinationPort == 443 {
            return .drop
        }
        let route: Route
        if flow.destinationAddress == configuration.hostAddress {
            if flow.destinationPort == 53, let proxyDNS {
                route = .proxied(proxyDNS, 53)
            } else if flow.destinationPort != 53 {
                route = .direct(VPhoneIPv4Address(127, 0, 0, 1), flow.destinationPort)
            } else if let resolver = hostResolver() {
                route = .direct(resolver, 53)
            } else {
                route = .direct(flow.destinationAddress, flow.destinationPort)
            }
        } else if proxyUDP {
            route = .proxied(flow.destinationAddress, flow.destinationPort)
        } else {
            route = .direct(flow.destinationAddress, flow.destinationPort)
        }
        return route
    }

    private func drain(_ session: Session, socket: Int32) {
        while true {
            let received = readBuffer.withUnsafeMutableBytes { raw in
                recv(socket, raw.baseAddress, raw.count, 0)
            }
            if received <= 0 {
                return
            } // EAGAIN, or an ICMP error on the flow
            session.lastActivity = Date()
            deliver(session.flow, Array(readBuffer[0 ..< received]))
        }
    }

    private func reapIdleSessions() {
        let now = Date()
        for (key, session) in sessions where now.timeIntervalSince(session.lastActivity) >= Self.idleTimeout {
            closeSession(session)
            sessions[key] = nil
        }
    }

    private func closeSession(_ session: Session) {
        switch session.transport {
        case let .direct(_, source):
            source.cancel()
        case let .proxied(association):
            association.close()
        }
    }

    // MARK: - SOCKS5 UDP association (RFC 1928 UDP ASSOCIATE, RFC 1929 auth)

    private var proxyEndpoint: (address: VPhoneIPv4Address, port: UInt16, credentials: VPhoneSOCKSCredentials?)? {
        if case let .resolved(address, port, credentials) = upstream {
            return (address, port, credentials)
        }
        return nil
    }

    /// Start a non-blocking connect to the proxy. The session is registered
    /// straight away so datagrams queue while the handshake runs; nil when the
    /// attempt failed before it could start.
    private func createProxiedSession(
        for flow: VPhoneUDPFlow,
        key: VPhoneUDPFlowKey,
        destination: (VPhoneIPv4Address, UInt16),
    ) -> Session? {
        guard let proxy = proxyEndpoint else { return nil }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            logSOCKS(.connect, "connect failed")
            return nil
        }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL, 0) | O_NONBLOCK)
        _ = fcntl(descriptor, F_SETNOSIGPIPE, 1)
        var one: Int32 = 1
        _ = setsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))

        var address = Self.socketAddress(proxy.address, proxy.port)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 || errno == EINPROGRESS else {
            close(descriptor)
            logSOCKS(.connect, "connect failed")
            return nil
        }

        let association = ProxiedAssociation(control: descriptor, destination: destination)
        let session = Session(transport: .proxied(association), flow: flow, lastActivity: Date())
        sessions[key] = session

        // One deadline from connect initiation to ready.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + handshakeTimeout)
        timer.setEventHandler { [weak self] in
            guard !association.isClosed, association.phase != .ready else { return }
            self?.failProxied(session, association, phase: association.phase, reason: "timeout")
        }
        timer.resume()
        association.deadline = timer

        if connected == 0 {
            controlConnected(session, association)
        } else {
            // Writability means the attempt finished, either way.
            let writeSource = DispatchSource.makeWriteSource(fileDescriptor: descriptor, queue: queue)
            writeSource.setEventHandler { [weak self] in self?.finishConnect(session, association) }
            association.connectSource = writeSource
            writeSource.resume()
        }
        return association.isClosed ? nil : session
    }

    private func finishConnect(_ session: Session, _ association: ProxiedAssociation) {
        guard !association.isClosed, association.phase == .connect else { return }
        association.connectSource?.cancel()
        association.connectSource = nil
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        _ = getsockopt(association.control, SOL_SOCKET, SO_ERROR, &error, &length)
        guard error == 0 else {
            failProxied(session, association, phase: .connect, reason: "connect failed")
            return
        }
        controlConnected(session, association)
    }

    /// The control connection is open: start reading it and send the greeting.
    private func controlConnected(_ session: Session, _ association: ProxiedAssociation) {
        let descriptor = association.control
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.readControl(session, association) }
        source.setCancelHandler { Darwin.close(descriptor) }
        association.controlSource = source
        source.resume()
        association.phase = .greeting
        writeControl(VPhoneSOCKS5.greeting(credentials: proxyEndpoint?.credentials), session, association)
    }

    /// Write handshake bytes to the control connection. They are tiny; a short
    /// or failed write means the proxy is gone.
    @discardableResult
    private func writeControl(_ bytes: [UInt8], _ session: Session, _ association: ProxiedAssociation) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { raw in
                Darwin.send(association.control, raw.baseAddress, raw.count, 0)
            }
            if written > 0 {
                offset += written
                continue
            }
            if written < 0, errno == EINTR {
                continue
            }
            failProxied(session, association, phase: association.phase, reason: "closed")
            return false
        }
        return true
    }

    /// Drain the control connection. During the handshake the bytes drive it;
    /// once ready they are discarded, and only a close or error matters.
    private func readControl(_ session: Session, _ association: ProxiedAssociation) {
        var buffer = [UInt8](repeating: 0, count: 512)
        var closed = false
        while !association.isClosed {
            let received = buffer.withUnsafeMutableBytes { raw in
                recv(association.control, raw.baseAddress, raw.count, 0)
            }
            if received > 0 {
                if association.phase != .ready {
                    association.inbound += buffer[0 ..< received]
                }
                continue
            }
            if received < 0, errno == EINTR {
                continue
            }
            if received < 0, errno == EAGAIN {
                break
            }
            closed = true // EOF or a socket error
            break
        }
        guard !association.isClosed else { return }
        if association.phase != .ready {
            guard association.inbound.count <= Self.handshakeBufferLimit else {
                failProxied(session, association, phase: association.phase, reason: "malformed")
                return
            }
            // A proxy may send its error reply and then close: parse what
            // arrived before declaring the connection closed.
            advanceHandshake(session, association)
        }
        if closed, !association.isClosed {
            failProxied(session, association, phase: association.phase, reason: "closed")
        }
    }

    /// Consume as much of `inbound` as each phase needs; return while a reply
    /// is still incomplete.
    private func advanceHandshake(_ session: Session, _ association: ProxiedAssociation) {
        while !association.isClosed {
            let inbound = association.inbound
            switch association.phase {
            case .connect, .ready:
                return

            case .greeting:
                guard inbound.count >= 2 else { return }
                guard inbound[0] == 0x05 else {
                    failProxied(session, association, phase: .greeting, reason: "malformed")
                    return
                }
                association.inbound.removeFirst(2)
                switch inbound[1] {
                case 0x00:
                    association.phase = .associate
                    guard sendAssociate(session, association) else { return }
                case 0x02 where proxyEndpoint?.credentials != nil:
                    association.phase = .auth
                    guard let credentials = proxyEndpoint?.credentials,
                          writeControl(VPhoneSOCKS5.authFrame(credentials), session, association)
                    else { return }
                default:
                    // Any other method, including `02` we never offered.
                    failProxied(session, association, phase: .greeting, reason: "reply \(VPhoneSOCKS5.hex(inbound[1]))")
                    return
                }

            case .auth:
                // RFC 1929 status: version `01`, status `00` on success.
                guard inbound.count >= 2 else { return }
                guard inbound[0] == 0x01 else {
                    failProxied(session, association, phase: .auth, reason: "malformed")
                    return
                }
                guard inbound[1] == 0x00 else {
                    failProxied(session, association, phase: .auth, reason: "reply \(VPhoneSOCKS5.hex(inbound[1]))")
                    return
                }
                association.inbound.removeFirst(2)
                association.phase = .associate
                guard sendAssociate(session, association) else { return }

            case .associate:
                guard inbound.count >= 2 else { return }
                guard inbound[0] == 0x05 else {
                    failProxied(session, association, phase: .associate, reason: "malformed")
                    return
                }
                guard inbound[1] == 0x00 else {
                    failProxied(session, association, phase: .associate, reason: "reply \(VPhoneSOCKS5.hex(inbound[1]))")
                    return
                }
                let total: Int
                switch VPhoneSOCKS5.replyFraming(inbound) {
                case .need:
                    return
                case .invalid:
                    failProxied(session, association, phase: .associate, reason: "malformed")
                    return
                case let .length(length):
                    guard inbound.count >= length else { return }
                    total = length
                }
                let reply = VPhoneSOCKS5.boundEndpoint(inbound, length: total)
                guard let bound = reply.address, reply.port != 0 else {
                    failProxied(session, association, phase: .associate, reason: "malformed")
                    return
                }
                // A relay bound to the wildcard is on the proxy's own host.
                let relayAddress = bound == VPhoneIPv4Address(0, 0, 0, 0)
                    ? proxyEndpoint?.address ?? bound
                    : bound
                becomeReady(session, association, relay: relayAddress, port: reply.port)
                return
            }
        }
    }

    /// ASSOCIATE with an unspecified client address: the relay learns ours from
    /// the first datagram.
    private func sendAssociate(_ session: Session, _ association: ProxiedAssociation) -> Bool {
        let request = VPhoneSOCKS5.request(command: .udpAssociate, address: VPhoneIPv4Address(0, 0, 0, 0), port: 0)
        return writeControl(request, session, association)
    }

    /// Connect the relay socket and flush what queued during the handshake.
    private func becomeReady(_ session: Session, _ association: ProxiedAssociation, relay: VPhoneIPv4Address, port: UInt16) {
        guard let descriptor = Self.connectedUDPSocket(to: relay, port: port) else {
            failProxied(session, association, phase: .associate, reason: "connect failed")
            return
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.drainRelay(session, association) }
        source.setCancelHandler { close(descriptor) }
        association.relaySocket = descriptor
        association.relaySource = source
        source.resume()

        association.deadline?.cancel()
        association.deadline = nil
        association.inbound = [] // anything behind the reply is discarded
        association.phase = .ready
        let pending = association.pending
        association.pending = []
        for payload in pending where !association.isClosed {
            sendToRelay(payload, session: session, association: association)
        }
    }

    private func sendToRelay(_ payload: [UInt8], session: Session, association: ProxiedAssociation) {
        let destination = association.destination
        let datagram = VPhoneSOCKS5.udpHeader(address: destination.address, port: destination.port) + payload
        let sent = datagram.withUnsafeBytes { raw in
            Darwin.send(association.relaySocket, raw.baseAddress, raw.count, 0)
        }
        if sent == datagram.count {
            return
        }
        if sent < 0, errno != EAGAIN {
            failProxied(session, association, phase: .ready, reason: "closed")
            return
        }
        Self.log.error("udp to relay failed: \(sent, privacy: .public)/\(datagram.count, privacy: .public)B errno \(errno, privacy: .public)")
    }

    private func drainRelay(_ session: Session, _ association: ProxiedAssociation) {
        while !association.isClosed {
            let received = readBuffer.withUnsafeMutableBytes { raw in
                recv(association.relaySocket, raw.baseAddress, raw.count, 0)
            }
            if received < 0 {
                if errno == EINTR { continue }
                if errno != EAGAIN {
                    // e.g. ECONNREFUSED: the relay's socket is gone.
                    failProxied(session, association, phase: .ready, reason: "closed")
                }
                return
            }
            // Fragments, non-IPv4 headers and short datagrams are discarded.
            guard let datagram = VPhoneSOCKS5.parseUDPDatagram(Array(readBuffer[0 ..< received])) else { continue }
            session.lastActivity = Date()
            deliver(session.flow, datagram.payload)
        }
    }

    /// Log one line, drop the pending datagrams, close both sockets and forget
    /// the session; the next guest datagram starts a fresh association.
    private func failProxied(_ session: Session, _ association: ProxiedAssociation, phase: ProxiedAssociation.Phase, reason: String) {
        guard !association.isClosed else { return }
        logSOCKS(phase, reason)
        association.close()
        if sessions[session.flow.key] === session {
            sessions[session.flow.key] = nil
        }
    }

    /// `socks <addr>:<port>: <phase> <reason>`. A failure after ready is in the
    /// `relay` phase.
    private func logSOCKS(_ phase: ProxiedAssociation.Phase, _ reason: String) {
        guard let proxy = proxyEndpoint else { return }
        let name = phase == .ready ? "relay" : phase.rawValue
        socksLog("socks \(proxy.address):\(proxy.port): \(name) \(reason)")
    }
}
