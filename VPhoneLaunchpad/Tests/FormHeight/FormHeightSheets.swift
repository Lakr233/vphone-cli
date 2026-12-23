import AppKit
import VPhoneInterfaceKit

/// The smaller sheets: what a guest answers, an install, a name.
extension FormHeightRun {
    private static let longLog = (1 ... 14).map { "[*] line \($0) of what the tool wrote before it gave up" }.joined(separator: "\n")
        + "\nError: the last line says why"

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
                guard isRunning else { return }
                let (profile, apps) = (guest.profile, guest.removedApps)
                guest.profile = nil
                guest.removedApps = nil
                await stage.check("loading")
                guest.loadError = Self.longError
                await stage.check("load-error")
                stage.expect(VPhoneFormWording.details)
                guest.loadError = nil
                guest.profile = profile
                guest.removedApps = apps
                guest.isWorking = true
                await stage.check("working")
                guest.isWorking = false
                guest.restartPending = true
                guest.profileNote = String(localized: "\(0) turned off, \(141) turned back on.")
                await stage.check("restart-pending")
                stage.expect(VPhoneFormWording.details, shown: false)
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

    func hostSetup() async {
        await form("host-setup", { VPhoneLaunchpadHostSetupController(model: model) }) { stage in
            await stage.check("passed", dark: true)
            model.host.applyPreview(blocked: true)
            await stage.check("blocked")
            stage.expect(VPhoneFormWording.details, shown: false)
            model.host.setSkipped(.developerTools, true)
            await stage.check("skipped")
            model.host.setSkipped(.developerTools, false)
            model.host.applyPreview(blocked: false)
            model.usb.applyPreview(hasOwnClient: true)
            await stage.check("own-client")
            model.usb.applyPreview([Preview.path("research-01"): .connected], hasOwnClient: true)
            await stage.check("own-client-in-use")
            model.usb.applyPreview()
        }
    }

    func names() async {
        let machine = Preview.path("research-01")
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
            let note = Self.all(NSTextField.self, in: controller.view).last { $0.isEditable }!
            note.stringValue = Self.longError + " " + Self.longError
            note.invalidateIntrinsicContentSize()
            await stage.check("long-note")
        }
        for (name, make) in [
            ("rename", { VPhoneLaunchpadNameSheetController(
                title: String(localized: "Rename \(machine.name)"), action: String(localized: "Rename"),
                initial: machine.name, machine: machine,
            ) { _ in } }),
            ("clone", { VPhoneLaunchpadCloneSheetController(model: self.model, machine: machine) { _, _ in } }),
        ] as [(String, () -> NSViewController)] {
            await form(name, {
                controller = make()
                return controller
            }) { stage in
                await stage.check("opened")
                stage.expect(VPhoneFormWording.details, shown: false)
                type(String(repeating: "long-name-", count: 12), in: controller)
                await stage.check("too-long")
                type("Apricot", in: controller)
                if let identity = Self.first(NSSwitch.self, in: controller.view) {
                    identity.performClick(nil)
                    await stage.check("same-identity")
                }
            }
        }
    }
}
