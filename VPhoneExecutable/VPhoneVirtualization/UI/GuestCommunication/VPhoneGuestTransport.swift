import Darwin
import Foundation
import os
import Virtualization
import VPhoneCoreKit

// MARK: - Guest Socket Connection

/// A connected guest VSOCK stream abstracted over PV=3 (`VZVirtioSocketConnection`)
/// and Full-SIP Hypervisor (host Unix-domain socket bridged to VirtIO-vsock).
///
/// Owns its underlying descriptor or `VZVirtioSocketConnection` and closes it
/// exactly once via `close()` or `deinit`.
final class VPhoneGuestSocketConnection: @unchecked Sendable {
    private enum Backing: @unchecked Sendable {
        case vz(VZVirtioSocketConnection)
        case fd(Int32)
        case closed
    }

    private let state: OSAllocatedUnfairLock<Backing>

    init(vzConnection: VZVirtioSocketConnection) {
        state = OSAllocatedUnfairLock(initialState: .vz(vzConnection))
    }

    init(ownedFileDescriptor fd: Int32) {
        state = OSAllocatedUnfairLock(initialState: .fd(fd))
    }

    deinit {
        close()
    }

    var fileDescriptor: Int32 {
        state.withLock { backing in
            switch backing {
            case let .vz(connection):
                connection.fileDescriptor
            case let .fd(fd):
                fd
            case .closed:
                -1
            }
        }
    }

    func close() {
        let previous = state.withLock { backing -> Backing in
            let current = backing
            backing = .closed
            return current
        }
        switch previous {
        case let .vz(connection):
            connection.close()
        case let .fd(fd):
            if fd >= 0 {
                _ = Darwin.close(fd)
            }
        case .closed:
            break
        }
    }
}

// MARK: - Guest Transport

/// Backend-agnostic VSOCK transport to guest services (port 1339 `vphoned`,
/// port 1338 virtual camera).
enum VPhoneGuestTransport: @unchecked Sendable {
    enum TransportError: LocalizedError, CustomStringConvertible {
        case portUnavailable(UInt32)
        case unixConnectFailed(port: UInt32, path: String, detail: String)

        var errorDescription: String? {
            switch self {
            case let .portUnavailable(port):
                "Guest VSOCK port \(port) has no backing host socket."
            case let .unixConnectFailed(port, path, detail):
                "Could not connect to guest VSOCK port \(port) via \(path): \(detail)"
            }
        }

        var description: String { errorDescription ?? "guest transport error" }
    }

    case vz(VZVirtioSocketDevice)
    case unix(portSockets: [UInt32: String])

    private static let unixConnectQueue = DispatchQueue(
        label: "com.vphone.guest-transport.unix",
        qos: .userInitiated,
        attributes: .concurrent,
    )

    func connect(
        toPort port: UInt32,
        completion: @escaping @Sendable (Result<VPhoneGuestSocketConnection, any Error>) -> Void,
    ) {
        switch self {
        case let .vz(device):
            nonisolated(unsafe) let vzDevice = device
            Task { @MainActor in
                vzDevice.connect(toPort: port) { result in
                    switch result {
                    case let .success(connection):
                        completion(.success(VPhoneGuestSocketConnection(vzConnection: connection)))
                    case let .failure(error):
                        completion(.failure(error))
                    }
                }
            }
        case let .unix(portSockets):
            guard let path = portSockets[port], !path.isEmpty else {
                completion(.failure(TransportError.portUnavailable(port)))
                return
            }
            Self.unixConnectQueue.async {
                switch VPhoneUnixSocket.connect(to: path) {
                case let .success(fd):
                    completion(.success(VPhoneGuestSocketConnection(ownedFileDescriptor: fd)))
                case let .failure(error):
                    let detail: String = switch error {
                    case .pathTooLong:
                        "socket path exceeds sun_path limit"
                    case let .socket(code):
                        "socket: \(String(cString: strerror(code)))"
                    case let .connect(code):
                        "connect: \(String(cString: strerror(code)))"
                    }
                    completion(.failure(TransportError.unixConnectFailed(port: port, path: path, detail: detail)))
                }
            }
        }
    }

    func connect(toPort port: UInt32) async throws -> VPhoneGuestSocketConnection {
        try await withCheckedThrowingContinuation { continuation in
            connect(toPort: port) { result in
                continuation.resume(with: result)
            }
        }
    }
}
