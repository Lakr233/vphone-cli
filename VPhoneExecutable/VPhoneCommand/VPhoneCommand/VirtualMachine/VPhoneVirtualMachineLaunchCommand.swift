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
    @Flag(name: .customLong("headless"), help: "Boot without a VM window or menu bar") var headless = false
    @Option(help: "Expose the guest HTTP/WebSocket API on host:port (for example 127.0.0.1:8765)")
    var apiListen: String?
    @Option(help: "Use a 921600-baud H4 controller on /dev/cu.* for this boot (requires --hardware-bluetooth in vm config)")
    var bluetoothSerial: String?
    @Option(help: "Kernel GDB debug stub port on host (omit for system-assigned; valid: 6000...65535)")
    var kernelDebugPort: Int?
    @Option(name: .shortAndLong, help: "Resource base override (default: inferred from the running binary path)")
    var projectRoot: String?
    @Option(name: .long, help: "Virtualization backend override: hypervisor (default, Full-SIP) | pv3 (Virtualization.framework PV=3)")
    var backend: VPhoneBackend?
    @Flag(name: .customShort("v"), help: "Increase verbosity: -v tool detail, -vv guest serial, -vvv internal trace")
    var verboseCount: Int
    @Flag(help: "Start the VM in its own session, log to Launchpad's console log and return once vphoned answers")
    var detach = false
    @Option(parsing: .unconditional, help: "With --detach: seconds to wait for vphoned (default 300)")
    var timeout: Int?

    func validate() throws {
        if dfu, bluetoothSerial != nil {
            throw ValidationError("--bluetooth-serial is unavailable with --dfu.")
        }
        if dfu, apiListen != nil {
            throw ValidationError("`--api-listen` is unavailable with `--dfu`.")
        }
        if dfu, backend == .hypervisor {
            throw ValidationError("`--dfu` requires `--backend pv3` (vphone-vm).")
        }
        if backend == .hypervisor {
            var unsupported: [String] = []
            if apiListen != nil { unsupported.append("--api-listen") }
            if bluetoothSerial != nil { unsupported.append("--bluetooth-serial") }
            if kernelDebugPort != nil { unsupported.append("--kernel-debug-port") }
            if !unsupported.isEmpty {
                let list = unsupported.joined(separator: ", ")
                let verb = unsupported.count == 1 ? "is" : "are"
                throw ValidationError(
                    "\(list) \(verb) not supported by the hypervisor backend (`vphone-hv`); pass `--backend pv3` to use `vphone-vm`.",
                )
            }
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
        if detach { return try runDetached() }
        let v = VPhoneVerbosity(count: verboseCount)
        if name == nil {
            let scan = try lib.library.scan()
            if scan.bundles.isEmpty, let incompatible = scan.skipped.first {
                throw ValidationError("VM '\(incompatible.name)' cannot launch: \(incompatible.reason)")
            }
        }
        let name = try VPhoneVirtualMachineSelection.resolveExisting(name, in: lib.library)
        let bundle = try lib.library.bundle(named: name)
        try VPhoneMachineTemplates.requireBootable(bundleURL: bundle.url)
        if !dfu { VPhonePatchPresetStore.warnOnBluetoothMismatch(bundle) }
        defer {
            do { try VPhoneHostFilePermissions.makeAccessible(at: bundle.url) }
            catch { fputs("warning: could not set VM file permissions: \(error)\n", stderr) }
        }
        let resources = projectRoot.map { VPhoneResources(base: URL(fileURLWithPath: $0)) } ?? .resolve()
        let layout = VPhoneLaunchLayout(resources: resources)

        let effectiveBackend: VPhoneBackend = dfu ? .pv3 : (backend ?? bundle.manifest.effectiveBackend)

        // The guest runs in `vphone-hv` (Full-SIP default) or `vphone-vm` (PV=3),
        // not in this process — preflight checks the companion for the chosen
        // backend.
        let launcher: VPhoneGuestLaunchPlanner
        do {
            launcher = try VPhoneHostPreflight.check(backend: effectiveBackend)
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            throw ExitCode(1)
        }
        if !dfu, effectiveBackend == .pv3 {
            // A system the restore installed customised (`minimal`) is sealed and
            // boots on a stock AMFI: a vphoned the host pushed would never run,
            // and the host would push it again on every probe. Without the
            // staged copy, vphone-vm pushes none.
            if VPhoneCustomFirmwareInstaller.restoredCustomisedSystem(VPhonePatchPresetStore.plan(forVM: bundle.url)) {
                try? FileManager.default.removeItem(at: bundle.url.appendingPathComponent(".vphoned.signed"))
            } else {
                _ = try layout.stageVphoned(into: bundle)
            }
        }

        let boot = VPhoneBootCommand(
            config: bundle.configURL,
            dfu: dfu,
            headless: headless,
            apiListen: apiListen,
            bluetoothSerial: bluetoothSerial,
            kernelDebugPort: kernelDebugPort,
            backend: effectiveBackend,
        )
        let args: [String]
        var userspaceNetwork: VPhoneUserspaceNetwork?
        var inheritedFDs: [Int32] = []
        defer { userspaceNetwork?.stop() }

        switch effectiveBackend {
        case .hypervisor:
            try VPhoneHypervisorBootPlanner.validateUnsupportedOptions(boot: boot)
            let unsupportedFeatures = VPhoneHypervisorBootPlanner.unsupportedManifestFeatures(for: bundle.manifest)
            if !unsupportedFeatures.isEmpty {
                let list = unsupportedFeatures.joined(separator: ", ")
                let verb = unsupportedFeatures.count == 1 ? "is" : "are"
                let pronoun = unsupportedFeatures.count == 1 ? "it" : "them"
                fputs(
                    "warning: \(list) \(verb) not supported by the hypervisor backend (vphone-hv) and will be ignored; switch with `vphone-cli vm config \(bundle.name) --backend pv3` to use \(pronoun).\n",
                    stderr,
                )
            }
            try VPhoneHypervisorBootPlanner.stageFirmwareIfNeeded(for: bundle)
            var netFD: Int32?
            if let netConfig = try VPhoneNetworking.userspaceConfiguration(
                for: bundle.manifest.networkConfig,
                vmName: bundle.name,
                vmID: VPhoneRestoreOperations.resolveUDID(bundle: bundle),
            ) {
                var guestFD: Int32 = -1
                let network = try VPhoneUserspaceNetwork(
                    configuration: netConfig,
                    guestFileDescriptorOut: &guestFD,
                )
                _ = fcntl(guestFD, F_SETFD, fcntl(guestFD, F_GETFD, 0) & ~FD_CLOEXEC)
                network.start()
                userspaceNetwork = network
                netFD = guestFD
                inheritedFDs.append(guestFD)
            }
            args = try VPhoneHypervisorBootPlanner.arguments(
                for: bundle,
                boot: boot,
                resources: resources,
                netFileDescriptor: netFD,
            )
        case .pv3:
            args = boot.bootArguments
        }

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
        throw try ExitCode(launcher.run(args, cwd: bundle.url, inheritedFileDescriptors: inheritedFDs))
    }

    private func fail(_ message: String) -> ExitCode {
        fputs("\(message)\n", stderr)
        return ExitCode(1)
    }

    /// Re-runs this command as a detached child that logs to Launchpad's
    /// console log, then waits for vphoned to answer.
    private func runDetached() throws {
        let name = try VPhoneVirtualMachineSelection.resolveExisting(name, in: lib.library)
        let bundle = try lib.library.bundle(named: name)
        let effectiveBackend = backend ?? bundle.manifest.effectiveBackend
        if effectiveBackend == .hypervisor {
            let boot = VPhoneBootCommand(
                config: bundle.configURL,
                dfu: dfu,
                headless: headless,
                apiListen: apiListen,
                bluetoothSerial: bluetoothSerial,
                kernelDebugPort: kernelDebugPort,
                backend: effectiveBackend,
            )
            try VPhoneHypervisorBootPlanner.validateUnsupportedOptions(boot: boot)
        }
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

        var arguments = ["vm", "launch", name]
        if let root = lib.libraryRoot { arguments += ["-l", root] }
        if headless { arguments.append("--headless") }
        if let apiListen { arguments += ["--api-listen", apiListen] }
        if let bluetoothSerial { arguments += ["--bluetooth-serial", bluetoothSerial] }
        if let kernelDebugPort { arguments += ["--kernel-debug-port", String(kernelDebugPort)] }
        if let projectRoot { arguments += ["-p", projectRoot] }
        if let backend { arguments += ["--backend", backend.rawValue] }
        arguments += Array(repeating: "-v", count: verboseCount)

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
            )
        } catch {
            let reason = (error as? VPhoneDetachedProcess.SpawnError)?.description ?? "\(error.localizedDescription) (\(log.path))"
            throw fail("could not start `\(name)`: \(reason)")
        }
        print("pid \(pid)")
        print("log \(log.path)")
        fflush(stdout)

        var scanner = VPhoneConsolePanicScanner(url: log)
        var status: Int32?
        let outcome = VPhoneGuestWait.run(
            budget: .seconds(timeoutSeconds),
            pollInterval: 1,
            ping: { VPhoneControlSocket.pingAny(in: bundle.url) },
            exited: {
                if status == nil { status = VPhoneDetachedProcess.exitStatus(pid: pid) }
                return status != nil
            },
            panicked: { scanner.hasPanic() },
            cancelled: { false },
            progress: { _ in },
        )
        let stop = "stop it with `vphone-cli vm stop \(name)`"
        switch outcome {
        case let .answered(seconds):
            print("vphoned answered after \(seconds)s")
        case .exited:
            let how = status.map(VPhoneDetachedProcess.describe(status:)) ?? "unknown"
            throw fail("`\(name)` stopped before vphoned answered (\(how))\nlog: \(log.path)\n\(Self.tail(of: log))")
        case .panicked:
            throw fail("`\(name)` had a kernel panic; it is still running (pid \(pid))\nlog: \(log.path)\n\(stop)")
        case .timedOut, .cancelled:
            throw fail("vphoned did not answer within \(timeoutSeconds)s; `\(name)` is still running (pid \(pid))\nlog: \(log.path)\n\(stop)")
        }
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
        Requests a clean guest shutdown (vphoned `system.shutdown`) first on both backends \
        (directly over `vphone-vsock.sock` for `vphone-hv`, or via SIGINT to `vphone-vm`), waits, \
        then sends SIGINT / SIGKILL to whatever of the machine is left. Only processes that run a \
        machine are ever signalled: `vphone-hv`, `vphone-vm`, and Virtualization's VM service \
        holding this machine's disk. Any other process that has the disk open (Launchpad measuring \
        it, Spotlight, a backup tool) is named, never signalled. Once the machine has stopped, it \
        waits about 3 seconds, plus the time each lookup takes, for the machine's processes to exit \
        and release its state files and control socket, so an immediate 'vm launch' is not refused; \
        if such a process or the control socket is still there it exits 1 naming it.
        """,
    )

    @OptionGroup var lib: VPhoneLibraryOption
    @Argument(help: "VM name") var name: String?
    @Option(name: .shortAndLong, help: "Seconds to wait for graceful shutdown before SIGKILL") var timeout: Int = 20

    // The release wait after the stop, by SIGINT or SIGKILL: at most 30 sleeps
    // of 0.1 s for the machine's processes to exit and release the state files
    // and control socket, so about 3 s plus the time of up to 31 lookups, each
    // a scan of the process table. Reaping completes well under a second; the
    // rest is headroom.
    private static let releaseWaitSleeps = 30
    private static let releaseWaitInterval: TimeInterval = 0.1

    func run() throws {
        let name = try VPhoneVirtualMachineSelection.resolveExisting(name, in: lib.library)
        let bundle = try lib.library.bundle(named: name)
        // The holders lsof reports for this path decide what is signalled, so
        // it must be the bundle's own disk: a plain name inside the bundle and
        // a regular file, never a symbolic link to something shared like
        // /dev/null.
        let disk = try bundle.manifest.resolve(path: bundle.manifest.diskImage, in: bundle.url)
        guard try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: disk) else {
            print("\(name): not running")
            return
        }

        // Every process holding the disk now, by executable. Looked up again
        // before each signal, so a PID reused by another program meanwhile is
        // not taken for the VM.
        func holders() -> (machine: [VPhoneProcessHolder], others: [VPhoneProcessHolder]) {
            guard let r = try? VPhoneProcessRunner.runCapturing(
                URL(fileURLWithPath: "/usr/sbin/lsof"),
                ["-t", "--", disk.path],
            ) else { return ([], []) }
            return VPhoneProcessHolder.classify(VPhoneLsof.parsePIDs(r.stdout).map { VPhoneProcessHolder(pid: $0) })
        }

        // The disk is held by Virtualization's service, not by vphone-vm. A
        // SIGINT to the service ends the VM under vphone-vm, which then exits
        // with "the virtual machine stopped unexpectedly". vphone-vm quits on
        // SIGINT and the service follows it, so vphone-vm is the one asked.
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

        // On the hypervisor backend (`vphone-hv`), request a clean guest
        // `system.shutdown` over `vphone-vsock.sock` first so the guest flushes
        // filesystems cleanly before we fall back to SIGINT. On PV=3 (`vphone-vm`),
        // `vphone.sock` is live and `vphone-vm` handles `system.shutdown` (and
        // resuming a paused guest) itself on SIGINT.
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
        // again: no process that runs a machine holds the state files, no
        // vphone-vm of this config runs and the control socket is not live.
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
