import Darwin
import Foundation
import os

// MARK: - Directory helpers

enum VPhoneUserspacePeerDirectory {
    /// Short base directory under `/tmp` so `sockaddr_un.sun_path` stays well
    /// below Darwin's 104-byte limit even with subnet and socket names.
    static var defaultBaseDirectory: URL {
        URL(fileURLWithPath: "/tmp/vpnet-\(getuid())", isDirectory: true)
    }

    /// Deterministic short directory name for a subnet (e.g. `c0a87f0018`).
    static func subnetDirectory(baseDirectory: URL, subnet: VPhoneIPv4Subnet) -> URL {
        let name = String(format: "%08x%02x", subnet.network.raw, subnet.prefixLength)
        return baseDirectory.appendingPathComponent(name, isDirectory: true)
    }

    /// Creates `path` with mode `0700` if needed and verifies via `lstat` that
    /// the leaf entry is a real directory owned by the current user (never a
    /// symlink or another user's directory under world-writable `/tmp`).
    static func ensureOwnedDirectory(_ path: String) -> Bool {
        if mkdir(path, 0o700) != 0, errno != EEXIST {
            return false
        }
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            return false
        }
        if (info.st_mode & 0o077) != 0 {
            _ = chmod(path, 0o700)
        }
        return true
    }
}

// MARK: - IPv4 flock lease

/// Holds an exclusive non-blocking kernel `flock` on a per-IP lock file so
/// concurrent VMs on the same subnet never collide on default DHCP addresses.
///
/// Lock files are never unlinked: unlinking while another process holds `flock`
/// would let a third process create a new inode at the same path and break
/// mutual exclusion. Kernel `flock` is released automatically on `release()`,
/// process exit, or `kill -9`.
final class VPhoneUserspacePeerLease: @unchecked Sendable {
    private static let log = Logger(subsystem: "com.vphone.tunnel", category: "lease")

    let address: VPhoneIPv4Address
    let baseDirectoryPath: String
    let subnet: VPhoneIPv4Subnet
    let hostAddress: VPhoneIPv4Address
    let preferredAddress: VPhoneIPv4Address
    let hasFixedAddress: Bool
    private let descriptorLock: OSAllocatedUnfairLock<Int32>

    private init(
        address: VPhoneIPv4Address,
        baseDirectoryPath: String,
        subnet: VPhoneIPv4Subnet,
        hostAddress: VPhoneIPv4Address,
        preferredAddress: VPhoneIPv4Address,
        hasFixedAddress: Bool,
        descriptor: Int32,
    ) {
        self.address = address
        self.baseDirectoryPath = baseDirectoryPath
        self.subnet = subnet
        self.hostAddress = hostAddress
        self.preferredAddress = preferredAddress
        self.hasFixedAddress = hasFixedAddress
        descriptorLock = OSAllocatedUnfairLock(initialState: descriptor)
    }

    var isLocked: Bool {
        descriptorLock.withLock { $0 >= 0 }
    }

    func matches(_ configuration: VPhoneUserspaceNetworkConfiguration) -> Bool {
        guard isLocked,
              let baseDirectory = configuration.peerBaseDirectory,
              baseDirectory.standardizedFileURL.path == baseDirectoryPath,
              configuration.subnet == subnet,
              configuration.hostAddress == hostAddress,
              configuration.hasFixedAddress == hasFixedAddress
        else { return false }
        return hasFixedAddress
            ? configuration.guestAddress == address
            : configuration.guestAddress == preferredAddress
    }

    deinit {
        release()
    }

    /// Close the lock file descriptor, releasing the `flock`. Idempotent.
    func release() {
        let fd = descriptorLock.withLock { current -> Int32 in
            let old = current
            current = -1
            return old
        }
        if fd >= 0 {
            close(fd)
        }
    }

