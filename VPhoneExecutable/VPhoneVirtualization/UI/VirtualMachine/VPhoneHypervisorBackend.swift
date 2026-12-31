import AppKit
import CoreGraphics
import Darwin
import Foundation
import os
import QuartzCore
import VPhoneCoreKit
import VPhoneHypervisorEmbed

// MARK: - Hypervisor Backend

/// Narrow Swift wrapper around `vphone_hv_session_t` from `libvphone_hv.a`.
///
/// Owns the C session lifecycle and translates between `VPhoneVirtualMachine`'s
/// shared host services / AppKit UI and the Full-SIP `Hypervisor.framework` VMM.
final class VPhoneHypervisorBackend: @unchecked Sendable {
    enum BackendError: LocalizedError, CustomStringConvertible {
        case createFailed(String)
        case startFailed(Int32)
        case pauseFailed(Int32)
        case resumeFailed(Int32)
        case networkLinkFailed(Int32)
        case networkBackendFailed(Int32)
        case usbIPFailed(String)
        case balloonConfigureFailed(Int32)
        case balloonDisabled
        case sessionDestroyed

        var errorDescription: String? {
            switch self {
            case let .createFailed(detail):
                "Could not initialize Hypervisor session: \(detail)"
            case let .startFailed(code):
                "Could not start Hypervisor session (error \(code))."
            case let .pauseFailed(code):
                "Could not pause Hypervisor guest (error \(code))."
            case let .resumeFailed(code):
                "Could not resume Hypervisor guest (error \(code))."
            case let .networkLinkFailed(code):
                "Could not update Hypervisor network link state (error \(code))."
            case let .networkBackendFailed(code):
                "Could not switch the Hypervisor network backend (error \(code))."
            case let .usbIPFailed(message):
                "Could not offer the guest's USB device: \(message)."
            case let .balloonConfigureFailed(code):
                "Could not configure Hypervisor memory balloon (error \(code))."
            case .balloonDisabled:
                "VirtIO memory balloon is disabled for this Hypervisor session."
            case .sessionDestroyed:
                "The Hypervisor session has already been destroyed."
            }
        }

        var description: String { errorDescription ?? "Hypervisor backend error" }
    }

    struct BalloonSnapshot: Sendable {
        let currentMB: UInt64
        let targetMB: UInt64
        let minMB: UInt64
        let inflatedPages: UInt64
        let reclaimed16K: UInt64
        let autoMode: Bool
    }

    private final class ExitContext: @unchecked Sendable {
        let handler: @Sendable (Int32, String?) -> Void
        init(_ handler: @escaping @Sendable (Int32, String?) -> Void) {
            self.handler = handler
        }
    }

    /// Tier-4 session options prepared from the VM bundle and manifest.
    ///
    /// Keeping these fields grouped here allows wiring Track 1/Track 2's
    /// `vphone_hv_config_t` additions (`disable_balloon`, `disable_keyboard`, `dfu_mode`,
    /// `usb_sock`, `usbmuxd_sock`, `rom_path`) in `applyTier4Config(_:to:own:)` in 5 lines.
    struct Tier4SessionPlan: Sendable {
        let disableBalloon: Bool
        let disableKeyboard: Bool
        let acPowerOnly: Bool
        let dfuMode: Bool
        let enablePhysRW: Bool
        let usbSocketPath: String
        let usbmuxdSocketPath: String
        let romPath: String?
    }

    let controlSocketPath: String
    let cameraSocketPath: String
    let usbSocketPath: String
    let usbmuxdSocketPath: String
    let isBalloonEnabled: Bool
    let isACPowerOnly: Bool
    let isDFU: Bool
    let hasRemoteDisk: Bool

    var hasNetworkDevice: Bool {
        lifecycleLock.withLock { $0.hasNetworkDevice }
    }

    private struct SessionHandle: @unchecked Sendable {
        let raw: OpaquePointer
    }

    private struct LifecycleState: @unchecked Sendable {
        var session: SessionHandle?
        var hasNetworkDevice = false
        var stopped = false
        var destroyed = false
    }

