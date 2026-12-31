import CoreGraphics
import Foundation
import os
import VPhoneCoreKit

/// Host VM controller: the Full-SIP Hypervisor session (`libvphone_hv.a`)
/// behind a single `@MainActor` facade.
@MainActor
class VPhoneVirtualMachine: NSObject {
    /// Fixed CPID of the vphone hardware. It is half of every guest's UDID:
    /// changing it changes the UDID of every existing machine.
    static let udidChipID: UInt32 = 0xFE01

    let hypervisorBackend: VPhoneHypervisorBackend
    /// Weak exit-callback bridge for the session, cleared on stop/restart.
    let exitForwarder: ExitForwarder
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
    let ecidHex: String
    /// The guest's UDID as CoreDevice lists it, from the ECID.
    let udid: String
    /// The config.plist this VM was launched from and saves its settings to.
    let configURL: URL
    /// The machine's name, its folder without the extension.
    let vmName: String
    /// Whether the session restores firmware over USB instead of booting iOS.
    let isDFU: Bool
    nonisolated let shaderCache: OSAllocatedUnfairLock<VPhoneShaderCache.Session?>
    /// Bound `vphone.sock` entry to unlink before exit handlers call `exit(_:)`,
    /// which bypasses `applicationWillTerminate`.
    nonisolated let controlSocket = OSAllocatedUnfairLock<VPhoneUnixSocket.BoundPath?>(initialState: nil)
    /// Suppresses process exit in the session exit callback during an intentional
    /// stop (e.g., rebuilding the VM for a hardware keyboard toggle).
    nonisolated let suppressExitCallback = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// Invoked when the guest triggers `PSCI_SYSTEM_RESET` (`reason == "reboot"`)
    /// during a normal boot (e.g. template setup boot, `fw ota`, or "Restart
    /// Guest"), restarting the session in-place instead of exiting the process.
    nonisolated let hypervisorRebootHandler = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    /// The in-process network carrying the guest's NIC. Held because the
    /// sockets live only as long as this reference does.
    var userspaceNetwork: VPhoneUserspaceNetwork?
    var bridgedNetwork: VPhoneBridgedNetwork?
    lazy var networkConditioner = userspaceNetwork.map { VPhoneNetworkConditioner($0) }
    /// How the manifest's network was realized: attachment, MAC, the address
    /// vphoned should hold the guest to, and the ports forwarded into it.
    private(set) var networkPlan: VPhoneNetworkPlan?
    /// The network the guest has now, switched from the menu while it runs.
    private(set) var networkMode: VPhoneVirtualMachineManifest.NetworkConfig.NetworkMode
    /// The active network configuration running in the VM, kept separately from
    /// disk so rollback restores the live network even if `config.plist` changed.
    private(set) var currentNetworkConfig: VPhoneVirtualMachineManifest.NetworkConfig
    /// Whether a warm-snapshot load needs a NIC carrier bounce once vCPUs start
    /// so the guest renews DHCP for the newly acquired lease.
    let needsSnapshotNetworkLinkBounce: Bool
    /// Guards against overlapping async network mode switches.
    private(set) var isSwitchingNetworkMode = false
    /// Guest OS family for this VM (drives balloon & power-source eligibility).
    let guestFamily: VPhoneGuestDevice.Family
    /// Whether this guest presents an internal battery (`false` on Apple TV,
    /// HomePod, and HomeView mains appliances).
    let hasInternalBattery: Bool
    /// Whether this guest supports Low Power Mode synchronization via `vphoned`.
    let supportsLowPowerModeSync: Bool
    /// Whether this guest OS family is eligible for the VirtIO memory balloon
    /// (`iPhone` and `iPad` only; excluded on `tvOS`, `HomePod`, `HomeView`,
    /// `watchOS`, and `visionOS`).
    let balloonEligibleForGuestFamily: Bool
    /// Whether `PatchReceipt.plist` confirmed `kernel-cfw-virtio_balloon` (and
    /// the guest family allows the balloon).
    let balloonSupported: Bool
    /// Host memory pressure monitor for balloon telemetry.
    var hostPressureSource: DispatchSourceMemoryPressure?
    var hostPressure: VPhoneVirtioMemoryBalloonDevice.HostPressureLevel = .normal
    /// Paused with `pause()`, from the menu, `vphone.sock` or `vm pause`. A
    /// memory dump's own short pause does not count. True from the moment
    /// `pause()` is called.
    var isPaused = false

