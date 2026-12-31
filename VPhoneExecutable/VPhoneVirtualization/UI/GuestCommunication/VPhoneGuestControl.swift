import Darwin
import Foundation
import os
import VPhoneCoreKit

/// The VM UI's direct HTTP client over VSOCK. It does not open a host TCP
/// listener; only --api-listen creates one through VPhoneAPIProxy.
@MainActor
@Observable
final class VPhoneGuestControl {
    enum ControlError: Error, CustomStringConvertible {
        case notConnected
        case unsupportedCapability(String)
        case protocolError(String)
        case guestError(String)
        /// `bootstrap.install` found a completed installation in the guest.
        case bootstrapAlreadyInstalled(String)
        /// The guest's Location Services switch is off, so it has no location to
        /// give an app, a simulated one included.
        case locationServicesOff(String)
        /// The VM is paused (`VPhoneVirtualMachine.pause()`).
        case guestPaused

        var description: String {
            switch self {
            case .notConnected:
                VPhoneLocalization.text("The guest agent is not connected. Wait for it to connect, then try again.")
            case .guestPaused:
                VPhoneLocalization.text("The guest is paused. Resume it, then try again.")
            case let .unsupportedCapability(value): "guest does not support capability: \(value)"
            case let .protocolError(value): "API protocol error: \(value)"
            case let .guestError(value), let .bootstrapAlreadyInstalled(value), let .locationServicesOff(value): value
            }
        }
    }

    /// vphoned refused an `/v1/rpc` call. `body` is its error object as sent;
    /// it came from JSON, so it serializes back unchanged.
    struct GuestRPCFailure: Error, CustomStringConvertible, @unchecked Sendable {
        let body: [String: Any]

        var message: String {
            body["message"] as? String ?? "Guest operation failed"
        }

        var description: String {
            message
        }
    }

    struct ClipboardContent {
        let text: String?
        let types: [String]
        let hasImage: Bool
        let changeCount: Int
        let imageData: Data?
    }

    // Windows observe the connection state below; transport state is not UI.
    @ObservationIgnored var transport: VPhoneGuestTransport?
    @ObservationIgnored let connectionPool = VPhoneHTTPConnectionPool()
    @ObservationIgnored var monitor: Task<Void, Never>?
    @ObservationIgnored var orderedInput: Task<Void, Never>?
    @ObservationIgnored var orderedLocation: Task<Void, Never>?
    @ObservationIgnored var locationGeneration: UInt64 = 0
    @ObservationIgnored var isHomePodGuest = false
    @ObservationIgnored var isHomeViewGuest = false
    private(set) var isConnected = false
    private(set) var guestCapabilities: [String] = []
    private(set) var guestIPAddress: String?
    private(set) var guestIOSVersion: String?
    @ObservationIgnored var guestBinaryURL: URL?
    /// The bundled vphoned's hash, kept between probes (VPhoneFileDigestCache).
    @ObservationIgnored var guestBinaryDigest = VPhoneFileDigestCache()
    @ObservationIgnored var onConnect: (([String]) -> Void)?
    @ObservationIgnored var onDisconnect: (() -> Void)?
    /// What en0 should be configured as, from the manifest. Applied on every
    /// connect, so a guest that was changed while the host was away is put back.
    @ObservationIgnored var guestIPv4Setting: VPhoneGuestIPv4Setting?
    /// The guest's mDNS name from the manifest, applied on every connect; nil
    /// puts back a name vphoned replaced, and leaves any other alone.
    @ObservationIgnored var guestLocalHostName: String?
    /// The guest's device name, the VM's name, applied on every connect; nil
    /// gives the guest its own back.
    @ObservationIgnored var guestDeviceName: String?
    /// Names the guest resolves locally, worked out on each connect (the Mac's
    /// name can change while the VM runs). Nil sends nothing.
    @ObservationIgnored var guestStaticNames: (() -> [VPhoneNetworking.StaticName])?
    /// Whether to wake the guest and dismiss its Lock Screen when a vphoned
    /// that has just started connects, from the manifest. Read at each connect,
    /// so a change from the menu holds from the next guest start.
    @ObservationIgnored var unlocksAtStartup = false
    /// Whether the bundle's /usr/lib hooks are kept in step with the guest.
    /// Off for an Apple TV: its preset leaves the environment out, and the
    /// iOS hooks have no tvOS port.
    @ObservationIgnored var syncsGuestEnvironment = true
    /// Whether the Mac's location is forwarded to the guest, from the manifest.
    /// The VM window's Location menu starts from it and writes it back.
    @ObservationIgnored var syncsHostLocation = false
    /// Called on the main actor when a `location.set` or `location.clear` fails.
    @ObservationIgnored var onLocationFailure: ((Error) -> Void)?
    /// The `instance` of the last vphoned connected to. Kept across
    /// disconnects: a lost probe reconnects to the same vphoned, which is not
    /// a start. Guest counters such as the clipboard's change count start
    /// again with each instance.
    @ObservationIgnored private(set) var connectedInstance: String?
    /// Set while the VM is paused with `VPhoneVirtualMachine.pause()`. Requests
    /// fail at once instead of waiting for the guest: one held until the resume
    /// would act on what the host knew at the pause, such as the Mac's time
    /// for the clock. The probe waits too, so a pause is not a disconnect.
    @ObservationIgnored var isGuestPaused = false
    /// Called whenever the address the guest reports changes, nil on disconnect.
    @ObservationIgnored var onGuestIPAddressChange: ((String?) -> Void)?

