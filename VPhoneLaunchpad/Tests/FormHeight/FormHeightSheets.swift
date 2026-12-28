import AppKit
import VPhoneInterfaceKit

/// The smaller sheets: what a guest answers, an install, a name, a list.
extension FormHeightRun {
    private static let log = (1 ... 14).map { "[*] line \($0) of what the tool wrote before it gave up" }.joined(separator: "\n")
    private static let longLog = log + "\nError: the last line says why"

    func guestSystem() async {
        let machine = Preview.path("research-01")
        for (name, isRunning) in [("guest-system", true), ("guest-system-stopped", false)] {
            Preview.guestSystemRunning = isRunning
            var controller: VPhoneLaunchpadGuestSystemController!
            await form(name, {
                controller = VPhoneLaunchpadGuestSystemController(model: model, machine: machine)
                return controller
            }) { stage in
                let guest: VPhoneLaunchpadGuestSystem = Self.value("guest", of: controller!)
                await stage.check(isRunning ? "loaded" : "stopped", dark: isRunning)
                stage.expect(VPhoneFormWording.details, shown: false)
                stage.expectInSight(String(localized: "Restore Selected"))
                guard isRunning else { return }
                let (profile, apps) = (guest.profile, guest.removedApps)
                guest.profile = nil
                guest.removedApps = nil
                await stage.check("loading")
                guest.loadError = Self.longError
                await stage.check("load-error")
                stage.expect(VPhoneFormWording.details)
                stage.expectInSight(String(localized: "Try Again"))
                guest.loadError = String(localized: "vphoned did not answer in time.")
                await stage.check("short-load-error")
                stage.expect(String(localized: "Try Again"))
                guest.loadError = nil
                guest.profile = profile
                guest.removedApps = VPhoneLaunchpadSlimming.removableApps.map {
                    VPhoneLaunchpadRemovedApp(id: $0.id, name: $0.name, restorable: true)
                }
                await stage.check("ten-apps")
                for app in guest.removedApps ?? [] {
                    stage.expectInSight(app.id)
                }
                stage.expectInSight(String(localized: "Restore Selected"))
                guest.removedApps = apps
                guest.isWorking = true
                await stage.check("working")
                guest.isWorking = false
                guest.restartPending = true
                guest.profileNote = String(localized: "\(0) turned off, \(141) turned back on.")
                await stage.check("restart-pending")
                stage.expect(VPhoneFormWording.details, shown: false)
                stage.expect(String(localized: "Restart Guest"))
                guest.profileNote! += " " + String(localized: "\(12) could not be changed.") + " " + Self.longError
                await stage.check("restart-pending-long")
                stage.expect(VPhoneFormWording.details)
                stage.expectInSight(String(localized: "Restart Guest"))
                guest.isRestarting = true
                guest.profileNote = String(localized: "The guest is restarting.")
                await stage.check("restarting")
                guest.isRestarting = false
                guest.restartPending = false
                guest.profileNote = nil
                guest.removedApps = []
                guest.appsNote = String(AttributedString(localized: "^[\(7) app](inflect: true) restored.").characters)
                await stage.check("restored")
                stage.expect(VPhoneFormWording.details, shown: false)
                stage.expectInSight(guest.appsNote!)
            }
        }
        Preview.guestSystemRunning = false
    }

    func coreBundleInstall() async {
        model.bundles.applyPreview(installing: true)
        await form("core-bundle-install", { VPhoneLaunchpadInstallController(model: model) }) { stage in
            await stage.check("downloading", dark: true)
            model.bundles.applyPreview(installing: false)
            await stage.check("failed")
            stage.expect(String(localized: "Checks failed"))
            stage.expectInSight(String(localized: "Host preflight failed. Fix the issue and retry, or skip to use this version anyway."))
            model.bundles.skipFailedChecks()
            await stage.check("skipped")
            model.bundles.dismissProgress()
            await stage.check("none")
        }
        model.bundles.applyPreview(installing: false)
    }

