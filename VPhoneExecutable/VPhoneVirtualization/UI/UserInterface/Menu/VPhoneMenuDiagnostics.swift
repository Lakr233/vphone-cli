import AppKit

// MARK: - Diagnostics Menu

/// Read-mostly inspection of the running guest: the windows that show it, its
/// memory, then what a debugger on the Mac needs. Each panel item opens its
/// own window; Save Memory Dump… writes a folder; Developer Mode Status and
/// the Guest Agent items answer in an alert.
extension VPhoneMenuController {
    func buildDiagnosticsMenu() -> NSMenuItem {
        let item = makeSubmenu("Diagnostics", [
            [
                makePanelItem(.deviceInfo, "Device Info", keyEquivalent: "i", symbol: "info.circle"),
                makePanelItem(.processes, "Processes", keyEquivalent: "p", symbol: "cpu"),
                makePanelItem(.services, "Services", keyEquivalent: "s", symbol: "gearshape.2"),
                guest.hasFullAgent
                    ? makePanelItem(.console, "Console", keyEquivalent: "l", symbol: "text.alignleft")
                    : nil,
                guest.hasFullAgent
                    ? makePanelItem(.crashLogs, "Crash Logs", keyEquivalent: "c", symbol: "exclamationmark.triangle")
                    : nil,
                buildSessionItem(),
            ],
            [buildMemoryDumpItem(), guest.hasFullAgent ? buildMemoryWarningItem() : nil],
            [
                buildDeveloperModeItem(),
                buildDeveloperTunnelItem(),
                socks5Menu.item,
                buildGuestAgentMenu(),
            ],
        ])
        if let menu = item.submenu { socks5Menu.attach(to: menu) }
        return item
    }

    /// A guest has no shell of its own, and the tvos preset has no debugger:
    /// this window is the only place to run code inside one, so it is named
    /// for that rather than for the session kind it opens.
    private func buildSessionItem() -> NSMenuItem {
        let item = makeItem(
            "Debug Session",
            action: #selector(openSession),
            keyEquivalent: "t",
            modifiers: [.command, .option],
            symbol: "apple.terminal",
        )
        item.isEnabled = false
        connectSessionItem = item
        return item
    }

    private func buildMemoryWarningItem() -> NSMenuItem {
        let item = makeItem("Simulate Memory Warning", action: #selector(simulateMemoryWarning), symbol: "exclamationmark.circle")
        item.isEnabled = false
        memoryWarningItem = item
        return item
    }

    private func buildDeveloperModeItem() -> NSMenuItem {
        let item = makeItem("Developer Mode Status", action: #selector(devModeStatus), symbol: "hammer")
        item.isEnabled = false
        connectDevModeStatusItem = item
        return item
    }

    /// Saved to this machine and applied at once: Xcode and Instruments see
    /// the guest online while vphone-hv holds its CoreDevice tunnel.
    private func buildDeveloperTunnelItem() -> NSMenuItem {
        let item = makeItem(
            "Keep Developer Tunnel Open",
            action: #selector(toggleDeveloperTunnel),
            symbol: "point.3.connected.trianglepath.dotted",
        )
        item.toolTip = VPhoneLocalization.text(
            "Hold the guest's CoreDevice tunnel open, so Xcode and Instruments list it as online.",
        )
        item.isEnabled = false
        developerTunnelItem = item
        return item
    }

    private func buildGuestAgentMenu() -> NSMenuItem {
        let ping = makeItem("Ping", action: #selector(sendPing), symbol: "dot.radiowaves.left.and.right")
        ping.isEnabled = false
        connectPingItem = ping

        let hash = makeItem("Guest Agent Hash", action: #selector(queryGuestHash), symbol: "number")
        hash.isEnabled = false
        connectGuestHashItem = hash
        return makeSubmenu("Guest Agent", symbol: "antenna.radiowaves.left.and.right", [[ping, hash]])
    }

    /// A menu item that opens one guest panel with ⌥⌘ plus the given key.
    func makePanelItem(
        _ panel: VPhoneGuestPanel,
        _ title: String,
        keyEquivalent: String = "",
        symbol: String,
    ) -> NSMenuItem {
        let item = makeItem(
            title,
            action: #selector(openPanel(_:)),
            keyEquivalent: keyEquivalent,
            modifiers: [.command, .option],
            symbol: symbol,
        )
        item.representedObject = panel
        item.isEnabled = false
        panelMenuItems[panel] = item
        return item
    }

    /// Enables the panels the connected agent can serve. An empty list, as on
    /// disconnect, disables them all.
    func updatePanelAvailability(capabilities: [String]) {
        guestPanelsWindowController.attitudeConnectionChanged()
        if guest.family == .appleTV { tvRemoteWindowController.connectionChanged() }
        for (panel, item) in panelMenuItems {
            item.isEnabled = capabilities.contains(panel.capability)
        }
        for item in rotateMenuItems {
            item.isEnabled = capabilities.contains("display")
        }
    }

    @objc func openPanel(_ sender: NSMenuItem) {
        guard let panel = sender.representedObject as? VPhoneGuestPanel else { return }
        guestPanelsWindowController.show(panel)
    }

    @objc func simulateMemoryWarning() {
        guard memoryWarningItem?.isEnabled == true else { return }
        memoryWarningItem?.isEnabled = false
        Task {
            defer { memoryWarningItem?.isEnabled = control.isConnected && control.guestCapabilities.contains("memory_warning") }
            do {
                _ = try await control.call("memory.warning")
            } catch {
                VPhoneAlert.present(title: "Simulate Memory Warning", message: error.localizedDescription, style: .warning)
            }
        }
    }

    /// Saved to this machine's config.plist, so the next start holds the
    /// tunnel, or does not, the same way.
    @objc func toggleDeveloperTunnel() {
        guard let developerTunnel else { return }
        let enabled = !developerTunnel.isEnabled
        do {
            try onDeveloperTunnelChange?(enabled)
        } catch {
            VPhoneAlert.present(
                title: "Unable to Change Developer Tunnel",
                message: error.localizedDescription,
                style: .warning,
            )
            return
        }
        developerTunnel.isEnabled = enabled
        developerTunnelItem?.state = enabled ? .on : .off
    }

    @objc func devModeStatus() {
        Task {
            do {
                let enabled = try await control.isDeveloperModeEnabled()
                VPhoneAlert.present(
                    title: "Developer Mode",
                    message: enabled ? "Developer Mode is enabled." : "Developer Mode is disabled.",
                    style: .informational,
                )
            } catch {
                VPhoneAlert.present(
                    title: "Developer Mode",
                    message: "Unable to read Developer Mode status. Check that the guest agent is connected, then try again.",
                    style: .warning,
                )
            }
        }
    }

    @objc func sendPing() {
        Task {
            do {
                try await control.sendPing()
                VPhoneAlert.present(title: "Ping", message: "The guest responded.", style: .informational)
            } catch {
                VPhoneAlert.present(
                    title: "Ping",
                    message: "The guest did not respond. Check that the guest agent is connected, then try again.",
                    style: .warning,
                )
            }
        }
    }

    @objc func queryGuestHash() {
        Task {
            do {
                let hash = try await control.guestBinaryHash()
                VPhoneAlert.present(title: "Guest Agent Hash", message: "SHA-256: \(hash)", style: .informational)
            } catch {
                VPhoneAlert.present(
                    title: "Guest Agent Hash",
                    message: "Unable to read the guest agent hash. Check that the guest agent is connected, then try again.",
                    style: .warning,
                )
            }
        }
    }
}
