import AppKit
import Foundation
import ImageIO
import VPhoneCoreKit

// MARK: - Host Control Socket

/// Lightweight Unix domain socket server that accepts automation commands from
/// local processes (e.g. Claude Code via `nc -U`).  One JSON line in, one JSON
/// line out, then the connection closes.
///
/// Each connection is served on its own, so a slow request (a screenshot, a
/// long `rpc`) does not hold up other clients. Requests from different
/// clients may interleave; input events sent by one client stay in order.
///
/// The socket exists in both windowed and headless launches. With a window,
/// taps and swipes go through the VM view and the compact image is captured
/// from the display. Headless, taps and swipes go to vphoned's `input.touch`
/// and the image comes from the guest's `screen.screenshot`.
///
/// Every response includes an `"image"` field with a compact base64-encoded
/// color JPEG of the current screen (unless `"screen":false` is sent).
///
/// Supported commands:
///   {"t":"screenshot"}                          → full-res JPEG save to Desktop, compact preview, and `result.screen`
///   {"t":"screenshot","save":false}             → compact preview and `result.screen` without writing a file
///   {"t":"screenshot","path":"/tmp/shot.png"}   → save to explicit path (lossless PNG from the display when upright
///                                                 and full-panel; JPEG/PNG fallback otherwise)
///   {"t":"screenshot","format":"png"}           → save PNG to Desktop (lossless when upright and full-panel)
///   {"t":"tap","x":645,"y":1398}                → tap at pixel coordinates
///   {"t":"swipe","x1":645,"y1":2600,"x2":645,"y2":1400,"ms":300}  → swipe
///   {"t":"key","name":"home"}                   → hardware key (home/power/volup/voldown)
///   {"t":"key","name":"cmd+v"}                  → any other name goes to vphoned `input.key`
///   {"t":"hostkey","keys":"ctrl+space"}         → the same key events a Mac keyboard gives the VM; "hold":ms keeps it down
///                                                 window, through `VPhoneApplication` and the virtual
///                                                 keyboard (windowed launches only)
///   {"t":"type","text":"Hello"}                 → set guest clipboard
///   {"t":"ping"}                                → vphoned request/response
///   {"t":"rpc","method":"input.type","params":{"text":"ls\n"}}
///                                               → any vphoned method; its result is in `"result"`.
///                                                 When vphoned refuses it, `"error"` is the message
///                                                 and `"guest_error"` vphoned's whole error object
///                                                 (`code`, `message`, `results`, `reason`, `errno` …)
///   {"t":"push","local":"/abs/host/file","path":"/abs/guest/file","mode":"755"}
///                                               → streams a host file into the guest through vphoned's
///                                                 `PUT /v1/files/content`, any size. A `path` ending in `/`
///                                                 takes the host file's name; `mode` defaults to the host
///                                                 file's permissions. `"result"` has `path`, `local`, `size`
///   {"t":"pull","path":"/abs/guest/file","local":"/abs/host/file"}
///                                               → streams a guest file to the host; `local` may be a
///                                                 directory. The file replaces `local` only once complete
///   {"t":"network.conditioner","settings":{"enabled":true,"inbound_ms":50}} → omit settings to read
///   {"t":"network"}                             → the NIC's state, in `"result"`
///   {"t":"network","link":"down"}               → unplug (`up` replugs); not saved
///   {"t":"network","mode":"tunnel"}             → switch network mode (`nat`, `tunnel`, `none`); saved for the next launch
///   {"t":"usbip"}                               → whether a USB/IP client on this Mac can take or has the
///                                                 guest's USB device: `available` (else `reason` and
///                                                 `message`), `listening`, `attached`, `bus_id`, and `port`
///                                                 while listening
///   {"t":"usbip","state":"on"}                  → listen on 127.0.0.1 for one client, up to 30 seconds
///   {"t":"usbip","state":"off"}                 → stop listening and take the device back
///   {"t":"balloon"}                             → VirtIO memory balloon telemetry in `"result"`
///   {"t":"balloon","target_mb":4096}            → set target guest RAM in MiB (pauses auto unless `"auto":true`)
///   {"t":"balloon","min_mb":4096,"auto":true}   → set elastic floor in MiB and enable closed-loop watermark control
///   {"t":"battery"}                             → synthetic battery / power-source status in `"result"`
///   {"t":"battery","sync":true}                 → re-enable host Mac battery & Low Power Mode sync
///   {"t":"battery","charge":80,"external_power":true,"charging":false}
///                                               → set manual battery override (0..100%, AC/battery, charging/hold)
///   {"t":"pause"}                               → stops the guest where it is (see `VPhoneVirtualMachine.pause()`);
///                                                 requests that need the guest fail until `{"t":"resume"}`.
///                                                 Both do nothing when the guest is already so, and send no
///                                                 screen image. `"result"` has `paused`, and `paused_seconds`
///                                                 while paused
///   {"t":"memory.dump","path":"/abs/new/folder"}
///                                               → saves the guest's RAM by guest physical address as
///                                                 `physical.elf` in a new folder (see
///                                                 `VPhonePhysicalMemoryDump`); the guest pauses while it
///                                                 is written. `"result"` has `file`, `bytes`,
///                                                 `stored_bytes` and `paused_seconds`
///   {"t":"process.dump","pid":123,"path":"/abs/new/folder","name":"SpringBoard"}
///                                               → saves one guest process's resident memory as a Mach-O
///                                                 core, read from the host through the guest kernel's page
///                                                 tables (see `VPhoneProcessMemoryDump`). `name`, optional,
///                                                 must match the process's `p_comm`. `"result"` has `file`,
///                                                 `name`, `segments`, `bytes`, `paused_seconds` and
///                                                 `threads` (the LC_THREADs in the core), with
///                                                 `threads_error` when none could be read, and
///                                                 `live_threads` (threads with the registers of the vCPU
///                                                 running them), with `live_registers_error` when the
///                                                 kernel debug stub could not be read
///                                               → for both dumps, `"result"` also has
///                                                 `resume_error` when the dump was saved but the guest
///                                                 could not be resumed
///
/// All commands except "screenshot", "rpc", "push", "pull", "network", "network.conditioner", "usbip", "balloon",
/// "battery", "pause", "resume", "snapshot.save", "memory.dump" and "process.dump" wait briefly then capture a compact screen image returned as
/// `"image":"<base64>"` in the response.
/// Pass `"screen":false` to skip the capture; "rpc" captures only when sent
/// `"screen":true`.
@MainActor
class VPhoneHostAutomationServer {
    enum HostControlError: Error, CustomStringConvertible {
        case guestNotConnected
        case guestTouchUnavailable
        case inputGeometryUnavailable

