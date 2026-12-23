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
        super.init(title: String(localized: "New Machine"), width: VPhoneLaunchpadSheetSize.width, keepsHeight: true)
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
            content: VPhoneFormView([firmwareSection, advancedSection])
                .fittingContent(limit: VPhoneLaunchpadSheetSize.maximum - VPhoneLaunchpadSheetSize.chrome),
            actions: [
                VPhoneButton(String(localized: "Cancel")) { [weak self] in self?.dismissSheet() }.asCancel(),
                createButton,
            ],
        )
        observe { $0.nameField.text = $0.form.name }
        observe { $0.updateFirmware() }
        observe { $0.advancedRow.update($0.form) }
        observe { $0.updateNote() }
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

    /// The file a custom IPSW comes from, in the place of the release.
    private let customFile = VPhoneLabel("", .secondary, truncation: .byTruncatingMiddle)
    private lazy var customButton = VPhoneButton(String(localized: "Change…")) { [form] in form.open(.firmware) }
    private lazy var deviceRow = VPhoneFormRow(String(localized: "Device"), devicePicker)
    private lazy var releaseRow = VPhoneFormRow("iOS", VPhoneStackView.horizontal([releasePicker, customFile, customButton]))

    private lazy var firmwareSection: VPhoneFormSection = {
        nameField.setAccessibilityLabel(String(localized: "Name"))
        devicePicker.setAccessibilityLabel(String(localized: "Device"))
        return VPhoneFormSection([VPhoneFormRow(String(localized: "Name"), nameField), deviceRow, releaseRow])
    }()

    private func updateFirmware() {
        let isCustom = form.usesCustomSources
        releasePicker.isHidden = isCustom
        customFile.isHidden = !isCustom
        customButton.isHidden = !isCustom
        guard !isCustom else {
            devicePicker.isEnabled = false
            devicePicker.showClosed(form.customGuestName ?? String(localized: "Custom IPSWs"))
            releaseRow.title = String(localized: "Firmware")
            // Either may be chosen first.
            let sources = [form.iphoneSource, form.cloudOSSource].map { $0.trimmingCharacters(in: .whitespaces) }
            customFile.text = sources[0].isEmpty ? String(localized: "None") : Self.fileName(sources[0])
            customFile.toolTip = sources.filter { !$0.isEmpty }.joined(separator: "\n")
            return
        }
        // The system's own name, which the string catalog may translate.
        releaseRow.title = String(localized: String.LocalizationValue(form.selectedGuest?.osName ?? "iOS"))
        releasePicker.setAccessibilityLabel(releaseRow.title)
        devicePicker.isEnabled = form.catalog != nil
        releasePicker.isEnabled = form.catalog != nil
        guard let catalog = form.catalog else {
            let title = form.catalogError == nil ? String(localized: "Loading…") : String(localized: "Unavailable")
            devicePicker.showOnly(title)
            releasePicker.showOnly(title)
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

    /// One place under the form says what keeps Create off, else what the
    /// choice means.
    private var note: VPhoneFormMessage {
        if let problem = form.nameProblem {
            return VPhoneFormMessage(problem, color: .errorText)
        }
        if form.model.bundles.selectableVersions.isEmpty {
            return .missingBundle
        }
        if let problem = form.advancedProblem?.text {
            return VPhoneFormMessage(problem, color: .errorText)
        }
        if form.usesCustomSources, form.sources == nil {
            return VPhoneFormMessage(
                String(localized: "Choose a guest IPSW and a cloudOS IPSW in Advanced Options."),
                color: .errorText,
            )
        }
        if !form.usesCustomSources, form.catalog == nil, let error = form.catalogError {
            return VPhoneFormMessage(error, color: .errorText)
        }
        if form.ownCloudOS == nil,
           let pairing = form.selectedPairing, !form.usesCustomSources,
           pairing.needsCloudOS27(restoredSystem: form.patches.customisesRestoredSystem),
           (pairing.recommendedCloudOS.majorVersion ?? 0) < 27
        {
            let text = if let own = pairing.matchingCloudOS {
                String(localized: "\(pairing.ios.name) does not start on \(pairing.recommendedCloudOS.name) with this preset. Choose \(own.name) in Advanced Options, or the Standard preset.")
            } else {
                String(localized: "\(pairing.ios.name) does not start on \(pairing.recommendedCloudOS.name) with this preset. Choose the Standard preset.")
            }
            return notes(with: text)
        }
        // Goes once the guest shows a picture.
        if form.selectedGuest?.productType.hasPrefix("RealityDevice") == true, !form.usesCustomSources {
            return notes(with: String(localized: "Vision Pro shows a black window for now. Pairing and the developer disk image work."))
        }
        return notes()
    }

    /// The space the machine takes, that the creation asks for an administrator,
    /// and `warning`, if the choice has one. Too little space is a warning too
    /// and comes first, as the creation then fails after a long time.
    private func notes(with warning: String? = nil) -> VPhoneFormMessage {
        let space = form.space
        let warnings = [space.isShort ? space.note : nil, warning].compactMap(\.self)
        let notes = [space.isShort ? nil : space.note, form.kernelcacheNote].compactMap(\.self).joined(separator: "\n")
        return warnings.isEmpty
            ? VPhoneFormMessage(notes)
            : .warning(warnings.joined(separator: "\n"), note: notes.isEmpty ? nil : notes)
    }

    private static func fileName(_ source: String) -> String {
        let url = source.hasPrefix("/") ? URL(fileURLWithPath: source) : URL(string: source)
        return url?.lastPathComponent ?? source
    }

    // MARK: - Advanced Options

    private lazy var advancedRow = VPhoneLaunchpadAdvancedOptionsRow { [form] in
        form.open(form.advancedProblem?.page ?? form.page)
    }

    private lazy var advancedSection = VPhoneFormSection([advancedRow.row], footerLines: 2)

    private func updateNote() {
        advancedSection.message = note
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
    private let button: VPhoneButton

    init(open: @escaping @MainActor () -> Void) {
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        // As tall with the count as without it.
        row = VPhoneFormRow(content: VPhoneStackView.horizontal(spacing: 6, [
            title, changes, VPhoneSpacer(), summary,
            VPhoneSymbolView("chevron.right", size: 10, weight: .semibold, color: .secondaryLabelColor),
        ]).height(18))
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
        changes.text = String(localized: "\(count) changed")
        summary.text = form.advancedSummary
        // The button is over the summary, so the whole of it is said here.
        button.toolTip = summary.text
        button.setAccessibilityValue(count == 0 ? summary.text : "\(changes.text), \(summary.text)")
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

private extension VPhonePopUp {
    /// The title the closed pop-up shows, in place of the chosen item's.
    func showClosed(_ title: String) {
        guard let cell = cell as? NSPopUpButtonCell else { return }
        cell.usesItemFromMenu = false
        cell.menuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        needsDisplay = true
    }
}
