import AppKit
import Foundation
import VPhoneCoreKit

/// A network mode switch the machine cannot make, with the reason the menu
/// shows.
struct VPhoneNetworkSwitchError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

// MARK: - Services, Restart & Termination

@MainActor
extension VPhoneVirtualMachineAppDelegate {
    /// The guest shows the VM's name, the folder holding config.plist, as its
    /// device name. A VM name that cannot be one is not used, and the guest
    /// keeps its own.
    static func guestDeviceName(forConfig config: URL) -> String? {
        let name = VPhoneDockName.name(forConfig: config)
        do {
            try VPhoneGuestDeviceName.validate(name)
            return name
        } catch {
            print("[device] the VM name is not used as the device name: \(error)")
            return nil
        }
    }

    /// Hold the guest to its configured address and open its forwarded ports.
    @MainActor
    func startNetworkServices(vm: VPhoneVirtualMachine, control: VPhoneGuestControl) {
        guard let plan = vm.networkPlan else { return }
        applyNetworkPlan(plan, to: control, network: vm.tunnelNetwork, applyToGuest: false)
    }

    /// Point vphoned's network policy and the host's forwarded ports at
    /// `plan`. `applyToGuest` hands a new policy to a connected guest at once,
    /// which is what a mode switch needs; at startup vphoned picks it up when
    /// it connects.
    @MainActor
    func applyNetworkPlan(
        _ plan: VPhoneNetworkPlan,
        to control: VPhoneGuestControl,
        network: VPhoneUserspaceNetwork?,
        applyToGuest: Bool,
    ) {
        control.guestIPv4Setting = plan.guestIPv4
        control.guestLocalHostName = plan.localHostName
        let staticNames = {
            VPhoneNetworking.macStaticNames(plan: plan, macName: VPhoneNetworking.macLocalHostName())
        }
        control.guestStaticNames = staticNames
        portForwarder?.stop()
        portForwarder = nil
        networkPolicyTask?.cancel()
        networkPolicyTask = nil
        control.onGuestIPAddressChange = nil
        if applyToGuest, control.isConnected {
            // With no network the guest goes back to DHCP, which drops an
            // address vphoned held it to while it had one.
            let names = staticNames()
            networkPolicyTask = Task { @MainActor in
                await control.applyGuestIPv4(plan.guestIPv4 ?? .dhcp)
                guard !Task.isCancelled else { return }
                await control.applyGuestLocalHostName(plan.localHostName)
                guard !Task.isCancelled else { return }
                await control.applyGuestStaticNames(names)
            }
        }
        guard !plan.portForwards.isEmpty else { return }

        let destination: VPhonePortForwarder.Destination = if let network {
            .tunnel(network)
        } else {
            .direct(plan.forwardingAddress)
        }
        let forwarder = VPhonePortForwarder(forwards: plan.portForwards, destination: destination)
        for failure in forwarder.start() {
            print("[network] port forward not opened: \(failure)")
        }
        print("[network] forwarding \(plan.portForwards.map(\.description).joined(separator: ", "))")
        // A DHCP guest's address is learned from vphoned, and can change. A
        // dropped connection to vphoned says nothing about the guest's address,
        // so the last one known is kept.
        if case .direct(nil) = destination {
            control.onGuestIPAddressChange = { [weak forwarder] ip in
                guard let address = ip.flatMap(VPhoneIPv4Address.init(dotted:)) else { return }
                forwarder?.updateGuestAddress(address)
            }
        }
        portForwarder = forwarder
    }

