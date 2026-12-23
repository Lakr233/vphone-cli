import Foundation

/// Stands in for a machine whose guest has started: answers every request on
/// its `vphone.sock`.
final class GuestStandIn: Sendable {
    init(_ machine: VPhoneLaunchpadMachinePath) throws {
        let path = machine.url.appendingPathComponent("vphone.sock").path
        var address = sockaddr_un()
        let server = socket(AF_UNIX, SOCK_STREAM, 0)
        guard server >= 0, VPhoneLaunchpadControl.address(path, into: &address) else {
            throw VPhoneLaunchpadError("no socket at \(path)")
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(server, 8) == 0 else {
            throw VPhoneLaunchpadError("no server at \(path)")
        }
        Thread.detachNewThread {
            while case let client = accept(server, nil, nil), client >= 0 {
                var request = [UInt8](repeating: 0, count: 4096)
                _ = read(client, &request, request.count)
                let reply = Array("{\"ok\":true}\n".utf8)
                _ = write(client, reply, reply.count)
                close(client)
            }
        }
    }
}
