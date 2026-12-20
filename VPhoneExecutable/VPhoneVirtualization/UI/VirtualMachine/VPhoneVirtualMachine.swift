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
    private let exitForwarder: ExitForwarder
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
    private nonisolated let shaderCache: VPhoneShaderCache.Session?
    /// Bound `vphone.sock` path to unlink before exit handlers call `exit(_:)`,
    /// which bypasses `applicationWillTerminate`.
    private nonisolated let controlSocketPath = OSAllocatedUnfairLock<String?>(initialState: nil)
    /// Suppresses process exit in the session exit callback during an intentional
    /// stop (e.g., rebuilding the VM for a hardware keyboard toggle).
    private nonisolated let suppressExitCallback = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// Invoked when the guest triggers `PSCI_SYSTEM_RESET` (`reason == "reboot"`)
    /// during a normal boot (e.g. template setup boot, `fw ota`, or "Restart
    /// Guest"), restarting the session in-place instead of exiting the process.
    private nonisolated let hypervisorRebootHandler = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    /// The in-process network carrying the guest's NIC. Held because the
    /// sockets live only as long as this reference does.
    private var userspaceNetwork: VPhoneUserspaceNetwork?
    lazy var networkConditioner = userspaceNetwork.map { VPhoneNetworkConditioner($0) }
    /// How the manifest's network was realized: attachment, MAC, the address
    /// vphoned should hold the guest to, and the ports forwarded into it.
    private(set) var networkPlan: VPhoneNetworkPlan?
    /// Guest OS family for this VM (drives balloon & power-source eligibility).
    private let guestFamily: VPhoneGuestDevice.Family
    /// Whether this guest presents an internal battery (`false` on Apple TV,
    /// HomePod, and HomeView mains appliances).
    let hasInternalBattery: Bool
    /// Whether this guest supports Low Power Mode synchronization via `vphoned`.
    let supportsLowPowerModeSync: Bool
    /// Whether this guest OS family is eligible for the VirtIO memory balloon
    /// (`iPhone` and `iPad` only; excluded on `tvOS`, `HomePod`, `HomeView`,
    /// `watchOS`, and `visionOS`).
    private let balloonEligibleForGuestFamily: Bool
    /// Whether `PatchReceipt.plist` confirmed `kernel-cfw-virtio_balloon` (and
    /// the guest family allows the balloon).
    private let balloonSupported: Bool
    /// Host memory pressure monitor for balloon telemetry.
    private var hostPressureSource: DispatchSourceMemoryPressure?
    private var hostPressure: VPhoneVirtioMemoryBalloonDevice.HostPressureLevel = .normal
    /// Paused with `pause()`, from the menu, `vphone.sock` or `vm pause`. A
    /// memory dump's own short pause does not count. True from the moment
    /// `pause()` is called.
    private(set) var isPaused = false

    @MainActor
    func snapshotSave(to path: String, overwrite: Bool = false, keepPausedForExit: Bool = false) async throws {
        guard !isChangingPause else { throw PauseError.busy }
        try VPhoneMemoryDump.beginSaving(self)
        defer { VPhoneMemoryDump.endSaving(self) }
        let backend = hypervisorBackend
        let wasPaused = isPaused
        try await Task.detached(priority: .userInitiated) {
            try backend.snapshotSave(to: path, overwrite: overwrite, keepPausedForExit: keepPausedForExit)
        }.value
        if !wasPaused && !keepPausedForExit {
            NotificationCenter.default.post(name: VPhoneMemoryDump.guestResumedNotification, object: nil)
        }
    }
    /// When `pause()` last stopped the guest, for the log line at the resume.
    private var pausedSince: Date?
    /// A pause or resume is on its way through the session.
    private var isChangingPause = false
    /// Run by `pause()` while the guest still answers: lets go of keys and
    /// buttons held through vphoned, whose release would be refused while
    /// paused and leave them held in the guest after the resume.
    var releasesHeldInputBeforePause: (@MainActor () async -> Void)?

    struct Options {
        var configURL: URL
        var nvramURL: URL
        var diskURL: URL
        var cpuCount: Int = 8
        var memorySize: UInt64 = 8 * 1024 * 1024 * 1024
        var minimumMemorySize: UInt64?
        var sepStorageURL: URL
        var screenWidth: Int = 1290
        var screenHeight: Int = 2796
        var screenPPI: Int = 460
        var screenScale: Double = 3.0
        var kernelDebugPort: Int?
        var isDFU = false
        var headless = false
        var snapshotLoadDir: String? = nil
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

        let bundleURL = options.configURL.deletingLastPathComponent()
        var manifest = try VPhoneVirtualMachineManifest.load(from: options.configURL)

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
        shaderCache = Self.prepareIdentityArtifacts(identity: identity, machineDirectory: bundleURL)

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
            macAddress: networkPlan?.macAddress?.description,
            ecid: ecidValue,
            controlSockPath: VPhoneHypervisorBootPlanner.vsockSocketURL(in: bundleURL).path,
            cameraSockPath: VPhoneHypervisorBootPlanner.cameraSocketURL(in: bundleURL).path,
            usbSockPath: VPhoneHypervisorBootPlanner.usbSocketURL(in: bundleURL).path,
            usbmuxdSockPath: VPhoneHypervisorBootPlanner.usbmuxdSocketURL(in: bundleURL).path,
            balloonEnabled: balloonActive,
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

    /// Loopback TCP port of the kernel GDB debug stub, if active.
    var gdbDebugPort: Int? {
        hypervisorBackend.gdbDebugPort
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
        _ body: @escaping @Sendable () throws -> T,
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

    // MARK: - Bundle Files & Identity

    /// Cancel host devices before another VM takes over or the process terminates.
    func stopHostDevices() {
        stopBalloonMonitoring()
        finishShaderCache(releaseLock: true)
        userspaceNetwork?.stop()
        userspaceNetwork = nil
        exitForwarder.clear()
        hypervisorRebootHandler.withLock { $0 = nil }
        suppressExitCallback.withLock { $0 = true }
        hypervisorBackend.destroy()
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
    private static func checkBundleFiles(_ options: Options) throws {
        guard try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: options.configURL) else {
            throw VPhoneManifestError.loadFailed(path: options.configURL.path)
        }
        guard try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: options.diskURL) else {
            throw VPhoneVirtualMachineError.diskNotFound(options.diskURL.path)
        }
        for url in [options.nvramURL, options.sepStorageURL] {
            try VPhoneVirtualMachineManifest.requireRegularFileIfPresent(at: url)
        }
    }

    private static func makeDeviceIdentity(ecid: UInt64) -> DeviceIdentity {
        let cpidHex = String(format: "%08X", udidChipID)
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

    private static func prepareIdentityArtifacts(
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

    private static func writeUDIDPrediction(identity: DeviceIdentity, to outputURL: URL) throws {
        let content = """
        UDID=\(identity.udid)
        CPID=0x\(identity.cpidHex)
        ECID=0x\(identity.ecidHex)
        MACHINE_IDENTIFIER=config.plist
        """
        try content.write(to: outputURL, atomically: true, encoding: .utf8)
    }

    // MARK: - Network

    enum NetworkControlError: Error, CustomStringConvertible {
        case noNetworkDevice

        var description: String {
            "This VM has no network device (network mode none)."
        }
    }

    /// The in-process userspace network when the guest has a NIC.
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
        guard hypervisorBackend.hasNetworkDevice else {
            throw NetworkControlError.noNetworkDevice
        }
        try hypervisorBackend.setNetworkLink(up: up)
        if !up { userspaceNetwork?.clearPendingFrames() }
        print("[vphone] Network link \(up ? "up" : "down")")
    }

    // MARK: - Memory Balloon

    /// VirtIO memory balloon activation rule.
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

    func startBalloonMonitoring() {
        guard balloonSupported, hostPressureSource == nil else { return }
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
            if self.hostPressure != level {
                self.hostPressure = level
                print("[balloon] Host memory pressure -> \(level.rawValue)")
            }
        }
        source.activate()
        hostPressureSource = source
    }

    func stopBalloonMonitoring() {
        hostPressureSource?.cancel()
        hostPressureSource = nil
    }

    var balloonStatus: [String: Any] {
        if balloonSupported {
            let hv = hypervisorBackend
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
                "host_pressure": hostPressure.rawValue,
            ]
            if snap.minMB > 0 {
                dict["min_mb"] = Int(snap.minMB)
            }
            return dict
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
        reclaimNow _: Bool,
    ) async throws -> [String: Any] {
        guard balloonEligibleForGuestFamily else {
            throw BalloonUnavailableError.unsupportedGuestFamily(guestFamily)
        }
        guard balloonSupported else {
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
        try hypervisorBackend.balloonConfigure(targetMB: resolvedTarget, minMB: resolvedMin, auto: resolvedAuto)
        return balloonStatus
    }

    // MARK: - Battery

    /// Update the synthetic battery charge and power state at runtime.
    func setBattery(charge: Double, externalPower: Bool, isCharging: Bool) {
        guard hasInternalBattery else { return }
        hypervisorBackend.setBattery(
            charge: charge,
            externalPower: externalPower,
            isCharging: externalPower && isCharging,
        )
    }

    /// Update the synthetic battery charge and connectivity tag at runtime.
    /// - Parameters:
    ///   - charge: Battery percentage (0.0–100.0).
    ///   - connectivity: 1 = charging, 2 = unplugged, 3 = plugged in (not charging).
    ///   - isCharging: Explicit charging flag override when known.
    func setBattery(charge: Double, connectivity: Int, isCharging: Bool? = nil) {
        let externalPower = connectivity == 1 || connectivity == 3
        let defaultCharging = connectivity == 1 && charge < 100.0
        setBattery(
            charge: charge,
            externalPower: externalPower,
            isCharging: isCharging ?? defaultCharging,
        )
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

    private var canPauseSession: Bool {
        hypervisorBackend.isRunning && !hypervisorBackend.isPaused
    }

    /// Stops every vCPU and the guest's devices; nothing in the guest runs
    /// until `resume()`. Its clocks stand still too, so no watchdog sees the
    /// time go by. Pausing a paused guest does nothing.
    func pause() async throws {
        // Checked first: `isPaused` is already set while a pause is on its way.
        guard !isChangingPause else { throw PauseError.busy }
        guard !isPaused else { return }
        guard !VPhoneMemoryDump.isSaving(self) else { throw PauseError.memoryDump }
        guard canPauseSession else { throw PauseError.notRunning }
        isChangingPause = true
        defer { isChangingPause = false }
        await releasesHeldInputBeforePause?()
        guard canPauseSession else { throw PauseError.notRunning }
        // Guest requests are refused from here, before the vCPUs stop: one
        // sent in between would wait out the whole pause.
        isPaused = true
        NotificationCenter.default.post(name: Self.pauseDidChangeNotification, object: self)
        do {
            let hv = hypervisorBackend
            try await Task.detached(priority: .userInitiated) { try hv.pause() }.value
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
        let hv = hypervisorBackend
        try await Task.detached(priority: .userInitiated) { try hv.resume() }.value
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
    /// follows: the guest cannot shut down while the dump holds it paused.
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

    // MARK: - Start

    @MainActor
    func start(forceDFU: Bool) async throws {
        // Start draining before the VM touches the NIC, or the guest's first
        // DHCP request is sent into a socket nobody is reading.
        userspaceNetwork?.start()

        let hv = hypervisorBackend
        print("[vphone] Starting\(forceDFU ? " DFU" : "")...")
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

    // MARK: - Exit Handling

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

    /// A guest that stops by itself (PSCI SYSTEM_OFF) ends the process in
    /// `handleHypervisorExit` without destroying the session, and destroying it
    /// is what unlinks the vsock listener sockets. Left behind by a VM that ran
    /// under sudo (`vm create`'s first boot), a 0755 root socket refuses this
    /// user's `connect` with EACCES, which the launch gate takes for a VM still
    /// running (`VPhoneBundleActivity.controlSocketIsLive`).
    private nonisolated func unlinkGuestSockets() {
        _ = unlink(hypervisorBackend.controlSocketPath)
        _ = unlink(hypervisorBackend.cameraSocketPath)
        _ = unlink(hypervisorBackend.usbSocketPath)
        _ = unlink(hypervisorBackend.usbmuxdSocketPath)
    }

    private nonisolated func handleHypervisorExit(code: Int32, reason: String?) {
        guard !suppressExitCallback.withLock({ $0 }) else { return }
        if code == 0, reason == "reboot", let handler = hypervisorRebootHandler.withLock({ $0 }) {
            print("[vphone] Guest requested reboot (PSCI_SYSTEM_RESET); restarting Hypervisor session...")
            handler()
            return
        }
        unlinkControlSocket()
        unlinkGuestSockets()
        finishShaderCache()
        if code == 0 {
            print("[vphone] Guest stopped\(reason.map { " (\($0))" } ?? "")")
            exit(EXIT_SUCCESS)
        } else {
            print("[vphone] Stopped with error (code \(code))\(reason.map { ": \($0)" } ?? "")")
            exit(EXIT_FAILURE)
        }
    }

    private nonisolated func finishShaderCache(releaseLock: Bool = false) {
        guard let shaderCache else { return }
        do { try shaderCache.checkpoint() }
        catch { print("[vphone] Cannot save shader cache: \(error)") }
        if releaseLock {
            shaderCache.close()
        }
    }
}