    static let snapshotLeaseFileName = "leased-ipv4.txt"

    static func writeSnapshotLease(_ address: VPhoneIPv4Address?, toSnapshotDirectory path: String) {
        let url = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(snapshotLeaseFileName)
        guard (try? VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: url)) != nil else { return }
        if let address {
            try? "\(address)\n".write(to: url, atomically: true, encoding: .utf8)
            try? VPhoneHostFilePermissions.makeAccessible(at: url)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func readSnapshotLease(fromSnapshotDirectory path: String) -> VPhoneIPv4Address? {
        let url = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(snapshotLeaseFileName)
        guard (try? VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: url)) == true,
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }
        return VPhoneIPv4Address(dotted: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @MainActor
    func snapshotSave(to path: String, overwrite: Bool = false, keepPausedForExit: Bool = false) async throws {
        guard !isChangingPause else { throw PauseError.busy }
        try VPhoneMemoryDump.beginSaving(self)
        defer { VPhoneMemoryDump.endSaving(self) }
        let backend = hypervisorBackend
        let wasPaused = isPaused
        let leasedAddress = userspaceNetwork?.configuration.guestAddress
        try await Task.detached(priority: .userInitiated) {
            try backend.snapshotSave(to: path, overwrite: overwrite, keepPausedForExit: keepPausedForExit)
        }.value
        Self.writeSnapshotLease(leasedAddress, toSnapshotDirectory: path)
        if !wasPaused && !keepPausedForExit {
            NotificationCenter.default.post(name: VPhoneMemoryDump.guestResumedNotification, object: nil)
        }
    }
    /// When `pause()` last stopped the guest, for the log line at the resume.
    var pausedSince: Date?
    /// A pause or resume is on its way through the session.
    var isChangingPause = false
    /// Run by `pause()` while the guest still answers: lets go of keys and
    /// buttons held through vphoned, whose release would be refused while
    /// paused and leave them held in the guest after the resume.
    var releasesHeldInputBeforePause: (@MainActor () async -> Void)?

    struct Options {
        var configURL: URL
        var nvramURL: URL
        var disk: VPhoneMachineDisk
        var cpuCount: Int = 8
        var memorySize: UInt64 = 8 * 1024 * 1024 * 1024
        var minimumMemorySize: UInt64?
        var sepStorageURL: URL
        var screenWidth: Int = 1290
        var screenHeight: Int = 2796
        var screenPPI: Int = 460
        var screenScale: Double = 3.0
        var screenRefreshRate: Int = 60
        var kernelDebugPort: Int?
        var isDFU = false
        var headless = false
        var snapshotLoadDir: String? = nil
        var enabledFeatures: [VPhoneMachineFeature] = []
        var guestFamily: VPhoneGuestDevice.Family = .iPhone
        /// The device the window draws around the guest's screen.
        var guestDevice: VPhoneGuestDevice? = nil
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

        var enablePhysRW: Bool {
            !isDFU && enabledFeatures.contains(.phyrw)
        }

        /// Single source of truth for VirtIO memory balloon eligibility: iOS
        /// and iPadOS only (excluded on tvOS, HomePod, HomeView, watchOS, and
        /// visionOS).
        var supportsVirtioMemoryBalloon: Bool {
            guestFamily.supportsVirtioMemoryBalloon && !usesTVOS && !isWatchGuest && !isVisionOSGuest
        }

        var hasInternalBattery: Bool {
            guestFamily.hasInternalBattery && !usesTVOS
        }

        var supportsLowPowerModeSync: Bool {
            guestFamily.supportsLowPowerModeSync && !usesTVOS && !isWatchGuest && !isVisionOSGuest
        }
    }

    struct DeviceIdentity {
        let ecid: UInt64
        let cpidHex: String
        let ecidHex: String
        let udid: String
    }

    /// Weak bridge populated after `super.init()` so C exit callbacks reach `self`
    /// without retaining `VPhoneVirtualMachine` through `hypervisorBackend`.
    final class ExitForwarder: @unchecked Sendable {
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

        let bundleURL = options.configURL.deletingLastPathComponent()
        var manifest = try VPhoneVirtualMachineManifest.load(from: options.configURL)
        configURL = options.configURL
        vmName = bundleURL.deletingPathExtension().lastPathComponent
        isDFU = options.isDFU
        networkMode = manifest.networkConfig.mode

        // A machine created for Apple's boot ROMs gets the bundled OpenAVB and
        // OpenSEP beside them. Best effort: the boot resolves the bundle's own
        // copies when this machine folder cannot take them. Only the folder's
        // own config.plist is rewritten, never a manifest passed from elsewhere.
        if options.configURL.lastPathComponent == "config.plist" {
            do {
                manifest = try VPhoneBundleOperations.adoptBundledROMs(in: VPhoneBundle(url: bundleURL, manifest: manifest)).manifest
            } catch {
                print("[vphone] Could not record the bundled OpenAVB and OpenSEP in this machine: \(error). Booting them from the bundle.")
                manifest = try VPhoneVirtualMachineManifest.load(from: options.configURL)
            }
        }

        // With a remote disk the identity is recorded in MachineState first,
        // and nothing below is left to generate.
        if options.disk.isRemote {
            manifest = try VPhoneMachineIdentity.settle(VPhoneBundle(url: bundleURL, manifest: manifest)).manifest
        }

        // --- MAC: generated once, then kept, like the machine identifier ---
        // A fixed MAC keeps the guest on one DHCP lease and is what a custom
        // NAT network reserves its address for. It is created even in mode
        // none, because the NIC stays attached and the mode can switch while
        // the VM is running.
        if manifest.networkConfig.macAddress.isEmpty {
            let mac = VPhoneMACAddress.randomLocallyAdministered()
            manifest = manifest.updating(networkConfig: manifest.networkConfig.with(macAddress: mac.description))
            try manifest.write(to: options.configURL)
            try VPhoneHostFilePermissions.makeAccessible(at: options.configURL)
            print("[vphone] Created MAC address \(mac) -> saved to config.plist")
        }
        currentNetworkConfig = manifest.networkConfig

        unlocksAtStartup = manifest.unlocksScreenAtStartup
        syncsHostLocation = manifest.sharesHostLocation
        holdsDeveloperTunnel = manifest.keepsDeveloperTunnelOpen
        usesHardwareBluetooth = manifest.usesHardwareBluetooth
        capturesBluetooth = manifest.capturesBluetooth
        cameraSources = manifest.cameraSources ?? []
        usesHardwareKeyboard = manifest.usesHardwareKeyboard
        guestFamily = options.guestFamily
        hasInternalBattery = options.hasInternalBattery
        supportsLowPowerModeSync = options.supportsLowPowerModeSync
        balloonEligibleForGuestFamily = options.supportsVirtioMemoryBalloon

        if let kernelDebugPort = options.kernelDebugPort {
            guard (6000 ... 65535).contains(kernelDebugPort) else {
                throw VPhoneVirtualMachineError.invalidKernelDebugPort(kernelDebugPort)
            }
        }

        // The ECID lives in config.plist as a binary plist `{ECID}`, the
        // format machines created by earlier releases also use.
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
        let preparedShaderCache = Self.prepareIdentityArtifacts(identity: identity, machineDirectory: bundleURL)
        shaderCache = OSAllocatedUnfairLock(initialState: preparedShaderCache)

        // DFU / Restore OS communicates over VirtualUSB / usbmuxd rather than
        // VirtIO-net, so skip userspace networking in DFU mode to avoid binding
        // host port forwards or spawning network worker threads during restore.
        var guestNetFD: Int32 = -1
        var bounceLinkAfterSnapshotLoad = false
        let snapshotLoadDir = options.snapshotLoadDir.flatMap { $0.isEmpty ? nil : $0 }
        let savedSnapshotLease = snapshotLoadDir.flatMap(Self.readSnapshotLease(fromSnapshotDirectory:))
        if options.isDFU {
            networkPlan = nil
            userspaceNetwork = nil
            print("[vphone] Network: disabled (DFU mode)")
        } else {
            let plan = try VPhoneNetworking.plan(
                manifest.networkConfig,
                vmName: vmName,
                vmID: identity.udid,
            )
            networkPlan = plan

            if case let .bridged(interface) = plan.attachment {
                try Self.startBridgedRelay(
                    interface: interface,
                    machineDirectory: options.configURL.deletingLastPathComponent(),
                )
                let network = try VPhoneBridgedNetwork(
                    relaySocket: VPhoneVmnetRelay.socketURL(
                        forMachineDirectory: options.configURL.deletingLastPathComponent(),
                    ),
                    guestFileDescriptorOut: &guestNetFD,
                )
                bridgedNetwork = network
                userspaceNetwork = nil
                print("[vphone] Network: \(Self.describe(plan)) (bridged \(interface))")
            } else if var userspaceCfg = try VPhoneNetworking.userspaceConfiguration(
                for: manifest.networkConfig,
                vmName: vmName,
                vmID: identity.udid,
            ) {
                if snapshotLoadDir != nil,
                   !userspaceCfg.hasFixedAddress,
                   let savedSnapshotLease,
                   userspaceCfg.subnet.isAssignable(savedSnapshotLease),
                   savedSnapshotLease != userspaceCfg.hostAddress
                {
                    userspaceCfg.guestAddress = savedSnapshotLease
                }
                let network = try VPhoneUserspaceNetwork(
                    configuration: userspaceCfg,
                    guestFileDescriptorOut: &guestNetFD,
                )
                userspaceNetwork = network
                if snapshotLoadDir != nil, !userspaceCfg.hasFixedAddress {
                    bounceLinkAfterSnapshotLoad = savedSnapshotLease == nil
                        || network.configuration.guestAddress != savedSnapshotLease
                }
                let description = Self.describe(plan, leasedGuestAddress: network.configuration.guestAddress)
                let leasedNote = (!userspaceCfg.hasFixedAddress && plan.attachment == .sharedNAT)
                    ? "  lease \(network.configuration.guestAddress)/\(network.configuration.prefixLength)"
                    : ""
                print("[vphone] Network: \(description)\(leasedNote) (userspace net-fd)")
            } else {
                userspaceNetwork = nil
                print("[vphone] Network: \(Self.describe(plan))")
            }
        }
        needsSnapshotNetworkLinkBounce = bounceLinkAfterSnapshotLoad

        let balloonActive = Self.isBalloonActive(options: options, bundleURL: bundleURL)
        let balloonFloorBytes: UInt64 = balloonActive ? (options.minimumMemorySize ?? 0) : 0
        if balloonActive {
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

        let forwarder = ExitForwarder()
        hypervisorBackend = try VPhoneHypervisorBackend(
            options: options,
            manifest: manifest,
            netFD: guestNetFD >= 0 ? guestNetFD : nil,
            // The NIC keeps the saved address even in mode none, so a switch
            // to NAT or tunnel at runtime presents the same MAC to the guest.
            macAddress: networkPlan?.macAddress?.description
                ?? (manifest.networkConfig.macAddress.isEmpty ? nil : manifest.networkConfig.macAddress),
            hostLink: networkPlan?.hostLink,
            ecid: ecidValue,
            controlSockPath: VPhoneHypervisorBootPlanner.vsockSocketURL(in: bundleURL).path,
            cameraSockPath: VPhoneHypervisorBootPlanner.cameraSocketURL(in: bundleURL).path,
            usbSockPath: VPhoneHypervisorBootPlanner.usbSocketURL(in: bundleURL).path,
            usbmuxdSockPath: VPhoneHypervisorBootPlanner.usbmuxdSocketURL(in: bundleURL).path,
            balloonEnabled: balloonActive,
            balloonFloorBytes: balloonFloorBytes,
            shaderCachePath: options.isDFU ? nil : preparedShaderCache?.workingURL.path,
            headless: options.headless,
            onExit: { code, reason in
                if let owner = forwarder.get() {
                    owner.handleHypervisorExit(code: code, reason: reason)
                }
            },
        )

        memorySize = options.memorySize
        cpuCount = max(1, min(options.cpuCount, 8))
        exitForwarder = forwarder
        balloonSupported = balloonActive
        super.init()
        forwarder.set(self)
        print("[vphone] Hypervisor session initialized")
    }

    // MARK: - Guest Access

    /// Guest VSOCK transport (port 1339 control, port 1338 camera).
    var guestTransport: VPhoneGuestTransport {
        VPhoneGuestTransport(portSockets: [
            1339: hypervisorBackend.controlSocketPath,
            1338: hypervisorBackend.cameraSocketPath,
        ])
    }

    /// Current guest framebuffer dimensions in pixels, when available.
    var displayPixelSize: CGSize? {
        let (w, h) = hypervisorBackend.displaySize
        return (w > 0 && h > 0) ? CGSize(width: w, height: h) : nil
    }

    /// Captures a lossless host-side frame of the guest display.
    func captureDisplayImage() async -> CGImage? {
        hypervisorBackend.captureDisplayCGImage()
    }

    /// Monotonic count of frames presented by the guest display.
    var displayFrameCount: UInt64 {
        hypervisorBackend.frameCount
    }

    /// Maps guest physical RAM for physical or process memory dumps: the
    /// session's `vm->ram`, read in-process.
    func mapPhysicalMemory() async throws -> VPhoneGuestPhysicalMemory {
        let hv = hypervisorBackend
        guard let view = hv.ramView else {
            throw VPhoneGuestPhysicalMemory.Failure.noGuestMemory
        }
        return VPhoneGuestPhysicalMemory.mapDirect(
            dramBase: view.dramBase,
            base: view.base,
            size: view.size,
            ownerKeepAlive: hv,
        )
    }

    /// Runs `body` while the guest is paused so memory reads see one consistent
    /// snapshot, then resumes if the guest was running before.
    func withGuestPaused<T: Sendable>(
        _ body: @escaping @Sendable (_ debugStubPort: Int?) throws -> T,
    ) async throws -> (value: T, pausedSeconds: Double, resumeFailure: String?) {
        let hv = hypervisorBackend
        guard hv.isRunning else {
            throw VPhoneMemoryDump.Failure.notRunning
        }
        let wasRunning = !hv.isPaused
        if wasRunning {
            try await Task.detached(priority: .userInitiated) { try hv.pause() }.value
        }
        let started = Date()
        let result = await Task.detached(priority: .userInitiated) { Result { try hv.withDebugStubPort(body) } }.value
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

    // MARK: - Bundle Files & Identity

    /// Cancel host devices before another VM takes over or the process terminates.
    func stopHostDevices() {
        stopBalloonMonitoring()
        userspaceNetwork?.stop()
        userspaceNetwork = nil
        bridgedNetwork?.stop()
        bridgedNetwork = nil
        exitForwarder.clear()
        hypervisorRebootHandler.withLock { $0 = nil }
        suppressExitCallback.withLock { $0 = true }
        // Destroy the Hypervisor session (and PGDevice) before snapshotting
        // and releasing the shader-cache lock so GPU tasks flush first.
        hypervisorBackend.destroy()
        finishShaderCache(releaseLock: true)
    }

    /// Stops the session intentionally without triggering the process-exit
    /// callback (used when rebuilding the VM for a hardware keyboard toggle).
    func stopForRestart() {
        suppressExitCallback.withLock { $0 = true }
        exitForwarder.clear()
        hypervisorRebootHandler.withLock { $0 = nil }
        hypervisorBackend.stop()
    }

    /// Every file below is opened, created or overwritten by this process,
    /// which does not refuse a symbolic link. A bundle can come from someone
    /// else's export, so an entry that exists must be a regular file in the
    /// bundle itself. A missing NVRAM or SEP storage is fine, because it is
    /// created; a missing disk is not.
    static func checkBundleFiles(_ options: Options) throws {
        guard try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: options.configURL) else {
            throw VPhoneManifestError.loadFailed(path: options.configURL.path)
        }
        if case let .image(image) = options.disk {
            guard try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: image) else {
                throw VPhoneVirtualMachineError.diskNotFound(image.path)
            }
        }
        for url in [options.nvramURL, options.sepStorageURL] {
            try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: url)
        }
    }

