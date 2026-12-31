import AppKit
import Foundation
import ImageIO
import VPhoneCoreKit

// MARK: - Extended Commands

extension VPhoneHostAutomationServer {
    func handleExtendedCommand(
        type: String,
        json: [String: Any],
        wantScreen: Bool,
        screenDelay: Int,
    ) async throws -> Data? {
        switch type {
            case "key":
                guard let name = json["name"] as? String else {
                    return Self.makeReply(
                        ok: false,
                        error: "key requires name (home/power/volup/voldown, or a keyboard key such as return or cmd+v)",
                    )
                }
                try await pressKey(name)

            case "hostkey":
                guard let keys = json["keys"] as? String else {
                    return Self.makeReply(ok: false, error: "hostkey requires keys, such as ctrl+space, fn, esc or vk:0x66")
                }
                guard let view = windowedView else {
                    return Self.makeReply(ok: false, error: "hostkey needs a VM window; this launch is headless")
                }
                let hold = (json["hold"] as? Int).map { min(max($0, 0), 10000) } ?? 60
                try await VPhoneHostKeyEvents.press(keys, hold: .milliseconds(hold), in: view)

            case "type":
                guard let text = json["text"] as? String else {
                    return Self.makeReply(ok: false, error: "type requires text")
                }
                try await connectedControl().clipboardSet(text: text)
                // Not a copy the user made, so leaving the window does not
                // put it on the Mac clipboard.
                captureView?.clipboardSync?.adoptGuestClipboard()

            case "rpc":
                guard let method = json["method"] as? String, !method.isEmpty else {
                    return Self.makeReply(ok: false, error: "rpc requires method (a vphoned method such as input.key)")
                }
                guard let params = (json["params"] ?? [String: Any]()) as? [String: Any] else {
                    return Self.makeReply(ok: false, error: "rpc params must be an object")
                }
                let result: [String: Any]
                do {
                    result = try await connectedControl().rpcAfterQueuedInput(method, params: params)
                } catch let failure as VPhoneGuestControl.GuestRPCFailure {
                    // `error` stays the message older clients read.
                    return Self.makeReply(ok: false, error: failure.message, guestError: failure.body)
                }
                let wantRPCScreen = json["screen"] as? Bool ?? false
                let image = wantRPCScreen ? await settledCompactScreenshot(delayMs: screenDelay) : nil
                return Self.makeReply(ok: true, image: image, result: result)

            case "push":
                guard let local = json["local"] as? String, local.hasPrefix("/"),
                      var path = json["path"] as? String, path.hasPrefix("/")
                else {
                    return Self.makeReply(ok: false, error: "push requires local (an absolute host path) and path (an absolute guest path)")
                }
                var status = stat()
                guard stat(local, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
                    return Self.makeReply(ok: false, error: "push: \(local) is not a readable regular file")
                }
                if path.hasSuffix("/") {
                    path += (local as NSString).lastPathComponent
                }
                // The host file's permissions unless the request names others,
                // so a pushed executable stays executable.
                let mode = json["mode"] as? String ?? String(status.st_mode & 0o777, radix: 8)
                let size = try await connectedControl().pushFile(
                    from: URL(fileURLWithPath: local), to: path, permissions: mode,
                )
                return Self.makeReply(ok: true, result: ["path": path, "local": local, "size": size])

            case "pull":
                guard let path = json["path"] as? String, path.hasPrefix("/"),
                      let local = json["local"] as? String, local.hasPrefix("/")
                else {
                    return Self.makeReply(ok: false, error: "pull requires path (an absolute guest path) and local (an absolute host path)")
                }
                var destination = URL(fileURLWithPath: local)
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: local, isDirectory: &isDirectory), isDirectory.boolValue {
                    destination.appendPathComponent((path as NSString).lastPathComponent)
                }
                let size = try await connectedControl().pullFile(path, to: destination)
                return Self.makeReply(ok: true, result: ["path": path, "local": destination.path, "size": size])

            case "network.conditioner":
                guard virtualMachine?.tunnelNetwork != nil, let conditioner = virtualMachine?.networkConditioner else {
                    return Self.makeReply(ok: false, error: "no active network device")
                }
                if let raw = json["settings"] {
                    guard let settings = raw as? [String: Any], conditioner.update(settings) else {
                        return Self.makeReply(ok: false, error: "invalid network conditioner settings")
                    }
                }
                return Self.makeReply(ok: true, result: conditioner.status)

            case "network":
                guard let virtualMachine else {
                    return Self.makeReply(ok: false, error: "the VM is not running")
                }
                if json["link"] != nil, json["mode"] != nil {
                    return Self.makeReply(ok: false, error: "mode cannot be combined with link")
                }
                if let rawLink = json["link"] {
                    guard let link = rawLink as? String, link == "up" || link == "down" else {
                        return Self.makeReply(ok: false, error: "link must be up or down")
                    }
                    try virtualMachine.setNetworkLink(up: link == "up")
                }
                var proxyingDisabled = false
                if let mode = json["mode"] {
                    guard let text = mode as? String,
                          ["nat", "bridged", "tunnel", "none"].contains(text),
                          let networkMode = VPhoneVirtualMachineManifest.NetworkConfig.NetworkMode(rawValue: text)
                    else {
                        return Self.makeReply(ok: false, error: "mode must be nat, bridged, tunnel or none")
                    }
                    guard let onNetworkModeChange else {
                        return Self.makeReply(ok: false, error: "the network mode cannot be changed in DFU mode")
                    }
                    proxyingDisabled = try await onNetworkModeChange(networkMode).proxyingDisabled
                }
                var result = virtualMachine.networkStatus
                if proxyingDisabled {
                    result["proxying_disabled"] = true
                }
                return Self.makeReply(ok: true, result: result)

            case "usbip":
                guard let virtualMachine else {
                    return Self.makeReply(ok: false, error: "the VM is not running")
                }
                let guestAnswers = control?.isConnected == true
                switch json["state"] as? String {
                case "on":
                    try virtualMachine.startUSBIP(guestAnswers: guestAnswers)
                case "off":
                    await virtualMachine.stopUSBIP()
                case nil where json["state"] == nil:
                    break
                default:
                    return Self.makeReply(ok: false, error: "state must be on or off")
                }
                return Self.makeReply(ok: true, result: virtualMachine.usbIPStatus(guestAnswers: guestAnswers))

            case "balloon":
                guard let virtualMachine else {
                    return Self.makeReply(ok: false, error: "the VM is not running")
                }
                let targetMB = (json["target_mb"] as? NSNumber)?.intValue
                let minMB = (json["min_mb"] as? NSNumber)?.intValue
                let clearMin = (json["clear_min"] as? Bool) ?? false
                let auto = json["auto"] as? Bool
                let reclaimNow = (json["reclaim_now"] as? Bool) ?? false
                if targetMB != nil || minMB != nil || clearMin || auto != nil || reclaimNow {
                    let updated = try await virtualMachine.applyBalloonControl(
                        targetMB: targetMB,
                        minMB: minMB,
                        clearMin: clearMin,
                        auto: auto,
                        reclaimNow: reclaimNow,
                    )
                    return Self.makeReply(ok: true, result: updated)
                }
                return Self.makeReply(ok: true, result: virtualMachine.balloonStatus)

            case "battery":
                guard virtualMachine != nil else {
                    return Self.makeReply(ok: false, error: "the VM is not running")
                }
                guard let batteryController else {
                    let hasMutation = json["sync"] != nil
                        || json["charge"] != nil
                        || json["external_power"] != nil
                        || json["charging"] != nil
                    if hasMutation {
                        return Self.makeReply(ok: false, error: "synthetic battery control is unavailable in DFU mode")
                    }
                    return Self.makeReply(ok: true, result: [
                        "has_battery": false,
                        "dfu": true,
                        "sync_with_host": false,
                    ])
                }
                let updated = try batteryController.applyAutomationCommand(json)
                return Self.makeReply(ok: true, result: updated)

            case "pause", "resume":
                guard let virtualMachine else {
                    return Self.makeReply(ok: false, error: "the VM is not running")
                }
                if type == "pause" {
                    try await virtualMachine.pause()
                } else {
                    try await virtualMachine.resume()
                }
                return Self.makeReply(ok: true, result: virtualMachine.pauseStatus)

            case "snapshot.save":
                guard let virtualMachine else {
                    return Self.makeReply(ok: false, error: "the VM is not running")
                }
                guard let path = json["path"] as? String, path.hasPrefix("/") else {
                    return Self.makeReply(ok: false, error: "snapshot.save requires an absolute path")
                }
                let exitAfter = (json["exit"] as? Bool) ?? false
                let overwrite = (json["overwrite"] as? Bool) ?? false
                try await virtualMachine.snapshotSave(to: path, overwrite: overwrite, keepPausedForExit: exitAfter)
                if exitAfter {
                    let requestExit = onRequestImmediateExit
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        if let requestExit {
                            requestExit()
                        } else {
                            NSApp.terminate(nil)
                        }
                    }
                }
                return Self.makeReply(ok: true, result: ["path": path, "exit": exitAfter, "overwrite": overwrite])