    func usbClient() async {
        await form("usb-client", { VPhoneLaunchpadUSBClientController(model: model, machine: Preview.path("research-01")) }) { stage in
            model.usb.applyPreview()
            await stage.check("opened")
            model.usb.applyPreview(installation: .init(step: .download, received: 1_400_000))
            await stage.check("downloading")
            stage.expect(VPhoneFormWording.details, shown: false)
            model.usb.applyPreview(installation: .init(step: .check))
            await stage.check("checking")
            model.usb.applyPreview(installation: .init(step: .install, error: VPhoneLaunchpadError(Self.longError, detail: Self.longLog)))
            await stage.check("failed")
            stage.expect(VPhoneFormWording.details)
        }
        model.usb.applyPreview()
    }

    func softwareUpdate() async {
        let sameSeries = VPhoneLaunchpadNames.bundleSeries.map { "\($0.major).\($0.minor).99" } ?? "3.5.99"
        for (name, version) in [("software-update", sameSeries), ("software-update-series", "99.0.0")] {
            let release = VPhoneLaunchpadUpdateRelease(
                version: version,
                downloadURL: VPhoneLaunchpadUSBClientRelease.page,
                size: 10_243_099,
                sha256: "",
                page: VPhoneLaunchpadUSBClientRelease.page,
            )
            model.updater.applyPreview(release)
            await form(name, { VPhoneLaunchpadUpdateController(model: model) }) { stage in
                await stage.check("opened", dark: true)
                stage.expect(String(localized: "Update and Relaunch"))
                model.updater.applyPreview(release, installation: .init(step: .download, received: 4_100_000))
                await stage.check("downloading")
                stage.expect(VPhoneFormWording.details, shown: false)
                model.updater.applyPreview(release, installation: .init(step: .check))
                await stage.check("checking")
                model.updater.applyPreview(release, installation: .init(step: .check, error: VPhoneLaunchpadError(Self.longError, detail: Self.longLog)))
                await stage.check("failed")
                stage.expect(VPhoneFormWording.details)
                stage.expect(String(localized: "Retry"))
            }
        }
        model.updater.applyPreview(nil)
    }

    func hostSetup() async {
        await form("host-setup", { VPhoneLaunchpadHostSetupController(model: model) }) { stage in
            await stage.check("passed", dark: true)
            model.helper.applyPreview(.notInstalled)
            model.host.applyPreview(blocked: true)
            await stage.check("blocked")
            stage.expect(VPhoneFormWording.details, shown: false)
            stage.expectInSight(String(localized: "Install…"))
            model.host.setSkipped(.developerTools, true)
            await stage.check("skipped")
            model.host.setSkipped(.developerTools, false)
            model.helper.applyPreview(.ready("1"))
            model.host.applyPreview(blocked: false)
            model.usb.applyPreview(hasOwnClient: true)
            await stage.check("own-client")
            model.usb.applyPreview([Preview.path("research-01"): .connected], hasOwnClient: true)
            await stage.check("own-client-in-use")
            model.usb.applyPreview()
        }
    }

