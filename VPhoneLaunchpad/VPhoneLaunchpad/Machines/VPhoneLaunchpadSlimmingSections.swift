import AppKit
import VPhoneInterfaceKit

/// New Machine's Template and Slimming pages: whether the machine is cloned
/// from a template, and how that template is slimmed. The switches are part
/// of the template's key: other switches make another template, and both
/// stay.
enum VPhoneLaunchpadSlimmingSections {
    enum Part {
        case template, slimming
    }

    static func sections(of part: Part, form: VPhoneLaunchpadNewMachineForm) -> [NSView] {
        switch part {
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

private final class VPhoneLaunchpadTemplateSection: VPhoneFormSection {
    init(_ form: VPhoneLaunchpadNewMachineForm) {
        let uses = VPhoneSwitch { form.usesTemplate = $0 }
        let row = VPhoneFormRow.toggle(String(localized: "Use Template"), uses)
        super.init(footerLines: 2, [row])
        observe { section in
            uses.isOn = form.usesTemplate
            row.isEnabled = form.allowsTemplate
            section.footer = Self.note(form)
        }
    }

    private static func note(_ form: VPhoneLaunchpadNewMachineForm) -> String {
        if form.requiresStandaloneRestore {
            return String(localized: "Templates are made for iPhone and iPad.")
        }
        if form.patches.customisesRestoredSystem {
            return String(localized: "The Minimal preset does not use a template.")
        }
        if form.usesTemplate {
            let shared = String(localized: "Machines from one template share its SEP root secret and Data volume keys.")
            return form.templateAvailable == false
                ? String(localized: "There is no template for this firmware yet, so one is built first.") + "\n" + shared
                : shared
        }
        let alone = form.slimming.slim
            ? String(localized: "The machine is restored on its own, with keys of its own.")
            : String(localized: "The machine is restored on its own, with keys of its own. It starts at Setup Assistant.")
        // Off by itself then, which looks like a choice the user made.
        return form.templateAvailable == false
            ? String(sentences: [String(localized: "There is no template for this firmware yet."), alone])
            : alone
    }
}

// MARK: - Slim System

private final class VPhoneLaunchpadSlimSystemSection: VPhoneFormSection {
    init(_ form: VPhoneLaunchpadNewMachineForm) {
        let slim = VPhoneSwitch { form.slimming.slim = $0 }
        let row = VPhoneFormRow.toggle(String(localized: "Slim System"), slim)
        super.init(footerLines: 1, [row])
        observe { section in
            slim.isOn = form.slimming.slim
            row.isEnabled = form.allowsTemplate
            section.footer = if form.requiresStandaloneRestore {
                String(localized: "Apple TV and HomePod keep every file, service and app.")
            } else if form.patches.customisesRestoredSystem {
                String(localized: "The Minimal preset keeps the restored system exactly as sealed.")
            } else {
                nil
            }
        }
    }
}

// MARK: - Files

private final class VPhoneLaunchpadTrimmedFilesSection: VPhoneFormSection {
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
        super.init(String(localized: "System Files"), footerLines: 2, [trimRow, languagesRow])
        observe { section in
            let slimming = form.slimming
            let isEnabled = form.allowsTemplate && slimming.slim
            trim.selected = slimming.trim
            languages.text = slimming.keptLanguages
            trimRow.isEnabled = isEnabled
            languagesRow.isEnabled = isEnabled && slimming.trim == .standard
            section.footer = Self.note(slimming.trim)
            section.message = slimming.problem.map { VPhoneFormMessage($0, color: .errorText) }
        }
    }

    private static func note(_ tier: VPhoneLaunchpadSlimming.TrimTier) -> String {
        switch tier {
        case .none:
            String(localized: "Nothing is deleted from the System volume.")
        case .conservative:
            String(localized: "Deletes the software update ramdisk and baseband firmware, about 0.4 GB. This cannot be undone.")
        case .standard:
            String(localized: "Also deletes AirPods pairing assets, watch faces and the data of languages not kept, about 1.2 GB. This cannot be undone.")
        }
    }
}

// MARK: - Services and apps

/// Apple Account is not offered: the guest refuses its sign-in either
/// way, so the trimmed profile always turns its daemons off.
private final class VPhoneLaunchpadTrimmedServicesSection: VPhoneFormSection {
    private let form: VPhoneLaunchpadNewMachineForm
    private let chooseButton = VPhoneButton(String(localized: "Choose…"))
    private var popover: NSPopover?

    init(_ form: VPhoneLaunchpadNewMachineForm) {
        self.form = form
        let services = VPhoneSwitch { form.slimming.trimsServices = $0 }
        let removes = VPhoneSwitch { form.slimming.removesApps = $0 }
        let removesTitle = String(localized: "Remove system apps")
        removes.setAccessibilityLabel(removesTitle)
        let count = VPhoneLabel("", .secondary)
        let servicesRow = VPhoneFormRow.toggle(String(localized: "Turn off unneeded services"), services)
        let appsRow = VPhoneFormRow(
            removesTitle,
            VPhoneStackView.horizontal([count, chooseButton, removes]),
            help: String(localized: "Camera and Phone are never removed."),
        )
        super.init(String(localized: "Services and Apps"), footerLines: 2, [servicesRow, appsRow])
        chooseButton.onPress = { [weak self] in self?.toggleApps() }
        observe { section in
            let slimming = form.slimming
            let isEnabled = form.allowsTemplate && slimming.slim
            services.isOn = slimming.trimsServices
            removes.isOn = slimming.removesApps
            count.text = slimming.removesApps ? slimming.removedApps.count.formatted() : ""
            servicesRow.isEnabled = isEnabled
            appsRow.isEnabled = isEnabled
            section.chooseButton.isEnabled = isEnabled && slimming.removesApps
            section.footer = Self.note(form)
        }
    }

    private static func note(_ form: VPhoneLaunchpadNewMachineForm) -> String {
        var notes: [String] = []
        if form.warnsAboutServiceTrimming {
            notes.append(String(localized: "Service trimming needs iOS 26 or iOS 27 and is skipped on other versions."))
        } else if form.slimming.trimsServices {
            // terminusd and the nano daemons are among them.
            notes.append(String(localized: "Turns off about 140 services, Apple Account and Apple Watch pairing among them."))
        }
        notes.append(String(localized: "Guest System turns services back on and restores apps."))
        return notes.joined(separator: "\n")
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