        var description: String {
            switch self {
            case .guestNotConnected: "guest not connected"
            case .guestTouchUnavailable: "no VM window, and the guest does not support touch input"
            case .inputGeometryUnavailable: "the current input display geometry is unavailable"
            }
        }
    }

    let socketPath: String
    var boundSocket: VPhoneUnixSocket.BoundPath?
    var listenFD: Int32 = -1
    var isStopped = false
    var inFlightTasks: [UUID: Task<Void, Never>] = [:]
    let acceptQueue = DispatchQueue(label: "vphone.hostcontrol.accept")
    nonisolated static let clientQueue = DispatchQueue(
        label: "vphone.hostcontrol.client",
        attributes: .concurrent,
    )

    weak var captureView: VPhoneVirtualMachineView?
    var screenRecorder: VPhoneScreenRecorder!
    weak var control: VPhoneGuestControl?
    /// For the `network` command; nil until the VM exists.
    weak var virtualMachine: VPhoneVirtualMachine?
    /// For the `network` command's `"mode"`; nil in DFU mode or before the VM exists.
    var onNetworkModeChange: ((VPhoneVirtualMachineManifest.NetworkConfig.NetworkMode) async throws -> VPhoneNetworkSwitchResult)?
    /// For the `battery` command; nil in DFU mode or before the VM exists.
    weak var batteryController: VPhoneBatteryController?
    /// Powers off the process cleanly after `snapshot.save` with `"exit": true`,
    /// bypassing the interactive quit prompt and guest VSOCK shutdown wait.
    var onRequestImmediateExit: (() -> Void)?

