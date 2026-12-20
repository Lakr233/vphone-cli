import AppKit
import Foundation
import VPhoneCoreKit

class VPhoneVirtualMachineAppDelegate: NSObject, NSApplicationDelegate {
    private var command: VPhoneBootCommand
    private var vm: VPhoneVirtualMachine?
    private var control: VPhoneGuestControl?
    private var windowController: VPhoneVirtualMachineWindowController?
    private var homePodDisplayTask: Task<Void, Never>?
    private var menuController: VPhoneMenuController?
    private var shellWindowController: VPhoneShellWindowController?
    private var fileWindowController: VPhoneFileWindowController?
    private var keychainWindowController: VPhoneKeychainWindowController?
    private var appWindowController: VPhoneAppWindowController?
    private var locationProvider: VPhoneLocationProvider?
    private var batteryController: VPhoneBatteryController?
    private var timeZoneSync: VPhoneTimeZoneSync?
    private var clockSync: VPhoneClockSync?
    private var hostAudioLatencySync: VPhoneHostAudioLatencySync?
    private var developerTunnel: VPhoneDeveloperTunnel?
    private var hostAutomationServer: VPhoneHostAutomationServer?
    private var cameraServer: VPhoneCameraServer?
    private var bluetoothHCIServer: VPhoneBluetoothHCIServer?
    private var bluetoothIdentity: VPhoneBluetoothIdentity?
    private var apiProxy: VPhoneAPIProxy?
    private var portForwarder: VPhonePortForwarder?
    private var sigintSource: DispatchSourceSignal?
    private var didAttemptAutoInstall = false
    private var isRestartingVirtualMachine = false
    /// Set when the stop was asked for without the window or ⌘Q: a SIGINT
    /// from `vm stop` or Launchpad, which must not wait for an answer.
    private var stopConfirmed = false
    private var isConfirmingStop = false
    /// The guest was asked to shut down and the process waits for it to stop.
    private var isShuttingDownGuest = false
    private var guestShutdownTimeoutTask: Task<Void, Never>?
    /// The next quit ends the process, and the virtual machine with it.
    private var powersOffOnQuit = false
    /// How long a quit waits for the guest to shut down before turning it
    /// off. `vm stop` sends SIGKILL after 20 s by default, so it stays below.
    private static let guestShutdownTimeout: Duration = .seconds(15)

    init(command: VPhoneBootCommand) {
        self.command = command
        super.init()
    }