            case "memory.dump":
                guard let virtualMachine else {
                    return Self.makeReply(ok: false, error: "the VM is not running")
                }
                guard let path = json["path"] as? String, path.hasPrefix("/") else {
                    return Self.makeReply(
                        ok: false,
                        error: "memory.dump requires path (an absolute host path for a new folder)",
                    )
                }
                let machine = URL(fileURLWithPath: socketPath).deletingLastPathComponent().lastPathComponent
                let dump = try await VPhonePhysicalMemoryDump.save(
                    from: virtualMachine,
                    machineName: machine,
                    to: URL(fileURLWithPath: path).standardizedFileURL,
                )
                return Self.makeReply(ok: true, path: dump.folder.path, result: [
                    "file": dump.file.path,
                    "bytes": dump.bytes,
                    "stored_bytes": dump.storedBytes,
                    "paused_seconds": VPhoneMemoryDump.tenths(dump.pausedSeconds),
                ].merging(dump.resumeFailure.map { ["resume_error": $0] } ?? [:]) { $1 })

            case "process.dump":
                guard let virtualMachine else {
                    return Self.makeReply(ok: false, error: "the VM is not running")
                }
                guard let pid = VPhoneProcessMemoryDump.parsePID(json["pid"]),
                      let path = json["path"] as? String, path.hasPrefix("/")
                else {
                    return Self.makeReply(
                        ok: false,
                        error: "process.dump requires pid (a positive 32-bit integer) and path (an absolute host path for a new folder)",
                    )
                }
                let machine = URL(fileURLWithPath: socketPath).deletingLastPathComponent().lastPathComponent
                let dump = try await VPhoneProcessMemoryDump.save(
                    from: virtualMachine,
                    machineName: machine,
                    pid: pid,
                    expectedName: .init(text: json["name"] as? String),
                    to: URL(fileURLWithPath: path).standardizedFileURL,
                )
                return Self.makeReply(ok: true, path: dump.folder.path, result: [
                    "file": dump.file.path,
                    "pid": Int(dump.pid),
                    "name": dump.name,
                    "segments": dump.segments,
                    "bytes": dump.bytes,
                    "unreadable_bytes": dump.unreadableBytes,
                    "paused_seconds": VPhoneMemoryDump.tenths(dump.pausedSeconds),
                    "kernel_uuid": dump.kernelUUID,
                    "symbol_map": dump.symbolMap,
                    "threads": dump.threads,
                    "live_threads": dump.liveThreads,
                ].merging(dump.resumeFailure.map { ["resume_error": $0] } ?? [:]) { $1 }
                    .merging(dump.threadsError.map { ["threads_error": $0] } ?? [:]) { $1 }
                    .merging(dump.liveError.map { ["live_registers_error": $0] } ?? [:]) { $1 })

        default:
            return Self.makeReply(ok: false, error: "unknown command: \(type)")
        }
        return nil
    }

    func pressKey(_ name: String) async throws {
        let control = try connectedControl()
        let hidKey: (page: UInt32, usage: UInt32)? = switch name {
        case "home": (0x0C, 0x40)
        case "power": (0x0C, 0x30)
        case "side": (0x0C, 0x95) // An Apple Watch's side button.
        case "volup": (0x0C, 0xE9)
        case "voldown": (0x0C, 0xEA)
        default: nil
        }
        if let hidKey {
            control.sendHIDPress(page: hidKey.page, usage: hidKey.usage)
        } else {
            // vphoned's `input.key` owns keyboard names and
            // modifier combinations such as "cmd+v".
            _ = try await control.callAfterQueuedInput("input.key", params: ["name": name])
        }
    }

}
