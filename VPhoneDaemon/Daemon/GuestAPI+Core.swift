import CoreLocation
import CryptoKit
import Darwin
import Foundation
import IcliKit
import IcliSystem
import notify
import UIKit
import VphonedNative

extension GuestAPI {
    static func executeCore(_ m: CoreMethod, _ params: [String: Any]) throws -> [String: Any] {
        switch m {
        case .deviceSnapshot:
            var snapshot = try collectDeviceSnapshot()
            snapshot["jailbreak"] = jailbreakInfo()
            return snapshot
        case .deviceScreen:
            return try activeScreenInfo()
        case .screenScreenshot:
            return try sizedScreenshot(try GuestScreenshotSizing.parse(params))
        case .appsList:
            let filter = params["filter"] as? String ?? "all"
            let apps = try listedApps()
            let running = try runningApps()["apps"] as? [[String: Any]] ?? []
            let pids = Dictionary(
                uniqueKeysWithValues: running.compactMap { app -> (String, Int)? in
                    guard let id = app["bundle_id"] as? String, let pid = app["pid"] as? Int else { return nil }
                    return (id, pid)
                },
            )
            return [
                "apps": apps.compactMap { app -> [String: Any]? in
                    var info = app
                    guard let id = app["bundle_id"] as? String, !id.isEmpty else { return nil }
                    let pid = pids[id] ?? 0
                    let path = app["bundle_path"] as? String ?? ""
                    let type: String =
                        if let registeredType = (app["type"] as? String)?.lowercased(),
                        registeredType == "system" || registeredType == "user" {
                            registeredType
                        } else {
                            path.hasPrefix("/System/") || id.hasPrefix("com.apple.") ? "system" : "user"
                        }
                    if filter == "running" && pid == 0 {
                        return nil
                    }
                    if filter == "user" && type != "user" {
                        return nil
                    }
                    if filter == "system" && type != "system" {
                        return nil
                    }
                    info["pid"] = pid
                    info["type"] = type
                    info["state"] = pid > 0 ? "running" : "not_running"
                    info["path"] = path
                    info["version"] = app["version"] ?? ""
                    return info
                },
            ]
        case .appsSearch:
            return try searchApps(string(params, "query"))
        case .appsRefresh:
            return try refreshAppRegistrations(directory: params["directory"] as? String)
        case .appsLaunch:
            let id = try string(params, "bundle_id")
            if let url = params["url"] as? String {
                _ = try openURLChecked(url, bundleID: id, approve: params["approve"] as? Bool ?? false)
            } else {
                let before = try runningApps()["apps"] as? [[String: Any]] ?? []
                let wasRunning = before.contains { $0["bundle_id"] as? String == id }
                do {
                    _ = try launchApp(id)
                } catch let IcliError.failed(message) where message == "app did not become frontmost: \(id)" {
                    let after = try runningApps()["apps"] as? [[String: Any]] ?? []
                    guard let pid = after.first(where: { $0["bundle_id"] as? String == id })?["pid"] as? Int
                    else { throw IcliError.failed(message) }
                    let front = frontmostApp()
                    if front["verified"] as? Bool == true,
                       front["bundle_id"] as? String == id
                    {
                        return ["pid": pid, "frontmost_verified": true]
                    }
                    guard !wasRunning else { throw IcliError.failed(message) }
                    return [
                        "pid": pid,
                        "frontmost_verified": false,
                        "warning": "App process started, but foreground state could not be confirmed",
                    ]
                }
            }
            let running = try? runningApps()["apps"] as? [[String: Any]]
            let front = frontmostApp()
            return [
                "pid": running?.first(where: { $0["bundle_id"] as? String == id })?["pid"] ?? 0,
                "frontmost_verified": params["url"] == nil
                    && front["verified"] as? Bool == true
                    && front["bundle_id"] as? String == id,
            ]
        case .appsTerminate:
            return try killApp(string(params, "bundle_id"), force: true)
        case .appsUninstall:
            let id = try string(params, "bundle_id")
            return try uninstallApp(id, force: true)
        case .appsForeground:
            let front = frontmostApp()
            let id = front["bundle_id"] as? String ?? ""
            let apps = try searchApps(id)["apps"] as? [[String: Any]] ?? []
            let running = try runningApps()["apps"] as? [[String: Any]] ?? []
            let name =
                id == "com.apple.springboard"
                    ? "Home Screen"
                    : (apps.first(where: { $0["bundle_id"] as? String == id })?["name"] as? String ?? "")
            return [
                "bundle_id": id,
                "name": name,
                "pid": running.first(where: { $0["bundle_id"] as? String == id })?["pid"] ?? 0,
                "verified": front["verified"] ?? false,
                "source": front["source"] ?? "",
            ]
        case .appsOpenUrl:
            return try openURLChecked(
                string(params, "url"),
                bundleID: params["bundle_id"] as? String,
                approve: params["approve"] as? Bool ?? false,
            )
        case .appsInstall:
            let path = try string(params, "path")
            let certificate = params["cert_path"] as? String ?? ""
            let registration: AppRegistrationType = params["registration"] as? String == "System" ? .system : .user
            defer {
                try? FileManager.default.removeItem(atPath: path)
                if !certificate.isEmpty {
                    try? FileManager.default.removeItem(atPath: certificate)
                }
            }
            var result = try installIPAInContainer(path, registration: registration) { app in
                try signAppForInstall(app, certificate: certificate)
            }
            let id = result["bundle_id"] as? String ?? "app"
            result["msg"] = "Installed \(id) as a \(registration.rawValue) app."
            return result
        case .bootstrapInstall:
            let layout = try string(params, "layout")
            if GuestRuntimePlatform.isVisionOS, layout != "rootless" {
                throw GuestAPIError.invalidRequest(
                    "visionOS currently supports the rootless Irisin layout only",
                    hint: "Pass layout: rootless"
                )
            }
            return try GuestIrisinInstaller.install(
                jailbreak: jailbreakInfo(),
                layout: layout,
                packagePath: params["package_path"] as? String,
            )
        case .bootstrapPackages:
            return try GuestIrisinInstaller.installPackages(GuestIrisinInstaller.initialPackages)
        case .bootstrapStatus:
            return GuestIrisinInstaller.status()
        case .bootstrapInspect:
            return try GuestIrisinInstaller.installedBootstrap()
        case .bootstrapUninstall:
            let roots = try (params["roots"] as? [String]) ?? [string(params, "jbroot")]
            return try GuestIrisinInstaller.uninstall(
                expectedRoots: roots,
                reboot: params["reboot"] as? Bool ?? true,
            )
        case .bootstrapFirmware:
            return try GuestIrisinInstaller.repairFirmwareRecord()
        case .inputTouch:
            return try executeTouch(params)
        case .inputTouch2:
            // Two fingers in one hand event. icli's `input.touch` carries a
            // single digitizer point, so a pinch has to go through vphoned's own
            // injection path (`vp_hid_touch2`) instead.
            guard let phase = (params["phase"] as? String).flatMap(TouchPhase.init(rawValue:)) else {
                throw GuestAPIError.invalidRequest("phase must be down, move or up")
            }
            // `vp_hid_touch2` takes normalized coordinates only. `input.touch`
            // also accepts screen points, so refuse the flag here rather than
            // read points as fractions and put both fingers in the corner.
            guard params["normalized"] as? Bool ?? true else {
                throw GuestAPIError.invalidRequest("touch2 coordinates are normalized 0..1 only")
            }
            vp_hid_touch2(
                touchPhaseCode(phase),
                number(params, "x1"), number(params, "y1"),
                number(params, "x2"), number(params, "y2"),
            )
            return ["phase": phase.rawValue, "fingers": 2]
        case .inputPointer:
            let point: GuestPointerScroll.Point
            let sequence: UInt64
            let buttons: Int32
            do {
                point = try GuestPointerScroll.point(params)
                sequence = try GuestPointerScroll.sequence(params)
                buttons = try GuestPointerScroll.buttons(params)
            } catch {
                throw GuestAPIError.invalidRequest(error.message)
            }
            try movePointer(point, sequence: sequence, buttons: buttons)
            return ["x": point.x, "y": point.y, "buttons": Int(buttons)]
        case .inputScroll:
            let scroll: GuestPointerScroll.Scroll
            do {
                scroll = try GuestPointerScroll.scroll(params)
            } catch {
                throw GuestAPIError.invalidRequest(error.message)
            }
            try scrollPointer(scroll)
            return ["phase": scroll.phase.rawValue]
        case .inputHid:
            let page = try integer(params, "page")
            let usage = try integer(params, "usage")
            if let value = params["long_press"] {
                guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                    throw GuestAPIError.invalidRequest("long_press must be a boolean")
                }
                if flag.boolValue {
                    guard (0...65535).contains(page), (0...65535).contains(usage),
                          let down = params["down"] as? NSNumber, CFGetTypeID(down) == CFBooleanGetTypeID()
                    else {
                        throw GuestAPIError.invalidRequest(
                            "long_press requires a boolean down and 16-bit page and usage"
                        )
                    }
                    guard vp_hid_keyboard_hold(UInt16(page), UInt16(usage), down.boolValue) else {
                        throw GuestAPIError.unavailable("HID long-press injection is unavailable")
                    }
                    return ["page": page, "usage": usage, "action": down.boolValue ? "down" : "up", "long_press": true]
                }
            }
            if let down = params["down"] as? Bool {
                return try hidEvent(page: page, usage: usage, down: down)
            }
            return try hidPress(page: page, usage: usage)
        case .locationSet:
            guard CLLocationManager.locationServicesEnabled() else { throw GuestAPIError.locationServicesOff }
            return try simulateLocation(
                latitude: number(params, "latitude"),
                longitude: number(params, "longitude"),
                altitude: number(params, "altitude", default: 0),
                horizontalAccuracy: number(params, "horizontal_accuracy", default: 5),
                verticalAccuracy: number(params, "vertical_accuracy", default: 5),
                speed: (params["speed"] as? NSNumber)?.doubleValue,
                course: (params["course"] as? NSNumber)?.doubleValue,
            )
        case .locationClear:
            return try clearSimulatedLocation()
        case .locationCurrent:
            let timeout = number(params, "timeout_ms", default: 10000)
            guard timeout.isFinite, timeout > 0, timeout <= 300_000 else {
                throw GuestAPIError.invalidRequest("timeout_ms must be more than 0 and at most 300000")
            }
            guard CLLocationManager.locationServicesEnabled() else { throw GuestAPIError.locationServicesOff }
            return try currentLocation(timeout: timeout / 1000)
        case .developerModeStatus:
            return try developerModeStatus()
        case .developerModeEnable:
            return try enableDeveloperMode()
        case .powerLowPowerMode:
            if let enabled = params["enabled"] as? Bool {
                return try setLowPowerMode(enabled)
            }
            return try lowPowerMode()
        case .locationServices:
            if let enabled = params["enabled"] as? Bool {
                return try setLocationServices(enabled)
            }
            return locationServices()
        case .clipboardGet:
            return try clipboardInfo()
        case .clipboardSet:
            return try setClipboard(string(params, "text"))
        case .clipboardClear:
            #if os(tvOS)
            throw GuestAPIError.unavailable("tvOS has no system clipboard")
            #else
            guard let pasteboard = UIPasteboard(name: .general, create: false) else {
                throw GuestAPIError.unavailable("The system clipboard is unavailable")
            }
            pasteboard.items = []
            return try clipboardInfo()
            #endif
        case .filesList:
            return try fileList(string(params, "path"))
        case .filesMkdir:
            return try makeDirectory(string(params, "path"), mode: nil)
        case .filesRemove:
            return try removePath(
                string(params, "path"), recursive: params["recursive"] as? Bool ?? false,
                force: true,
            )
        case .filesRename:
            return try movePath(string(params, "from"), to: string(params, "to"))
        case .settingsGet:
            return try readPreference(domain: string(params, "domain"), key: params["key"] as? String)
        case .settingsSet:
            let domain = try string(params, "domain")
            let key = try string(params, "key")
            guard let value = GuestSettingsValue.typedText(params["value"], type: params["type"] as? String) else {
                throw GuestAPIError.invalidRequest("value is required, and type json takes an array or object")
            }
            let result = try writePreference(
                domain: domain,
                key: key,
                value: PreferenceValue(text: value.text, type: value.type),
            )
            if domain == "com.vphone.vphoned" {
                invalidatePointerCapabilitiesCache()
            } else if domain == "com.apple.purplebuddy" {
                invalidateSetupAssistantCache()
            }
            return result
        case .settingsDelete:
            let domain = try string(params, "domain")
            let key = try string(params, "key")
            let result = try deletePreference(domain: domain, key: key)
            if domain == "com.vphone.vphoned" {
                invalidatePointerCapabilitiesCache()
            } else if domain == "com.apple.purplebuddy" {
                invalidateSetupAssistantCache()
            }
            return result
        case .keychainList:
            return try GuestKeychain.list(className: params["class"] as? String)
        case .keychainAdd:
            return try GuestKeychain.add(
                account: string(params, "account"),
                service: string(params, "service"),
                password: string(params, "password"),
            )
        case .keychainGet:
            return try GuestKeychain.get(GuestKeychain.Identity(params))
        case .keychainUpdate:
            return try GuestKeychain.update(GuestKeychain.Identity(params), value: string(params, "value"))
        case .keychainDelete:
            return try GuestKeychain.delete(GuestKeychain.Identity(params))
        case .agentApplyUpdate:
            let expected = try string(params, "sha256")
            let cache = "/var/root/Library/Caches/vphoned"
            let next = cache + ".next"
            let data = try Data(contentsOf: URL(fileURLWithPath: next), options: .mappedIfSafe)
            let actual = sha256Hex(data)
            guard actual == expected else {
                throw GuestAPIError.invalidRequest(
                    "The update is damaged. Try again.",
                    hint: "Upload the update again, then repeat with its SHA-256"
                )
            }
            guard chmod(next, 0o755) == 0 else {
                throw GuestAPIError.operationFailed("Could not make update executable")
            }
            guard rename(next, cache) == 0 else { throw GuestAPIError.operationFailed("Could not install update") }
            try Data(expected.utf8).write(
                to: URL(fileURLWithPath: "/var/root/Library/Caches/vphoned.api-v2"),
                options: .atomic,
            )
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { exit(0) }
            return ["restarting": true]
        case .methodsList:
            return GuestMethodArea.catalog(areas)
        }
    }

    private static func signAppForInstall(_ app: String, certificate: String) throws {
        let usableCertificate = FileManager.default.fileExists(atPath: certificate) ? certificate : ""
        let error = app.withCString { appPath in
            if usableCertificate.isEmpty {
                return vp_sign_app_for_install(appPath, nil)
            }
            return usableCertificate.withCString { vp_sign_app_for_install(appPath, $0) }
        }
        if let error {
            defer { free(error) }
            throw GuestAPIError.operationFailed(String(cString: error))
        }
    }

    private static func fileList(_ path: String) throws -> [String: Any] {
        var result = try listDirectory(path)
        let entries = result["entries"] as? [[String: Any]] ?? []
        result["entries"] = entries.compactMap { entry -> [String: Any]? in
            guard let fullPath = entry["path"] as? String else { return nil }
            var metadata = stat()
            guard lstat(fullPath, &metadata) == 0 else { return nil }
            let kind = metadata.st_mode & mode_t(S_IFMT)
            let isLink = kind == mode_t(S_IFLNK)
            var target = stat()
            let targetsDirectory =
                isLink && stat(fullPath, &target) == 0
                    && target.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR)
            var enriched = entry
            enriched["type"] = isLink ? "link" : kind == mode_t(S_IFDIR) ? "dir" : "file"
            enriched["link_target_dir"] = targetsDirectory
            if kind == mode_t(S_IFDIR) || targetsDirectory,
               let canonicalPath = fullPath.withCString({ realpath($0, nil) })
            {
                enriched["resolved_path"] = String(cString: canonicalPath)
                free(canonicalPath)
            }
            enriched["size"] = metadata.st_size
            enriched["perm"] = String(metadata.st_mode & 0o777, radix: 8)
            enriched["mtime"] = Double(metadata.st_mtimespec.tv_sec)
            return enriched
        }
        return result
    }

}
