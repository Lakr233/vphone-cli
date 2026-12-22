import AppKit
import VPhoneInterfaceKit

/// The name, guest device and firmware pairing from `fw catalog` on the
/// basic page; hardware and network, the template, its slimming, the Core
/// Bundle and custom IPSWs, patches, and restore files on six tabs of an Advanced
/// Options sheet over it, behind one row that sums them up.
/// Every setting has a default, so Create works without opening it. Create
/// hands off to the pipeline sheet.
final class VPhoneLaunchpadNewMachineController: VPhoneSheetController {
    /// The basic page, then the advanced ones.
    enum Page: Hashable {
        case basic, hardware, template, slimming, firmware, patches, storage
    }

    private let form: VPhoneLaunchpadNewMachineForm
    private let onCreate: (VPhoneLaunchpadMachinePath) -> Void

    /// - Parameter onCreate: called with the new machine once its pipeline
    ///   runs. The sheet closes itself right after.
    init(model: VPhoneLaunchpadModel, onCreate: @escaping (VPhoneLaunchpadMachinePath) -> Void) {
        form = VPhoneLaunchpadNewMachineForm(model: model)
        self.onCreate = onCreate
        super.init(title: String(localized: "New Machine"), width: VPhoneLaunchpadSheetSize.width)
    }

    /// The default version's catalog, read once per session.
    static func catalog(_ model: VPhoneLaunchpadModel) async -> VPhoneLaunchpadFirmwareCatalog? {
        await VPhoneLaunchpadNewMachineForm.catalog(model)
    }

    /// Reads the default version's catalog ahead of the sheet.
    static func prefetchCatalog(_ model: VPhoneLaunchpadModel) async {
        await VPhoneLaunchpadNewMachineForm.prefetchCatalog(model)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // Before the form is filled, so that what follows from its first
        // values is worked out too.
        followChoices()
        form.start()
        observeChange(of: { $0.form.templateAvailable }, initial: true) { controller, _ in
            controller.form.followTemplateAvailability()
        }
        install(
            content: VPhoneFormView([firmwareSection, missingBundleSection, advancedSection])
                .fittingContent(limit: VPhoneLaunchpadSheetSize.maximum - VPhoneLaunchpadSheetSize.chrome),
            actions: [
                VPhoneButton(String(localized: "Cancel")) { [weak self] in self?.dismissSheet() }.asCancel(),
                createButton,
            ],
        )
        observe { controller in
            controller.nameField.text = controller.form.name
            controller.firmwareSection.notes = controller.firmwareNote.map { [$0] } ?? []
        }
        observe { $0.updateFirmware() }
        observe { $0.missingBundleSection.isHidden = !$0.form.model.bundles.selectableVersions.isEmpty }
        observe { $0.advancedRow.update($0.form) }
        observe { $0.updateAdvancedNote() }
        observe { $0.createButton.isEnabled = $0.form.canCreate }
        startTasks()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(nameField)
    }

    // MARK: - Following the form

    private func followChoices() {
        observeChange(of: { $0.form.showsAdvanced }) { controller, shows in
            if shows {
                controller.showAdvanced()
            }
        }
        // Over the Advanced Options sheet when that is open.
        observeChange(of: { $0.form.warnsAboutServiceTrimming }) { controller, warns in
            if warns {
                controller.view.window?.inform(
                    String(localized: "Service trimming is available only for iOS 26 and iOS 27. This step will be skipped on unsupported versions."),
                    ok: String(localized: "OK"),
                )
            }
        }
        observeChange(of: { $0.form.pairing }) { controller, _ in controller.form.forgetCloudOSChoice() }
        observeChange(of: { $0.form.guest }) { controller, _ in controller.form.forgetCloudOSChoice() }
        observeChange(of: { $0.form.bundleVersion }) { controller, _ in controller.form.forgetCloudOSChoice() }
        observeChange(of: { $0.form.patches.customisesRestoredSystem }) { controller, _ in
            controller.form.forgetCloudOSChoice()
            controller.form.followRestoredSystem()
        }
        observeChange(of: { $0.form.usesCustomSources }) { controller, _ in controller.form.followSourceKind() }
    }

    private func startTasks() {
        // Each bundle version has its own firmware pairings and patch sets.
        task(id: { [form] in form.bundleVersion }) { [form] in await form.loadCatalog() }
        task(id: { [form] in form.bundleVersion }) { [form] in await form.loadPatchCatalog() }
        task { [form] in await form.loadDownloaded() }
        task(id: { [form] in form.usesCustomSources ? form.iphoneSource : "" }) { [form] in await form.inspectCustomSource() }
        task { [form] in await form.model.machines.refreshTemplates() }
    }

    /// A second sheet over this one, so the basic settings stay put behind it.
    private func showAdvanced() {
        view.window?.present(VPhoneLaunchpadNewMachineAdvancedController(form: form)) { [form] in
            form.showsAdvanced = false
        }
    }

    private func create() {
        guard let machine = form.create() else { return }
        onCreate(machine)
        dismissSheet()
    }