    /// Matches vphoned's JSON body limit, so an `rpc` line is never refused
    /// here that the guest would accept.
    nonisolated static let maximumRequestLength = 1 << 20

    /// Screen pixel dimensions for coordinate mapping.
    var screenWidth: Int = 1290
    var screenHeight: Int = 2796

    /// Compact screenshot scale factor (1/3 = 430x932).
    static let compactScale = 3

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    // MARK: - Commands

    func respond(to line: String) async -> Data {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["t"] as? String
        else {
            return Self.reply(ok: false, error: "invalid JSON")
        }

        // Whether to include a compact screenshot in the response (default: true)
        let wantScreen = json["screen"] as? Bool ?? true
        // Delay before screenshot (ms) — lets animations settle
        let screenDelay = json["delay"] as? Int ?? 500

        // A paused guest gets the input together at the resume, where a swipe
        // arrives as a tap. Requests through vphoned are refused by `control`.
        if ["tap", "swipe", "key", "hostkey"].contains(type), virtualMachine?.isPaused == true {
            return Self.reply(ok: false, error: VPhoneGuestControl.ControlError.guestPaused.description)
        }

        do {
            switch type {
            case "screenshot":
                return try await screenshotReply(json)

            case "display.geometry":
                var result: [String: Any] = [
                    "configured_pixels": [screenWidth, screenHeight], "windowed": windowedView != nil,
                ]
                if let frame = await captureScreenImage() { result["capture_pixels"] = [frame.width, frame.height] }
                if let view = windowedView { result["view"] = view.inputGeometryReport() }
                if let geometry = try? await automationInputGeometry() {
                    let upright = geometry.screenshotSize
                    result["screenshot_pixels"] = [Double(upright.width), Double(upright.height)]
                    result["input_orientation"] = geometry.orientation.rawValue
                }
                return Self.reply(ok: true, result: result)

            case "tap":
                guard let x = json["x"] as? Double, let y = json["y"] as? Double else {
                    return Self.reply(ok: false, error: "tap requires x and y (pixel coordinates)")
                }
                try await tap(x: x, y: y)

            case "swipe":
                guard let x1 = json["x1"] as? Double, let y1 = json["y1"] as? Double,
                      let x2 = json["x2"] as? Double, let y2 = json["y2"] as? Double
                else {
                    return Self.reply(ok: false, error: "swipe requires x1, y1, x2, y2")
                }
                try await swipe(x1: x1, y1: y1, x2: x2, y2: y2, durationMs: json["ms"] as? Int ?? 300)

            case "ping":
                try await connectedControl().sendPing()
                return Self.reply(ok: true)

            default:
                if let response = try await handleExtendedCommand(
                    type: type, json: json, wantScreen: wantScreen, screenDelay: screenDelay,
                ) {
                    return response
                }
            }

            if wantScreen {
                return Self.reply(ok: true, image: await settledCompactScreenshot(delayMs: screenDelay))
            }
            return Self.reply(ok: true)
        } catch {
            return Self.reply(ok: false, error: "\(error)")
        }
    }

    func connectedControl() throws -> VPhoneGuestControl {
        guard let control, control.isConnected else { throw HostControlError.guestNotConnected }
        return control
    }

    /// The VM view, when this launch has a window to inject events into.
    var windowedView: VPhoneVirtualMachineView? {
        guard let captureView, captureView.window != nil else { return nil }
        return captureView
    }


    // MARK: - Touch