    /// Acquire a lease in `baseDirectory` for `subnet`.
    ///
    /// - When `hasFixedAddress` is false, probes assignable addresses starting
    ///   at `preferredAddress` (`.3`, `.4`, `.5`, …), wrapping through the
    ///   subnet while skipping network, broadcast, and `hostAddress`.
    /// - When `hasFixedAddress` is true, keeps `preferredAddress` and attempts
    ///   to lock it so DHCP peers skip it; if already held by another VM, logs
    ///   a clear conflict warning.
    static func acquire(
        baseDirectory: URL,
        subnet: VPhoneIPv4Subnet,
        hostAddress: VPhoneIPv4Address,
        preferredAddress: VPhoneIPv4Address,
        hasFixedAddress: Bool,
    ) -> VPhoneUserspacePeerLease {
        let basePath = baseDirectory.standardizedFileURL.path
        func makeLease(_ address: VPhoneIPv4Address, descriptor: Int32) -> VPhoneUserspacePeerLease {
            VPhoneUserspacePeerLease(
                address: address,
                baseDirectoryPath: basePath,
                subnet: subnet,
                hostAddress: hostAddress,
                preferredAddress: preferredAddress,
                hasFixedAddress: hasFixedAddress,
                descriptor: descriptor,
            )
        }

        let subnetURL = VPhoneUserspacePeerDirectory.subnetDirectory(baseDirectory: baseDirectory, subnet: subnet)
        let leasesURL = subnetURL.appendingPathComponent("leases", isDirectory: true)
        guard VPhoneUserspacePeerDirectory.ensureOwnedDirectory(baseDirectory.path),
              VPhoneUserspacePeerDirectory.ensureOwnedDirectory(subnetURL.path),
              VPhoneUserspacePeerDirectory.ensureOwnedDirectory(leasesURL.path)
        else {
            Self.log.error("peer lease directory unavailable at \(leasesURL.path, privacy: .public)")
            return makeLease(preferredAddress, descriptor: -1)
        }

        if hasFixedAddress {
            if let fd = tryLock(preferredAddress, in: leasesURL.path) {
                return makeLease(preferredAddress, descriptor: fd)
            }
            let message = "[vphone] Warning: IPv4 address \(preferredAddress) on \(subnet) is already in use by another running VM"
            Self.log.warning("\(message, privacy: .public)")
            fputs(message + "\n", stderr)
            return makeLease(preferredAddress, descriptor: -1)
        }

        let firstAssignable = subnet.network.raw &+ 1
        let lastAssignable = subnet.broadcast.raw &- 1
        guard firstAssignable <= lastAssignable else {
            return makeLease(preferredAddress, descriptor: -1)
        }

        let totalAssignable = UInt64(lastAssignable) - UInt64(firstAssignable) + 1
        let maxProbes = Int(min(totalAssignable, 1024))
        var candidateRaw = subnet.isAssignable(preferredAddress) ? preferredAddress.raw : firstAssignable
        for _ in 0 ..< maxProbes {
            let candidate = VPhoneIPv4Address(candidateRaw)
            if candidate != hostAddress, subnet.isAssignable(candidate),
               let fd = tryLock(candidate, in: leasesURL.path)
            {
                return makeLease(candidate, descriptor: fd)
            }
            candidateRaw = candidateRaw == lastAssignable ? firstAssignable : (candidateRaw &+ 1)
        }

        Self.log.error("no free IPv4 lease available on \(subnet.description, privacy: .public); falling back to \(preferredAddress.description, privacy: .public)")
        return makeLease(preferredAddress, descriptor: -1)
    }

    private static func tryLock(_ address: VPhoneIPv4Address, in leasesDirectory: String) -> Int32? {
        let path = "\(leasesDirectory)/\(String(format: "%08x", address.raw)).lock"
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            return nil
        }
        // Record the PID for human diagnostics; kernel flock alone determines liveness.
        _ = ftruncate(fd, 0)
        let pidLine = "\(getpid())\n"
        _ = pidLine.withCString { pointer in
            pwrite(fd, pointer, strlen(pointer), 0)
        }
        return fd
    }
}

// MARK: - L2 Peer Switch

/// Serverless userspace L2 Ethernet switch connecting concurrent VMs on the
/// same subnet over per-VM `AF_UNIX` `SOCK_DGRAM` sockets.
///
/// Carrying raw L2 Ethernet frames lets IPv4, IPv6 link-local (`fe80::`), ARP,
/// NDP, mDNS (`_nrd._tcp`, `_btvc._tcp`, `_airplay._tcp`), IKEv2, TCP, and UDP
/// flow directly between VMs without root, a daemon, or private entitlements.
///
/// Threading: all mutable state is touched exclusively on `queue` (the owning
/// `VPhoneUserspaceNetwork`'s serial queue).
final class VPhoneUserspacePeerSwitch: @unchecked Sendable {
    private static let log = Logger(subsystem: "com.vphone.tunnel", category: "peers")
    private static let instanceCounter = OSAllocatedUnfairLock(initialState: UInt64(0))
    private static let frameCapacity = 9216
    private static let socketBufferSize: Int32 = 4 << 20

