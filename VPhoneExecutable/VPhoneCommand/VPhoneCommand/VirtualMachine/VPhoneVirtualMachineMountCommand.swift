import ArgumentParser
import Darwin
import Dispatch
import Foundation
import VPhoneCoreKit

struct VPhoneVirtualMachineMountCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mount",
        abstract: "Mount a stopped VM's unencrypted guest volumes on this Mac",
        discussion: """
        Attaches Disk.img and mounts the guest's unencrypted APFS volumes (System, Preboot, xART) \
        without starting the VM or needing root. Encrypted Data volumes remain locked offline.

        Keeps the volumes mounted until Control-C, SIGTERM, or Return (in an interactive terminal), \
        then unmounts, ejects Disk.img, restores POSIX ownership in the APFS B-tree, and clears \
        staged hv-fw artifacts if Preboot was mounted read-write.
        """,
    )

    @OptionGroup var lib: VPhoneLibraryOption
    @Argument(help: "VM name") var name: String?

    @Flag(name: .customLong("read-only"), help: "Mount guest volumes read-only")
    var readOnly = false

    @Option(
        name: .customLong("mount-point"),
        help: "Directory to mount guest volumes into",
        transform: URL.init(fileURLWithPath:),
    )
    var mountPoint: URL?

    @Flag(name: .customLong("open"), help: "Reveal the mounted volumes in Finder")
    var openInFinder = false

    @Flag(name: .shortAndLong, help: "Emit JSON")
    var json = false

    func run() throws {
        let resolvedName = try VPhoneVirtualMachineSelection.resolveExisting(name, in: lib.library)
        let bundle = try lib.library.bundle(named: resolvedName)
        let session = try VPhoneGuestDiskMount.mount(
            bundle: bundle,
            readOnly: readOnly,
            mountPoint: mountPoint,
            useWorkFolderGuard: true,
        )
        defer { try? session.unmount() }

        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(session.report)
            print(String(decoding: data, as: UTF8.self))
        } else {
            print("Mounted \(bundle.name)\(readOnly ? " (read-only)" : "") at \(session.mountRoot.path)")
            for volume in session.volumes {
                print("  \(volume.role): \(volume.mountPoint.path)")
            }
            let interactive = isatty(STDIN_FILENO) == 1
            print("Press Control-C\(interactive ? " or Return" : "") to unmount.")
        }
        fflush(stdout)

        if openInFinder {
            _ = try? VPhoneProcessRunner.runCapturing(
                URL(fileURLWithPath: "/usr/bin/open"),
                [session.mountRoot.path],
                timeout: 10,
            )
        }

        waitForStop(watchStdin: !json && isatty(STDIN_FILENO) == 1)

        try session.unmount()
        if !json {
            print("Unmounted \(bundle.name).")
            fflush(stdout)
        }
    }

    private func waitForStop(watchStdin: Bool) {
        let queue = DispatchQueue(label: "com.vphone.vm.mount.signals")
        let done = DispatchSemaphore(value: 0)
        var sources: [any DispatchSourceProtocol] = []

        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler { done.signal() }
            source.resume()
            sources.append(source)
        }

        if watchStdin {
            let reader = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: queue)
            reader.setEventHandler {
                var byte: UInt8 = 0
                let count = Darwin.read(STDIN_FILENO, &byte, 1)
                if count <= 0 || byte == 0x0A || byte == 0x0D {
                    done.signal()
                }
            }
            reader.resume()
            sources.append(reader)
        }

        done.wait()
        for source in sources {
            source.cancel()
        }
    }
}
