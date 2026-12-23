import AppKit
import VPhoneInterfaceKit

/// Shown when a machine is to be connected and no USB client is installed:
/// what the client is and who makes it, and its download, check and install.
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
        super.init(
            title: String(localized: "Connect \(machine.name) over USB"),
            width: VPhoneLaunchpadSheetSize.width,
            keepsHeight: true,
        )
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let form = VPhoneFormView([clientSection, stepsSection])
        form.fittingContent(limit: VPhoneLaunchpadSheetSize.maximum - VPhoneLaunchpadSheetSize.chrome)
        install(content: form, accessory: [pageButton], actions: [cancelButton, installButton])
        observe { $0.update() }
    }

    // MARK: - Client

    private lazy var clientSection = VPhoneFormSection([
        VPhoneFormRow.value(
            String(localized: "App"),
            "\(Release.name) \(Release.current.version) (\(VPhoneLaunchpadCoreBundleController.size(Release.current.size)))",
        ),
        VPhoneFormRow.value(String(localized: "Developer"), Release.author),
        VPhoneFormRow.value(String(localized: "Website"), Release.pageName),
    ], footer: String(localized: "Connected over USB, \(machine.name) appears in Finder and Xcode like an iPhone on a cable. This needs an app by another developer, which is not part of vphone."))

    // MARK: - Steps

    private lazy var stepsSection = VPhoneFormSection(
        String(localized: "Steps"),
        footer: String(localized: "It is installed for your user account and runs only while a machine is connected. Host Setup removes it."),
        footerLines: 2,
        [stepRow(.download), stepRow(.check), stepRow(.install)],
    )
    private let stepViews: [VPhoneLaunchpadUSBClientInstaller.Step: VPhoneLaunchpadInstallStepView] = [
        .download: VPhoneLaunchpadInstallStepView(),
        .check: VPhoneLaunchpadInstallStepView(),
        .install: VPhoneLaunchpadInstallStepView(),
    ]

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

        let steps = VPhoneLaunchpadUSBClientInstaller.Step.allCases
        let current = installation.step.flatMap { steps.firstIndex(of: $0) }
        for (position, step) in steps.enumerated() {
            let status: VPhoneLaunchpadStatus = if let current, position < current {
                .passed
            } else if position == current {
                installation.error == nil ? .running : .failed
            } else {
                .pending
            }
            let isDownloading = step == .download && status == .running
            stepViews[step]?.update(
                status,
                title: Self.title(step),
                detail: step == .check ? String(localized: "Developer signature and Apple notarization") : nil,
                fraction: isDownloading ? Double(installation.received) / Double(Release.current.size) : nil,
            )
        }
        stepsSection.message = installation.error.map { .failure($0) }
    }
}
