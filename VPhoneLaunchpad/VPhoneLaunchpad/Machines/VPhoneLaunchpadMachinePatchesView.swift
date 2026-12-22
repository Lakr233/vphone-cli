import AppKit
import Observation
import VPhoneInterfaceKit

/// The machine's patch choice: the preset, how many boxes differ from it,
/// and, when the machine's bundle reports it, how many patches have not
/// reached the guest yet. An older bundle does not report the last, and the
/// row is left out. View opens the patch editor on this machine; Apply to
/// Guest updates the guest environment, which is what brings guest patches in
/// line. Boot-chain patches only a restore changes.
final class VPhoneLaunchpadMachinePatchesView: NSView {
    @Observable
    final class State {
        fileprivate var catalog: VPhoneLaunchpadPatchCatalog?
        fileprivate var error: String?
        /// The machine the catalogue above was read for, so another machine's
        /// patches never show while its own are read.
        fileprivate var machine: VPhoneLaunchpadMachinePath?
        /// Bumped after an update, so the patches are read again.
        fileprivate var revision = 0
        fileprivate init() {}
    }

    /// What a patch read depends on: the machine, the bundle that reads it,
    /// and the run state, so a finished update or install is read again.
    private struct ReadKey: Equatable {
        let machine: VPhoneLaunchpadMachinePath
        let bundle: String?
        let state: VPhoneLaunchpadMachineLibrary.RunState
        let revision: Int
    }

    private let model: VPhoneLaunchpadModel
    private let inspector: VPhoneLaunchpadMachineInspectorView.State
    private let state = State()
    private var read: Task<Void, Never>?

    private let presetRow = VPhoneFormRow.value(String(localized: "Preset"))
    private let overridesRow = VPhoneFormRow.value(String(localized: "Overrides"))
    private let pendingValue = VPhoneLaunchpadWarningValueView()
    private lazy var pendingRow = VPhoneFormRow(String(localized: "Not Applied"), pendingValue)
    private let restoreLabel = VPhoneLabel.wrapping("", .caption)
    private lazy var restoreRow = VPhoneFormRow(content: restoreLabel)
    private let unavailableRow = VPhoneFormRow.text(String(localized: "Unavailable"))
    private let loadingRow = VPhoneFormRow(
        content: VPhoneStackView.horizontal([VPhoneSpacer(), NSProgressIndicator.spinner(.small), VPhoneSpacer()]),
    )
    private let creatingRow = VPhoneFormRow.text(String(localized: "Available once the machine is created."))

    private lazy var kernelButton = VPhoneButton(String(localized: "Update Kernel")) { [weak self] in
        self?.update { await $0.updateKernel($1) }
    }

    private lazy var guestButton = VPhoneButton(String(localized: "Apply to Guest")) { [weak self] in
        self?.update { await $0.updateGuestEnvironment($1) }
    }

    // A created machine's patches are shown, not changed.
    private lazy var viewButton = VPhoneButton(String(localized: "View…")) { [weak self] in self?.showPatches() }

