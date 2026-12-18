import CoreGraphics
import Dynamic
import Foundation
import os
import Virtualization
import VPhoneCoreKit

/// Unified host VM controller supporting both PV=3 (`Virtualization.framework`)
/// and Full-SIP Hypervisor (`libvphone_hv.a`) behind a single `@MainActor` facade.
@MainActor
class VPhoneVirtualMachine: NSObject, VZVirtualMachineDelegate {
    let backend: VPhoneBackend
    /// Non-nil only when `backend == .pv3`.
    let virtualMachine: VZVirtualMachine?
    /// Non-nil only when `backend == .hypervisor`.
    let hypervisorBackend: VPhoneHypervisorBackend?
    /// Weak exit-callback bridge for the hypervisor backend, cleared on stop/restart.
    private var exitForwarder: ExitForwarder?
    /// The configuration actually used by this VM, rather than a pending preference.
    let usesHardwareKeyboard: Bool
    /// Guest RAM and vCPUs as the VM was configured with them.
    let memorySize: UInt64
    let cpuCount: Int
    /// The manifest's unlock-at-startup setting as the VM started with it.
    let unlocksAtStartup: Bool
    /// The manifest's Sync Host Location setting as the VM started with it.
    let syncsHostLocation: Bool
    /// The manifest's developer tunnel setting as the VM started with it.
    let holdsDeveloperTunnel: Bool
    /// The manifest's hardware Bluetooth setting as the VM started with it.
    let usesHardwareBluetooth: Bool
    /// The manifest's Bluetooth capture setting as the VM started with it.
    let capturesBluetooth: Bool
    /// The manifest's camera sources as the VM started with them.
    let cameraSources: [VPhoneCameraSource]
    /// ECID hex string resolved from machineIdentifier (e.g. "0012345678ABCDEF").
    let ecidHex: String?
    /// The guest's UDID as CoreDevice lists it, from the ECID; nil when that is unknown.
    let udid: String?
    private nonisolated let shaderCache: VPhoneShaderCache.Session?
    /// Bound `vphone.sock` path to unlink before exit handlers call `exit(_:)`,
    /// which bypasses `applicationWillTerminate`.
    private nonisolated let controlSocketPath = OSAllocatedUnfairLock<String?>(initialState: nil)
    /// Suppresses process exit in the backend exit callback during an intentional
    /// stop (e.g., rebuilding the VM for a hardware keyboard toggle).
    private nonisolated let suppressExitCallback = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// Invoked when a Full-SIP Hypervisor guest triggers `PSCI_SYSTEM_RESET`
    /// (`reason == "reboot"`) during a normal boot (e.g. template setup boot,
    /// `fw ota`, or "Restart Guest"), restarting the session in-place instead
    /// of exiting the process.
    private nonisolated let hypervisorRebootHandler = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    /// Read handle for VM serial output (PV=3).
    private var serialOutputReadHandle: FileHandle?
    private var serialInputSource: DispatchSourceRead?
    /// Synthetic battery source for runtime charge/connectivity updates (PV=3).
    private var batterySource: AnyObject?
    /// The in-process network backing `.tunnel` mode (PV=3) or any enabled network
    /// mode under Full-SIP Hypervisor. Held because the sockets live only as long
    /// as this reference does.
    private var userspaceNetwork: VPhoneUserspaceNetwork?
    /// How the manifest's network was realized: attachment, MAC, the address
    /// vphoned should hold the guest to, and the ports forwarded into it.
    private(set) var networkPlan: VPhoneNetworkPlan?
    /// The attachment the VM booted with (PV=3), put back by `setNetworkLink(up: true)`
    /// after a runtime change.
    private var bootAttachment: VZNetworkDeviceAttachment?
    /// Host-side VirtIO memory balloon (`VZCustomVirtioDevice`, deviceID = 5) on PV=3
    /// when the guest kernel carries `kernel-cfw-virtio_balloon`.
    private(set) var memoryBalloon: VPhoneVirtioMemoryBalloonDevice?
    /// Guest OS family for this VM (drives shared balloon eligibility & diagnostics).
    private let guestFamily: VPhoneGuestDevice.Family
    /// Whether this guest OS family is eligible for the VirtIO memory balloon
    /// (`iPhone` and `iPad` only; excluded on `tvOS`, `HomePod`, `HomeView`,
    /// `watchOS`, and `visionOS` on both PV=3 and Full-SIP Hypervisor).
    private let balloonEligibleForGuestFamily: Bool
    /// Whether `PatchReceipt.plist` confirmed `kernel-cfw-virtio_balloon` for a
    /// Hypervisor VM (and the guest family allows the balloon).
    private let hypervisorBalloonSupported: Bool
    /// Host memory pressure monitor for Hypervisor balloon telemetry.
    private var hypervisorPressureSource: DispatchSourceMemoryPressure?
    private var hypervisorHostPressure: VPhoneVirtioMemoryBalloonDevice.HostPressureLevel = .normal
    /// Paused with `pause()`, from the menu, `vphone.sock` or `vm pause`. A
    /// memory dump's own short pause does not count. True from the moment
    /// `pause()` is called.
    private(set) var isPaused = false
    /// When `pause()` last stopped the guest, for the log line at the resume.
    private var pausedSince: Date?
    /// A pause or resume is on its way through the backend.
    private var isChangingPause = false
    /// Run by `pause()` while the guest still answers: lets go of keys and
    /// buttons held through vphoned, whose release would be refused while
    /// paused and leave them held in the guest after the resume.
    var releasesHeldInputBeforePause: (@MainActor () async -> Void)?

    struct Options {
        var configURL: URL
        var romURL: URL?
        var nvramURL: URL
        var diskURL: URL
        var cpuCount: Int = 8
        var memorySize: UInt64 = 8 * 1024 * 1024 * 1024
        var minimumMemorySize: UInt64?
        var sepStorageURL: URL
        var sepRomURL: URL?
        var screenWidth: Int = 1290
        var screenHeight: Int = 2796
        var screenPPI: Int = 460
        var screenScale: Double = 3.0
        var kernelDebugPort: Int?
        var isDFU = false
        var headless = false
        var backend: VPhoneBackend = .pv3
        var hypervisorHooks: VPhoneHypervisorHooks?
        var guestFamily: VPhoneGuestDevice.Family = .iPhone
        /// The guest runs iPadOS: Esc is a key there, not the back gesture.
        var isPadGuest = false
        var usesTVOS = false
        var isTVGuest = false
        var isHomePodGuest = false
        var isHomeViewGuest = false
        /// The guest runs watchOS: its side button is a key of its own (consumer
        /// Help), apart from the crown (Home) and the power key.
        var isWatchGuest = false
        var isVisionOSGuest = false
        var restoredVisionOSVersion: String?
        /// The guest is a foldable whose panel is sized per posture at boot;
        /// its window persists the position for the next start.
        var isFoldableGuest = false

        /// Single source of truth for VirtIO memory balloon eligibility across
        /// PV=3 and Full-SIP Hypervisor: iOS and iPadOS only (excluded on tvOS,
        /// HomePod, HomeView, watchOS, and visionOS).
        var supportsVirtioMemoryBalloon: Bool {
            guestFamily.supportsVirtioMemoryBalloon && !usesTVOS && !isWatchGuest && !isVisionOSGuest
        }
    }

