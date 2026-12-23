import AppKit
import VPhoneInterfaceKit

// The sections of New Machine's Firmware page.

// MARK: - Core Bundle

final class VPhoneLaunchpadBundleVersionSection: VPhoneFormSection {
    init(_ form: VPhoneLaunchpadNewMachineForm) {
        let title = String(localized: "Core Bundle")
        let picker = VPhonePopUp<String> { form.chooseVersion($0) }
        picker.setAccessibilityLabel(title)
        let row = VPhoneFormRow(title, picker)
        super.init(
            footer: String(localized: "The boot chain stays at this version; the rest can be changed later."),
            footerLines: 2,
            [row],
        )
        observe { section in
            let bundles = form.model.bundles
            let versions = bundles.selectableVersions
            row.isEnabled = !versions.isEmpty
            section.message = versions.isEmpty ? .missingBundle : nil
            guard !versions.isEmpty else {
                picker.showOnly(String(localized: "None"))
                return
            }
            // Store names keep their `-local.` and `-ci.` suffixes,
            // so a build that is not a release reads as one.
            picker.setOptions(versions.map { version in
                (version, version == bundles.defaultVersion ? String(localized: "\(version) (Default)") : version)
            })
            picker.selected = form.bundleVersion
        }
    }
}

extension VPhoneFormMessage {
    /// Said where a Core Bundle would be chosen or used.
    static var missingBundle: Self {
        VPhoneFormMessage(String(localized: "No Core Bundle is installed. Install one in Core Bundle."), color: .errorText)
    }
}

extension VPhonePopUp<String> {
    /// One title in place of a choice.
    func showOnly(_ title: String) {
        setOptions([("", title)])
        selected = ""
    }
}

// MARK: - Firmware

final class VPhoneLaunchpadFirmwareSourceSection: VPhoneFormSection {
    private let form: VPhoneLaunchpadNewMachineForm
    private let custom: VPhoneSwitch
    private let guestSource: VPhoneLaunchpadFirmwareSourceField
    private let cloudOSSource: VPhoneLaunchpadFirmwareSourceField
    private let cloudOS: VPhonePopUp<Bool>
    private let guestRow: VPhoneFormRow
    private let cloudOSSourceRow: VPhoneFormRow
    private let cloudOSRow: VPhoneFormRow

    init(_ form: VPhoneLaunchpadNewMachineForm) {
        self.form = form
        cloudOS = VPhonePopUp<Bool> { form.ownCloudOSChoice = $0 }
        cloudOS.setAccessibilityLabel(String(localized: "cloudOS"))
        cloudOSRow = VPhoneFormRow(String(localized: "cloudOS"), cloudOS)
        custom = VPhoneSwitch { form.usesCustomSources = $0 }
        let guestTitle = String(localized: "Guest IPSW")
        guestSource = VPhoneLaunchpadFirmwareSourceField(guestTitle) { form.iphoneSource = $0 }
        guestRow = VPhoneFormRow(guestTitle, guestSource)
        let cloudOSTitle = String(localized: "cloudOS IPSW")
        cloudOSSource = VPhoneLaunchpadFirmwareSourceField(cloudOSTitle) { form.cloudOSSource = $0 }
        cloudOSSourceRow = VPhoneFormRow(cloudOSTitle, cloudOSSource)
        super.init(String(localized: "Firmware"), footerLines: 1, [
            cloudOSRow,
            VPhoneFormRow.toggle(String(localized: "Use Specified Firmware"), custom),
            guestRow, cloudOSSourceRow,
        ])
        observe { $0.update() }
        observe { $0.footer = $0.form.kernelcacheNote }
    }

    private func update() {
        let isCustom = form.usesCustomSources
        let pairing = isCustom ? nil : form.selectedPairing
        custom.isOn = isCustom
        guestRow.isEnabled = isCustom
        cloudOSSourceRow.isEnabled = isCustom
        guestSource.show(form.iphoneSource)
        cloudOSSource.show(form.cloudOSSource)
        let own = pairing?.matchingCloudOS
        // With one cloudOS there is nothing to choose, only its name.
        cloudOSRow.isEnabled = own != nil
        cloudOS.setOptions([(false, pairing?.recommendedCloudOS.name ?? "—")] + (own.map { own in
            [(true, String(localized: "\(own.name), matching \(pairing?.ios.name ?? "")"))]
        } ?? []))
        cloudOS.selected = own != nil && form.usesOwnCloudOS
    }
}

/// A firmware file as a URL or a path, typed or chosen. A chosen file shows
/// only its name; a URL or a path still being typed stays editable.
private final class VPhoneLaunchpadFirmwareSourceField: NSView {
    private let field: VPhoneTextField
    private let fileLabel = VPhoneLabel("", .secondary, truncation: .byTruncatingMiddle)
    private let clearButton: VPhoneButton

    init(_ title: String, onChange: @escaping @MainActor (String) -> Void) {
        field = VPhoneTextField(placeholder: String(localized: "URL or path"), look: .formRow, onChange: onChange)
        field.setAccessibilityLabel(title)
        clearButton = VPhoneButton(
            symbol: "xmark.circle.fill",
            look: .borderless,
            help: String(localized: "Clear"),
        ) { onChange("") }
        clearButton.contentTintColor = .secondaryLabelColor
        let chooseButton = VPhoneButton(String(localized: "Choose…")) {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = false
            panel.present { url in
                onChange(url.path)
            }
        }
        super.init(frame: .zero)
        embed(VPhoneStackView.horizontal([field.fillingRow(), fileLabel, clearButton, chooseButton]))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func show(_ source: String) {
        let isFile = Self.isIPSWFile(source)
        field.isHidden = isFile
        fileLabel.isHidden = !isFile
        clearButton.isHidden = !isFile
        if isFile {
            fileLabel.text = URL(fileURLWithPath: source).lastPathComponent
            fileLabel.toolTip = source
        }
        field.text = source
    }

    private static func isIPSWFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return path.hasPrefix("/") && path.lowercased().hasSuffix(".ipsw")
            && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }
}