    private func tap(x: Double, y: Double) async throws {
        let geometry = try await automationInputGeometry()
        let panelPoint = geometry.panelPoint(fromScreenshot: CGPoint(x: x, y: y))
        if let view = windowedView {
            view.injectTap(pixelX: panelPoint.x, pixelY: panelPoint.y, screenWidth: Int(geometry.panel.width), screenHeight: Int(geometry.panel.height))
            return
        }
        let control = try touchControl()
        let point = normalizedPoint(pixelX: panelPoint.x, pixelY: panelPoint.y, panel: geometry.panel)
        control.sendTouch(phase: 0, x: point.x, y: point.y)
        try? await Task.sleep(for: .milliseconds(80))
        control.sendTouch(phase: 3, x: point.x, y: point.y)
    }

    /// Returns once the swipe has finished, in either mode.
    private func swipe(x1: Double, y1: Double, x2: Double, y2: Double, durationMs: Int) async throws {
        let geometry = try await automationInputGeometry()
        let first = geometry.panelPoint(fromScreenshot: CGPoint(x: x1, y: y1))
        let last = geometry.panelPoint(fromScreenshot: CGPoint(x: x2, y: y2))
        if let view = windowedView {
            view.injectSwipe(
                fromX: first.x,
                fromY: first.y,
                toX: last.x,
                toY: last.y,
                screenWidth: Int(geometry.panel.width),
                screenHeight: Int(geometry.panel.height),
                durationMs: durationMs,
            )
            try? await Task.sleep(for: .milliseconds(durationMs))
            return
        }
        let control = try touchControl()
        let start = normalizedPoint(pixelX: first.x, pixelY: first.y, panel: geometry.panel)
        let end = normalizedPoint(pixelX: last.x, pixelY: last.y, panel: geometry.panel)
        // Same step count and spacing as `injectSwipe`.
        let steps = max(10, durationMs / 16)
        let stepInterval = Double(durationMs) / Double(steps)

        control.sendTouch(phase: 0, x: start.x, y: start.y)
        for i in 1 ... steps {
            try? await Task.sleep(for: .milliseconds(stepInterval))
            let t = Double(i) / Double(steps)
            let x = start.x + (end.x - start.x) * t
            let y = start.y + (end.y - start.y) * t
            control.sendTouch(phase: i < steps ? 1 : 3, x: x, y: y)
        }
    }

    /// Headless touches go through vphoned's `input.touch`.
    private func touchControl() throws -> VPhoneGuestControl {
        let control = try connectedControl()
        guard control.guestCapabilities.contains("touch") else { throw HostControlError.guestTouchUnavailable }
        return control
    }

    private func automationInputGeometry() async throws -> VPhoneDisplayViewport {
        var guestOrientation: VPhoneDisplayOrientation?
        if let control, control.isConnected,
           let result = try? await control.rpcAfterQueuedInput("display.orientation"),
           let degrees = (result["degrees"] as? NSNumber)?.intValue {
            guestOrientation = VPhoneDisplayOrientation(degrees: degrees)
        }
        // A native VM view can still receive input while vphoned starts.
        let view = windowedView
        let panel = view?.displayPixelSize ?? virtualMachine?.displayPixelSize ?? CGSize(width: screenWidth, height: screenHeight)
        guard let orientation = guestOrientation ?? view?.displayedOrientation,
              let viewport = VPhoneDisplayViewport(
                  panel: panel, active: view?.activePanelPixels ?? panel, orientation: orientation,
              ) else { throw HostControlError.inputGeometryUnavailable }
        return viewport
    }

    private struct DisplaySource: Equatable, Sendable {
        let displayID: Int
        let pointScale: Double
        let displayType: Double
        let uniqueID: String?
        let nativeSize: String?
        let nativeOrientation: String?
        let currentOrientation: String?
    }

    private enum LosslessCaptureOutcome {
        case captured(frame: CGImage, source: DisplaySource?)
        case fallback
    }

