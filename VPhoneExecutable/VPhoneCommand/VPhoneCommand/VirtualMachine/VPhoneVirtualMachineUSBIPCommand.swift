import ArgumentParser
import Foundation
import VPhoneCoreKit

// MARK: - usbip

/// The running guest's USB device, offered to a USB/IP client on this Mac
/// through the VM's control socket (`{"t":"usbip"}`).
struct VPhoneVirtualMachineUSBIPCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "usbip",
        abstract: "Offer a running guest's USB device to a USB/IP client on this Mac",
        discussion: """
        Without options, prints the state. --state on waits up to 30 seconds on 127.0.0.1 for one \
        USB/IP client that runs as you, and prints the port. The client plugs the guest into macOS, \
        so Finder, Xcode and devicectl can use it. While it is attached, the VM's own usbmuxd reports \
        the guest as detached. --state off takes the device back. Nothing is saved, and a guest that \
        restarts is not attached again.
        """,
    )

    @OptionGroup var lib: VPhoneLibraryOption
    @Argument(help: "VM name") var name: String?
    @Option(name: .long, help: "on | off") var state: String?
    @Flag(name: .shortAndLong, help: "Emit JSON") var json = false

    func run() throws {
        if let state, state != "on", state != "off" {
            throw ValidationError("--state must be on or off.")
        }
        let name = try VPhoneVirtualMachineSelection.resolveExisting(name, in: lib.library)
        let bundle = try lib.library.bundle(named: name)
        let socketPath = bundle.url.appendingPathComponent("vphone.sock").path

        var request: [String: Any] = ["t": "usbip"]
        request["state"] = state
        guard let reply = VPhoneControlSocket.send(request, socketPath: socketPath, timeout: 15) else {
            throw ValidationError("\(name) is not running, or its control socket does not answer. Start it with vm launch.")
        }
        guard reply["ok"] as? Bool == true, let status = reply["result"] as? [String: Any] else {
            throw ValidationError(reply["error"] as? String ?? "the VM refused the request")
        }

        if json {
            let data = try JSONSerialization.data(withJSONObject: status, options: [.prettyPrinted, .sortedKeys])
            print(String(decoding: data, as: UTF8.self))
            return
        }
        for line in Self.lines(name: name, status: status) { print(line) }
    }

    static func lines(name: String, status: [String: Any]) -> [String] {
        if status["attached"] as? Bool == true { return ["\(name): attached to a USB/IP client"] }
        if status["listening"] as? Bool == true, let port = status["port"] as? Int,
           let busID = status["bus_id"] as? String
        {
            return [
                "\(name): waiting for a USB/IP client on 127.0.0.1, port \(port), bus ID \(busID)",
                "attach:  usbip-macos -r 127.0.0.1 -p \(port) attach --busid \(busID)",
            ]
        }
        if status["available"] as? Bool == false {
            return ["\(name): not available, \(status["message"] as? String ?? "the guest is not ready")"]
        }
        return ["\(name): not attached"]
    }
}
