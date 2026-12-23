import AppKit
import VPhoneInterfaceKit

/// New Machine's Template and Slimming pages: whether the machine is cloned
/// from a template, and how that template is slimmed. The switches are part
/// of the template's key: other switches make another template, and both
/// stay.
///
/// The sections keep themselves up to date, so only they need to be kept.
final class VPhoneLaunchpadSlimmingSections {
    enum Part {
        case template, slimming
    }

    let sections: [NSView]

    init(part: Part, form: VPhoneLaunchpadNewMachineForm) {
        sections = switch part {
        case .template: [
                VPhoneLaunchpadTemplateSection(form),
            ]
        case .slimming: [
                VPhoneLaunchpadSlimSystemSection(form),
                VPhoneLaunchpadTrimmedFilesSection(form),
                VPhoneLaunchpadTrimmedServicesSection(form),
            ]
        }
    }
}

private extension VPhoneLaunchpadNewMachineForm {
    /// Apple TV and HomePod are restored on their own and not slimmed: templates and
    /// slimming drive iOS Setup Assistant and its apps. The `minimal` preset
    /// seals the system it restores, which the trim and setup boot of a
    /// template would write.
    var allowsTemplate: Bool {
        !requiresStandaloneRestore && !patches.customisesRestoredSystem
    }
}

// MARK: - Template

private final class VPhoneLaunchpadTemplateSection: VPhoneLaunchpadNotedSection {
    init(_ form: VPhoneLaunchpadNewMachineForm) {
        let uses = VPhoneSwitch { form.usesTemplate = $0 }
        let row = VPhoneFormRow.toggle(String(localized: "Use Template"), uses)
        super.init(String(localized: "Template"), [row])
        observe { section in
            uses.isOn = form.usesTemplate
            row.setEnabled(form.allowsTemplate)
            section.notes = Self.notes(form).map { VPhoneLaunchpadNote(text: $0) }
        }
    }

    private static func notes(_ form: VPhoneLaunchpadNewMachineForm) -> [String] {
        if form.requiresStandaloneRestore {
            return [String(localized: "Apple TV and HomePod are restored on their own, with keys of their own. Templates are made for iPhone and iPad.")]
        }
        if form.patches.customisesRestoredSystem {
            return [String(localized: "The Minimal preset restores the machine on its own, with keys of its own: building a template writes the system it seals.")]
        }
        var notes: [String] = []
        if form.templateAvailable == false {
            notes.append(String(localized: "No template is available for this firmware. Turning this on saves a sample of the machine in the template library."))
        }
        if form.usesTemplate {
            notes.append(String(localized: "Machines from one template share its SEP root secret and Data volume keys. Turn this off for a machine that needs keys of its own."))
            if !form.slimming.slim {
                notes.append(String(localized: "Slim System is off, so the template keeps every file, service and app."))
            }
        } else if form.slimming.slim {
            notes.append(String(localized: "The machine is restored on its own, with keys of its own."))
        } else {
            notes.append(String(localized: "The machine is restored on its own, with keys of its own. It starts at Setup Assistant."))
        }
        return notes
    }
}

// MARK: - Slim System

private final class VPhoneLaunchpadSlimSystemSection: VPhoneLaunchpadNotedSection {
    init(_ form: VPhoneLaunchpadNewMachineForm) {
        let slim = VPhoneSwitch { form.slimming.slim = $0 }
        let row = VPhoneFormRow.toggle(String(localized: "Slim System"), slim)
        super.init(nil, [row])
        observe { section in
            slim.isOn = form.slimming.slim
            row.setEnabled(form.allowsTemplate)
            let note: String? = if form.requiresStandaloneRestore {
                String(localized: "Apple TV and HomePod keep every file, service and app.")
            } else if form.patches.customisesRestoredSystem {
                String(localized: "The Minimal preset keeps the restored system exactly as sealed.")
            } else if !form.usesTemplate, form.slimming.slim {
                String(localized: "Without a template the machine is slimmed on its own, with a setup boot of its own. Setup Assistant is skipped.")
            } else {
                nil
            }
            section.notes = note.map { [VPhoneLaunchpadNote(text: $0)] } ?? []
        }
    }
}

// MARK: - Files

private final class VPhoneLaunchpadTrimmedFilesSection: VPhoneLaunchpadNotedSection {
    init(_ form: VPhoneLaunchpadNewMachineForm) {
        let trim = VPhonePopUp(VPhoneLaunchpadSlimming.TrimTier.allCases.map { ($0, $0.title) }) {
            form.slimming.trim = $0
        }
        trim.setAccessibilityLabel(String(localized: "Trim"))
        let languages = VPhoneTextField(placeholder: VPhoneLaunchpadSlimming.defaultLanguages, look: .formRow) {
            form.slimming.keptLanguages = $0
        }.fillingRow()
        languages.setAccessibilityLabel(String(localized: "Kept Languages"))
        let trimRow = VPhoneFormRow(String(localized: "Trim"), trim)
        let languagesRow = VPhoneFormRow(String(localized: "Kept Languages"), languages)
        super.init(String(localized: "System Files"), [trimRow, languagesRow])
        observe { section in
            let slimming = form.slimming
            trim.selected = slimming.trim
            languages.text = slimming.keptLanguages
            languagesRow.isHidden = slimming.trim != .standard
            for row in [trimRow, languagesRow] {
                row.setEnabled(form.allowsTemplate && slimming.slim)
            }
            var notes = [VPhoneLaunchpadNote(text: Self.note(slimming.trim))]
            if let problem = slimming.problem {
                notes.append(VPhoneLaunchpadNote(text: problem, color: .errorText))
            }
            section.notes = notes
        }
    }

