import AppKit
import VPhoneInterfaceKit

/// The pipeline, which keeps running when this sheet closes. A failure shows
/// on its step and under the list; the log, which records why, opens in its
/// own sheet.
final class VPhoneLaunchpadCreationController: VPhoneSheetController {
    typealias Step = VPhoneLaunchpadCreationStep

    private let model: VPhoneLaunchpadModel
    private let creation: VPhoneLaunchpadCreationPipeline
    private let rows: [(step: Step, row: VPhoneLaunchpadCreationStepRow)]
    private let list: VPhoneFormListView
    private let section: VPhoneFormSection
    private let ipswOffer: VPhoneLaunchpadTemplateIPSWOffer

    init(model: VPhoneLaunchpadModel, creation: VPhoneLaunchpadCreationPipeline) {
        self.model = model
        self.creation = creation
        // The steps of a template build stay in the list when a template is
        // found, as skipped.
        rows = creation.plan.possibleSteps.map { ($0, VPhoneLaunchpadCreationStepRow($0, of: creation)) }
        list = VPhoneFormListView(visibleRows: min(rows.count, 10))
        list.rows = rows.map { $0.row.row }
        // The reason a step failed, in two lines, and one for what is left.
        section = VPhoneFormSection([list], footerLines: 3)
        ipswOffer = VPhoneLaunchpadTemplateIPSWOffer()
        super.init(
            title: String(localized: "Creating \(creation.options.name)"),
            width: VPhoneLaunchpadSheetSize.width,
            keepsHeight: true,
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        install(
            content: VPhoneFormView([section]).fittingContent(limit: VPhoneLaunchpadSheetSize.maximum - VPhoneLaunchpadSheetSize.chrome),
            accessory: [
                VPhoneButton(String(localized: "Open Log")) { [weak self] in self?.showLog() },
            ],
            actions: [
                stopButton,
                retryButton,
                VPhoneButton(String(localized: "Close")) { [weak self] in self?.dismissSheet() }.asCancel(),
            ],
        )
        observe { controller in
            for (_, row) in controller.rows {
                row.update()
            }
        }
        observe { $0.section.message = $0.message }
        observe { $0.updateActions() }
        observeChange(of: { $0.shownStep }, initial: true) { controller, step in
            if let row = controller.rows.first(where: { $0.step == step })?.row.row {
                controller.list.reveal(row)
            }
        }
        task(id: { [creation] in creation.isFinished && creation.builtTemplate }) { [weak self] in
            await self?.offerIPSWs()
        }
    }

    // MARK: - Steps

    /// The step that runs, or the one that failed; the list scrolls to it.
    private var shownStep: Step? {
        creation.current ?? creation.steps.first { creation.status($0) == .failed } ?? (creation.isFinished ? creation.steps.last : nil)
    }

    static func duration(_ interval: TimeInterval) -> String {
        Duration.seconds(interval).formatted(.time(pattern: interval >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    /// Why it stopped, or which template the machine came from once that is
    /// known.
    private var message: VPhoneFormMessage? {
        if !creation.isRunning, let failure = creation.failure {
            var message = VPhoneFormMessage.failure(failure)
            if creation.wasCancelled {
                message.color = .secondaryLabelColor
            }
            if creation.leftNoMachine {
                message.note = String(localized: "No machine was created. Retry here, or start over after closing.")
            }
            return message
        }
        guard let id = creation.templateID else { return nil }
        if creation.builtTemplate {
            let saved = String(localized: "Saved as template \(id).")
            return ipswOffer.message(after: saved, in: view.window) ?? VPhoneFormMessage(saved)
        }
        return creation.plan.foundTemplate == true
            ? VPhoneFormMessage(String(localized: "Cloned from template \(id)."))
            : nil
    }

    // MARK: - IPSWs

    /// Offers to delete the IPSWs a template this creation built came from,
    /// once it is done.
    private func offerIPSWs() async {
        guard creation.isFinished, creation.builtTemplate else {
            return
        }
        await ipswOffer.scan(creation, library: model.machines)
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
            VPhoneStackView.horizontal(spacing: 4, title),
            VPhoneSpacer(),
            progress.width(120), percent, duration, command,
        ]))
    }

    func update() {
        let isSkipped = !creation.steps.contains(step)
        row.isEnabled = !isSkipped
        // One the user stopped did not fail.
        let isCancelled = creation.wasCancelled && creation.status(step) == .failed
        status.status = isCancelled ? .pending : creation.status(step)
        let fraction = step == .prepare ? creation.downloadFraction : nil
        progress.isHidden = fraction == nil
        percent.isHidden = fraction == nil
        if let fraction {
            progress.doubleValue = fraction
            percent.text = fraction.formatted(.percent.precision(.fractionLength(0)))
        }
        let duration = creation.durations[step]
        self.duration.text = isSkipped ? String(localized: "Not needed") : duration.map(VPhoneLaunchpadCreationController.duration) ?? ""
        // A step vphoned runs through vphone.sock has no command.
        command.isHidden = isSkipped || creation.command(for: step).isEmpty
    }
}