    /// The guest interface orientation: the one the window last read, or the
    /// one a menu rotation turned it to. Nil until one is known, and again
    /// once a disconnect has lasted `orientationHold`.
    var interfaceOrientation: VPhoneDisplayOrientation? {
        didSet {
            guard interfaceOrientation != oldValue else { return }
            for observer in orientationObservers {
                observer(interfaceOrientation)
            }
        }
    }

    /// The way the guest device is held, in the interface degrees that match
    /// it: the one the window last read, or the one a menu rotation is
    /// turning it to. It differs from `interfaceOrientation` while the app in
    /// front or the rotation lock keeps the interface from following. Nil
    /// when the guest publishes none (no gravity provider, an older vphoned).
    @ObservationIgnored var deviceOrientation: VPhoneDisplayOrientation?

    /// How long the orientation outlives a disconnect. A lost probe or a
    /// restarted vphoned is back within a second or two with the guest turned
    /// as it was, and a window that forgot the orientation would turn upright
    /// and back. A guest that restarts stays away longer and shows its boot
    /// screen unturned.
    static let orientationHold: Duration = .seconds(5)
    @ObservationIgnored var orientationExpiry: Task<Void, Never>?
    /// Display replies issued before a disconnect can arrive after it.
    @ObservationIgnored private(set) var connectionGeneration: UInt64 = 0


    /// True while a menu rotation waits for the guest, so the poll does not
    /// turn the window back to an orientation read before the guest turned.
    var isChangingOrientation: Bool {
        pendingRotations > 0
    }

    @ObservationIgnored var pendingRotations = 0
    @ObservationIgnored var rotationGeneration = 0
    @ObservationIgnored var orientationObservers: [(VPhoneDisplayOrientation?) -> Void] = []

    /// The fold's settled angle in degrees (0 closed … 180 open), published
    /// by a successful `display.posture`; nil while none is known, and again
    /// after a disconnect. `foldSweepSeconds` is how long the guest took to
    /// reach it, so a viewer can animate its own fold in step.
    var foldAngle: Double? {
        didSet {
            guard foldAngle != oldValue else { return }
            for observer in foldObservers {
                observer(foldAngle, foldSweepSeconds)
            }
        }
    }

    var foldSweepSeconds: Double = 0

    /// The position the last posture named, for callers that size something
    /// by screen state (the fold's boot-time panel) rather than by angle.
    var foldPosition: VPhoneFoldPosition? {
        didSet {
            guard foldPosition != oldValue else { return }
            for observer in foldPositionObservers {
                observer(foldPosition)
            }
        }
    }

    /// Folds this window asked for that have not answered yet.
    @ObservationIgnored var foldRequestsInFlight = 0

    @ObservationIgnored var foldObservers: [(Double?, Double) -> Void] = []
    @ObservationIgnored var foldPositionObservers: [(VPhoneFoldPosition?) -> Void] = []

