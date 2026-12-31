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
        Attaches Disk.img and mounts the guest's unencrypted APFS volumes (System, Preboot) \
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

        let stopWaiter = VPhoneVirtualMachineMountStopWaiter()
        defer { stopWaiter.cancel() }

        let session = try VPhoneGuestDiskMount.mount(
            bundle: bundle,
            readOnly: readOnly,
            mountPoint: mountPoint,
            useWorkFolderGuard: true,
        )
        defer { try? session.unmount(force: true) }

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

        if openInFinder, !stopWaiter.isSignaled {
            _ = try? VPhoneProcessRunner.runCapturing(
                URL(fileURLWithPath: "/usr/bin/open"),
                [session.mountRoot.path],
                timeout: 10,
            )
        }

        if !json, isatty(STDIN_FILENO) == 1, !stopWaiter.isSignaled {
            stopWaiter.watchStandardInput()
        }

        stopWaiter.wait()

        do {
            try session.unmount(force: false)
        } catch {
            try session.unmount(force: true)
        }
        if !json {
            print("Unmounted \(bundle.name).")
            fflush(stdout)
        }
    }
}

/// Captures termination signals from before `VPhoneGuestDiskMount.mount` returns
/// so an early SIGINT/SIGTERM/SIGHUP cannot bypass `session.unmount()`.
final class VPhoneVirtualMachineMountStopWaiter: @unchecked Sendable {
    private static let handledSignals: [Int32] = [SIGINT, SIGTERM, SIGHUP]

    private let queue = DispatchQueue(label: "com.vphone.vm.mount.signals")
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var signaled = false
    private var canceled = false
    private var sources: [any DispatchSourceProtocol] = []

    init() {
        for sig in Self.handledSignals {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            source.setEventHandler { [weak self] in
                self?.markSignaled()
            }
            source.resume()
            sources.append(source)
        }
    }

    var isSignaled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return signaled
    }

    func watchStandardInput() {
        lock.lock()
        if signaled || canceled {
            lock.unlock()
            return
        }
        let reader = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: queue)
        reader.setEventHandler { [weak self] in
            var byte: UInt8 = 0
            let count = Darwin.read(STDIN_FILENO, &byte, 1)
            if count <= 0 || byte == 0x0A || byte == 0x0D {
                self?.markSignaled()
            }
        }
        sources.append(reader)
        lock.unlock()
        reader.resume()
    }

    func wait() {
        done.wait()
    }

    func cancel() {
        lock.lock()
        if canceled {
            lock.unlock()
            return
        }
        canceled = true
        let activeSources = sources
        sources.removeAll()
        lock.unlock()

        for source in activeSources {
            source.cancel()
        }
        for sig in Self.handledSignals {
            signal(sig, SIG_DFL)
        }
    }

    private func markSignaled() {
        lock.lock()
        let first = !signaled
        signaled = true
        lock.unlock()
        if first {
            done.signal()
        }
    }
}
