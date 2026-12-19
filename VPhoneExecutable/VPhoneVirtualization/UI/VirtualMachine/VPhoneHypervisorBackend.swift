import AppKit
import CoreGraphics
import Darwin
import Foundation
import os
import QuartzCore
import VPhoneCoreKit
import VPhoneHypervisorEmbed

// MARK: - Hypervisor C ABI Hooks

/// Function table bridging `VPhoneVirtualMachineKit` to `libvphone_hv.a`
/// (`VPhoneHypervisor/vphone_hv_embed.h`).
///
/// Keeping the C symbols in a hook table populated by `vphone-hv`'s `main.swift`
/// lets `VPhoneVirtualMachineKit` contain 100% of the shared Hypervisor backend
/// logic without forcing `vphone-vm` (PV=3) to link `libvphone_hv.a` or
/// `Hypervisor.framework`.
public struct VPhoneHypervisorHooks: @unchecked Sendable {
    public typealias Session = OpaquePointer

    public let sessionCreate: @convention(c) (UnsafePointer<vphone_hv_config_t>?, UnsafeMutablePointer<CChar>?, Int) -> Session?
    public let sessionStart: @convention(c) (Session?) -> Int32
    public let sessionStop: @convention(c) (Session?) -> Void
    public let sessionDestroy: @convention(c) (Session?) -> Void
    public let sessionIsRunning: @convention(c) (Session?) -> Bool
    public let sessionPause: @convention(c) (Session?) -> Int32
    public let sessionResume: @convention(c) (Session?) -> Int32
    public let sessionIsPaused: @convention(c) (Session?) -> Bool
    public let sessionSetNetLink: @convention(c) (Session?, Bool) -> Int32
    public let sessionGetNetLink: @convention(c) (Session?) -> Bool
    public let sessionBalloonQuery: @convention(c) (
        Session?,
        UnsafeMutablePointer<UInt64>?,
        UnsafeMutablePointer<UInt64>?,
        UnsafeMutablePointer<UInt64>?,
        UnsafeMutablePointer<UInt64>?,
        UnsafeMutablePointer<UInt64>?,
        UnsafeMutablePointer<Bool>?,
    ) -> Void
    public let sessionBalloonConfigure: @convention(c) (Session?, Int64, Int64, Int32) -> Int32
    public let sessionGetGdbPort: @convention(c) (Session?) -> Int32
    public let sessionGetRamView: @convention(c) (
        Session?,
        UnsafeMutablePointer<UInt64>?,
        UnsafeMutablePointer<UnsafeRawPointer?>?,
        UnsafeMutablePointer<UInt64>?,
    ) -> Bool
    public let sessionSetMetalLayer: @convention(c) (Session?, UnsafeMutableRawPointer?) -> Void
    public let sessionSetUIVisible: @convention(c) (Session?, Bool) -> Void
    public let sessionPresentExistingFrame: @convention(c) (Session?) -> Void
    public let sessionCopyCGImage: @convention(c) (Session?) -> Unmanaged<CGImage>?
    public let sessionGetDisplaySize: @convention(c) (Session?, UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?) -> Void
    public let sessionGetFrameCount: @convention(c) (Session?) -> UInt64
    public let sessionSendTouch: @convention(c) (Session?, UInt16, UInt16, Bool) -> Void
    public let sessionSendKey: @convention(c) (Session?, UInt16, Bool) -> Void

