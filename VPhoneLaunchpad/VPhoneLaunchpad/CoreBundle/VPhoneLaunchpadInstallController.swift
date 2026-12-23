import AppKit
import VPhoneInterfaceKit

/// The last Core Bundle install, as a sheet of its own. It opens when an
/// install starts and again on launch if the last one did not finish. Hiding
/// it leaves the install running; Core Bundle offers it again until then.
final class VPhoneLaunchpadInstallController: VPhoneSheetController {
    private let model: VPhoneLaunchpadModel
    private let bundles: VPhoneLaunchpadCoreBundle

    init(model: VPhoneLaunchpadModel) {
        self.model = model
        bundles = model.bundles
        super.init(title: String(localized: "Core Bundle Install"), width: VPhoneLaunchpadSheetSize.width, keepsHeight: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let form = VPhoneFormView([stepsSection])
        form.fittingContent(limit: VPhoneLaunchpadSheetSize.maximum - VPhoneLaunchpadSheetSize.chrome)
        install(content: form, accessory: [skipButton, retryButton], actions: [closeButton])

        observe { $0.updateProgress() }
        observe { $0.updateButtons() }
    }

    // MARK: - Buttons

    private lazy var skipButton = VPhoneButton(
        String(localized: "Skip"),
        help: String(localized: "Use this version without the failed checks."),
    ) { [bundles] in bundles.skipFailedChecks() }

    private lazy var retryButton = VPhoneButton(
        String(localized: "Retry"),
    ) { [model] in Task { await model.retryInstall() } }

    /// Hide on Escape while the install runs, then Done on Return.
    private lazy var closeButton = VPhoneButton()

    private func updateButtons() {
        let progress = bundles.isInstalling ? nil : bundles.progress
        skipButton.isHidden = progress?.canSkip != true
        retryButton.isHidden = progress?.error == nil
        retryButton.isEnabled = model.canInstallBundles || progress?.status(.install) == .passed

        if bundles.isInstalling {
            closeButton.title = String(localized: "Hide")
            closeButton.toolTip = String(localized: "The install keeps running. Core Bundle shows it again.")
            closeButton.asCancel()
            closeButton.onPress = { [weak self] in self?.dismissSheet() }
        } else {
            closeButton.title = String(localized: "Done")
            closeButton.toolTip = nil
            closeButton.asDefault()
            closeButton.onPress = { [weak self] in self?.finish() }
        }
    }

    private func finish() {
        // The sheet keeps what it shows while it closes.
        stopObserving()
        bundles.dismissProgress()
        dismissSheet()
    }

    // MARK: - Progress

    /// Room for every step of the install the sheet opens with. Another can
    /// take its place while the sheet is open.
    private lazy var stepList = VPhoneFormListView(
        visibleRows: bundles.progress?.plan.count ?? 5,
        empty: String(localized: "No install to show."),
    )
    private let stateLabel = VPhoneLabel("", .secondary)
    private lazy var stepsSection = VPhoneFormSection(
        String(localized: "Steps"), footerLines: 2, headerAccessory: stateLabel, [stepList],
    )
    /// One for each step there is; the plan says which are shown.
    private let stepRows = Dictionary(uniqueKeysWithValues: VPhoneLaunchpadCoreBundle.InstallStep.allCases.map { step in
        let view = VPhoneLaunchpadInstallStepView(step.title)
        return (step, (row: VPhoneFormRow(content: view), view: view))
    })

    private func updateProgress() {
        guard let progress = bundles.progress else {
            stepsSection.header = String(localized: "Steps")
            stateLabel.text = ""
            stepsSection.message = nil
            stepList.rows = []
            return
        }
        stepsSection.header = progress.version.map { "VPhone.bundle \($0)" } ?? progress.name
        stateLabel.text = Self.state(progress)
        stepList.rows = progress.plan.compactMap { stepRows[$0]?.row }
        for step in progress.plan {
            let status = progress.status(step)
            let isDownloading = step == .download && status == .running
            stepRows[step]?.view.update(
                status,
                title: step.title,
                detail: isDownloading
                    ? String(localized: "\(VPhoneLaunchpadCoreBundleController.size(progress.received)) of \(VPhoneLaunchpadCoreBundleController.size(progress.size))")
                    : status == .warning ? String(localized: "Skipped") : nil,
                fraction: isDownloading ? Double(progress.received) / Double(max(progress.size, 1)) : nil,
            )
        }
        stepsSection.message = progress.error.map { .failure($0) }
    }

    private static func state(_ progress: VPhoneLaunchpadCoreBundle.InstallProgress) -> String {
        switch progress.overall {
        case .running: String(localized: "Installing…")
        case .failed where progress.status(.install) == .passed: String(localized: "Checks failed")
        case .failed: String(localized: "Not installed")
        case .warning: String(localized: "Checks skipped")
        default: String(localized: "Installed")
        }
    }
}

// MARK: - Step

/// A status, what it is of, and at the trailing edge how far it has come and a
/// word or an amount.
final class VPhoneLaunchpadInstallStepView: NSView {
    private let statusView = VPhoneLaunchpadStatusView()
    private let titleLabel: VPhoneLabel
    private let progress = NSProgressIndicator.bar(.small)
    private let detailLabel = VPhoneLabel("", .digits(color: .secondaryLabelColor))

    init(_ title: String = "") {
        titleLabel = VPhoneLabel(title, truncation: .byTruncatingMiddle)
        super.init(frame: .zero)
        // A long file name gives way before what is said about it.
        detailLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        embed(VPhoneStackView.horizontal([statusView, titleLabel, VPhoneSpacer(), progress.width(120), detailLabel]))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func update(_ status: VPhoneLaunchpadStatus, title: String, detail: String? = nil, fraction: Double? = nil) {
        progress.isHidden = fraction == nil
        progress.doubleValue = fraction ?? 0
        statusView.status = status
        titleLabel.text = title
        detailLabel.text = detail ?? ""
        detailLabel.isHidden = detail == nil
    }
}
