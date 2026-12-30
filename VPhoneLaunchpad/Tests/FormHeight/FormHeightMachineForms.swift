import AppKit
import VPhoneInterfaceKit

extension FormHeightRun {
    // MARK: - New Machine

    /// A private value of a controller, for the states a click cannot reach.
    static func value<Value>(_ name: String, of object: Any) -> Value {
        Mirror(reflecting: object).children.first { $0.label == name }!.value as! Value
    }

    /// The preview's catalog with an Apple TV, a Vision Pro and a release that
    /// has a cloudOS of its own.
    static let catalog: VPhoneLaunchpadFirmwareCatalog = {
        let base = "https://updates.cdn-apple.com/example"
        func pairings(_ system: String, _ file: String) -> String {
            """
            [{"ios":{"name":"\(system) 26.6.2","url":"\(base)/\(file)_26.6.2_23G90_Restore.ipsw"},"recommendedCloudOS":{"name":"cloudOS 26.4","url":"\(base)/cloudos-26.4"}},
             {"ios":{"name":"\(system) 27.0","url":"\(base)/\(file)_27.0_24A435_Restore.ipsw"},"recommendedCloudOS":{"name":"cloudOS 26.4","url":"\(base)/cloudos-26.4"},"matchingCloudOS":{"name":"cloudOS 27.0","url":"\(base)/cloudos-27.0"}}]
            """
        }
        let json = """
        {"device":"iPhone17,3","pairings":\(pairings("iOS", "iPhone17,3")),"devices":[
          {"productType":"iPhone17,3","name":"iPhone 16","family":"iPhone","pairings":\(pairings("iOS", "iPhone17,3"))},
          {"productType":"AppleTV14,1","name":"Apple TV 4K (3rd generation)","family":"Apple TV","pairings":\(pairings("tvOS", "AppleTV14,1"))},
          {"productType":"RealityDevice14,1","name":"Apple Vision Pro","family":"Apple Vision","pairings":\(pairings("visionOS", "RealityDevice14,1"))}
        ]}
        """
        return try! JSONDecoder().decode(VPhoneLaunchpadFirmwareCatalog.self, from: Data(json.utf8))
    }()

    static let longError = "Unable to read the firmware catalog. Error: the server at updates.cdn-apple.com did not answer within 60 seconds, and there is no copy of an earlier answer in the library. Check the connection of this Mac and try again, or choose the two files yourself in Advanced Options."

    func newMachine() async {
        var controller: VPhoneLaunchpadNewMachineController!
        await form("new-machine", {
            controller = VPhoneLaunchpadNewMachineController(model: model) { _ in }
            return controller
        }) { stage in
            let form: VPhoneLaunchpadNewMachineForm = Self.value("form", of: controller!)
            form.name = "Apricot"
            await stage.check("loaded", dark: true)
            let error = form.catalogError
            form.catalog = nil
            await stage.check("loading")
            form.catalogError = Self.longError
            await stage.check("catalog-error")
            form.catalogError = error
            form.catalog = Self.catalog
            form.choose("iPhone17,3")
            await stage.check("own-cloudos-offered")
            form.ownCloudOSChoice = true
            await stage.check("own-cloudos")
            form.ownCloudOSChoice = nil
            form.name = "research-01"
            await stage.check("name-taken")
            form.name = "a b"
            await stage.check("name-invalid")
            form.name = "Apricot"
            form.choosePatches(VPhoneLaunchpadPatchSelection(preset: VPhoneLaunchpadPatchSelection.minimalPreset))
            form.ownCloudOSChoice = false
            await stage.check("minimal")
            form.choosePatches(VPhoneLaunchpadPatchSelection())
            form.ownCloudOSChoice = nil
            form.choose("RealityDevice14,1")
            await stage.check("vision")
            form.diskSizeGB = 100_000
            await stage.check("vision-space-short")
            form.choose("iPhone17,3")
            form.usesTemplate = false
            form.ownCloudOSChoice = true
            await stage.check("space-short")
            form.ownCloudOSChoice = nil
            form.choose("iPhone17,3")
            form.cpu = 3
            form.memoryMB = 16384
            form.diskSizeGB = 128
            form.network = "tunnel"
            await stage.check("changed")
            form.location = "/dev/x"
            await stage.check("storage-problem")
            form.location = VPhoneLaunchpadMachineLocations.defaultRoot
            form.usesCustomSources = true
            await stage.check("custom-missing")
            form.iphoneSource = "/Volumes/Lab/firmware/iPhone17,3_27.0_24A435_Restore.ipsw"
            form.cloudOSSource = "https://updates.cdn-apple.com/example/cloudos-26.4"
            await stage.check("custom")
            form.usesCustomSources = false
            model.bundles.applyPreview(installing: true)
            await stage.check("no-bundle")
            model.bundles.applyPreview(installing: false)
            await stage.check("loaded-again")
        }
    }