    func names() async {
        // In a folder with a short path, which leaves room for a name.
        let machine = Preview.labMachine
        /// Types `text` into the sheet's field.
        @MainActor func type(_ text: String, in controller: NSViewController) {
            let field = Self.first(VPhoneTextField.self, in: controller.view)!
            field.stringValue = text
            field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        }
        var controller: NSViewController!
        await form("take-snapshot", {
            controller = VPhoneLaunchpadTakeSnapshotSheetController(machine: machine, taken: ["clean"]) { _, _ in }
            return controller
        }) { stage in
            await stage.check("opened")
            type("clean", in: controller)
            await stage.check("taken")
            stage.expect(VPhoneFormWording.details, shown: false)
            stage.expect(String(localized: "A snapshot with this name already exists."))
            type("a b", in: controller)
            let note = Self.first(VPhoneLaunchpadNoteField.self, in: controller.view)!.textView
            note.window?.makeFirstResponder(note)
            note.insertText(Self.longError + " " + Self.longError, replacementRange: note.selectedRange())
            await stage.check("long-note")
            if note.bounds.height <= note.visibleRect.height || note.visibleRect.maxY < note.bounds.maxY - 1 {
                failures.append("take-snapshot: of a note \(note.bounds.height) tall \(note.visibleRect) shows")
            }
        }
        await form("rename", {
            controller = VPhoneLaunchpadNameSheetController(
                title: String(localized: "Rename \(machine.name)"), action: String(localized: "Rename"),
                initial: machine.name, machine: machine,
            ) { _ in }
            return controller
        }) { stage in
            await stage.check("opened")
            stage.expect(VPhoneFormWording.details, shown: false)
            type(String(repeating: "long-name-", count: 12), in: controller)
            await stage.check("too-long")
        }
        // Two guests with one identity must not run at once: the switch, the
        // text and what the sheet asks for say the same.
        var asked: Bool?
        await form("clone", {
            controller = VPhoneLaunchpadCloneSheetController(model: model, machine: machine) { asked = $1 }
            return controller
        }) { stage in
            let identity = Self.first(NSSwitch.self, in: controller.view)!
            let clone = Self.all(NSButton.self, in: controller.view).first { $0.title == String(localized: "Clone") }!
            @MainActor func expect(_ isNew: Bool, _ state: String) async {
                // The knob takes half a second to the other side.
                await stage.check(state, wait: 600)
                stage.expect(VPhoneFormWording.details, shown: false)
                stage.expect(String(localized: "The clone gets its own ECID, UDID and MAC address, so it can run alongside the original. The guest asks to trust this Mac again the first time it connects."), shown: isNew)
                stage.expect(String(localized: "The clone is the same device as the original. Run only one of them at a time."), shown: !isNew)
                asked = nil
                clone.performClick(nil)
                if identity.state != (isNew ? .on : .off) || asked != isNew {
                    failures.append("clone: in \(state) the switch is \(identity.state == .on ? "on" : "off"), and the sheet asks for \(String(describing: asked))")
                }
            }
            await expect(true, "opened")
            type(String(repeating: "long-name-", count: 12), in: controller)
            await stage.check("too-long")
            type("Apricot", in: controller)
            identity.performClick(nil)
            await expect(false, "same-identity")
            identity.performClick(nil)
            await expect(true, "own-identity-again")
        }
    }

