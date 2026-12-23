import AppKit

// MARK: - Features Menu

/// What the guest senses and what its network does: one submenu for each
/// simulated thing, then the two windows for its radio and its network.
extension VPhoneMenuController {
    func buildFeaturesMenu() -> NSMenuItem {
        makeSubmenu("Features", [
            [
                guest.hasFullAgent ? buildLocationSubmenu() : nil,
                batteryController?.hasInternalBattery == true ? buildBatterySubmenu() : nil,
                guest.isHandheld ? buildCameraSubmenu() : nil,
                guest.hasFullAgent ? buildMotionSensorsMenu() : nil,
            ],
            [
                guest.hasFullAgent
                    ? makePanelItem(.cellular, "Cellular Services…", symbol: "antenna.radiowaves.left.and.right")
                    : nil,
                buildConditionerItem(),
            ],
        ])
    }

    // MARK: - Network Conditioner

    /// Checked, and drawn as a speedometer, while the conditioner is slowing
    /// this VM's network.
    private func buildConditionerItem() -> NSMenuItem {
        let item = makeItem("Network Conditioner…", action: #selector(openNetworkConditioner), symbol: "network")
        conditionerItem = item
        updateConditionerItem()
        return item
    }

    func updateConditionerItem() {
        conditionerItem?.isEnabled = vm?.tunnelNetwork != nil
        showConditionerActivity(vm?.networkConditioner?.value.enabled == true)
    }

    func showConditionerActivity(_ active: Bool) {
        conditionerItem?.state = active ? .on : .off
        conditionerItem?.image = menuSymbol(active ? "speedometer" : "network")
    }

    @objc private func openNetworkConditioner() {
        guard let model = vm?.networkConditioner else { return }
        if conditionerWindow == nil {
            conditionerWindow = VPhoneGuestToolWindow(
                title: VPhoneLocalization.text("Network Conditioner"),
                autosaveName: "vphone-network-conditioner",
                size: NSSize(width: 460, height: 690),
                minSize: NSSize(width: 400, height: 440),
                controller: { VPhoneNetworkConditionerController(model: model) },
            )
        }
        conditionerWindow?.show()
    }
}
