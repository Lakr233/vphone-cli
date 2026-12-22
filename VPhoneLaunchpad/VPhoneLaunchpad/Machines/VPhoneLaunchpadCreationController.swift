import AppKit
import VPhoneInterfaceKit

/// The pipeline, which keeps running when this sheet closes. A failure shows
/// on its step; the log, which records why, opens in its own sheet. A
/// template-backed creation shows the template's steps apart from the
/// machine's own.
final class VPhoneLaunchpadCreationController: VPhoneSheetController {
    typealias Step = VPhoneLaunchpadCreationStep

    private let model: VPhoneLaunchpadModel
    private let creation: VPhoneLaunchpadCreationPipeline
    private var rows: [Step: VPhoneLaunchpadCreationStepRow] = [:]
    private let templateSection = VPhoneFormSection(String(localized: "Template"))
    private let machineSection: VPhoneLaunchpadNotedSection
    private let ipswOffer = VPhoneLaunchpadTemplateIPSWOfferView()

    init(model: VPhoneLaunchpadModel, creation: VPhoneLaunchpadCreationPipeline) {
        self.model = model
        self.creation = creation
        machineSection = VPhoneLaunchpadNotedSection(creation.plan.usesTemplate ? String(localized: "Machine") : nil, [])
        super.init(
            title: String(localized: "Creating \(creation.options.name)"),
            width: VPhoneLaunchpadSheetSize.width,
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        ipswOffer.isHidden = true
        install(
            // A template build lists fourteen steps: the form scrolls in a
            // sheet that fits a laptop screen instead of growing past it.
            content: VPhoneFormView([templateSection, machineSection, ipswOffer])
                .fittingContent(limit: VPhoneLaunchpadSheetSize.maximum - VPhoneLaunchpadSheetSize.chrome),
            accessory: [
                VPhoneButton(String(localized: "Open Log")) { [weak self] in self?.showLog() },
            ],
            actions: [
                stopButton,
                retryButton,
                VPhoneButton(String(localized: "Close")) { [weak self] in self?.dismissSheet() }.asCancel(),
            ],
        )
        observe { $0.updateSteps() }
        observe { $0.updateNotes() }
        observe { $0.updateActions() }
        task(id: { [creation] in creation.isFinished && creation.builtTemplate }) { [weak self] in
            await self?.offerIPSWs()
        }
    }

    // MARK: - Steps

    private func updateSteps() {
        let steps = creation.steps
        let templateSteps = steps.filter { $0 == .findTemplate || creation.plan.buildsTemplate($0) }
        templateSection.isHidden = !creation.plan.usesTemplate
        templateSection.rows = templateSteps.map { row(for: $0).row }
        machineSection.section.rows = steps.filter { !templateSteps.contains($0) }.map { row(for: $0).row }
        for step in steps {
            row(for: step).update()
        }
    }

    private func row(for step: Step) -> VPhoneLaunchpadCreationStepRow {
        if let row = rows[step] {
            return row
        }
        let row = VPhoneLaunchpadCreationStepRow(step, of: creation)
        rows[step] = row
        return row
    }

    static func duration(_ interval: TimeInterval) -> String {
        Duration.seconds(interval).formatted(.time(pattern: interval >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    private func updateNotes() {
        templateSection.footer = templateNote
        if creation.isRunning {
            machineSection.notes = [VPhoneLaunchpadNote(text: String(localized: "Creation continues if you close this window."))]
        } else if let detail = creation.failure?.detail {
            machineSection.notes = [VPhoneLaunchpadNote(
                text: VPhoneLaunchpadLogWriter.compactFailureDetail(detail),
                maxLines: 6,
                isSelectable: true,
            )]
        } else {
            machineSection.notes = []
        }
    }

    /// Which template the machine came from, once that is known.
    private var templateNote: String? {
        if let id = creation.templateID, creation.plan.foundTemplate == true {
            return String(localized: "Cloned from template \(id), which machines with these options share.")
        }
        if let id = creation.templateID, creation.builtTemplate {
            return String(localized: "Saved as template \(id). The next machine with these options is cloned from it in seconds.")
        }
        return nil
    }

    // MARK: - IPSWs

    /// Offers to delete the IPSWs a template this creation built came from,
    /// once it is done.
    private func offerIPSWs() async {
        guard creation.isFinished, creation.builtTemplate, ipswOffer.isHidden else {
            return
        }
        let found = await VPhoneLaunchpadTemplateIPSWOfferView.scan(creation, library: model.machines)
        ipswOffer.show(found.files, cacheDirectories: found.directories)
        ipswOffer.isHidden = found.files.isEmpty
    }

    // MARK: - Actions

    private lazy var stopButton = {
        let button = VPhoneButton(String(localized: "Stop Creating")) { [creation] in creation.cancel() }
        button.hasDestructiveAction = true
        return button
    }()

    private lazy var retryButton = VPhoneButton { [creation] in
        if let step = creation.retryStep {
            creation.start(from: step)
        }
    }

    private func updateActions() {
        stopButton.isHidden = !creation.isRunning
        let retry = creation.isRunning ? nil : creation.retryStep
        retryButton.isHidden = retry == nil
        if let retry {
            retryButton.title = String(localized: "Retry from \(retry.title)")
        }
    }

    private func showLog() {
        view.window?.present(VPhoneLaunchpadConsoleController(
            title: String(localized: "\(creation.options.name) Creation Log"),
            url: creation.logFile,
        ))
    }
}

// MARK: - Step

/// One step: its state, how far a download has come, how long it took, and
/// the command it runs.
private final class VPhoneLaunchpadCreationStepRow {
    let row: VPhoneFormRow
    private let step: VPhoneLaunchpadCreationStep
    private let creation: VPhoneLaunchpadCreationPipeline
    private let status = VPhoneLaunchpadStatusView()
    private let stage = VPhoneLabel("", .caption)
    private let progress = NSProgressIndicator.bar(.small)
    private let percent = VPhoneLabel("", .digits(color: .secondaryLabelColor))
    private let duration = VPhoneLabel("", .digits(color: .secondaryLabelColor))
    private let command: NSView

    init(_ step: VPhoneLaunchpadCreationStep, of creation: VPhoneLaunchpadCreationPipeline) {
        self.step = step
        self.creation = creation
        command = VPhoneLaunchpadCommandInfoButton.make { "vphone-cli \(creation.command(for: step))" }
        var title: [NSView] = [VPhoneLabel(step.title)]
        if step.needsRoot {
            let lock = VPhoneSymbolView("lock.fill", size: 10, color: .secondaryLabelColor)
            lock.toolTip = String(localized: "Runs as root through the privileged helper")
            lock.setAccessibilityLabel(lock.toolTip)
            title.append(lock)
        }
        for label in [percent, duration] {
            label.fixedWidth()
        }
        row = VPhoneFormRow(content: VPhoneStackView.horizontal([
            status,
            VPhoneStackView.vertical(spacing: 2, [VPhoneStackView.horizontal(spacing: 4, title), stage]),
            VPhoneSpacer(),
            progress.width(120), percent, duration, command,
        ]))
    }

    func update() {
        status.status = creation.status(step)
        // The CLI's own words for the stage: `b. wait for first-boot work`.
        let stage = step == .setUpTemplate ? creation.setupStage : nil
        self.stage.text = stage ?? ""
        self.stage.isHidden = stage == nil
        let fraction = step == .prepare ? creation.downloadFraction : nil
        progress.isHidden = fraction == nil
        percent.isHidden = fraction == nil
        if let fraction {
            progress.doubleValue = fraction
            percent.text = fraction.formatted(.percent.precision(.fractionLength(0)))
        }
        let duration = creation.durations[step]
        self.duration.text = duration.map(VPhoneLaunchpadCreationController.duration) ?? ""
        self.duration.isHidden = duration == nil
        // A step vphoned runs through vphone.sock has no command.
        command.isHidden = creation.command(for: step).isEmpty
    }
}
