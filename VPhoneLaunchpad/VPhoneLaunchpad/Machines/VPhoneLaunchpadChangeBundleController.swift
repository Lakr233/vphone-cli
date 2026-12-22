import AppKit
import VPhoneInterfaceKit

// MARK: - Change Core Bundle

/// Binds one or more machines to another installed Core Bundle. The host
/// programs follow at the next start; the guest environment can be updated
/// now on stopped machines. The boot chain stays as created.
final class VPhoneLaunchpadChangeBundleController: VPhoneSheetController {
    private let model: VPhoneLaunchpadModel
    private let machines: [VPhoneLaunchpadMachine]
    private var version: String

    init(model: VPhoneLaunchpadModel, machines: [VPhoneLaunchpadMachine]) {
        self.model = model
        self.machines = machines
        // The machines' own version when they share one, else the default.
        let current = Set(machines.map { model.machines.bundleVersion(for: $0.path) })
        let versions = model.bundles.selectableVersions
        if current.count == 1, let shared = current.first ?? nil, versions.contains(shared) {
            version = shared
        } else {
            version = model.bundles.defaultVersion.flatMap { versions.contains($0) ? $0 : nil } ?? versions.first ?? ""
        }
        super.init(
            title: machines.count == 1
                ? String(localized: "Change Core Bundle of \(machines[0].name)")
                : String(localized: "Change Core Bundle of \(machines.count) Machines"),
            width: VPhoneLaunchpadSheetSize.width,
        )
    }

    private var library: VPhoneLaunchpadMachineLibrary {
        model.machines
    }

    private lazy var currentRows = machines.map { VPhoneFormRow.value($0.name) }

    private lazy var versionPopUp = VPhonePopUp<String> { [weak self] version in
        self?.version = version
        self?.updateApply()
    }

    private lazy var environmentSwitch = VPhoneSwitch(isOn: true) { [weak self] _ in self?.updateApply() }

    private lazy var applyButton = VPhoneButton(String(localized: "Apply")) { [weak self] in self?.apply() }.asDefault()

    override func viewDidLoad() {
        super.viewDidLoad()
        let bundle = String(localized: "Core Bundle")
        versionPopUp.setAccessibilityLabel(bundle)
        let form = VPhoneFormView([
            VPhoneFormSection(String(localized: "Current"), currentRows),
            VPhoneFormSection(
                [
                    VPhoneFormRow(bundle, versionPopUp),
                    VPhoneFormRow.toggle(String(localized: "Update guest environment"), environmentSwitch),
                ],
                footer: String(localized: "Host programs change at the next start. The guest environment is updated now on stopped machines; running machines keep theirs until it is updated later. Guest patches follow each machine’s patch choice when its guest environment is updated. The boot chain stays as it was built."),
            ),
        ])
        install(
            content: form.fittingContent(limit: VPhoneLaunchpadSheetSize.maximum - VPhoneLaunchpadSheetSize.chrome),
            actions: [
                VPhoneButton(String(localized: "Cancel")) { [weak self] in self?.dismissSheet() }.asCancel(),
                applyButton,
            ],
        )
        observe { controller in
            for (machine, row) in zip(controller.machines, controller.currentRows) {
                row.value = controller.library.bundleVersion(for: machine.path) ?? "—"
            }
        }
        observe { $0.updateVersions() }
        observe { $0.updateApply() }
    }

    private func updateVersions() {
        let defaultVersion = model.bundles.defaultVersion
        versionPopUp.setOptions(model.bundles.selectableVersions.map { version in
            (version, version == defaultVersion ? String(localized: "\(version) (Default)") : version)
        })
        versionPopUp.selected = version
    }

    /// Nothing to do when every machine already runs with `version` and
    /// its guest environment is left alone.
    private func updateApply() {
        // Asked first, whatever the switch says, so that a new binding is seen.
        let rebinds = machines.contains { library.bundleVersion(for: $0.path) != version }
        applyButton.isEnabled = !version.isEmpty && (environmentSwitch.isOn || rebinds)
    }

    private func apply() {
        // setBundle leaves out machines with no guest environment to update.
        let version = version
        let library = library
        let paths = machines.map(\.path)
        let updatesEnvironment = environmentSwitch.isOn
        Task {
            await library.setBundle(version, for: paths, updateEnvironment: updatesEnvironment)
        }
        dismissSheet()
    }
}
