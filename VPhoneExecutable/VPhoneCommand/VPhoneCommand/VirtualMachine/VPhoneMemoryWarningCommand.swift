import ArgumentParser
import Foundation
import VPhoneCoreKit

struct VPhoneMemoryWarningCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "memory-warning",
        abstract: "Simulate a UIKit memory warning in the active app",
    )

    @OptionGroup var lib: VPhoneLibraryOption
    @Argument(help: "VM name") var name: String?
    @Flag(name: .shortAndLong, help: "Emit JSON") var json = false

    func run() throws {
        let name = try VPhoneVirtualMachineSelection.resolveExisting(name, in: lib.library)
        let bundle = try lib.library.bundle(named: name)
        let path = bundle.url.appendingPathComponent("vphone.sock").path
        let request: [String: Any] = ["t": "rpc", "method": "memory.warning", "params": [String: Any]()]
        guard let reply = VPhoneControlSocket.send(request, socketPath: path, timeout: 10) else {
            throw ValidationError("\(name) is not running or its control socket did not answer.")
        }
        guard reply["ok"] as? Bool == true, let result = reply["result"] as? [String: Any],
              let bundleID = result["bundle_id"] as? String, let pid = result["pid"] as? Int
        else { throw ValidationError(reply["error"] as? String ?? "Invalid memory warning reply.") }
        if json {
            print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
        } else {
            print("Simulated a memory warning in \(bundleID) (pid \(pid)).")
        }
    }
}
