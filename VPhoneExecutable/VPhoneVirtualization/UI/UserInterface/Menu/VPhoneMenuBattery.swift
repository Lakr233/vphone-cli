import AppKit
import IOKit.ps

// MARK: - Battery Menu

extension VPhoneMenuController {
    func buildBatterySubmenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Battery", action: nil, keyEquivalent: "")
        item.image = menuSymbol("battery.100")
        let menu = NSMenu(title: "Battery")

        // Sync toggle
        let syncItem = makeItem("Sync with Host", action: #selector(toggleBatterySync(_:)))
        syncItem.state = .off
        menu.addItem(syncItem)

        // Status line (hidden until sync is active)
        let statusItem = NSMenuItem(title: "Status: —", action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        statusItem.isHidden = true
        menu.addItem(statusItem)
        batterySyncStatusItem = statusItem

        menu.addItem(NSMenuItem.separator())

        // Charge level presets
        batteryLevelMenuItems = []
        for level in [100, 75, 50, 25, 10, 5] {
            let mi = makeItem("\(level)%", action: #selector(setBatteryLevel(_:)))
            mi.tag = level
            mi.state = level == 100 ? .on : .off
            menu.addItem(mi)
            batteryLevelMenuItems.append(mi)
        }

        menu.addItem(NSMenuItem.separator())

        // Connectivity: 1=charging, 2=disconnected
        let charging = makeItem("Charging", action: #selector(setBatteryConnectivity(_:)))
        charging.tag = 1
        charging.state = .on
        let disconnected = makeItem("Not Charging", action: #selector(setBatteryConnectivity(_:)))
        disconnected.tag = 2

        menu.addItem(charging)
        menu.addItem(disconnected)
        batteryConnectivityMenuItems = [charging, disconnected]

        item.submenu = menu

        // Enable sync by default
        syncItem.state = .on
        batterySyncEnabled = true
        batterySyncStatusItem?.isHidden = false
        batteryLevelMenuItems.forEach { $0.isEnabled = false }
        batteryConnectivityMenuItems.forEach { $0.isEnabled = false }
        syncBatteryFromHost()
        syncLowPowerModeFromHost()
        startPowerSourceMonitoring()
        startLowPowerMonitoring()

        return item
    }

    func applyCurrentBatteryState() {
        if batterySyncEnabled {
            syncBatteryFromHost()
        } else {
            vm?.setBattery(charge: currentBatteryCharge(), connectivity: currentBatteryConnectivity())
        }
    }

    @objc func setBatteryLevel(_ sender: NSMenuItem) {
        batteryLevelMenuItems.forEach { $0.state = $0 === sender ? .on : .off }
        let charge = Double(sender.tag)
        let connectivity = currentBatteryConnectivity()
        vm?.setBattery(charge: charge, connectivity: connectivity)
        print("[battery] set \(sender.tag)%, connectivity=\(connectivity)")
    }

    @objc func setBatteryConnectivity(_ sender: NSMenuItem) {
        batteryConnectivityMenuItems.forEach { $0.state = $0 === sender ? .on : .off }
        let charge = currentBatteryCharge()
        vm?.setBattery(charge: charge, connectivity: sender.tag)
        print("[battery] set \(Int(charge))%, connectivity=\(sender.tag)")
    }

    // MARK: - Host Sync

    /// Release the run-loop context before replacing this VM's controllers.
    func stopBatteryMonitoring() {
        batterySyncEnabled = false
        stopPowerSourceMonitoring()
        stopLowPowerMonitoring()
    }

    @objc func toggleBatterySync(_ sender: NSMenuItem) {
        batterySyncEnabled.toggle()
        sender.state = batterySyncEnabled ? .on : .off
        batterySyncStatusItem?.isHidden = !batterySyncEnabled
        let manualEnabled = !batterySyncEnabled
        batteryLevelMenuItems.forEach { $0.isEnabled = manualEnabled }
        batteryConnectivityMenuItems.forEach { $0.isEnabled = manualEnabled }

        if batterySyncEnabled {
            syncBatteryFromHost()
            syncLowPowerModeFromHost()
            startPowerSourceMonitoring()
            startLowPowerMonitoring()
        } else {
            stopPowerSourceMonitoring()
            stopLowPowerMonitoring()
            vm?.setBattery(charge: currentBatteryCharge(), connectivity: currentBatteryConnectivity())
        }
        print("[battery] host sync \(batterySyncEnabled ? "enabled" : "disabled")")
    }

    // MARK: - Battery State Sync

    func syncBatteryFromHost() {
        guard batterySyncEnabled else { return }
        guard let host = hostBatteryState() else {
            batterySyncStatusItem?.title = VPhoneLocalization.text("Status: no host battery")
            vm?.setBattery(charge: 100.0, connectivity: 1, isCharging: false)
            return
        }
        vm?.setBattery(charge: host.charge, connectivity: host.connectivity, isCharging: host.isCharging)
        updateStatusLabel(charge: host.charge, connectivity: host.connectivity)
        print("[battery] sync \(Int(host.charge))%, connectivity=\(host.connectivity)")
    }

    private func hostBatteryState() -> (charge: Double, connectivity: Int, isCharging: Bool)? {
        let snapshot = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(snapshot).takeRetainedValue() as [CFTypeRef]
        for source in sources {
            guard
                let info = IOPSGetPowerSourceDescription(snapshot, source)?
                .takeUnretainedValue() as? [String: Any]
            else { continue }
            guard let type = info[kIOPSTypeKey as String] as? String,
                  type == kIOPSInternalBatteryType
            else { continue }
            let capacity = info[kIOPSCurrentCapacityKey as String] as? Int ?? 100
            let state = info[kIOPSPowerSourceStateKey as String] as? String ?? kIOPSACPowerValue
            let connectivity = (state == kIOPSACPowerValue) ? 1 : 2
            let isCharging = (info[kIOPSIsChargingKey as String] as? Bool) ?? (connectivity == 1 && capacity < 100)
            return (Double(capacity), connectivity, isCharging)
        }
        return nil
    }

    // MARK: - Low Power Mode Sync

    func syncLowPowerModeFromHost() {
        guard batterySyncEnabled else { return }
        let enabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        Task {
            do {
                try await control.lowPowerMode(enabled: enabled)
                syncBatteryFromHost() // refresh status label with updated LPM state
                print("[battery] sync LPM: \(enabled)")
            } catch {
                print("[battery] sync LPM failed: \(error)")
            }
        }
    }

    // MARK: - IOKit Power Source Monitoring

    private func startPowerSourceMonitoring() {
        stopPowerSourceMonitoring()
        let rawPtr = Unmanaged.passRetained(self).toOpaque()
        powerSourceRetainedPtr = rawPtr
        let source = IOPSNotificationCreateRunLoopSource(
            { rawContext in
                guard let ctx = rawContext else { return }
                Task { @MainActor in
                    Unmanaged<VPhoneMenuController>.fromOpaque(ctx)
                        .takeUnretainedValue()
                        .syncBatteryFromHost()
                }
            }, rawPtr,
        )
        guard let runLoopSource = source?.takeRetainedValue() else { return }
        powerSourceRunLoopSource = runLoopSource
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)
    }

    private func stopPowerSourceMonitoring() {
        if let source = powerSourceRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
            powerSourceRunLoopSource = nil
        }
        if let ptr = powerSourceRetainedPtr {
            Unmanaged<VPhoneMenuController>.fromOpaque(ptr).release()
            powerSourceRetainedPtr = nil
        }
    }

    // MARK: - Low Power Mode Monitoring

    private func startLowPowerMonitoring() {
        stopLowPowerMonitoring()
        lowPowerObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("NSProcessInfoPowerStateDidChangeNotification"),
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            Task { @MainActor in self?.syncLowPowerModeFromHost() }
        }
    }

    private func stopLowPowerMonitoring() {
        if let observer = lowPowerObserver {
            NotificationCenter.default.removeObserver(observer)
            lowPowerObserver = nil
        }
    }

    // MARK: - Status Label

    private func updateStatusLabel(charge: Double, connectivity: Int) {
        let connLabel = VPhoneLocalization.text(connectivity == 1 ? "charging" : "not charging")
        let format =
            ProcessInfo.processInfo.isLowPowerModeEnabled
                ? "Status: %@%% (%@, Low Power Mode)" : "Status: %@%% (%@)"
        batterySyncStatusItem?.title = VPhoneLocalization.format(
            format, String(Int(charge)), connLabel,
        )
    }

    // MARK: - Helpers

    private func currentBatteryCharge() -> Double {
        Double(batteryLevelMenuItems.first(where: { $0.state == .on })?.tag ?? 100)
    }

    private func currentBatteryConnectivity() -> Int {
        batteryConnectivityMenuItems.first(where: { $0.state == .on })?.tag ?? 1
    }
}
