import CoreFoundation
import Foundation
import IOKit.ps

// MARK: - Battery Controller

/// Coordinates synthetic battery state (`AvpPowerSourceDevice` `0x106b:0x1a07`)
/// and guest Low Power Mode sync across windowed and headless VM sessions.
///
/// Owned by `VPhoneVirtualMachineAppDelegate` so manual battery overrides
/// chosen from the menu bar or `vphone.sock` survive in-guest reboots.
@MainActor
final class VPhoneBatteryController {
    struct PowerReading: Equatable, Sendable {
        var charge: Double
        var externalPower: Bool
        var isCharging: Bool

        var isFullyCharged: Bool {
            externalPower && !isCharging && charge >= 100.0
        }
    }

    enum ManualConnectivity: Int, CaseIterable, Equatable, Sendable {
        /// External power connected; actively charging when `charge < 100%`
        /// (full on external power at `100%`).
        case charging = 1
        /// Disconnected from external power (discharging on battery).
        case unplugged = 2
        /// External power connected without charging (e.g. 80% charge-limit hold).
        case pluggedInNotCharging = 3

        func makeReading(charge: Double) -> PowerReading {
            let clamped = VPhoneBatteryController.clampCharge(charge)
            return switch self {
            case .charging:
                PowerReading(charge: clamped, externalPower: true, isCharging: clamped < 100.0)
            case .pluggedInNotCharging:
                PowerReading(charge: clamped, externalPower: true, isCharging: false)
            case .unplugged:
                PowerReading(charge: clamped, externalPower: false, isCharging: false)
            }
        }
    }

    enum PowerStateToken: String, Equatable, Sendable {
        case charging = "charging"
        case pluggedInFull = "plugged in, full"
        case pluggedInNotCharging = "plugged in, not charging"
        case unplugged = "unplugged"
    }

    enum HostSyncStatusSummary: Equatable, Sendable {
        case noHostBattery
        case battery(chargePercent: Int, state: PowerStateToken, lowPowerMode: Bool)
    }

    enum ControlError: LocalizedError, CustomStringConvertible, Equatable {
        case noInternalBattery
        case invalidParameter(String)

        var errorDescription: String? {
            switch self {
            case .noInternalBattery:
                "This guest device is mains-powered and has no internal battery."
            case let .invalidParameter(message):
                message
            }
        }

        var description: String { errorDescription ?? "battery control error" }
    }

    private final class RunLoopCallbackBox: @unchecked Sendable {
        private let handler: @Sendable () -> Void

        init(handler: @escaping @Sendable () -> Void) {
            self.handler = handler
        }

        func notify() {
            handler()
        }
    }

    static let presetLevels: [Int] = [100, 75, 50, 25, 10, 5]

    let hasInternalBattery: Bool
    let supportsLowPowerModeSync: Bool

    private(set) var syncWithHost: Bool
    private(set) var manualCharge: Double = 100.0
    private(set) var manualConnectivity: ManualConnectivity = .charging
    private(set) var currentReading: PowerReading
    private(set) var hostHasBattery = true

    var onStateChange: (() -> Void)?

    private let readHostBattery: () -> PowerReading?
    private let readHostLowPowerMode: () -> Bool
    private let observeSystemNotifications: Bool

    private var applyToVM: ((PowerReading) -> Void)?
    private var isGuestConnected: (() -> Bool)?
    private var applyLowPowerModeToGuest: ((Bool) async throws -> Void)?
    private var bindGeneration: UInt64 = 0
    private var lastLoggedReading: PowerReading?
    private var lowPowerSyncTask: Task<Void, Never>?

    private var powerSourceRunLoopSource: CFRunLoopSource?
    private var powerSourceBoxPtr: UnsafeMutableRawPointer?
    private var lowPowerObserver: (any NSObjectProtocol)?