    public static var defaultBaseDirectory: URL {
        VPhoneUserspacePeerDirectory.defaultBaseDirectory
    }

    private struct PeerEndpoint {
        let path: String
        var address: sockaddr_un
        let length: socklen_t
    }

    private let baseDirectory: URL
    private let subnet: VPhoneIPv4Subnet
    private let subnetDirectory: URL
    private let ownFileName: String
    private let ownSocketPath: String
    private let queue: DispatchQueue
    private let deliverToGuest: ([UInt8]) -> Void

    private var socketFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var directorySource: DispatchSourceFileSystemObject?
    private var peers: [String: PeerEndpoint] = [:]
    private var macTable: [VPhoneMACAddress: String] = [:]
    private var localMAC: VPhoneMACAddress?
    private var warnedDuplicateMAC = false
    private var readBuffer = [UInt8](repeating: 0, count: VPhoneUserspacePeerSwitch.frameCapacity)
    private var isStarted = false
    private var isStopped = false
    private let boundPathLock = OSAllocatedUnfairLock<String?>(initialState: nil)

    init?(
        baseDirectory: URL,
        subnet: VPhoneIPv4Subnet,
        initialMAC: VPhoneMACAddress?,
        queue: DispatchQueue,
        deliverToGuest: @escaping ([UInt8]) -> Void,
    ) {
        self.baseDirectory = baseDirectory
        self.subnet = subnet
        subnetDirectory = VPhoneUserspacePeerDirectory.subnetDirectory(baseDirectory: baseDirectory, subnet: subnet)
        let id = Self.instanceCounter.withLock { value -> UInt64 in
            value &+= 1
            return value
        }
        ownFileName = String(format: "%x-%llx.s", getpid(), id)
        ownSocketPath = subnetDirectory.appendingPathComponent(ownFileName, isDirectory: false).path
        guard Self.makeUnixAddress(path: ownSocketPath) != nil else {
            Self.log.error("peer socket path exceeds sun_path limit: \(self.ownSocketPath, privacy: .public)")
            return nil
        }
        self.queue = queue
        self.deliverToGuest = deliverToGuest
        localMAC = initialMAC
    }

    deinit {
        if let path = boundPathLock.withLock({ current -> String? in
            let old = current
            current = nil
            return old
        }) {
            unlink(path)
        }
        directorySource?.cancel()
        readSource?.cancel()
    }

    // MARK: - Lifecycle

    func start() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isStopped, !isStarted else { return }

        guard VPhoneUserspacePeerDirectory.ensureOwnedDirectory(baseDirectory.path),
              VPhoneUserspacePeerDirectory.ensureOwnedDirectory(subnetDirectory.path)
        else {
            Self.log.error("peer switch directory unavailable at \(self.subnetDirectory.path, privacy: .public)")
            return
        }