    init(model: VPhoneLaunchpadModel, inspector: VPhoneLaunchpadMachineInspectorView.State) {
        self.model = model
        self.inspector = inspector
        super.init(frame: .zero)
        embed(VPhoneFormSection(
            String(localized: "Patches"),
            // Under the box rather than in it, as the page picker is.
            footerAccessory: VPhoneStackView.horizontal([kernelButton, guestButton, viewButton]),
            [presetRow, overridesRow, pendingRow, restoreRow, unavailableRow, loadingRow, creatingRow],
        ))
        observe { $0.update() }
        observeChange(of: { $0.readKey }) { view, _ in view.startReading() }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    private var library: VPhoneLaunchpadMachineLibrary {
        model.machines
    }

    // MARK: - Content

    private func update() {
        let machine = inspector.machine
        let isBeingCreated = library.creation(for: machine.path)?.isRunning == true
        let isRead = state.machine == machine.path
        let catalog = isRead && !isBeingCreated ? state.catalog : nil
        let error = isBeingCreated || catalog != nil ? nil : state.error
        creatingRow.isHidden = !isBeingCreated
        unavailableRow.isHidden = error == nil
        unavailableRow.toolTip = error
        loadingRow.isHidden = isBeingCreated || catalog != nil || error != nil
        showCatalog(catalog, of: machine)
        showButtons(catalog, isStopped: library.state(of: machine.path) == .stopped)
    }

    private func showCatalog(_ catalog: VPhoneLaunchpadPatchCatalog?, of machine: VPhoneLaunchpadMachine) {
        presetRow.isHidden = catalog == nil
        overridesRow.isHidden = catalog == nil
        let pending = catalog?.installed == true ? catalog?.pendingPatches : nil
        pendingRow.isHidden = pending == nil
        // The kernelcache has its own button below; only the restore-only
        // patches need this spelled-out dead end.
        restoreRow.isHidden = pending == nil || catalog?.pendingRestorePatches ?? 0 == 0
        guard let catalog else { return }
        presetRow.value = catalog.preset(catalog.activePreset)?.displayTitle ?? catalog.activePreset
        overridesRow.value = catalog.overrideCount == 0
            ? String(localized: "None")
            : String(localized: "\(catalog.overrideCount) changed from the preset")
        overridesRow.help = overridesHelp(catalog)
        if let pending {
            pendingValue.show(
                pending == 0
                    ? String(localized: "None")
                    : AttributedString(localized: "^[\(pending) patch](inflect: true)").plainText,
                isWarning: pending > 0,
                help: pendingHelp(catalog, pending: pending, of: machine),
            )
            restoreLabel.showCode(AttributedString(localized: "Boot chain: ^[\(catalog.pendingRestorePatches) patch](inflect: true) (TXM, device tree, LLB) not applied; only a restore applies them, which erases the data. Run `vphone-cli fw patches \(machine.name)` for each."))
        }
    }

    private func showButtons(_ catalog: VPhoneLaunchpadPatchCatalog?, isStopped: Bool) {
        let isInstalled = catalog?.installed == true
        kernelButton.isHidden = !(isInstalled && catalog?.pendingKernelPatches ?? 0 > 0)
        kernelButton.isEnabled = isStopped
        kernelButton.toolTip = isStopped
            ? String(localized: "Swaps the Preboot kernelcache for the one this machine's patches resolve to, keeping the data (no restore).")
            : String(localized: "Stop the machine to update its kernel.")
        guestButton.isHidden = !(isInstalled && catalog?.pendingGuestPatches ?? 0 > 0)
        guestButton.isEnabled = isStopped
        guestButton.toolTip = isStopped
            ? String(localized: "Updates the guest environment, which turns guest patches on or off to match this machine’s choice.")
            : String(localized: "Stop the machine to apply its patch choice to the guest.")
        viewButton.isHidden = catalog == nil
    }

    private func pendingHelp(
        _ catalog: VPhoneLaunchpadPatchCatalog,
        pending: Int,
        of machine: VPhoneLaunchpadMachine,
    ) -> String {
        guard pending > 0 else {
            return String(localized: "The guest has every patch this machine is set to.")
        }
        var lines: [String] = []
        if catalog.pendingGuestPatches > 0 {
            lines.append(AttributedString(localized: "^[\(catalog.pendingGuestPatches) guest patch](inflect: true) to apply with Apply to Guest.").plainText)
        }
        if catalog.pendingKernelPatches > 0 {
            lines.append(AttributedString(localized: "^[\(catalog.pendingKernelPatches) kernel patch](inflect: true) to apply with Update Kernel (keeps the data).").plainText)
        }
        if catalog.pendingRestorePatches > 0 {
            lines.append(AttributedString(localized: "^[\(catalog.pendingRestorePatches) boot chain patch](inflect: true) that only a restore applies.").plainText)
        }
        lines.append(String(localized: "vphone-cli fw patches \(machine.name) lists each one."))
        return lines.joined(separator: "\n")
    }

    private func overridesHelp(_ catalog: VPhoneLaunchpadPatchCatalog) -> String {
        var lines: [String] = []
        if !catalog.blockedPatches.isEmpty {
            lines.append(String(localized: "Off: \(catalog.blockedPatches.joined(separator: ", "))"))
        }
        if !catalog.allowedPatches.isEmpty {
            lines.append(String(localized: "On: \(catalog.allowedPatches.joined(separator: ", "))"))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Actions

    /// Brings the guest in line with the choice, then reads it again.
    private func update(_ work: @escaping (VPhoneLaunchpadMachineLibrary, VPhoneLaunchpadMachinePath) async -> Void) {
        let path = inspector.machine.path
        Task { [library, state] in
            await work(library, path)
            state.revision += 1
        }
    }

    private func showPatches() {
        guard let catalog = state.catalog else { return }
        let path = inspector.machine.path
        window?.present(VPhoneLaunchpadPatchSettingsController(
            model: model,
            initial: catalog.selection,
            bundleVersion: library.bundleVersion(for: path),
            machine: path,
            isReadOnly: true,
        ) { _ in })
    }

    // MARK: - Reading

    private var readKey: ReadKey {
        let path = inspector.machine.path
        return ReadKey(
            machine: path,
            bundle: library.bundleVersion(for: path),
            state: library.state(of: path),
            revision: state.revision,
        )
    }

    /// The patches are read while the inspector is on screen, whichever of its
    /// pages shows, so the page is filled when it is chosen.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            read?.cancel()
            read = nil
        } else {
            startReading()
        }
    }

    private func startReading() {
        guard window != nil else { return }
        read?.cancel()
        read = Task { [weak self] in await self?.readPatches() }
    }

    private func readPatches() async {
        let path = inspector.machine.path
        if state.machine != path {
            state.catalog = nil
            state.error = nil
            state.machine = path
        }
        guard library.creation(for: path)?.isRunning != true else { return }
        do {
            let catalog = try await VPhoneLaunchpadPatchCatalog.read(
                using: library.commandLine(for: path),
                machine: path,
                preset: nil,
            )
            guard path == inspector.machine.path else { return }
            state.catalog = catalog
            state.error = nil
        } catch is CancellationError {
            return
        } catch {
            guard path == inspector.machine.path else { return }
            state.catalog = nil
            state.error = VPhoneLaunchpadError.message(for: error)
        }
    }
}

// MARK: - Code in text

private extension VPhoneLabel {
    /// Shows text whose `code` runs are set in the fixed-width font.
    func showCode(_ text: AttributedString) {
        let style = style
        let shown = NSMutableAttributedString()
        for run in text.runs {
            let isCode = run.inlinePresentationIntent?.contains(.code) == true
            shown.append(NSAttributedString(string: String(text[run.range].characters), attributes: [
                .font: isCode
                    ? NSFont.monospacedSystemFont(ofSize: style.font.pointSize, weight: .regular)
                    : style.font,
                .foregroundColor: style.color,
            ]))
        }
        if attributedStringValue != shown {
            attributedStringValue = shown
        }
    }
}