    private let memoryMB: UInt64
    private var ownedCStrings: [UnsafeMutablePointer<CChar>]
    private var exitContext: Unmanaged<ExitContext>?
    private let lifecycleLock: OSAllocatedUnfairLock<LifecycleState>

    private static let cExitCallback: vphone_hv_exit_cb = { code, reasonPtr, rawCtx in
        guard let rawCtx else { return }
        let ctx = Unmanaged<ExitContext>.fromOpaque(rawCtx).takeUnretainedValue()
        let reason = reasonPtr.map { String(cString: $0) }
        ctx.handler(code, reason)
    }

    init(
        options: VPhoneVirtualMachine.Options,
        manifest: VPhoneVirtualMachineManifest,
        netFD: Int32?,
        macAddress: String?,
        hostLink: VPhoneNetworkPlan.HostLink? = nil,
        ecid: UInt64,
        controlSockPath: String,
        cameraSockPath: String,
        usbSockPath: String,
        usbmuxdSockPath: String,
        balloonEnabled: Bool,
        balloonFloorBytes: UInt64,
        shaderCachePath: String? = nil,
        headless: Bool,
        onExit: @escaping @Sendable (Int32, String?) -> Void,
    ) throws {
        controlSocketPath = controlSockPath
        cameraSocketPath = cameraSockPath
        usbSocketPath = usbSockPath
        usbmuxdSocketPath = usbmuxdSockPath
        isBalloonEnabled = balloonEnabled
        isACPowerOnly = !options.hasInternalBattery
        isDFU = options.isDFU
        hasRemoteDisk = options.disk.isRemote
        memoryMB = options.memorySize / (1024 * 1024)

        let bundleURL = options.configURL.deletingLastPathComponent()
        let bundle = VPhoneBundle(url: bundleURL, manifest: manifest)
        let fwDir = VPhoneHypervisorBootPlanner.stagedFirmwareDirectory(for: bundle)
        if options.disk.isRemote {
            // A snapshot restore below empties hv-fw, which here is not ours.
            guard !options.isDFU, options.snapshotLoadDir == nil else {
                throw BackendError.createFailed("DFU boots and warm snapshots need a local disk image")
            }
        }
        if !options.isDFU && options.snapshotLoadDir == nil {
            try VPhoneHypervisorBootPlanner.stageFirmwareIfNeeded(for: bundle)
        } else if options.snapshotLoadDir != nil {
            try? FileManager.default.createDirectory(at: fwDir, withIntermediateDirectories: true)
        }

        let resolvedBootROM = VPhoneHypervisorBootPlanner.resolveOpenAVB(for: bundle)
        let resolvedSEPRom = VPhoneHypervisorBootPlanner.resolveOpenSEP(for: bundle)

        let tier4Plan = Tier4SessionPlan(
            disableBalloon: !balloonEnabled,
            disableKeyboard: !manifest.usesHardwareKeyboard,
            acPowerOnly: !options.hasInternalBattery,
            dfuMode: options.isDFU,
            enablePhysRW: options.enablePhysRW,
            usbSocketPath: usbSockPath,
            usbmuxdSocketPath: usbmuxdSockPath,
            romPath: resolvedBootROM?.path,
        )

        var cStrings: [UnsafeMutablePointer<CChar>] = []
        func own(_ string: String?) -> UnsafePointer<CChar>? {
            guard let string, !string.isEmpty, let duped = strdup(string) else { return nil }
            cStrings.append(duped)
            return UnsafePointer(duped)
        }

        let contextBox = Unmanaged.passRetained(ExitContext(onExit))

        // Duplicate the guest network FD so VPhoneUserspaceNetwork and
        // vphone_hv_session never race to close the same descriptor.
        // vphone_hv_session_create synchronously duplicates it into VirtIO-net,
        // so close our temporary duplicate once creation finishes.
        var sessionNetFD: Int32 = -1
        if let netFD, netFD >= 0 {
            let duped = fcntl(netFD, F_DUPFD_CLOEXEC, 0)
            if duped >= 0 {
                sessionNetFD = duped
            }
        }
        let initialHasNetworkDevice = sessionNetFD >= 0
        defer {
            if sessionNetFD >= 0 {
                _ = Darwin.close(sessionNetFD)
            }
        }

        var cfg = vphone_hv_config_t()
        cfg.fw_dir = own(fwDir.path)
        switch options.disk {
        case let .image(url):
            cfg.disk_path = own(url.path)
        case let .remote(disk):
            cfg.disk_path = own(disk.url)
            cfg.disk_io.reconnect_timeout_s = disk.reconnectTimeoutSeconds
            cfg.disk_io.cache_path = own(disk.cacheFile.path)
            cfg.disk_io.cache_mb = disk.cacheMegabytes
            cfg.disk_io.volume_epoch = own(disk.epoch)
        }
        cfg.nvram_path = own(options.nvramURL.path)
        cfg.sep_rom_path = own(resolvedSEPRom?.path)
        cfg.sep_storage_path = own(options.sepStorageURL.path)
        cfg.vsock_control_sock = own(controlSockPath)
        cfg.vsock_camera_sock = own(cameraSockPath)
        cfg.mac_address = own(macAddress)
        cfg.boot_args = own(VPhoneHypervisorBootPlanner.bootArguments(for: bundle, isDFU: options.isDFU))
        cfg.ecid = ecid
        cfg.cpu_count = UInt32(max(1, min(options.cpuCount, 8)))
        cfg.memory_bytes = options.memorySize
        cfg.min_memory_bytes = balloonEnabled ? balloonFloorBytes : 0
        cfg.screen_width = UInt32(max(1, options.screenWidth))
        cfg.screen_height = UInt32(max(1, options.screenHeight))
        cfg.screen_ppi = UInt32(max(1, options.screenPPI))
        cfg.screen_scale = UInt32(max(1, Int(options.screenScale.rounded())))
        cfg.screen_refresh_hz = UInt32(max(1, options.screenRefreshRate))
        cfg.shader_cache_path = options.isDFU ? nil : own(shaderCachePath)
        let snapLoadCStr = options.snapshotLoadDir.flatMap { strdup($0) }
        defer { if let p = snapLoadCStr { free(p) } }
        cfg.snapshot_load_dir = snapLoadCStr.map { UnsafePointer($0) }
        cfg.net_fd = sessionNetFD
        if let hostLink, sessionNetFD >= 0 {
            cfg.host_link_port = hostLink.port
            cfg.host_link_mac_address = hostLink.macAddress.raw
            cfg.host_link_server_address = hostLink.serverAddress.raw
            cfg.host_link_prefix_length = UInt8(hostLink.prefixLength)
        }
        cfg.gdb_port = options.kernelDebugPort.map(Int32.init) ?? -1
        cfg.headless = headless
        cfg.enable_stdin_rx = options.headless && isatty(STDIN_FILENO) != 0
        cfg.on_exit = Self.cExitCallback
        cfg.on_exit_ctx = contextBox.toOpaque()
        Self.applyTier4Config(tier4Plan, to: &cfg, own: own)

        var errBuf = [CChar](repeating: 0, count: 512)
        let created = errBuf.withUnsafeMutableBufferPointer { buf in
            vphone_hv_session_create(&cfg, buf.baseAddress, buf.count)
        }
        guard let created else {
            contextBox.release()
            for ptr in cStrings { free(ptr) }
            let message = errBuf.withUnsafeBufferPointer { buf -> String in
                guard let base = buf.baseAddress else { return "unknown error" }
                return String(cString: base)
            }
            throw BackendError.createFailed(message.isEmpty ? "vphone_hv_session_create returned NULL" : message)
        }

        if options.snapshotLoadDir != nil {
            try? FileManager.default.removeItem(at: fwDir)
            try? FileManager.default.createDirectory(at: fwDir, withIntermediateDirectories: true)
        }

        lifecycleLock = OSAllocatedUnfairLock(
            initialState: LifecycleState(session: SessionHandle(raw: created), hasNetworkDevice: initialHasNetworkDevice),
        )
        ownedCStrings = cStrings
        exitContext = contextBox
    }