    private struct JPEGScreenCapture {
        let jpeg: Data
        let frame: CGImage
        let source: DisplaySource?
    }

    private func screenshotReply(_ json: [String: Any]) async throws -> Data {
        let shouldSave: Bool
        if let rawSave = json["save"] {
            guard let number = rawSave as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                return Self.reply(ok: false, error: "screenshot save must be a boolean")
            }
            shouldSave = number.boolValue
        } else {
            shouldSave = true
        }

        let outputPath: String?
        if let rawPath = json["path"] {
            guard let path = rawPath as? String, !path.isEmpty else {
                return Self.reply(ok: false, error: "screenshot path must be a non-empty string")
            }
            outputPath = path
        } else {
            outputPath = nil
        }

        let requestedFormat: String?
        if let rawFormat = json["format"] {
            guard let format = (rawFormat as? String)?.lowercased(),
                  format == "png" || format == "jpeg" || format == "jpg"
            else {
                return Self.reply(ok: false, error: "screenshot format must be jpeg or png")
            }
            requestedFormat = format == "jpg" ? "jpeg" : format
        } else {
            requestedFormat = nil
        }

        if let outputPath, let requestedFormat {
            let ext = URL(fileURLWithPath: outputPath).pathExtension.lowercased()
            if (requestedFormat == "png" && (ext == "jpg" || ext == "jpeg"))
                || (requestedFormat == "jpeg" && ext == "png") {
                return Self.reply(ok: false, error: "screenshot path extension conflicts with format")
            }
        }

        let pathIsPNG = outputPath.map { URL(fileURLWithPath: $0).pathExtension.lowercased() == "png" } ?? false
        let wantsPNG = requestedFormat == "png" || (requestedFormat == nil && pathIsPNG)
        _ = try connectedControl()

        if shouldSave, wantsPNG {
            switch try await losslessScreenshot() {
            case let .captured(frame, source):
                let url = if let outputPath {
                    try screenRecorder.saveScreenshot(image: frame, to: URL(fileURLWithPath: outputPath))
                } else {
                    try screenRecorder.saveScreenshot(image: frame)
                }
                let result: [String: Any] = [
                    "lossless": true,
                    "screen": screenDescriptor(width: frame.width, height: frame.height, source: source),
                ]
                return Self.reply(ok: true, path: url.path, image: await compactJPEG(frame), result: result)
            case .fallback:
                break
            }
        }

