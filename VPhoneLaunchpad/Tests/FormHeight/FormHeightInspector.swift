import AppKit
import VPhoneInterfaceKit

extension FormHeightRun {
    // MARK: - State row

    /// The longest name of an operation beside an hour of it and the button,
    /// in the width the inspector has for a row: it may not be cut.
    func stateRow() async {
        let rows = [VPhoneLaunchpadMaintenanceRun.Kind.installCustomFirmware, .updateGuestEnvironment, .updateKernel].map { kind in
            let row = VPhoneLaunchpadMachineStateRow()
            row.show(.busy(kind.activity), operationStartedAt: Date(timeIntervalSinceNow: -3723)) {}
            return row
        } + VPhoneLaunchpadCreationStep.allCases.map { step in
            let row = VPhoneLaunchpadMachineStateRow()
            row.show(.busy(step.activity), progress: step == .prepare ? 1 : nil) {}
            return row
        }
        let section = VPhoneFormSection(rows.map(\.row))
        await form("state-row", size: NSSize(width: 360, height: 1000), { Self.controller(VPhoneFormView([section])) }) { stage in
            await stage.check("busy", dark: true)
            for row in rows {
                let label = row.row.titleLabel
                if label.alignmentRect(forFrame: label.frame).width < label.intrinsicContentSize.width {
                    failures.append("state-row: “\(label.text)” is cut")
                }
            }
        }
        withExtendedLifetime(rows) {}
    }

    // MARK: - Inspector

    func inspector(_ creation: VPhoneLaunchpadCreationPipeline) async {
        let lab = library.machines.first { $0.path == Preview.labMachine }!
        let research = library.machines.first { $0.name == "research-01" }!
        let new = library.machines.first { $0.name == "ios27-rc" }!
        let view = VPhoneLaunchpadMachineInspectorView(model: model, machine: lab) { _ in }
        await form("inspector", size: NSSize(width: 360, height: 720), { Self.controller(view) }) { stage in
            for (page, title) in ["general", "hardware", "patches"].enumerated() {
                stage.part = title
                @MainActor func choose(_ index: Int) {
                    let segments = Self.first(NSSegmentedControl.self, in: view)!
                    segments.selectedSegment = index
                    segments.sendAction(segments.action, to: segments.target)
                }
                choose(page)
                view.machine = lab
                await stage.check("stopped", dark: true)
                view.machine = research
                await stage.check("running", dark: page == 0)
                for (name, state) in [
                    ("connecting", VPhoneLaunchpadUSBConnections.State.connecting), ("connected", .connected),
                    ("not-connected", .disconnected), ("needs-bundle", .unsupported),
                ] {
                    model.usb.applyPreview([research.path: state])
                    await stage.check(name)
                }
                model.usb.applyPreview()
                view.machine = lab
                let update = Self.maintain(library, lab.path)
                await update.say(FormStage.consoleLine)
                await stage.check("updating", wait: 1300, dark: true)
                await update.say("  warning: something small")
                await update.end(0)
                await stage.check("updated-warning")
                let failing = Self.maintain(library, lab.path)
                await failing.say(FormStage.consoleLine)
                await failing.end(1)
                await stage.check("update-failed", dark: true)
                view.machine = new
                await stage.check("creating")
                creation.applyPreview(.downloading(0.42))
                await stage.check("downloading")
                creation.applyPreview(.failed)
                await stage.check("creation-failed")
                creation.applyPreview(.builtTemplate)
                await stage.check("created")
                creation.applyPreview(.restoring)
            }
        }
    }

    /// A maintenance run that goes on until it is told to end.
    static func maintain(_ library: VPhoneLaunchpadMachineLibrary, _ machine: VPhoneLaunchpadMachinePath) -> FormMaintenance {
        FormMaintenance(library, machine)
    }
}

final class FormMaintenance {
    private var onLine: (@Sendable (String) -> Void)?
    private var ending: CheckedContinuation<Int32, Never>?

    init(_ library: VPhoneLaunchpadMachineLibrary, _ machine: VPhoneLaunchpadMachinePath) {
        let run = VPhoneLaunchpadMaintenanceRun(kind: .updateGuestEnvironment, machine: machine)
        Task {
            _ = try? await library.runMaintenance(run) { onLine in
                self.onLine = onLine
                return await withCheckedContinuation { self.ending = $0 }
            }
        }
    }

    func say(_ line: String) async {
        try? await Task.sleep(for: .milliseconds(100))
        onLine?(line)
    }

    func end(_ status: Int32) async {
        try? await Task.sleep(for: .milliseconds(100))
        ending?.resume(returning: status)
        ending = nil
    }
}
