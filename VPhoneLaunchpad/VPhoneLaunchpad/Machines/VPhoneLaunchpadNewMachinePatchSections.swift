import AppKit
import VPhoneInterfaceKit

// The sections of New Machine's Patches page.

// MARK: - Preset pop-up

extension VPhonePopUp<String> {
    /// Lists the bundle's presets, then a line and Other…, which stands for
    /// `VPhoneLaunchpadPatchSelection.otherPresetTag`.
    func setPresets(_ presets: [VPhoneLaunchpadPatchCatalog.Preset]) {
        let line = "\u{1}line"
        setOptions(presets.map { ($0.identifier, $0.displayTitle) } + [
            (line, ""),
            (VPhoneLaunchpadPatchSelection.otherPresetTag, String(localized: "Other…")),
        ])
        // In the option's place rather than beside it, as the pop-up finds
        // its values by position.
        guard let menu, let item = menu.item(at: presets.count), !item.isSeparatorItem else { return }
        let current = selected
        menu.removeItem(at: presets.count)
        menu.insertItem(.separator(), at: presets.count)
        selected = current
    }
}

// MARK: - Patches

final class VPhoneLaunchpadPatchPresetSection: VPhoneFormSection {
    private let form: VPhoneLaunchpadNewMachineForm
    private let preset = VPhonePopUp<String>()
    private let presetFileRow = VPhoneFormRow.value(String(localized: "Preset File"))
    private let changes = VPhoneLabel("", .secondary)
    private let settings = VPhoneButton(String(localized: "Patch Settings…"))
    private let presetRow: VPhoneFormRow
    private let settingsRow: VPhoneFormRow

    init(_ form: VPhoneLaunchpadNewMachineForm) {
        self.form = form
        preset.setAccessibilityLabel(String(localized: "Preset"))
        presetRow = VPhoneFormRow(String(localized: "Preset"), preset)
        settingsRow = VPhoneFormRow(String(localized: "Patches"), VPhoneStackView.horizontal([changes, settings]))
        super.init(String(localized: "Patches"), footerLines: 2, [presetRow, presetFileRow, settingsRow])
        preset.onChange = { [weak self] in self?.choosePreset($0) }
        settings.onPress = { [weak self] in self?.showSettings() }
        observe { $0.updateRows() }
        observe { $0.updateNote() }
    }

    private func updateRows() {
        let catalog = form.patchCatalog
        let file = form.patches.presetFile
        presetRow.isEnabled = catalog != nil
        settingsRow.isEnabled = catalog != nil
        presetFileRow.isEnabled = file != nil
        presetFileRow.value = file ?? String(localized: "None")
        changes.text = form.patches.hasOverrides
            ? String(localized: "\(form.patches.blocked.count + form.patches.allowed.count) changed from the preset")
            : ""
        guard let catalog else {
            preset.showOnly(form.patchCatalogError == nil ? String(localized: "Loading…") : String(localized: "Unavailable"))
            return
        }
        preset.setPresets(catalog.presets)
        preset.selected = form.patches.preset
    }

    /// Switching preset here re-bases the overrides for the same reason the editor
    /// does: they are read as a difference from whichever preset is active.
    private func choosePreset(_ identifier: String) {
        if identifier == VPhoneLaunchpadPatchSelection.otherPresetTag {
            // The preset stays the one in use until a file is chosen.
            preset.selected = form.patches.preset
            VPhoneLaunchpadPresetFilePanel.choose { [form] path in
                form.choosePatches(VPhoneLaunchpadPatchSelection(presetFile: path))
            }
            return
        }
        guard identifier != form.patches.preset else {
            return
        }
        form.choosePatches(VPhoneLaunchpadPatchSelection(preset: identifier))
    }

    private func showSettings() {
        window?.present(VPhoneLaunchpadPatchSettingsController(
            model: form.model,
            initial: form.patches,
            bundleVersion: form.bundleVersion,
        ) { [form] selection in
            form.choosePatches(selection)
        })
    }

    /// What the preset is, unless something is wrong with the choice.
    private func updateNote() {
        let patches = form.patches
        footer = form.patchCatalog?.preset(patches.preset)?.displaySummary
        message = form.patchCatalogError.map(failure)
            ?? form.patchCatalog.flatMap { .bootEssentialOff(patches.bootEssentialOff(in: $0)) }
    }

    private func failure(_ error: String) -> VPhoneFormMessage {
        var message = VPhoneFormMessage(error, color: .errorText)
        // In place of a preset file that could not be read is the device's
        // preset by now, and nothing is left to try.
        if form.patchCatalog?.activePreset != form.patches.preset {
            message.action = (String(localized: "Try Again"), { [form] in
                form.patchCatalogError = nil
                Task { await form.loadPatchCatalog() }
            })
        }
        return message
    }
}