    /// Switch the running guest's network from the Features → Network menu.
    @MainActor
    func switchNetworkMode(to mode: VPhoneVirtualMachineManifest.NetworkConfig.NetworkMode) throws {
        guard let vm else {
            throw VPhoneNetworkSwitchError("The VM is not running.")
        }
        guard !vm.isDFU else {
            throw VPhoneNetworkSwitchError("The network cannot be switched while the VM restores firmware in DFU mode.")
        }
        guard let control else {
            throw VPhoneNetworkSwitchError("The VM is not running.")
        }
        guard vm.networkMode != mode else { return }
        let manifest = try VPhoneVirtualMachineManifest.load(from: vm.configURL)
        let previous = manifest.networkConfig
        let config = try VPhoneNetworking.merge(into: previous, edit: VPhoneNetworkEdit(mode: mode))
        let plan = try vm.applyNetworkConfiguration(config)
        do {
            try manifest.updating(networkConfig: config).write(to: vm.configURL)
            try VPhoneHostFilePermissions.makeAccessible(at: vm.configURL)
        } catch {
            // Keep what the VM runs and what the next launch reads in step.
            do {
                try vm.applyNetworkConfiguration(previous)
            } catch {
                print("[network] could not put the previous network back: \(error)")
            }
            menuController?.updateNetworkMenu()
            throw error
        }
        guard let plan else {
            throw VPhoneNetworkSwitchError("The network could not be configured.")
        }
        applyNetworkPlan(plan, to: control, network: vm.tunnelNetwork, applyToGuest: true)
        menuController?.updateNetworkMenu()
        windowController?.refreshSubtitle()
        print("[network] mode is now \(mode.rawValue)")
    }

    @MainActor
    func installPackageIfRequested(caps: [String]) async {
        guard !didAttemptAutoInstall else { return }
        guard let packageURL = command.installPackageURL else { return }

        guard FileManager.default.fileExists(atPath: packageURL.path) else {
            didAttemptAutoInstall = true
            print("[install] requested package not found: \(packageURL.path)")
            return
        }
        guard VPhoneInstallPackage.isSupportedFile(packageURL) else {
            didAttemptAutoInstall = true
            print("[install] unsupported package type: \(packageURL.path)")
            return
        }
        guard caps.contains("ipa_install") else {
            print(
                "[install] guest does not advertise ipa_install; reconnect or reboot the guest so the updated daemon can take over",
            )
            return
        }
        guard let control else {
            print("[install] control channel is not ready")
            return
        }

        didAttemptAutoInstall = true
        print("[install] auto-installing \(packageURL.lastPathComponent)")
        do {
            let result = try await control.installIPA(localURL: packageURL)
            print("[install] \(result)")
        } catch {
            print("[install] failed: \(error)")
        }
    }

    @MainActor
    func stopAllHostPeripherals() {
        guestShutdownTimeoutTask?.cancel()
        guestShutdownTimeoutTask = nil
        homePodDisplayTask?.cancel()
        homePodDisplayTask = nil
        windowController?.clearHomePodDisplay()
        locationProvider?.stopForwarding()
        locationProvider?.stopReplay()
        timeZoneSync?.stop()
        clockSync?.stop()
        hostAudioLatencySync?.stop()
        cameraServer?.disconnect()
        bluetoothIdentity?.cancel()
        bluetoothHCIServer?.stop()
        vm?.setControlSocket(nil)
        hostAutomationServer?.stop()
        portForwarder?.stop()
        apiProxy?.stop()
        networkPolicyTask?.cancel()
        control?.stop()
        developerTunnel?.stop()
        vm?.stopBalloonMonitoring()
    }