    /// The keys in the note: in and out of it, a new line, a snapshot, and out
    /// of the sheet.
    func noteKeys() async {
        if let only, !"take-snapshot-keys".contains(only) { return }
        let parent = NSWindow(contentRect: NSRect(x: -10000, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.orderBack(nil)
        for (key, code) in [("\r", 36), ("\u{1B}", 53)] as [(String, UInt16)] {
            var note: String?
            let sheet = VPhoneLaunchpadTakeSnapshotSheetController(machine: Preview.labMachine, taken: []) { note = $1 }
            parent.present(sheet)
            let window = sheet.view.window!
            @MainActor func press(_ key: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
                window.sendEvent(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code,
                )!)
            }
            let field = Self.first(VPhoneLaunchpadNoteField.self, in: sheet.view)!.textView
            window.makeFirstResponder(Self.first(VPhoneTextField.self, in: sheet.view)!)
            press("\t", 48)
            if window.firstResponder !== field {
                failures.append("take-snapshot: Tab goes from the name to \(String(describing: window.firstResponder))")
            }
            press("\t", 48)
            if window.firstResponder === field || !field.string.isEmpty {
                failures.append("take-snapshot: Tab does not leave the note, which is “\(field.string)”")
            }
            window.makeFirstResponder(field)
            press("a", 0)
            press("\r", 36, .option)
            press("b", 11)
            press(key, code)
            try? await Task.sleep(for: .milliseconds(600))
            if parent.attachedSheet != nil || note != (code == 36 ? "a\nb" : nil) {
                failures.append("take-snapshot: key \(code) leaves the sheet \(parent.attachedSheet == nil ? "closed" : "open") with the note \(String(describing: note))")
            }
            if let sheet = parent.attachedSheet {
                parent.endSheet(sheet)
            }
        }
        parent.close()
    }

    // MARK: - Lists

    func firmware() async {
        model.ipswImport.applyPreview(.init(fileName: "iPhone17,3_27.0_24A435_Restore.ipsw", fraction: 0.4))
        await form("ipsw-import", { VPhoneLaunchpadIPSWImportController(model: model) }) { stage in
            await stage.check("short")
            model.ipswImport.applyPreview(.init(fileName: "iPad16,1,iPad16,2_" + String(repeating: "long-name-", count: 9) + "Restore.ipsw", fraction: 0.8))
            await stage.check("long")
        }
        model.ipswImport.applyPreview(nil)

        Preview.ipswSelection = nil
        var controller: VPhoneLaunchpadIPSWCacheController!
        await form("ipsw-cache", {
            controller = VPhoneLaunchpadIPSWCacheController(model: model)
            return controller
        }) { stage in
            let state: VPhoneLaunchpadIPSWCacheController.State = Self.value("state", of: controller!)
            await stage.check("listed")
            let scan = state.scan!
            state.selection = [scan.ipsws[0].id]
            await stage.check("in-use", dark: true)
            state.selection = []
            await stage.check("none-selected")
            state.scan = .init(cacheDirectories: scan.cacheDirectories)
            await stage.check("empty")
            state.scan = nil
            await stage.check("loading")
        }
    }

    func templates() async {
        var controller: VPhoneLaunchpadTemplatesController!
        await form("templates", {
            controller = VPhoneLaunchpadTemplatesController(model: model)
            return controller
        }) { stage in
            let state: VPhoneLaunchpadTemplatesController.State = Self.value("state", of: controller!)
            let list = Preview.templateList!
            await stage.check("listed")
            stage.expectAllColumns()
            stage.expect(String(localized: "Unfinished build"))
            stage.expect(String(localized: "Current: new machines with the same options are cloned from it."))
            let labels = Self.all(NSImageView.self, in: controller!.view).compactMap { $0.accessibilityLabel() }
            let reasons = list.templates.last!.staleReasons
            if !labels.contains(String(localized: "Current")) || !labels.contains(String(localized: "Unfinished build"))
                || !labels.contains(where: { label in !reasons.isEmpty && reasons.allSatisfy(label.contains) })
            {
                failures.append("templates: the State column says only \(labels)")
            }
            state.selection = [list.templates.last!.path]
            await stage.check("outdated", dark: true)
            stage.expectInSight(reasons[0])
            state.selection = [list.building[0].path]
            await stage.check("unfinished-build")
            stage.expect(String(localized: "A template build stopped before it finished: \(list.building[0].name)"))
            state.selection = []
            await stage.check("none-selected")
            var rest = list
            rest.building = []
            library.applyPreviewTemplates(rest)
            await stage.check("no-build")
            rest.templates = []
            library.applyPreviewTemplates(rest)
            await stage.check("empty")
            stage.expect(String(localized: "No Templates"))
            library.applyPreviewTemplates(nil)
            await stage.check("loading")
            library.applyPreviewTemplates(rest, error: "vm template list failed.\nError: the last line says why")
            await stage.check("error")
            stage.expectInSight("the last line says why\n\nvm template list failed.")
            stage.expectInSight(String(localized: "Unable to List Templates"))
            stage.expectInSight(String(localized: "Try Again"))
            library.applyPreviewTemplates(rest, error: Self.longLog)
            await stage.check("long-error", dark: true)
            stage.expectInSight(String(localized: "Unable to List Templates"))
            stage.expect("the last line says why\n\n" + Self.log)
            stage.expectReason(atEnd: false)
            stage.expectInSight(String(localized: "Try Again"))
            library.applyPreviewTemplates()
        }
    }

    func snapshots() async {
        let machine = Preview.labMachine
        var controller: VPhoneLaunchpadSnapshotsController!
        await form("snapshots", {
            controller = VPhoneLaunchpadSnapshotsController(model: model, machine: machine)
            return controller
        }) { stage in
            let list: VPhoneLaunchpadSnapshotList = Self.value("list", of: controller!)
            await stage.check("stopped")
            let run = Self.maintain(library, machine)
            await run.say(FormStage.consoleLine)
            await stage.check("busy", dark: true)
            await run.end(0)
            await stage.check("stopped-again")
            list.snapshots = []
            await stage.check("empty")
            list.snapshots = nil
            await stage.check("loading")
            list.error = Self.longError
            await stage.check("error")
            stage.expectInSight(String(localized: "Try Again"))
            list.error = Self.longLog
            await stage.check("long-error", dark: true)
            stage.expectInSight(String(localized: "Unable to List Snapshots"))
            stage.expect("the last line says why\n\n" + Self.log)
            stage.expectReason(atEnd: false)
            stage.expectInSight(String(localized: "Try Again"))
        }
        await form("snapshots-running", { VPhoneLaunchpadSnapshotsController(model: model, machine: Preview.path("research-01")) }) { stage in
            await stage.check("running")
            stage.expect(VPhoneFormWording.details, shown: false)
        }
    }
}