    public init(
        sessionCreate: @escaping @convention(c) (UnsafePointer<vphone_hv_config_t>?, UnsafeMutablePointer<CChar>?, Int) -> Session?,
        sessionStart: @escaping @convention(c) (Session?) -> Int32,
        sessionStop: @escaping @convention(c) (Session?) -> Void,
        sessionDestroy: @escaping @convention(c) (Session?) -> Void,
        sessionIsRunning: @escaping @convention(c) (Session?) -> Bool,
        sessionPause: @escaping @convention(c) (Session?) -> Int32,
        sessionResume: @escaping @convention(c) (Session?) -> Int32,
        sessionIsPaused: @escaping @convention(c) (Session?) -> Bool,
        sessionSetNetLink: @escaping @convention(c) (Session?, Bool) -> Int32,
        sessionGetNetLink: @escaping @convention(c) (Session?) -> Bool,
        sessionBalloonQuery: @escaping @convention(c) (
            Session?,
            UnsafeMutablePointer<UInt64>?,
            UnsafeMutablePointer<UInt64>?,
            UnsafeMutablePointer<UInt64>?,
            UnsafeMutablePointer<UInt64>?,
            UnsafeMutablePointer<UInt64>?,
            UnsafeMutablePointer<Bool>?,
        ) -> Void,
        sessionBalloonConfigure: @escaping @convention(c) (Session?, Int64, Int64, Int32) -> Int32,
        sessionGetGdbPort: @escaping @convention(c) (Session?) -> Int32,
        sessionGetRamView: @escaping @convention(c) (
            Session?,
            UnsafeMutablePointer<UInt64>?,
            UnsafeMutablePointer<UnsafeRawPointer?>?,
            UnsafeMutablePointer<UInt64>?,
        ) -> Bool,
        sessionSetMetalLayer: @escaping @convention(c) (Session?, UnsafeMutableRawPointer?) -> Void,
        sessionSetUIVisible: @escaping @convention(c) (Session?, Bool) -> Void,
        sessionPresentExistingFrame: @escaping @convention(c) (Session?) -> Void,
        sessionCopyCGImage: @escaping @convention(c) (Session?) -> Unmanaged<CGImage>?,
        sessionGetDisplaySize: @escaping @convention(c) (Session?, UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?) -> Void,
        sessionGetFrameCount: @escaping @convention(c) (Session?) -> UInt64,
        sessionSendTouch: @escaping @convention(c) (Session?, UInt16, UInt16, Bool) -> Void,
        sessionSendKey: @escaping @convention(c) (Session?, UInt16, Bool) -> Void,
    ) {
        self.sessionCreate = sessionCreate
        self.sessionStart = sessionStart
        self.sessionStop = sessionStop
        self.sessionDestroy = sessionDestroy
        self.sessionIsRunning = sessionIsRunning
        self.sessionPause = sessionPause
        self.sessionResume = sessionResume
        self.sessionIsPaused = sessionIsPaused
        self.sessionSetNetLink = sessionSetNetLink
        self.sessionGetNetLink = sessionGetNetLink
        self.sessionBalloonQuery = sessionBalloonQuery
        self.sessionBalloonConfigure = sessionBalloonConfigure
        self.sessionGetGdbPort = sessionGetGdbPort
        self.sessionGetRamView = sessionGetRamView
        self.sessionSetMetalLayer = sessionSetMetalLayer
        self.sessionSetUIVisible = sessionSetUIVisible
        self.sessionPresentExistingFrame = sessionPresentExistingFrame
        self.sessionCopyCGImage = sessionCopyCGImage
        self.sessionGetDisplaySize = sessionGetDisplaySize
        self.sessionGetFrameCount = sessionGetFrameCount
        self.sessionSendTouch = sessionSendTouch
        self.sessionSendKey = sessionSendKey
    }
}

// MARK: - Hypervisor Backend

/// Narrow Swift wrapper around `vphone_hv_session_t` from `libvphone_hv.a`.
///
/// Owns the C session lifecycle and translates between `VPhoneVirtualMachine`'s
/// shared host services / AppKit UI and the Full-SIP `Hypervisor.framework` VMM.
final class VPhoneHypervisorBackend: @unchecked Sendable {
    enum BackendError: LocalizedError, CustomStringConvertible {
        case hooksUnavailable
        case createFailed(String)
        case startFailed(Int32)
        case pauseFailed(Int32)
        case resumeFailed(Int32)
        case networkLinkFailed(Int32)
        case balloonConfigureFailed(Int32)
        case balloonDisabled
        case sessionDestroyed

