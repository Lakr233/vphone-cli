import ArgumentParser
import Foundation
import VPhoneCoreKit

/// Where a machine's disk and state are, and the way to point a machine with a
/// remote disk at another export.
struct VPhoneVirtualMachineStorageCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "storage",
        abstract: "Show a VM's disk, or point a stopped VM with a remote disk at another export",
        discussion: """
        Without options, shows where the disk and the state files are.

        --disk needs the VM to be stopped and to have been made with vm create --remote-disk. \
        The export must hold the same volume the VM's MachineState belongs to. Its server is not \
        contacted before the next start.

        --disk without --disk-epoch clears the epoch. A changed epoch deletes the read cache; a changed disk under the same epoch keeps it.
        """,
    )

    @OptionGroup var lib: VPhoneLibraryOption
    @Argument(help: "VM name") var name: String?
    @Option(help: ArgumentHelp("The NBD export to use from the next start on", valueName: "nbd-url"))
    var disk: String?
    @OptionGroup var attachment: VPhoneRemoteDiskAttachmentOptions
    @Flag(name: .shortAndLong, help: "Emit JSON") var json = false

    func run() throws {
        let name = try VPhoneVirtualMachineSelection.resolveExisting(name, in: lib.library)
        let bundle = if disk != nil || attachment.isUsed {
            try VPhoneBundleOperations.updateRemoteDisk(
                of: name,
                in: lib.library,
                edit: VPhoneRemoteDiskEdit(
                    disk: disk,
                    reconnectTimeoutSeconds: attachment.nbdTimeout,
                    epoch: attachment.diskEpoch,
                    cacheMegabytes: attachment.diskCacheMb,
                ),
            )
        } else {
            try lib.library.bundle(named: name)
        }
        let report = Self.report(of: bundle)
        if json {
            try Self.printJSON(report)
            return
        }
        print("disk:  \(bundle.manifest.diskImage)\(bundle.manifest.hasRemoteDisk ? "" : " (\(bundle.diskSizeBytes) bytes)")")
        if let options = bundle.manifest.remoteDisk {
            print("nbd timeout: \(options.reconnectTimeoutSeconds) s")
            print("epoch: \(options.epoch ?? "none, the cache starts empty every time")")
            print("cache: at most \(options.effectiveCacheMegabytes) MB in \(VPhoneRemoteDisk.cacheFileName)")
        }
        print("state: \(report["state_directory"] ?? "")\(report["state_mounted"] as? Bool == true ? " (mounted)" : "")")
    }

    static func report(of bundle: VPhoneBundle) -> [String: Any] {
        let isRemote = bundle.manifest.hasRemoteDisk
        var report: [String: Any] = [
            "name": bundle.name,
            "disk": bundle.manifest.diskImage,
            "remote": isRemote,
            "state_directory": (isRemote ? VPhoneMachineState.directory(in: bundle.url) : bundle.url).path,
            "state_mounted": VPhoneMachineState.isMounted(in: bundle.url),
        ]
        if let options = bundle.manifest.remoteDisk {
            report["nbd_timeout_seconds"] = options.reconnectTimeoutSeconds
            report["disk_epoch"] = options.epoch ?? NSNull()
            report["disk_cache_mb"] = options.effectiveCacheMegabytes
            report["disk_cache_file"] = bundle.url.appendingPathComponent(VPhoneRemoteDisk.cacheFileName).path
        }
        return report
    }

    static func printJSON(_ report: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: data, as: UTF8.self))
    }
}