    init(
        hasInternalBattery: Bool,
        supportsLowPowerModeSync: Bool,
        observeSystemNotifications: Bool = true,
        readHostBattery: @escaping () -> PowerReading? = VPhoneBatteryController.systemHostBatteryReading,
        readHostLowPowerMode: @escaping () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled },
    ) {
        self.hasInternalBattery = hasInternalBattery
        self.supportsLowPowerModeSync = hasInternalBattery && supportsLowPowerModeSync
        self.syncWithHost = hasInternalBattery
        self.currentReading = hasInternalBattery
            ? PowerReading(charge: 100.0, externalPower: true, isCharging: false)
            : PowerReading(charge: 0.0, externalPower: true, isCharging: false)
        self.observeSystemNotifications = observeSystemNotifications
        self.readHostBattery = readHostBattery
        self.readHostLowPowerMode = readHostLowPowerMode
    }

    // MARK: - VM Session Binding

    func bind(
        applyToVM: @escaping (PowerReading) -> Void,
        isGuestConnected: @escaping () -> Bool,
        applyLowPowerModeToGuest: @escaping (Bool) async throws -> Void,
    ) {
        bindGeneration &+= 1
        lastLoggedReading = nil
        self.applyToVM = applyToVM
        self.isGuestConnected = isGuestConnected
        self.applyLowPowerModeToGuest = applyLowPowerModeToGuest

        guard hasInternalBattery else {
            stopMonitoring()
            onStateChange?()
            return
        }

        if syncWithHost {
            startMonitoringIfNeeded()
            syncBatteryFromHost()
            syncLowPowerModeIfConnected()
        } else {
            stopMonitoring()
            applyManualReading()
        }
    }

    /// Detaches callbacks across an in-process VM restart while keeping
    /// `syncWithHost`, `manualCharge`, and `manualConnectivity`.
    func unbindForRestart() {
        bindGeneration &+= 1
        lowPowerSyncTask?.cancel()
        lowPowerSyncTask = nil
        applyToVM = nil
        isGuestConnected = nil
        applyLowPowerModeToGuest = nil
        onStateChange = nil
        stopMonitoring()
    }

    func stop() {
        unbindForRestart()
    }

    /// Invoked from `VPhoneGuestControl.onConnect` in both windowed and headless modes.
    func guestDidConnect() {
        guard hasInternalBattery, syncWithHost else { return }
        syncBatteryFromHost()
        syncLowPowerModeIfConnected()
    }

    // MARK: - Host Sync & Manual Controls

    func setSyncWithHost(_ enabled: Bool) {
        guard hasInternalBattery else { return }
        guard syncWithHost != enabled else {
            if enabled {
                syncBatteryFromHost()
                syncLowPowerModeIfConnected()
            } else {
                applyManualReading()
            }
            return
        }
        syncWithHost = enabled
        print("[battery] host sync \(enabled ? "enabled" : "disabled")")
        if enabled {
            startMonitoringIfNeeded()
            syncBatteryFromHost()
            syncLowPowerModeIfConnected()
        } else {
            lowPowerSyncTask?.cancel()
            lowPowerSyncTask = nil
            stopMonitoring()
            applyManualReading()
        }
    }

    func setManualLevel(_ charge: Double) {
        guard hasInternalBattery else { return }
        manualCharge = Self.clampCharge(charge)
        if syncWithHost {
            syncWithHost = false
            lowPowerSyncTask?.cancel()
            lowPowerSyncTask = nil
            stopMonitoring()
        }
        applyManualReading()
    }

    func setManualConnectivity(_ connectivity: ManualConnectivity) {
        guard hasInternalBattery else { return }
        manualConnectivity = connectivity
        if syncWithHost {
            syncWithHost = false
            lowPowerSyncTask?.cancel()
            lowPowerSyncTask = nil
            stopMonitoring()
        }
        applyManualReading()
    }

    func setManual(charge: Double, externalPower: Bool, isCharging: Bool?) {
        guard hasInternalBattery else { return }
        let clamped = Self.clampCharge(charge)
        let mode: ManualConnectivity
        if !externalPower {
            mode = .unplugged
        } else if let isCharging {
            mode = isCharging ? .charging : .pluggedInNotCharging
        } else {
            mode = .charging
        }
        manualCharge = clamped
        manualConnectivity = mode
        if syncWithHost {
            syncWithHost = false
            lowPowerSyncTask?.cancel()
            lowPowerSyncTask = nil
            stopMonitoring()
        }
        applyManualReading()
    }

    func syncBatteryFromHost() {
        guard hasInternalBattery, syncWithHost else { return }
        let reading: PowerReading
        if let host = readHostBattery() {
            hostHasBattery = true
            let clamped = Self.clampCharge(host.charge)
            reading = PowerReading(
                charge: clamped,
                externalPower: host.externalPower,
                isCharging: host.externalPower && host.isCharging,
            )
        } else {
            hostHasBattery = false
            reading = PowerReading(charge: 100.0, externalPower: true, isCharging: false)
        }
        currentReading = reading
        applyToVM?(reading)
        if lastLoggedReading != reading {
            lastLoggedReading = reading
            print(
                "[battery] sync \(Int(reading.charge.rounded()))%, "
                    + "external=\(reading.externalPower), charging=\(reading.isCharging)",
            )
        }
        onStateChange?()
    }

    func handleHostLowPowerModeNotification() {
        guard hasInternalBattery, syncWithHost else { return }
        onStateChange?()
        syncLowPowerModeIfConnected()
    }

    private var needsLowPowerSync = false

    private func syncLowPowerModeIfConnected() {
        guard hasInternalBattery, syncWithHost, supportsLowPowerModeSync else { return }
        guard isGuestConnected?() == true, applyLowPowerModeToGuest != nil else { return }
        needsLowPowerSync = true
        guard lowPowerSyncTask == nil else { return }
        let generation = bindGeneration
        lowPowerSyncTask = Task { @MainActor [weak self] in
            defer { self?.lowPowerSyncTask = nil }
            while let self, !Task.isCancelled, self.needsLowPowerSync,
                  self.bindGeneration == generation,
                  self.hasInternalBattery, self.syncWithHost,
                  self.isGuestConnected?() == true,
                  let applyLowPower = self.applyLowPowerModeToGuest
            {
                self.needsLowPowerSync = false
                let enabled = self.readHostLowPowerMode()
                do {
                    try await applyLowPower(enabled)
                    guard !Task.isCancelled,
                          self.bindGeneration == generation,
                          self.syncWithHost
                    else { return }
                    self.onStateChange?()
                    print("[battery] sync LPM: \(enabled)")
                } catch {
                    guard !Task.isCancelled else { return }
                    print("[battery] sync LPM failed: \(error)")
                }
            }
        }
    }

    private func applyManualReading() {
        guard hasInternalBattery else { return }
        let reading = manualConnectivity.makeReading(charge: manualCharge)
        currentReading = reading
        applyToVM?(reading)
        lastLoggedReading = reading
        print(
            "[battery] set \(Int(reading.charge.rounded()))%, "
                + "external=\(reading.externalPower), charging=\(reading.isCharging)",
        )
        onStateChange?()
    }

    // MARK: - Status & Host Automation (`vphone.sock`)

    var hostSyncStatusSummary: HostSyncStatusSummary {
        guard hostHasBattery else { return .noHostBattery }
        let token: PowerStateToken = if !currentReading.externalPower {
            .unplugged
        } else if currentReading.isCharging {
            .charging
        } else if currentReading.charge >= 100.0 {
            .pluggedInFull
        } else {
            .pluggedInNotCharging
        }
        let showLowPower = supportsLowPowerModeSync && readHostLowPowerMode()
        return .battery(
            chargePercent: Int(currentReading.charge.rounded()),
            state: token,
            lowPowerMode: showLowPower,
        )
    }

    var statusDictionary: [String: Any] {
        guard hasInternalBattery else {
            return [
                "has_battery": false,
                "external_power": true,
                "is_charging": false,
                "fully_charged": false,
                "sync_with_host": false,
            ]
        }
        var dict: [String: Any] = [
            "has_battery": true,
            "charge": currentReading.charge,
            "external_power": currentReading.externalPower,
            "is_charging": currentReading.isCharging,
            "fully_charged": currentReading.isFullyCharged,
            "sync_with_host": syncWithHost,
            "low_power_mode_sync_supported": supportsLowPowerModeSync,
        ]
        if syncWithHost {
            dict["host_has_battery"] = hostHasBattery
            if supportsLowPowerModeSync {
                dict["host_low_power_mode"] = readHostLowPowerMode()
            }
        }
        return dict
    }

    func applyAutomationCommand(_ json: [String: Any]) throws -> [String: Any] {
        let sync = try Self.extractBool(from: json, key: "sync")
        let charge = try Self.extractDouble(from: json, key: "charge")
        let externalPower = try Self.extractBool(from: json, key: "external_power")
        let charging = try Self.extractBool(from: json, key: "charging")

        let hasManualFields = charge != nil || externalPower != nil || charging != nil
        guard sync != nil || hasManualFields else {
            return statusDictionary
        }

        guard hasInternalBattery else {
            throw ControlError.noInternalBattery
        }

        if let charge, charge < 0.0 || charge > 100.0 {
            throw ControlError.invalidParameter("battery charge must be between 0 and 100")
        }

        if sync == true && hasManualFields {
            throw ControlError.invalidParameter("battery sync:true cannot be combined with manual charge or power fields")
        }

        if externalPower == false && charging == true {
            throw ControlError.invalidParameter("battery charging cannot be true when external_power is false")
        }

        if sync == true {
            setSyncWithHost(true)
            return statusDictionary
        }

        if !hasManualFields, sync == false {
            setSyncWithHost(false)
            return statusDictionary
        }

        let baseCharge = syncWithHost ? currentReading.charge : manualCharge
        let baseExternal = syncWithHost ? currentReading.externalPower : (manualConnectivity != .unplugged)
        let resolvedCharge = charge ?? baseCharge
        let resolvedExternal: Bool = if let externalPower {
            externalPower
        } else if charging == true {
            true
        } else {
            baseExternal
        }
        setManual(charge: resolvedCharge, externalPower: resolvedExternal, isCharging: charging)
        return statusDictionary
    }

    // MARK: - System Observers

    private func startMonitoringIfNeeded() {
        guard observeSystemNotifications else { return }
        startPowerSourceMonitoring()
        startLowPowerMonitoring()
    }

    private func stopMonitoring() {
        stopPowerSourceMonitoring()
        stopLowPowerMonitoring()
    }

    private func startPowerSourceMonitoring() {
        guard powerSourceRunLoopSource == nil else { return }
        let box = RunLoopCallbackBox { [weak self] in
            Task { @MainActor in
                self?.syncBatteryFromHost()
            }
        }
        let rawPtr = Unmanaged.passRetained(box).toOpaque()
        let source = IOPSNotificationCreateRunLoopSource(
            { rawContext in
                guard let rawContext else { return }
                Unmanaged<RunLoopCallbackBox>.fromOpaque(rawContext)
                    .takeUnretainedValue()
                    .notify()
            },
            rawPtr,
        )
        guard let runLoopSource = source?.takeRetainedValue() else {
            Unmanaged<RunLoopCallbackBox>.fromOpaque(rawPtr).release()
            return
        }
        powerSourceBoxPtr = rawPtr
        powerSourceRunLoopSource = runLoopSource
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)
    }

    private func stopPowerSourceMonitoring() {
        if let source = powerSourceRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
            powerSourceRunLoopSource = nil
        }
        if let ptr = powerSourceBoxPtr {
            Unmanaged<RunLoopCallbackBox>.fromOpaque(ptr).release()
            powerSourceBoxPtr = nil
        }
    }

    private func startLowPowerMonitoring() {
        guard lowPowerObserver == nil else { return }
        lowPowerObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleHostLowPowerModeNotification()
            }
        }
    }

    private func stopLowPowerMonitoring() {
        if let observer = lowPowerObserver {
            NotificationCenter.default.removeObserver(observer)
            lowPowerObserver = nil
        }
    }

    // MARK: - Helpers

    nonisolated static func clampCharge(_ charge: Double) -> Double {
        guard charge.isFinite else { return 100.0 }
        return min(100.0, max(0.0, charge))
    }

    nonisolated static func systemHostBatteryReading() -> PowerReading? {
        let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(snapshot).takeRetainedValue() as [CFTypeRef]
        for source in sources {
            guard let info = IOPSGetPowerSourceDescription(snapshot, source)?
                .takeUnretainedValue() as? [String: Any]
            else { continue }
            guard let type = info[kIOPSTypeKey as String] as? String,
                  type == kIOPSInternalBatteryType
            else { continue }
            let capacity = info[kIOPSCurrentCapacityKey as String] as? Int ?? 100
            let state = info[kIOPSPowerSourceStateKey as String] as? String ?? kIOPSACPowerValue
            let externalPower = state == kIOPSACPowerValue
            let isCharging = externalPower
                && ((info[kIOPSIsChargingKey as String] as? Bool) ?? (capacity < 100))
            return PowerReading(
                charge: Double(capacity),
                externalPower: externalPower,
                isCharging: isCharging,
            )
        }
        return nil
    }

    private static func extractBool(from json: [String: Any], key: String) throws -> Bool? {
        guard let raw = json[key] else { return nil }
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw ControlError.invalidParameter("battery \(key) must be a boolean")
        }
        return number.boolValue
    }

    private static func extractDouble(from json: [String: Any], key: String) throws -> Double? {
        guard let raw = json[key] else { return nil }
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite
        else {
            throw ControlError.invalidParameter("battery \(key) must be a finite number")
        }
        return number.doubleValue
    }
}
