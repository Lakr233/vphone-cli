import AppKit
import VPhoneInterfaceKit

// The sections of New Machine's Firmware page.

// MARK: - Core Bundle

final class VPhoneLaunchpadBundleVersionSection: VPhoneLaunchpadNotedSection {
    init(_ form: VPhoneLaunchpadNewMachineForm) {
        let title = String(localized: "Core Bundle")
        let picker = VPhonePopUp<String> { form.chooseVersion($0) }
        picker.setAccessibilityLabel(title)
        let missingRow = VPhoneFormRow.missingBundle()
        let pickerRow = VPhoneFormRow(title, picker)
        super.init(nil, [missingRow, pickerRow])
        notes = [VPhoneLaunchpadNote(text: String(localized: "The boot chain is built when the machine is created. Host programs, the guest environment and guest patches can be changed later."))]
        observe { _ in
            let bundles = form.model.bundles
            let versions = bundles.selectableVersions
            missingRow.isHidden = !versions.isEmpty
            pickerRow.isHidden = versions.isEmpty
            // Store names keep their `-local.` and `-ci.` suffixes,
            // so a build that is not a release reads as one.
            picker.setOptions(versions.map { version in
                (version, version == bundles.defaultVersion ? String(localized: "\(version) (Default)") : version)
            })
            picker.selected = form.bundleVersion
        }
    }
}

// MARK: - Firmware

final class VPhoneLaunchpadFirmwareSourceSection: VPhoneLaunchpadNotedSection {
    private let form: VPhoneLaunchpadNewMachineForm
    private let custom: VPhoneSwitch
    private let guestSource: VPhoneLaunchpadFirmwareSourceField
    private let cloudOSSource: VPhoneLaunchpadFirmwareSourceField
    private let cloudOS: VPhonePopUp<Bool>
    private let guestRow: VPhoneFormRow
    private let cloudOSSourceRow: VPhoneFormRow
    private let cloudOSPickerRow: VPhoneFormRow
    private let cloudOSValueRow = VPhoneFormRow.value(String(localized: "cloudOS"))

    init(_ form: VPhoneLaunchpadNewMachineForm) {
        self.form = form
        custom = VPhoneSwitch { form.usesCustomSources = $0 }
        let guestTitle = String(localized: "Guest IPSW")
        guestSource = VPhoneLaunchpadFirmwareSourceField(guestTitle) { form.iphoneSource = $0 }
        guestRow = VPhoneFormRow(guestTitle, guestSource)
        let cloudOSTitle = String(localized: "cloudOS IPSW")
        cloudOSSource = VPhoneLaunchpadFirmwareSourceField(cloudOSTitle) { form.cloudOSSource = $0 }
        cloudOSSourceRow = VPhoneFormRow(cloudOSTitle, cloudOSSource)
        cloudOS = VPhonePopUp<Bool> { form.ownCloudOSChoice = $0 }
        cloudOS.setAccessibilityLabel(String(localized: "cloudOS"))
        cloudOSPickerRow = VPhoneFormRow(String(localized: "cloudOS"), cloudOS)
        super.init(String(localized: "Firmware"), [
            VPhoneFormRow.toggle(String(localized: "Use Specified Firmware"), custom),
            guestRow, cloudOSSourceRow, cloudOSPickerRow, cloudOSValueRow,
        ])
        observe { $0.update() }
        observe { $0.notes = [VPhoneLaunchpadNote(text: $0.note)] }
    }

    private func update() {
        let isCustom = form.usesCustomSources
        let pairing = isCustom ? nil : form.selectedPairing
        custom.isOn = isCustom
        guestRow.isHidden = !isCustom
        cloudOSSourceRow.isHidden = !isCustom
        if isCustom {
            guestSource.show(form.iphoneSource)
            cloudOSSource.show(form.cloudOSSource)
        }
        if let pairing, let own = pairing.matchingCloudOS {
            cloudOS.setOptions([
                (false, pairing.recommendedCloudOS.name),
                (true, String(localized: "\(own.name), matching \(pairing.ios.name)")),
            ])
            cloudOS.selected = form.usesOwnCloudOS
            cloudOSPickerRow.isHidden = false
            cloudOSValueRow.isHidden = true
        } else {
            cloudOSValueRow.value = pairing?.recommendedCloudOS.name ?? "—"
            cloudOSPickerRow.isHidden = true
            cloudOSValueRow.isHidden = isCustom
        }
    }

    private var note: String {
        if form.usesCustomSources {
            return String(localized: "These two files replace the device and version chosen on the basic page.")
        }
        if form.ownCloudOS != nil {
            return String(localized: "On its own cloudOS the release boots its own kernel, rebuilt with the vphone600 virtualisation kexts: it is staged as you, and the helper links it as root.")
        }
        if form.rebuildsKernelcache {
            return String(localized: "A watch boots the cloudOS kernel rebuilt with its own kexts: it is staged as you, and the helper links it as root.")
        }
        return String(localized: "The device and version are chosen on the basic page; cloudOS goes with them.")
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