    deinit {
        destroy()
    }

    // MARK: - Tier-4 Config Bridge

    /// Applies Tier-4 session options onto `vphone_hv_config_t`.
    ///
    /// Keeps `min_memory_bytes == 0` and `disable_balloon == true` whenever the
    /// VirtIO balloon is excluded (tvOS, HomePod, HomeView, watchOS, visionOS,
    /// DFU, or unpatched kernels), and forwards the per-VM VirtualUSB / usbmuxd
    /// socket paths, DFU flag, and boot ROM path to `libvphone_hv.a`.
    private static func applyTier4Config(
        _ plan: Tier4SessionPlan,
        to cfg: inout vphone_hv_config_t,
        own: (String?) -> UnsafePointer<CChar>?,
    ) {
        if plan.disableBalloon {
            cfg.min_memory_bytes = 0
        }
        cfg.disable_balloon = plan.disableBalloon
        cfg.disable_keyboard = plan.disableKeyboard
        cfg.ac_power_only = plan.acPowerOnly
        cfg.dfu_mode = plan.dfuMode
        cfg.enable_phys_rw = plan.enablePhysRW
        cfg.usb_sock = own(plan.usbSocketPath)
        cfg.usbmuxd_sock = own(plan.usbmuxdSocketPath)
        cfg.rom_path = own(plan.romPath)
    }

