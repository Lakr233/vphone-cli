import AppKit

// MARK: - Features Menu

/// Host sensor controls, with the motion panels grouped in their own submenu.
extension VPhoneMenuController {
    func buildFeaturesMenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Features", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Features")
        menu.autoenablesItems = false
        var sections = [buildLocationSubmenu()]
        if batteryController?.hasInternalBattery == true {
            sections.append(buildBatterySubmenu())
        }
        if supportsCamera {
            sections.append(buildCameraSubmenu())
        }
        for section in sections {
            if menu.numberOfItems > 0 {
                menu.addItem(NSMenuItem.separator())
            }
            menu.addItem(NSMenuItem.sectionHeader(title: section.title))
            // Move, not copy: the controller keeps references to these items.
            let items = section.submenu?.items ?? []
            section.submenu?.removeAllItems()
            for child in items {
                menu.addItem(child)
            }
        }
        menu.addItem(NSMenuItem.separator())
        menu.addItem(makePanelItem(.cellular, "Cellular Services", keyEquivalent: "", symbol: "antenna.radiowaves.left.and.right"))
        let conditioner = NSMenuItem(title: "Network Conditioner", action: #selector(openNetworkConditioner), keyEquivalent: "")
        conditioner.target = self
        conditioner.image = NSImage(systemSymbolName: "network", accessibilityDescription: nil)
        conditioner.isEnabled = vm?.tunnelNetwork != nil
        conditioner.state = vm?.networkConditioner?.value.enabled == true ? .on : .off
        conditionerItem = conditioner
        menu.addItem(conditioner)
        menu.addItem(buildMotionSensorsMenu())
        item.submenu = menu
        return item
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
