import Foundation
import Network
import VPhoneCoreKit

/// A transparent H4-over-TCP Bluetooth controller connection.
@MainActor
final class VPhoneTCPHCIBackend: VPhoneHCIBackend {
    static let connectTimeoutSeconds = 5

    private struct ConnectError: Error, CustomStringConvertible {
        let description: String
    }

    private let endpoint: VPhoneBluetoothTCPEndpoint
    private let port: NWEndpoint.Port
    private var connection: NWConnection?
    private var framer = VPhoneH4Framer(direction: .fromController)
    private var pendingWriteBytes = 0
    /// Resumed once, by .ready or by close(error:). Non-nil only while connecting.
    private var connecting: CheckedContinuation<Void, any Error>?
    private var deliver: (@MainActor (VPhoneH4Packet) -> Void)?
    private var closed: (@MainActor () -> Void)?

    init(endpoint: VPhoneBluetoothTCPEndpoint) {
        self.endpoint = endpoint
        self.port = NWEndpoint.Port(rawValue: endpoint.port)!
    }

    convenience init(host: String = "127.0.0.1", port: UInt16) {
        self.init(endpoint: VPhoneBluetoothTCPEndpoint(host: host, port: port))
    }

    func start(
        deliver: @escaping @MainActor (VPhoneH4Packet) -> Void,
        closed: @escaping @MainActor () -> Void,
    ) async throws {
        try Task.checkCancellation()
        if connecting != nil { close() }
        self.deliver = deliver
        self.closed = closed
        guard connection == nil else { return }
        try await withCheckedThrowingContinuation { continuation in
            connecting = continuation
            openConnection()
        }
    }

    func send(_ packet: VPhoneH4Packet) {
        guard let connection, deliver != nil else { return }
        let bytes = packet.bytes
        let byteCount = bytes.count
        guard pendingWriteBytes + byteCount <= VPhoneHCIWriteBuffer.limit else {
            controllerClosed(connection, reason: "TCP output overflow")
            return
        }
        pendingWriteBytes += byteCount
        connection.send(content: bytes, completion: .contentProcessed { [weak self, weak connection] error in
            MainActor.assumeIsolated {
                guard let self, let connection, self.connection === connection else { return }
                self.pendingWriteBytes = max(0, self.pendingWriteBytes - byteCount)
                if let error {
                    self.controllerClosed(connection, reason: "\(error)")
                }
            }
        })
    }

    /// Keep the TCP socket and H4 framer open while the guest stream reconnects.
    /// Cancel an unfinished connect attempt immediately so no orphan socket lingers.
    func stop() {
        if connecting != nil {
            close()
            return
        }
        deliver = nil
        closed = nil
    }

    /// VM teardown; close the TCP socket and clear framing state.
    func close() {
        close(error: CancellationError())
    }

    private func close(error: any Error) {
        let waiter = connecting
        connecting = nil
        deliver = nil
        closed = nil
        let previous = connection
        connection = nil
        pendingWriteBytes = 0
        framer = VPhoneH4Framer(direction: .fromController)
        previous?.stateUpdateHandler = nil
        previous?.cancel()
        waiter?.resume(throwing: error)
    }

    private func openConnection() {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = Self.connectTimeoutSeconds
        let parameters = NWParameters(tls: nil, tcp: tcp)
        let connection = NWConnection(host: NWEndpoint.Host(endpoint.host), port: port, using: parameters)
        self.connection = connection
        pendingWriteBytes = 0
        framer = VPhoneH4Framer(direction: .fromController)
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            let error: NWError
            switch state {
            case .ready:
                MainActor.assumeIsolated {
                    guard let self, let connection, self.connection === connection else { return }
                    let waiter = self.connecting
                    self.connecting = nil
                    waiter?.resume()
                }
                return
            // The HCI server owns reconnect backoff and starts a new connection on the next guest stream.
            case let .failed(failure), let .waiting(failure):
                error = failure
            default:
                return
            }
            MainActor.assumeIsolated {
                guard let connection else { return }
                self?.controllerClosed(connection, reason: "\(error)")
            }
        }
        connection.start(queue: .main)
        receive(on: connection)
    }

    private func receive(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self, weak connection] data, _, end, error in
            MainActor.assumeIsolated {
                guard let self, let connection, self.connection === connection else { return }
                do {
                    if let data, !data.isEmpty {
                        for packet in try self.framer.append(data) {
                            guard self.connection === connection else { return }
                            self.deliver?(packet)
                        }
                    }
                } catch {
                    self.controllerClosed(connection, reason: "invalid controller H4 frame: \(error)")
                    return
                }
                if end || error != nil {
                    self.controllerClosed(connection, reason: error.map { "\($0)" } ?? "end of stream")
                } else {
                    self.receive(on: connection)
                }
            }
        }
    }

    private func controllerClosed(_ connection: NWConnection, reason: String) {
        guard self.connection === connection else { return }
        print("[bluetooth-hci] TCP H4 \(endpoint.displayAddress) closed: \(reason)")
        // While connecting, start throws instead of calling `closed`.
        let callback = connecting == nil ? closed : nil
        close(error: ConnectError(description: reason))
        callback?()
    }
}