extension VPhoneFormMessage {
    /// Names the boot-essential patches that are off; nil when none is.
    static func bootEssentialOff(_ patches: [VPhoneLaunchpadPatchCatalog.Patch]) -> VPhoneFormMessage? {
        guard !patches.isEmpty else { return nil }
        let names = patches.map(\.identifier).joined(separator: ", ")
        return .warning(
            AttributedString(localized: "^[\(patches.count) boot-essential patch](inflect: true) off: \(names)").plainText,
        )
    }
}

// MARK: - Features

/// What the preset can carry besides its patches (today only `minimal` can),
/// as switches of their own rather than only in Patch Settings…. The list
/// keeps its room while a preset without any is chosen.
final class VPhoneLaunchpadPresetFeaturesSection: VPhoneFormSection {
    private typealias Feature = VPhoneLaunchpadPatchCatalog.Feature

    private let form: VPhoneLaunchpadNewMachineForm
    private let list = VPhoneFormListView(visibleRows: 2)
    private var features: [(feature: Feature, control: VPhoneSwitch)] = []

    init(_ form: VPhoneLaunchpadNewMachineForm) {
        self.form = form
        super.init(String(localized: "Preset Options"), footerLines: 1, [list])
        observe { $0.update() }
    }

    private func update() {
        let catalog = form.patchCatalog
        setFeatures(catalog?.offeredFeatures ?? [])
        list.empty = catalog == nil ? "" : String(localized: "This preset has no options")
        message = nil
        guard let catalog else { return }
        for (feature, control) in features {
            control.isOn = form.patches.isOn(feature, in: catalog)
            if control.isOn, feature.identifier == "trusted-darwinos" {
                message = .warning(
                    String(localized: "With the trusted darwinOS environment, apps built with Xcode do not launch."),
                )
            }
        }
    }

    private func setFeatures(_ offered: [Feature]) {
        guard offered != features.map(\.feature) else { return }
        features = offered.map { feature in
            (feature, VPhoneSwitch { [form] isOn in
                if let catalog = form.patchCatalog {
                    form.patches.set(feature, on: isOn, in: catalog)
                }
            })
        }
        list.rows = features.map { VPhoneFormRow.toggle($0.title, $1, about: $0.summary) }
    }
}

// MARK: - Bootstrap

/// The package environment, installed through vphoned once the machine has
/// booted. The same two steps as `vphone-cli vm create --bootstrap
/// roothide`; doing it later is the VM window's Apps > Install Bootstrap.
final class VPhoneLaunchpadBootstrapSection: VPhoneFormSection {
    init(_ form: VPhoneLaunchpadNewMachineForm) {
        let bootstrap = VPhoneSwitch { form.bootstrap.wantsBootstrap = $0 }
        let packages = VPhoneSwitch { form.bootstrap.wantsPackages = $0 }
        let bootstrapRow = VPhoneFormRow.toggle(
            String(localized: "Install the bootstrap"),
            bootstrap,
            about: String(localized: "Installs Irisin in the machine after its first boot."),
        )
        let packagesRow = VPhoneFormRow.toggle(
            String(localized: "Install the OwnGoal bootstrap package"),
            packages,
            about: String(localized: "owngoal-bootstrap-vphone: apt and dpkg, the shells, sudo, the core command-line tools, OpenSSH, curl, git and the OwnGoal apps."),
        )
        super.init(String(localized: "Package Environment"), footerLines: 1, [bootstrapRow, packagesRow])
        observe { section in
            let allowsBootstrap = !form.patches.customisesRestoredSystem
            let allowsPackages = VPhoneLaunchpadBootstrapChoice.allowsPackages(device: form.guestProductType)
            // The boxes show what the creation installs, not what was ticked
            // before a preset or a device ruled it out; the choice itself is kept,
            // so changing either back brings the tick back.
            let installs = form.installsBootstrap
            bootstrap.isOn = installs.bootstrap
            packages.isOn = installs.packages
            bootstrapRow.isEnabled = allowsBootstrap
            packagesRow.isEnabled = installs.bootstrap && allowsPackages
            section.footer = if !allowsBootstrap {
                // It patches no kernel and reseals the system.
                String(localized: "Irisin cannot be installed with the \(form.patchCatalog?.preset(form.patches.preset)?.displayTitle ?? form.patches.preset) preset.")
            } else if !allowsPackages {
                // Irisin's Apple TV package has no irisin-cli.
                String(localized: "Apple TV takes the bootstrap without its packages.")
            } else {
                nil
            }
        }
    }
}
