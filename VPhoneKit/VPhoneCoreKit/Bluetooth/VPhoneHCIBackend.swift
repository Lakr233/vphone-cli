import Foundation

/// A controller reached asynchronously. The server calls start once per guest stream.
@MainActor public protocol VPhoneHCIBackend: AnyObject {
    /// Deliver controller packets to `deliver` until stop(); call `closed` once if the controller goes away.
    func start(deliver: @escaping @MainActor (VPhoneH4Packet) -> Void, closed: @escaping @MainActor () -> Void) throws
    /// Send a 0x01 or 0x02 packet to the controller.
    func send(_ packet: VPhoneH4Packet)
    /// The guest stream ended; keep the controller open.
    func stop()
    /// VM teardown; release the controller.
    func close()
}