    func advancedOptions() async {
        for (page, title) in [
            (VPhoneLaunchpadNewMachineController.Page.hardware, "hardware"), (.template, "template"), (.slimming, "slimming"),
            (.firmware, "firmware"), (.patches, "patches"), (.storage, "storage"),
        ] {
            let form = VPhoneLaunchpadNewMachineForm(model: model)
            form.start()
            form.name = "Apricot"
            form.catalog = Self.catalog
            form.choose("iPhone17,3")
            await form.loadPatchCatalog()
            let view = VPhoneLaunchpadNewMachineAdvancedView(page: page, form: form)
            await self.form("advanced-\(title)", size: NSSize(width: 520, height: page == .patches ? 580 : 420), { Self.controller(view) }) { stage in
                await stage.check("standard", dark: page == .patches)
                form.network = "none"
                form.diskSizeGB = 512
                form.usesTemplate = false
                form.slimming.trim = .conservative
                form.slimming.removesApps = true
                form.keepArtifacts = true
                form.ownCloudOSChoice = true
                await stage.check("changed")
                form.usesTemplate = false
                form.slimming.slim = false
                await stage.check("not-slim")
                form.usesTemplate = true
                form.slimming.slim = true
                form.slimming.trim = .standard
                form.slimming.keptLanguages = "x!"
                form.location = "/dev/x"
                form.network = "tunnel"
                form.ownCloudOSChoice = nil
                await stage.check("problems")
                form.location = VPhoneLaunchpadMachineLocations.defaultRoot
                form.slimming.keptLanguages = ""
                form.usesCustomSources = true
                await stage.check("custom")
                form.iphoneSource = "https://updates.cdn-apple.com/example/iPhone12,1_18.6_22G90_Restore.ipsw"
                await stage.check("custom-ios-18")
                form.usesCustomSources = false
                form.patchCatalog = nil
                await stage.check("patches-loading")
                form.patchCatalogError = Self.longError
                await stage.check("patches-error")
                form.patchCatalogError = "No Core Bundle version is in use."
                await stage.check("patches-short-error")
                if page == .patches {
                    stage.expectInSight(String(localized: "Try Again"))
                    Self.press("Try Again", in: view)
                }
                await stage.check("patches-read-again")
                if page == .patches, form.patchCatalog == nil || form.patchCatalogError != nil {
                    failures.append("advanced-patches: Try Again did not read the patches")
                }
                form.patchCatalogError = nil
                form.choosePatches(VPhoneLaunchpadPatchSelection(preset: "standard", blocked: ["system-vphoned-boot-install", "avpbooter-boot-dgst_bypass"]))
                await stage.check("patches-essential-off")
                form.choosePatches(VPhoneLaunchpadPatchSelection(
                    preset: "standard",
                    allowed: ["kernel-exp-vmapplekrw_kext", "system-vmapplekrw-exp-tools"],
                ))
                await stage.check("libvmapplekrw", dark: page == .patches)
                form.choosePatches(VPhoneLaunchpadPatchSelection(presetFile: "/Volumes/Lab/presets/standard-modified.plist"))
                await stage.check("patches-file")
                form.choosePatches(VPhoneLaunchpadPatchSelection(preset: VPhoneLaunchpadPatchSelection.minimalPreset))
                await stage.check("minimal", dark: page == .patches)
                form.choosePatches(VPhoneLaunchpadPatchSelection(
                    preset: VPhoneLaunchpadPatchSelection.minimalPreset,
                    allowed: ["filesystem-exp-trusted_darwinos"],
                ))
                await stage.check("trusted-environment")
                form.choosePatches(VPhoneLaunchpadPatchSelection())
                form.choose("AppleTV14,1")
                form.bootstrap.wantsBootstrap = true
                await stage.check("apple-tv")
                model.bundles.applyPreview(installing: true)
                await stage.check("no-bundle")
                model.bundles.applyPreview(installing: false)
            }
        }
    }