    @MainActor
    func teardownForRestart() async {
        // Drain async retainers (screen recording, screenshots, direct-mapped memory dumps)
        // before stopHostDevices() destroys the C Hypervisor session and releases the shader-cache lock.
        _ = await menuController?.screenRecorder?.stopRecording()
        await hostAutomationServer?.stopAndDrain()
        // A dump started from the menu reads guest RAM on its own task.
        if let vm, VPhoneMemoryDump.isSaving(vm) {
            print("[vphone] Waiting for the memory dump to finish before restarting")
            while VPhoneMemoryDump.isSaving(vm) {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        vm?.stopHostDevices()
        (NSApp as? VPhoneApplication)?.resetGuestKeyState()
        stopAllHostPeripherals()
        menuController?.stopBatteryMonitoring()
        batteryController?.unbindForRestart()
        menuController?.guestPanelsWindowController.closeAttitudeDials()
        menuController?.tvRemoteWindowController.close()
        windowController?.closeForRestart()
        // Tool windows belong to the old guest connection too.
        for window in NSApp.windows {
            window.close()
        }
        NSApp.mainMenu = nil
        windowController = nil
        menuController = nil
        fileWindowController = nil
        keychainWindowController = nil
        appWindowController = nil
        locationProvider = nil
        timeZoneSync = nil
        clockSync = nil
        hostAudioLatencySync = nil
        developerTunnel = nil
        cameraServer = nil
        bluetoothHCIServer = nil
        bluetoothIdentity = nil
        hostAutomationServer = nil
        apiProxy = nil
        control = nil
        vm = nil
    }

    @MainActor
    func restartAfterGuestReboot() async {
        guard !isRestartingVirtualMachine else { return }
        isRestartingVirtualMachine = true
        defer { isRestartingVirtualMachine = false }
        command.snapshotLoad = nil

        await teardownForRestart()
        do {
            try await startVirtualMachine()
        } catch {
            print("[vphone] Unable to restart Hypervisor session after guest reboot: \(error.localizedDescription)")
            if command.noGraphics {
                exit(EXIT_FAILURE)
            }
            VPhoneAlert.present(
                title: "Unable to Restart Virtual Machine",
                message: VPhoneLocalization.format(
                    "The guest requested a reboot, but the virtual machine could not be restarted: %@",
                    error.localizedDescription,
                ),
                style: .warning,
            ) { _ in NSApp.terminate(nil) }
        }
    }

    /// The keyboard setting is read when the VM is built. Rebuild the VM
    /// inside the same NSApplication so the menu remains registered with macOS.
    @MainActor
    func restartWithHardwareKeyboard(_ enabled: Bool) async throws {
        guard !isRestartingVirtualMachine else { return }
        isRestartingVirtualMachine = true
        defer { isRestartingVirtualMachine = false }
        command.snapshotLoad = nil
        while let currentVM = vm, VPhoneMemoryDump.isSaving(currentVM) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        try stopForHardwareKeyboardChange(enabled)

        await teardownForRestart()

        print("[vphone] Restarting with hardware keyboard \(enabled ? "enabled" : "disabled")")
        do {
            try await startVirtualMachine()
        } catch {
            VPhoneAlert.present(
                title: "Unable to Restart Virtual Machine",
                message: VPhoneLocalization.format("The virtual machine stopped and the keyboard setting was saved. Launch this machine again. Unable to restart: %@", error.localizedDescription),
                style: .warning,
            ) { _ in NSApp.terminate(nil) }
        }
    }

    @MainActor
    func stopForHardwareKeyboardChange(_ enabled: Bool) throws {
        guard let vm else { return }
        let manifest = try VPhoneVirtualMachineManifest.load(from: command.config)
        try manifest.updating(hardwareKeyboardEnabled: enabled).write(to: command.config)

        // An intentional stop must not go through the process-exit handler.
        vm.stopForRestart()
    }

    func applicationWillTerminate(_: Notification) {
        if let recorder = menuController?.screenRecorder, recorder.isRecording {
            var finished = false
            Task { @MainActor in
                _ = await recorder.stopRecording()
                finished = true
            }
            let deadline = Date(timeIntervalSinceNow: 5.0)
            while !finished, Date() < deadline {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            }
        }
        if let currentVM = vm {
            let deadline = Date(timeIntervalSinceNow: 10.0)
            while VPhoneMemoryDump.isSaving(currentVM), Date() < deadline {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            }
        }
        batteryController?.stop()
        stopAllHostPeripherals()
        vm?.stopHostDevices()
        // NSApplication would exit 0.
        if VPhoneHypervisorBackend.lostDiskWrites() {
            exit(VPhoneHypervisorBackend.lostDiskWritesExitCode)
        }
    }

    /// Quitting shuts the guest down first and turns the virtual machine off
    /// once it has, or when it has not within `guestShutdownTimeout`. A guest
    /// that cannot be asked (in DFU, still starting up, or a vphoned without
    /// `system.shutdown`) is turned off at once. A quit from the window or ⌘Q
    /// asks first while the VM runs; a SIGINT/SIGTERM stop and a headless VM do not.
    /// A second SIGINT or SIGTERM while the guest shuts down, as a second Control-C,
    /// turns it off without waiting.
    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        afterMemoryDump(quitReply())
    }

    /// Terminating frees the guest RAM a memory dump still reads, so a quit
    /// that would end the process now waits for the dump to be written first.
    @MainActor
    func afterMemoryDump(_ reply: NSApplication.TerminateReply) -> NSApplication.TerminateReply {
        guard reply == .terminateNow, let vm, VPhoneMemoryDump.isSaving(vm) else { return reply }
        print("[vphone] Waiting for the memory dump to finish before quitting")
        Task { @MainActor in
            while VPhoneMemoryDump.isSaving(vm) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Answers a quit that returned `.terminateLater`, through `afterMemoryDump`.
    @MainActor
    func replyToQuit(_ reply: NSApplication.TerminateReply) {
        if afterMemoryDump(reply) != .terminateLater {
            NSApp.reply(toApplicationShouldTerminate: reply == .terminateNow)
        }
    }

    @MainActor
    func quitReply() -> NSApplication.TerminateReply {
        guard !powersOffOnQuit, vm != nil else { return .terminateNow }
        if isShuttingDownGuest {
            return stopConfirmed ? .terminateNow : .terminateCancel
        }
        guard !command.noGraphics, !stopConfirmed else { return stopGuest() }
        guard !isConfirmingStop else { return .terminateCancel }
        isConfirmingStop = true
        VPhoneAlert.present(
            title: "Stop the Virtual Machine?",
            message: canShutDownGuest
                ? "The guest shuts down, then the virtual machine stops. A guest still running after 15 seconds is turned off, as pulling the power would."
                : "Quitting turns the guest off at once, as pulling the power would. Anything not saved in the guest is lost.",
            style: .warning,
            buttons: ["Stop", "Cancel"],
        ) { [weak self] response in
            // A SIGINT or SIGTERM that came while the question was up has answered it.
            guard let self, isConfirmingStop else { return }
            isConfirmingStop = false
            guard response == .alertFirstButtonReturn else {
                NSApp.reply(toApplicationShouldTerminate: false)
                return
            }
            replyToQuit(stopGuest())
        }
        return .terminateLater
    }

    /// Answers a quit waiting on the stop question, as a SIGINT or SIGTERM does.
    @MainActor
    func answerStopQuestion() {
        isConfirmingStop = false
        if let window = VPhoneAlert.hostWindow, let sheet = window.attachedSheet {
            window.endSheet(sheet)
        }
        replyToQuit(stopGuest())
    }

    @MainActor
    var canShutDownGuest: Bool {
        guard !command.dfu, let control else { return false }
        return control.isConnected && control.guestCapabilities.contains("system_shutdown")
    }

    /// Asks the guest to shut down and cancels the quit, or turns the guest off
    /// now when it cannot be asked. `guestDidStop` exits the process once the
    /// guest has stopped.
    @MainActor
    func stopGuest() -> NSApplication.TerminateReply {
        guard canShutDownGuest, let control else { return .terminateNow }
        isShuttingDownGuest = true
        print("[vphone] Asking the guest to shut down")
        Task { @MainActor [weak self] in
            // A paused guest cannot answer; it runs on to shut down, once a
            // pause, resume or memory dump on its way has finished. The
            // shutdown's time limit starts only then, so it cannot cut a dump
            // short.
            do {
                try await self?.vm?.resumeWhenSettled()
            } catch {
                print("[vphone] Could not resume the paused guest to shut it down: \(error); turning it off")
                self?.powerOff()
                return
            }
            self?.guestShutdownTimeoutTask?.cancel()
            self?.guestShutdownTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.guestShutdownTimeout)
                guard !Task.isCancelled else { return }
                print("[vphone] Guest still running after \(Self.guestShutdownTimeout); turning it off")
                self?.powerOff()
            }
            do {
                try await control.shutDownGuest()
            } catch let VPhoneGuestControl.ControlError.guestError(message) {
                print("[vphone] Guest refused to shut down: \(message); turning it off")
                self?.powerOff()
            } catch {
                // The guest can stop before it replies, so the connection drops.
            }
        }
        return .terminateCancel
    }

    @MainActor
    func powerOff() {
        guestShutdownTimeoutTask?.cancel()
        guestShutdownTimeoutTask = nil
        powersOffOnQuit = true
        VPhoneAlert.terminateUnasked()
    }

    /// Only the VM window counts: a boot dialog shown before it exists runs app-modal, and its
    /// window closing is not a quit.
    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        !command.noGraphics && !isRestartingVirtualMachine && VPhoneAlert.hostWindow != nil
    }
}
