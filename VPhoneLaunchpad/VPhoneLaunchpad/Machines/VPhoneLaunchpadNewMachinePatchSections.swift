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

final class VPhoneLaunchpadPatchPresetSection: VPhoneLaunchpadNotedSection {
    private let form: VPhoneLaunchpadNewMachineForm
    private let preset = VPhonePopUp<String>()
    private let presetFile = VPhoneLabel("", .secondary, truncation: .byTruncatingMiddle)
    private let errorLabel = VPhoneLabel.wrapping("", .secondary, selectable: true)
    private let loadingRow = VPhoneFormRow(content: VPhoneStackView.horizontal([
        VPhoneSpinnerView(),
        VPhoneLabel(String(localized: "Reading the bundle's patches…"), .secondary),
        VPhoneSpacer(),
    ]))
    private let presetRow: VPhoneFormRow
    private let presetFileRow: VPhoneFormRow
    private let errorRow: VPhoneFormRow
    private let settings = VPhoneButton(String(localized: "Patch Settings…"))
    private let settingsRow: VPhoneFormRow
    /// The features the preset can carry (today only `minimal`'s), as boxes
    /// of their own rather than only in Patch Settings…, each with the
    /// sentence that says what it does.
    private var features: [(feature: VPhoneLaunchpadPatchCatalog.Feature, control: VPhoneSwitch)] = []

    init(_ form: VPhoneLaunchpadNewMachineForm) {
        self.form = form
        presetRow = VPhoneFormRow(String(localized: "Preset"), preset)
        presetFileRow = VPhoneFormRow(String(localized: "Preset File"), presetFile)
        errorRow = .notice("exclamationmark.triangle", errorLabel)
        settingsRow = VPhoneFormRow(String(localized: "Patches"), settings)
        super.init(String(localized: "Patches"), [])
        section.rows = fixedRows
        preset.setAccessibilityLabel(String(localized: "Preset"))
        preset.onChange = { [weak self] in self?.choosePreset($0) }
        settings.onPress = { [weak self] in self?.showSettings() }
        observe { $0.updateRows() }
        observe { $0.updateNotes() }
    }

    private var fixedRows: [NSView] {
        [loadingRow, presetRow, presetFileRow, errorRow, settingsRow]
    }

    private func updateRows() {
        let catalog = form.patchCatalog
        let error = form.patchCatalogError
        let file = form.patches.presetFile
        loadingRow.isHidden = catalog != nil || error != nil
        presetRow.isHidden = catalog == nil
        presetFileRow.isHidden = catalog == nil || file == nil
        errorRow.isHidden = error == nil
        settingsRow.isHidden = catalog == nil
        errorLabel.text = error ?? ""
        presetFile.text = file ?? ""
        presetFile.toolTip = file
        setFeatures(catalog?.offeredFeatures ?? [])
        guard let catalog else { return }
        preset.setPresets(catalog.presets)
        preset.selected = form.patches.preset
        for (feature, control) in features {
            control.isOn = form.patches.isOn(feature, in: catalog)
        }
    }

    private func setFeatures(_ offered: [VPhoneLaunchpadPatchCatalog.Feature]) {
        guard offered != features.map(\.feature) else { return }
        features = offered.map { feature in
            (feature, VPhoneSwitch { [form] isOn in
                if let catalog = form.patchCatalog {
                    form.patches.set(feature, on: isOn, in: catalog)
                }
            })
        }
        section.rows = fixedRows + features.map { VPhoneFormRow.described($0.title, $0.summary, $1) }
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

    private func updateNotes() {
        let patches = form.patches
        let catalog = form.patchCatalog
        var notes: [VPhoneLaunchpadNote] = []
        if let summary = catalog?.preset(patches.preset)?.displaySummary, !summary.isEmpty {
            notes.append(VPhoneLaunchpadNote(text: summary))
        }
        if patches.hasOverrides {
            notes.append(VPhoneLaunchpadNote(
                text: String(localized: "Differs from the preset: \(patches.blocked.count) off, \(patches.allowed.count) on."),
            ))
        }
        if form.usesTemplate, let catalog, !catalog.guestOverrides(patches).isEmpty {
            notes.append(VPhoneLaunchpadNote(
                text: String(localized: "Guest patch changes are applied to this machine after it is cloned. The template keeps the preset’s, so machines that do not change them share it."),
            ))
        }
        if let warning = catalog.flatMap({ VPhoneLaunchpadNote.bootEssentialOff(patches.bootEssentialOff(in: $0)) }) {
            notes.append(warning)
        }
        self.notes = notes
    }
}

extension VPhoneLaunchpadNote {
    /// Names the boot-essential patches that are off; nil when none is.
    static func bootEssentialOff(_ patches: [VPhoneLaunchpadPatchCatalog.Patch], maxLines: Int = 0) -> VPhoneLaunchpadNote? {
        guard !patches.isEmpty else { return nil }
        let names = patches.map(\.identifier).joined(separator: ", ")
        return VPhoneLaunchpadNote(
            text: String(AttributedString(localized: "^[\(patches.count) boot-essential patch](inflect: true) off: \(names)").characters),
            color: .systemOrange,
            symbol: "exclamationmark.triangle.fill",
            maxLines: maxLines,
        )
    }
}

// MARK: - Bootstrap

/// The package environment, installed through vphoned once the machine has
/// booted. The same two steps as `vphone-cli vm create --bootstrap
/// roothide`; doing it later is the VM window's Apps > Install Bootstrap.
final class VPhoneLaunchpadBootstrapSection: VPhoneLaunchpadNotedSection {
    init(_ form: VPhoneLaunchpadNewMachineForm) {
        let bootstrap = VPhoneSwitch { form.bootstrap.wantsBootstrap = $0 }
        let packages = VPhoneSwitch { form.bootstrap.wantsPackages = $0 }
        let bootstrapRow = VPhoneFormRow.described(
            String(localized: "Install the bootstrap"),
            String(localized: "Installs Irisin in the machine after its first boot."),
            bootstrap,
        )
        let packagesRow = VPhoneFormRow.described(
            String(localized: "Install the OwnGoal bootstrap package"),
            String(localized: "owngoal-bootstrap-vphone: apt and dpkg, the shells, sudo, the core command-line tools, OpenSSH, curl, git and the OwnGoal apps."),
            packages,
        )
        super.init(String(localized: "Package Environment"), [bootstrapRow, packagesRow])
        observe { section in
            let allowsBootstrap = !form.patches.customisesRestoredSystem
            let allowsPackages = VPhoneLaunchpadBootstrapChoice.allowsPackages(device: form.guestProductType)
            // The boxes show what the creation installs, not what was ticked
            // before a preset or a device ruled it out; the choice itself is kept,
            // so changing either back brings the tick back.
            let installs = form.installsBootstrap
            bootstrap.isOn = installs.bootstrap
            packages.isOn = installs.packages
            bootstrapRow.setEnabled(allowsBootstrap)
            packagesRow.setEnabled(installs.bootstrap && allowsPackages)
            if !allowsBootstrap {
                let preset = form.patchCatalog?.preset(form.patches.preset)?.displayTitle ?? form.patches.preset
                section.notes = [VPhoneLaunchpadNote(
                    text: String(localized: "The \(preset) preset patches no kernel and reseals the system, which Irisin cannot install into."),
                )]
            } else if !allowsPackages {
                section.notes = [VPhoneLaunchpadNote(
                    text: String(localized: "Irisin's Apple TV package has no irisin-cli, so this guest takes the bootstrap without its packages."),
                )]
            } else {
                section.notes = []
            }
        }
    }
}
