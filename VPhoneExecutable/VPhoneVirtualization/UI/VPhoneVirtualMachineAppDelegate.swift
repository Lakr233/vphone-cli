import AppKit
import Foundation
import VPhoneCoreKit
import VPhoneInterfaceKit

class VPhoneVirtualMachineAppDelegate: NSObject, NSApplicationDelegate {
    var command: VPhoneBootCommand
    var vm: VPhoneVirtualMachine?
    var control: VPhoneGuestControl?
    var windowController: VPhoneVirtualMachineWindowController?
    var homePodDisplayTask: Task<Void, Never>?
    var menuController: VPhoneMenuController?
    var shellWindowController: VPhoneShellWindowController?
    var fileWindowController: VPhoneFileWindowController?
    var keychainWindowController: VPhoneKeychainWindowController?
    var appWindowController: VPhoneAppWindowController?
    var locationProvider: VPhoneLocationProvider?
    var batteryController: VPhoneBatteryController?
    var timeZoneSync: VPhoneTimeZoneSync?
    var clockSync: VPhoneClockSync?
    var hostAudioLatencySync: VPhoneHostAudioLatencySync?
    var developerTunnel: VPhoneDeveloperTunnel?
    var hostAutomationServer: VPhoneHostAutomationServer?
    var cameraServer: VPhoneCameraServer?
    var bluetoothHCIServer: VPhoneBluetoothHCIServer?
    var bluetoothIdentity: VPhoneBluetoothIdentity?
    var apiProxy: VPhoneAPIProxy?
    var portForwarder: VPhonePortForwarder?
    var ramdiskSSHProxy: VPhoneRamdiskSSHProxy?
    var ramdiskTerminalWindowController: VPhoneRamdiskTerminalWindowController?
    /// Hands the latest network policy to the guest; a newer switch cancels it.
    var networkPolicyTask: Task<Void, Never>?
    /// Deferred guest network policy push queued while the VM was paused.
    var hasPendingNetworkPolicy = false
    var sigintSource: DispatchSourceSignal?
    var sigtermSource: DispatchSourceSignal?
    var didAttemptAutoInstall = false
    var isRestartingVirtualMachine = false
    /// Set when the stop was asked for without the window or ⌘Q: a SIGINT or
    /// SIGTERM from `vm stop` or Launchpad, which must not wait for an answer.
    var stopConfirmed = false
    var isConfirmingStop = false
    /// The guest was asked to shut down and the process waits for it to stop.
    var isShuttingDownGuest = false
    var guestShutdownTimeoutTask: Task<Void, Never>?
    /// The next quit ends the process, and the virtual machine with it.
    var powersOffOnQuit = false
    /// How long a quit waits for the guest to shut down before turning it
    /// off. `vm stop` sends SIGKILL after 20 s by default, so it stays below.
    static let guestShutdownTimeout: Duration = .seconds(15)

    init(command: VPhoneBootCommand) {
        self.command = command
        super.init()
    }

    func applicationDidFinishLaunching(_: Notification) {
        VPhoneFormWording.details = VPhoneLocalization.string("Details…")
        VPhoneFormWording.copy = VPhoneLocalization.string("Copy")
        NSApp.setActivationPolicy(command.noGraphics ? .prohibited : .regular)
        let name = VPhoneDockName.name(forConfig: command.config)
        VPhoneDockName.set(name)
        if !command.noGraphics {
            VPhoneDockName.label(name)
        }

        sigintSource = installShutdownSignalSource(for: SIGINT, name: "SIGINT")
        sigtermSource = installShutdownSignalSource(for: SIGTERM, name: "SIGTERM")

        Task { @MainActor in
            do {
                try await self.startVirtualMachine()
            } catch {
                print("[vphone] Fatal: \(error)")
                exit(EXIT_FAILURE)
            }
        }
    }

