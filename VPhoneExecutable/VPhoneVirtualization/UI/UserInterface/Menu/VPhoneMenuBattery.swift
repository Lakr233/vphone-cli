import AppKit

// MARK: - Battery Menu

extension VPhoneMenuController {
    func buildBatterySubmenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Battery", action: nil, keyEquivalent: "")
        item.image = menuSymbol("battery.100")
        let menu = NSMenu(title: "Battery")

        // Sync toggle
        let syncItem = makeItem("Sync with Host", action: #selector(toggleBatterySync(_:)))
        menu.addItem(syncItem)
        batterySyncMenuItem = syncItem

        // Status line (visible while host sync is active)
        let statusItem = NSMenuItem(title: "Status: —", action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        menu.addItem(statusItem)
        batterySyncStatusItem = statusItem

        menu.addItem(NSMenuItem.separator())

        // Charge level presets
        batteryLevelMenuItems = []
        for level in VPhoneBatteryController.presetLevels {
            let mi = makeItem("\(level)%", action: #selector(setBatteryLevel(_:)))
            mi.tag = level
            menu.addItem(mi)
            batteryLevelMenuItems.append(mi)
        }

        menu.addItem(NSMenuItem.separator())

        // Connectivity: 1=charging, 3=plugged in (not charging), 2=unplugged
        let charging = makeItem("Charging", action: #selector(setBatteryConnectivity(_:)))
        charging.tag = VPhoneBatteryController.ManualConnectivity.charging.rawValue

        let pluggedHold = makeItem("Plugged In (Not Charging)", action: #selector(setBatteryConnectivity(_:)))
        pluggedHold.tag = VPhoneBatteryController.ManualConnectivity.pluggedInNotCharging.rawValue

        let unplugged = makeItem("Unplugged", action: #selector(setBatteryConnectivity(_:)))
        unplugged.tag = VPhoneBatteryController.ManualConnectivity.unplugged.rawValue

        menu.addItem(charging)
        menu.addItem(pluggedHold)
        menu.addItem(unplugged)
        batteryConnectivityMenuItems = [charging, pluggedHold, unplugged]

        item.submenu = menu
        return item
    }

    func refreshBatteryMenuState() {
        guard let batteryController, batteryController.hasInternalBattery else { return }
        let syncing = batteryController.syncWithHost
        batterySyncMenuItem?.state = syncing ? .on : .off
        batterySyncStatusItem?.isHidden = !syncing

        let manualEnabled = !syncing
        for item in batteryLevelMenuItems {
            item.isEnabled = manualEnabled
            item.state = abs(batteryController.manualCharge - Double(item.tag)) < 0.5 ? .on : .off
        }
        for item in batteryConnectivityMenuItems {
            item.isEnabled = manualEnabled
            item.state = item.tag == batteryController.manualConnectivity.rawValue ? .on : .off
        }

        if syncing {
            switch batteryController.hostSyncStatusSummary {
            case .noHostBattery:
                batterySyncStatusItem?.title = VPhoneLocalization.text("Status: no host battery")
            case let .battery(chargePercent, state, lowPowerMode):
                let stateLabel = VPhoneLocalization.text(state.rawValue)
                let format = lowPowerMode
                    ? "Status: %@%% (%@, Low Power Mode)"
                    : "Status: %@%% (%@)"
                batterySyncStatusItem?.title = VPhoneLocalization.format(
                    format,
                    String(chargePercent),
                    stateLabel,
                )
            }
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
