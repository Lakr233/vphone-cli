import AppKit
import VPhoneCoreKit

// MARK: - Features Menu

/// What the guest senses and what its network does: one submenu for each
/// simulated thing, then the network submenu with its radio and its conditioner.
extension VPhoneMenuController {
    func buildFeaturesMenu() -> NSMenuItem {
        makeSubmenu("Features", [
            [
                guest.hasFullAgent ? buildLocationSubmenu() : nil,
                batteryController?.hasInternalBattery == true ? buildBatterySubmenu() : nil,
                guest.isHandheld ? buildCameraSubmenu() : nil,
                guest.hasFullAgent ? buildMotionSensorsMenu() : nil,
            ],
            [buildNetworkSubmenu()],
        ])
    }

    // MARK: - Network

    private func buildNetworkSubmenu() -> NSMenuItem {
        makeSubmenu("Network", symbol: "network", [
            [buildNetworkModeSubmenu()],
            [
                guest.hasFullAgent
                    ? makePanelItem(.cellular, "Cellular Services…", symbol: "antenna.radiowaves.left.and.right")
                    : nil,
                buildConditionerItem(),
            ],
        ])
    }

    /// NAT, bridged, tunnel or none. A pick applies to the running guest and is saved
    /// for the next launch, without a restart.
    private func buildNetworkModeSubmenu() -> NSMenuItem {
        let modes: [(VPhoneVirtualMachineManifest.NetworkConfig.NetworkMode, String)] = [
            (.nat, VPhoneLocalization.text("NAT")),
            (.tunnel, VPhoneLocalization.text("Tunnel")),
            (.bridged, VPhoneLocalization.text("Bridged")),
            (.off, VPhoneLocalization.text("None")),
        ]
        let items = modes.map { mode, title -> NSMenuItem in
            let item = makeItem(title, action: #selector(selectNetworkMode(_:)))
            item.representedObject = mode.rawValue
            return item
        }
        networkModeItems = items
        let rows: [NSMenuItem?] = items
        updateNetworkModeItems()
        return makeSubmenu("Network Mode", symbol: "wifi", [rows])
    }

    func updateNetworkMenu() {
        updateConditionerItem()
        updateNetworkModeItems()
    }

    func updateNetworkModeItems() {
        let current = vm?.networkMode.rawValue
        let busy = isSwitchingNetworkMode || isConfirmingNetworkMode || vm?.isSwitchingNetworkMode == true
        let enabled = vm != nil && vm?.isDFU != true && !busy
        for item in networkModeItems {
            item.state = (item.representedObject as? String) == current ? .on : .off
            item.isEnabled = enabled
        }
    }

    @objc private func selectNetworkMode(_ sender: NSMenuItem) {
        guard !isSwitchingNetworkMode,
              !isConfirmingNetworkMode,
              vm?.isSwitchingNetworkMode != true,
              let raw = sender.representedObject as? String,
              let mode = VPhoneVirtualMachineManifest.NetworkConfig.NetworkMode(rawValue: raw),
              vm?.networkMode != mode,
              onNetworkModeChange != nil
        else { return }
        if willClearInterceptionOnModeChange?(mode) == true {
            isConfirmingNetworkMode = true
            updateNetworkModeItems()
            VPhoneAlert.present(
                title: "Disable Proxy Interception?",
                message: "Switching out of Tunnel mode removes the saved SOCKS5 proxy and interception settings from this machine's configuration.",
                style: .warning,
                buttons: ["Switch Mode", "Cancel"],
            ) { [weak self] response in
                guard let self else { return }
                isConfirmingNetworkMode = false
                updateNetworkModeItems()
                guard response == .alertFirstButtonReturn else { return }
                performNetworkModeChange(mode)
            }
            return
        }
        performNetworkModeChange(mode)
    }

    private func performNetworkModeChange(_ mode: VPhoneVirtualMachineManifest.NetworkConfig.NetworkMode) {
        guard !isSwitchingNetworkMode, vm?.isSwitchingNetworkMode != true, let onNetworkModeChange else { return }
        isSwitchingNetworkMode = true
        updateNetworkModeItems()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                isSwitchingNetworkMode = false
                updateNetworkMenu()
            }
            do {
                try await onNetworkModeChange(mode)
            } catch {
                // Skip showing a stale error sheet if the VM was torn down or restarted.
                guard vm != nil else { return }
                VPhoneAlert.present(
                    title: "Unable to Change Network Mode",
                    message: error.localizedDescription,
                    style: .warning,
                )
            }
        }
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
        let hasNetwork = vm?.tunnelNetwork != nil
        conditionerItem?.isEnabled = hasNetwork
        if !hasNetwork {
            conditionerWindow?.close()
            showConditionerActivity(false)
            return
        }
        // A VM that started without a network gets its conditioner with the
        // first mode switched on.
        if let conditioner = vm?.networkConditioner {
            conditioner.onActivityChange = { [weak self] active in
                self?.showConditionerActivity(active)
            }
        }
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
