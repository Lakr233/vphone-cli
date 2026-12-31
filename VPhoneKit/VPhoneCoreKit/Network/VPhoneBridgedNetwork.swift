import Darwin
import Foundation
import SystemConfiguration

/// Guest NIC frames forwarded to a root `vphone-vmnet-relay`.
///
/// The relay owns the vmnet bridged interface. This process stays
/// unprivileged: it only copies Ethernet frames between the hypervisor's
/// datagram socket and the relay socket.
public final class VPhoneBridgedNetwork: @unchecked Sendable {
    public let guestSocketFileDescriptor: Int32
    private let hostDescriptor: Int32
    private let relayDescriptor: Int32
    private let clientSocketPath: String
    private let queue = DispatchQueue(label: "com.vphone.bridged-network")
    private var hostSource: DispatchSourceRead?
    private var relaySource: DispatchSourceRead?
    private var stopped = false
    private var frameBuffer = [UInt8](repeating: 0, count: 9216)

    public init(relaySocket: URL, guestFileDescriptorOut: inout Int32) throws {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else {
            throw VPhoneUserspaceNetworkError.socketPairFailed(errno: errno)
        }
        _ = fcntl(pair[1], F_SETFD, fcntl(pair[1], F_GETFD, 0) | FD_CLOEXEC)
        _ = fcntl(pair[0], F_SETFD, fcntl(pair[0], F_GETFD, 0) & ~FD_CLOEXEC)
        Self.setSocketBuffers(pair[0])
        Self.setSocketBuffers(pair[1])

        let relay = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard relay >= 0 else {
            close(pair[0])
            close(pair[1])
            throw VPhoneBridgedNetworkError.relayUnavailable(relaySocket.path)
        }
        Self.setSocketBuffers(relay)

        // An unbound AF_UNIX datagram socket has an empty source path, so the
        // relay's sendto() back to the guest fails with ENOENT.
        let clientPath = VPhoneVmnetRelay.clientSocketURL(
            forMachineDirectory: relaySocket.deletingLastPathComponent(),
        ).path
        guard let clientAddress = Self.unixAddress(path: clientPath),
              let relayAddress = Self.unixAddress(path: relaySocket.path)
        else {
            close(pair[0])
            close(pair[1])
            close(relay)
            throw VPhoneBridgedNetworkError.relayUnavailable(relaySocket.path)
        }
        unlink(clientPath)
        var bindAddress = clientAddress
        let bound = withUnsafePointer(to: &bindAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(relay, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            close(pair[0])
            close(pair[1])
            close(relay)
            throw VPhoneBridgedNetworkError.relayUnavailable(clientPath)
        }
        _ = chmod(clientPath, 0o600)
        var connectAddress = relayAddress
        let connected = withUnsafePointer(to: &connectAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(relay, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            close(pair[0])
            close(pair[1])
            close(relay)
            unlink(clientPath)
            throw VPhoneBridgedNetworkError.relayUnavailable(relaySocket.path)
        }
        _ = fcntl(relay, F_SETFD, fcntl(relay, F_GETFD, 0) | FD_CLOEXEC)
        _ = fcntl(pair[1], F_SETFL, fcntl(pair[1], F_GETFL, 0) | O_NONBLOCK)
        _ = fcntl(relay, F_SETFL, fcntl(relay, F_GETFL, 0) | O_NONBLOCK)

        guestSocketFileDescriptor = pair[0]
        hostDescriptor = pair[1]
        relayDescriptor = relay
        clientSocketPath = clientPath
        guestFileDescriptorOut = pair[0]
    }

    public func start() {
        queue.sync {
            guard hostSource == nil, !stopped else { return }
            let host = DispatchSource.makeReadSource(fileDescriptor: hostDescriptor, queue: queue)
            host.setEventHandler { [weak self] in self?.forward(from: self?.hostDescriptor ?? -1, to: self?.relayDescriptor ?? -1) }
            let relay = DispatchSource.makeReadSource(fileDescriptor: relayDescriptor, queue: queue)
            relay.setEventHandler { [weak self] in self?.forward(from: self?.relayDescriptor ?? -1, to: self?.hostDescriptor ?? -1) }
            hostSource = host
            relaySource = relay
            host.resume()
            relay.resume()
        }
    }

    public func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            hostSource?.cancel()
            relaySource?.cancel()
            hostSource = nil
            relaySource = nil
            close(hostDescriptor)
            close(relayDescriptor)
            close(guestSocketFileDescriptor)
            unlink(clientSocketPath)
        }
    }

