import ArgumentParser
import Foundation
import VPhoneCoreKit

struct VPhoneVirtualMachineLaunchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "launch",
        abstract: "Boot a VM bundle (runs host preflight first)",
    )

    @OptionGroup var lib: VPhoneLibraryOption
    @Argument(help: "VM name") var name: String?
    @Flag(name: .shortAndLong, help: "Boot into DFU mode (headless)") var dfu = false
    @Flag(name: .customLong("ramdisk"), help: "Boot into an SSH ramdisk (mounts guest filesystems on demand without starting normal iOS)")
    var ramdisk = false
    @Option(
        name: .customLong("ipsw"),
        help: "With --ramdisk: cloudOS IPSW containing RestoreRamDisk when not already in ~/.vphone/ipsws",
        transform: URL.init(fileURLWithPath:),
    )
    var ipsw: URL?
    @Option(
        name: .customLong("ssh-port"),
        help: "With --ramdisk: host loopback TCP port forwarded to guest SSH port 22 (default: automatic)",
    )
    var sshPort: Int?
    @Flag(name: .customLong("headless"), help: "Boot without a VM window or menu bar") var headless = false
    @Option(help: "Expose the guest HTTP/WebSocket API on host:port (for example 127.0.0.1:8765)")
    var apiListen: String?
    @Option(help: "Use a 921600-baud H4 controller on /dev/cu.* for this boot (requires --hardware-bluetooth in vm config)")
    var bluetoothSerial: String?
    @Option(
        name: .customLong("bluetooth-tcp"),
        help: "Connect to an H4-over-TCP controller on host:port for this boot (plaintext; use loopback or a trusted tunnel; requires --hardware-bluetooth in vm config)",
    )
    var bluetoothTCP: String?
    @Option(help: "Kernel GDB debug stub port on host (omit for system-assigned; valid: 6000...65535)")
    var kernelDebugPort: Int?
    @Option(
        name: .customLong("enable-feature"),
        help: "Enable an opt-in VM feature for this boot only (comma-separated or repeated; available: phyrw). Unavailable with --dfu.",
    )
    var enableFeature: [String] = []
    @Option(name: .shortAndLong, help: "Resource base override (default: inferred from the running binary path)")
    var projectRoot: String?
    @Flag(name: .customShort("v"), help: "Increase verbosity: -v tool detail, -vv guest serial, -vvv internal trace")
    var verboseCount: Int
    @Flag(help: "Start the VM in its own session, log to Launchpad's console log and return once vphoned answers")
    var detach = false
    @Option(parsing: .unconditional, help: "With --detach: seconds to wait for vphoned (default 300)")
    var timeout: Int?
    @Flag(name: .customLong("inherited-launch-lock"), help: .hidden)
    var inheritedLaunchLock = false

    func validate() throws {
        if dfu, ramdisk {
            throw ValidationError("`--dfu` and `--ramdisk` cannot be used together.")
        }
        if ipsw != nil, !ramdisk {
            throw ValidationError("`--ipsw` is only valid with `--ramdisk`.")
        }
        if let sshPort {
            guard ramdisk else {
                throw ValidationError("`--ssh-port` is only valid with `--ramdisk`.")
            }
            guard (0 ... 65535).contains(sshPort) else {
                throw ValidationError("`--ssh-port` must be between 0 and 65535.")
            }
        }
        if dfu || ramdisk, bluetoothSerial != nil {
            throw ValidationError("--bluetooth-serial is unavailable with \(dfu ? "--dfu" : "--ramdisk").")
        }
        if dfu || ramdisk, bluetoothTCP != nil {
            throw ValidationError("--bluetooth-tcp is unavailable with \(dfu ? "--dfu" : "--ramdisk").")
        }
        if bluetoothSerial != nil, bluetoothTCP != nil {
            throw ValidationError("--bluetooth-serial and --bluetooth-tcp cannot be used together.")
        }
        if let bluetoothTCP, VPhoneBluetoothTCPEndpoint.parse(bluetoothTCP) == nil {
            throw ValidationError("`--bluetooth-tcp` requires host:port with a nonzero port, for example 127.0.0.1:6402.")
        }
        if dfu || ramdisk, apiListen != nil {
            throw ValidationError("`--api-listen` is unavailable with `\(dfu ? "--dfu" : "--ramdisk")`.")
        }
        let parsedFeatures: [VPhoneMachineFeature]
        do {
            parsedFeatures = try VPhoneMachineFeature.parse(enableFeature)
        } catch {
            throw ValidationError("\(error)")
        }
        if dfu, !parsedFeatures.isEmpty {
            throw ValidationError("`--enable-feature` is unavailable with `--dfu`.")
        }
        if timeout != nil, !detach {
            throw ValidationError("`--timeout` needs `--detach`.")
        }
        if detach, dfu {
            throw ValidationError("`--detach` is unavailable with `--dfu` (DFU has no vphoned).")
        }
        if let timeout, timeout < 1 {
            throw ValidationError("`--timeout` must be a whole number of seconds, 1 or more.")
        }
    }

    /// `--timeout` in seconds; `validate()` has already rejected anything else.
    private var timeoutSeconds: Int { timeout ?? 300 }

    func run() throws {
        let v = VPhoneVerbosity(count: verboseCount)
        if name == nil {
            let scan = try lib.library.scan()
            if scan.bundles.isEmpty, let incompatible = scan.skipped.first {
                throw ValidationError("VM '\(incompatible.name)' cannot launch: \(incompatible.reason)")
            }
        }
        let name = try VPhoneVirtualMachineSelection.resolveExisting(name, in: lib.library)
        let bundle = try lib.library.bundle(named: name)
        if bundle.manifest.hasRemoteDisk {
            try VPhoneBootCommand(config: bundle.configURL, dfu: dfu, ramdisk: ramdisk).requireDiskSupport(of: bundle)
            // Before anything is written or a detached child is started.
            try VPhoneHypervisorBootPlanner.stageFirmwareIfNeeded(for: bundle)
        }
        let launchLock: VPhoneMachineLaunchLock?
        do {
            launchLock = try VPhoneMachineLaunchLock(directory: bundle.url, inherited: inheritedLaunchLock)
        } catch let error as POSIXError where error.code.rawValue == EWOULDBLOCK {
            throw fail("VM '\(name)' is running or starting. Stop the VM, then try again.")
        } catch let error as POSIXError where VPhoneMachineLaunchLock.isUnsupportedFilesystemError(error) {
            fputs(
                "warning: directory launch lock unavailable on this filesystem (\(error.localizedDescription)); falling back to activity checks\n",
                stderr,
            )
            launchLock = nil
        }
        defer { launchLock?.release() }
        let resources = projectRoot.map { VPhoneResources(base: URL(fileURLWithPath: $0)) } ?? .resolve()
        if ramdisk {
            // Prepare & stage <vmDir>/.ramdisk-fw/ synchronously before detaching
            // so a missing IPSW fails immediately with a clean message.
            try VPhoneMachineTemplates.requireBootable(bundleURL: bundle.url)
            do {
                _ = try VPhoneSSHRamdiskBuilder.prepare(for: bundle, resources: resources, explicitIPSW: ipsw)
            } catch {
                throw fail("\(error)")
            }
        }
        if detach { return try runDetached(bundle, lock: launchLock) }
        try VPhoneMachineTemplates.requireBootable(bundleURL: bundle.url)
        if !dfu && !ramdisk { VPhonePatchPresetStore.warnOnBluetoothMismatch(bundle) }
        defer {
            do { try VPhoneHostFilePermissions.makeAccessible(at: bundle.url) }
            catch { fputs("warning: could not set VM file permissions: \(error)\n", stderr) }
        }
        let layout = VPhoneLaunchLayout(resources: resources)

        // The guest runs in `vphone-hv`, not in this process: preflight checks
        // this Mac and that companion.
        let launcher: VPhoneGuestLaunchPlanner
        do {
            launcher = try VPhoneHostPreflight.check()
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            throw ExitCode(1)
        }
        if !dfu && !ramdisk {
            // A system the restore installed customised (`minimal`) is sealed and
            // boots on a stock AMFI: a vphoned the host pushed would never run,
            // and the host would push it again on every probe. Without the
            // staged copy, vphone-hv pushes none.
            if VPhoneCustomFirmwareInstaller.restoredCustomisedSystem(VPhonePatchPresetStore.plan(forVM: bundle.url)) {
                try? FileManager.default.removeItem(at: bundle.url.appendingPathComponent(".vphoned.signed"))
            } else {
                _ = try layout.stageVphoned(into: bundle)
            }
        }

        let boot = VPhoneBootCommand(
            config: bundle.configURL,
            dfu: dfu,
            ramdisk: ramdisk,
            sshPort: sshPort,
            headless: headless,
            apiListen: apiListen,
            bluetoothSerial: bluetoothSerial,
            bluetoothTCP: bluetoothTCP,
            kernelDebugPort: kernelDebugPort,
            enableFeature: enableFeature,
        )
        if !dfu && !ramdisk {
            try VPhoneHypervisorBootPlanner.stageFirmwareIfNeeded(for: bundle)
        }
        let args = boot.bootArguments

        if v.tracesInternals {
            let (exe, spawned) = launcher.plan(args)
            print("[trace] spawning: \(exe.path) \(spawned.joined(separator: " "))")
        }

        // `vm launch` always streams the guest serial console (inherits our
        // stdio); it is intentionally not gated on verbosity. run() also hands
        // the terminal to the child, which is what lets Ctrl-C reach the guest.
        defer {
            do { try VPhoneShaderCache.checkpoint(machineDirectory: bundle.url) }
            catch { fputs("warning: could not save shader cache: \(error)\n", stderr) }
        }
        throw try ExitCode(launcher.run(args, cwd: bundle.url))
    }

    private func fail(_ message: String) -> ExitCode {
        fputs("\(message)\n", stderr)
        return ExitCode(1)
    }

    /// Re-runs this command as a detached child that logs to Launchpad's
    /// console log, then waits for vphoned to answer.
    private func runDetached(_ bundle: VPhoneBundle, lock: VPhoneMachineLaunchLock?) throws {
        let name = bundle.name
        let log = VPhoneMachineConsoleLog.url(
            libraryRoot: VPhoneMachineConsoleLog.canonical(lib.library.root),
            name: name,
            defaultRoot: VPhoneMachineConsoleLog.defaultRoot(),
        )
        // Refused before the log is opened, created or truncated. A short-lived
        // reader (Launchpad's disk meter, Spotlight) is waited out, as a clone's
        // source is; a VM process or live control socket refuses at once.
        do { try VPhoneBundleActivity.requireStopped(bundle, waitingForReaders: VPhoneBundleActivity.readerWait) } catch let error as VPhoneBundleActivityError {
            throw fail("\(error)")
        }

        // The stop hint may be pasted in another directory. Use the same
        // absolute library path for the detached child and the hint.
        let libraryArguments = lib.libraryRoot == nil ? [] : ["-l", lib.library.root.standardizedFileURL.path]
        var arguments = ["vm", "launch"]
        if !name.hasPrefix("-") { arguments.append(name) }
        if lock != nil { arguments.append("--inherited-launch-lock") }
        arguments += libraryArguments
        if headless { arguments.append("--headless") }
        if ramdisk { arguments.append("--ramdisk") }
        if let ipsw { arguments += ["--ipsw", ipsw.path] }
        if let sshPort { arguments += ["--ssh-port", String(sshPort)] }
        if let apiListen { arguments += ["--api-listen", apiListen] }
        if let bluetoothSerial { arguments += ["--bluetooth-serial", bluetoothSerial] }
        if let bluetoothTCP { arguments += ["--bluetooth-tcp", bluetoothTCP] }
        if let kernelDebugPort { arguments += ["--kernel-debug-port", String(kernelDebugPort)] }
        for feature in (try? VPhoneMachineFeature.parse(enableFeature)) ?? [] {
            arguments += ["--enable-feature", feature.rawValue]
        }
        if let projectRoot { arguments += ["-p", projectRoot] }
        arguments += Array(repeating: "-v", count: verboseCount)
        if name.hasPrefix("-") { arguments += ["--", name] }

        let pid: pid_t
        do {
            try FileManager.default.createDirectory(
                at: log.deletingLastPathComponent(), withIntermediateDirectories: true,
            )
            try Data().write(to: log)
            pid = try VPhoneDetachedProcess.spawn(
                executable: VPhoneResources.runningExecutable(),
                arguments: arguments,
                logFile: log,
                disclaim: false,
                launchLock: lock,
            )
        } catch {
            let reason = (error as? VPhoneDetachedProcess.SpawnError)?.description ?? "\(error.localizedDescription) (\(log.path))"
            throw fail("could not start `\(name)`: \(reason)")
        }
        // The detached child now owns the inherited descriptor; drop the
        // parent's duplicate before waiting so stopping the child frees the lock.
        lock?.release()
        print("pid \(pid)")
        print("log \(log.path)")
        fflush(stdout)

        var scanner = VPhoneConsolePanicScanner(url: log)
        var status: Int32?
        let isRamdisk = ramdisk
        let outcome = VPhoneGuestWait.run(
            budget: .seconds(timeoutSeconds),
            pollInterval: 1,
            pingWithin: { timeout in
                if isRamdisk {
                    guard let session = VPhoneSSHRamdiskSession.loadActive(in: bundle.url) else {
                        return false
                    }
                    return VPhoneSSHRamdiskBannerProbe.probe(port: session.sshPort, timeoutSeconds: min(timeout ?? 2.0, 2.0))
                }
                return VPhoneControlSocket.pingAny(in: bundle.url, within: timeout)
            },
            exited: {
                if status == nil { status = VPhoneDetachedProcess.exitStatus(pid: pid) }
                return status != nil
            },
            panicked: { scanner.hasPanic() },
            cancelled: { false },
            progress: { _ in },
        )
        let stopName = name.hasPrefix("-") ? ["--", name] : [name]
        let stopArguments = ["vphone-cli", "vm", "stop"] + libraryArguments + stopName
        let stop = "stop it with `\(stopArguments.map(Self.shellWord).joined(separator: " "))`"
        switch outcome {
        case let .answered(seconds):
            if isRamdisk {
                print("SSH ramdisk ready after \(seconds)s")
                if let session = VPhoneSSHRamdiskSession.loadActive(in: bundle.url) {
                    print("ssh \(session.sshCommandLine)")
                }
            } else {
                print("vphoned answered after \(seconds)s")
            }
            if VPhoneHypervisorBootPlanner.liveUSBMuxdSocketURL(in: bundle.url) != nil {
                print("usbmuxd \(VPhoneHypervisorBootPlanner.usbmuxdEnvironmentAssignment(in: bundle.url))")
            }
        case .exited:
            let how = status.map(VPhoneDetachedProcess.describe(status:)) ?? "unknown"
            let service = isRamdisk ? "SSH ramdisk became ready" : "vphoned answered"
            throw fail("`\(name)` stopped before \(service) (\(how))\nlog: \(log.path)\n\(Self.tail(of: log))")
        case .panicked:
            throw fail("`\(name)` had a kernel panic; it is still running (pid \(pid))\nlog: \(log.path)\n\(stop)")
        case .timedOut, .cancelled:
            let service = isRamdisk ? "SSH ramdisk" : "vphoned"
            throw fail("\(service) did not answer within \(timeoutSeconds)s; `\(name)` is still running (pid \(pid))\nlog: \(log.path)\n\(stop)")
        }
    }

    private static func shellWord(_ word: String) -> String {
        let plain = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./"))
        if !word.isEmpty, word.unicodeScalars.allSatisfy(plain.contains) { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The last 20 lines, from the final 64 KiB of the log.
    private static func tail(of log: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: log) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 65536 ? size - 65536 : 0)
        let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
        return text.split(separator: "\n", omittingEmptySubsequences: false).suffix(20).joined(separator: "\n")
    }
}