    private struct DeviceIdentity {
        let ecid: UInt64
        let cpidHex: String
        let ecidHex: String
        let udid: String
    }

    /// Weak bridge populated after `super.init()` so C exit callbacks reach `self`
    /// without retaining `VPhoneVirtualMachine` through `hypervisorBackend`.
    private final class ExitForwarder: @unchecked Sendable {
        private final class WeakBox: @unchecked Sendable {
            weak var value: VPhoneVirtualMachine?
        }

        private let lock = OSAllocatedUnfairLock<WeakBox>(initialState: WeakBox())

        func set(_ owner: VPhoneVirtualMachine) {
            lock.withLock { $0.value = owner }
        }

        func get() -> VPhoneVirtualMachine? {
            lock.withLock { $0.value }
        }

        func clear() {
            lock.withLock { $0.value = nil }
        }
    }

    init(options: Options) throws {
        try Self.checkBundleFiles(options)
        backend = options.backend

        var manifest = try VPhoneVirtualMachineManifest.load(from: options.configURL)

        // --- MAC: generated once, then kept, like the machine identifier ---
        // A fixed MAC keeps the guest on one DHCP lease and is what a custom
        // NAT network reserves its address for.
        if manifest.networkConfig.mode != .off, manifest.networkConfig.macAddress.isEmpty {
            let mac = VPhoneMACAddress.randomLocallyAdministered()
            manifest = manifest.updating(networkConfig: manifest.networkConfig.with(macAddress: mac.description))
            try manifest.write(to: options.configURL)
            try VPhoneHostFilePermissions.makeAccessible(at: options.configURL)
            print("[vphone] Created MAC address \(mac) -> saved to config.plist")
        }

        unlocksAtStartup = manifest.unlocksScreenAtStartup
        syncsHostLocation = manifest.sharesHostLocation
        holdsDeveloperTunnel = manifest.keepsDeveloperTunnelOpen
        usesHardwareBluetooth = manifest.usesHardwareBluetooth
        capturesBluetooth = manifest.capturesBluetooth
        cameraSources = manifest.cameraSources ?? []
        usesHardwareKeyboard = manifest.usesHardwareKeyboard
        guestFamily = options.guestFamily
        balloonEligibleForGuestFamily = options.supportsVirtioMemoryBalloon

        let bundleURL = options.configURL.deletingLastPathComponent()

        switch options.backend {
        case .pv3:
            // --- Hardware model (PV=3) ---
            let hwModel = try VPhoneHardware.createModel()
            print("[vphone] PV=3 hardware model: isSupported = true")

            // --- Load or create machineIdentifier from manifest ---
            let machineIdentifier: VZMacMachineIdentifier
            if !manifest.machineIdentifier.isEmpty,
               let savedID = VZMacMachineIdentifier(dataRepresentation: manifest.machineIdentifier)
            {
                machineIdentifier = savedID
                print("[vphone] Loaded machineIdentifier from config.plist (ECID stable)")
            } else {
                let reason = manifest.machineIdentifier.isEmpty
                    ? "Created new machineIdentifier -> saved to config.plist"
                    : "Invalid machineIdentifier in config.plist, created new"
                let newID = VZMacMachineIdentifier()
                machineIdentifier = newID

                manifest = manifest.updating(machineIdentifier: newID.dataRepresentation)
                try manifest.write(to: options.configURL)
                try VPhoneHostFilePermissions.makeAccessible(at: options.configURL)

                print("[vphone] \(reason)")
            }

            // --- Platform ---
            let platform = VZMacPlatformConfiguration()
            platform.machineIdentifier = machineIdentifier

            let identity = Self.resolveDeviceIdentity(machineIdentifier: machineIdentifier)
            ecidHex = identity?.ecidHex
            udid = identity?.udid
            shaderCache = Self.prepareIdentityArtifacts(identity: identity, machineDirectory: bundleURL)

            let auxStorage: VZMacAuxiliaryStorage = if try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: options.nvramURL) {
                VZMacAuxiliaryStorage(url: options.nvramURL)
            } else {
                try VZMacAuxiliaryStorage(
                    creatingStorageAt: options.nvramURL,
                    hardwareModel: hwModel,
                    options: [],
                )
            }
            try VPhoneHostFilePermissions.makeAccessible(at: options.nvramURL)
            platform.auxiliaryStorage = auxStorage
            platform.hardwareModel = hwModel

            // --- Boot loader with custom ROM ---
            let bootloader = VZMacOSBootLoader()
            if let romURL = options.romURL {
                Dynamic(bootloader)._setROMURL(romURL)
            }

            // --- VM Configuration ---
            let config = VZVirtualMachineConfiguration()
            config.bootLoader = bootloader
            config.platform = platform
            config.cpuCount = max(options.cpuCount, VZVirtualMachineConfiguration.minimumAllowedCPUCount)
            config.memorySize = max(
                options.memorySize,
                VZVirtualMachineConfiguration.minimumAllowedMemorySize,
            )

            // Display
            let gfx = VZMacGraphicsDeviceConfiguration()
            gfx.displays = [
                VZMacGraphicsDisplayConfiguration(
                    widthInPixels: options.screenWidth,
                    heightInPixels: options.screenHeight,
                    pixelsPerInch: options.screenPPI,
                ),
            ]
            config.graphicsDevices = [gfx]

            // Audio
            let afg = VZVirtioSoundDeviceConfiguration()
            let inputAudioStreamConfiguration = VZVirtioSoundDeviceInputStreamConfiguration()
            let outputAudioStreamConfiguration = VZVirtioSoundDeviceOutputStreamConfiguration()
            inputAudioStreamConfiguration.source = VZHostAudioInputStreamSource()
            outputAudioStreamConfiguration.sink = VZHostAudioOutputStreamSink()
            afg.streams = [inputAudioStreamConfiguration, outputAudioStreamConfiguration]
            config.audioDevices = [afg]

            // Storage
            guard try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: options.diskURL) else {
                throw VPhoneVirtualMachineError.diskNotFound(options.diskURL.path)
            }
            let attachment = try VPhoneDiskAttachment.make(url: options.diskURL, readOnly: false)
            config.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: attachment)]

            // Network (mode, MAC, address and forwards from the bundle manifest).
            let bundle = VPhoneBundle(url: bundleURL, manifest: manifest)
            let plan = try VPhoneNetworking.plan(
                manifest.networkConfig,
                vmName: bundleURL.deletingPathExtension().lastPathComponent,
                vmID: udid ?? VPhoneRestoreOperations.resolveUDID(bundle: bundle),
            )
            let network = try VPhoneNetworking.makeNetworkDevice(plan)
            config.networkDevices = network.configuration.map { [$0] } ?? []
            networkPlan = plan
            userspaceNetwork = network.userspaceNetwork
            print("[vphone] Network: \(Self.describe(plan))")

            // Serial port (PL011 UART - pipes for input/output with boot detection)
            if let serialPort = Dynamic._VZPL011SerialPortConfiguration().asObject
                as? VZSerialPortConfiguration
            {
                let inputPipe = Pipe()
                let outputPipe = Pipe()

                serialPort.attachment = VZFileHandleSerialPortAttachment(
                    fileHandleForReading: inputPipe.fileHandleForReading,
                    fileHandleForWriting: outputPipe.fileHandleForWriting,
                )

                // Forward host stdin -> VM serial input
                let writeHandle = inputPipe.fileHandleForWriting
                let stdinFD = FileHandle.standardInput.fileDescriptor
                let inputSource = DispatchSource.makeReadSource(
                    fileDescriptor: stdinFD, queue: .global(qos: .userInteractive),
                )
                inputSource.setEventHandler { @Sendable [weak inputSource] in
                    var buf = [UInt8](repeating: 0, count: 4096)
                    let n = read(stdinFD, &buf, buf.count)
                    if n > 0 {
                        try? writeHandle.write(contentsOf: Data(buf[..<n]))
                    } else if n == 0 || errno != EINTR {
                        inputSource?.cancel()
                    }
                }
                inputSource.setCancelHandler { @Sendable in try? writeHandle.close() }
                inputSource.activate()
                serialInputSource = inputSource

                serialOutputReadHandle = outputPipe.fileHandleForReading

                config.serialPorts = [serialPort]
                print("[vphone] PL011 serial port attached (interactive)")
            }

            if let obj1 = Dynamic._VZMacVideoToolboxDeviceConfiguration().asObject,
               let obj2 = Dynamic._VZMacNeuralEngineDeviceConfiguration().asObject,
               let obj3 = Dynamic._VZMacScalerAcceleratorDeviceConfiguration().asObject
            {
                Dynamic(config)._setAcceleratorDevices([obj1, obj2, obj3])
                print("[vphone] Accelerator devices configured")
            }

            // Multi-touch (USB touch screen)
            if let obj = Dynamic._VZUSBTouchScreenConfiguration().asObject {
                Dynamic(config)._setMultiTouchDevices([obj])
                print("[vphone] USB touch screen configured")
            }

            let obj = VZVirtioEntropyDeviceConfiguration()
            config.entropyDevices = [obj]
            print("[vphone] Entropy device configured")

            config.keyboards = usesHardwareKeyboard ? [VZUSBKeyboardConfiguration()] : []
            print("[vphone] Hardware keyboard: \(usesHardwareKeyboard ? "enabled" : "disabled")")

            // Vsock (host <-> guest control channel, no IP/TCP involved)
            config.socketDevices = [VZVirtioSocketDeviceConfiguration()]

            // VirtIO memory balloon (attached only when PatchReceipt.plist confirms
            // `kernel-cfw-virtio_balloon` is installed, so unpatched stock kernels
            // never hit AppleVirtIOBalloonMemory's 4K/16K page-ratio bug).
            if Self.isBalloonActive(options: options, bundleURL: bundleURL),
               let balloon = VPhoneVirtioMemoryBalloonDevice(
                   memorySizeBytes: config.memorySize,
                   initialMinimumMemoryBytes: options.minimumMemorySize,
               ),
               let balloonCfg = balloon.makeConfiguration(),
               VPhoneVirtioMemoryBalloonDevice.attach(configuration: balloonCfg, to: config)
            {
                memoryBalloon = balloon
                if let floor = options.minimumMemorySize {
                    print(
                        "[vphone] VirtIO memory balloon configured (elastic floor \(floor / (1024 * 1024)) MB, "
                            + "burst max \(config.memorySize / (1024 * 1024)) MB)",
                    )
                } else {
                    print("[vphone] VirtIO memory balloon configured (on-demand host pressure reclaim)")
                }
            } else if options.minimumMemorySize != nil, !options.isDFU {
                if !options.supportsVirtioMemoryBalloon {
                    print("[vphone] VirtIO memory balloon disabled for \(options.guestFamily.osName) guest")
                } else {
                    print(
                        "[vphone] VirtIO memory balloon inactive: run `vphone-cli cfw update-kernel` on this VM "
                            + "to install \(VPhoneVirtioMemoryBalloonDevice.kernelPatchIdentifier)",
                    )
                }
            }

            // Power source (synthetic battery - guest sees full charge, charging)
            let source = Dynamic._VZMacSyntheticBatterySource()
            source.setCharge(100.0)
            source.setConnectivity(1) // 1=charging, 2=disconnected
            let batteryConfig = Dynamic._VZMacBatteryPowerSourceDeviceConfiguration()
            batteryConfig.setSource(source.asObject)
            if let batteryObj = batteryConfig.asObject {
                Dynamic(config)._setPowerSourceDevices([batteryObj])
                batterySource = source.asObject as AnyObject?
                print("[vphone] Synthetic battery configured (100%, charging)")
            }

            // Kernel GDB debug stub (auto-assigned by default; fixed when explicitly requested)
            if let kernelDebugPort = options.kernelDebugPort {
                guard (6000 ... 65535).contains(kernelDebugPort) else {
                    throw VPhoneVirtualMachineError.invalidKernelDebugPort(kernelDebugPort)
                }
                if let kernelDebugStub = Dynamic._VZGDBDebugStubConfiguration(port: kernelDebugPort)
                    .asObject
                {
                    Dynamic(config)._setDebugStub(kernelDebugStub)
                    print("[vphone] Kernel GDB debug stub: tcp://127.0.0.1:\(kernelDebugPort)")
                } else {
                    Dynamic(config)._setDebugStub(Dynamic._VZGDBDebugStubConfiguration().asObject)
                    print("[vphone] Kernel GDB debug stub enabled (system-assigned port)")
                }
            } else {
                Dynamic(config)._setDebugStub(Dynamic._VZGDBDebugStubConfiguration().asObject)
                print("[vphone] Kernel GDB debug stub enabled (system-assigned port)")
            }

            // Coprocessors
            let sepConfig = Dynamic._VZSEPCoprocessorConfiguration(storageURL: options.sepStorageURL)
            if let sepRomURL = options.sepRomURL {
                sepConfig.setRomBinaryURL(sepRomURL)
            }
            sepConfig.setDebugStub(Dynamic._VZGDBDebugStubConfiguration().asObject)
            if let sepObj = sepConfig.asObject {
                Dynamic(config)._setCoprocessors([sepObj])
                print("[vphone] SEP coprocessor enabled (storage: \(options.sepStorageURL.path))")
            }

            // Validate
            try config.validate()
            print("[vphone] Configuration validated")

            memorySize = config.memorySize
            cpuCount = config.cpuCount
            let vz = VZVirtualMachine(configuration: config)
            virtualMachine = vz
            hypervisorBackend = nil
            hypervisorBalloonSupported = false
            bootAttachment = vz.networkDevices.first?.attachment
            super.init()
            vz.delegate = self

            // Forward VM serial output -> host stdout
            if let readHandle = serialOutputReadHandle {
                readHandle.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty {
                        return
                    }
                    FileHandle.standardOutput.write(data)
                }
            }

        case .hypervisor:
            guard let hooks = options.hypervisorHooks else {
                throw VPhoneHypervisorBackend.BackendError.hooksUnavailable
            }
            if let kernelDebugPort = options.kernelDebugPort {
                guard (6000 ... 65535).contains(kernelDebugPort) else {
                    throw VPhoneVirtualMachineError.invalidKernelDebugPort(kernelDebugPort)
                }
            }

            // Resolve or generate ECID directly from the manifest plist data without
            // instantiating any Virtualization.framework platform/model objects.
            let ecidValue: UInt64
            if let existing = Self.readECIDFromMachineIdentifierData(manifest.machineIdentifier), existing != 0 {
                ecidValue = existing
                print("[vphone] Loaded ECID from config.plist (ECID stable)")
            } else {
                let generated = UInt64.random(in: 1 ... UInt64.max)
                let encoded = try Self.encodeMachineIdentifierData(ecid: generated)
                manifest = manifest.updating(machineIdentifier: encoded)
                try manifest.write(to: options.configURL)
                try VPhoneHostFilePermissions.makeAccessible(at: options.configURL)
                ecidValue = generated
                print("[vphone] Created new ECID -> saved to config.plist")
            }

            let identity = Self.makeDeviceIdentity(ecid: ecidValue)
            ecidHex = identity.ecidHex
            udid = identity.udid
            shaderCache = Self.prepareIdentityArtifacts(identity: identity, machineDirectory: bundleURL)

            // Network: reuse VPhoneNetworking for both plan metadata and userspace NIC.
            // DFU / Restore OS communicates over VirtualUSB / usbmuxd rather than
            // VirtIO-net, so skip userspace networking in DFU mode to avoid binding
            // host port forwards or spawning network worker threads during restore.
            var guestNetFD: Int32 = -1
            if options.isDFU {
                networkPlan = nil
                userspaceNetwork = nil
                print("[vphone] Network: disabled (DFU mode)")
            } else {
                let vmName = bundleURL.deletingPathExtension().lastPathComponent
                let plan = try VPhoneNetworking.plan(
                    manifest.networkConfig,
                    vmName: vmName,
                    vmID: identity.udid,
                )
                networkPlan = plan

                if let userspaceCfg = try VPhoneNetworking.userspaceConfiguration(
                    for: manifest.networkConfig,
                    vmName: vmName,
                    vmID: identity.udid,
                ) {
                    userspaceNetwork = try VPhoneUserspaceNetwork(
                        configuration: userspaceCfg,
                        guestFileDescriptorOut: &guestNetFD,
                    )
                    print("[vphone] Network: \(Self.describe(plan)) (userspace net-fd)")
                } else {
                    userspaceNetwork = nil
                    print("[vphone] Network: \(Self.describe(plan))")
                }
            }

            let balloonSupported = Self.isBalloonActive(options: options, bundleURL: bundleURL)
            let balloonFloorBytes: UInt64 = balloonSupported ? (options.minimumMemorySize ?? 0) : 0
            if balloonSupported {
                if balloonFloorBytes > 0 {
                    print(
                        "[vphone] VirtIO memory balloon configured (elastic floor \(balloonFloorBytes / (1024 * 1024)) MB, "
                            + "burst max \(options.memorySize / (1024 * 1024)) MB)",
                    )
                } else {
                    print("[vphone] VirtIO memory balloon configured (on-demand host pressure reclaim)")
                }
            } else if options.minimumMemorySize != nil, !options.isDFU {
                if !options.supportsVirtioMemoryBalloon {
                    print("[vphone] VirtIO memory balloon disabled for \(options.guestFamily.osName) guest")
                } else {
                    print(
                        "[vphone] VirtIO memory balloon inactive: run `vphone-cli cfw update-kernel` on this VM "
                            + "to install \(VPhoneVirtioMemoryBalloonDevice.kernelPatchIdentifier)",
                    )
                }
            }

            let controlSockPath = VPhoneHypervisorBootPlanner.vsockSocketURL(in: bundleURL).path
            let cameraSockPath = VPhoneHypervisorBootPlanner.cameraSocketURL(in: bundleURL).path
            let usbSockPath = VPhoneHypervisorBootPlanner.usbSocketURL(in: bundleURL).path
            let usbmuxdSockPath = VPhoneHypervisorBootPlanner.usbmuxdSocketURL(in: bundleURL).path
            let forwarder = ExitForwarder()

            let hv = try VPhoneHypervisorBackend(
                hooks: hooks,
                options: options,
                manifest: manifest,
                netFD: guestNetFD >= 0 ? guestNetFD : nil,
                macAddress: networkPlan?.macAddress?.description,
                ecid: ecidValue,
                controlSockPath: controlSockPath,
                cameraSockPath: cameraSockPath,
                usbSockPath: usbSockPath,
                usbmuxdSockPath: usbmuxdSockPath,
                balloonEnabled: balloonSupported,
                balloonFloorBytes: balloonFloorBytes,
                headless: options.headless,
                onExit: { code, reason in
                    if let owner = forwarder.get() {
                        owner.handleHypervisorExit(code: code, reason: reason)
                    }
                },
            )

            memorySize = options.memorySize
            cpuCount = max(1, min(options.cpuCount, 8))
            virtualMachine = nil
            hypervisorBackend = hv
            exitForwarder = forwarder
            hypervisorBalloonSupported = balloonSupported
            bootAttachment = nil
            super.init()
            forwarder.set(self)
            print("[vphone] Full-SIP Hypervisor backend initialized (vphone-hv)")
        }
    }

    // MARK: - Unified Backend Facade

    /// Backend-agnostic guest VSOCK transport (port 1339 control, port 1338 camera).
    var guestTransport: VPhoneGuestTransport? {
        switch backend {
        case .pv3:
            guard let device = virtualMachine?.socketDevices.first as? VZVirtioSocketDevice else { return nil }
            return .vz(device)
        case .hypervisor:
            guard let hv = hypervisorBackend else { return nil }
            return .unix(portSockets: [
                1339: hv.controlSocketPath,
                1338: hv.cameraSocketPath,
            ])
        }
    }

    /// Loopback TCP port of the kernel GDB debug stub, if active.
    var gdbDebugPort: Int? {
        switch backend {
        case .pv3:
            virtualMachine.flatMap { VPhoneGuestDebugStub.port(of: $0) }
        case .hypervisor:
            hypervisorBackend?.gdbDebugPort
        }
    }

    /// Current guest framebuffer dimensions in pixels, when available.
    var displayPixelSize: CGSize? {
        switch backend {
        case .pv3:
            virtualMachine?.graphicsDevices.first?.displays.first?.sizeInPixels
        case .hypervisor:
            hypervisorBackend.flatMap { hv in
                let (w, h) = hv.displaySize
                return (w > 0 && h > 0) ? CGSize(width: w, height: h) : nil
            }
        }
    }

    /// Captures a lossless host-side frame of the guest display on either backend.
    func captureDisplayImage() async -> CGImage? {
        switch backend {
        case .pv3:
            guard let display = virtualMachine?.graphicsDevices.first?.displays.first else { return nil }
            return await VPhoneGraphicsDisplayCapture.capture(display)
        case .hypervisor:
            return hypervisorBackend?.captureDisplayCGImage()
        }
    }

    /// Maps guest physical RAM for physical or process memory dumps.
    /// PV=3 uses `mach_vm_remap` from the Virtualization service process;
    /// Full-SIP Hypervisor reads `vm->ram` directly in-process with zero `task_for_pid`.
    func mapPhysicalMemory() async throws -> VPhoneGuestPhysicalMemory {
        switch backend {
        case .pv3:
            guard let vz = virtualMachine else { throw VPhoneGuestPhysicalMemory.Failure.serviceUnknown }
            return try await VPhoneGuestPhysicalMemory.map(vz)
        case .hypervisor:
            guard let hv = hypervisorBackend, let view = hv.ramView else {
                throw VPhoneGuestPhysicalMemory.Failure.noGuestMemory
            }
            return VPhoneGuestPhysicalMemory.mapDirect(
                dramBase: view.dramBase,
                base: view.base,
                size: view.size,
                ownerKeepAlive: hv,
            )
        }
    }

    /// Runs `body` while the guest is paused so memory reads see one consistent
    /// snapshot, then resumes if the guest was running before.
    func withGuestPaused<T: Sendable>(
        _ body: @escaping @Sendable () throws -> T,
    ) async throws -> (value: T, pausedSeconds: Double, resumeFailure: String?) {
        switch backend {
        case .pv3:
            guard let machine = virtualMachine else { throw VPhoneMemoryDump.Failure.notRunning }
            nonisolated(unsafe) let vz = machine
            let wasRunning = vz.state == .running
            if wasRunning {
                guard vz.canPause else { throw VPhoneMemoryDump.Failure.notRunning }
                try await vz.pause()
            } else if vz.state != .paused {
                throw VPhoneMemoryDump.Failure.notRunning
            }
            let started = Date()
            let result = await Task.detached(priority: .userInitiated) { Result { try body() } }.value
            let seconds = Date().timeIntervalSince(started)
            var resumeFailure: String?
            if wasRunning {
                for attempt in 1 ... 2 {
                    do {
                        try await vz.resume()
                        resumeFailure = nil
                        break
                    } catch {
                        resumeFailure = error.localizedDescription
                        print("[memdump] Unable to resume the guest (attempt \(attempt)): \(error.localizedDescription)")
                        if attempt == 1 { try? await Task.sleep(for: .milliseconds(500)) }
                    }
                }
                if resumeFailure == nil {
                    NotificationCenter.default.post(name: VPhoneMemoryDump.guestResumedNotification, object: nil)
                }
            }
            switch result {
            case let .success(value):
                return (value, seconds, resumeFailure.map(VPhoneGuestStillPaused.advice))
            case let .failure(error):
                if let resumeFailure { throw VPhoneGuestStillPaused(dumpError: error, resumeError: resumeFailure) }
                throw error
            }

        case .hypervisor:
            guard let hv = hypervisorBackend, hv.isRunning else {
                throw VPhoneMemoryDump.Failure.notRunning
            }
            let wasRunning = !hv.isPaused
            if wasRunning {
                try await Task.detached(priority: .userInitiated) { try hv.pause() }.value
            }
            let started = Date()
            let result = await Task.detached(priority: .userInitiated) { Result { try body() } }.value
            let seconds = Date().timeIntervalSince(started)
            var resumeFailure: String?
            if wasRunning {
                for attempt in 1 ... 2 {
                    do {
                        try await Task.detached(priority: .userInitiated) { try hv.resume() }.value
                        resumeFailure = nil
                        break
                    } catch {
                        resumeFailure = error.localizedDescription
                        print("[memdump] Unable to resume the guest (attempt \(attempt)): \(error.localizedDescription)")
                        if attempt == 1 { try? await Task.sleep(for: .milliseconds(500)) }
                    }
                }
                if resumeFailure == nil {
                    NotificationCenter.default.post(name: VPhoneMemoryDump.guestResumedNotification, object: nil)
                }
            }
            switch result {
            case let .success(value):
                return (value, seconds, resumeFailure.map(VPhoneGuestStillPaused.advice))
            case let .failure(error):
                if let resumeFailure { throw VPhoneGuestStillPaused(dumpError: error, resumeError: resumeFailure) }
                throw error
            }
        }
    }

    // MARK: - Bundle Files & Identity

    /// Cancel serial forwarding and host devices before another VM takes over or
    /// the process terminates.
    func stopHostDevices() {
        stopBalloonMonitoring()
        finishShaderCache(releaseLock: true)
        serialInputSource?.cancel()
        serialInputSource = nil
        serialOutputReadHandle?.readabilityHandler = nil
        serialOutputReadHandle = nil
        userspaceNetwork?.stop()
        userspaceNetwork = nil
        exitForwarder?.clear()
        hypervisorRebootHandler.withLock { $0 = nil }
        if let hv = hypervisorBackend {
            suppressExitCallback.withLock { $0 = true }
            hv.destroy()
        }
    }

    /// Stops the underlying VM intentionally without triggering the process-exit
    /// callback (used when rebuilding the VM for a hardware keyboard toggle).
    func stopForRestart() async throws {
        switch backend {
        case .pv3:
            guard let vz = virtualMachine else { return }
            vz.delegate = nil
            do {
                nonisolated(unsafe) let machine = vz
                try await machine.stop()
            } catch {
                vz.delegate = self
                throw error
            }
        case .hypervisor:
            suppressExitCallback.withLock { $0 = true }
            exitForwarder?.clear()
            hypervisorRebootHandler.withLock { $0 = nil }
            hypervisorBackend?.stop()
        }
    }

    /// Every file below is opened, created or overwritten by this process or
    /// by Virtualization, and neither refuses a symbolic link. A bundle can
    /// come from someone else's export, so an entry that exists must be a
    /// regular file in the bundle itself. A missing NVRAM or SEP storage is
    /// fine, because it is created; a missing disk is not.
    private static func checkBundleFiles(_ options: Options) throws {
        guard try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: options.configURL) else {
            throw VPhoneManifestError.loadFailed(path: options.configURL.path)
        }
        guard try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: options.diskURL) else {
            throw VPhoneVirtualMachineError.diskNotFound(options.diskURL.path)
        }
        let others = [options.nvramURL, options.sepStorageURL, options.romURL, options.sepRomURL]
        for case let url? in others {
            try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: url)
        }
    }

    private static func makeDeviceIdentity(ecid: UInt64) -> DeviceIdentity {
        let cpidHex = String(format: "%08X", VPhoneHardware.udidChipID)
        let ecidHex = String(format: "%016llX", ecid)
        let udid = "\(cpidHex)-\(ecidHex)"
        return DeviceIdentity(ecid: ecid, cpidHex: cpidHex, ecidHex: ecidHex, udid: udid)
    }

    private static func readECIDFromMachineIdentifierData(_ data: Data) -> UInt64? {
        guard !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let number = plist["ECID"] as? NSNumber
        else { return nil }
        return number.uint64Value
    }

    private static func encodeMachineIdentifierData(ecid: UInt64) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: ["ECID": NSNumber(value: ecid)],
            format: .binary,
            options: 0,
        )
    }

    private static func resolveDeviceIdentity(machineIdentifier: VZMacMachineIdentifier)
        -> DeviceIdentity?
    {
        let ecidValue: UInt64? = if let ecid = Dynamic(machineIdentifier)._ECID.asUInt64 {
            ecid
        } else if let ecidNumber = Dynamic(machineIdentifier)._ECID.asObject as? NSNumber {
            ecidNumber.uint64Value
        } else {
            readECIDFromMachineIdentifierData(machineIdentifier.dataRepresentation)
        }

        guard let ecidValue else { return nil }
        return makeDeviceIdentity(ecid: ecidValue)
    }

    private static func prepareIdentityArtifacts(
        identity: DeviceIdentity?,
        machineDirectory: URL,
    ) -> VPhoneShaderCache.Session? {
        guard let identity else {
            print("[vphone] Warning: failed to resolve ECID from machineIdentifier")
            return nil
        }
        print("[vphone] ECID: \(identity.ecidHex)")
        print("[vphone] Predicted UDID: \(identity.udid)")
        var preparedShaderCache: VPhoneShaderCache.Session?
        do {
            let shaderCache = try VPhoneShaderCache.prepare(
                machineDirectory: machineDirectory, ecid: identity.ecid,
            )
            preparedShaderCache = shaderCache
            print("[vphone] Shader cache: \(shaderCache.cacheURL.path)")
        } catch {
            print("[vphone] Warning: shader cache not kept for this run: \(error.localizedDescription)")
        }
        let outputURL = machineDirectory.appendingPathComponent("udid-prediction.txt")
        do {
            try writeUDIDPrediction(identity: identity, to: outputURL)
            try VPhoneHostFilePermissions.makeAccessible(at: outputURL)
            print("[vphone] Wrote UDID prediction: \(outputURL.path)")
        } catch {
            print("[vphone] Warning: failed to write udid-prediction.txt: \(error)")
        }
        return preparedShaderCache
    }

    private static func writeUDIDPrediction(identity: DeviceIdentity, to outputURL: URL) throws {
        let content = """
        UDID=\(identity.udid)
        CPID=0x\(identity.cpidHex)
        ECID=0x\(identity.ecidHex)
        MACHINE_IDENTIFIER=config.plist
        """
        try content.write(to: outputURL, atomically: true, encoding: .utf8)
    }

    // MARK: - Battery

    /// Update the synthetic battery charge and connectivity at runtime.
    /// - Parameters:
    ///   - charge: Battery percentage (0.0–100.0).
    ///   - connectivity: 1 = charging, 2 = disconnected.
    func setBattery(charge: Double, connectivity: Int) {
        guard let source = batterySource else { return }
        Dynamic(source).setCharge(charge)
        Dynamic(source).setConnectivity(connectivity)
    }

    // MARK: - Network

    enum NetworkControlError: Error, CustomStringConvertible {
        case noNetworkDevice

        var description: String {
            "This VM has no network device (network mode none)."
        }
    }

    /// The in-process userspace network when active (`.tunnel` on PV=3, or any
    /// enabled network mode on Full-SIP Hypervisor).
    var tunnelNetwork: VPhoneUserspaceNetwork? {
        userspaceNetwork
    }

    /// The NIC as it is now, for `vphone.sock`'s `network` command.
    var networkStatus: [String: Any] {
        var status: [String: Any] = [:]
        if let plan = networkPlan {
            status["configured"] = Self.describe(plan)
            status["mac"] = plan.macAddress?.description ?? ""
            status["guest_ipv4"] = plan.guestIPv4?.description ?? ""
            status["forwards"] = plan.portForwards.map(\.description)
            status["local_host_name"] = plan.localHostName.map { "\($0).local" } ?? ""
        }
        switch backend {
        case .pv3:
            guard let device = virtualMachine?.networkDevices.first else {
                status["device"] = false
                return status
            }
            status["device"] = true
            status["link"] = device.attachment == nil ? "down" : "up"
            status["attachment"] = Self.describe(device.attachment)
            return status
        case .hypervisor:
            guard let hv = hypervisorBackend, hv.hasNetworkDevice else {
                status["device"] = false
                return status
            }
            status["device"] = true
            status["link"] = hv.isNetworkLinkUp ? "up" : "down"
            status["attachment"] = "tunnel"
            return status
        }
    }

    /// Unplug or replug the guest's cable without stopping it. Down detaches
    /// the NIC from every network; up puts back the attachment it booted with.
    /// Neither is saved: the next launch reads config.plist again.
    func setNetworkLink(up: Bool) throws {
        switch backend {
        case .pv3:
            guard let device = virtualMachine?.networkDevices.first else {
                throw NetworkControlError.noNetworkDevice
            }
            device.attachment = up ? bootAttachment : nil
            print("[vphone] Network link \(up ? "up" : "down")")
        case .hypervisor:
            guard let hv = hypervisorBackend, hv.hasNetworkDevice else {
                throw NetworkControlError.noNetworkDevice
            }
            try hv.setNetworkLink(up: up)
            print("[vphone] Network link \(up ? "up" : "down")")
        }
    }

    // MARK: - Memory Balloon

    /// Unified VirtIO memory balloon activation rule across PV=3 and Hypervisor.
    private static func isBalloonActive(options: Options, bundleURL: URL) -> Bool {
        !options.isDFU
            && options.supportsVirtioMemoryBalloon
            && VPhoneVirtioMemoryBalloonDevice.bundleSupportsPatchedBalloon(at: bundleURL)
    }

    enum BalloonUnavailableError: LocalizedError, CustomStringConvertible {
        case notConfigured(UInt64)
        case unsupportedGuestFamily(VPhoneGuestDevice.Family)

        var errorDescription: String? {
            switch self {
            case let .notConfigured(memBytes):
                "VirtIO memory balloon is not active on this VM (max \(memBytes / (1024 * 1024)) MB; "
                    + "run `vphone-cli cfw update-kernel` to install \(VPhoneVirtioMemoryBalloonDevice.kernelPatchIdentifier))."
            case let .unsupportedGuestFamily(family):
                "VirtIO memory balloon is not supported for \(family.osName) guests."
            }
        }

        var description: String { errorDescription ?? "VirtIO memory balloon unavailable" }
    }

    func startBalloonMonitoring(control: VPhoneGuestControl) {
        switch backend {
        case .pv3:
            memoryBalloon?.startMonitoring(
                control: control,
                isPaused: { [weak self] in self?.isPaused == true },
            )
        case .hypervisor:
            guard hypervisorBalloonSupported, hypervisorPressureSource == nil else { return }
            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.normal, .warning, .critical],
                queue: .main,
            )
            source.setEventHandler { [weak self, weak source] in
                guard let self, let source else { return }
                let data = source.data
                let level: VPhoneVirtioMemoryBalloonDevice.HostPressureLevel = if data.contains(.critical) {
                    .critical
                } else if data.contains(.warning) {
                    .warning
                } else {
                    .normal
                }
                if self.hypervisorHostPressure != level {
                    self.hypervisorHostPressure = level
                    print("[balloon] Host memory pressure -> \(level.rawValue)")
                }
            }
            source.activate()
            hypervisorPressureSource = source
        }
    }

    func stopBalloonMonitoring() {
        memoryBalloon?.stopMonitoring()
        hypervisorPressureSource?.cancel()
        hypervisorPressureSource = nil
    }

    var balloonStatus: [String: Any] {
        switch backend {
        case .pv3:
            if let memoryBalloon {
                return memoryBalloon.statusDictionary
            }
        case .hypervisor:
            if hypervisorBalloonSupported, let hv = hypervisorBackend {
                let snap = hv.balloonQuery()
                let totalMB = Int(memorySize / (1024 * 1024))
                let inflatedBytes = snap.inflatedPages * VPhoneVirtioMemoryBalloonDevice.virtioPageSize
                let inflatedMB = Double(inflatedBytes) / Double(1024 * 1024)
                var dict: [String: Any] = [
                    "supported": true,
                    "driver_ready": hv.isRunning,
                    "auto": snap.autoMode,
                    "memory_mb": totalMB,
                    "target_mb": Int(snap.targetMB),
                    "actual_guest_mb": Int(snap.currentMB),
                    "inflated_mb": inflatedMB,
                    "actual_pfns": Int(snap.inflatedPages),
                    "inflated_pages_16k": Int(snap.inflatedPages / VPhoneVirtioMemoryBalloonDevice.pfnsPerHostPage),
                    "madvise_free_pages_16k": snap.reclaimed16K,
                    "host_pressure": hypervisorHostPressure.rawValue,
                ]
                if snap.minMB > 0 {
                    dict["min_mb"] = Int(snap.minMB)
                }
                return dict
            }
        }
        let reason = if !balloonEligibleForGuestFamily {
            "VirtIO memory balloon is disabled for \(guestFamily.osName) guests"
        } else {
            "kernel-cfw-virtio_balloon not present in PatchReceipt.plist (run `vphone-cli cfw update-kernel`)"
        }
        return [
            "supported": false,
            "driver_ready": false,
            "memory_mb": Int(memorySize / (1024 * 1024)),
            "reason": reason,
        ]
    }

    func applyBalloonControl(
        targetMB: Int?,
        minMB: Int?,
        clearMin: Bool,
        auto: Bool?,
        reclaimNow: Bool,
    ) async throws -> [String: Any] {
        guard balloonEligibleForGuestFamily else {
            throw BalloonUnavailableError.unsupportedGuestFamily(guestFamily)
        }
        switch backend {
        case .pv3:
            guard let memoryBalloon else {
                throw BalloonUnavailableError.notConfigured(memorySize)
            }
            return try await memoryBalloon.applyControlRequest(
                targetMB: targetMB,
                minMB: minMB,
                clearMin: clearMin,
                auto: auto,
                reclaimNow: reclaimNow,
            )
        case .hypervisor:
            guard hypervisorBalloonSupported, let hv = hypervisorBackend else {
                throw BalloonUnavailableError.notConfigured(memorySize)
            }
            let maxMB = Int(memorySize / (1024 * 1024))
            let minAllowedMB = Int(VPhoneVirtualMachineManifest.minimumAllowedElasticMemorySize / (1024 * 1024))
            if let targetMB, targetMB < minAllowedMB || targetMB > maxMB {
                throw VPhoneVirtioMemoryBalloonDevice.BalloonControlError.invalidTargetMB(
                    targetMB, minMB: minAllowedMB, maxMB: maxMB,
                )
            }
            if let minMB, minMB != 0, minMB < minAllowedMB || minMB > maxMB {
                throw VPhoneVirtioMemoryBalloonDevice.BalloonControlError.invalidFloorMB(
                    minMB, minMB: minAllowedMB, maxMB: maxMB,
                )
            }
            let resolvedTarget: Int64 = targetMB.map { Int64($0) } ?? -1
            let resolvedMin: Int64 = if clearMin || minMB == 0 {
                0
            } else if let minMB {
                Int64(minMB)
            } else {
                -1
            }
            let resolvedAuto: Int32 = if let auto {
                auto ? 1 : 0
            } else if targetMB != nil {
                0
            } else if minMB != nil || clearMin {
                1
            } else {
                -1
            }
            try hv.balloonConfigure(targetMB: resolvedTarget, minMB: resolvedMin, auto: resolvedAuto)
            return balloonStatus
        }
    }

    // MARK: - Pause

    /// Posted with the VM as object whenever `isPaused` changes: as `pause()`
    /// starts, and once `resume()` has let the guest run.
    static let pauseDidChangeNotification = Notification.Name("VPhoneVirtualMachinePauseDidChange")

    enum PauseError: LocalizedError, CustomStringConvertible {
        case notRunning
        case busy
        case memoryDump

        var errorDescription: String? {
            switch self {
            case .notRunning: "The guest is not running, so it cannot be paused."
            case .busy: "The guest is already being paused or resumed."
            case .memoryDump: "A memory dump of this machine is being saved. Try again once it has finished."
            }
        }

        var description: String { errorDescription ?? "pause failed" }
    }

    private var canPauseBackend: Bool {
        switch backend {
        case .pv3:
            virtualMachine.map { $0.state == .running && $0.canPause } ?? false
        case .hypervisor:
            hypervisorBackend.map { $0.isRunning && !$0.isPaused } ?? false
        }
    }

    /// Stops every vCPU and the guest's devices; nothing in the guest runs
    /// until `resume()`. Its clocks stand still too, so no watchdog sees the
    /// time go by. Pausing a paused guest does nothing.
    func pause() async throws {
        // Checked first: `isPaused` is already set while a pause is on its way.
        guard !isChangingPause else { throw PauseError.busy }
        guard !isPaused else { return }
        guard !VPhoneMemoryDump.isSaving(self) else { throw PauseError.memoryDump }
        guard canPauseBackend else { throw PauseError.notRunning }
        isChangingPause = true
        defer { isChangingPause = false }
        await releasesHeldInputBeforePause?()
        guard canPauseBackend else { throw PauseError.notRunning }
        // Guest requests are refused from here, before the vCPUs stop: one
        // sent in between would wait out the whole pause.
        isPaused = true
        NotificationCenter.default.post(name: Self.pauseDidChangeNotification, object: self)
        do {
            switch backend {
            case .pv3:
                guard let vz = virtualMachine else { throw PauseError.notRunning }
                nonisolated(unsafe) let vm = vz
                try await vm.pause()
            case .hypervisor:
                guard let hv = hypervisorBackend else { throw PauseError.notRunning }
                try await Task.detached(priority: .userInitiated) { try hv.pause() }.value
            }
        } catch {
            isPaused = false
            NotificationCenter.default.post(name: Self.pauseDidChangeNotification, object: self)
            throw error
        }
        pausedSince = Date()
        print("[vphone] Guest paused")
    }

    /// Lets a guest paused with `pause()` run on where it stopped. Resuming
    /// a guest that runs does nothing.
    func resume() async throws {
        guard !isChangingPause else { throw PauseError.busy }
        guard isPaused else { return }
        guard !VPhoneMemoryDump.isSaving(self) else { throw PauseError.memoryDump }
        isChangingPause = true
        defer { isChangingPause = false }
        switch backend {
        case .pv3:
            guard let vz = virtualMachine else { throw PauseError.notRunning }
            nonisolated(unsafe) let vm = vz
            try await vm.resume()
        case .hypervisor:
            guard let hv = hypervisorBackend else { throw PauseError.notRunning }
            try await Task.detached(priority: .userInitiated) { try hv.resume() }.value
        }
        isPaused = false
        let seconds = pausedSince.map { Date().timeIntervalSince($0) } ?? 0
        pausedSince = nil
        print(String(format: "[vphone] Guest resumed after %.1f s", seconds))
        NotificationCenter.default.post(name: Self.pauseDidChangeNotification, object: self)
        NotificationCenter.default.post(name: VPhoneMemoryDump.guestResumedNotification, object: nil)
    }

    /// `resume()` for a stop, restart or shutdown that needs the guest to
    /// answer: a pause or resume on its way, or a memory dump, is waited for
    /// first instead of refused. A dump is not cut short by the stop that
    /// follows: the guest cannot shut down while the core writer holds it.
    func resumeWhenSettled() async throws {
        if VPhoneMemoryDump.isSaving(self) {
            print("[vphone] Waiting for the memory dump to finish")
        }
        while isChangingPause || VPhoneMemoryDump.isSaving(self) {
            try await Task.sleep(for: .milliseconds(100))
        }
        try await resume()
    }

    /// `pause` and `resume` as the control socket reports them.
    var pauseStatus: [String: Any] {
        var status: [String: Any] = ["paused": isPaused]
        if let pausedSince {
            status["paused_seconds"] = VPhoneMemoryDump.tenths(Date().timeIntervalSince(pausedSince))
        }
        return status
    }

    static func describe(_ plan: VPhoneNetworkPlan) -> String {
        var parts = switch plan.attachment {
        case .none: ["none"]
        case .sharedNAT: ["nat"]
        case let .bridged(interface): ["bridged(\(interface))"]
        case let .tunnel(configuration):
            ["tunnel(\(configuration.guestAddress)/\(configuration.prefixLength) via \(configuration.hostAddress))"]
        }
        if let mac = plan.macAddress {
            parts.append("mac \(mac)")
        }
        if case .manual = plan.guestIPv4 {
            parts.append("guest \(plan.guestIPv4!)")
        }
        if !plan.portForwards.isEmpty {
            parts.append("forwards \(plan.portForwards.map(\.description).joined(separator: ", "))")
        }
        if let name = plan.localHostName {
            parts.append("mdns \(name).local")
        }
        return parts.joined(separator: "  ")
    }

    static func describe(_ attachment: VZNetworkDeviceAttachment?) -> String {
        switch attachment {
        case nil: "none"
        case is VZNATNetworkDeviceAttachment: "nat"
        case let bridged as VZBridgedNetworkDeviceAttachment: "bridged(\(bridged.interface.identifier))"
        case is VZFileHandleNetworkDeviceAttachment: "tunnel"
        case let other?: String(describing: type(of: other))
        }
    }

    // MARK: - Start

    @MainActor
    func start(forceDFU: Bool) async throws {
        // Start draining before the VM touches the NIC, or the guest's first
        // DHCP request is sent into a socket nobody is reading.
        userspaceNetwork?.start()

        switch backend {
        case .pv3:
            guard let vz = virtualMachine else { throw PauseError.notRunning }
            let opts = VZMacOSVirtualMachineStartOptions()
            Dynamic(opts)._setForceDFU(forceDFU)
            Dynamic(opts)._setStopInIBootStage1(false)
            Dynamic(opts)._setStopInIBootStage2(false)
            print("[vphone] Starting\(forceDFU ? " DFU" : "")...")
            nonisolated(unsafe) let vm = vz
            try await vm.start(options: opts)
            if forceDFU {
                print("[vphone] VM started in DFU mode - connect with irecovery")
            } else {
                print("[vphone] VM started - booting normally")
            }

            // The port the debug stub listens on, also when the system assigned it.
            if let port = VPhoneGuestDebugStub.port(of: vm) {
                print("[vphone] Kernel GDB debug stub listening on tcp://127.0.0.1:\(port)")
            }

        case .hypervisor:
            guard let hv = hypervisorBackend else { throw PauseError.notRunning }
            print("[vphone] Starting\(forceDFU ? " DFU" : "") (Full-SIP Hypervisor)...")
            try hv.start()
            if forceDFU {
                print("[vphone] VM started in DFU mode - \(VPhoneHypervisorBootPlanner.usbSocketEnvironmentVariable)=\(hv.usbSocketPath)")
            } else {
                print("[vphone] VM started - booting normally")
            }
            if FileManager.default.fileExists(atPath: hv.usbmuxdSocketPath) {
                let assignment = VPhoneHypervisorBootPlanner.usbmuxdEnvironmentAssignment(
                    in: URL(fileURLWithPath: hv.usbmuxdSocketPath).deletingLastPathComponent(),
                )
                print("[vphone] Full-SIP usbmuxd: \(assignment)")
            }
            if let port = hv.gdbDebugPort {
                print("[vphone] Kernel GDB debug stub listening on tcp://127.0.0.1:\(port)")
            }
        }
    }

    // MARK: - Delegate & Exit Handling

    nonisolated func setControlSocketPath(_ path: String?) {
        controlSocketPath.withLock { $0 = path }
    }

    nonisolated func setHypervisorRebootHandler(_ handler: (@Sendable () -> Void)?) {
        hypervisorRebootHandler.withLock { $0 = handler }
    }

    private nonisolated func unlinkControlSocket() {
        let path = controlSocketPath.withLock { path -> String? in
            defer { path = nil }
            return path
        }
        if let path {
            _ = unlink(path)
        }
    }

    private nonisolated func handleHypervisorExit(code: Int32, reason: String?) {
        guard !suppressExitCallback.withLock({ $0 }) else { return }
        if code == 0, reason == "reboot", let handler = hypervisorRebootHandler.withLock({ $0 }) {
            print("[vphone] Guest requested reboot (PSCI_SYSTEM_RESET); restarting Hypervisor session...")
            handler()
            return
        }
        unlinkControlSocket()
        finishShaderCache()
        if code == 0 {
            print("[vphone] Guest stopped\(reason.map { " (\($0))" } ?? "")")
            exit(EXIT_SUCCESS)
        } else {
            print("[vphone] Stopped with error (code \(code))\(reason.map { ": \($0)" } ?? "")")
            exit(EXIT_FAILURE)
        }
    }

    nonisolated func guestDidStop(_: VZVirtualMachine) {
        unlinkControlSocket()
        finishShaderCache()
        print("[vphone] Guest stopped")
        exit(EXIT_SUCCESS)
    }

    nonisolated func virtualMachine(_: VZVirtualMachine, didStopWithError error: Error) {
        unlinkControlSocket()
        finishShaderCache()
        print("[vphone] Stopped with error: \(error)")
        exit(EXIT_FAILURE)
    }

    private nonisolated func finishShaderCache(releaseLock: Bool = false) {
        guard let shaderCache else { return }
        do { try shaderCache.checkpoint() }
        catch { print("[vphone] Cannot save shader cache: \(error)") }
        if releaseLock {
            shaderCache.close()
        }
    }

    nonisolated func virtualMachine(
        _: VZVirtualMachine,
        networkDevice _: VZNetworkDevice,
        attachmentWasDisconnectedWithError error: Error,
    ) {
        print("[vphone] Network error: \(error)")
    }
}