    func applicationDidFinishLaunching(_: Notification) {
        NSApp.setActivationPolicy(command.noGraphics ? .prohibited : .regular)
        let name = VPhoneDockName.name(forConfig: command.config)
        VPhoneDockName.set(name)
        if !command.noGraphics {
            VPhoneDockName.label(name)
        }

        signal(SIGINT, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        src.setEventHandler { [weak self] in
            print("\n[vphone] SIGINT — shutting down")
            self?.stopConfirmed = true
            if self?.isConfirmingStop == true {
                // A quit is waiting on the question; this answers it.
                self?.answerStopQuestion()
            } else {
                NSApp.terminate(nil)
            }
        }
        src.activate()
        sigintSource = src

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
    private func startVirtualMachine() async throws {
        let options = try command.resolveOptions()

        print("=== vphone-cli ===")
        print("Disk    : \(options.diskURL.path)")
        print("NVRAM   : \(options.nvramURL.path)")
        print("Config  : \(options.configURL.path)")
        print("CPU     : \(options.cpuCount)")
        if let minMem = options.minimumMemorySize {
            print("Memory  : \(options.memorySize / 1024 / 1024) MB (elastic min \(minMem / 1024 / 1024) MB)")
        } else {
            print("Memory  : \(options.memorySize / 1024 / 1024) MB")
        }
        print(
            "Screen: \(options.screenWidth)x\(options.screenHeight) @ \(options.screenPPI) PPI (scale \(options.screenScale)x)",
        )
        if let kernelDebugPort = options.kernelDebugPort {
            print("Kernel debug stub : 127.0.0.1:\(kernelDebugPort)")
        } else {
            print("Kernel debug stub : auto-assigned")
        }
        print("SEP               : enabled")
        print("  storage         : \(options.sepStorageURL.path)")
        print("")

        let vm = try VPhoneVirtualMachine(options: options)
        self.vm = vm
        if !command.dfu {
            nonisolated(unsafe) weak var delegate = self
            vm.setHypervisorRebootHandler {
                Task { @MainActor in
                    await delegate?.restartAfterGuestReboot()
                }
            }
        }
        let bluetooth = try await selectBluetoothController(
            for: vm, machineDirectory: options.configURL.deletingLastPathComponent(),
        )

        try await vm.start(forceDFU: command.dfu)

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
                batteryController: batteryController,
                supportsCamera: isMobileIOSOrIPadOS,
            )
            mc.supportsExternalDisplay = isMobileIOSOrIPadOS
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
            mc.showsTVControls = options.isTVGuest
            mc.showsWatchControls = options.isWatchGuest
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
            vm.setControlSocketPath(socketPath)
        }
        server.virtualMachine = vm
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
    private func observePause(of vm: VPhoneVirtualMachine) {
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
    }

    // MARK: - Bluetooth controller

    @MainActor
    private func connectBluetooth() {
        if let bluetoothHCIServer {
            bluetoothHCIServer.guestDidConnect()
        } else {
            bluetoothIdentity?.synchronize(nil)
        }
    }

    private typealias BluetoothController = (backend: any VPhoneHCIBackend, capture: VPhoneBTSnoopWriter?)

    private func bluetoothPreference(for vm: VPhoneVirtualMachine) -> VPhoneBluetoothPreference {
        VPhoneBluetoothPreference(machine: vm.ecidHex)
    }

    /// The Bluetooth controller the VM boots with, opened, and its capture writer when capture is
    /// on, or nil to boot without one. A window asks when there is no single free dongle; a
    /// headless VM takes the first free one or fails. Throws when the user cancels or no dongle
    /// can be used headless.
    @MainActor
    private func selectBluetoothController(
        for vm: VPhoneVirtualMachine, machineDirectory: URL,
    ) async throws -> BluetoothController? {
        guard !command.dfu, vm.usesHardwareBluetooth else { return nil }
        let vmName = VPhoneDockName.name(forConfig: command.config)
        func serial(_ backend: VPhoneSerialHCIBackend) async throws -> BluetoothController {
            let capture = try await createCapture(
                for: vm, in: machineDirectory, closingOnFailure: backend, vmName: vmName,
            )
            return (backend, capture)
        }
        if let path = command.bluetoothSerial {
            return try await serial(VPhoneSerialHCIBackend(path: path))
        }
        let preference = bluetoothPreference(for: vm)
        var present = VPhoneUSBBluetoothDongles.present()
        let usbAvailable = present.contains { !$0.isClaimed }
        let saved = preference.selected != nil
        if saved || (!command.noGraphics && !usbAvailable) {
            var ports = VPhoneBluetoothSerialPort.present()
            if let port = preference.resolve(in: ports) {
                let backend: VPhoneSerialHCIBackend?
                do {
                    backend = try VPhoneSerialHCIBackend(path: port.path)
                } catch {
                    if command.noGraphics { throw error }
                    print("[bluetooth-hci] \(error)")
                    ports.removeAll { $0 == port }
                    backend = nil
                }
                if let backend { return try await serial(backend) }
            }
            if command.noGraphics {
                throw VPhoneVirtualMachineError.bluetoothDongleUnavailable(
                    "The saved serial controller is unavailable.", vmName: vmName,
                )
            }
            if saved || !ports.isEmpty {
                guard let choice = await VPhoneBluetoothControllerPicker.atBoot(
                    ports: ports, usbAvailable: usbAvailable, unavailable: saved,
                ) else { throw VPhoneVirtualMachineError.bluetoothBootDeclined(vmName: vmName) }
                switch choice {
                case .off:
                    // Booting without the controller once keeps the saved selection.
                    return nil
                case .usb:
                    preference.save(nil)
                case let .serial(port):
                    let backend = try VPhoneSerialHCIBackend(path: port.path)
                    backend.onFirstReset = { preference.save(port) }
                    return try await serial(backend)
                }
            }
        }
        while true {
            let dongle: VPhoneBluetoothDongle
            switch VPhoneBluetoothDongleChoice.resolve(present, headless: command.noGraphics) {
            case let .use(chosen):
                dongle = chosen
            case let .choose(dongles):
                guard let chosen = await chooseBluetoothDongle(from: dongles) else {
                    throw VPhoneVirtualMachineError.bluetoothBootDeclined(vmName: vmName)
                }
                dongle = chosen
            case .confirmNone:
                return try await confirmBootWithoutBluetooth(
                    title: "No Bluetooth Dongle",
                    message: "Hardware Bluetooth is on for this VM, but no USB Bluetooth dongle is plugged in. Boot without Bluetooth?",
                    vmName: vmName,
                )
            case let .confirmClaimed(dongles):
                let lines = dongles
                    .map { VPhoneLocalization.format("%@ is in use by %@.", $0.label, $0.owner ?? "") }
                    .joined(separator: "\n")
                return try await confirmBootWithoutBluetooth(
                    title: "Bluetooth Dongle In Use",
                    message: VPhoneLocalization.format("%@ Boot without Bluetooth?", lines),
                    vmName: vmName,
                )
            case let .fail(reason):
                throw VPhoneVirtualMachineError.bluetoothDongleUnavailable(reason, vmName: vmName)
            }
            let transport: VPhoneIOUSBHostTransport
            do {
                transport = try VPhoneUSBBluetoothDongles.open(dongle)
            } catch {
                // Each failed open claims one more dongle, so the loop ends.
                let claimed = dongle.claimed(by: "\(error)")
                present = present.map { $0 == dongle ? claimed : $0 }
                continue
            }
            print("[bluetooth-hci] using \(dongle.label)")
            let backend = VPhoneUSBHCIBackend(
                transport: transport, reopen: { try VPhoneUSBBluetoothDongles.open(dongle) },
            )
            let capture = try await createCapture(
                for: vm, in: machineDirectory, closingOnFailure: backend, vmName: vmName,
            )
            return (backend, capture)
        }
    }

    /// The capture writer when capture is on, created before the VM starts, or nil when capture
    /// is off or the user continues without it. When the file cannot be created, a headless VM
    /// fails and a window asks; a failure or Cancel closes `transport` and throws.
    @MainActor
    private func createCapture(
        for vm: VPhoneVirtualMachine, in machineDirectory: URL,
        closingOnFailure transport: any VPhoneHCIBackend, vmName: String,
    ) async throws -> VPhoneBTSnoopWriter? {
        guard vm.capturesBluetooth else { return nil }
        let url = machineDirectory.appendingPathComponent(VPhoneBluetoothHCIServer.captureFileName)
        do {
            let writer = try VPhoneBTSnoopWriter(url: url)
            do {
                try VPhoneInvokingUser.current?.restoreOwnership(at: url)
            } catch {
                writer.close()
                throw error
            }
            print("[bluetooth-hci] capture \(url.path)")
            return writer
        } catch {
            let confirmed: Bool? = if command.noGraphics {
                nil
            } else {
                await withCheckedContinuation { continuation in
                    VPhoneAlert.present(
                        title: "Cannot Record Bluetooth Capture",
                        message: VPhoneLocalization.format(
                            "%@ cannot be created: %@. Continue without capture?", url.path, "\(error)",
                        ),
                        style: .warning,
                        buttons: ["Continue Without Capture", "Cancel"],
                    ) { continuation.resume(returning: $0 == .alertFirstButtonReturn) }
                }
            }
            switch VPhoneBluetoothCaptureChoice.resolve(headless: command.noGraphics, confirmed: confirmed) {
            case .continueWithoutCapture:
                print("[bluetooth-hci] booting without capture")
                return nil
            case .cancel, .fail:
                transport.close()
                throw VPhoneVirtualMachineError.bluetoothCaptureUnavailable(
                    path: url.path, reason: "\(error)", vmName: vmName,
                )
            }
        }
    }

    /// Asks to boot without Bluetooth: nil to boot, a throw for Cancel.
    @MainActor
    private func confirmBootWithoutBluetooth(
        title: String, message: String, vmName: String,
    ) async throws -> BluetoothController? {
        let response = await withCheckedContinuation { continuation in
            VPhoneAlert.present(
                title: title, message: message, style: .warning,
                buttons: ["Boot Without Bluetooth", "Cancel"],
            ) { continuation.resume(returning: $0) }
        }
        guard response == .alertFirstButtonReturn else {
            throw VPhoneVirtualMachineError.bluetoothBootDeclined(vmName: vmName)
        }
        print("[bluetooth-hci] booting without Bluetooth")
        return nil
    }

    /// The free dongle picked in the chooser, or nil for Cancel. `dongles` holds only free ones.
    @MainActor
    private func chooseBluetoothDongle(from dongles: [VPhoneBluetoothDongle]) async -> VPhoneBluetoothDongle? {
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26), pullsDown: false)
        picker.addItems(withTitles: dongles.map(\.label))
        let alert = NSAlert()
        alert.messageText = VPhoneLocalization.text("Choose a Bluetooth Dongle")
        alert.informativeText = VPhoneLocalization.text("More than one free USB Bluetooth dongle is plugged in.")
        alert.addButton(withTitle: VPhoneLocalization.text("Boot"))
        alert.addButton(withTitle: VPhoneLocalization.text("Cancel")).keyEquivalent = "\u{1b}"
        alert.accessoryView = picker
        let response = await withCheckedContinuation { continuation in
            VPhoneAlert.present(alert) { continuation.resume(returning: $0) }
        }
        guard response == .alertFirstButtonReturn, picker.indexOfSelectedItem >= 0 else { return nil }
        return dongles[picker.indexOfSelectedItem]
    }

    /// The guest shows the VM's name, the folder holding config.plist, as its
    /// device name. A VM name that cannot be one is not used, and the guest
    /// keeps its own.
    private static func guestDeviceName(forConfig config: URL) -> String? {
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
    private func startNetworkServices(vm: VPhoneVirtualMachine, control: VPhoneGuestControl) {
        guard let plan = vm.networkPlan else { return }
        control.guestIPv4Setting = plan.guestIPv4
        control.guestLocalHostName = plan.localHostName
        control.guestStaticNames = {
            VPhoneNetworking.macStaticNames(plan: plan, macName: VPhoneNetworking.macLocalHostName())
        }
        guard !plan.portForwards.isEmpty else { return }

        let destination: VPhonePortForwarder.Destination = if let network = vm.tunnelNetwork {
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

    @MainActor
    private func installPackageIfRequested(caps: [String]) async {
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
    private func stopAllHostPeripherals() {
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
        vm?.setControlSocketPath(nil)
        hostAutomationServer?.stop()
        portForwarder?.stop()
        apiProxy?.stop()
        control?.stop()
        developerTunnel?.stop()
        vm?.stopBalloonMonitoring()
    }

    @MainActor
    private func teardownForRestart() async {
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
    private func restartAfterGuestReboot() async {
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
    private func restartWithHardwareKeyboard(_ enabled: Bool) async throws {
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
    private func stopForHardwareKeyboardChange(_ enabled: Bool) throws {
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
    }

    /// Quitting shuts the guest down first and turns the virtual machine off
    /// once it has, or when it has not within `guestShutdownTimeout`. A guest
    /// that cannot be asked (in DFU, still starting up, or a vphoned without
    /// `system.shutdown`) is turned off at once. A quit from the window or ⌘Q
    /// asks first while the VM runs; a SIGINT stop and a headless VM do not.
    /// A second SIGINT while the guest shuts down, as a second Control-C,
    /// turns it off without waiting.
    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        afterMemoryDump(quitReply())
    }

    /// Terminating frees the guest RAM a memory dump still reads, so a quit
    /// that would end the process now waits for the dump to be written first.
    @MainActor
    private func afterMemoryDump(_ reply: NSApplication.TerminateReply) -> NSApplication.TerminateReply {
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
    private func replyToQuit(_ reply: NSApplication.TerminateReply) {
        if afterMemoryDump(reply) != .terminateLater {
            NSApp.reply(toApplicationShouldTerminate: reply == .terminateNow)
        }
    }

    @MainActor
    private func quitReply() -> NSApplication.TerminateReply {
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
            // A SIGINT that came while the question was up has answered it.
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

    /// Answers a quit waiting on the stop question, as a SIGINT does.
    @MainActor
    private func answerStopQuestion() {
        isConfirmingStop = false
        if let window = VPhoneAlert.hostWindow, let sheet = window.attachedSheet {
            window.endSheet(sheet)
        }
        replyToQuit(stopGuest())
    }

    @MainActor
    private var canShutDownGuest: Bool {
        guard !command.dfu, let control else { return false }
        return control.isConnected && control.guestCapabilities.contains("system_shutdown")
    }

    /// Asks the guest to shut down and cancels the quit, or turns the guest off
    /// now when it cannot be asked. `guestDidStop` exits the process once the
    /// guest has stopped.
    @MainActor
    private func stopGuest() -> NSApplication.TerminateReply {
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
    private func powerOff() {
        guestShutdownTimeoutTask?.cancel()
        guestShutdownTimeoutTask = nil
        powersOffOnQuit = true
        NSApp.terminate(nil)
    }

    /// Only the VM window counts: a boot dialog shown before it exists runs app-modal, and its
    /// window closing is not a quit.
    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        !command.noGraphics && !isRestartingVirtualMachine && VPhoneAlert.hostWindow != nil
    }
}