    // MARK: - Basic

    private lazy var createButton = VPhoneButton(String(localized: "Create")) { [weak self] in self?.create() }.asDefault()

    private lazy var nameField = VPhoneTextField(look: .formRow) { [form] in form.name = $0 }.fillingRow()

    private lazy var devicePicker = VPhonePopUp<String> { [form] in form.choose($0) }
    private lazy var releasePicker = VPhonePopUp<String> { [form] in form.pairing = $0 }

    private lazy var customFirmwareRow = VPhoneFormRow(String(localized: "Firmware"), VPhoneStackView.horizontal([
        VPhoneLabel(String(localized: "Custom IPSWs"), .secondary),
        VPhoneButton(String(localized: "Change…")) { [form] in form.open(.firmware) },
    ]))
    private lazy var deviceRow = VPhoneFormRow(String(localized: "Device"), devicePicker)
    private lazy var releaseRow = VPhoneFormRow("iOS", releasePicker)

    private lazy var firmwareSection: VPhoneLaunchpadNotedSection = {
        nameField.setAccessibilityLabel(String(localized: "Name"))
        devicePicker.setAccessibilityLabel(String(localized: "Device"))
        return VPhoneLaunchpadNotedSection(nil, [
            VPhoneFormRow(String(localized: "Name"), nameField), customFirmwareRow, deviceRow, releaseRow,
        ])
    }()

    private lazy var missingBundleSection = VPhoneFormSection([VPhoneFormRow.missingBundle()])

    private func updateFirmware() {
        customFirmwareRow.isHidden = !form.usesCustomSources
        deviceRow.isHidden = form.usesCustomSources
        releaseRow.isHidden = form.usesCustomSources
        guard !form.usesCustomSources else { return }
        // The system's own name, which the string catalog may translate.
        releaseRow.title = String(localized: String.LocalizationValue(form.selectedGuest?.osName ?? "iOS"))
        releasePicker.setAccessibilityLabel(releaseRow.title)
        devicePicker.isEnabled = form.catalog != nil
        releasePicker.isEnabled = form.catalog != nil
        guard let catalog = form.catalog else {
            // The same rows as a loaded catalog, so the sheet keeps its
            // size when it arrives; the note says what is happening.
            let title = form.catalogError == nil ? String(localized: "Loading…") : String(localized: "Unavailable")
            for picker in [devicePicker, releasePicker] {
                picker.setOptions([("", title)])
                picker.selected = ""
            }
            devicePicker.showClosed(title)
            return
        }
        devicePicker.setOptions(catalog.guests.map { guest in
            let count = guest.pairings.count(where: form.isDownloaded)
            return (guest.id, count > 0 ? "\(guest.name) (\(count))" : guest.name)
        })
        devicePicker.selected = form.guest
        // The count is for choosing; the closed menu names the device.
        devicePicker.showClosed(form.selectedGuest?.name ?? "")
        releasePicker.setOptions((form.selectedGuest?.pairings ?? []).reversed().map { pairing in
            let title = "\(pairing.ios.name) (\(pairing.build))"
            return (pairing.id, form.isDownloaded(pairing) ? "\(title) ✓" : title)
        })
        releasePicker.selected = form.pairing
    }

    /// What is wrong with the name, else what the firmware choice means.
    private var firmwareNote: VPhoneLaunchpadNote? {
        if let problem = form.nameProblem {
            return VPhoneLaunchpadNote(text: problem, color: .systemRed)
        }
        if form.usesCustomSources {
            guard let sources = form.sources else {
                return VPhoneLaunchpadNote(
                    text: String(localized: "Choose a guest IPSW and a cloudOS IPSW in Advanced Options."),
                    color: .systemRed,
                )
            }
            return VPhoneLaunchpadNote(text: "\(Self.fileName(sources.iphone)) · \(Self.fileName(sources.cloudOS))", maxLines: 1)
        }
        if let own = form.ownCloudOS {
            return VPhoneLaunchpadNote(text: String(localized: "On its own cloudOS, \(own.name): the kernelcache is rebuilt, which asks for administrator access once."))
        }
        if let pairing = form.selectedPairing, pairing.needsCloudOS27(restoredSystem: form.patches.customisesRestoredSystem),
           (pairing.recommendedCloudOS.majorVersion ?? 0) < 27
        {
            let text = if let own = pairing.matchingCloudOS {
                String(localized: "\(pairing.ios.name) does not start on \(pairing.recommendedCloudOS.name) with this preset. Choose \(own.name) in Advanced Options, or the Standard preset.")
            } else {
                String(localized: "\(pairing.ios.name) does not start on \(pairing.recommendedCloudOS.name) with this preset. Choose the Standard preset.")
            }
            return VPhoneLaunchpadNote(text: text, color: .systemOrange)
        }
        if form.rebuildsKernelcache, let cloudOS = form.selectedPairing?.recommendedCloudOS.name {
            return VPhoneLaunchpadNote(text: String(localized: "With \(cloudOS): the kernelcache is rebuilt with the watch's kexts, which asks for administrator access once."))
        }
        if let guest = form.selectedGuest, let cloudOS = form.selectedPairing?.recommendedCloudOS.name {
            return VPhoneLaunchpadNote(text: String(localized: "Recommended firmware pairings for \(guest.detailedName), with \(cloudOS)."))
        }
        guard form.catalog == nil else { return nil }
        if let error = form.catalogError {
            return VPhoneLaunchpadNote(text: error, color: .systemRed)
        }
        return VPhoneLaunchpadNote(text: String(localized: "Loading firmware catalog…"))
    }

