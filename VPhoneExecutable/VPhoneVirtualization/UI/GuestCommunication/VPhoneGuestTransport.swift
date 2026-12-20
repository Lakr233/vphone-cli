import Darwin
import Foundation
import os
import VPhoneCoreKit

// MARK: - Guest Socket Connection

/// A connected guest VSOCK stream: a host Unix-domain socket that vphone-hv
/// bridges to the guest's VirtIO-vsock.
///
/// Owns its descriptor and closes it exactly once via `close()` or `deinit`.
final class VPhoneGuestSocketConnection: @unchecked Sendable {
    private let state: OSAllocatedUnfairLock<Int32>

    init(ownedFileDescriptor fd: Int32) {
        state = OSAllocatedUnfairLock(initialState: fd)
    }

    deinit {
        close()
    }

    /// -1 once closed.
    var fileDescriptor: Int32 {
        state.withLock { $0 }
    }

    func close() {
        let previous = state.withLock { fd -> Int32 in
            defer { fd = -1 }
            return fd
        }
        if previous >= 0 {
            _ = Darwin.close(previous)
        }
    }
}

// MARK: - Guest Transport

/// VSOCK transport to guest services (port 1339 `vphoned`, port 1338 virtual
/// camera), each port reached through its host Unix-domain socket.
struct VPhoneGuestTransport: Sendable {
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

    let portSockets: [UInt32: String]

    private static let unixConnectQueue = DispatchQueue(
        label: "com.vphone.guest-transport.unix",
        qos: .userInitiated,
        attributes: .concurrent,
    )

    func connect(
        toPort port: UInt32,
        completion: @escaping @Sendable (Result<VPhoneGuestSocketConnection, any Error>) -> Void,
    ) {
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

    func connect(toPort port: UInt32) async throws -> VPhoneGuestSocketConnection {
        try await withCheckedThrowingContinuation { continuation in
            connect(toPort: port) { result in
                continuation.resume(with: result)
            }
        }
    }
}
