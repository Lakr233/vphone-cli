import AppKit
import VPhoneInterfaceKit

/// One page of New Machine's Advanced Options, as a form. It edits New
/// Machine's own state and keeps none, so it can stand outside the sheet.
final class VPhoneLaunchpadNewMachineAdvancedView: NSView {
    init(page: VPhoneLaunchpadNewMachineController.Page, form: VPhoneLaunchpadNewMachineForm) {
        super.init(frame: .zero)
        embed(VPhoneFormView(Self.sections(page, form)))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    private static func sections(
        _ page: VPhoneLaunchpadNewMachineController.Page,
        _ form: VPhoneLaunchpadNewMachineForm,
    ) -> [NSView] {
        switch page {
        case .basic, .hardware: [
                VPhoneLaunchpadHardwareSection(form),
                VPhoneLaunchpadNetworkSection(form),
            ]
        case .template: VPhoneLaunchpadSlimmingSections(part: .template, form: form).sections
        case .slimming: VPhoneLaunchpadSlimmingSections(part: .slimming, form: form).sections
        case .firmware: [
                VPhoneLaunchpadBundleVersionSection(form),
                VPhoneLaunchpadFirmwareSourceSection(form),
            ]
        case .patches: [
                VPhoneLaunchpadPatchPresetSection(form),
                VPhoneLaunchpadBootstrapSection(form),
            ]
        case .storage: [
                VPhoneLaunchpadStorageProblemSection(form),
                VPhoneLaunchpadRestoreFilesSection(form),
            ]
        }
    }

    /// The network modes `vm create --network` takes, with their titles.
    static var networkModes: [(tag: String, title: String)] {
        [
            ("nat", String(localized: "NAT")),
            ("tunnel", String(localized: "Tunnel")),
            ("none", String(localized: "None")),
        ]
    }

    /// What `mode` does, for the footer under its picker.
    static func networkDescription(_ mode: String) -> String {
        switch mode {
        case "nat": String(localized: "The guest shares this Mac's connection, and its traffic follows the Mac's VPN.")
        case "tunnel": String(localized: "Like NAT, and the guest's TCP can also be sent through a SOCKS5 proxy on the Mac.")
        case "none": String(localized: "The guest has no network device and stays offline.")
        default: ""
        }
    }
}

// MARK: - Hardware

private final class VPhoneLaunchpadHardwareSection: VPhoneLaunchpadNotedSection {
    init(_ form: VPhoneLaunchpadNewMachineForm) {
        let cpu = VPhoneStepper(1 ... ProcessInfo.processInfo.activeProcessorCount, value: form.cpu) { form.cpu = $0 }
        let memory = VPhoneStepper(2048 ... 65536, step: 1024, value: form.memoryMB) { form.memoryMB = $0 }
        let disk = VPhoneStepper(32 ... 512, step: 16, value: form.diskSizeGB) { form.diskSizeGB = $0 }
        let cpuRow = VPhoneFormRow.stepper("", cpu)
        let memoryRow = VPhoneFormRow.stepper("", memory)
        let diskRow = VPhoneFormRow.stepper("", disk)
        super.init(nil, [cpuRow, memoryRow, diskRow])
        observe { section in
            for (row, stepper, value, title) in [
                (cpuRow, cpu, form.cpu, String(localized: "CPU: \(form.cpu) cores")),
                (memoryRow, memory, form.memoryMB, String(localized: "Memory: \(form.memoryMB) MB")),
                (diskRow, disk, form.diskSizeGB, String(localized: "Disk: \(form.diskSizeGB) GB")),
            ] {
                row.title = title
                stepper.value = value
                stepper.setAccessibilityLabel(title)
            }
            section.notes = [VPhoneLaunchpadNote(text: form.spaceNote)]
        }
    }
}

private final class VPhoneLaunchpadNetworkSection: VPhoneLaunchpadNotedSection {
    init(_ form: VPhoneLaunchpadNewMachineForm) {
        let mode = VPhonePopUp(VPhoneLaunchpadNewMachineAdvancedView.networkModes.map { ($0.tag, $0.title) }) {
            form.network = $0
        }
        mode.setAccessibilityLabel(String(localized: "Mode"))
        super.init(String(localized: "Network"), [VPhoneFormRow(String(localized: "Mode"), mode)])
        observe { section in
            mode.selected = form.network
            section.notes = [
                VPhoneLaunchpadNote(text: VPhoneLaunchpadNewMachineAdvancedView.networkDescription(form.network)),
            ]
        }
    }
}

// MARK: - Storage

/// The machine goes in the default location; when that cannot hold it, this
/// says why.
private final class VPhoneLaunchpadStorageProblemSection: VPhoneLaunchpadNotedSection {
    init(_ form: VPhoneLaunchpadNewMachineForm) {
        let label = VPhoneLabel.wrapping("", .body.colored(.systemRed))
        super.init(nil, [VPhoneFormRow(content: label)])
        observe { section in
            let problem = form.storageProblem
            label.text = problem ?? ""
            section.isHidden = problem == nil
        }
    }
}

private final class VPhoneLaunchpadRestoreFilesSection: VPhoneLaunchpadNotedSection {
    init(_ form: VPhoneLaunchpadNewMachineForm) {
        let keeps = VPhoneSwitch { form.keepArtifacts = $0 }
        let row = VPhoneFormRow.toggle(String(localized: "Keep prepared restore files"), keeps)
        super.init(String(localized: "Options"), [row])
        observe { section in
            keeps.isOn = form.keepArtifacts
            // A template never keeps the restore files.
            row.setEnabled(!form.usesTemplate)
            section.notes = form.usesTemplate
                ? [VPhoneLaunchpadNote(text: String(localized: "A template never keeps them."))]
                : []
        }
    }
}