    @MainActor
    private func installShutdownSignalSource(for signalNumber: Int32, name: String) -> DispatchSourceSignal {
        signal(signalNumber, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
        source.setEventHandler { [weak self] in
            print("\n[vphone] \(name) — shutting down")
            self?.stopConfirmed = true
            if self?.isConfirmingStop == true {
                // A quit is waiting on the question; this answers it.
                self?.answerStopQuestion()
            } else {
                VPhoneAlert.terminateUnasked()
            }
        }
        source.activate()
        return source
    }

    @MainActor
    func startVirtualMachine() async throws {
        let options = try command.resolveOptions()

        print("=== vphone-cli ===")
        print("Disk    : \(options.disk)")
        print("NVRAM   : \(options.nvramURL.path)")
        print("Config  : \(options.configURL.path)")
        print("CPU     : \(options.cpuCount)")
        if let minMem = options.minimumMemorySize {
            print("Memory  : \(options.memorySize / 1024 / 1024) MB (elastic min \(minMem / 1024 / 1024) MB)")
        } else {
            print("Memory  : \(options.memorySize / 1024 / 1024) MB")
        }
        print(
            "Screen: \(options.screenWidth)x\(options.screenHeight) @ \(options.screenPPI) PPI (scale \(options.screenScale)x), \(options.screenRefreshRate) Hz",
        )
        if let kernelDebugPort = options.kernelDebugPort {
            print("Kernel debug stub : 127.0.0.1:\(kernelDebugPort)")
        } else {
            print("Kernel debug stub : auto-assigned")
        }
        print("SEP               : enabled")
        print("  storage         : \(options.sepStorageURL.path)")
        if options.enablePhysRW {
            print("Features          : phyrw (guest physical memory read/write enabled for this launch)")
        }
        print("")

        let vm = try VPhoneVirtualMachine(options: options)
        self.vm = vm
        if !command.dfu && !command.ramdisk {
            nonisolated(unsafe) weak var delegate = self
            vm.setHypervisorRebootHandler {
                Task { @MainActor in
                    await delegate?.restartAfterGuestReboot()
                }
            }
        }
        let bluetooth = command.ramdisk ? nil : try await selectBluetoothController(
            for: vm, machineDirectory: options.configURL.deletingLastPathComponent(),
        )

        try await vm.start(forceDFU: command.dfu)

        if command.ramdisk {
            let vmDir = options.configURL.deletingLastPathComponent()
            let (privKey, _) = try VPhoneSSHRamdiskKeys.ensureHostKeypair()
            let proxy = VPhoneRamdiskSSHProxy(
                usbmuxdSocketPath: vm.hypervisorBackend.usbmuxdSocketPath,
                guestPort: 22,
            )
            let requestedPort = UInt16(command.sshPort ?? 0)
            let boundPort = try proxy.start(requestedPort: requestedPort)
            ramdiskSSHProxy = proxy

            let session = VPhoneSSHRamdiskSession(
                pid: getpid(),
                sshPort: boundPort,
                sshIdentityPath: privKey.path,
            )
            try session.write(in: vmDir)
            print("[ramdisk] SSH proxy listening on 127.0.0.1:\(boundPort)")
            print("[ramdisk] Connect: \(session.sshCommandLine)")

            if !command.noGraphics {
                let termWC = VPhoneRamdiskTerminalWindowController(
                    vmName: VPhoneDockName.name(forConfig: options.configURL),
                    session: session,
                )
                termWC.showWindow()
                ramdiskTerminalWindowController = termWC
            }
            return
        }

        let control = VPhoneGuestControl()
        control.isHomePodGuest = options.isHomePodGuest
        control.isHomeViewGuest = options.isHomeViewGuest
        self.control = control
        observePause(of: vm)
        let isMobileIOSOrIPadOS =
            (options.guestFamily == .iPhone || options.guestFamily == .iPad)
            && !options.usesTVOS && !options.isWatchGuest && !options.isVisionOSGuest
        if !command.dfu {
            control.unlocksAtStartup = vm.unlocksAtStartup
            control.syncsGuestEnvironment = isMobileIOSOrIPadOS
            control.syncsHostLocation = vm.syncsHostLocation
            control.guestDeviceName = Self.guestDeviceName(forConfig: options.configURL)
            startNetworkServices(vm: vm, control: control)
            let vphonedURL = URL(fileURLWithPath: command.vphonedBin)
            if FileManager.default.fileExists(atPath: vphonedURL.path) {
                control.guestBinaryURL = vphonedURL
            }

            let provider = VPhoneLocationProvider(control: control)
            locationProvider = provider
            timeZoneSync = VPhoneTimeZoneSync(control: control)
            clockSync = VPhoneClockSync(control: control)
            hostAudioLatencySync = VPhoneHostAudioLatencySync(control: control)
            vm.startBalloonMonitoring()
            let battery: VPhoneBatteryController
            if let existing = batteryController,
               existing.hasInternalBattery == vm.hasInternalBattery,
               existing.supportsLowPowerModeSync == vm.supportsLowPowerModeSync {
                battery = existing
            } else {
                batteryController?.stop()
                battery = VPhoneBatteryController(
                    hasInternalBattery: vm.hasInternalBattery,
                    supportsLowPowerModeSync: vm.supportsLowPowerModeSync,
                )
                batteryController = battery
            }
            battery.bind(
                applyToVM: { [weak vm] reading in
                    vm?.setBattery(
                        charge: reading.charge,
                        externalPower: reading.externalPower,
                        isCharging: reading.isCharging,
                    )
                },
                isGuestConnected: { [weak control] in
                    control?.isConnected == true
                },
                applyLowPowerModeToGuest: { [weak control] enabled in
                    try await control?.lowPowerMode(enabled: enabled)
                },
            )
            developerTunnel = VPhoneDeveloperTunnel(udid: vm.udid, isEnabled: vm.holdsDeveloperTunnel)
            // Only when this machine's switch got the port: another process
            // may listen on it.
            if let port = vm.hypervisorBackend.hostLinkPort {
                VPhoneHostLinkClient.shared.start(port: port)
            }

            // Virtual camera injection is supported only on iOS and iPadOS guests.
            if isMobileIOSOrIPadOS {
                let server = VPhoneCameraServer()
                server.setSources(VPhoneCameraSourceList(vm.cameraSources))
                cameraServer = server
            }

            let transport = vm.guestTransport
            control.connect(transport: transport)
            cameraServer?.connect(transport: transport)
            bluetoothIdentity = VPhoneBluetoothIdentity(
                machine: options.configURL.deletingLastPathComponent(), control: control, headless: command.noGraphics,
            )
            if let bluetooth {
                bluetoothHCIServer = VPhoneBluetoothHCIServer(
                    capture: bluetooth.capture,
                    openStream: { try await control.openGuestStream() },
                    backend: bluetooth.backend,
                )
                bluetoothHCIServer?.onControllerAddress = { [weak self] address in
                    self?.bluetoothIdentity?.synchronize(address)
                }
            }
            if let listen = command.apiListen {
                let hostScreen = VPhoneHostScreenService(
                    scale: options.screenScale,
                    captureImage: { [weak vm] in await vm?.captureDisplayImage() },
                    interfaceDegrees: { [weak control] in
                        guard let control, control.isConnected,
                              let result = try? await control.call("display.orientation")
                        else { return nil }
                        return (result["degrees"] as? NSNumber)?.intValue
                    },
                    frameCount: { [weak vm] in vm?.displayFrameCount ?? 0 },
                )
                let proxy = try VPhoneAPIProxy(transport: transport, listen: listen, hostScreen: hostScreen)
                let (url, token) = try await proxy.start()
                apiProxy = proxy
                print("[api] HTTP/WebSocket API: \(url.absoluteString)")
                print("[api] token: \(token)")
                print("[api] send it as: Authorization: Bearer \(token)")
            }
        }

        let screenRecorder = VPhoneScreenRecorder()
        if !command.noGraphics {
            let keySender = VPhoneVirtualMachineKeySender(vm: vm, control: control)
            let wc = VPhoneVirtualMachineWindowController()
            wc.showWindow(
                for: vm,
                screenWidth: options.screenWidth,
                screenHeight: options.screenHeight,
                screenScale: options.screenScale,
                hardwareKeyboardEnabled: vm.usesHardwareKeyboard,
                keySender: keySender,
                control: control,
                name: VPhoneDockName.name(forConfig: options.configURL),
                sceneIdentifier: options.configURL
                    .deletingLastPathComponent()
                    .standardizedFileURL
                    .resolvingSymlinksInPath()
                    .path,
                guestFamily: options.guestFamily,
                guestDevice: options.guestDevice,
                homePodGuest: options.isHomePodGuest,
                usesTVOS: options.usesTVOS,
                visionOSGuest: options.isVisionOSGuest,
                restoredVisionOSVersion: options.restoredVisionOSVersion,
                foldableGuest: options.isFoldableGuest,
            )
            wc.captureView?.escapeIsBackGesture = !options.isPadGuest && !options.isTVGuest
            wc.captureView?.isTVGuest = options.isTVGuest
            wc.captureView?.isPadGuest = options.isPadGuest
            wc.homeButtonHoldsInGuest = options.isTVGuest
            windowController = wc
            if options.isHomePodGuest {
                homePodDisplayTask = Task { [weak wc, weak control] in
                    // One snapshot in flight, with no queue of stale animation
                    // frames. A slow guest reduces the rate instead of lagging.
                    while !Task.isCancelled {
                        guard let wc, let control else { return }
                        guard let window = wc.displayWindow, window.isVisible, !window.isMiniaturized else {
                            try? await Task.sleep(for: .milliseconds(250))
                            continue
                        }
                        if control.isConnected, control.guestCapabilities.contains("homepod_display") {
                            do {
                                let snapshot = try await control.homePodDisplaySnapshot()
                                guard !Task.isCancelled else { return }
                                if let snapshot {
                                    wc.updateHomePodDisplay(geometry: snapshot.geometry, frame: snapshot.frame)
                                } else {
                                    wc.clearHomePodDisplay()
                                    try? await Task.sleep(for: .seconds(1))
                                }
                            } catch {
                                wc.clearHomePodDisplay()
                                try? await Task.sleep(for: .seconds(1))
                            }
                        } else {
                            wc.clearHomePodDisplay()
                            try? await Task.sleep(for: .milliseconds(250))
                        }
                        try? await Task.sleep(for: .milliseconds(16))
                    }
                }
            }

            let shellWC = VPhoneShellWindowController()
            shellWindowController = shellWC

            let fileWC = VPhoneFileWindowController()
            fileWindowController = fileWC

            let keychainWC = VPhoneKeychainWindowController()
            keychainWindowController = keychainWC

            let appWC = VPhoneAppWindowController()
            appWindowController = appWC
            appWC.onRevealPath = { [weak fileWC, weak control] path in
                guard let fileWC, let control else { return }
                fileWC.showWindow(control: control, path: path)
            }

            let mc = VPhoneMenuController(
                keySender: keySender,
                control: control,
                machine: options.configURL.deletingLastPathComponent(),
                guest: VPhoneMenuGuest(
                    family: options.guestFamily,
                    isFoldable: options.isFoldableGuest,
                    hasDeviceFrame: wc.supportsDeviceFrame,
                ),
                batteryController: batteryController,
            )
            mc.guestPanelsWindowController.displayWindow = wc.displayWindow
            mc.vm = vm
            if bluetoothIdentity != nil {
                let preference = bluetoothPreference(for: vm)
                mc.onBluetoothController = { [config = command.config] in
                    Task { await VPhoneBluetoothControllerPicker.settings(config: config, preference: preference) }
                }
            }
            mc.onHardwareKeyboardChange = { [weak self] enabled in
                guard let self else { return }
                try await restartWithHardwareKeyboard(enabled)
            }
            mc.onFrameRateDisplayChange = { [weak wc] enabled in
                wc?.setFrameRateDisplay(enabled)
            }
            mc.onDeviceFrameDisplayChange = { [weak wc] enabled in
                wc?.setDeviceFrameDisplay(enabled)
            }
            mc.willClearInterceptionOnModeChange = { [weak self] mode in
                self?.willClearInterception(switchingTo: mode) ?? false
            }
            mc.onNetworkModeChange = { [weak self] mode in
                guard let self else { return }
                _ = try await switchNetworkMode(to: mode)
            }
            mc.onUnlockAtStartupChange = { [config = command.config] enabled in
                let manifest = try VPhoneVirtualMachineManifest.load(from: config)
                try manifest.updating(unlocksAtStartup: enabled).write(to: config)
                try VPhoneHostFilePermissions.makeAccessible(at: config)
            }
            mc.onHostLocationSyncChange = { [config = command.config] enabled in
                let manifest = try VPhoneVirtualMachineManifest.load(from: config)
                try manifest.updating(syncsHostLocation: enabled).write(to: config)
                try VPhoneHostFilePermissions.makeAccessible(at: config)
            }
            mc.developerTunnel = developerTunnel
            mc.onDeveloperTunnelChange = { [config = command.config] enabled in
                let manifest = try VPhoneVirtualMachineManifest.load(from: config)
                try manifest.updating(holdsDeveloperTunnel: enabled).write(to: config)
                try VPhoneHostFilePermissions.makeAccessible(at: config)
            }
            mc.captureView = wc.captureView
            mc.onMouseCaptureChange = { [weak wc] _ in wc?.refreshSubtitle() }
            mc.onSessionPressed = { [weak shellWC, weak control] in
                guard let shellWC, let control else { return }
                shellWC.showWindow(control: control)
            }
            mc.onFilesPressed = { [weak fileWC, weak control] in
                guard let fileWC, let control else { return }
                fileWC.showWindow(control: control)
            }
            mc.onKeychainPressed = { [weak keychainWC, weak control] in
                guard let keychainWC, let control else { return }
                keychainWC.showWindow(control: control)
            }
            mc.onFindPressed = { [weak keychainWC, weak appWC, weak control] in
                if appWC?.isKeyWindow == true {
                    appWC?.focusSearch()
                } else if keychainWC?.isKeyWindow == true {
                    keychainWC?.focusSearch()
                } else if let appWC, let control {
                    appWC.showWindow(control: control)
                    appWC.focusSearch()
                }
            }
            mc.onAppsPressed = { [weak appWC, weak control] in
                guard let appWC, let control else { return }
                appWC.showWindow(control: control)
            }
            if let provider = locationProvider {
                mc.locationProvider = provider
                provider.onAuthorizationFailure = { [weak mc] in
                    mc?.locationMenuItem?.state = .off
                    let alert = NSAlert()
                    alert.messageText = VPhoneLocalization.text("Host Location Unavailable")
                    alert.informativeText = VPhoneLocalization.text(
                        "Allow VPhone to use your location in System Settings > Privacy & Security > Location Services to sync the Mac's location.",
                    )
                    alert.runModal()
                }
                provider.onGuestLocationServicesOff = {
                    VPhoneAlert.present(
                        title: "Location Services Are Off in the Guest",
                        message: "Turn on Location Services in the guest's Settings > Privacy & Security > Location Services. Until then, apps in the guest get no location; the Mac's location is sent again once they are on.",
                        style: .informational,
                    )
                }
            }
            if let camServer = cameraServer {
                mc.cameraServer = camServer
                mc.saveCameraSources = { [config = command.config] sources in
                    let manifest = try VPhoneVirtualMachineManifest.load(from: config)
                    try manifest.updating(cameraSources: sources).write(to: config)
                    try VPhoneHostFilePermissions.makeAccessible(at: config)
                }
                camServer.onConnectionStateChange = { [weak mc] connected in
                    Task { @MainActor in
                        mc?.updateCameraConnectionState(connected: connected)
                    }
                }
                mc.updateCameraConnectionState(connected: camServer.isConnected)
            }
            mc.screenRecorder = screenRecorder
            menuController = mc

            // Wire location toggle through onConnect/onDisconnect
            control.onConnect = { [weak self, weak mc, weak wc, weak provider = locationProvider, weak timeZoneSync, weak clockSync, weak hostAudioLatencySync, weak developerTunnel] caps in
                wc?.guestConnectionChanged(connected: true)
                mc?.updateConnectAvailability(available: true)
                mc?.updateExternalDisplayAvailability(available: true)
                mc?.updateInstallAvailability(available: caps.contains("ipa_install"))
                mc?.updateCryptexAvailability(available: caps.contains("cryptex"))
                mc?.updateBootstrapAvailability(available: caps.contains("bootstrap_install"))
                mc?.updateBootstrapUninstallAvailability(available: caps.contains("bootstrap_uninstall"))
                mc?.updateAppsAvailability(available: caps.contains("apps"))
                mc?.updateURLAvailability(available: caps.contains("url"))
                mc?.updateClipboardAvailability(available: caps.contains("clipboard"))
                mc?.updateSettingsAvailability(available: true)
                mc?.memoryWarningItem?.isEnabled = caps.contains("memory_warning")
                mc?.updateRestartAvailability(available: caps.contains("system_control"))
                mc?.updateShutDownAvailability(available: caps.contains("system_shutdown"))
                mc?.updateUDIDAvailability(available: caps.contains("udid_override"))
                mc?.updateSoftwareKeyboardAvailability(available: true)
                mc?.updateVisionOSImmersionAvailability(connected: true, capabilities: caps)
                mc?.updatePanelAvailability(capabilities: caps)
                if caps.contains("location") {
                    mc?.updateLocationCapability(available: true)
                    // Auto-resume if user had toggle on
                    if mc?.locationMenuItem?.state == .on {
                        provider?.startForwarding()
                    }
                } else {
                    print("[location] guest does not support location simulation")
                }
                self?.batteryController?.guestDidConnect()
                if caps.contains("timezone") {
                    timeZoneSync?.start()
                }
                if caps.contains("clock") {
                    clockSync?.start()
                }
                if caps.contains("audio_host_latency") {
                    hostAudioLatencySync?.start()
                }
                developerTunnel?.guestDidConnect()
                self?.connectBluetooth()
                Task { @MainActor [weak self] in
                    await self?.installPackageIfRequested(caps: caps)
                }
            }
            control.onDisconnect = { [weak self, weak mc, weak wc, weak provider = locationProvider, weak timeZoneSync, weak clockSync, weak hostAudioLatencySync] in
                wc?.guestConnectionChanged(connected: false)
                // A captured mouse drives a pointer that is gone; the Mac's
                // cursor comes back instead of staying hidden and held.
                mc?.captureView?.setMouseCaptured(false)
                mc?.updateConnectAvailability(available: false)
                mc?.updateExternalDisplayAvailability(available: false)
                mc?.updateSoftwareKeyboardAvailability(available: false)
                mc?.updateVisionOSImmersionAvailability(connected: false, capabilities: [])
                mc?.updateInstallAvailability(available: false)
                mc?.updateCryptexAvailability(available: false)
                mc?.updateBootstrapAvailability(available: false)
                mc?.updateBootstrapUninstallAvailability(available: false)
                mc?.updateAppsAvailability(available: false)
                mc?.updateURLAvailability(available: false)
                mc?.updateClipboardAvailability(available: false)
                mc?.updateSettingsAvailability(available: false)
                mc?.memoryWarningItem?.isEnabled = false
                mc?.updateRestartAvailability(available: false)
                mc?.updateShutDownAvailability(available: false)
                mc?.updateUDIDAvailability(available: false)
                mc?.updatePanelAvailability(capabilities: [])
                provider?.stopReplay()
                provider?.stopForwarding()
                mc?.updateLocationCapability(available: false)
                timeZoneSync?.stop()
                clockSync?.stop()
                hostAudioLatencySync?.stop()
                self?.bluetoothIdentity?.cancel()
                self?.bluetoothHCIServer?.guestDidDisconnect()
            }
        } else if !command.dfu {
            // Headless mode: no menu, so the machine's setting alone decides.
            control.onConnect = { [weak self, weak control, weak provider = locationProvider, weak timeZoneSync, weak clockSync, weak hostAudioLatencySync, weak developerTunnel] caps in
                if !caps.contains("location") {
                    print("[location] guest does not support location simulation")
                } else if control?.syncsHostLocation == true {
                    provider?.startForwarding()
                }
                self?.batteryController?.guestDidConnect()
                if caps.contains("timezone") {
                    timeZoneSync?.start()
                }
                if caps.contains("clock") {
                    clockSync?.start()
                }
                if caps.contains("audio_host_latency") {
                    hostAudioLatencySync?.start()
                }
                developerTunnel?.guestDidConnect()
                self?.connectBluetooth()
                Task { @MainActor [weak self] in
                    await self?.installPackageIfRequested(caps: caps)
                }
            }
            control.onDisconnect = { [weak self, weak provider = locationProvider, weak timeZoneSync, weak clockSync, weak hostAudioLatencySync] in
                provider?.stopReplay()
                provider?.stopForwarding()
                timeZoneSync?.stop()
                clockSync?.stop()
                hostAudioLatencySync?.stop()
                self?.bluetoothIdentity?.cancel()
                self?.bluetoothHCIServer?.guestDidDisconnect()
            }
        }

        // Headless launches serve the socket too, over guest-side input and screenshots.
        let socketPath = options.configURL
            .deletingLastPathComponent()
            .appendingPathComponent("vphone.sock").path
        let server = VPhoneHostAutomationServer(socketPath: socketPath)
        if server.start(
            captureView: windowController?.captureView,
            screenRecorder: screenRecorder,
            control: control,
            screenWidth: options.screenWidth,
            screenHeight: options.screenHeight,
        ) {
            vm.setControlSocket(server.boundSocket)
        }
        server.virtualMachine = vm
        if !vm.isDFU {
            server.onNetworkModeChange = { [weak self] mode in
                guard let self else {
                    throw VPhoneNetworkSwitchError("The VM is not running.")
                }
                return try await switchNetworkMode(to: mode)
            }
        }
        server.batteryController = batteryController
        server.onRequestImmediateExit = { [weak self] in
            self?.powerOff()
        }
        hostAutomationServer = server
    }

    /// `pause()` and `resume()` post on the main actor and the observer runs at
    /// once, so requests are refused before the guest stops and allowed again
    /// before `guestResumedNotification` sets its clock.
    @MainActor
    func observePause(of vm: VPhoneVirtualMachine) {
        vm.releasesHeldInputBeforePause = { [weak self] in
            (NSApp as? VPhoneApplication)?.releaseHeldGuestKeys()
            await self?.control?.releaseHeldHIDKeys()
        }
        let center = NotificationCenter.default
        center.removeObserver(self, name: VPhoneVirtualMachine.pauseDidChangeNotification, object: nil)
        center.addObserver(
            self, selector: #selector(pauseDidChange(_:)),
            name: VPhoneVirtualMachine.pauseDidChangeNotification, object: vm,
        )
    }

    @MainActor @objc private func pauseDidChange(_ notification: Notification) {
        guard let vm = notification.object as? VPhoneVirtualMachine, vm === self.vm else { return }
        control?.isGuestPaused = vm.isPaused
        windowController?.isGuestPaused = vm.isPaused
        menuController?.updatePauseItem()
        if !vm.isPaused, hasPendingNetworkPolicy, let control, let plan = vm.networkPlan {
            hasPendingNetworkPolicy = false
            applyGuestNetworkPolicy(plan, to: control)
        }
    }

}
