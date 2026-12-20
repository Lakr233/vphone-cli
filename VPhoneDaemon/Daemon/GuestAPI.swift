import CoreLocation
import CryptoKit
import Darwin
import Foundation
import IcliKit
import IcliSystem
import notify
import UIKit
import VphonedNative

/// The API boundary is deliberately small: named operations and JSON values.
/// IcliKit owns general device work, including app installation and Keychain
/// metadata. vphone signs app code before IcliKit installs it.
enum GuestAPI {
    /// Each request executes independently. A synchronous system service such
    /// as powerd may wait during boot; it must not hold up HID or file requests.
    static let queue = DispatchQueue(
        label: "vphoned.api.operations", qos: .userInitiated,
        attributes: .concurrent,
    )
    static let binaryHash: String = {
        guard let url = Bundle.main.executableURL,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe)
        else { return "unknown" }
        return sha256Hex(data)
    }()

    /// New each time vphoned starts: after a guest boot, a userspace reboot, an
    /// update or a crash. A host tells a vphoned that just started from a
    /// connection it lost and found again by this, not by reconnecting.
    static let instance = UUID().uuidString

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The address the host shows for the guest, from icli's
    /// `"<interface> <address>"` strings: the NIC's (`en0`) IPv4 address,
    /// which is where the host forwards ports to, then a 192.x IPv4 address
    /// (the NAT network), then any other routable IPv4, then a routable IPv6.
    /// Loopback and link-local addresses, which sort first, never qualify.
    static func preferredAddress(_ addresses: [String]) -> String? {
        func routableIPv4(_ host: String) -> Bool {
            !host.contains(":") && !host.hasPrefix("127.") && !host.hasPrefix("169.254.")
        }
        let entries = addresses.map { $0.split(separator: " ", maxSplits: 1).map(String.init) }
        let nic = entries.first { $0.count == 2 && $0[0] == "en0" && routableIPv4($0[1]) }?[1]
        let hosts = entries.compactMap(\.last)
        let ipv4 = hosts.filter(routableIPv4)
        let ipv6 = hosts.filter { $0.contains(":") && $0 != "::1" && !$0.contains("%") && !$0.hasPrefix("fe80:") }
        return nic ?? ipv4.first { $0.hasPrefix("192.") } ?? ipv4.first ?? ipv6.first
    }

    private static let cachedOSName: String =
        GuestRuntimePlatform.isVisionOS ? "visionOS" : GuestRuntimePlatform.productName

    private static let cachedIOSVersion: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }()

    static let cachedMachine: String = GuestVirtualAudioProduct.machine()

    private static let cachedVisionOSCapabilities: [String] =
        GuestRuntimePlatform.visionOSCapabilities + scriptCapabilities() + visionOSImmersionCapabilities

    private static let cachedIOSPrefixCapabilities: [String] = [
        "touch",
        "touch2",
        "touch_edge",
        "hid",
        "apps",
        "ota_system_apps",
        "url",
        "files",
        "clipboard",
        "location",
        "keychain",
        "keychain_edit",
        "ipa_install",
        "bootstrap_install",
        "bootstrap_packages",
        "bootstrap_uninstall",
        "port_forward",
        "camera",
        "screenshot",
        "device_info",
        "display",
        "display_layout",
        "display_capture_active",
        "display_orientation",
        "display_auto_lock",
        "device_pose",
        "screen_unlock",
        "audio",
        "input_gestures",
        "ui_inspection",
        "processes",
        "services",
        "service_profile",
        "service_kickstart",
        "logs",
        "network_capture",
        "app_details",
        "system_app_removal",
        "system_control",
        "system_shutdown",
        "file_tools",
        "apfs_snapshots",
        "files_app_drop",
        "packages",
        "environment_update",
        "udid_override",
        "setup_skip",
        "setup_settle",
        "network_ipv4",
        "network_hostname",
        "device_name",
        "network_static_names",
        "network_resolve",
        "timezone",
        "clock",
        "audio_host_latency",
        "motion_gyroscope",
        "motion_gyroscope_toggle",
        "cellular_services",
        "motion_attitude",
        "motion_vectors",
        "motion_altimeter",
        "benchmark",
        "methods",
    ]

    private static let cachedIOSSuffixCapabilities: [String] =
        scriptCapabilities() + GuestHomePodDisplay.capabilities
            + GuestHomePodDebug.capabilities + GuestHomeViewDistance.capabilities + GuestCryptex.capabilities

    private static let cachedIOSCapabilitiesWithoutPointer: [String] =
        cachedIOSPrefixCapabilities + cachedIOSSuffixCapabilities

    private static let cachedIOSCapabilitiesWithPointer: [String] =
        cachedIOSPrefixCapabilities + ["pointer_scroll", "pointer_buttons"] + cachedIOSSuffixCapabilities

    private final class HealthCacheState: @unchecked Sendable {
        let lock = NSLock()
        var pointerEnabled: Bool?
        var preferredIP: String?
        var preferredIPUpdatedAt: UInt64 = 0
        var preferredIPGeneration: UInt64 = 0
        var networkNotifyRegistered = false
        var networkNotifyToken: Int32 = -1
    }

    private static let healthCache = HealthCacheState()
    private static let networkAddressCacheTTL: UInt64 = 15_000_000_000

    static func invalidatePointerCapabilitiesCache() {
        healthCache.lock.withLock { healthCache.pointerEnabled = nil }
    }

    static func invalidateNetworkAddressCache() {
        healthCache.lock.withLock {
            healthCache.preferredIPUpdatedAt = 0
            healthCache.preferredIPGeneration &+= 1
        }
    }

    private static func cachedPreferredAddress() -> String {
        let cached: (ip: String?, generation: UInt64) = healthCache.lock.withLock {
            if !healthCache.networkNotifyRegistered {
                healthCache.networkNotifyRegistered = true
                if notify_register_check("com.apple.system.config.network_change", &healthCache.networkNotifyToken) != 0 {
                    healthCache.networkNotifyToken = -1
                }
            }
            var changed: Int32 = 0
            if healthCache.networkNotifyToken >= 0 {
                notify_check(healthCache.networkNotifyToken, &changed)
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if changed == 0,
               let ip = healthCache.preferredIP,
               healthCache.preferredIPUpdatedAt > 0,
               now >= healthCache.preferredIPUpdatedAt,
               now - healthCache.preferredIPUpdatedAt < networkAddressCacheTTL
            {
                return (ip, healthCache.preferredIPGeneration)
            }
            return (nil, healthCache.preferredIPGeneration)
        }
        if let ip = cached.ip {
            return ip
        }
        let resolved = preferredAddress(networkInfo()["addresses"] as? [String] ?? []) ?? ""
        let stamped = DispatchTime.now().uptimeNanoseconds
        healthCache.lock.withLock {
            if healthCache.preferredIPGeneration == cached.generation {
                healthCache.preferredIP = resolved
                healthCache.preferredIPUpdatedAt = stamped
            }
        }
        return resolved
    }

    static func health() -> [String: Any] {
        let ip = cachedPreferredAddress()
        let capabilities = GuestRuntimePlatform.isVisionOS
            ? cachedVisionOSCapabilities
            : (hasPointerCapabilities() ? cachedIOSCapabilitiesWithPointer : cachedIOSCapabilitiesWithoutPointer)
        return [
            "name": "vphoned",
            "api_version": 1,
            "status": "ok",
            "os": cachedOSName,
            "binary_hash": binaryHash,
            "instance": instance,
            "ios": cachedIOSVersion,
            "ip": ip,
            "setup_pending": GuestRuntimePlatform.isVisionOS ? false : setupAssistantPending(),
            "mobilegestalt_restart_pending": GuestMobileGestaltCache.restartPending(),
            "capabilities": capabilities,
        ]
    }

    /// iPadOS accepts a pointing device directly. iPhones normally need
    /// AssistiveTouch, but may explicitly opt in to host pointer forwarding.
    /// Advertising the transport does not promise that iOS consumes it.
    private static func hasPointerCapabilities() -> Bool {
        if cachedMachine.hasPrefix("iPad") { return true }
        guard cachedMachine.hasPrefix("iPhone") else { return false }
        if let cached = healthCache.lock.withLock({ healthCache.pointerEnabled }) {
            return cached
        }
        let enabled: Bool
        if let preference = try? readPreference(domain: "com.vphone.vphoned", key: "iPhonePointerEnabled"),
           preference["type"] as? String == "bool",
           preference["value"] as? Bool == true
        {
            enabled = true
        } else {
            enabled = false
        }
        healthCache.lock.withLock { healthCache.pointerEnabled = enabled }
        return enabled
    }

    static func execute(method: String, params: [String: Any]) throws -> [String: Any] {
        try GuestMethodArea.dispatch(areas, method: method, params: params, observer: { try liveObservation() })
    }

    /// `screen.screenshot`. Without options the capture is base64-encoded as it
    /// is; otherwise the daemon crops, scales and encodes it, so only the final
    /// image crosses vsock.
    private static func sizedScreenshot(_ options: GuestScreenshotSizing.Options) throws -> [String: Any] {
        let screen = screenInfo()
        guard let pointWidth = (screen["width"] as? NSNumber)?.doubleValue,
              let pointHeight = (screen["height"] as? NSNumber)?.doubleValue,
              pointWidth > 0, pointHeight > 0
        else {
            throw GuestAPIError.operationFailed("screenshot failed: the screen size is unknown")
        }
        var capture: [String: Any]
        do { capture = try takeScreenshot(base64: options.isEmpty, nativeResolution: true) } catch {
            throw GuestAPIError.operationFailed("screenshot capture failed: \(error)")
        }
        if !options.isEmpty {
            guard let path = capture["path"] as? String else {
                throw GuestAPIError.operationFailed("screenshot capture failed: no scratch file")
            }
            defer { try? FileManager.default.removeItem(atPath: path) }
            do { capture["jpeg"] = try Data(contentsOf: URL(fileURLWithPath: path)) } catch {
                throw GuestAPIError.operationFailed("screenshot read failed: \(error.localizedDescription)")
            }
        }
        return try GuestScreenshotSizing.reply(
            capture: capture,
            options: options,
            pointSize: (Double(pointWidth), Double(pointHeight)),
        )
    }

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
                throw GuestAPIError.invalidRequest("visionOS currently supports the rootless Irisin layout only", hint: "Pass layout: rootless")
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
                    else { throw GuestAPIError.invalidRequest("long_press requires a boolean down and 16-bit page and usage") }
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
            guard actual == expected else { throw GuestAPIError.invalidRequest("The update is damaged. Try again.", hint: "Upload the update again, then repeat with its SHA-256") }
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

    /// The LaunchServices records `apps.list` reports: those with a bundle
    /// identifier. `setup.settle` counts this list, not icli's `count`, which
    /// was one higher than `apps.list` on an iOS 27 guest.
    static func listedApps() throws -> [[String: Any]] {
        try (listApps()["apps"] as? [[String: Any]] ?? []).filter {
            !(($0["bundle_id"] as? String) ?? "").isEmpty
        }
    }

    static func jailbreakInfo() -> [String: Any] {
        func isDirectory(_ path: String) -> Bool {
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
        }

        // The bootstrap vphoned installed itself, by its completion record.
        // The probes below look for a jailbreak's own traces, and a RootHide
        // root vphoned made has none: vphoned is on the system volume, away
        // from any .jbroot link or libroot library, and vphone's SystemHook
        // has no get_jbroot.
        if let installation = try? GuestIrisinInstaller.completedBootstrap(), isDirectory(installation.root) {
            return ["layout": installation.layout, "jbroot": installation.root, "source": "vphoned bootstrap"]
        }

        // A foreign RootHide can expose its root through its injected hook even
        // when vphoned has no adjacent .jbroot or libroot library.
        if let hook = dlopen("systemhook.dylib", RTLD_NOLOAD) {
            defer { dlclose(hook) }
            if let symbol = dlsym(hook, "get_jbroot") {
                typealias GetRoot = @convention(c) () -> UnsafePointer<CChar>?
                if let prefix = unsafeBitCast(symbol, to: GetRoot.self)() {
                    let path = String(cString: prefix)
                    if path.hasPrefix("/"), path != "/", isDirectory(path) {
                        return ["layout": "roothide", "jbroot": path, "source": "systemhook"]
                    }
                }
            }
        }

        let root = JailbreakRoot.current
        if let layout = root.layout, layout != .rootful, isDirectory(root.jbroot) {
            return ["layout": layout.rawValue, "jbroot": root.jbroot, "source": root.source]
        }
        if isDirectory("/var/jb") {
            return ["layout": "rootless", "jbroot": "/var/jb", "source": "filesystem /var/jb"]
        }
        var rootMount = statfs()
        if statfs("/", &rootMount) == 0, rootMount.f_flags & UInt32(MNT_RDONLY) == 0 {
            return ["layout": "rootful", "jbroot": "/", "source": "root mount"]
        }
        return ["layout": NSNull(), "jbroot": NSNull(), "source": "not detected"]
    }

    static func string(_ params: [String: Any], _ key: String) throws -> String {
        guard let value = params[key] as? String, !value.isEmpty else {
            throw GuestAPIError.invalidRequest("\(key) is required", hint: "Pass \(key) as a non-empty string")
        }
        return value
    }

    static func integer(_ params: [String: Any], _ key: String) throws -> Int {
        guard let value = params[key] as? NSNumber else {
            throw GuestAPIError.invalidRequest("\(key) must be an integer")
        }
        return value.intValue
    }

    static func number(_ params: [String: Any], _ key: String, default fallback: Double = .nan) -> Double {
        if let value = params[key] as? NSNumber {
            return value.doubleValue
        }
        if let value = params[key] as? String, let number = Double(value) {
            return number
        }
        return fallback
    }

    static func optionalString(_ params: [String: Any], _ key: String) -> String? {
        guard let value = params[key] as? String, !value.isEmpty else { return nil }
        return value
    }

    static func bool(_ params: [String: Any], _ key: String, default fallback: Bool = false) -> Bool {
        GuestMethodArea.flag(params, key, default: fallback)
    }

    static func requiredNumber(_ params: [String: Any], _ key: String) throws -> Double {
        let value = number(params, key)
        guard value.isFinite else { throw GuestAPIError.invalidRequest("\(key) must be a number") }
        return value
    }

    /// Digitizer phase codes for vphoned's own multi-finger injection path.
    /// icli keeps its equivalent mapping module-internal, and these are the
    /// values the private digitizer entry points take: 0 down, 1 move, 3 up.
    static func touchPhaseCode(_ phase: TouchPhase) -> Int32 {
        switch phase {
        case .down: 0
        case .move: 1
        case .up: 3
        }
    }

    private static let schemeApprovalDomain = "com.apple.launchservices.schemeapproval"
    private static let schemeApprovalPrefix = "/private/var/root/Library/Caches/vphoned-->"

    /// True when LaunchServices registers `bundleID` as an Apple (System) app,
    /// which iOS never asks "Open in app?" about. A missing class, record or
    /// error counts as not exempt.
    private static func isPromptExempt(_ bundleID: String) -> Bool {
        guard let cls = NSClassFromString("LSApplicationRecord"),
              let allocated = (cls as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue()
        else { return false }
        let selector = NSSelectorFromString("initWithBundleIdentifier:allowPlaceholder:error:")
        guard allocated.responds(to: selector) else { return false }
        typealias Init = @convention(c) (AnyObject, Selector, NSString, Bool, UnsafeMutablePointer<NSError?>?) -> Unmanaged<AnyObject>?
        let imp = unsafeBitCast(class_getMethodImplementation(type(of: allocated), selector), to: Init.self)
        var error: NSError?
        guard let record = imp(allocated, selector, bundleID as NSString, false, &error)?.takeRetainedValue() as? NSObject,
              error == nil
        else { return false }
        return record.value(forKey: "isAppleInternal") as? Bool ?? false
    }

    /// Open `url`, working around iOS's "Open in app?" alert for third-party
    /// apps, which blocks the open until someone answers it. Without a
    /// `bundleID` this is a plain open. With one, an Apple-exempt app or an
    /// already approved scheme opens normally; `approve` first stores the
    /// per-scheme approval; anything else fires the open in the background so
    /// the alert appears and replies at once, telling the caller to tap Open.
    private static func openURLChecked(_ url: String, bundleID: String?, approve: Bool) throws -> [String: Any] {
        guard let bundleID else { return try openAppURL(url, bundleID: nil) }
        guard let scheme = URL(string: url)?.scheme, !scheme.isEmpty else {
            throw GuestAPIError.invalidRequest(
                "url needs a scheme when bundle_id is given: \(url)",
                hint: "Pass a full URL such as https://example.com/ or amazon://",
            )
        }
        let key = schemeApprovalPrefix + scheme
        if !isPromptExempt(bundleID) {
            if approve {
                _ = try writePreference(domain: schemeApprovalDomain, key: key, value: .string(bundleID))
            } else if (try? readPreference(domain: schemeApprovalDomain, key: key))?["value"] as? String != bundleID {
                DispatchQueue.global().async { _ = try? openAppURL(url, bundleID: bundleID) }
                return ["url": url, "bundle_id": bundleID, "msg": "You must tap Open on the phone"]
            }
        }
        return try openAppURL(url, bundleID: bundleID).merging(["msg": "URL launched"]) { $1 }
    }
}
