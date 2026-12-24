import AppKit
import Observation
import VPhoneInterfaceKit

/// The machine's patches: the preset, how many boxes differ from it, and for
/// each part of the machine whether its patches are in place, which the
/// machine's bundle reports. View opens the patch editor on this machine. The
/// guest and the kernel can be brought in line here. For the boot chain,
/// `vphone-cli fw patches` names the step.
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

    private lazy var section = VPhoneFormSection(
        String(localized: "Patches"),
        footerLines: 2,
        [presetRow, overridesRow, guestRow, kernelRow, bootChainRow],
    )

    // A created machine's patches are shown, not changed.
    private lazy var presetRow = VPhoneFormRow(
        String(localized: "Preset"),
        VPhoneStackView.horizontal([presetLabel, viewButton]),
    )
    private let presetLabel = VPhoneLabel("", .secondary, truncation: .byTruncatingMiddle, selectable: true)
    private lazy var viewButton = VPhoneButton(String(localized: "View…")) { [weak self] in self?.showPatches() }.small()
    private let overridesRow = VPhoneFormRow.value(String(localized: "Overrides"))

    private let guestValue = VPhoneLaunchpadWarningValueView()
    private lazy var guestButton = VPhoneButton(String(localized: "Apply to Guest")) { [weak self] in
        self?.update { await $0.updateGuestEnvironment($1) }
    }.small()
    private lazy var guestRow = VPhoneFormRow(
        String(localized: "Guest"),
        VPhoneStackView.horizontal([guestValue, guestButton]),
    )

    private let kernelValue = VPhoneLaunchpadWarningValueView()
    private lazy var kernelButton = VPhoneButton(String(localized: "Update Kernel")) { [weak self] in
        self?.update { await $0.updateKernel($1) }
    }.small()
    private lazy var kernelRow = VPhoneFormRow(
        String(localized: "Kernel"),
        VPhoneStackView.horizontal([kernelValue, kernelButton]),
    )

    private let bootChainValue = VPhoneLaunchpadWarningValueView()
    private lazy var bootChainRow = VPhoneFormRow(String(localized: "Boot Chain"), bootChainValue)

    init(model: VPhoneLaunchpadModel, inspector: VPhoneLaunchpadMachineInspectorView.State) {
        self.model = model
        self.inspector = inspector
        super.init(frame: .zero)
        embed(section)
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
        let placeholder = !isBeingCreated && error == nil ? String(localized: "Loading…") : String(localized: "Unavailable")
        showChoice(catalog, else: placeholder)
        showParts(catalog, of: machine, else: placeholder)
        section.message = if let error {
            VPhoneFormMessage.failure(output: error)
        } else if isBeingCreated {
            VPhoneFormMessage(String(localized: "Available once the machine is created."))
        } else if let catalog, catalog.installed == true, catalog.needsRestore {
            VPhoneFormMessage(String(localized: "Launchpad cannot apply some of these patches. vphone-cli fw patches shows how to, and whether the data is kept."))
        } else {
            nil
        }
    }

    private func showChoice(_ catalog: VPhoneLaunchpadPatchCatalog?, else placeholder: String) {
        presetRow.isEnabled = catalog != nil
        overridesRow.isEnabled = catalog != nil
        guard let catalog else {
            presetLabel.text = placeholder
            overridesRow.value = placeholder
            overridesRow.help = nil
            return
        }
        presetLabel.text = catalog.preset(catalog.activePreset)?.displayTitle ?? catalog.activePreset
        overridesRow.value = catalog.overrideCount == 0
            ? String(localized: "None")
            : String(localized: "\(catalog.overrideCount) changed from the preset")
        overridesRow.help = overridesHelp(catalog)
    }

    private func showParts(
        _ catalog: VPhoneLaunchpadPatchCatalog?,
        of machine: VPhoneLaunchpadMachine,
        else placeholder: String,
    ) {
        // Nil from a bundle that does not compare a machine's records, and for
        // a machine whose install did not finish.
        let report = catalog?.installed == true && catalog?.pendingPatches != nil ? catalog : nil
        let placeholder = catalog == nil ? placeholder : String(localized: "Unknown")
        let isStopped = library.state(of: machine.path) == .stopped
        // The editor shows the choice, not what the machine has.
        let help = String(localized: "vphone-cli fw patches \(machine.name) lists each one.")
        let guest = report?.pendingPatches(in: .guest)
        show(guest, else: placeholder, in: guestValue, guestRow, help: help)
        guestButton.isEnabled = isStopped && guest ?? 0 > 0
        guestButton.toolTip = isStopped
            ? String(localized: "Updates the guest environment, which turns guest patches on or off to match this machine’s choice.")
            : String(localized: "Stop the machine to apply its patch choice to the guest.")
        let kernel = report?.pendingPatches(in: .kernel)
        let isUpdatable = report?.updatableKernelPatches ?? 0 > 0
        show(kernel, else: placeholder, in: kernelValue, kernelRow, help: help)
        kernelButton.isEnabled = isStopped && isUpdatable
        kernelButton.toolTip = if kernel ?? 0 > 0, !isUpdatable {
            String(localized: "Some of these patches are applied only by a restore, which erases the data.")
        } else if isStopped {
            String(localized: "Swaps the Preboot kernelcache for the one this machine's patches resolve to, keeping the data (no restore).")
        } else {
            String(localized: "Stop the machine to update its kernel.")
        }
        show(report?.pendingPatches(in: .bootChain), else: placeholder, in: bootChainValue, bootChainRow, help: help)
    }

    /// - Parameter pending: how many patches of this part are not as chosen;
    ///   nil when nothing says.
    private func show(
        _ pending: Int?,
        else placeholder: String,
        in value: VPhoneLaunchpadWarningValueView,
        _ row: VPhoneFormRow,
        help: String,
    ) {
        row.isEnabled = pending != nil
        let text = switch pending {
        case nil: placeholder
        case 0: String(localized: "Applied")
        case let count?: String(localized: "\(count) Not Applied")
        }
        value.show(text, isWarning: pending ?? 0 > 0, help: pending ?? 0 > 0 ? help : nil)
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