    // MARK: - Lifecycle

    private var activeSession: OpaquePointer? {
        lifecycleLock.withLock { state -> SessionHandle? in
            state.destroyed ? nil : state.session
        }?.raw
    }

    func start() throws {
        guard let session = activeSession else { throw BackendError.sessionDestroyed }
        let rc = vphone_hv_session_start(session)
        guard rc == 0 else { throw BackendError.startFailed(rc) }
    }

    func stop() {
        let sessionToStop = lifecycleLock.withLock { state -> SessionHandle? in
            if state.stopped || state.destroyed { return nil }
            state.stopped = true
            return state.session
        }
        guard let sessionToStop else { return }
        vphone_hv_session_stop(sessionToStop.raw)
    }

    /// Stops and destroys the underlying C session immediately (idempotent),
    /// releasing the process-wide `g_active_session` slot so an in-process
    /// restart can create a fresh session without waiting for `deinit`.
    func destroy() {
        stop()
        let sessionToDestroy = lifecycleLock.withLock { state -> SessionHandle? in
            if state.destroyed { return nil }
            state.destroyed = true
            let s = state.session
            state.session = nil
            return s
        }
        guard let sessionToDestroy else { return }
        vphone_hv_session_destroy(sessionToDestroy.raw)
        exitContext?.release()
        exitContext = nil
        for ptr in ownedCStrings {
            free(ptr)
        }
        ownedCStrings.removeAll()
    }

    /// Flushes all persistent disks, sockets, and child processes right before
    /// immediate process termination (`_Exit`), skipping multi-GiB anonymous
    /// `munmap` / `hv_vm_unmap` teardown that the OS kernel reclaims on exit.
    func destroyForProcessExit() {
        stop()
        let sessionToDestroy = lifecycleLock.withLock { state -> SessionHandle? in
            if state.destroyed { return nil }
            state.destroyed = true
            let s = state.session
            state.session = nil
            return s
        }
        guard let sessionToDestroy else { return }
        vphone_hv_session_destroy_for_exit(sessionToDestroy.raw)
    }

    /// What `vphone-hv` exits with when a remote disk lacks writes the guest
    /// was told are done, as the standalone hypervisor does.
    static let lostDiskWritesExitCode: Int32 = 3

    /// Whether the last session's remote disk could not be written back. Known
    /// once `destroy` has returned; says so on the console.
    static func lostDiskWrites() -> Bool {
        let error = vphone_hv_last_disk_error()
        guard error != 0 else { return false }
        print("[vphone] DATA LOSS: the remote disk lacks the guest's last writes: \(String(cString: strerror(error)))")
        return true
    }

    var isRunning: Bool {
        guard let session = activeSession else { return false }
        return vphone_hv_session_is_running(session)
    }

    var isPaused: Bool {
        guard let session = activeSession else { return false }
        return vphone_hv_session_is_paused(session)
    }