        var errorDescription: String? {
            switch self {
            case .hooksUnavailable:
                "The Hypervisor backend is only available inside the vphone-hv binary."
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
    let isDFU: Bool

    private struct SessionHandle: @unchecked Sendable {
        let raw: VPhoneHypervisorHooks.Session
    }

    private struct LifecycleState: @unchecked Sendable {
        var session: SessionHandle?
        var stopped = false
        var destroyed = false
    }

    private let memoryMB: UInt64
    private let hooks: VPhoneHypervisorHooks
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
        hooks: VPhoneHypervisorHooks,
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
        self.hooks = hooks
        controlSocketPath = controlSockPath
        cameraSocketPath = cameraSockPath
        usbSocketPath = usbSockPath
        usbmuxdSocketPath = usbmuxdSockPath
        hasNetworkDevice = (netFD ?? -1) >= 0
        isBalloonEnabled = balloonEnabled
        isDFU = options.isDFU
        memoryMB = options.memorySize / (1024 * 1024)

        let bundleURL = options.configURL.deletingLastPathComponent()
        let bundle = VPhoneBundle(url: bundleURL, manifest: manifest)
        let fwDir = VPhoneHypervisorBootPlanner.stagedFirmwareDirectory(for: bundleURL)
        if !options.isDFU {
            try VPhoneHypervisorBootPlanner.stageFirmwareIfNeeded(for: bundle)
        }

        let resolvedBootROM = options.romURL.flatMap {
            FileManager.default.isReadableFile(atPath: $0.path) ? $0 : nil
        }
        let resolvedSEPRom = VPhoneHypervisorBootPlanner.resolveOpenSEP(for: bundle)
            ?? options.sepRomURL.flatMap { FileManager.default.isReadableFile(atPath: $0.path) ? $0 : nil }

        let tier4Plan = Tier4SessionPlan(
            disableBalloon: !balloonEnabled,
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
        cfg.disk_path = own(options.diskURL.path)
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
        cfg.net_fd = sessionNetFD
        cfg.gdb_port = options.kernelDebugPort.map(Int32.init) ?? -1
        cfg.headless = headless
        cfg.enable_stdin_rx = options.headless && isatty(STDIN_FILENO) != 0
        cfg.on_exit = Self.cExitCallback
        cfg.on_exit_ctx = contextBox.toOpaque()
        Self.applyTier4Config(tier4Plan, to: &cfg, own: own)

        var errBuf = [CChar](repeating: 0, count: 512)
        let created = errBuf.withUnsafeMutableBufferPointer { buf in
            hooks.sessionCreate(&cfg, buf.baseAddress, buf.count)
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
        cfg.dfu_mode = plan.dfuMode
        cfg.usb_sock = own(plan.usbSocketPath)
        cfg.usbmuxd_sock = own(plan.usbmuxdSocketPath)
        cfg.rom_path = own(plan.romPath)
    }

    // MARK: - Lifecycle

    private var activeSession: VPhoneHypervisorHooks.Session? {
        lifecycleLock.withLock { state -> SessionHandle? in
            state.destroyed ? nil : state.session
        }?.raw
    }

    func start() throws {
        guard let session = activeSession else { throw BackendError.sessionDestroyed }
        let rc = hooks.sessionStart(session)
        guard rc == 0 else { throw BackendError.startFailed(rc) }
    }

    func stop() {
        let sessionToStop = lifecycleLock.withLock { state -> SessionHandle? in
            if state.stopped || state.destroyed { return nil }
            state.stopped = true
            return state.session
        }
        guard let sessionToStop else { return }
        hooks.sessionStop(sessionToStop.raw)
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
        hooks.sessionDestroy(sessionToDestroy.raw)
        exitContext?.release()
        exitContext = nil
        for ptr in ownedCStrings {
            free(ptr)
        }
        ownedCStrings.removeAll()
    }

    var isRunning: Bool {
        guard let session = activeSession else { return false }
        return hooks.sessionIsRunning(session)
    }

    var isPaused: Bool {
        guard let session = activeSession else { return false }
        return hooks.sessionIsPaused(session)
    }

    func pause() throws {
        guard let session = activeSession else { throw BackendError.sessionDestroyed }
        let rc = hooks.sessionPause(session)
        guard rc == 0 else { throw BackendError.pauseFailed(rc) }
    }

    func resume() throws {
        guard let session = activeSession else { throw BackendError.sessionDestroyed }
        let rc = hooks.sessionResume(session)
        guard rc == 0 else { throw BackendError.resumeFailed(rc) }
    }

    // MARK: - Network

    var isNetworkLinkUp: Bool {
        guard let session = activeSession else { return false }
        return hooks.sessionGetNetLink(session)
    }

    func setNetworkLink(up: Bool) throws {
        guard let session = activeSession else { throw BackendError.sessionDestroyed }
        let rc = hooks.sessionSetNetLink(session, up)
        guard rc == 0 else { throw BackendError.networkLinkFailed(rc) }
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
        hooks.sessionBalloonQuery(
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
        let rc = hooks.sessionBalloonConfigure(session, targetMB, minMB, auto)
        guard rc == 0 else { throw BackendError.balloonConfigureFailed(rc) }
    }

    // MARK: - Debug & Direct RAM Access

    var gdbDebugPort: Int? {
        guard let session = activeSession else { return nil }
        let port = hooks.sessionGetGdbPort(session)
        return port > 0 ? Int(port) : nil
    }

    var ramView: (dramBase: UInt64, base: UnsafeRawPointer, size: UInt64)? {
        guard let session = activeSession else { return nil }
        var dramBase: UInt64 = 0
        var ptr: UnsafeRawPointer?
        var size: UInt64 = 0
        guard hooks.sessionGetRamView(session, &dramBase, &ptr, &size),
              let ptr, size > 0
        else { return nil }
        return (dramBase, ptr, size)
    }

    // MARK: - Display & Input

    @MainActor
    func attachMetalLayer(_ layer: CAMetalLayer?) {
        guard let session = activeSession else { return }
        let raw = layer.map { Unmanaged.passUnretained($0).toOpaque() }
        hooks.sessionSetMetalLayer(session, raw)
    }

    @MainActor
    func setUIVisible(_ visible: Bool) {
        guard let session = activeSession else { return }
        hooks.sessionSetUIVisible(session, visible)
    }

    @MainActor
    func presentExistingFrame() {
        guard let session = activeSession else { return }
        hooks.sessionPresentExistingFrame(session)
    }

    func captureDisplayCGImage() -> CGImage? {
        guard let session = activeSession else { return nil }
        return hooks.sessionCopyCGImage(session)?.takeRetainedValue()
    }

    var displaySize: (Int, Int) {
        guard let session = activeSession else { return (0, 0) }
        var w: UInt32 = 0
        var h: UInt32 = 0
        hooks.sessionGetDisplaySize(session, &w, &h)
        return (Int(w), Int(h))
    }

    var frameCount: UInt64 {
        guard let session = activeSession else { return 0 }
        return hooks.sessionGetFrameCount(session)
    }

    func sendTouch(absX: UInt16, absY: UInt16, down: Bool) {
        guard let session = activeSession else { return }
        hooks.sessionSendTouch(session, absX, absY, down)
    }

    func sendKey(evdevCode: UInt16, down: Bool) {
        guard let session = activeSession else { return }
        hooks.sessionSendKey(session, evdevCode, down)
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