// MARK: - vm stop

struct VPhoneVirtualMachineStopCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stop",
        abstract: "Stop a running VM bundle",
        discussion: """
        Requests a clean guest shutdown via SIGINT to the VM process (`vphone-hv`, which serves \
        `vphone.sock` and requests `system.shutdown` on SIGINT), waits, then sends SIGKILL to \
        whatever of the machine is left. Only processes that run a machine are ever signalled: \
        `vphone-hv`, and for a machine a 2.x bundle started, `vphone-vm` and Virtualization's VM \
        service holding its disk. Any other process that has the disk open (Launchpad measuring \
        it, Spotlight, a backup tool) is named, never signalled. Once the machine has stopped, it waits about 3 seconds, \
        plus the time each lookup takes, for the machine's processes to exit and release its state \
        files and control socket, and for the 'vm launch' that started it to release its launch lock, \
        so an immediate 'vm launch' is not refused; if such a process, the control socket or the \
        launch lock is still there it exits 1 naming it.

        A VM with a remote disk writes back what its server has not confirmed before it exits, \
        which can take as long as its NBD timeout. SIGKILL before that loses those writes, so \
        for such a VM --timeout defaults to the NBD timeout plus 20 seconds, or plus 80 seconds when \
        its disk has two addresses, of which a silent one is only noticed after a while.
        """,
    )

    @OptionGroup var lib: VPhoneLibraryOption
    @Argument(help: "VM name") var name: String?
    @Option(name: .shortAndLong, help: "Seconds to wait for graceful shutdown before SIGKILL (default 20, more with a remote disk)")
    var timeout: Int?

    // The release wait after the stop, by SIGINT or SIGKILL: at most 30 sleeps
    // of 0.1 s for the machine's processes to exit and release the state files,
    // control socket and launch lock, so about 3 s plus the time of up to 31
    // lookups, each a scan of the process table. Reaping completes well under
    // a second; the rest is headroom.
    private static let releaseWaitSleeps = 30
    private static let releaseWaitInterval: TimeInterval = 0.1

    func run() throws {
        let name = try VPhoneVirtualMachineSelection.resolveExisting(name, in: lib.library)
        let bundle = try lib.library.bundle(named: name)
        // The holders lsof reports for this path decide what is signalled, so
        // it must be the bundle's own disk: a plain name inside the bundle and
        // a regular file, never a symbolic link to something shared like
        // /dev/null.
        // With a remote disk it is the disk's cache, which a machine that has
        // not started yet lacks; its VM process is found by its --config.
        let timeout = self.timeout ?? VPhoneRemoteDisk.stopTimeout(of: bundle.manifest)
        let disk = try bundle.manifest.resolve(path: VPhoneBundleActivity.diskFileName(of: bundle), in: bundle.url)
        let hasDiskFile = try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: disk)
        guard hasDiskFile || bundle.manifest.hasRemoteDisk else {
            print("\(name): not running")
            return
        }

        // Every process holding the disk now, by executable. Looked up again
        // before each signal, so a PID reused by another program meanwhile is
        // not taken for the VM.
        func holders() -> (machine: [VPhoneProcessHolder], others: [VPhoneProcessHolder]) {
            guard hasDiskFile, let r = try? VPhoneProcessRunner.runCapturing(
                URL(fileURLWithPath: "/usr/sbin/lsof"),
                ["-t", "--", disk.path],
            ) else { return ([], []) }
            return VPhoneProcessHolder.classify(VPhoneLsof.parsePIDs(r.stdout).map { VPhoneProcessHolder(pid: $0) })
        }

        // A machine a 2.x bundle started has its disk held by Virtualization's
        // service, not by vphone-vm. A SIGINT to the service ends the VM under
        // vphone-vm, which then exits with "the virtual machine stopped
        // unexpectedly". vphone-vm quits on SIGINT and the service follows it,
        // so vphone-vm is the one asked.
        let virtualMachines = VPhoneGuestProcesses.virtualMachinePIDs(config: bundle.configURL)
        let initial = holders()
        guard !virtualMachines.isEmpty || !initial.machine.isEmpty else {
            if !initial.others.isEmpty {
                print("\(name): not running; its disk is open in \(VPhoneProcessHolder.describe(initial.others)), "
                    + "which does not run it and was not signalled")
            } else {
                print("\(name): not running")
            }
            return
        }

        func remaining() -> (machine: [Int32], others: [VPhoneProcessHolder]) {
            let held = holders()
            // Found again by its --config rather than by the PIDs found first,
            // which another process may have taken once the VM exited.
            let alive = VPhoneGuestProcesses.virtualMachinePIDs(config: bundle.configURL)
            return (Array(Set(alive + held.machine.map(\.pid))).sorted(), held.others)
        }

        // `vphone-hv` (and a 2.x `vphone-vm`) serves `vphone.sock` and handles
        // `system.shutdown` (plus resuming a paused guest) on SIGINT. Fall back
        // to `vphone-vsock.sock` only when `vphone.sock` is absent (legacy
        // standalone `vphone-hv` runs).
        let controlPath = bundle.url.appendingPathComponent("vphone.sock").path
        let vsockPath = VPhoneHypervisorBootPlanner.vsockSocketURL(in: bundle.url).path
        let controlLive: Bool = {
            guard case let .success(fd) = VPhoneUnixSocket.connect(to: controlPath) else { return false }
            close(fd)
            return true
        }()
        var waited = 0
        if !controlLive, case let .success(fd) = VPhoneUnixSocket.connect(to: vsockPath) {
            close(fd)
            print("\(name): requesting guest shutdown via vphoned")
            _ = try? VPhoneControlSocket.rpcVsock(
                "system.shutdown",
                params: ["force": true],
                socketPath: vsockPath,
                timeout: 5,
            )
            let shutdownBudget = min(timeout, 15)
            while waited < shutdownBudget, !remaining().machine.isEmpty {
                Thread.sleep(forTimeInterval: 1)
                waited += 1
            }
        }

        let afterShutdown = remaining().machine
        if !afterShutdown.isEmpty {
            // Without a VM process of this config (one started some other way),
            // only the VM processes holding the disk are left to ask.
            let currentVMs = VPhoneGuestProcesses.virtualMachinePIDs(config: bundle.configURL)
            let asked = currentVMs.isEmpty ? afterShutdown : currentVMs
            print("\(name): sending SIGINT to \(asked.map(String.init).joined(separator: ", "))")
            for pid in asked {
                kill(pid, SIGINT)
            }
            while waited < timeout, !remaining().machine.isEmpty {
                Thread.sleep(forTimeInterval: 1)
                waited += 1
            }
        }
        let (survivors, others) = remaining()
        if !survivors.isEmpty {
            print("\(name): force-killing \(survivors.map(String.init).joined(separator: ", "))")
            for pid in survivors {
                kill(pid, SIGKILL)
            }
        }
        if !others.isEmpty {
            print("\(name): its disk is also open in \(VPhoneProcessHolder.describe(others)), "
                + "which does not run it and was not signalled")
        }
        // Report stopped only once the launch gate would let the machine start
        // again: no process that runs a machine holds the state files, no VM
        // process of this config runs, the control socket is not live and the
        // launch lock is free.
        // The "others" above are reported, never waited for.
        let r = VPhoneBundleActivity.confirmStopped(
            bundle,
            maxSleeps: Self.releaseWaitSleeps,
            interval: Self.releaseWaitInterval,
        )
        if r.isError {
            fputs(r.message + "\n", stderr)
            throw ExitCode(1)
        }
        print(r.message)
    }
}