    /// True while the guest will show Setup Assistant, from `/v1/health`.
    /// False when disconnected.
    private(set) var isSetupAssistantPending = false {
        didSet {
            for observer in setupAssistantObservers {
                observer(isSetupAssistantPending)
            }
        }
    }

    @ObservationIgnored var setupAssistantObservers: [(Bool) -> Void] = []

    /// Whether vphoned injects touches as digitizer events (`input.touch`).
    /// The VM window sends every touch this way whatever the iOS version:
    /// the guest's AppleVirtIOInput drives only keyboards, mice and
    /// trackpads, so the session's virtio touchscreen is no touchscreen to
    /// iOS and a tap sent to it never arrives.
    var supportsGuestTouch: Bool {
        isConnected && guestCapabilities.contains("touch")
    }

    func connect(transport: VPhoneGuestTransport) {
        connectionPool.reset()
        self.transport = transport
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                await self?.probe()
                try? await Task.sleep(for: .seconds(self?.isConnected == true ? 3 : 1))
            }
        }
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        orderedInput?.cancel()
        orderedInput = nil
        openScroll = nil
        pendingPointer = nil
        openPointerPress = nil
        heldPointerButtons = 0
        orderedLocation?.cancel()
        orderedLocation = nil
        connectionPool.reset()
        transport = nil
        setDisconnected()
        forgetOrientation()
    }

    func applyAgentUpdate(hash: String) async throws {
        do {
            _ = try await rpc("agent.apply_update", params: ["sha256": hash], limits: .agentUpdate)
        } catch let failure as GuestRPCFailure
            where failure.body["code"] as? String == "invalid_operation" && failure.message == "Could not install update"
        {
            // Older guests can create a URL cache at the proxy's fixed executable path.
            // Preserve only a recognizable cache and let the next probe recheck the digest.
            let root = "/var/root/Library/Caches"
            let path = root + "/vphoned"
            let siblings = try await listFiles(path: root)
            guard let target = siblings.first(where: { $0["name"] as? String == "vphoned" }),
                  target["type"] as? String == "dir", target["is_symlink"] as? Bool == false,
                  !siblings.contains(where: { $0["name"] as? String == "vphoned.urlcache" })
            else { throw failure }

            let entries = try await listFiles(path: path)
            let types = ["Cache.db": "file", "Cache.db-shm": "file", "Cache.db-wal": "file",
                         "Cache.db-journal": "file", "fsCachedData": "dir"]
            guard entries.contains(where: { $0["name"] as? String == "Cache.db" }),
                  entries.allSatisfy({ entry in
                      guard let name = entry["name"] as? String, let type = types[name] else { return false }
                      return entry["type"] as? String == type && entry["is_symlink"] as? Bool == false
                  })
            else { throw failure }

            try Task.checkCancellation()
            try await renameFile(from: path, to: path + ".urlcache")
            print("[control] moved vphoned URL cache to \(path).urlcache; retrying update on the next probe")
        }
    }

    func probe() async {
        guard !isGuestPaused else { return }
        do {
            let response: VPhoneHTTPResponse
            do {
                response = try await http(method: "GET", path: "/v1/health", limits: isConnected ? .rpc : .probe)
            } catch where isConnected && !Task.isCancelled {
                // Older vphoned builds can refuse a connection while checking
                // their send buffer. Retry once before marking a connected
                // guest unavailable. State-changing RPCs are not retried.
                response = try await http(method: "GET", path: "/v1/health")
            }
            try Task.checkCancellation()
            guard response.status == 200 else {
                throw ControlError.protocolError("GET /v1/health returned HTTP \(response.status)")
            }
            guard let info = try JSONSerialization.jsonObject(with: response.body) as? [String: Any],
                  info["api_version"] as? Int == 1
            else {
                throw ControlError.protocolError("incompatible guest API")
            }
            if let binary = guestBinaryURL,
               let hash = guestBinaryDigest.sha256(of: binary),
               hash != info["binary_hash"] as? String,
               let data = try? Data(contentsOf: binary, options: .mappedIfSafe)
            {
                print("[control] updating vphoned over HTTP...")
                try await createDirectory(path: "/var/root/Library/Caches")
                try await uploadFile(path: "/var/root/Library/Caches/vphoned.next", data: data)
                try await applyAgentUpdate(hash: hash)
                guard !Task.isCancelled else { return }
                setDisconnected()
                return
            }
            // The probe repeats every few seconds; assign only changes so
            // observing windows do not redraw on every probe.
            let capabilities = info["capabilities"] as? [String] ?? []
            if capabilities != guestCapabilities {
                guestCapabilities = capabilities
            }
            let ip = info["ip"] as? String
            if ip != guestIPAddress {
                guestIPAddress = ip
                onGuestIPAddressChange?(ip)
            }
            let ios = info["ios"] as? String
            if ios != guestIOSVersion {
                guestIOSVersion = ios
            }
            let setupPending = info["setup_pending"] as? Bool ?? false
            if setupPending != isSetupAssistantPending {
                isSetupAssistantPending = setupPending
            }
            if !isConnected {
                cancelOrientationExpiry()
                isConnected = true
                print("[control] connected to vphoned HTTP API (iOS \(guestIOSVersion ?? "?"))")
                onConnect?(guestCapabilities)
                let instance = info["instance"] as? String
                let started = instance == nil || instance != connectedInstance
                connectedInstance = instance
                if started, unlocksAtStartup, capabilities.contains("screen_unlock") {
                    if setupPending {
                        print("[unlock] Setup Assistant is pending; leaving the guest as it is")
                    } else {
                        Task { await unlockAtStartup() }
                    }
                }
                if syncsGuestEnvironment, capabilities.contains("environment_update") {
                    Task { await syncEnvironment() }
                }
                if capabilities.contains("network_ipv4"), let setting = guestIPv4Setting {
                    Task { await applyGuestIPv4(setting) }
                }
                if capabilities.contains("network_hostname") {
                    Task { await applyGuestLocalHostName(guestLocalHostName) }
                }
                if capabilities.contains("device_name") {
                    Task { await applyGuestDeviceName(guestDeviceName) }
                }
                if capabilities.contains("network_static_names"), let entries = guestStaticNames?() {
                    Task { await applyGuestStaticNames(entries) }
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            // A probe sent before a pause goes unanswered until the socket
            // times out, and its retry is refused as paused. Neither says the
            // guest has gone: counting it so would turn a stop of the paused
            // guest into a power-off instead of a resume and shutdown.
            if isGuestPaused { return }
            if !isConnected {
                print("[control] probe failed: \(error)")
            }
            setDisconnected()
        }
    }

    func setDisconnected() {
        connectionPool.reset()
        guard isConnected || !guestCapabilities.isEmpty || guestIPAddress != nil || guestIOSVersion != nil
        else { return }
        let wasConnected = isConnected
        isConnected = false
        connectionGeneration &+= 1
        guestCapabilities = []
        guestIPAddress = nil
        onGuestIPAddressChange?(nil)
        guestIOSVersion = nil
        cancelOrientationExpiry()
        orientationExpiry = Task { [weak self] in
            try? await Task.sleep(for: Self.orientationHold)
            guard !Task.isCancelled, let self, !isConnected else { return }
            forgetOrientation()
        }
        foldAngle = nil
        foldPosition = nil
        foldSweepSeconds = 0
        isSetupAssistantPending = false
        if wasConnected {
            onDisconnect?()
        }
    }


    // MARK: - Input Queue State

    final class Flag { var isSet = false }

    final class PendingTouch {
        var params: [String: Any]
        init(params: [String: Any]) { self.params = params }
    }

    final class PendingPointerPress {
        var point: CGPoint
        var buttons: Int
        init(point: CGPoint, buttons: Int) {
            self.point = point
            self.buttons = buttons
        }
    }

    final class PendingScroll {
        var delta = CGVector.zero
    }

    @ObservationIgnored var heldHIDKeys: [UInt64: ContinuousClock.Instant] = [:]
    @ObservationIgnored var openTouch: PendingTouch?
    @ObservationIgnored var openTouch2: PendingTouch?
    @ObservationIgnored var pointersInFlight = 0
    @ObservationIgnored var pendingPointer: CGPoint?
    @ObservationIgnored var lastPointerSequence: UInt64 = 0
    @ObservationIgnored var heldPointerButtons = 0
    @ObservationIgnored var pointerPressesQueued = 0
    @ObservationIgnored var openPointerPress: PendingPointerPress?
    @ObservationIgnored var openScroll: PendingScroll?

    func isDeveloperModeEnabled() async throws -> Bool {
        try await call("developer_mode.status")["enabled"] as? Bool ?? false
    }

    func sendPing() async throws {
        _ = try await http(method: "GET", path: "/v1/health")
    }

    func guestBinaryHash() async throws -> String {
        let response = try await http(method: "GET", path: "/v1/health")
        let value = try JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        return value?["binary_hash"] as? String ?? "unknown"
    }

    func screenshotJPEG() async throws -> Data {
        let result = try await call("screen.screenshot")
        guard result["mime_type"] as? String == "image/jpeg",
              let encoded = result["data"] as? String,
              let data = Data(base64Encoded: encoded),
              data.starts(with: [0xFF, 0xD8])
        else {
            throw ControlError.protocolError("invalid guest screenshot")
        }
        return data
    }

    /// Retains the UI-facing request shape while all transport and guest
    /// operations use the versioned HTTP API.
    func sendRequest(_ request: [String: Any]) async throws -> ([String: Any], Data?) {
        guard let type = request["t"] as? String else {
            throw ControlError.protocolError("missing operation")
        }
        if type == "file_get" {
            return try await ([:], downloadFile(path: request["path"] as? String ?? ""))
        }
        if type == "clipboard_get" {
            var info = try await call("clipboard.get")
            let image =
                (info["has_image"] as? Bool == true)
                    ? try await http(method: "GET", path: "/v1/clipboard/image", limits: .download).body : nil
            info["ok"] = true
            return (info, image)
        }
        let method: String
        switch type {
        case "devmode": method = "developer_mode.status"
        case "file_list": method = "files.list"
        case "file_mkdir": method = "files.mkdir"
        case "file_delete": method = "files.remove"
        case "file_rename": method = "files.rename"
        case "ipa_install": method = "apps.install"
        case "clipboard_set": method = "clipboard.set"
        case "app_list": method = "apps.list"
        case "app_launch": method = "apps.launch"
        case "app_terminate": method = "apps.terminate"
        case "app_foreground": method = "apps.foreground"
        case "keychain_list": method = "keychain.list"
        case "keychain_add": method = "keychain.add"
        case "keychain_get": method = "keychain.get"
        case "keychain_update": method = "keychain.update"
        case "keychain_delete": method = "keychain.delete"
        case "open_url": method = "apps.open_url"
        case "settings_get": method = "settings.get"
        case "settings_set": method = "settings.set"
        case "low_power_mode": method = "power.low_power_mode"
        default: throw ControlError.protocolError("unknown operation \(type)")
        }
        var params = request
        params.removeValue(forKey: "t")
        var result = try await call(method, params: params)
        if result["ok"] == nil {
            result["ok"] = true
        }
        return (result, nil)
    }

    /// Calls one named vphoned operation over `/v1/rpc` and returns its result object.
    func call(_ method: String, params: [String: Any] = [:], limits: VPhoneHTTPLimits = .rpc) async throws -> [String: Any] {
        do {
            return try await rpc(method, params: params, limits: limits)
        } catch let failure as GuestRPCFailure {
            if failure.body["code"] as? String == "bootstrap_already_installed" {
                throw ControlError.bootstrapAlreadyInstalled(failure.message)
            }
            if failure.body["code"] as? String == "location_services_off" {
                throw ControlError.locationServicesOff(failure.message)
            }
            throw ControlError.guestError(failure.message)
        }
    }

    /// `call` for a paged list method: every row under `key`, read across as
    /// many pages as vphoned needs, where a plain `call` ends at the first 200.
    func callList(_ method: String, key: String, params: [String: Any] = [:]) async throws -> [String: Any] {
        var list = VPhoneGuestPagedList(key: key, params: params)
        var sent = list.firstParams
        while true {
            let reply = try await call(method, params: sent)
            guard let next = try list.take(reply) else {
                return list.result(lastReply: reply)
            }
            sent = next
        }
    }

    /// `call`, with vphoned's refusal kept whole as `GuestRPCFailure`: `code`,
    /// `message` and whatever the command adds (`results`, `reason`, `errno`,
    /// `retryable` …).
    func rpc(_ method: String, params: [String: Any], limits: VPhoneHTTPLimits = .rpc) async throws -> [String: Any] {
        let object: [String: Any] = ["id": UUID().uuidString, "method": method, "params": params]
        let body = try JSONSerialization.data(withJSONObject: object)
        let response = try await http(method: "POST", path: "/v1/rpc", body: body, limits: limits)
        guard let envelope = try JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        else { throw ControlError.protocolError("invalid JSON response") }
        if let error = envelope["error"] as? [String: Any] {
            throw GuestRPCFailure(body: error)
        }
        guard response.status == 200, let result = envelope["result"] as? [String: Any]
        else { throw ControlError.protocolError("missing result (HTTP \(response.status))") }
        return result
    }

    /// A latest-frame read has a short deadline: loss of the guest must blank
    /// the cap instead of leaving a frozen animation lit for an RPC timeout.
    func openGuestStream() async throws -> VPhoneGuestStream {
        guard !isGuestPaused else { throw ControlError.guestPaused }
        guard let transport else { throw ControlError.notConnected }
        let connection = try await transport.connect(toPort: 1339)
        return VPhoneGuestStream(connection: connection)
    }

    func httpError(_ response: VPhoneHTTPResponse) throws -> ControlError {
        let body = try JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        let error = body?["error"] as? [String: Any]
        return .guestError(error?["message"] as? String ?? "HTTP \(response.status)")
    }

    func http(
        method: String,
        path: String,
        body: Data = Data(),
        contentType: String = "application/json",
        limits: VPhoneHTTPLimits = .rpc,
        upload: URL? = nil,
        download: FileHandle? = nil,
    ) async throws -> VPhoneHTTPResponse {
        guard !isGuestPaused else { throw ControlError.guestPaused }
        guard let transport else { throw ControlError.notConnected }
        let canKeepAlive = upload == nil
            && download == nil
            && !path.hasPrefix("/v1/files/content")
            && path != "/v1/clipboard/image"

        if canKeepAlive, let (pooled, generation) = connectionPool.checkout() {
            do {
                let (response, reusable) = try await executeTransaction(
                    connection: pooled,
                    method: method,
                    path: path,
                    body: body,
                    contentType: contentType,
                    limits: limits,
                    upload: nil,
                    download: nil,
                    keepAlive: true,
                    isReusedConnection: true,
                )
                if reusable {
                    connectionPool.checkin(pooled, generation: generation)
                } else {
                    pooled.close()
                }
                return response
            } catch is VPhoneHTTPTransaction.StaleConnectionError {
                pooled.close()
                // Transparently retry once on a fresh connection below.
            } catch {
                pooled.close()
                throw error
            }
        }

        let generation = connectionPool.currentGeneration
        let connection = try await transport.connect(toPort: 1339)
        do {
            let (response, reusable) = try await executeTransaction(
                connection: connection,
                method: method,
                path: path,
                body: body,
                contentType: contentType,
                limits: limits,
                upload: upload,
                download: download,
                keepAlive: canKeepAlive,
                isReusedConnection: false,
            )
            if canKeepAlive, reusable {
                connectionPool.checkin(connection, generation: generation)
            } else {
                connection.close()
            }
            return response
        } catch {
            connection.close()
            throw error
        }
    }

    nonisolated func executeTransaction(
        connection: VPhoneGuestSocketConnection,
        method: String,
        path: String,
        body: Data,
        contentType: String,
        limits: VPhoneHTTPLimits,
        upload: URL?,
        download: FileHandle?,
        keepAlive: Bool,
        isReusedConnection: Bool,
    ) async throws -> (VPhoneHTTPResponse, Bool) {
        let transaction = VPhoneHTTPTransaction(
            connection: connection,
            method: method,
            path: path,
            body: body,
            contentType: contentType,
            limits: limits,
            upload: upload,
            download: download,
            keepAlive: keepAlive,
            isReusedConnection: isReusedConnection,
        )
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let response = try transaction.run()
                    continuation.resume(returning: (response, transaction.canReuseConnection))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