    private func forward(from source: Int32, to destination: Int32) {
        guard source >= 0, destination >= 0 else { return }
        while true {
            let count = frameBuffer.withUnsafeMutableBytes { buffer in
                recv(source, buffer.baseAddress, buffer.count, 0)
            }
            if count <= 0 { break }
            _ = frameBuffer.withUnsafeBytes { buffer in
                send(destination, buffer.baseAddress, count, 0)
            }
        }
    }

    fileprivate static func unixAddress(path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        path.withCString { source in
            withUnsafeMutablePointer(to: &address.sun_path) { destination in
                destination.withMemoryRebound(to: CChar.self, capacity: path.utf8.count + 1) { buffer in
                    _ = strcpy(buffer, source)
                }
            }
        }
        return address
    }

    private static func setSocketBuffers(_ descriptor: Int32) {
        var size: Int32 = 4 << 20
        _ = setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }
}

public enum VPhoneBridgedNetworkError: Error, Equatable, LocalizedError {
    case relayUnavailable(String)
    case relayStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .relayUnavailable(path):
            "The bridged network relay is not listening at \(path)."
        case let .relayStartFailed(reason):
            "Unable to start the bridged network relay: \(reason)"
        }
    }
}

/// Starts `vphone-vmnet-relay` as root when the machine is set to bridged.
public enum VPhoneVmnetRelay {
    public static func socketURL(forMachineDirectory directory: URL) -> URL {
        directory.appendingPathComponent("vphone-vmnet.sock")
    }

    public static func clientSocketURL(forMachineDirectory directory: URL) -> URL {
        directory.appendingPathComponent("vphone-vmnet-client.sock")
    }

    public static func ensureRunning(
        interface: String,
        machineDirectory: URL,
        relayExecutable: URL,
    ) throws {
        let socket = socketURL(forMachineDirectory: machineDirectory)
        if canConnect(socket) { return }
        guard FileManager.default.isExecutableFile(atPath: relayExecutable.path) else {
            throw VPhoneBridgedNetworkError.relayStartFailed("missing \(relayExecutable.path)")
        }
        let arguments = [
            relayExecutable.path,
            "--interface", interface,
            "--socket", socket.path,
            "--owner-uid", String(getuid()),
        ]
        guard geteuid() == 0 else {
            throw VPhoneBridgedNetworkError.relayStartFailed(
                "start the machine from Launchpad, or run vphone-vmnet-relay as root",
            )
        }
        try spawn(arguments)

        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if canConnect(socket) { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw VPhoneBridgedNetworkError.relayStartFailed("relay did not open \(socket.path)")
    }

    /// The first enabled network service that has a device, in the same order
    /// as System Settings > Network.
    public static func defaultInterface() -> String? {
        guard let prefs = SCPreferencesCreate(nil, "vphone-bridge" as CFString, nil),
              let set = SCNetworkSetCopyCurrent(prefs),
              let services = SCNetworkSetCopyServices(set) as? [SCNetworkService]
        else { return nil }

        let order = (SCNetworkSetGetServiceOrder(set) as? [String]) ?? []
        var byID: [String: SCNetworkService] = [:]
        for service in services {
            if let id = SCNetworkServiceGetServiceID(service) as String? {
                byID[id] = service
            }
        }
        let ordered = order.compactMap { byID[$0] } + services.filter { service in
            guard let id = SCNetworkServiceGetServiceID(service) as String? else { return false }
            return !order.contains(id)
        }
        for service in ordered {
            guard SCNetworkServiceGetEnabled(service),
                  let interface = SCNetworkServiceGetInterface(service),
                  let name = SCNetworkInterfaceGetBSDName(interface) as String?,
                  !name.isEmpty
            else { continue }
            return name
        }
        return nil
    }

    private static func spawn(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: arguments[0])
        process.arguments = Array(arguments.dropFirst())
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.standardError
        try process.run()
    }

    public static func isListening(_ socketURL: URL) -> Bool {
        canConnect(socketURL)
    }

    private static func canConnect(_ socketURL: URL) -> Bool {
        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard var address = VPhoneBridgedNetwork.unixAddress(path: socketURL.path) else { return false }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        } == 0
    }
}
