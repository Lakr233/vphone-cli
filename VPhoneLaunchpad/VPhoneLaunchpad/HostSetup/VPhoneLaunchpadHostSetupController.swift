import AppKit
import VPhoneCoreKit
import VPhoneInterfaceKit

/// The host checks, each with what can be done about it, and the menu bar
/// setting.
final class VPhoneLaunchpadHostSetupController: VPhoneSheetController {
    private let model: VPhoneLaunchpadModel
    private let host: VPhoneLaunchpadHostSetup

    init(model: VPhoneLaunchpadModel) {
        self.model = model
        host = model.host
        super.init(title: String(localized: "Host Setup"), width: VPhoneLaunchpadSheetSize.width, keepsHeight: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let form = VPhoneFormView([
            checksSection,
            VPhoneFormSection([VPhoneFormRow.toggle(String(localized: "Keep in Menu Bar"), menuBarSwitch), usbClientRow]),
        ])
        form.fittingContent(limit: VPhoneLaunchpadSheetSize.maximum - VPhoneLaunchpadSheetSize.chrome)
        install(content: form, accessory: [checkAgainButton, installSkillButton], actions: [doneButton])

        observe { $0.updateChecks() }
        observe { $0.checkAgainButton.isEnabled = !$0.host.isChecking }
        observe { $0.updateDoneButton() }
        observe { $0.updateUSBClient() }
        alertErrors { [host] in host.actionError } clear: { [host] in host.actionError = nil }
        // The menu bar item can be turned off elsewhere while this is open.
        task { [weak self] in
            let changes = NotificationCenter.default
                .notifications(named: UserDefaults.didChangeNotification)
                .map { _ in }
            self?.menuBarSwitch.isOn = VPhoneLaunchpadMenuBar.isEnabled
            for await _ in changes {
                self?.menuBarSwitch.isOn = VPhoneLaunchpadMenuBar.isEnabled
            }
        }
    }

    // MARK: - Buttons

    private lazy var checkAgainButton = VPhoneButton(
        String(localized: "Check Again"),
        help: String(localized: "Run every check again"),
    ) { [model] in Task { await model.refreshHost() } }

    private lazy var installSkillButton = VPhoneButton(
        String(localized: "Install Skill…"),
        help: String(localized: "Give your coding agent the vphone skill"),
    ) { [weak self] in self?.view.window?.present(VPhoneLaunchpadSkillInstallController()) }

    private lazy var doneButton = VPhoneButton { [weak self] in self?.finish() }.asDefault()

    /// Straight on to the next stage while it is not ready.
    private var opensCoreBundle = false

    private func updateDoneButton() {
        opensCoreBundle = host.requiredPassed && !model.bundles.isReady
        doneButton.title = opensCoreBundle ? String(localized: "Continue") : String(localized: "Done")
    }

    private func finish() {
        if opensCoreBundle {
            model.present(.coreBundle)
        } else {
            dismissSheet()
        }
    }

    // MARK: - Checks

    private lazy var checksSection = VPhoneFormSection(
        String(localized: "Checks"),
        footerLines: 1,
        headerAccessory: passedLabel,
        checkRows.map { VPhoneFormRow(content: $0) },
    )
    private let passedLabel = VPhoneLabel("", .headline.colored(.secondaryLabelColor))
    /// One for each of the host's checks, in their order.
    private lazy var checkRows = host.checks.map { check in
        VPhoneLaunchpadHostCheckRowView(check, host: host, actions: actions(for: check.kind))
    }

    private let menuBarSwitch = VPhoneSwitch(isOn: VPhoneLaunchpadMenuBar.isEnabled) { isOn in
        VPhoneLaunchpadMenuBar.isEnabled = isOn
    }

    private lazy var changeLibraryButton = VPhoneButton(
        String(localized: "Change…"),
        help: String(localized: "Choose the folder new machines are created in"),
    ) { [weak self] in self?.chooseLibrary() }

    private lazy var openSettingsButton = VPhoneButton(
        String(localized: "Open Settings"),
    ) { [host] in Task { await host.requestDeveloperTools() } }

    private lazy var relaunchButton = VPhoneButton(
        String(localized: "Relaunch"),
        help: String(localized: "Quit and open Launchpad again, if access granted in Settings does not show here"),
    ) { VPhoneLaunchpadHostSetup.relaunch() }

    private lazy var helperButton = VPhoneButton { [model, host] in
        Task {
            await host.installHelper()
            await model.refreshHost()
        }
    }

    /// The buttons a check has besides Skip; `updateChecks` shows them.
    private func actions(for kind: VPhoneLaunchpadHostCheck.Kind) -> [NSView] {
        switch kind {
        case .libraryVolume where VPhoneLaunchpadMachineLocations.environmentRoot == nil: [changeLibraryButton]
        case .developerTools: [openSettingsButton, relaunchButton]
        case .helper: [helperButton]
        default: []
        }
    }

    private func updateChecks() {
        for (check, row) in zip(host.checks, checkRows) {
            row.update(check)
        }
        passedLabel.text = String(localized: "\(host.passedCount) of \(host.checks.count) passed")

        let needsDeveloperTools = host.checks.contains { $0.kind == .developerTools && $0.status != .passed }
        let canRequest = needsDeveloperTools && host.canRequestDeveloperTools
        openSettingsButton.isHidden = !canRequest
        relaunchButton.isHidden = !canRequest
        checksSection.footer = needsDeveloperTools
            ? String(localized: "Allow vphone-launchpad in Privacy & Security → Developer Tools.")
            : nil

        helperButton.isHidden = !host.checks.contains { $0.kind == .helper && $0.status == .pending }
        helperButton.title = host.helper.state == .notInstalled
            ? String(localized: "Install…")
            : String(localized: "Update…")
    }

    // MARK: - USB client

    /// Launchpad's own copy. There is nothing to set up here, since connecting
    /// a machine installs it.
    private lazy var usbClientRow = VPhoneFormRow(
        String(localized: "USB Client (\(VPhoneLaunchpadUSBClientRelease.name))"),
        VPhoneStackView.horizontal([usbClientLabel, removeUSBClientButton]),
    )
    private let usbClientLabel = VPhoneLabel("", .secondary)

    private lazy var removeUSBClientButton = VPhoneButton(
        String(localized: "Remove"),
    ) { [model] in Task { await model.usb.removeClient() } }

    private func updateUSBClient() {
        usbClientRow.isEnabled = model.usb.hasOwnClient
        usbClientLabel.text = model.usb.hasOwnClient ? "" : String(localized: "Not installed by Launchpad")
        removeUSBClientButton.isEnabled = model.usb.hasOwnClient && model.usb.canRemoveClient
        removeUSBClientButton.toolTip = !model.usb.hasOwnClient ? nil : model.usb.canRemoveClient
            ? String(localized: "Remove the app Launchpad installed to connect machines over USB")
            : String(localized: "Disconnect USB on every machine first")
    }

    // MARK: - Library

    /// Makes another folder the default library from the next launch. The
    /// machines are not moved: the alert says to move them, and Launchpad
    /// relaunches to list the new library.
    private func chooseLibrary() {
        let host = host
        let current = host.libraryRoot
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose a Library")
        panel.message = String(localized: "New machines are created in this folder. Machines already in the current library are not moved.")
        panel.prompt = String(localized: "Use as Library")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = current
        panel.present { url in
            let root = VPhoneMachineConsoleLog.canonical(url)
            guard root != VPhoneMachineConsoleLog.canonical(current) else {
                return
            }
            let failure = String(localized: "Unable to Use \(VPhoneLaunchpadHostSetup.abbreviated(url))")
            if let problem = VPhoneLaunchpadMachineLocations.problem(with: root) {
                host.actionError = VPhoneLaunchpadError(failure, detail: problem)
                return
            }
            guard VPhoneLaunchpadMachineLocations.supportsCloning(root) || Self.confirmWithoutCloning(url) else {
                return
            }
            do {
                try VPhoneLaunchpadMachineLocations.rememberLibrary(url)
            } catch {
                host.actionError = VPhoneLaunchpadError(failure, detail: error.localizedDescription)
                return
            }
            Self.announceChange(from: current, to: url)
        }
    }

    /// Templates, clones and snapshots are APFS clones: without them every
    /// one is a full copy.
    private static func confirmWithoutCloning(_ url: URL) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "This Volume Cannot Clone Files")
        alert.informativeText = String(localized: "Machines in \(VPhoneLaunchpadHostSetup.abbreviated(url)) are slower to create from templates, clone and snapshot, because each copy writes the whole disk instead of sharing it, and they take much more space.")
        alert.addButton(withTitle: String(localized: "Use Anyway"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static func announceChange(from old: URL, to new: URL) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Library Changed")
        alert.informativeText = String(localized: "New machines are created in \(VPhoneLaunchpadHostSetup.abbreviated(new)). Launchpad does not move machines: to keep using the ones in \(VPhoneLaunchpadHostSetup.abbreviated(old)), quit Launchpad and move their folders into the new library yourself. Launchpad relaunches to use the new library.")
        alert.addButton(withTitle: String(localized: "Relaunch"))
        alert.addButton(withTitle: String(localized: "Show Current Library"))
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting([old])
        }
        VPhoneLaunchpadHostSetup.relaunch()
    }
}

