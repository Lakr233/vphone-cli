import AppKit
import VPhoneInterfaceKit

/// Shown when a machine is to be connected and no USB client is installed:
/// what the client is and who makes it, then its download, check and install.
/// Nothing is downloaded before Install is pressed. Once it is installed, the
/// sheet closes and the machine is connected.
final class VPhoneLaunchpadUSBClientController: VPhoneSheetController {
    private typealias Release = VPhoneLaunchpadUSBClientRelease

    private let model: VPhoneLaunchpadModel
    private let machine: VPhoneLaunchpadMachinePath
    private let usb: VPhoneLaunchpadUSBConnections
    private var isCanceled = false

    init(model: VPhoneLaunchpadModel, machine: VPhoneLaunchpadMachinePath) {
        self.model = model
        self.machine = machine
        usb = model.usb
        super.init(title: String(localized: "Connect \(machine.name) to This Mac"), width: VPhoneLaunchpadSheetSize.width)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let form = VPhoneFormView([introduction, clientSection, installSection, stepsSection, errorSection])
        form.fittingContent(limit: VPhoneLaunchpadSheetSize.maximum - VPhoneLaunchpadSheetSize.chrome)
        install(content: form, accessory: [pageButton], actions: [cancelButton, installButton])
        observe { $0.update() }
    }

    // MARK: - Introduction

    private lazy var introduction = VPhoneFormSection([VPhoneFormRow.text(
        String(localized: "Connected over USB, \(machine.name) appears in Finder and Xcode like an iPhone on a cable. This needs an app by another developer, which is not part of vphone."),
        .body,
    )])

    private let clientSection = VPhoneFormSection([
        VPhoneFormRow.value(
            String(localized: "App"),
            "\(Release.name) \(Release.current.version) (\(VPhoneLaunchpadCoreBundleController.size(Release.current.size)))",
        ),
        VPhoneFormRow.value(String(localized: "Developer"), Release.author),
        VPhoneFormRow.value(String(localized: "Website"), Release.pageName),
    ])

    private let installSection = VPhoneFormSection([VPhoneFormRow.text(
        String(localized: "Launchpad downloads the app from its developer’s GitHub page, checks that the developer signed it and Apple notarized it, and installs it for your user account. It runs only while a machine is connected, and you can remove it in Host Setup."),
    )])

    // MARK: - Steps

    private lazy var stepsSection = VPhoneFormSection(
        String(localized: "Steps"),
        [stepRow(.download), downloadRow, stepRow(.check), stepRow(.install)],
    )
    private let stepViews: [VPhoneLaunchpadUSBClientInstaller.Step: VPhoneLaunchpadInstallStepView] = [
        .download: VPhoneLaunchpadInstallStepView(),
        .check: VPhoneLaunchpadInstallStepView(),
        .install: VPhoneLaunchpadInstallStepView(),
    ]
    private let downloadBar = NSProgressIndicator.bar()
    private lazy var downloadRow = VPhoneFormRow(content: downloadBar)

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

    private func stepRow(_ step: VPhoneLaunchpadUSBClientInstaller.Step) -> VPhoneFormRow {
        VPhoneFormRow(content: stepViews[step]!)
    }

    private static func title(_ step: VPhoneLaunchpadUSBClientInstaller.Step) -> String {
        switch step {
        case .download: String(localized: "Download")
        case .check: String(localized: "Check Signature")
        case .install: String(localized: "Install")
        }
    }

    // MARK: - Buttons

    private let pageButton = VPhoneButton(
        String(localized: "View on GitHub"),
        help: VPhoneLaunchpadUSBClientRelease.page.absoluteString,
    ) { NSWorkspace.shared.open(VPhoneLaunchpadUSBClientRelease.page) }

    private lazy var cancelButton = VPhoneButton(String(localized: "Cancel")) { [weak self] in
        guard let self else { return }
        isCanceled = true
        stopObserving()
        usb.cancelInstall()
        usb.forgetInstallation()
        dismissSheet()
    }.asCancel()

    private lazy var installButton = VPhoneButton { [weak self] in
        guard let self else { return }
        Task { await self.installAndConnect() }
    }.asDefault()

    private func installAndConnect() async {
        guard await usb.installClient(), !isCanceled else {
            return
        }
        // The sheet keeps what it shows while it closes.
        stopObserving()
        dismissSheet()
        _ = await usb.connect(machine)
    }

    // MARK: - Progress

    private func update() {
        let installation = usb.installation
        installButton.title = installation.error == nil ? String(localized: "Install") : String(localized: "Retry")
        installButton.isEnabled = !installation.isRunning

        // Once it has begun, the sheet is about the progress.
        for section in [introduction, clientSection, installSection] {
            section.isHidden = installation.step != nil
        }
        stepsSection.isHidden = installation.step == nil
        if let current = installation.step {
            let steps = VPhoneLaunchpadUSBClientInstaller.Step.allCases
            for step in steps {
                let position = steps.firstIndex(of: step)!
                let status: VPhoneLaunchpadStatus = if position < steps.firstIndex(of: current)! {
                    .passed
                } else if step == current {
                    installation.error == nil ? .running : .failed
                } else {
                    .pending
                }
                stepViews[step]?.update(status, title: Self.title(step), detail: nil)
            }
        }
        downloadRow.isHidden = installation.step != .download || installation.error != nil
        downloadBar.maxValue = Double(Release.current.size)
        downloadBar.doubleValue = Double(installation.received)

        errorSection.isHidden = installation.error == nil
        errorLabel.text = installation.error?.message ?? ""
        errorDetailLabel.text = installation.error?.detail ?? ""
        errorDetailLabel.isHidden = installation.error?.detail == nil
    }
}