        guard var boundAddress = Self.makeUnixAddress(path: ownSocketPath) else {
            Self.log.error("peer socket path too long: \(self.ownSocketPath, privacy: .public)")
            return
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            Self.log.error("peer switch socket() failed errno \(errno, privacy: .public)")
            return
        }
        _ = fcntl(fd, F_SETFD, fcntl(fd, F_GETFD, 0) | FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        var bufSize = Self.socketBufferSize
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

        unlink(ownSocketPath)
        let bindResult = withUnsafePointer(to: &boundAddress.address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, boundAddress.length)
            }
        }
        guard bindResult == 0 else {
            Self.log.error("peer switch bind(\(self.ownSocketPath, privacy: .public)) failed errno \(errno, privacy: .public)")
            close(fd)
            return
        }

        isStarted = true
        socketFD = fd
        boundPathLock.withLock { $0 = ownSocketPath }

        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        readSource.setEventHandler { [weak self] in self?.drainIncoming() }
        readSource.setCancelHandler { close(fd) }
        readSource.resume()
        self.readSource = readSource

        let dirFD = open(subnetDirectory.path, O_EVTONLY | O_CLOEXEC)
        if dirFD >= 0 {
            let dirSource = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: dirFD,
                eventMask: [.write, .delete, .rename],
                queue: queue,
            )
            dirSource.setEventHandler { [weak self] in self?.refreshPeers() }
            dirSource.setCancelHandler { close(dirFD) }
            dirSource.resume()
            directorySource = dirSource
        }

        refreshPeers()
        Self.log.info("peer switch up on \(self.subnet.description, privacy: .public) at \(self.ownSocketPath, privacy: .public)")
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isStopped else { return }
        isStopped = true

        directorySource?.cancel()
        directorySource = nil
        readSource?.cancel()
        readSource = nil
        socketFD = -1
        peers.removeAll()
        macTable.removeAll()

        if let path = boundPathLock.withLock({ current -> String? in
            let old = current
            current = nil
            return old
        }) {
            unlink(path)
        }
    }

    // MARK: - MAC tracking

    func setLocalMAC(_ mac: VPhoneMACAddress) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard mac != .gateway, mac.isUnicast else { return }
        localMAC = mac
    }

    // MARK: - DHCP filter

    /// True for any unfragmented IPv4 UDP frame carrying DHCP (ports 67 or 68).
    /// DHCP never crosses between peers so each VM's own responder remains
    /// authoritative for its leased address.
    static func isDHCPFrame(_ ethernet: VPhoneEthernetFrame) -> Bool {
        guard ethernet.etherType == VPhoneEtherType.ipv4.rawValue else { return false }
        let ip = ethernet.payload
        guard ip.count >= 20, ip[0] >> 4 == 4 else { return false }
        let ihl = Int(ip[0] & 0x0F) * 4
        guard ihl >= 20, ip.count >= ihl + 8 else { return false }
        // Non-first fragments do not carry the UDP port header.
        let fragmentFlagsAndOffset = UInt16(ip[6] & 0x3F) << 8 | UInt16(ip[7])
        guard fragmentFlagsAndOffset == 0 else { return false }
        guard ip[9] == VPhoneIPProtocol.udp.rawValue else { return false }
        let srcPort = UInt16(ip[ihl]) << 8 | UInt16(ip[ihl + 1])
        let dstPort = UInt16(ip[ihl + 2]) << 8 | UInt16(ip[ihl + 3])
        return srcPort == VPhoneDHCPMessage.serverPort
            || srcPort == VPhoneDHCPMessage.clientPort
            || dstPort == VPhoneDHCPMessage.serverPort
            || dstPort == VPhoneDHCPMessage.clientPort
    }

    // MARK: - Forwarding (Guest -> Peers)

    func forwardFromGuest(_ frame: [UInt8], ethernet: VPhoneEthernetFrame) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isStopped, isStarted, socketFD >= 0 else { return }
        if ethernet.source != .gateway, ethernet.source.isUnicast {
            localMAC = ethernet.source
        }
        guard ethernet.destination != .gateway, !Self.isDHCPFrame(ethernet) else { return }

        if ethernet.destination.isUnicast {
            if let peerPath = macTable[ethernet.destination] {
                if peers[peerPath] == nil {
                    refreshPeers()
                }
                if let endpoint = peers[peerPath] {
                    if send(frame, to: endpoint) {
                        return
                    }
                    // Peer vanished; fall through to flood remaining peers.
                } else {
                    macTable.removeValue(forKey: ethernet.destination)
                }
            }
            if peers.isEmpty {
                refreshPeers()
            }
            flood(frame)
        } else {
            if peers.isEmpty {
                refreshPeers()
            }
            flood(frame)
        }
    }

    private func flood(_ frame: [UInt8]) {
        guard !peers.isEmpty else { return }
        let snapshot = Array(peers.values)
        for endpoint in snapshot {
            _ = send(frame, to: endpoint)
        }
    }

    /// Returns `true` when the peer endpoint is still valid (sent or transient
    /// backpressure), or `false` when the peer is gone and was evicted.
    private func send(_ frame: [UInt8], to endpoint: PeerEndpoint) -> Bool {
        var address = endpoint.address
        let sent = frame.withUnsafeBytes { raw in
            withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(socketFD, raw.baseAddress, raw.count, 0, $0, endpoint.length)
                }
            }
        }
        if sent == frame.count {
            return true
        }
        let code = errno
        if code == ENOENT || code == ECONNREFUSED {
            evictDeadPeer(at: endpoint.path)
            return false
        }
        // EAGAIN / ENOBUFS: drop without blocking so a stalled peer never
        // slows down this VM's frame loop.
        return true
    }

    private func evictDeadPeer(at path: String) {
        peers.removeValue(forKey: path)
        macTable = macTable.filter { $0.value != path }
        unlink(path)
    }

    // MARK: - Receiving (Peers -> Guest)

    private func drainIncoming() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isStopped, socketFD >= 0 else { return }

        var remaining = 128
        while remaining > 0 {
            remaining -= 1
            var sender = sockaddr_un()
            var senderLength = socklen_t(MemoryLayout<sockaddr_un>.size)
            let received = readBuffer.withUnsafeMutableBytes { raw in
                withUnsafeMutablePointer(to: &sender) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(socketFD, raw.baseAddress, raw.count, 0, $0, &senderLength)
                    }
                }
            }
            if received <= 0 {
                return
            }

            let frame = Array(readBuffer[0 ..< received])
            guard let ethernet = VPhoneEthernetFrame(bytes: frame) else { continue }
            guard ethernet.source != .gateway, ethernet.source.isUnicast else { continue }
            guard !Self.isDHCPFrame(ethernet) else { continue }

            if let localMAC, ethernet.source == localMAC {
                if !warnedDuplicateMAC {
                    warnedDuplicateMAC = true
                    let message = "[vphone] Warning: another running VM on \(subnet) is using MAC \(localMAC); "
                        + "give one of them a new MAC with 'vphone-cli vm config <name> --mac random' or clone with '--new-identity'"
                    Self.log.warning("\(message, privacy: .public)")
                    fputs(message + "\n", stderr)
                }
                continue
            }

            if let senderPath = Self.unixPath(from: sender, length: senderLength), senderPath != ownSocketPath {
                macTable[ethernet.source] = senderPath
                if peers[senderPath] == nil, let endpoint = Self.makePeerEndpoint(path: senderPath) {
                    peers[senderPath] = endpoint
                }
            }

            if !ethernet.destination.isUnicast || localMAC == nil || ethernet.destination == localMAC {
                deliverToGuest(frame)
            }
        }
    }

    // MARK: - Peer discovery

    private func refreshPeers() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isStopped else { return }
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: subnetDirectory.path) else {
            return
        }
        var updated: [String: PeerEndpoint] = [:]
        for name in entries where name.hasSuffix(".s") && name != ownFileName {
            let fullPath = subnetDirectory.appendingPathComponent(name, isDirectory: false).path
            if let existing = peers[fullPath] {
                updated[fullPath] = existing
            } else if let endpoint = Self.makePeerEndpoint(path: fullPath) {
                updated[fullPath] = endpoint
            }
        }
        peers = updated
        let validPaths = Set(updated.keys)
        macTable = macTable.filter { validPaths.contains($0.value) }
    }

    // MARK: - sockaddr_un helpers

    private static func makePeerEndpoint(path: String) -> PeerEndpoint? {
        guard let built = makeUnixAddress(path: path) else { return nil }
        return PeerEndpoint(path: path, address: built.address, length: built.length)
    }

    private static func makeUnixAddress(path: String) -> (address: sockaddr_un, length: socklen_t)? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard utf8.count < capacity else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in utf8.enumerated() {
                raw[index] = byte
            }
        }
        let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)!
        let length = socklen_t(pathOffset + utf8.count + 1)
        address.sun_len = UInt8(length)
        return (address, length)
    }

    private static func unixPath(from address: sockaddr_un, length: socklen_t) -> String? {
        let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)!
        guard Int(length) > pathOffset else { return nil }
        let maxBytes = min(Int(length) - pathOffset, MemoryLayout.size(ofValue: address.sun_path))
        var copy = address
        return withUnsafeBytes(of: &copy.sun_path) { raw -> String? in
            var bytes: [UInt8] = []
            bytes.reserveCapacity(maxBytes)
            for index in 0 ..< maxBytes {
                let byte = raw[index]
                if byte == 0 { break }
                bytes.append(byte)
            }
            return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
        }
    }
}
