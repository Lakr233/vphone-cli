import AppKit
import AVFoundation
import UniformTypeIdentifiers

// MARK: - Camera Position

enum VPhoneCameraPosition: Int, CaseIterable, Sendable {
    case auto = 0
    case front = 1
    case back = 2

    var title: String {
        switch self {
        case .auto: "Auto"
        case .front: "Front"
        case .back: "Back"
        }
    }

    var plistValue: String? {
        switch self {
        case .auto: nil
        case .front: "front"
        case .back: "back"
        }
    }

    init(plistValue: String?) {
        switch plistValue {
        case "front": self = .front
        case "back": self = .back
        default: self = .auto
        }
    }
}

// MARK: - Camera Menu

extension VPhoneMenuController {
    private static let camfixOverridesPath = "/var/mobile/Media/SimulatedCamera/camfix-video.plist"
    func buildCameraSubmenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Camera", action: nil, keyEquivalent: "")
        item.image = menuSymbol("camera")
        let menu = NSMenu(title: "Camera")

        let status = NSMenuItem(
            title: "Camera server: disconnected",
            action: nil,
            keyEquivalent: "",
        )
        status.isEnabled = false
        cameraStatusItem = status
        menu.addItem(status)

        menu.addItem(NSMenuItem.separator())

        let off = makeItem("Source: Off", action: #selector(setCameraSourceOff))
        off.state = .on
        cameraSourceOffItem = off
        menu.addItem(off)

        let systemCamera = makeItem("Source: System Camera…", action: #selector(setCameraSourceSystemCamera))
        cameraSourceSystemCameraItem = systemCamera
        menu.addItem(systemCamera)

        let rotationItem = NSMenuItem(title: "Camera Rotation", action: nil, keyEquivalent: "")
        rotationItem.image = menuSymbol("rotate.right")
        let rotationMenu = NSMenu(title: "Camera Rotation")
        let rotateCycleItem = makeItem(
            "Rotate 90° Clockwise",
            action: #selector(cycleCameraRotation),
            keyEquivalent: "r",
            modifiers: [.command, .control],
            symbol: "arrow.clockwise"
        )
        rotationMenu.addItem(rotateCycleItem)
        rotationMenu.addItem(NSMenuItem.separator())

        cameraRotationMenuItems.removeAll()
        for rotation in VPhoneCameraRotation.allCases {
            let rotItem = NSMenuItem(
                title: rotation.title,
                action: #selector(selectCameraRotation(_:)),
                keyEquivalent: ""
            )
            rotItem.target = self
            rotItem.tag = rotation.rawValue
            rotItem.state = (rotation == .upright) ? .on : .off
            cameraRotationMenuItems.append(rotItem)
            rotationMenu.addItem(rotItem)
        }
        rotationItem.submenu = rotationMenu
        menu.addItem(rotationItem)

        let positionItem = NSMenuItem(title: "Camera Position", action: nil, keyEquivalent: "")
        positionItem.image = menuSymbol("arrow.triangle.2.circlepath.camera")
        let positionMenu = NSMenu(title: "Camera Position")
        cameraPositionMenuItems.removeAll()
        for position in VPhoneCameraPosition.allCases {
            let posItem = NSMenuItem(
                title: position.title,
                action: #selector(selectCameraPosition(_:)),
                keyEquivalent: ""
            )
            posItem.target = self
            posItem.tag = position.rawValue
            posItem.state = (position == cameraPosition) ? .on : .off
            cameraPositionMenuItems.append(posItem)
            positionMenu.addItem(posItem)
        }
        positionItem.submenu = positionMenu
        menu.addItem(positionItem)

        menu.addItem(NSMenuItem.separator())

        let videoFile = makeItem(
            "Source: Video File…",
            action: #selector(setCameraSourceVideoFile),
        )
        cameraSourceVideoFileItem = videoFile
        menu.addItem(videoFile)

        let testPattern = makeItem(
            "Source: Test Pattern",
            action: #selector(setCameraSourceTestPattern),
        )
        cameraSourceTestPatternItem = testPattern
        menu.addItem(testPattern)

        menu.addItem(NSMenuItem.separator())

        let startStop = makeItem(
            "Start Streaming",
            action: #selector(toggleCameraStreaming),
            symbol: "play",
        )
        startStop.isEnabled = false
        cameraStartStopItem = startStop
        menu.addItem(startStop)

        item.submenu = menu
        return item
    }

    func updateCameraConnectionState(connected: Bool) {
        cameraStatusItem?.title = VPhoneLocalization.text(
            connected ? "Camera server: connected" : "Camera server: disconnected",
        )
        cameraStartStopItem?.isEnabled = connected && (cameraServer?.sourceKind ?? .off) != .off
        if connected {
            Task { @MainActor [weak self] in
                await self?.syncCameraPositionFromGuest()
            }
        }
    }

    private func refreshCameraSourceCheckmarks() {
        let kind = cameraServer?.sourceKind ?? .off
        cameraSourceOffItem?.state = (kind == .off) ? .on : .off
        cameraSourceSystemCameraItem?.state = (kind == .systemCamera) ? .on : .off
        cameraSourceVideoFileItem?.state = (kind == .videoFile) ? .on : .off
        cameraSourceTestPatternItem?.state = (kind == .testPattern) ? .on : .off
        let currentRotation = cameraServer?.cameraRotation ?? .upright
        for item in cameraRotationMenuItems {
            item.state = (item.tag == currentRotation.rawValue) ? .on : .off
        }
        for item in cameraPositionMenuItems {
            item.state = (item.tag == cameraPosition.rawValue) ? .on : .off
        }
    }

    @objc func selectCameraPosition(_ sender: NSMenuItem) {
        guard let position = VPhoneCameraPosition(rawValue: sender.tag) else { return }
        let previous = cameraPosition
        cameraPosition = position
        refreshCameraSourceCheckmarks()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await applyCameraPositionOverride(position)
            } catch {
                self.cameraPosition = previous
                self.refreshCameraSourceCheckmarks()
                VPhoneAlert.present(
                    title: "Camera Position Unavailable",
                    message: error.localizedDescription,
                    style: .warning
                )
            }
        }
    }

    private func syncCameraPositionFromGuest() async {
        guard control.isConnected,
              let data = try? await control.downloadFile(path: Self.camfixOverridesPath),
              let dict = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil
              ) as? [String: Any]
        else { return }
        cameraPosition = VPhoneCameraPosition(plistValue: dict["position"] as? String)
        refreshCameraSourceCheckmarks()
    }

    private func applyCameraPositionOverride(_ position: VPhoneCameraPosition) async throws {
        guard control.isConnected else {
            throw NSError(
                domain: "VPhoneCamera",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Guest control is not connected."]
            )
        }
        var dict: [String: Any] = [:]
        if let existingData = try? await control.downloadFile(path: Self.camfixOverridesPath),
           let existing = try? PropertyListSerialization.propertyList(
               from: existingData,
               options: [],
               format: nil
           ) as? [String: Any]
        {
            dict = existing
        }
        if let value = position.plistValue {
            dict["position"] = value
        } else {
            dict.removeValue(forKey: "position")
        }
        if dict.isEmpty {
            _ = try? await control.call(
                "files.remove",
                params: ["path": Self.camfixOverridesPath, "recursive": false]
            )
            return
        }
        let data = try PropertyListSerialization.data(
            fromPropertyList: dict,
            format: .xml,
            options: 0
        )
        try await control.uploadFile(
            path: Self.camfixOverridesPath,
            data: data,
            permissions: "644"
        )
    }

    @objc func selectCameraRotation(_ sender: NSMenuItem) {
        guard let rotation = VPhoneCameraRotation(rawValue: sender.tag) else { return }
        cameraServer?.setCameraRotation(rotation)
        refreshCameraSourceCheckmarks()
    }

    @objc func cycleCameraRotation() {
        let current = cameraServer?.cameraRotation ?? .upright
        let nextRaw = (current.rawValue + 1) % VPhoneCameraRotation.allCases.count
        guard let next = VPhoneCameraRotation(rawValue: nextRaw) else { return }
        cameraServer?.setCameraRotation(next)
        refreshCameraSourceCheckmarks()
    }

    @objc func setCameraSourceOff() {
        cameraServer?.stopStreaming()
        try? cameraServer?.setSource(.off)
        refreshCameraSourceCheckmarks()
        cameraStartStopItem?.isEnabled = false
        cameraStartStopItem?.title = VPhoneLocalization.text("Start Streaming")
        cameraStartStopItem?.image = menuSymbol("play")
    }

    @objc func setCameraSourceTestPattern() {
        try? cameraServer?.setSource(.testPattern)
        refreshCameraSourceCheckmarks()
        cameraStartStopItem?.isEnabled = (cameraServer?.isConnected ?? false)
    }

    @objc func setCameraSourceVideoFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        // AVFoundation's natively-decodable containers on macOS. Anything
        // beyond these (.mkv/.webm/.avi) would need external conversion to
        // .mov / .mp4 first.
        panel.allowedContentTypes = [
            UTType(filenameExtension: "mov") ?? .movie,
            UTType(filenameExtension: "mp4") ?? .movie,
            UTType(filenameExtension: "m4v") ?? .movie,
        ]
        panel.prompt = VPhoneLocalization.text("Use as Camera Source")
        panel.title = VPhoneLocalization.text("Choose Video File")
        VPhoneAlert.present(panel) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            try? cameraServer?.setSource(.videoFile, videoURL: url)
            refreshCameraSourceCheckmarks()
            cameraStartStopItem?.isEnabled =
                (cameraServer?.isConnected ?? false) &&
                (cameraServer?.sourceKind ?? .off) == .videoFile
        }
    }

    @objc func setCameraSourceSystemCamera() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            var allowed = status == .authorized
            if status == .notDetermined {
                allowed = await AVCaptureDevice.requestAccess(for: .video)
            }
            do {
                guard allowed else {
                    throw NSError(domain: "VPhoneCamera", code: 1, userInfo: [NSLocalizedDescriptionKey:
                        "Allow camera access for vphone-launchpad in System Settings → Privacy & Security → Camera."])
                }
                presentSystemCameraPicker()
            } catch {
                VPhoneAlert.present(title: "System Camera Unavailable",
                                    message: error.localizedDescription, style: .warning)
            }
        }
    }

    private func presentSystemCameraPicker() {
        // Discover afresh each time so plugging in a camera requires no restart.
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
            mediaType: .video, position: .unspecified)
        let devices = discovery.devices.sorted {
            $0.localizedName.localizedStandardCompare($1.localizedName) == .orderedAscending
        }
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26), pullsDown: false)
        picker.setAccessibilityLabel(VPhoneLocalization.text("Camera"))
        picker.addItem(withTitle: VPhoneLocalization.text("System Default"))
        for device in devices {
            // Use identifiers rather than names: two cameras may have the same name.
            let item = NSMenuItem(title: device.localizedName, action: nil, keyEquivalent: "")
            item.representedObject = device.uniqueID
            picker.menu?.addItem(item)
        }
        if let selected = cameraServer?.cameraDeviceID {
            if let item = picker.itemArray.first(where: { $0.representedObject as? String == selected }) {
                picker.select(item)
            } else {
                let missing = NSMenuItem(title: VPhoneLocalization.text("Selected Camera (Disconnected)"),
                                         action: nil, keyEquivalent: "")
                missing.representedObject = selected
                picker.menu?.addItem(missing)
                picker.select(missing)
            }
        }
        let alert = NSAlert()
        alert.messageText = VPhoneLocalization.text("Choose Camera")
        alert.informativeText = VPhoneLocalization.text("Choose the Mac camera to share with this virtual iPhone.")
        alert.accessoryView = picker
        alert.addButton(withTitle: VPhoneLocalization.text("Use Camera"))
        alert.addButton(withTitle: VPhoneLocalization.text("Cancel"))
        VPhoneAlert.present(alert) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            do {
                try cameraServer?.setSource(.systemCamera,
                    cameraDeviceID: picker.selectedItem?.representedObject as? String)
                refreshCameraSourceCheckmarks()
                cameraStartStopItem?.isEnabled = cameraServer?.isConnected ?? false
            } catch {
                VPhoneAlert.present(title: "System Camera Unavailable",
                                    message: error.localizedDescription, style: .warning)
            }
        }
    }

    @objc func toggleCameraStreaming() {
        guard let server = cameraServer else { return }
        if cameraStartStopItem?.title == VPhoneLocalization.text("Start Streaming") {
            server.startStreaming()
            cameraStartStopItem?.title = VPhoneLocalization.text("Stop Streaming")
            cameraStartStopItem?.image = menuSymbol("stop")
        } else {
            server.stopStreaming()
            cameraStartStopItem?.title = VPhoneLocalization.text("Start Streaming")
            cameraStartStopItem?.image = menuSymbol("play")
        }
    }
}