    // MARK: - Machine settings

    /// What the user does in a pop-up.
    static func choose(_ index: Int, in popUp: NSPopUpButton) {
        popUp.selectItem(at: index)
        popUp.sendAction(popUp.action, to: popUp.target)
    }

    func machineSettings() async {
        let lab = library.machines.first { $0.path == Preview.labMachine }!
        let research = library.machines.first { $0.name == "research-01" }!
        for (name, machines) in [("machine-settings", [lab]), ("machines-settings", [lab, research])] {
            var controller: NSViewController!
            await form(name, {
                controller = VPhoneLaunchpadMachineSettingsController(model: model, machines: machines)
                return controller
            }) { stage in
                let segments = Self.first(NSSegmentedControl.self, in: controller.view)
                for (page, title) in ["general", "network", "forwards"].enumerated() {
                    guard segments != nil || page == 0 else { continue }
                    stage.part = segments == nil ? "" : title
                    if let segments {
                        segments.selectedSegment = page
                        segments.sendAction(segments.action, to: segments.target)
                    }
                    await stage.check("opened", dark: page == 1)
                }
                @MainActor func popUps() -> [NSPopUpButton] {
                    Self.all(NSPopUpButton.self, in: controller.view)
                }
                @MainActor func show(_ page: Int, _ title: String) {
                    guard let segments else { return }
                    stage.part = title
                    segments.selectedSegment = page
                    segments.sendAction(segments.action, to: segments.target)
                }
                show(1, "network")
                let mode = popUps().first { $0.numberOfItems == 3 }!
                for (index, title) in ["nat", "tunnel", "none"].enumerated() {
                    Self.choose(index, in: mode)
                    await stage.check(title)
                }
                Self.choose(0, in: mode)
                if let address = popUps().first(where: { $0.numberOfItems == 2 && $0.itemTitle(at: 0) != "TCP" }) {
                    Self.choose(1, in: address)
                    await stage.check("manual")
                }
                guard segments != nil else { return }
                show(2, "forwards")
                for port in 0 ..< 7 {
                    let fields = Self.all(VPhoneTextField.self, in: controller.view).suffix(2)
                    for (field, text) in zip(fields, ["\(8000 + port)", "22"]) {
                        field.stringValue = text
                        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
                        field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                    Self.all(VPhoneButton.self, in: controller.view).last { $0.toolTip == String(localized: "Add") }?.performClick(nil)
                    if port == 0 || port == 6 {
                        await stage.check("\(port + 1)-forwards")
                        stage.expectInSight("TCP 127.0.0.1:\(8000 + port) → 22")
                    }
                }
                show(1, "network")
                Self.choose(2, in: mode)
                await stage.check("none-with-forwards")
                show(2, "forwards")
                await stage.check("none-with-forwards")
            }
        }
    }

    // MARK: - Patch settings

    func patchSettings() async {
        var controller: VPhoneLaunchpadPatchSettingsController!
        await form("patch-settings", size: NSSize(width: 800, height: 680), {
            controller = VPhoneLaunchpadPatchSettingsController(model: model, initial: VPhoneLaunchpadPatchSelection()) { _ in }
            return controller
        }) { stage in
            await stage.check("opened", wait: 500, dark: true)
            let table = Self.first(NSTableView.self, in: controller.view)!
            for row in 0 ..< table.numberOfRows {
                table.selectRowIndexes([row], byExtendingSelection: false)
                await stage.check("row-\(row)", wait: 50)
            }
            table.selectRowIndexes([0, 1, 2], byExtendingSelection: false)
            await stage.check("three")
            for row in [0, 7, 8] {
                (Self.first(NSButton.self, in: table.view(atColumn: 0, row: row, makeIfNecessary: true)!) ?? NSButton()).performClick(nil)
            }
            await stage.check("essential-off")
            table.deselectAll(nil)
            await stage.check("none-selected")

            // Switch to Minimal to verify all three preset option checkboxes fit
            // on the header without altering header or table height.
            let preset = Self.first(NSPopUpButton.self, in: controller.view)!
            preset.selectItem(at: 2)
            preset.sendAction(preset.action, to: preset.target)
            await stage.check("minimal", wait: 300, dark: true)

            // The next preset cannot be read, for a reason longer than the
            // place of the list.
            let reason = (1 ... 14).map { "line \($0): \(Self.longError)" }.joined(separator: "\n")
            Preview.patchReading = .failed(reason)
            preset.selectItem(at: preset.indexOfSelectedItem == 0 ? 1 : 0)
            preset.sendAction(preset.action, to: preset.target)
            await stage.check("not-listed", dark: true)
            stage.expect(String(localized: "Unable to List Patches"))
            stage.expect(reason)
            stage.expectInSight(String(localized: "Try Again"))
            expectDone(false, in: stage)
            stage.expectReason(atEnd: true)
            Preview.patchReading = .failed(reason + "\nError: the last line says why")
            Self.press("Try Again", in: controller.view)
            await stage.check("not-listed-reason-first", dark: true)
            stage.expect("the last line says why\n\n" + reason)
            stage.expectReason(atEnd: false)
            Preview.patchReading = .failed("No Core Bundle version is in use.")
            Self.press("Try Again", in: controller.view)
            await stage.check("not-listed-again")
            stage.expectInSight("No Core Bundle version is in use.")
            Preview.patchReading = .done
            Self.press("Try Again", in: controller.view)
            await stage.check("listed-again")
            stage.expect(String(localized: "Unable to List Patches"), shown: false)
            expectDone(true, in: stage)
        }

        Preview.patchReading = .failed("No Core Bundle version is in use.")
        await form("patch-settings-failed", size: NSSize(width: 800, height: 680), {
            controller = VPhoneLaunchpadPatchSettingsController(model: model, initial: VPhoneLaunchpadPatchSelection()) { _ in }
            return controller
        }) { stage in
            await stage.check("not-listed", wait: 500)
            stage.expectInSight(String(localized: "Unable to List Patches"))
            stage.expectInSight("No Core Bundle version is in use.")
            stage.expectInSight(String(localized: "Try Again"))
            expectDone(false, in: stage)
            Preview.patchReading = .done
            Self.press("Try Again", in: controller.view)
            await stage.check("listed")
            stage.expect(String(localized: "Unable to List Patches"), shown: false)
            expectDone(true, in: stage)
        }
        Preview.patchReading = .done
    }

    /// Done keeps a choice only when its patches are listed.
    private func expectDone(_ isEnabled: Bool, in stage: FormStage) {
        let done = Self.all(NSButton.self, in: stage.controller.view).first { $0.title == String(localized: "Done") }
        if done?.isEnabled != isEnabled {
            failures.append("\(stage.name): Done is \(isEnabled ? "off" : "on")")
        }
    }

    private static func press(_ title: String.LocalizationValue, in view: NSView) {
        all(NSButton.self, in: view).first { $0.title == String(localized: title) && !$0.isHiddenOrHasHiddenAncestor }?.performClick(nil)
    }

    // MARK: - Creation

    func creating(_ creation: VPhoneLaunchpadCreationPipeline) async {
        let options = VPhoneLaunchpadCreationPipeline.Options(
            name: "ios27-rc", libraryRoot: VPhoneLaunchpadMachineLocations.defaultRoot, bundleVersion: Preview.releases[1].version,
            iphoneSource: Preview.creationOptions.iphoneSource, cloudOSSource: Preview.creationOptions.cloudOSSource,
            cpuCount: 8, memoryMB: 8192, diskSizeGB: 64, network: "nat", patches: VPhoneLaunchpadPatchSelection(), keepArtifacts: false,
            usesTemplate: false, slimming: VPhoneLaunchpadSlimming(),
        )
        let alone = VPhoneLaunchpadCreationPipeline(options: options, bundles: model.bundles, helper: model.helper, library: library)
        alone.applyPreview(.restoring)
        await form("creation-alone", { VPhoneLaunchpadCreationController(model: model, creation: alone) }) { stage in
            await stage.check("restoring")
            alone.applyPreview(.downloading(0.42))
            await stage.check("downloading")
            alone.applyPreview(.setupFailed)
            await stage.check("setup-failed")
            alone.applyPreview(.notCreated)
            await stage.check("not-created")
            // After closing no list has it, so it says so before.
            stage.expect(alone.failure!.reason + "\n" + String(localized: "No machine was created. Retry here, or start over after closing."))
        }
        creation.applyPreview(.settingUpTemplate)
        await form("creation", { VPhoneLaunchpadCreationController(model: model, creation: creation) }) { stage in
            await stage.check("setting-up", dark: true)
            stage.expectInSight(VPhoneLaunchpadCreationStep.setUpTemplate.title)
            creation.applyPreview(.downloading(0.42))
            await stage.check("downloading")
            creation.applyPreview(.failed)
            await stage.check("failed")
            creation.applyPreview(.cancelled)
            await stage.check("cancelled")
            stage.expect(creation.failure!.message)
            creation.applyPreview(.setupFailed)
            await stage.check("setup-failed")
            // The line that says why, not only what failed.
            stage.expect(creation.failure!.reason)
            creation.applyPreview(.installFailed)
            await stage.check("install-failed")
            stage.expect(creation.failure!.reason + "\n" + creation.failure!.message)
            // A refused option: the reason, not the usage after it.
            let refused = VPhoneFormMessage.failure(VPhoneLaunchpadError(
                "It failed.", detail: "$ vphone-cli vm new a b\nError: Unexpected argument 'b'\nUsage: vphone-cli vm new <name>\n  See 'vphone-cli vm new --help' for more information.\n",
            ))
            if refused.text != "Unexpected argument 'b'\nIt failed." || refused.details?.contains("--help") != true {
                failures.append("creation: a refused option reads “\(refused.text)”")
            }
            reasons()
            creation.applyPreview(.clonedFromTemplate)
            await stage.check("cloned")
            creation.applyPreview(.builtTemplate)
            await stage.check("built", wait: 500)
        }
        creation.applyPreview(.restoring)
    }

    /// A command that failed says why wherever it is shown, and names itself
    /// only among the details.
    private func reasons() {
        func failed(_ lines: [String]) -> VPhoneLaunchpadError {
            VPhoneLaunchpadError(command: "vphone-cli vm new a", output: VPhoneLaunchpadCommandResult(status: 1, lines: lines))
        }
        let action = String(localized: "Unable to Complete Action")
        let plain = failed(["one", "Error: why"])
        let wrapped = VPhoneLaunchpadError("Unable to Start a", detail: VPhoneLaunchpadError.message(for: plain))
        let usage = (1 ... 20).map { "usage \($0)" }
        let long = failed(["one", "Error: why"] + usage)
        let silent = failed([])
        for (what, text, expected) in [
            ("form", VPhoneFormMessage.failure(plain).text, "why"),
            ("details", VPhoneFormMessage.failure(plain).details ?? "", "vphone-cli vm new a\none\nError: why"),
            ("line", plain.localizedDescription, "why"),
            ("alert", plain.alert.title + "|" + plain.alert.text, action + "|why\n\none"),
            ("list", VPhoneFormMessage.failure(output: VPhoneLaunchpadError.message(for: plain)).text, "why\n\none"),
            ("transcript", plain.transcript ?? "", "vphone-cli vm new a\none\nError: why"),
            ("wrapped alert", wrapped.alert.title + "|" + wrapped.alert.text, "Unable to Start a|why\n\none"),
            ("wrapped line", wrapped.reason, "why"),
            ("long usage", long.message + "|" + (long.detail ?? ""), "why|Error: why\n" + usage.suffix(12).joined(separator: "\n")),
            ("silent form", VPhoneFormMessage.failure(silent).text, silent.message),
            ("silent alert", silent.alert.title + "|" + silent.alert.text, action + "|" + silent.message),
            ("no reason", VPhoneFormMessage.failure(failed(["one", "two"])).text, silent.message + "\ntwo"),
            ("plain alert", VPhoneLaunchpadError("It failed.", detail: "Try again.").alert.text, "Try again."),
        ] where text != expected {
            failures.append("reasons: \(what) reads “\(text)”")
        }
    }
}