    private static func fileName(_ source: String) -> String {
        let url = source.hasPrefix("/") ? URL(fileURLWithPath: source) : URL(string: source)
        return url?.lastPathComponent ?? source
    }

    // MARK: - Advanced Options

    private lazy var advancedRow = VPhoneLaunchpadAdvancedOptionsRow { [form] in
        form.open(form.advancedProblem?.page ?? form.page)
    }

    private lazy var advancedSection = VPhoneFormSection([advancedRow.row])

    private func updateAdvancedNote() {
        let problem = form.advancedProblem?.text
        advancedSection.footer = problem ?? form.spaceNote
        advancedSection.footerColor = problem == nil ? .secondaryLabelColor : .systemRed
    }
}

// MARK: - Rows

/// One row that opens the advanced pages: what they are set to, and how many
/// settings differ from the defaults.
private final class VPhoneLaunchpadAdvancedOptionsRow {
    let row: VPhoneFormRow
    private let title = VPhoneLabel(String(localized: "Advanced Options"))
    private let changes = VPhoneLaunchpadCapsuleLabel()
    private let summary = VPhoneLabel("", .secondary)
    private let value: VPhoneStackView
    private let titleLine: VPhoneStackView
    private let valueLine: VPhoneStackView
    private let button: VPhoneButton

    init(open: @escaping @MainActor () -> Void) {
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        value = VPhoneStackView.horizontal(spacing: 6, [
            summary,
            VPhoneSymbolView("chevron.right", size: 10, weight: .semibold, color: .secondaryLabelColor),
        ])
        titleLine = VPhoneStackView.horizontal(spacing: 6, [title, changes, VPhoneSpacer(), value])
        valueLine = VPhoneStackView.horizontal(spacing: 6, [VPhoneSpacer()])
        valueLine.isHidden = true
        let lines = VPhoneStackView.vertical(spacing: 8, [])
        lines.addFullWidth(titleLine)
        lines.addFullWidth(valueLine)
        row = VPhoneFormRow(content: lines)
        // The whole row is the button.
        button = VPhoneButton("", look: .borderless, action: open)
        button.setContentHuggingPriority(.init(1), for: .horizontal)
        button.setContentHuggingPriority(.init(1), for: .vertical)
        button.setAccessibilityLabel(title.text)
        row.embed(button)
    }

    func update(_ form: VPhoneLaunchpadNewMachineForm) {
        let count = form.changedCount
        changes.isHidden = count == 0
        changes.text = String(AttributedString(localized: "^[\(count) setting](inflect: true) changed").characters)
        summary.text = form.advancedSummary
        placeSummary()
        button.setAccessibilityValue(count == 0 ? summary.text : "\(changes.text), \(summary.text)")
    }

    /// Beside the title, or on a line of its own when the two do not fit.
    private func placeSummary() {
        // The sheet's width without the form's margins and the row's insets.
        let room = VPhoneLaunchpadSheetSize.width - 2 * VPhoneFormView.Metrics.margin - 20
        let titleWidth = title.fittingSize.width + (changes.isHidden ? 0 : 6 + changes.fittingSize.width)
        let line = titleWidth + 12 + value.fittingSize.width <= room ? titleLine : valueLine
        if value.superview !== line {
            value.removeFromSuperview()
            line.addArrangedSubview(value)
        }
        valueLine.isHidden = line !== valueLine
    }
}

/// Small text in the accent color, on a capsule of its tint.
private final class VPhoneLaunchpadCapsuleLabel: NSView {
    private let label = VPhoneLabel("", .caption.colored(.controlAccentColor))

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        embed(label, insets: NSEdgeInsets(horizontal: 6, vertical: 1))
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    var text: String {
        get { label.text }
        set { label.text = newValue }
    }

    override var wantsUpdateLayer: Bool {
        true
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor
        }
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }
}

extension VPhoneFormRow {
    /// Said where a Core Bundle would be chosen or used.
    static func missingBundle() -> VPhoneFormRow {
        .notice("exclamationmark.triangle", .wrapping(
            String(localized: "No Core Bundle is installed. Install one in Core Bundle."),
            .secondary,
        ))
    }
}

private extension VPhonePopUp {
    /// The title the closed pop-up shows, in place of the chosen item's.
    func showClosed(_ title: String) {
        guard let cell = cell as? NSPopUpButtonCell else { return }
        cell.usesItemFromMenu = false
        cell.menuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        needsDisplay = true
    }
}