    static func makeDeviceIdentity(ecid: UInt64) -> DeviceIdentity {
        let cpidHex = String(format: "%08X", udidChipID)
        let ecidHex = String(format: "%016llX", ecid)
        let udid = "\(cpidHex)-\(ecidHex)"
        return DeviceIdentity(ecid: ecid, cpidHex: cpidHex, ecidHex: ecidHex, udid: udid)
    }

    static func readECIDFromMachineIdentifierData(_ data: Data) -> UInt64? {
        VPhoneMachineIdentity.ecid(from: data)
    }

    static func encodeMachineIdentifierData(ecid: UInt64) throws -> Data {
        try VPhoneMachineIdentity.machineIdentifier(ecid: ecid)
    }

    static func prepareIdentityArtifacts(
        identity: DeviceIdentity,
        machineDirectory: URL,
    ) -> VPhoneShaderCache.Session? {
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

    static func writeUDIDPrediction(identity: DeviceIdentity, to outputURL: URL) throws {
        let content = """
        UDID=\(identity.udid)
        CPID=0x\(identity.cpidHex)
        ECID=0x\(identity.ecidHex)
        MACHINE_IDENTIFIER=config.plist
        """
        try content.write(to: outputURL, atomically: true, encoding: .utf8)
    }

    // MARK: - Network

    enum NetworkControlError: LocalizedError, CustomStringConvertible {
        case noNetworkDevice
        case networkUnavailableInDFU
        case networkSwitchInProgress

        var description: String {
            switch self {
            case .noNetworkDevice:
                "This VM has no active network device."
            case .networkUnavailableInDFU:
                "The network cannot be switched while the VM restores firmware in DFU mode."
            case .networkSwitchInProgress:
                "A network mode switch is already in progress."
            }
        }

        var errorDescription: String? { description }
    }

    /// The in-process userspace network when the guest has a NIC.
    var tunnelNetwork: VPhoneUserspaceNetwork? {
        userspaceNetwork
    }

    /// The NIC as it is now, for `vphone.sock`'s `network` command.
    var networkStatus: [String: Any] {
        var status: [String: Any] = [:]
        status["mode"] = networkMode.rawValue
        if let plan = networkPlan {
            status["configured"] = Self.describe(plan, leasedGuestAddress: userspaceNetwork?.configuration.guestAddress)
            status["mac"] = plan.macAddress?.description ?? currentNetworkConfig.macAddress
            status["guest_ipv4"] = plan.guestIPv4?.description ?? ""
            status["reaches_peers"] = plan.reachesPeers
            if let leased = userspaceNetwork?.configuration.guestAddress {
                status["leased_ipv4"] = leased.description
            }
            status["forwards"] = plan.portForwards.map(\.description)
            status["local_host_name"] = plan.localHostName.map { "\($0).local" } ?? ""
        }
        guard hypervisorBackend.hasNetworkDevice else {
            status["device"] = false
            return status
        }
        status["device"] = true
        status["conditioner"] = networkConditioner?.status
        status["link"] = hypervisorBackend.isNetworkLinkUp ? "up" : "down"
        status["attachment"] = "tunnel"
        return status
    }

    /// Unplug or replug the guest's cable without stopping it. Neither is
    /// saved: the next launch reads config.plist again.
    func setNetworkLink(up: Bool) throws {
        guard !isSwitchingNetworkMode else {
            throw NetworkControlError.networkSwitchInProgress
        }
        guard hypervisorBackend.hasNetworkDevice else {
            throw NetworkControlError.noNetworkDevice
        }
        try hypervisorBackend.setNetworkLink(up: up)
        if !up { userspaceNetwork?.clearPendingFrames() }
        print("[vphone] Network link \(up ? "up" : "down")")
    }

    /// Switches the running guest's network to `config`: the NIC stays, the
    /// backend socket behind it is replaced, and the conditioner's settings
    /// follow the new network. The caller saves the configuration and points
    /// vphoned and the port forwards at the returned plan.
    @discardableResult
    func applyNetworkConfiguration(_ config: VPhoneVirtualMachineManifest.NetworkConfig) async throws -> VPhoneNetworkPlan {
        guard !isDFU else { throw NetworkControlError.networkUnavailableInDFU }
        guard !isSwitchingNetworkMode else { throw NetworkControlError.networkSwitchInProgress }
        isSwitchingNetworkMode = true
        defer { isSwitchingNetworkMode = false }

        let plan = try VPhoneNetworking.plan(config, vmName: vmName, vmID: udid)
        let oldUserspace = userspaceNetwork
        let oldBridged = bridgedNetwork
        let wasLinkUp = hypervisorBackend.isNetworkLinkUp
        var newUserspace: VPhoneUserspaceNetwork?
        var newBridged: VPhoneBridgedNetwork?
        var guestFD: Int32?
        do {
            if case let .bridged(interface) = plan.attachment {
                try Self.startBridgedRelay(
                    interface: interface,
                    machineDirectory: configURL.deletingLastPathComponent(),
                )
                var fd: Int32 = -1
                let network = try VPhoneBridgedNetwork(
                    relaySocket: VPhoneVmnetRelay.socketURL(forMachineDirectory: configURL.deletingLastPathComponent()),
                    guestFileDescriptorOut: &fd,
                )
                network.start()
                newBridged = network
                guestFD = fd
            } else if let userspace = try VPhoneNetworking.userspaceConfiguration(
                for: config,
                vmName: vmName,
                vmID: udid,
            ) {
                var fd: Int32 = -1
                let network = try VPhoneUserspaceNetwork(
                    configuration: userspace,
                    replacing: oldUserspace,
                    guestFileDescriptorOut: &fd,
                )
                // `start()` may resolve a SOCKS5 proxy host with a 5 s deadline;
                // keep it off `@MainActor` so the UI and control server stay responsive.
                await Task.detached(priority: .userInitiated) {
                    network.start()
                }.value
                newUserspace = network
                guestFD = fd
            }
        } catch {
            newUserspace?.stop()
            newBridged?.stop()
            throw error
        }

        let createdConditioner = newUserspace != nil && networkConditioner == nil
        if let newUserspace {
            if let conditioner = networkConditioner {
                conditioner.retarget(newUserspace)
            } else {
                networkConditioner = VPhoneNetworkConditioner(newUserspace)
            }
        } else {
            networkConditioner?.retarget(nil)
        }
        do {
            let hadBackend = oldUserspace != nil || oldBridged != nil
            if hadBackend, guestFD != nil, wasLinkUp {
                // Bounce the carrier so the guest observes the backend change,
                // drops stale sockets, and renews DHCP if its settings changed.
                try hypervisorBackend.setNetworkLink(up: false)
                try hypervisorBackend.setNetworkBackend(fd: guestFD, hostLink: plan.hostLink)
                try? await Task.sleep(for: .milliseconds(150))
                try hypervisorBackend.setNetworkLink(up: true)
            } else {
                try hypervisorBackend.setNetworkBackend(fd: guestFD, hostLink: plan.hostLink)
                try hypervisorBackend.setNetworkLink(up: guestFD != nil)
            }
        } catch {
            // Nothing may be left half switched: restore the old backend before
            // stopping the failed replacement, unless the VM was torn down while
            // we suspended.
            if userspaceNetwork === oldUserspace, bridgedNetwork === oldBridged {
                try? hypervisorBackend.setNetworkBackend(
                    fd: oldUserspace?.guestSocketFileDescriptor ?? oldBridged?.guestSocketFileDescriptor,
                    hostLink: networkPlan?.hostLink,
                )
                try? hypervisorBackend.setNetworkLink(up: (oldUserspace != nil || oldBridged != nil) && wasLinkUp)
            }
            newUserspace?.stop()
            newBridged?.stop()
            if createdConditioner {
                networkConditioner = nil
            } else {
                networkConditioner?.retarget(userspaceNetwork)
            }
            throw error
        }
        userspaceNetwork = newUserspace
        bridgedNetwork = newBridged
        networkPlan = plan
        networkMode = config.mode
        currentNetworkConfig = config
        VPhoneUserspaceNetwork.completeReplacement(old: oldUserspace, new: newUserspace)
        if oldBridged !== newBridged {
            oldBridged?.stop()
        }
        let description = Self.describe(plan, leasedGuestAddress: newUserspace?.configuration.guestAddress)
        let leasedNote = newUserspace.flatMap { net in
            (net.configuration.hasFixedAddress || plan.attachment != .sharedNAT)
                ? nil
                : "  lease \(net.configuration.guestAddress)/\(net.configuration.prefixLength)"
        } ?? ""
        print("[vphone] Network: \(description)\(leasedNote)")
        return plan
    }

    private static func startBridgedRelay(interface: String, machineDirectory: URL) throws {
        let socket = VPhoneVmnetRelay.socketURL(forMachineDirectory: machineDirectory)
        if VPhoneVmnetRelay.isListening(socket) { return }
        try VPhoneLaunchpadBridgedRelay.start(
            machineDirectory: machineDirectory,
            interface: interface,
        )
        let relay = URL(fileURLWithPath: CommandLine.arguments[0])
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()
            .appendingPathComponent("vphone-vmnet-relay")
        try VPhoneVmnetRelay.ensureRunning(
            interface: interface,
            machineDirectory: machineDirectory,
            relayExecutable: relay,
        )
    }

}
