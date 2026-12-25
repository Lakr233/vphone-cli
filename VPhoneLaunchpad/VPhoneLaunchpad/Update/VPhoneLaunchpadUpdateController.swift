import AppKit
import VPhoneInterfaceKit

/// Offers a newer Launchpad, and shows its download, check and install.
/// Launchpad then quits and the new copy opens.
final class VPhoneLaunchpadUpdateController: VPhoneSheetController {
    private let updater: VPhoneLaunchpadUpdater

    init(model: VPhoneLaunchpadModel) {
        updater = model.updater
        super.init(
            title: String(localized: "Software Update"),
            width: VPhoneLaunchpadSheetSize.width,
            keepsHeight: true,
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let form = VPhoneFormView([versionSection, stepsSection])
        form.fittingContent(limit: VPhoneLaunchpadSheetSize.maximum - VPhoneLaunchpadSheetSize.chrome)
        install(content: form, accessory: [pageButton], actions: [cancelButton, updateButton])
        observe { $0.update() }
    }

    // MARK: - Versions

    private lazy var versionSection = VPhoneFormSection([
        VPhoneFormRow.value(String(localized: "Installed"), VPhoneLaunchpadUpdater.installedVersion),
        VPhoneFormRow.value(String(localized: "New Version"), updater.release.map {
            "\($0.version) (\(VPhoneLaunchpadCoreBundleController.size($0.size)))"
        } ?? ""),
    ], footer: consequence)

    /// What the update means for the machines.
    private var consequence: String {
        let series = updater.release.flatMap { VPhoneLaunchpadNames.series(of: $0.version) }
        guard let series, series != VPhoneLaunchpadNames.bundleSeries else {
            return String(localized: "Running machines keep running while Launchpad restarts.")
        }
        let versions = "\(series.major).\(series.minor).x"
        return String(localized: "Running machines keep running. To start a machine after the update, install a Core Bundle \(versions) and choose it for that machine.")
    }

    // MARK: - Steps

    private lazy var stepsSection = VPhoneFormSection(
        String(localized: "Steps"),
        footerLines: 2,
        VPhoneLaunchpadUpdateInstaller.Step.allCases.map { VPhoneFormRow(content: stepViews[$0]!) },
    )
    private let stepViews = Dictionary(uniqueKeysWithValues: VPhoneLaunchpadUpdateInstaller.Step.allCases.map {
        ($0, VPhoneLaunchpadInstallStepView())
    })

    private static func title(_ step: VPhoneLaunchpadUpdateInstaller.Step) -> String {
        switch step {
        case .download: String(localized: "Download")
        case .check: String(localized: "Check Signature")
        case .install: String(localized: "Install")
        }
    }

    // MARK: - Buttons

    private lazy var pageButton = VPhoneButton(String(localized: "View on GitHub")) { [updater] in
        if let page = updater.release?.page {
            NSWorkspace.shared.open(page)
        }
    }

    private lazy var cancelButton = VPhoneButton(String(localized: "Cancel")) { [weak self] in
        guard let self else { return }
        // The sheet keeps what it shows while it closes.
        stopObserving()
        updater.cancel()
        dismissSheet()
    }.asCancel()

    private lazy var updateButton = VPhoneButton { [updater] in updater.install() }.asDefault()

    // MARK: - Progress

    private func update() {
        let installation = updater.installation
        cancelButton.isEnabled = installation.step != .install || installation.error != nil
        updateButton.title = installation.error == nil ? String(localized: "Update and Relaunch") : String(localized: "Retry")
        updateButton.isEnabled = !installation.isRunning

        let steps = VPhoneLaunchpadUpdateInstaller.Step.allCases
        let current = installation.step.flatMap { steps.firstIndex(of: $0) }
        for (position, step) in steps.enumerated() {
            let status: VPhoneLaunchpadStatus = if let current, position < current {
                .passed
            } else if position == current {
                installation.error == nil ? .running : .failed
            } else {
                .pending
            }
            let size = updater.release?.size ?? 0
            stepViews[step]?.update(
                status,
                title: Self.title(step),
                detail: step == .check ? String(localized: "Developer signature and Apple notarization") : nil,
                fraction: step == .download && status == .running && size > 0 ? Double(installation.received) / Double(size) : nil,
            )
        }
        stepsSection.message = installation.error.map { .failure($0) }
    }
}
