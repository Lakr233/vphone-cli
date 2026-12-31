import Darwin
import Foundation
import VPhoneCoreKit

/// Asks a running Launchpad to start the root vmnet relay for this machine.
/// `vphone-hv` stays unprivileged: Launchpad's helper is the only root surface.
enum VPhoneLaunchpadBridgedRelay {
    static func start(machineDirectory: URL, interface: String) throws {
        let machine = machineDirectory.lastPathComponent
        let libraryRoot = machineDirectory.deletingLastPathComponent().path
        let request: [String: Any] = [
            "command": "vm.bridged-relay",
            "arguments": [machine],
            "options": [
                "root": libraryRoot,
                "interface": interface,
            ],
        ]
        let socketPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/vphone-launchpad/control.sock")
            .path
        guard FileManager.default.fileExists(atPath: socketPath) else {
            throw VPhoneBridgedNetworkError.relayStartFailed(
                "Launchpad is not running. Start the machine from Launchpad, or run vphone-vmnet-relay as root.",
            )
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw VPhoneBridgedNetworkError.relayStartFailed("unable to open Launchpad's control socket")
        }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw VPhoneBridgedNetworkError.relayStartFailed("Launchpad control socket path is too long")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in pathBytes.enumerated() {
                buffer[index] = UInt8(bitPattern: byte)
            }
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            throw VPhoneBridgedNetworkError.relayStartFailed("Launchpad is not running")
        }
        var payload = try JSONSerialization.data(withJSONObject: request)
        payload.append(0x0A)
        try payload.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                guard written > 0 else {
                    throw VPhoneBridgedNetworkError.relayStartFailed("Launchpad closed the control socket")
                }
                offset += written
            }
        }
        var response = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = recv(fd, &chunk, chunk.count, 0)
            if count <= 0 { break }
            response.append(contentsOf: chunk.prefix(count))
            if response.contains(0x0A),
               let text = String(data: response, encoding: .utf8),
               text.split(separator: "\n").contains(where: { $0.contains("\"done\":true") || $0.contains("\"done\": true") })
            {
                break
            }
        }
        guard let text = String(data: response, encoding: .utf8) else {
            throw VPhoneBridgedNetworkError.relayStartFailed("Launchpad returned an unreadable reply")
        }
        for line in text.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let event = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  event["done"] as? Bool == true
            else { continue }
            if event["ok"] as? Bool == true { return }
            let message = event["error"] as? String ?? "Launchpad refused to start the bridged relay"
            throw VPhoneBridgedNetworkError.relayStartFailed(message)
        }
        throw VPhoneBridgedNetworkError.relayStartFailed("Launchpad did not finish starting the bridged relay")
    }
}
