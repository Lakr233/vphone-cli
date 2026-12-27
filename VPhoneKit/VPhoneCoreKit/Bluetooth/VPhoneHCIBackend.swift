import Foundation

/// A controller reached asynchronously. The server calls start once per guest stream.
@MainActor public protocol VPhoneHCIBackend: AnyObject {
    /// Return once the controller can take packets; the guest stream is upgraded only after that.
    /// stop() or close() during start makes it throw.
    /// Deliver controller packets to `deliver` until stop(); call `closed` once if the controller goes away.
    func start(deliver: @escaping @MainActor (VPhoneH4Packet) -> Void, closed: @escaping @MainActor () -> Void) async throws
    /// Send a command (0x01), ACL (0x02), or SCO (0x03) packet if the backend supports it.
    func send(_ packet: VPhoneH4Packet)
    /// The guest stream ended; keep the controller open.
    func stop()
    /// VM teardown; release the controller.
    func close()
}