// MARK: - Check Row

/// A check's state and title, then its detail and any actions pinned to the
/// trailing edge. The detail gives way first when there is no room.
private final class VPhoneLaunchpadHostCheckRowView: NSView {
    private let host: VPhoneLaunchpadHostSetup
    private let kind: VPhoneLaunchpadHostCheck.Kind
    private let statusView = VPhoneLaunchpadStatusView()
    private let detailLabel = VPhoneLabel("", .secondary, truncation: .byTruncatingMiddle)
    private lazy var skipButton = VPhoneButton { [weak self] in self?.toggleSkipped() }
    private var isSkipped = false

    init(_ check: VPhoneLaunchpadHostCheck, host: VPhoneLaunchpadHostSetup, actions: [NSView]) {
        self.host = host
        kind = check.kind
        super.init(frame: .zero)
        let titleLabel = VPhoneLabel(check.title)
        titleLabel.setContentCompressionResistancePriority(.init(700), for: .horizontal)
        embed(VPhoneStackView.horizontal(
            [statusView, titleLabel, VPhoneSpacer(), detailLabel, skipButton] + actions,
        ))
        // Its buttons come and go; their room stays.
        minHeight(VPhoneButton("Skip").intrinsicContentSize.height)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func update(_ check: VPhoneLaunchpadHostCheck) {
        isSkipped = host.isSkipped(check)
        statusView.status = isSkipped ? .warning : check.status
        detailLabel.text = isSkipped ? String(localized: "Skipped: \(check.detail)") : check.detail
        detailLabel.toolTip = check.detail
        skipButton.isHidden = !isSkipped && !host.canSkip(check)
        skipButton.title = isSkipped ? String(localized: "Don’t Skip") : String(localized: "Skip")
        skipButton.toolTip = isSkipped
            ? nil
            : String(localized: "Continue without this check. The Core Bundle still runs its own checks.")
    }

    private func toggleSkipped() {
        host.setSkipped(kind, !isSkipped)
    }
}