    func snapshotSave(to path: String, overwrite: Bool = false, keepPausedForExit: Bool = false) throws {
        guard let session = activeSession else { throw BackendError.sessionDestroyed }
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc = path.withCString { cpath in
            vphone_hv_session_snapshot_save(session, cpath, overwrite, keepPausedForExit, &errBuf, errBuf.count)
        }
        if rc != 0 {
            let msg = String(decoding: errBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            throw BackendError.createFailed(msg.isEmpty ? "snapshotSave failed (\(rc))" : msg)
        }
    }

    func pause() throws {
        guard let session = activeSession else { throw BackendError.sessionDestroyed }
        let rc = vphone_hv_session_pause(session)
        guard rc == 0 else { throw BackendError.pauseFailed(rc) }
    }

    func resume() throws {
        guard let session = activeSession else { throw BackendError.sessionDestroyed }
        let rc = vphone_hv_session_resume(session)
        guard rc == 0 else { throw BackendError.resumeFailed(rc) }
    }

    // MARK: - Network

    var isNetworkLinkUp: Bool {
        guard let session = activeSession else { return false }
        return vphone_hv_session_get_net_link(session)
    }

    func setNetworkLink(up: Bool) throws {
        guard let session = activeSession else { throw BackendError.sessionDestroyed }
        let rc = vphone_hv_session_set_net_link(session, up)
        guard rc == 0 else { throw BackendError.networkLinkFailed(rc) }
    }

    /// The port on 127.0.0.1 the host link listens on, or nil while it listens
    /// on none: no host link, or another process had the port.
    var hostLinkPort: UInt16? {
        guard let session = activeSession else { return nil }
        let port = vphone_hv_session_host_link_port(session)
        return port == 0 ? nil : port
    }

    /// Points the guest's NIC at another datagram socket (or none, with nil)
    /// without detaching the device, so a running guest can change networks.
    /// With `hostLink` the NIC talks to the host link's switch, and the switch
    /// to `fd`, as at launch.
    func setNetworkBackend(fd: Int32?, hostLink: VPhoneNetworkPlan.HostLink?) throws {
        guard let session = activeSession else { throw BackendError.sessionDestroyed }
        vphone_hv_session_set_host_link(
            session,
            hostLink?.port ?? 0,
            hostLink?.macAddress.raw ?? 0,
            hostLink?.serverAddress.raw ?? 0,
            UInt8(hostLink?.prefixLength ?? 0),
        )
        let rc = vphone_hv_session_set_net_fd(session, fd ?? -1)
        guard rc == 0 else { throw BackendError.networkBackendFailed(rc) }
        lifecycleLock.withLock { $0.hasNetworkDevice = fd != nil }
    }

    // MARK: - USB/IP

    struct USBIPState {
        var isReady = false
        var isListening = false
        var isAttached = false
        var port: UInt16 = 0
    }

    var usbIPState: USBIPState {
        var state = USBIPState()
        guard let session = activeSession else { return state }
        vphone_hv_session_usb_ip_status(session, &state.isReady, &state.isListening, &state.isAttached, &state.port)
        return state
    }

    func startUSBIP() throws {
        guard let session = activeSession else { throw BackendError.sessionDestroyed }
        var message = [CChar](repeating: 0, count: 256)
        guard vphone_hv_session_usb_ip_start(session, &message, message.count) else {
            throw BackendError.usbIPFailed(String(cString: message))
        }
    }

    /// Returns at once; `usbIPState` shows when the client is gone.
    func stopUSBIP() {
        guard let session = activeSession else { return }
        vphone_hv_session_usb_ip_stop(session)
    }

    // MARK: - Power Source

    func setBattery(charge: Double, externalPower: Bool, isCharging: Bool) {
        guard let session = activeSession else { return }
        vphone_hv_session_set_battery(session, charge, externalPower, isCharging)
    }

    // MARK: - Balloon

    func balloonQuery() -> BalloonSnapshot {
        guard isBalloonEnabled, let session = activeSession else {
            return BalloonSnapshot(
                currentMB: memoryMB,
                targetMB: memoryMB,
                minMB: 0,
                inflatedPages: 0,
                reclaimed16K: 0,
                autoMode: false,
            )
        }
        var currentMB: UInt64 = 0
        var targetMB: UInt64 = 0
        var minMB: UInt64 = 0
        var inflatedPages: UInt64 = 0
        var reclaimed16K: UInt64 = 0
        var autoMode = false
        vphone_hv_session_balloon_query(
            session,
            &currentMB,
            &targetMB,
            &minMB,
            &inflatedPages,
            &reclaimed16K,
            &autoMode,
        )
        return BalloonSnapshot(
            currentMB: currentMB,
            targetMB: targetMB,
            minMB: minMB,
            inflatedPages: inflatedPages,
            reclaimed16K: reclaimed16K,
            autoMode: autoMode,
        )
    }

    func balloonConfigure(targetMB: Int64, minMB: Int64, auto: Int32) throws {
        guard isBalloonEnabled else {
            throw BackendError.balloonDisabled
        }
        guard let session = activeSession else { throw BackendError.sessionDestroyed }
        let rc = vphone_hv_session_balloon_configure(session, targetMB, minMB, auto)
        guard rc == 0 else { throw BackendError.balloonConfigureFailed(rc) }
    }

    // MARK: - Debug & Direct RAM Access

    var gdbDebugPort: Int? {
        guard let session = activeSession else { return nil }
        let port = vphone_hv_session_get_gdb_port(session)
        return port > 0 ? Int(port) : nil
    }

    /// Runs `body` with the port of the kernel debug stub. A VM started without
    /// `--kernel-debug-port` listens on none, so one is opened on a free port
    /// for as long as `body` runs. The guest must be paused throughout. The
    /// port is nil when no stub could be opened.
    func withDebugStubPort<T>(_ body: (Int?) throws -> T) rethrows -> T {
        if let port = gdbDebugPort { return try body(port) }
        guard let session = activeSession else { return try body(nil) }
        var port: Int32 = -1
        let stub = vphone_hv_session_open_debug_stub(session, &port)
        defer { vphone_hv_debug_stub_close(stub) }
        return try body(stub == nil ? nil : Int(port))
    }

    var ramView: (dramBase: UInt64, base: UnsafeRawPointer, size: UInt64)? {
        guard let session = activeSession else { return nil }
        var dramBase: UInt64 = 0
        var ptr: UnsafeRawPointer?
        var size: UInt64 = 0
        guard vphone_hv_session_get_ram_view(session, &dramBase, &ptr, &size),
              let ptr, size > 0
        else { return nil }
        return (dramBase, ptr, size)
    }

    // MARK: - Display & Input

    @MainActor
    func attachMetalLayer(_ layer: CAMetalLayer?) {
        guard let session = activeSession else { return }
        let raw = layer.map { Unmanaged.passUnretained($0).toOpaque() }
        vphone_hv_session_set_metal_layer(session, raw)
    }

    @MainActor
    func setUIVisible(_ visible: Bool) {
        guard let session = activeSession else { return }
        vphone_hv_session_set_ui_visible(session, visible)
    }

    @MainActor
    func presentExistingFrame() {
        guard let session = activeSession else { return }
        vphone_hv_session_present_existing_frame(session)
    }

    func captureDisplayCGImage() -> CGImage? {
        guard let session = activeSession else { return nil }
        return vphone_hv_session_copy_cgimage(session)?.takeRetainedValue()
    }

    var displaySize: (Int, Int) {
        guard let session = activeSession else { return (0, 0) }
        var w: UInt32 = 0
        var h: UInt32 = 0
        vphone_hv_session_get_display_size(session, &w, &h)
        return (Int(w), Int(h))
    }

    var frameCount: UInt64 {
        guard let session = activeSession else { return 0 }
        return vphone_hv_session_get_frame_count(session)
    }

    func sendTouch(absX: UInt16, absY: UInt16, down: Bool) {
        guard let session = activeSession else { return }
        vphone_hv_session_send_touch(session, absX, absY, down)
    }

    func sendKey(evdevCode: UInt16, down: Bool) {
        guard let session = activeSession else { return }
        vphone_hv_session_send_key(session, evdevCode, down)
    }
}
