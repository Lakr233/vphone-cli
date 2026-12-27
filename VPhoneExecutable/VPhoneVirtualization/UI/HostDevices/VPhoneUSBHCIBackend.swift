import Foundation
import VPhoneCoreKit

/// The USB endpoint a controller transfer arrived on.
enum VPhoneUSBHCIEndpoint: Sendable {
    /// Interrupt IN: HCI events.
    case interrupt
    /// Bulk IN: ACL data.
    case bulk
}

/// An opened USB HCI controller: one control pipe for commands, interrupt IN for events, bulk IN
/// and OUT for ACL data.
@MainActor protocol VPhoneUSBHCITransport: AnyObject {
    func start(received: @escaping @MainActor (VPhoneUSBHCIEndpoint, Data) -> Void, failed: @escaping @MainActor (String) -> Void) throws
    /// The control request's data stage.
    func sendCommand(_ command: Data)
    /// One bulk OUT transfer.
    func sendACL(_ acl: Data)
    func close()
}

/// Carries H4 packets between the HCI server and a USB Bluetooth dongle. A dongle that goes away
/// is opened again, by `reopen`, on the next guest stream.
@MainActor final class VPhoneUSBHCIBackend: VPhoneHCIBackend {
    // MARK: - State

    private var transport: (any VPhoneUSBHCITransport)?
    /// The transport whose reads are running. The reads re-arm themselves
    /// until the transport closes, so each open transport is started once.
    private weak var started: AnyObject?
    private let reopen: @MainActor () throws -> any VPhoneUSBHCITransport
    private var events = VPhoneUSBHCIReassembler(kind: .event)
    private var acl = VPhoneUSBHCIReassembler(kind: .acl)
    private var loggedSCODrop = false
    private var deliver: (@MainActor (VPhoneH4Packet) -> Void)?
    private var closed: (@MainActor () -> Void)?

    init(transport: any VPhoneUSBHCITransport, reopen: @escaping @MainActor () throws -> any VPhoneUSBHCITransport) {
        self.transport = transport
        self.reopen = reopen
    }

    // MARK: - VPhoneHCIBackend

    func start(deliver: @escaping @MainActor (VPhoneH4Packet) -> Void, closed: @escaping @MainActor () -> Void) throws {
        let current: any VPhoneUSBHCITransport
        if let transport {
            current = transport
        } else {
            current = try reopen()
            transport = current
            print("[bluetooth-hci] dongle reopened")
        }
        events.reset()
        acl.reset()
        loggedSCODrop = false
        self.deliver = deliver
        self.closed = closed
        // A repeat stream on a running transport only swaps `deliver` and
        // `closed`; its reads stay as they are.
        guard started !== current else { return }
        do {
            try current.start(
                received: { [weak self, weak current] endpoint, data in
                    guard let self, let current, self.transport === current else { return }
                    self.received(endpoint, data)
                },
                failed: { [weak self, weak current] reason in
                    guard let self, let current, self.transport === current else { return }
                    self.failed(reason)
                },
            )
            started = current
        } catch {
            current.close()
            transport = nil
            throw error
        }
    }

    func send(_ packet: VPhoneH4Packet) {
        guard let transport else { return }
        switch packet.kind {
        case .command: transport.sendCommand(Data(packet.bytes.dropFirst()))
        case .acl: transport.sendACL(Data(packet.bytes.dropFirst()))
        case .sco:
            guard !loggedSCODrop else { return }
            loggedSCODrop = true
            print("[bluetooth-hci] USB does not carry SCO; dropping audio packets")
        case .event, nil: break
        }
    }

    func stop() {
        deliver = nil
        closed = nil
    }

    func close() {
        stop()
        transport?.close()
        transport = nil
    }

    // MARK: - Transport callbacks

    private func received(_ endpoint: VPhoneUSBHCIEndpoint, _ data: Data) {
        let packets = switch endpoint {
        case .interrupt: events.append(data)
        case .bulk: acl.append(data)
        }
        for packet in packets {
            deliver?(packet)
        }
    }

    private func failed(_ reason: String) {
        print("[bluetooth-hci] dongle removed: \(reason); Bluetooth stopped")
        transport?.close()
        transport = nil
        let closed = closed
        stop()
        closed?()
    }
}
