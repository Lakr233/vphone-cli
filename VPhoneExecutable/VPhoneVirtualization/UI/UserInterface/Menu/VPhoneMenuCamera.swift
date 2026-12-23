import AppKit
import AVFoundation
import UniformTypeIdentifiers
import VPhoneCoreKit

// MARK: - Camera Menu

/// One row per camera source, each with Front Camera and Back Camera
/// checkmarks. The menu is filled again from the camera server's source list
/// after every change.
extension VPhoneMenuController {
    func buildCameraSubmenu() -> NSMenuItem {
        let item = makeSubmenu("Camera", symbol: "camera", makeCameraGroups())
        cameraMenu = item.submenu
        return item
    }

    func updateCameraConnectionState(connected _: Bool) {
        rebuildCameraMenu()
    }

    func rebuildCameraMenu() {
        cameraMenu?.items = grouped(makeCameraGroups())
    }

    private func makeCameraGroups() -> [[NSMenuItem?]] {
        let sources = cameraServer?.sourceList.sources ?? []
        let firstSystemCamera = sources.firstIndex { $0.kind == .systemCamera }
        let rows = sources.enumerated().map { index, source in
            makeSourceItem(source, at: index, rotateShortcut: index == firstSystemCamera)
        }

        let add = makeSubmenu(VPhoneLocalization.text("Add Source"), symbol: "plus", [[
            makeItem(VPhoneLocalization.text("System Camera…"), action: #selector(addSystemCameraSource)),
            makeItem(VPhoneLocalization.text("Video File…"), action: #selector(addVideoFileSource)),
            makeItem(VPhoneLocalization.text("Test Pattern"), action: #selector(addTestPatternSource)),
        ]])

        let streaming = cameraServer?.isStreaming ?? false
        let startStop = makeItem(
            VPhoneLocalization.text(streaming ? "Stop Streaming" : "Start Streaming"),
            action: #selector(toggleCameraStreaming),
            symbol: streaming ? "stop" : "play",
        )
        startStop.isEnabled = streaming || (cameraServer?.canStream ?? false)
        if cameraServer?.isConnected != true {
            startStop.toolTip = VPhoneLocalization.text("The guest's camera is not connected.")
        }
        return [rows + [add], [startStop]]
    }

    private func makeSourceItem(_ source: VPhoneCameraSource, at index: Int, rotateShortcut: Bool) -> NSMenuItem {
        var title = sourceTitle(source)
        let error = cameraServer?.unavailable[index]
        if error != nil {
            title = VPhoneLocalization.format("%@ (Unavailable)", title)
        }

        let front = makeItem(VPhoneLocalization.text("Front Camera"), action: #selector(assignFrontCamera(_:)))
        front.tag = index
        front.state = source.front ? .on : .off
        let back = makeItem(VPhoneLocalization.text("Back Camera"), action: #selector(assignBackCamera(_:)))
        back.tag = index
        back.state = source.back ? .on : .off

        let remove = makeItem(VPhoneLocalization.text("Remove Source"), action: #selector(removeCameraSource(_:)))
        remove.tag = index

        let rotation = source.kind == .systemCamera
            ? makeRotationItems(for: source, at: index, shortcut: rotateShortcut)
            : []
        let row = makeSubmenu(title, symbol: sourceSymbol(source), [[front, back], rotation, [remove]])
        row.toolTip = error
        return row
    }

    private func sourceSymbol(_ source: VPhoneCameraSource) -> String {
        switch source.kind {
        case .systemCamera: "web.camera"
        case .videoFile: "film"
        case .testPattern: "rectangle.split.3x1"
        }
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

    /// The quarter turn and its shortcut, then the four rotations.
    private func makeRotationItems(for source: VPhoneCameraSource, at index: Int, shortcut: Bool) -> [NSMenuItem] {
        let cycle = makeItem(
            VPhoneLocalization.text("Rotate 90° Clockwise"),
            action: #selector(cycleCameraRotation(_:)),
            keyEquivalent: shortcut ? "r" : "",
            modifiers: [.command, .control],
        )
        cycle.tag = index
        let current = VPhoneCameraServer.rotation(of: source)
        return [cycle] + VPhoneCameraRotation.allCases.map { rotation in
            let item = makeItem(VPhoneLocalization.text(rotation.title), action: #selector(selectCameraRotation(_:)))
            item.tag = rotation.rawValue
            item.representedObject = index
            item.state = rotation == current ? .on : .off
            return item
        }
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
