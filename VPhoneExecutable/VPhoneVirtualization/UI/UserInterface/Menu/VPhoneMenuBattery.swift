import AppKit

// MARK: - Battery Menu

extension VPhoneMenuController {
    func buildBatterySubmenu() -> NSMenuItem {
        let sync = makeItem("Sync with Host", action: #selector(toggleBatterySync(_:)))
        batterySyncMenuItem = sync

        batteryLevelMenuItems = VPhoneBatteryController.presetLevels.map { level in
            let item = makeItem("\(level)%", action: #selector(setBatteryLevel(_:)))
            item.tag = level
            return item
        }

        let connectivities: [(VPhoneBatteryController.ManualConnectivity, String)] = [
            (.charging, "Charging"), (.pluggedInNotCharging, "Plugged In"), (.unplugged, "Unplugged"),
        ]
        batteryConnectivityMenuItems = connectivities.map { connectivity, title in
            let item = makeItem(title, action: #selector(setBatteryConnectivity(_:)))
            item.tag = connectivity.rawValue
            return item
        }
        return makeSubmenu("Battery", symbol: "battery.100", [[sync], batteryLevelMenuItems, batteryConnectivityMenuItems])
    }

    /// The checkmarks name what the guest has: the values chosen here, or the
    /// host's while it follows the host, whose level is then beside Sync with
    /// Host. Choosing a value ends the sync, as a preset place does.
    func refreshBatteryMenuState() {
        guard let batteryController, batteryController.hasInternalBattery else { return }
        let syncing = batteryController.syncWithHost
        let reading = batteryController.currentReading
        let charge = syncing ? reading.charge : batteryController.manualCharge
        let connectivity = syncing ? reading.connectivity : batteryController.manualConnectivity
        batterySyncMenuItem?.state = syncing ? .on : .off
        batterySyncMenuItem?.badge = syncing ? NSMenuItemBadge(string: "\(Int(charge.rounded()))%") : nil
        batterySyncMenuItem?.toolTip = syncing && !batteryController.hostHasBattery
            ? VPhoneLocalization.text("This Mac has no battery, so the guest shows a full one.")
            : nil
        for item in batteryLevelMenuItems {
            item.state = abs(charge - Double(item.tag)) < 0.5 ? .on : .off
        }
        for item in batteryConnectivityMenuItems {
            item.state = item.tag == connectivity.rawValue ? .on : .off
        }
    }

    @objc func setBatteryLevel(_ sender: NSMenuItem) {
        batteryController?.setManualLevel(Double(sender.tag))
    }

    @objc func setBatteryConnectivity(_ sender: NSMenuItem) {
        guard let mode = VPhoneBatteryController.ManualConnectivity(rawValue: sender.tag) else { return }
        batteryController?.setManualConnectivity(mode)
    }

    @objc func toggleBatterySync(_: NSMenuItem) {
        guard let batteryController else { return }
        batteryController.setSyncWithHost(!batteryController.syncWithHost)
    }

    /// Detach the menu's state observer before tearing down the window/menu bar.
    func stopBatteryMonitoring() {
        batteryController?.onStateChange = nil
    }
}
