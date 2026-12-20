import AppKit
import Foundation
import VPhoneCoreKit

/// Read BD_ADDR arrives after iBoot has published the device tree. Stage a
/// changed address for the next boot, without disturbing an active pairing.
@MainActor
final class VPhoneBluetoothIdentity {
    private let machine: URL
    private let control: VPhoneGuestControl
    private let headless: Bool
    private var task: Task<Void, Never>?

    init?(machine: URL, control: VPhoneGuestControl, headless: Bool) {
        let receipt = machine.appendingPathComponent("PatchReceipt.plist")
        guard (try? VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: receipt)) == true,
              let data = try? Data(contentsOf: receipt),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let parts = plist["Parts"] as? [String: Any],
              let guest = parts["Guest"] as? [String: Any],
              let patches = guest["Patches"] as? [String],
              patches.contains(VPhoneBluetoothConfigurationWarning.patchID)
        else { return nil }
        self.machine = machine
        self.control = control
        self.headless = headless
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func synchronize(_ address: Data?) {
        cancel()
        task = Task {
            do {
                try await synchronizeTree(address)
            } catch {
                if !Task.isCancelled { print("[bluetooth-hci] address sync failed: \(error)") }
            }
        }
    }

    private func synchronizeTree(_ address: Data?) async throws {
        let volumes = try await control.listFiles(path: "/private/preboot")
        let folders = volumes.compactMap { entry -> String? in
            guard entry["is_directory"] as? Bool == true, entry["is_symlink"] as? Bool == false,
                  let name = entry["name"] as? String, [40, 96].contains(name.utf8.count),
                  name.allSatisfy(\.isHexDigit) else { return nil }
            return name
        }
        guard folders.count == 1 else { throw Failure.ambiguousPreboot }
        let folder = "/private/preboot/\(folders[0])/usr/standalone/firmware"
        let files = try await control.listFiles(path: folder)
        guard let tree = files.first(where: { $0["name"] as? String == "devicetree.img4" }),
              tree["type"] as? String == "file", tree["is_symlink"] as? Bool == false,
              let size = tree["size"] as? Int, (1 ... 4_194_304).contains(size)
        else { throw Failure.invalidTree }
        let path = folder + "/devicetree.img4"
        let original = try await control.downloadFile(path: path)
        guard original.count == size else { throw Failure.changedTree }
        let updated = try await Self.rewrite(original, machine: machine, address: address)
        try Task.checkCancellation()
        guard updated != original else {
            if address != nil { print("[bluetooth-hci] Preboot Bluetooth address matches controller") }
            return
        }
        guard try await control.downloadFile(path: path) == original else { throw Failure.changedTree }
        try Task.checkCancellation()
        // vphoned stages PUT beside the destination, then atomically renames it.
        try await control.uploadFile(path: path, data: updated)
        guard try await control.downloadFile(path: path) == updated else { throw Failure.changedTree }
        print("[bluetooth-hci] Bluetooth address updated. Restart the guest to apply it.")
        guard !headless, !Task.isCancelled else { return }
        VPhoneAlert.present(
            title: "Restart to Update the Bluetooth Address",
            message: "Restart the guest before pairing accessories. Open apps in the guest will quit.",
            style: .informational, buttons: ["Restart Guest", "Later"],
        ) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            Task { try? await self.control.restartGuest() }
        }
    }

    private enum Failure: Error { case ambiguousPreboot, invalidTree, changedTree, patchFailed }

    /// Use the sibling CLI's existing Image4 reader and patch selection.
    /// Neither guest paths nor guest-supplied command lines cross into Process.
    private nonisolated static func rewrite(_ data: Data, machine: URL, address: Data?) async throws -> Data {
        guard let executable = Bundle.main.executableURL else { throw Failure.patchFailed }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("devicetree.img4")
        try data.write(to: file)
        let process = Process()
        process.executableURL = executable.deletingLastPathComponent().appendingPathComponent("vphone-cli")
        var args = ["cfw", "sync-bluetooth-address", machine.path, file.path]
        if let address { args += ["--controller", address.base64EncodedString()] }
        process.arguments = args
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure.patchFailed }
        return try Data(contentsOf: file)
    }
}
