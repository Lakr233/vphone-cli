import Foundation
import IcliKit
import IcliSystem

// MARK: - APFS Snapshots

/// `apfs.snapshots` lists a volume's snapshots; `apfs.snapshot.delete`
/// removes the `orig-fs.disabled.rn-*` snapshot CFW install leaves on the
/// system volume, and nothing else (`GuestSnapshotPolicy`). Until it is gone,
/// files trimmed from the system volume free no space: the snapshot still
/// references their blocks. The guest TRIMs the freed blocks within seconds,
/// so the host's disk image shrinks without a reboot. The host cannot do this
/// itself: its SIP refuses to delete snapshots of a System-role volume.
/// `Research/Guest/template_snapshot_deletion.md` has the measurements.
extension GuestAPI {
    static func executeStorage(_ m: StorageMethod, _ params: [String: Any]) throws -> [String: Any] {
        switch m {
        case .apfsSnapshots:
            let mount = try snapshotMount(params)
            return try snapshotOperation { try IcliKit.apfsSnapshots(mount: mount) }
        case .apfsSnapshotDelete:
            let (mount, selection) = try snapshotDeletion(params)
            return try snapshotOperation {
                switch selection {
                case let .name(name): try deleteAPFSSnapshots(mount: mount, name: name)
                case let .prefix(prefix): try deleteAPFSSnapshots(mount: mount, prefix: prefix)
                }
            }
        }
    }

    fileprivate static func snapshotMount(_ params: [String: Any]) throws -> String {
        let mount = optionalString(params, "mount") ?? GuestSnapshotPolicy.defaultMount
        do {
            try GuestSnapshotPolicy.validateMount(mount)
        } catch {
            throw GuestAPIError.invalidRequest(String(describing: error), hint: "mount must be an absolute path")
        }
        return mount
    }

    static func snapshotDeletion(_ params: [String: Any]) throws
        -> (mount: String, selection: GuestSnapshotPolicy.Selection) {
        let mount = try snapshotMount(params)
        do {
            let selection = try GuestSnapshotPolicy.Selection.make(
                name: optionalString(params, "name"),
                prefix: optionalString(params, "prefix"),
            )
            return (mount, selection)
        } catch {
            throw GuestAPIError.invalidRequest(
                String(describing: error),
                hint: "Pass either name or prefix, and start it with \(GuestSnapshotPolicy.deletablePrefix)",
            )
        }
    }

    /// Runs an IcliKit snapshot call and answers a refusal of the kernel in
    /// vphoned's own words: an invalid request is an ordinary invalid request;
    /// any other carries `reason`, `retryable` and `errno` beside the listings.
    private static func snapshotOperation(_ body: () throws -> [String: Any]) throws -> [String: Any] {
        do {
            return try body()
        } catch let IcliError.commandFailed(refusal) {
            guard let mount = refusal["mount"] as? String, let status = refusal["errno"] as? Int else { throw IcliError.commandFailed(refusal) }
            let operation = (refusal["snapshot"] as? String).map { "fs_snapshot_delete(\($0))" } ?? "fs_snapshot_list(\(mount))"
            let failure = GuestSnapshotPolicy.Failure(errno: Int32(status))
            let message = GuestSnapshotPolicy.message(failure, errno: Int32(status), operation: operation)
            if failure == .invalidRequest { throw GuestAPIError.invalidRequest(message) }
            throw IcliError.commandFailed(
                refusal.filter { ["mount", "snapshot", "before", "deleted", "after"].contains($0.key) }.merging([
                    "error": "snapshot_operation_failed",
                    "message": message,
                    "reason": failure.rawValue,
                    "retryable": failure.retryable,
                    "errno": status,
                ]) { $1 },
            )
        }
    }
}
