import AppKit
import VPhoneCoreKit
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
                if page == 0 {
                    library.setPhysRWEnabled(true, for: lab.path)
                    await stage.check("stopped-phyrw-on", dark: true)
                    let version = library.bundleVersion(for: lab.path)!
                    model.bundles.applyPreview(launchFeatureSupport: [version: false])
                    await stage.check("stopped-phyrw-unsupported")
                    expectToolTip(String(localized: "Needs a Newer Core Bundle"), on: String(localized: "Physical Memory Access"), in: stage)
                    model.bundles.applyPreview(launchFeatureSupport: Dictionary(uniqueKeysWithValues: model.bundles.installed.map { ($0.version, true) }))
                    library.setPhysRWEnabled(false, for: lab.path)
                }
                view.machine = research
                await stage.check("running", dark: page == 0)
                if page == 0 {
                    library.applyPreview(activePhysRW: [research.path: true])
                    await stage.check("running-phyrw-on", dark: true)
                    library.applyPreview(activePhysRW: [:])
                    await stage.check("running-phyrw-unknown")
                    expectToolTip(
                        String(localized: "Unable to determine whether Physical Memory Access is enabled for this running machine."),
                        on: String(localized: "Physical Memory Access"),
                        in: stage,
                    )
                    library.applyPreview(activePhysRW: [research.path: false])
                    library.applyPreview(ramdiskSessions: [
                        research.path: VPhoneSSHRamdiskSession(
                            pid: 4101,
                            sshPort: 2222,
                            sshIdentityPath: "~/.vphone/ssh/id_ed25519",
                            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                        ),
                    ])
                    await stage.check("running-ramdisk", dark: true)
                    library.applyPreview(ramdiskSessions: [:])
                }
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
                view.machine = lab
                await bindings(stage, lab.path)
                await networks(stage, view)
                await patches(stage, view, research, lab)
            }
            await outcomes(stage, view, creation, new)
        }
    }

    /// A Core Bundle that is gone, and a guest environment that is behind.
    private func bindings(_ stage: FormStage, _ machine: VPhoneLaunchpadMachinePath) async {
        let current = library.bindings[machine]!
        library.applyPreview(.init(bundle: "0.9.0", bootChain: "0.9.0", guestEnvironment: "0.9.0"), of: machine)
        await stage.check("damaged", dark: true)
        stage.expect(VPhoneLaunchpadMachineStateView.damagedHelp)
        expectToolTip(VPhoneLaunchpadMachineStateView.damagedHelp, on: String(localized: "Damaged"), in: stage)
        let state = VPhoneLaunchpadMachineStateView()
        for (shown, isDamaged, help) in [
            (VPhoneLaunchpadMachineLibrary.RunState.stopped, true, VPhoneLaunchpadMachineStateView.damagedHelp),
            (.stopped, false, nil), (.running, true, nil),
        ] {
            state.show(shown, isDamaged: isDamaged)
            if state.toolTip != help {
                failures.append("table: \(shown)\(isDamaged ? ", damaged," : "") explains itself as “\(state.toolTip ?? "")”")
            }
        }
        library.applyPreview(.init(bundle: current.bundle, bootChain: "0.9.0", guestEnvironment: "3.3.0-local.1a2b3c4d"), of: machine)
        await stage.check("environment-behind")
        // Cut in the row, so its help begins with it.
        expectToolTip("3.3.0-local.1a2b3c4d", on: "3.3.0-local.1a2b3c4d", in: stage)
        library.applyPreview(current, of: machine)
    }

    /// What the pointer over a text says begins with this.
    private func expectToolTip(_ help: String, on text: String, in stage: FormStage) {
        let labels = Self.all(NSTextField.self, in: stage.controller.view).filter { $0.stringValue == text && !$0.isHiddenOrHasHiddenAncestor }
        let helps = labels.compactMap { label in
            sequence(first: label as NSView, next: \.superview).lazy.compactMap(\.toolTip).first
        }
        // The hardware page and the patches page have neither.
        if stage.part == "general", !helps.contains(where: { $0.hasPrefix(help) }) {
            failures.append("inspector: “\(text)” explains itself as \(helps), not as “\(help)”")
        }
    }

    /// An address set by hand, and one and many port forwards.
    private func networks(_ stage: FormStage, _ view: VPhoneLaunchpadMachineInspectorView) async {
        let machine = view.machine
        for forwards in [1, 6] {
            let network: [String: Any] = [
                "mode": "tunnel", "macAddress": "5a:94:ef:12:30:03", "localHostName": "frida-lab",
                "ipv4": ["address": "192.168.127.42", "prefixLength": 24, "router": "192.168.127.1", "dns": ["1.1.1.1"]],
                "portForwards": (0 ..< forwards).map { ["protocol": "tcp", "hostPort": 2222 + $0, "guestPort": 22] },
            ]
            view.machine = Self.machine(machine, network: network)
            await stage.check("\(forwards)-forwards")
        }
        view.machine = machine
    }

    /// The preview's machine with another network.
    private static func machine(_ machine: VPhoneLaunchpadMachine, network: [String: Any]) -> VPhoneLaunchpadMachine {
        let fields: [String: Any] = [
            "name": machine.name, "cpuCount": machine.cpuCount, "memoryMB": machine.memoryMB,
            "diskSizeBytes": machine.diskSizeBytes, "network": network, "template": "2246f982776c",
        ]
        var changed = try! JSONDecoder().decode(VPhoneLaunchpadMachine.self, from: JSONSerialization.data(withJSONObject: fields))
        changed.libraryRoot = machine.libraryRoot
        return changed
    }

    private func patches(
        _ stage: FormStage,
        _ view: VPhoneLaunchpadMachineInspectorView,
        _ first: VPhoneLaunchpadMachine,
        _ second: VPhoneLaunchpadMachine,
    ) async {
        Preview.patchReading = .loading
        view.machine = first
        await stage.check("patches-loading")
        Preview.patchReading = .failed(String(repeating: "Unable to read the patches of this machine. ", count: 6))
        view.machine = second
        await stage.check("patches-failed")
        Preview.patchReading = .done
        view.machine = first
        await stage.check("patches-read")
        view.machine = second
    }

    /// What the line says after one operation and another.
    private func outcomes(
        _ stage: FormStage,
        _ view: VPhoneLaunchpadMachineInspectorView,
        _ templated: VPhoneLaunchpadCreationPipeline,
        _ machine: VPhoneLaunchpadMachine,
    ) async {
        stage.part = "outcome"
        // Without a template: with one, its firmware is installed in the
        // temporary machine, which no repair of this one reaches.
        var options = Preview.creationOptions
        options.usesTemplate = false
        let creation = VPhoneLaunchpadCreationPipeline(options: options, bundles: model.bundles, helper: model.helper, library: library)
        library.applyPreview(creation: creation)
        let logs = [String(localized: "Show Maintenance Log"), String(localized: "Show Creation Steps")]
        view.machine = machine
        expectLogs(of: machine, [logs[1]], among: logs)

        // Its firmware is missing, which installing the custom one cannot mend.
        creation.applyPreview(.failed)
        await Self.maintain(library, machine.path, .installCustomFirmware).end(0)
        await stage.check("creation-failed")
        stage.expect(creation.failure!.reason)
        expectLogs(of: machine, logs, among: logs)

        creation.applyPreview(.installFailed)
        let failure = creation.failure!.reason
        await Self.maintain(library, machine.path, .updateKernel).end(0)
        await stage.check("other-maintenance")
        stage.expect(failure)

        let cancelled = Self.maintain(library, machine.path, .installCustomFirmware)
        await cancelled.end(throwing: CancellationError())
        await stage.check("repair-cancelled")
        stage.expect(failure)

        let failed = Self.maintain(library, machine.path, .installCustomFirmware)
        await failed.end(1)
        await stage.check("repair-failed")
        stage.expect(failure, shown: false)

        let repair = Self.maintain(library, machine.path, .installCustomFirmware)
        await stage.check("repairing")
        stage.expect(failure, shown: false)
        await repair.end(0)
        await stage.check("repaired")
        stage.expect(failure, shown: false)
        let outcome = library.maintenance[machine.path]!.outcome
        stage.expect(outcome)

        let update = Self.maintain(library, machine.path)
        await update.end(throwing: CancellationError())
        await stage.check("update-cancelled")
        stage.expect(outcome)

        // Another run in its place does not bring the failure back.
        await Self.maintain(library, machine.path, .updateKernel).end(0)
        await stage.check("kernel-updated")
        stage.expect(failure, shown: false)

        let failing = Self.maintain(library, machine.path)
        let long = String(repeating: "The guest environment could not be written. ", count: 6)
        await failing.end(throwing: VPhoneLaunchpadError(long))
        await stage.check("update-failed-long")
        stage.expect(VPhoneFormWording.details)
        library.applyPreview(creation: templated)
    }

    /// Which of these items the Logs menu of a machine offers.
    private func expectLogs(of machine: VPhoneLaunchpadMachine, _ offered: [String], among titles: [String]) {
        let items = VPhoneLaunchpadMachineActions.items(model: model, machines: [machine]).flatMap { $0.submenu?.items ?? [] }
        for title in titles where items.contains(where: { $0.title == title && $0.isEnabled }) != offered.contains(title) {
            failures.append("Logs: “\(title)” is \(offered.contains(title) ? "off" : "on") for \(machine.name)")
        }
    }

    /// A maintenance run that goes on until it is told to end.
    static func maintain(
        _ library: VPhoneLaunchpadMachineLibrary,
        _ machine: VPhoneLaunchpadMachinePath,
        _ kind: VPhoneLaunchpadMaintenanceRun.Kind = .updateGuestEnvironment,
    ) -> FormMaintenance {
        FormMaintenance(library, machine, kind)
    }
}

final class FormMaintenance {
    private var onLine: (@Sendable (String) -> Void)?
    private var ending: CheckedContinuation<Int32, any Error>?

    init(
        _ library: VPhoneLaunchpadMachineLibrary,
        _ machine: VPhoneLaunchpadMachinePath,
        _ kind: VPhoneLaunchpadMaintenanceRun.Kind,
    ) {
        let run = VPhoneLaunchpadMaintenanceRun(kind: kind, machine: machine)
        Task {
            _ = try? await library.runMaintenance(run) { onLine in
                self.onLine = onLine
                return try await withCheckedThrowingContinuation { self.ending = $0 }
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

    func end(throwing error: any Error) async {
        try? await Task.sleep(for: .milliseconds(100))
        ending?.resume(throwing: error)
        ending = nil
    }
}