    private static func note(_ tier: VPhoneLaunchpadSlimming.TrimTier) -> String {
        switch tier {
        case .none:
            String(localized: "Nothing is deleted from the System volume.")
        case .conservative:
            String(localized: "Deletes the software update ramdisk and baseband firmware, about 0.4 GB. It cannot be undone: the trim is part of the template.")
        case .standard:
            String(localized: "Also deletes the AirPods pairing assets, watch faces and the language data of languages not kept, about 1.2 GB. It cannot be undone: the trim is part of the template.")
        }
    }
}

// MARK: - Services and apps

/// Apple Account is not offered: the guest refuses its sign-in either
/// way, so the trimmed profile always turns its daemons off.
private final class VPhoneLaunchpadTrimmedServicesSection: VPhoneLaunchpadNotedSection {
    private let form: VPhoneLaunchpadNewMachineForm
    private let chooseButton = VPhoneButton(String(localized: "Choose…"))
    private var popover: NSPopover?

    init(_ form: VPhoneLaunchpadNewMachineForm) {
        self.form = form
        let services = VPhoneSwitch { form.slimming.trimsServices = $0 }
        let removes = VPhoneSwitch { form.slimming.removesApps = $0 }
        let removesTitle = String(localized: "Remove system apps")
        removes.setAccessibilityLabel(removesTitle)
        let servicesRow = VPhoneFormRow.toggle(String(localized: "Turn off unneeded services"), services)
        let appsRow = VPhoneFormRow(removesTitle, VPhoneStackView.horizontal([chooseButton, removes]))
        super.init(String(localized: "Services and Apps"), [servicesRow, appsRow])
        chooseButton.onPress = { [weak self] in self?.toggleApps() }
        observe { section in
            let slimming = form.slimming
            let isEnabled = form.allowsTemplate && slimming.slim
            services.isOn = slimming.trimsServices
            removes.isOn = slimming.removesApps
            servicesRow.setEnabled(isEnabled)
            appsRow.setEnabled(isEnabled)
            section.chooseButton.isEnabled = isEnabled && slimming.removesApps
            section.notes = Self.notes(form).map { VPhoneLaunchpadNote(text: $0) }
        }
    }

    private static func notes(_ form: VPhoneLaunchpadNewMachineForm) -> [String] {
        let slimming = form.slimming
        var notes = [String(localized: "About 140 launch daemons a research machine rarely needs, Apple Account's among them.")]
        if form.warnsAboutServiceTrimming {
            notes.append(String(localized: "Service trimming is available only for iOS 26 and iOS 27. This step will be skipped on unsupported versions."))
        } else if slimming.trimsServices {
            // terminusd and the nano daemons are among them.
            notes.append(String(localized: "A phone with these services off cannot pair an Apple Watch."))
        }
        if slimming.removesApps {
            notes.append(String(AttributedString(
                localized: "^[\(slimming.removedApps.count) system app](inflect: true) removed; Camera and Phone are never removed.",
            ).characters))
        } else {
            notes.append(String(localized: "No system app is removed."))
        }
        notes.append(String(localized: "Each machine can turn services back on and restore apps in Guest System."))
        return notes
    }

    private func toggleApps() {
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        let controller = NSViewController()
        controller.view = VPhoneLaunchpadRemovedAppsView(form)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        popover.show(relativeTo: chooseButton.bounds, of: chooseButton, preferredEdge: .maxX)
        self.popover = popover
    }
}

/// The removable system apps, two to a line, each checked while it is to be
/// removed.
private final class VPhoneLaunchpadRemovedAppsView: NSView {
    init(_ form: VPhoneLaunchpadNewMachineForm) {
        super.init(frame: .zero)
        let boxes = VPhoneLaunchpadSlimming.removableApps.map { app in
            (id: app.id, box: VPhoneCheckbox(app.name) { isRemoved in
                if isRemoved {
                    form.slimming.keptApps.remove(app.id)
                } else {
                    form.slimming.keptApps.insert(app.id)
                }
            })
        }
        let grid = NSGridView()
        grid.rowSpacing = 6
        grid.columnSpacing = 16
        for index in stride(from: 0, to: boxes.count, by: 2) {
            grid.addRow(with: boxes[index ..< min(index + 2, boxes.count)].map(\.box))
        }
        embed(
            VPhoneStackView.vertical([VPhoneLabel(String(localized: "Checked apps are removed."), .secondary), grid]),
            insets: NSEdgeInsets(all: 14),
        )
        observe { _ in
            for (id, box) in boxes {
                box.isOn = !form.slimming.keptApps.contains(id)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }
}
