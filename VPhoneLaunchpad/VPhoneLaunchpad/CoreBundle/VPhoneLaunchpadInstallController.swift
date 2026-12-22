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
        super.init(title: String(localized: "Core Bundle Install"), width: VPhoneLaunchpadSheetSize.width)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let form = VPhoneFormView([emptySection, summarySection, stepsSection, errorSection])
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

    private let emptySection = VPhoneFormSection([VPhoneFormRow.text(String(localized: "No install to show."))])
    private lazy var summarySection = VPhoneFormSection([VPhoneFormRow(content: summaryView), downloadRow])
    private let summaryView = VPhoneLaunchpadInstallStepView()
    private let downloadBar = NSProgressIndicator.bar()
    private lazy var downloadRow = VPhoneFormRow(content: downloadBar)
    private let stepsSection = VPhoneFormSection(String(localized: "Steps"))
    /// One for each step there is; the plan says which are shown.
    private let stepRows = Dictionary(uniqueKeysWithValues: VPhoneLaunchpadCoreBundle.InstallStep.allCases.map { step in
        let view = VPhoneLaunchpadInstallStepView(step.title)
        return (step, (row: VPhoneFormRow(content: view), view: view))
    })
    private lazy var errorSection = VPhoneFormSection(String(localized: "Error"), [VPhoneFormRow(content: errorView)])
    private let errorLabel = VPhoneLabel.wrapping("", selectable: true)
    private let errorDetailLabel = VPhoneLabel.wrapping(
        "",
        .mono(NSFont.systemFontSize - 1, color: .secondaryLabelColor),
        maxLines: 8,
        selectable: true,
    )
    private lazy var errorView: NSView = {
        let stack = VPhoneStackView.vertical(spacing: 4, [])
        stack.addFullWidth(errorLabel)
        stack.addFullWidth(errorDetailLabel)
        return stack
    }()

    private func updateProgress() {
        let progress = bundles.progress
        emptySection.isHidden = progress != nil
        summarySection.isHidden = progress == nil
        stepsSection.isHidden = progress == nil
        errorSection.isHidden = progress?.error == nil
        guard let progress else {
            return
        }

        summaryView.update(
            progress.overall,
            title: progress.version.map { "VPhone.bundle \($0)" } ?? progress.name,
            detail: Self.state(progress),
        )
        let isDownloading = progress.status(.download) == .running
        downloadRow.isHidden = !isDownloading
        downloadBar.maxValue = Double(max(progress.size, 1))
        downloadBar.doubleValue = Double(progress.received)

        stepsSection.rows = progress.plan.compactMap { stepRows[$0]?.row }
        for step in progress.plan {
            let status = progress.status(step)
            let detail: String? = if step == .download, isDownloading {
                String(localized: "\(VPhoneLaunchpadCoreBundleController.size(progress.received)) of \(VPhoneLaunchpadCoreBundleController.size(progress.size))")
            } else if status == .warning {
                String(localized: "Skipped")
            } else {
                nil
            }
            stepRows[step]?.view.update(status, title: step.title, detail: detail)
        }

        if let error = progress.error {
            errorLabel.text = error.message
            errorDetailLabel.text = error.detail ?? ""
            errorDetailLabel.isHidden = error.detail == nil
        }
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

/// A status, what it is of, and a word or amount at the trailing edge.
private final class VPhoneLaunchpadInstallStepView: NSView {
    private let statusView = VPhoneLaunchpadStatusView()
    private let titleLabel: VPhoneLabel
    private let detailLabel = VPhoneLabel("", .digits(color: .secondaryLabelColor))

    init(_ title: String = "") {
        titleLabel = VPhoneLabel(title, truncation: .byTruncatingMiddle)
        super.init(frame: .zero)
        // A long file name gives way before what is said about it.
        detailLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        embed(VPhoneStackView.horizontal([statusView, titleLabel, VPhoneSpacer(), detailLabel]))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func update(_ status: VPhoneLaunchpadStatus, title: String, detail: String?) {
        statusView.status = status
        titleLabel.text = title
        detailLabel.text = detail ?? ""
        detailLabel.isHidden = detail == nil
    }
}