        let capture = try await automationScreenshotCapture()
        let url: URL? = if !shouldSave {
            nil
        } else if wantsPNG {
            if let outputPath {
                try screenRecorder.saveScreenshot(image: capture.frame, to: URL(fileURLWithPath: outputPath))
            } else {
                try screenRecorder.saveScreenshot(image: capture.frame)
            }
        } else if let outputPath {
            try screenRecorder.saveScreenshot(jpegData: capture.jpeg, to: URL(fileURLWithPath: outputPath))
        } else {
            try screenRecorder.saveScreenshot(jpegData: capture.jpeg)
        }
        let result: [String: Any] = [
            "screen": screenDescriptor(width: capture.frame.width, height: capture.frame.height, source: capture.source),
        ]
        return Self.reply(ok: true, path: url?.path, image: await compactJPEG(capture.frame), result: result)
    }

    /// `scale` is the host compact JPEG preview downsampling factor (`width / scale`).
    /// `point_scale` is reported separately only when guest display identity is verified.
    private func screenDescriptor(width: Int, height: Int, source: DisplaySource?) -> [String: Any] {
        var screen: [String: Any] = [
            "width": width,
            "height": height,
            "scale": Self.compactScale,
        ]
        if let source {
            screen["display_id"] = source.displayID
            if let exact = Int(exactly: source.pointScale) {
                screen["point_scale"] = exact
            } else {
                screen["point_scale"] = source.pointScale
            }
        }
        return screen
    }

    /// Cross-check FrontBoard's default-main metrics against CoreAnimation's
    /// display inventory so the screenshot can carry a verified `display_id`.
    private func standardDisplaySource(
        panel: CGSize,
        displayed: CGSize,
        requirePortraitMode: Bool,
    ) async -> DisplaySource? {
        func number(_ value: Any?) -> Double? {
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite
            else { return nil }
            return n.doubleValue
        }
        func boolean(_ value: Any?) -> Bool? {
            guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
            return flag.boolValue
        }
        func displayID(_ value: Any?) -> UInt32? {
            guard let n = number(value), let id = UInt32(exactly: n), id > 0 else { return nil }
            return id
        }
        func matchesRect(_ value: Any?, expected: CGSize, scale: Double) -> Bool {
            guard let rect = value as? [String: Any], number(rect["x"]) == 0, number(rect["y"]) == 0,
                  let w = number(rect["width"]), let h = number(rect["height"]) else { return false }
            return w * scale == expected.width && h * scale == expected.height
        }
        func optionalString(_ dict: [String: Any], _ key: String) -> (valid: Bool, value: String?) {
            guard let raw = dict[key] else { return (true, nil) }
            guard let text = raw as? String else { return (false, nil) }
            return (true, text)
        }

        guard let control, control.isConnected,
              let metrics = try? await control.rpcAfterQueuedInput("display.metrics"),
              boolean(metrics["available"]) == true,
              metrics["source"] as? String == "frontboard_default_main",
              let id = displayID(metrics["display_id"]),
              let scale = number(metrics["point_scale"]), scale > 0,
              matchesRect(metrics["reference_bounds"], expected: panel, scale: scale),
              matchesRect(metrics["bounds"], expected: displayed, scale: scale),
              let modes = try? await control.rpcAfterQueuedInput("display.modes"),
              boolean(modes["available"]) == true,
              let displays = modes["displays"] as? [[String: Any]], !displays.isEmpty, displays.count < 16
        else { return nil }

        var seen = Set<UInt32>()
        var selected: [String: Any]?
        var selectedType: Double = 0
        for display in displays {
            guard let candidate = displayID(display["displayId"]), seen.insert(candidate).inserted,
                  let type = number(display["displayType"]), let bounds = displayModeBounds(display["bounds"])
            else { return nil }
            // Only an explicitly empty wireless output is known to be dormant.
            if type == 2 && bounds == .zero { continue }
            guard selected == nil, candidate == id, type == 0,
                  bounds == CGRect(origin: .zero, size: panel), number(display["pointScale"]) == scale,
                  boolean(display["isExternal"]) == false,
                  boolean(display["isCloning"]) == false, boolean(display["isCloned"]) == false
            else { return nil }
            if requirePortraitMode {
                guard display["currentOrientation"] as? String == "rot0" else { return nil }
            } else if let orientation = display["currentOrientation"] {
                guard let text = orientation as? String,
                      ["rot0", "rot90", "rot180", "rot270"].contains(text)
                else { return nil }
            }
            selected = display
            selectedType = type
        }
        guard let selected else { return nil }
        // The transport reports current mode dimensions when the display supplies
        // them. Compare these to the captured panel independently of refresh rate.
        let mode = selected["current_mode"] as? [String: Any]
        if let mode, mode["width"] != nil || mode["height"] != nil {
            guard number(mode["width"]) == panel.width, number(mode["height"]) == panel.height else { return nil }
        }
        let uniqueID = optionalString(selected, "uniqueId")
        let nativeSize = optionalString(selected, "nativeSize")
        let nativeOrientation = optionalString(selected, "nativeOrientation")
        let currentOrientation = optionalString(selected, "currentOrientation")
        guard uniqueID.valid, nativeSize.valid, nativeOrientation.valid, currentOrientation.valid else { return nil }
        return DisplaySource(
            displayID: Int(id),
            pointScale: scale,
            displayType: selectedType,
            uniqueID: uniqueID.value,
            nativeSize: nativeSize.value,
            nativeOrientation: nativeOrientation.value,
            currentOrientation: currentOrientation.value,
        )
    }

    /// `display.modes` serializes `CGRect` through `NSValue.description`. Foundation's
    /// permissive rect parser maps malformed strings to zero, which is ambiguous here.
    private func displayModeBounds(_ value: Any?) -> CGRect? {
        guard let text = value as? String else { return nil }
        let scanner = Scanner(string: text)
        scanner.locale = Locale(identifier: "en_US_POSIX")
        _ = scanner.scanString("NSRect:") ?? scanner.scanString("CGRect:")
        guard scanner.scanString("{") != nil, scanner.scanString("{") != nil,
              let x = scanner.scanDouble(), scanner.scanString(",") != nil, let y = scanner.scanDouble(),
              scanner.scanString("}") != nil, scanner.scanString(",") != nil, scanner.scanString("{") != nil,
              let w = scanner.scanDouble(), scanner.scanString(",") != nil, let h = scanner.scanDouble(),
              scanner.scanString("}") != nil, scanner.scanString("}") != nil, scanner.isAtEnd,
              x.isFinite, y.isFinite, w.isFinite, h.isFinite, w >= 0, h >= 0
        else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Only an upright, full-panel display frame qualifies for the lossless reply.
    /// Rejects the request if the display, orientation, or verified guest identity
    /// changes while the frame is being captured.
    private func losslessScreenshot() async throws -> LosslessCaptureOutcome {
        let before = try await automationInputGeometry()
        guard before.active == before.panel, before.orientation == .portrait else { return .fallback }
        guard let hv = virtualMachine?.hypervisorBackend else { return .fallback }
        let (w, h) = hv.displaySize
        guard CGSize(width: w, height: h) == before.panel else { return .fallback }
        let sourceBefore = await standardDisplaySource(panel: before.panel, displayed: before.panel, requirePortraitMode: true)
        let frame = hv.captureDisplayCGImage()
        let verifiedSource: DisplaySource?
        if let sourceBefore {
            guard let sourceAfter = await standardDisplaySource(
                panel: before.panel,
                displayed: before.panel,
                requirePortraitMode: true,
            ), sourceBefore == sourceAfter else {
                throw HostControlError.inputGeometryUnavailable
            }
            verifiedSource = sourceAfter
        } else {
            verifiedSource = nil
        }
        let after = try await automationInputGeometry()
        guard before == after else {
            throw HostControlError.inputGeometryUnavailable
        }
        guard let frame else { return .fallback }
        guard frame.width == Int(before.panel.width), frame.height == Int(before.panel.height) else {
            throw HostControlError.inputGeometryUnavailable
        }
        return .captured(frame: frame, source: verifiedSource)
    }

    private func automationScreenshotCapture() async throws -> JPEGScreenCapture {
        let before = try await automationInputGeometry()
        let sourceBefore = before.active == before.panel
            ? await standardDisplaySource(
                panel: before.panel,
                displayed: before.screenshotSize,
                requirePortraitMode: false,
            )
            : nil
        let jpeg = try await connectedControl().screenshotJPEG()
        let verifiedSource: DisplaySource?
        if let sourceBefore {
            guard let sourceAfter = await standardDisplaySource(
                panel: before.panel,
                displayed: before.screenshotSize,
                requirePortraitMode: false,
            ), sourceBefore == sourceAfter else {
                throw HostControlError.inputGeometryUnavailable
            }
            verifiedSource = sourceAfter
        } else {
            verifiedSource = nil
        }
        let after = try await automationInputGeometry()
        guard before == after else {
            throw HostControlError.inputGeometryUnavailable
        }
        guard let imageSource = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let full = CGImageSourceCreateImageAtIndex(imageSource, 0, nil)
        else { throw HostControlError.inputGeometryUnavailable }
        let expected = before.orientation.displayedSize(panel: before.panel)
        guard full.width == Int(expected.width), full.height == Int(expected.height) else {
            throw HostControlError.inputGeometryUnavailable
        }
        guard before.active != before.panel else {
            return JPEGScreenCapture(jpeg: jpeg, frame: full, source: verifiedSource)
        }
        guard let cropped = full.cropping(to: before.screenshotCrop),
              let croppedJPEG = NSBitmapImageRep(cgImage: cropped).representation(
                  using: .jpeg,
                  properties: [.compressionFactor: 1],
              )
        else { throw HostControlError.inputGeometryUnavailable }
        return JPEGScreenCapture(jpeg: croppedJPEG, frame: cropped, source: nil)
    }

    /// Fixed-panel pixels to the 0...1 range `input.touch` takes.
    private func normalizedPoint(pixelX: Double, pixelY: Double, panel: CGSize) -> (x: Double, y: Double) {
        (
            max(0, min(1, pixelX / Double(panel.width))),
            max(0, min(1, pixelY / Double(panel.height))),
        )
    }

    // MARK: - Compact Screenshot

    func settledCompactScreenshot(delayMs: Int) async -> String? {
        try? await Task.sleep(for: .milliseconds(delayMs))
        return await captureCompactScreenshot()
    }

    /// Capture current screen as a small color JPEG, returned as base64.
    private func captureCompactScreenshot() async -> String? {
        guard let cgImage = await captureScreenImage() else { return nil }
        return await compactJPEG(cgImage)
    }

    private func compactJPEG(_ cgImage: CGImage) async -> String? {
        let scale = Self.compactScale
        return await Task.detached(priority: .userInitiated) {
            let dstW = cgImage.width / scale
            let dstH = cgImage.height / scale

            // Draw into an sRGB context; JPEG has no alpha, so none is kept
            guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(
                      data: nil,
                      width: dstW,
                      height: dstH,
                      bitsPerComponent: 8,
                      bytesPerRow: 0,
                      space: sRGB,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
                  )
            else { return nil }

            ctx.setShouldAntialias(true)
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))

            guard let scaledImage = ctx.makeImage() else { return nil }

            // Encode as low-quality JPEG
            let data = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
                return nil
            }
            let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.35]
            CGImageDestinationAddImage(dest, scaledImage, options as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }

            return (data as Data).base64EncodedString()
        }.value
    }

    /// The display capture with a window; the guest's own screenshot headless.
    private func captureScreenImage() async -> CGImage? {
        if let view = windowedView, let recorder = screenRecorder {
            return try? await recorder.captureStillImage(from: view)
        }
        guard let control, control.isConnected,
              let jpeg = try? await control.screenshotJPEG(),
              let source = CGImageSourceCreateWithData(jpeg as CFData, nil)
        else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }


    nonisolated static func makeReply(
        ok: Bool,
        path: String? = nil,
        error: String? = nil,
        image: String? = nil,
        result: [String: Any]? = nil,
        guestError: [String: Any]? = nil,
    ) -> Data {
        reply(
            ok: ok,
            path: path,
            error: error,
            image: image,
            result: result,
            guestError: guestError,
        )
    }

    private nonisolated static func reply(
        ok: Bool,
        path: String? = nil,
        error: String? = nil,
        image: String? = nil,
        result: [String: Any]? = nil,
        guestError: [String: Any]? = nil,
    ) -> Data {
        var dict: [String: Any] = ["ok": ok]
        if let result {
            dict["result"] = result
        }
        if let guestError {
            dict["guest_error"] = guestError
        }
        if let path {
            dict["path"] = path
        }
        if let error {
            dict["error"] = error
        }
        if let image {
            dict["image"] = image
        }

        guard var data = try? JSONSerialization.data(withJSONObject: dict) else {
            return Data(#"{"ok":false,"error":"response is not JSON"}"#.utf8) + [0x0A]
        }
        data.append(0x0A)
        return data
    }

}
