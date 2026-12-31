import Darwin
import Foundation

/// Only a detached, externally checkpointed OTA can replace Disk.img with
/// this non-bootable staging marker while the coordinator transfers the base
/// disk in parallel with `fw ota prepare`. It contains no paths or endpoints.
public struct VPhoneOTARangeDisk: Equatable, Sendable {
    public let size: Int
    public let operation: String
    public let snapshot: String

    public static func validOperation(_ id: String?) -> Bool {
        guard let id, !id.isEmpty, id.utf8.count <= 64 else { return false }
        return id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

    public init?(_ text: String) {
        let lines = text.components(separatedBy: "\n")
        guard lines.count == 5, lines[0] == "VPHONE-OTA-RANGE-1",
              lines[1].utf8.allSatisfy({ (48...57).contains($0) }),
              let n = Int(lines[1]), n > 0, n <= 1 << 40, n % 512 == 0,
              Self.validOperation(lines[2]),
              lines[3].hasPrefix("ota-"), lines[4].isEmpty,
              (try? VPhoneMachineSnapshots.requireValidName(lines[3])) != nil else { return nil }
        size = n
        operation = lines[2]
        snapshot = lines[3]
    }

    private static func validateDetachedWrapper(
        in directory: VPhoneConfinedDirectory,
        owner: uid_t,
        phase: VPhoneOTAUpdate.Phase
    ) throws -> VPhoneOTAUpdate.Record {
        let bad = VPhoneOTAUpdate.Failure("Invalid or stale OTA staging descriptor or external checkpoint.")
        let machine = try directory.path
        let url = URL(fileURLWithPath: machine)
        let journal = url.deletingLastPathComponent().appendingPathComponent(".ota-updates")
            .appendingPathComponent(url.lastPathComponent)
        let pinned = try VPhoneConfinedDirectory.pin(absolutePath: journal.path, requireOwner: owner)
        func read<T: Decodable>(_ type: T.Type, _ name: String, in folder: VPhoneConfinedDirectory, limit: Int) throws -> T {
            let file = try folder.openRegularFile(name, requireOwner: owner, requireSingleLink: true)
            guard file.size > 0, file.size <= limit else { throw bad }
            var data = Data(count: Int(file.size))
            let n = data.withUnsafeMutableBytes { pread(file.descriptor, $0.baseAddress!, $0.count, 0) }
            guard n == data.count else { throw bad }
            return try PropertyListDecoder().decode(type, from: data)
        }
        let record = try read(VPhoneOTAUpdate.Record.self, "Update.plist", in: pinned, limit: 16 << 20)
        guard record.phase == phase, record.machinePath == url.resolvingSymlinksInPath().path, record.externalSnapshot == true,
              record.networkIsolated == true, record.snapshot.hasPrefix("ota-"),
              record.hostFiles.contains("config.plist"), record.artifacts.isEmpty,
              Self.validOperation(record.operationID) else { throw bad }
        // The disposable local wrapper must remain offline and identify the
        // saved remote machine recorded in the checkpoint journal.
        let current = try read(VPhoneVirtualMachineManifest.self, "config.plist", in: directory, limit: 1 << 20)
        let original = try read(VPhoneVirtualMachineManifest.self, "config.plist", in: pinned.directory("host"), limit: 1 << 20)
        guard current.diskImage == "Disk.img", current.networkConfig.mode == .off, original.hasRemoteDisk,
              current.machineIdentifier == original.machineIdentifier else { throw bad }
        return record
    }

    public static func staged(in directory: VPhoneConfinedDirectory, disk: VPhoneConfinedFile,
                              phase: VPhoneOTAUpdate.Phase) throws -> Self? {
        guard disk.size > 0, disk.size < 512 else { return nil }
        let bad = VPhoneOTAUpdate.Failure("Invalid or stale OTA staging descriptor or external checkpoint.")
        var bytes = [UInt8](repeating: 0, count: Int(disk.size))
        guard try directory.refersTo("Disk.img", file: disk),
              pread(disk.descriptor, &bytes, bytes.count, 0) == bytes.count,
              let text = String(bytes: bytes, encoding: .utf8), let descriptor = Self(text) else { throw bad }
        let record = try validateDetachedWrapper(in: directory, owner: disk.owner, phase: phase)
        guard record.snapshot == descriptor.snapshot, record.operationID == descriptor.operation else { throw bad }
        return descriptor
    }

    /// Preparation under an external checkpoint runs in a disposable offline
    /// local wrapper carrying either the 4-line staging marker (while the base
    /// disk transfers concurrently) or a complete local `Disk.img` paired with
    /// a stopped local snapshot.
    public static func requireDetachedPreparation(of bundle: VPhoneBundle, phase: VPhoneOTAUpdate.Phase) throws {
        let dir = try VPhoneConfinedDirectory(root: bundle.url.path)
        let disk = try dir.openRegularFile("Disk.img", requireOwner: getuid(), requireSingleLink: true)
        if try staged(in: dir, disk: disk, phase: phase) != nil {
            return
        }
        _ = try validateDetachedWrapper(in: dir, owner: disk.owner, phase: phase)
        guard try !VPhoneMachineSnapshots.list(of: bundle).isEmpty else {
            throw VPhoneOTAUpdate.Failure("An external checkpoint needs a detached OTA staging marker or a local disk snapshot.")
        }
    }
}
