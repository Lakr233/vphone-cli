import AppKit
import AVFoundation
import UniformTypeIdentifiers
import VPhoneCoreKit

// MARK: - Camera Menu

/// One row per camera source, each with Front Camera and Back Camera
/// checkmarks. The section is rebuilt from the camera server's source list
/// after every change.
extension VPhoneMenuController {
    func buildCameraSubmenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Camera", action: nil, keyEquivalent: "")
        item.image = menuSymbol("camera")
        let menu = NSMenu(title: "Camera")
        menu.autoenablesItems = false
        cameraMenuItems = makeCameraItems()
        for child in cameraMenuItems {
            menu.addItem(child)
        }
        item.submenu = menu
        return item
    }

    func updateCameraConnectionState(connected _: Bool) {
        rebuildCameraMenu()
    }

    /// Replaces the Camera section's items in whichever menu holds them.
    func rebuildCameraMenu() {
        let items = makeCameraItems()
        if let first = cameraMenuItems.first, let menu = first.menu {
            var index = menu.index(of: first)
            for old in cameraMenuItems {
                menu.removeItem(old)
            }
            for item in items {
                menu.insertItem(item, at: index)
                index += 1
            }
        }
        cameraMenuItems = items
    }

    private func makeCameraItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        let connected = cameraServer?.isConnected ?? false
        let status = NSMenuItem(
            title: VPhoneLocalization.text(connected ? "Camera server: connected" : "Camera server: disconnected"),
            action: nil,
            keyEquivalent: "",
        )
        status.isEnabled = false
        items.append(status)
        items.append(.separator())

        let sources = cameraServer?.sourceList.sources ?? []
        let firstSystemCamera = sources.firstIndex { $0.kind == .systemCamera }
        for (index, source) in sources.enumerated() {
            items.append(makeSourceItem(source, at: index, rotateShortcut: index == firstSystemCamera))
        }

        let add = NSMenuItem(title: VPhoneLocalization.text("Add Source"), action: nil, keyEquivalent: "")
        add.image = menuSymbol("plus")
        let addMenu = NSMenu(title: add.title)
        addMenu.addItem(makeItem(VPhoneLocalization.text("System Camera…"), action: #selector(addSystemCameraSource)))
        addMenu.addItem(makeItem(VPhoneLocalization.text("Video File…"), action: #selector(addVideoFileSource)))
        addMenu.addItem(makeItem(VPhoneLocalization.text("Test Pattern"), action: #selector(addTestPatternSource)))
        add.submenu = addMenu
        items.append(add)
        items.append(.separator())

        let streaming = cameraServer?.isStreaming ?? false
        let startStop = makeItem(
            VPhoneLocalization.text(streaming ? "Stop Streaming" : "Start Streaming"),
            action: #selector(toggleCameraStreaming),
            symbol: streaming ? "stop" : "play",
        )
        startStop.isEnabled = streaming || (cameraServer?.canStream ?? false)
        items.append(startStop)
        return items
    }

    private func makeSourceItem(_ source: VPhoneCameraSource, at index: Int, rotateShortcut: Bool) -> NSMenuItem {
        var title = sourceTitle(source)
        let error = cameraServer?.unavailable[index]
        if error != nil {
            title = VPhoneLocalization.format("%@ (Unavailable)", title)
        }
        let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        row.toolTip = error
        let menu = NSMenu(title: title)

        let front = makeItem(VPhoneLocalization.text("Front Camera"), action: #selector(assignFrontCamera(_:)))
        front.tag = index
        front.state = source.front ? .on : .off
        menu.addItem(front)
        let back = makeItem(VPhoneLocalization.text("Back Camera"), action: #selector(assignBackCamera(_:)))
        back.tag = index
        back.state = source.back ? .on : .off
        menu.addItem(back)
        menu.addItem(.separator())

        if source.kind == .systemCamera {
            menu.addItem(makeRotationItem(for: source, at: index, shortcut: rotateShortcut))
            menu.addItem(.separator())
        }

        let remove = makeItem(VPhoneLocalization.text("Remove Source"), action: #selector(removeCameraSource(_:)), symbol: "minus")
        remove.tag = index
        menu.addItem(remove)
        row.submenu = menu
        return row
    }

    private func sourceTitle(_ source: VPhoneCameraSource) -> String {
        switch source.kind {
        case .systemCamera:
            let name: String = if let id = source.cameraDeviceID {
                AVCaptureDevice(uniqueID: id)?.localizedName
                    ?? VPhoneLocalization.text("Selected Camera (Disconnected)")
            } else {
                VPhoneLocalization.text("System Default")
            }
            return VPhoneLocalization.format("System Camera: %@", name)
        case .videoFile:
            let name = URL(fileURLWithPath: source.videoPath ?? "").lastPathComponent
            return VPhoneLocalization.format("Video File: %@", name)
        case .testPattern:
            return VPhoneLocalization.text("Test Pattern")
        }
    }

    private func makeRotationItem(for source: VPhoneCameraSource, at index: Int, shortcut: Bool) -> NSMenuItem {
        let item = NSMenuItem(title: VPhoneLocalization.text("Camera Rotation"), action: nil, keyEquivalent: "")
        item.image = menuSymbol("rotate.right")
        let menu = NSMenu(title: item.title)
        let cycle = makeItem(
            VPhoneLocalization.text("Rotate 90° Clockwise"),
            action: #selector(cycleCameraRotation(_:)),
            keyEquivalent: shortcut ? "r" : "",
            modifiers: [.command, .control],
            symbol: "arrow.clockwise",
        )
        cycle.tag = index
        menu.addItem(cycle)
        menu.addItem(.separator())
        let current = VPhoneCameraServer.rotation(of: source)
        for rotation in VPhoneCameraRotation.allCases {
            let rotationItem = makeItem(VPhoneLocalization.text(rotation.title), action: #selector(selectCameraRotation(_:)))
            rotationItem.tag = rotation.rawValue
            rotationItem.representedObject = index
            rotationItem.state = rotation == current ? .on : .off
            menu.addItem(rotationItem)
        }
        item.submenu = menu
        return item
    }

    // MARK: - Changes

    /// Applies `list` to the camera server, saves it to config.plist and
    /// rebuilds the menu.
    private func applyCameraSources(_ list: VPhoneCameraSourceList) {
        cameraServer?.setSources(list)
        saveCurrentCameraSources()
        rebuildCameraMenu()
    }

    private func saveCurrentCameraSources() {
        guard let sources = cameraServer?.sourceList.sources else { return }
        do {
            try saveCameraSources?(sources)
        } catch {
            VPhoneAlert.present(
                title: "Unable to Save Camera Sources",
                message: error.localizedDescription,
                style: .warning,
            )
        }
    }

    private func editCameraSources(_ edit: (inout VPhoneCameraSourceList) -> Void) {
        guard let server = cameraServer else { return }
        var list = server.sourceList
        edit(&list)
        applyCameraSources(list)
    }

    @objc func assignFrontCamera(_ sender: NSMenuItem) {
        editCameraSources { $0.assign(.front, to: sender.tag) }
    }

    @objc func assignBackCamera(_ sender: NSMenuItem) {
        editCameraSources { $0.assign(.back, to: sender.tag) }
    }

    @objc func removeCameraSource(_ sender: NSMenuItem) {
        editCameraSources { $0.remove(at: sender.tag) }
    }

    @objc func addTestPatternSource() {
        editCameraSources { $0.add(VPhoneCameraSource(kind: .testPattern)) }
    }

    @objc func selectCameraRotation(_ sender: NSMenuItem) {
        guard let index = sender.representedObject as? Int,
              let rotation = VPhoneCameraRotation(rawValue: sender.tag) else { return }
        setCameraRotation(rotation, forSourceAt: index)
    }

    @objc func cycleCameraRotation(_ sender: NSMenuItem) {
        let index = sender.tag
        guard let sources = cameraServer?.sourceList.sources, sources.indices.contains(index) else { return }
        let current = VPhoneCameraServer.rotation(of: sources[index])
        let next = VPhoneCameraRotation(rawValue: (current.rawValue + 1) % VPhoneCameraRotation.allCases.count) ?? .upright
        setCameraRotation(next, forSourceAt: index)
    }

    private func setCameraRotation(_ rotation: VPhoneCameraRotation, forSourceAt index: Int) {
        cameraServer?.setRotation(rotation, forSourceAt: index)
        saveCurrentCameraSources()
        rebuildCameraMenu()
    }

    @objc func addVideoFileSource() {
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
            editCameraSources { $0.add(VPhoneCameraSource(kind: .videoFile, videoPath: url.path)) }
        }
    }

    @objc func addSystemCameraSource() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            var allowed = status == .authorized
            if status == .notDetermined {
                allowed = await AVCaptureDevice.requestAccess(for: .video)
            }
            guard allowed else {
                VPhoneAlert.present(
                    title: "System Camera Unavailable",
                    message: "Allow camera access for vphone-launchpad in System Settings → Privacy & Security → Camera.",
                    style: .warning,
                )
                return
            }
            presentSystemCameraPicker()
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
        let alert = NSAlert()
        alert.messageText = VPhoneLocalization.text("Choose Camera")
        alert.informativeText = VPhoneLocalization.text("Choose the Mac camera to share with this virtual iPhone.")
        alert.accessoryView = picker
        alert.addButton(withTitle: VPhoneLocalization.text("Use Camera"))
        alert.addButton(withTitle: VPhoneLocalization.text("Cancel"))
        VPhoneAlert.present(alert) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let deviceID = picker.selectedItem?.representedObject as? String
            editCameraSources {
                $0.add(VPhoneCameraSource(
                    kind: .systemCamera,
                    cameraDeviceID: deviceID,
                    rotation: VPhoneCameraRotation.upright.rawValue,
                ))
            }
        }
    }

    @objc func toggleCameraStreaming() {
        guard let server = cameraServer else { return }
        if server.isStreaming {
            server.stopStreaming()
        } else {
            server.startStreaming()
        }
        rebuildCameraMenu()
    }
}
