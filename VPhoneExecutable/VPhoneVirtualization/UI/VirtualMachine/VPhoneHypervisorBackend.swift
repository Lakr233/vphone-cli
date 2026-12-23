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
    /// `vphone_hv_config_t` additions (`disable_balloon`, `dfu_mode`, `usb_sock`,
    /// `usbmuxd_sock`, `rom_path`) in `applyTier4Config(_:to:own:)` in 5 lines.
    struct Tier4SessionPlan: Sendable {
        let disableBalloon: Bool
        let acPowerOnly: Bool
        let dfuMode: Bool
        let usbSocketPath: String
        let usbmuxdSocketPath: String
        let romPath: String?
    }

    let controlSocketPath: String
    let cameraSocketPath: String
    let usbSocketPath: String
    let usbmuxdSocketPath: String
    let hasNetworkDevice: Bool
    let isBalloonEnabled: Bool
    let isACPowerOnly: Bool
    let isDFU: Bool
    let hasRemoteDisk: Bool

    private struct SessionHandle: @unchecked Sendable {
        let raw: OpaquePointer
    }

    private struct LifecycleState: @unchecked Sendable {
        var session: SessionHandle?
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
        ecid: UInt64,
        controlSockPath: String,
        cameraSockPath: String,
        usbSockPath: String,
        usbmuxdSockPath: String,
        balloonEnabled: Bool,
        balloonFloorBytes: UInt64,
        headless: Bool,
        onExit: @escaping @Sendable (Int32, String?) -> Void,
    ) throws {
        controlSocketPath = controlSockPath
        cameraSocketPath = cameraSockPath
        usbSocketPath = usbSockPath
        usbmuxdSocketPath = usbmuxdSockPath
        hasNetworkDevice = (netFD ?? -1) >= 0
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
            acPowerOnly: !options.hasInternalBattery,
            dfuMode: options.isDFU,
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
        var sessionNetFD: Int32 = -1
        if let netFD, netFD >= 0 {
            let duped = dup(netFD)
            if duped >= 0 {
                _ = fcntl(duped, F_SETFD, fcntl(duped, F_GETFD, 0) | FD_CLOEXEC)
                sessionNetFD = duped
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
        cfg.boot_args = nil
        cfg.ecid = ecid
        cfg.cpu_count = UInt32(max(1, min(options.cpuCount, 8)))
        cfg.memory_bytes = options.memorySize
        cfg.min_memory_bytes = balloonEnabled ? balloonFloorBytes : 0
        cfg.screen_width = UInt32(max(1, options.screenWidth))
        cfg.screen_height = UInt32(max(1, options.screenHeight))
        cfg.screen_ppi = UInt32(max(1, options.screenPPI))
        cfg.screen_scale = UInt32(max(1, Int(options.screenScale.rounded())))
        let snapLoadCStr = options.snapshotLoadDir.flatMap { strdup($0) }
        defer { if let p = snapLoadCStr { free(p) } }
        cfg.snapshot_load_dir = snapLoadCStr.map { UnsafePointer($0) }
        cfg.net_fd = sessionNetFD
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
            if sessionNetFD >= 0 {
                _ = Darwin.close(sessionNetFD)
            }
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

        lifecycleLock = OSAllocatedUnfairLock(initialState: LifecycleState(session: SessionHandle(raw: created)))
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
        cfg.ac_power_only = plan.acPowerOnly
        cfg.dfu_mode = plan.dfuMode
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

    // MARK: - Keycode Mapping

    /// Maps a macOS virtual keycode (`kVK_*`) to a Linux evdev keycode (`KEY_*`).
    static func evdevCode(forMacVirtualKeyCode vk: UInt16) -> UInt16? {
        switch vk {
        case 0x00: 30  // A
        case 0x01: 31  // S
        case 0x02: 32  // D
        case 0x03: 33  // F
        case 0x04: 35  // H
        case 0x05: 34  // G
        case 0x06: 44  // Z
        case 0x07: 45  // X
        case 0x08: 46  // C
        case 0x09: 47  // V
        case 0x0A: 86  // ISO Section -> KEY_102ND
        case 0x0B: 48  // B
        case 0x0C: 16  // Q
        case 0x0D: 17  // W
        case 0x0E: 18  // E
        case 0x0F: 19  // R
        case 0x10: 21  // Y
        case 0x11: 20  // T
        case 0x12: 2   // 1
        case 0x13: 3   // 2
        case 0x14: 4   // 3
        case 0x15: 5   // 4
        case 0x16: 7   // 6
        case 0x17: 6   // 5
        case 0x18: 13  // =
        case 0x19: 10  // 9
        case 0x1A: 8   // 7
        case 0x1B: 12  // -
        case 0x1C: 9   // 8
        case 0x1D: 11  // 0
        case 0x1E: 27  // ]
        case 0x1F: 24  // O
        case 0x20: 22  // U
        case 0x21: 26  // [
        case 0x22: 23  // I
        case 0x23: 25  // P
        case 0x24: 28  // Return -> KEY_ENTER
        case 0x25: 38  // L
        case 0x26: 36  // J
        case 0x27: 40  // '
        case 0x28: 37  // K
        case 0x29: 39  // ;
        case 0x2A: 43  // \
        case 0x2B: 51  // ,
        case 0x2C: 53  // /
        case 0x2D: 49  // N
        case 0x2E: 50  // M
        case 0x2F: 52  // .
        case 0x30: 15  // Tab
        case 0x31: 57  // Space
        case 0x32: 41  // `
        case 0x33: 14  // Delete -> KEY_BACKSPACE
        case 0x35: 1   // Escape
        case 0x36: 126 // Right Command -> KEY_RIGHTMETA
        case 0x37: 125 // Left Command -> KEY_LEFTMETA
        case 0x38: 42  // Left Shift
        case 0x39: 58  // CapsLock
        case 0x3A: 56  // Left Option -> KEY_LEFTALT
        case 0x3B: 29  // Left Control
        case 0x3C: 54  // Right Shift
        case 0x3D: 100 // Right Option -> KEY_RIGHTALT
        case 0x3E: 97  // Right Control
        case 0x41: 83  // KP .
        case 0x43: 55  // KP *
        case 0x45: 78  // KP +
        case 0x47: 69  // KP Clear -> KEY_NUMLOCK
        case 0x48: 115 // Volume Up
        case 0x49: 114 // Volume Down
        case 0x4A: 113 // Mute
        case 0x4B: 98  // KP /
        case 0x4C: 96  // KP Enter
        case 0x4E: 74  // KP -
        case 0x51: 117 // KP =
        case 0x52: 82  // KP 0
        case 0x53: 79  // KP 1
        case 0x54: 80  // KP 2
        case 0x55: 81  // KP 3
        case 0x56: 75  // KP 4
        case 0x57: 76  // KP 5
        case 0x58: 77  // KP 6
        case 0x59: 71  // KP 7
        case 0x5B: 72  // KP 8
        case 0x5C: 73  // KP 9
        case 0x60: 63  // F5
        case 0x61: 64  // F6
        case 0x62: 65  // F7
        case 0x63: 61  // F3
        case 0x64: 66  // F8
        case 0x65: 67  // F9
        case 0x67: 87  // F11
        case 0x6D: 68  // F10
        case 0x6F: 88  // F12
        case 0x72: 110 // Help / Insert
        case 0x73: 102 // Home
        case 0x74: 104 // PageUp
        case 0x75: 111 // Forward Delete
        case 0x76: 62  // F4
        case 0x77: 107 // End
        case 0x78: 60  // F2
        case 0x79: 109 // PageDown
        case 0x7A: 59  // F1
        case 0x7B: 105 // Left
        case 0x7C: 106 // Right
        case 0x7D: 108 // Down
        case 0x7E: 103 // Up
        default: nil
        }
    }
}
