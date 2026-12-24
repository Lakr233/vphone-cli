import Darwin
import Foundation
import Observation
import os
import VPhoneCoreKit

/// `vm create`, one command at a time.
///
/// `vphone-cli vm create` runs the same stages in one process and asks for
/// sudo partway through, which a GUI cannot answer. Running the stages here
/// keeps every step visible and retryable, and keeps root to the one step
/// that needs it: `cfw install`, run by the helper (or, for the Minimal preset,
/// which customises the system before the restore, `fw patch`). The waits mirror
/// VPhoneVirtualMachineCreator: the device identity file, 90 recovery probes,
/// up to 30 seconds for the post-restore panic, 5 seconds before CFW, and a
/// fixed number of poll attempts for vphoned to answer on first boot.
///
/// By default the machine is cloned from a template (`VPhoneLaunchpadCreationPlan`
/// lists the steps). A template that is missing is built first in a
/// temporary machine of the same library, by the same restore steps, then
/// `vm template trim`, `vm template setup` and `vm template adopt`. The
/// helper's root surface stays `cfw install`: it runs on that temporary
/// machine before it is adopted, and the trim, the setup boot and the adopt
/// run as the user. The setup boot's guest process, `vphone-hv`, is started
/// by `vphone-cli`, a child of Launchpad like the DFU boot, not through the
/// launcher, so it is Launchpad's responsibility while it runs, headless.
///
/// The template is built with the boot-chain patch overrides only. Guest
/// patch overrides are recorded on the clone with `fw set-patches` and
/// written by `cfw update-environment`, through the helper like `cfw
/// install`, before its first boot.
@MainActor
@Observable
final class VPhoneLaunchpadCreationPipeline {
    typealias Step = VPhoneLaunchpadCreationStep

    struct Options: Sendable {
        var name: String
        /// The canonical library the machine is created in.
        var libraryRoot: String
        /// The installed Core Bundle every step runs with. The machine is
        /// bound to it once `vm new` has made its folder.
        var bundleVersion: String
        var iphoneSource: String
        var cloudOSSource: String
        /// The model `fw prepare --device` picks from an IPSW that covers
        /// several, such as the 13-inch iPad; nil takes the first.
        var device: String?
        var cpuCount: Int
        var memoryMB: Int
        var diskSizeGB: Int
        var network: String
        /// The preset and per-patch overrides the boot chain is built with.
        var patches: VPhoneLaunchpadPatchSelection
        /// The overrides of `patches` the guest half of an install writes,
        /// as the bundle's catalog places them.
        var guestPatches: Set<String> = []
        var keepArtifacts: Bool
        /// Clone the machine from a template (built first when missing).
        /// Off restores the machine on its own, with SEP and Data volume keys
        /// of its own.
        var usesTemplate = true
        var slimming = VPhoneLaunchpadSlimming()
        /// The Irisin bootstrap and its first packages, installed in the
        /// machine after its first boot. Already resolved against the preset
        /// and the device (``VPhoneLaunchpadBootstrapChoice/resolved(presetAllows:device:)``).
        var installsBootstrap = false
        var installsBootstrapPackages = false
        /// The Irisin layout, as the device allows it
        /// (``VPhoneLaunchpadBootstrapChoice/layout(device:)``).
        var bootstrapLayout = "roothide"

        var machine: VPhoneLaunchpadMachinePath {
            VPhoneLaunchpadMachinePath(libraryRoot: libraryRoot, name: name)
        }

        /// For `fw set-patches` on a machine that already keeps the preset
        /// (``VPhoneLaunchpadPatchSelection/machinePresetArguments``).
        var patchOverrides: VPhoneLaunchpadPatchOverrides {
            VPhoneLaunchpadPatchOverrides(
                preset: patches.preset,
                blocked: patches.blocked,
                allowed: patches.allowed,
                guestPatches: guestPatches,
            )
        }

        /// The template key's options: the boot-chain overrides only.
        var templateRequest: VPhoneLaunchpadTemplateCommands.Request {
            VPhoneLaunchpadTemplateCommands.Request(
                iphoneSource: iphoneSource,
                cloudOSSource: cloudOSSource,
                device: device,
                preset: patches.presetArgument,
                blocked: patchOverrides.bootChainBlocked,
                allowed: patchOverrides.bootChainAllowed,
                diskSizeGB: diskSizeGB,
                slimming: slimming,
            )
        }
    }

    let options: Options
    private(set) var plan: VPhoneLaunchpadCreationPlan
    private(set) var statuses: [Step: VPhoneLaunchpadStatus] = [:]
    private(set) var durations: [Step: TimeInterval] = [:]
    private(set) var current: Step?
    /// How far the IPSW `fw prepare` is downloading has come, while one is
    /// downloading. Each of the two IPSWs counts from zero; a cached one and
    /// a Core Bundle that reports no progress leave it nil.
    private(set) var downloadFraction: Double?
    /// The template the machine is cloned from, once found or adopted.
    private(set) var template: VPhoneLaunchpadTemplate?
    private(set) var templateID: String?
    /// The id Find Template computed for these options, which the adopt
    /// must save the build under.
    private(set) var expectedTemplateID: String?
    /// True when an unupgradably stale template already occupies the key and
    /// should be atomically swapped via `adopt --replace-stale` once the new
    /// build finishes.
    private var replacesStaleTemplate = false
    /// True when this creation built the template it cloned from, rather
    /// than finding one.
    private(set) var builtTemplate = false
    /// The creation log. The sheet shows it in a terminal; the model keeps
    /// only the last few lines, for error details.
    private let log: VPhoneLaunchpadLogWriter
    /// Why it stopped, also when the user stopped it.
    private(set) var failure: VPhoneLaunchpadError?
    private(set) var wasCancelled = false
    /// It stopped before a machine was on the disk, so no list has one to come
    /// back to.
    private(set) var leftNoMachine = false
    /// What the failed step did not do has been done since.
    private(set) var isRepaired = false
    private var endedAt: Date?
    private var startedFrom: Step?
    private(set) var isRunning = false

    private let bundles: VPhoneLaunchpadCoreBundle
    private let helper: VPhoneLaunchpadHelperClient
    private weak var library: VPhoneLaunchpadMachineLibrary?
    private var task: Task<Void, Never>?
    private var dfu: VPhoneLaunchpadChildProcess?
    private var dfuPanicked = false

    init(
        options: Options,
        bundles: VPhoneLaunchpadCoreBundle,
        helper: VPhoneLaunchpadHelperClient,
        library: VPhoneLaunchpadMachineLibrary,
    ) {
        self.options = options
        plan = VPhoneLaunchpadCreationPlan(
            name: options.name,
            buildName: options.usesTemplate ? VPhoneLaunchpadCreationPlan.newBuildName() : nil,
            slimming: options.slimming,
            appliesGuestPatches: options.usesTemplate && options.patchOverrides.hasGuestOverrides,
            installsBootstrap: options.installsBootstrap,
            installsBootstrapPackages: options.installsBootstrapPackages,
        )
        self.bundles = bundles
        self.helper = helper
        self.library = library
        log = VPhoneLaunchpadLogWriter(url: VPhoneLaunchpadMachineLibrary.consoleLog(options.machine, suffix: "-create"))
    }

    var logFile: URL {
        log.url
    }

    func flushLog() async -> Bool {
        await log.flush()
    }

    /// The machine asked for.
    var machine: VPhoneLaunchpadMachinePath {
        options.machine
    }

    /// The temporary machine a template is built in, while this creation
    /// may build one.
    var buildMachine: VPhoneLaunchpadMachinePath? {
        plan.buildName.map { VPhoneLaunchpadMachinePath(libraryRoot: options.libraryRoot, name: $0) }
    }

    var steps: [Step] {
        plan.steps
    }

    var isFinished: Bool {
        statuses[steps.last ?? .firstBoot] == .passed
    }

    /// When and how it ended; nil while it runs, and once a failure is repaired.
    var end: VPhoneLaunchpadOperationEnd? {
        guard !isRunning, !isRepaired, let endedAt else { return nil }
        return VPhoneLaunchpadOperationEnd(
            date: endedAt,
            result: wasCancelled ? .cancelled : failure == nil ? .succeeded : .failed,
        )
    }

    func status(_ step: Step) -> VPhoneLaunchpadStatus {
        statuses[step] ?? .pending
    }

    /// A maintenance run has succeeded on the machine, or on the temporary one
    /// a template is built in. The latter does not make the machine asked for.
    func maintained(by kind: VPhoneLaunchpadMaintenanceRun.Kind) {
        if steps.contains(where: { statuses[$0] == .failed && !plan.buildsTemplate($0) && kind.repairs($0) }) {
            isRepaired = true
        }
    }

    /// Whether all it lacks is an answer of the guest. Not when a bootstrap
    /// was to follow, which is still missing then.
    var awaitsGuest: Bool {
        !isRunning && statuses[.firstBoot] == .failed && plan.step(after: .firstBoot) == nil
    }

    /// The guest answers: it only needed longer, or was started again. So First
    /// Boot has passed.
    func guestAnswered() async {
        guard awaitsGuest else {
            return
        }
        statuses[.firstBoot] = .passed
        failure = nil
        wasCancelled = false
        append("vphoned answered")
        await removeUnneededRestoreFiles()
        append("● \(options.name) is ready.")
    }

    /// The step a retry starts from: the failed step, or `bootDFU` when a step
    /// that depended on the torn-down DFU process failed.
    var retryStep: Step? {
        guard let failed = steps.first(where: { statuses[$0] == .failed }) else {
            return nil
        }
        return plan.retryStep(forFailedStep: failed)
    }

    /// The machine a step works on.
    private func path(for step: Step) -> VPhoneLaunchpadMachinePath {
        VPhoneLaunchpadMachinePath(libraryRoot: options.libraryRoot, name: plan.machineName(for: step))
    }

    /// `fw patch`, as both the step's log line and the run build it. One array so
    /// the command the sheet shows cannot drift from the command that runs.
    private func patchArguments(_ name: String) -> [String] {
        ["fw", "patch", name] + options.patches.machinePresetArguments
    }

    private var deviceArguments: [String] {
        options.device.map { ["--device", $0] } ?? []
    }

    func command(for step: Step) -> String {
        let name = plan.machineName(for: step)
        let template = templateID ?? "<id>"
        return switch step {
        case .findTemplate: VPhoneLaunchpadTemplateCommands.find(options.templateRequest).joined(separator: " ")
        case .create: "vm new \(name) --cpu \(options.cpuCount) --memory \(options.memoryMB) --disk-size \(options.diskSizeGB)"
        case .prepare: (["fw", "prepare", name] + deviceArguments).joined(separator: " ")
        case .patch: patchArguments(name).joined(separator: " ")
        case .bootDFU: "vm launch \(name) --dfu"
        case .waitDFU: "recovery-probe --ecid …"
        case .restore: "restore \(name)"
        case .stopDFU: "vm stop \(name)"
        case .installCFW: "cfw install \(name)"
        case .trimTemplate: (VPhoneLaunchpadTemplateCommands.trim(name, options.slimming) ?? []).joined(separator: " ")
        case .setUpTemplate: VPhoneLaunchpadTemplateCommands.setup(name, options.slimming).joined(separator: " ")
        case .adoptTemplate: "vm template adopt \(name) --json --iphone-source … --cloudos-source …"
            + (expectedTemplateID.map { " --expect \($0)" } ?? "")
        case .cloneTemplate: VPhoneLaunchpadTemplateCommands.clone(
                name, template: template, cpuCount: options.cpuCount, memoryMB: options.memoryMB, network: options.network,
            ).joined(separator: " ")
        case .applyGuestPatches: VPhoneLaunchpadTemplateCommands.setPatches(name, options.patchOverrides, includingGuest: true)
            .joined(separator: " ") + "; cfw update-environment \(name)"
        case .firstBoot: "vm launch \(name)"
        // vphoned RPCs through the running machine's vphone.sock, which no
        // `vphone-cli` verb wraps; the row shows no command for them.
        case .installBootstrap, .installBootstrapPackages: ""
        }
    }

    // MARK: - Control

    func start(from first: Step? = nil) {
        guard !isRunning, let requested = first ?? steps.first else {
            return
        }
        let first = dfu?.isRunning == true ? requested : plan.retryStep(forFailedStep: requested)
        failure = nil
        wasCancelled = false
        leftNoMachine = false
        isRepaired = false
        // Find again decides what follows it.
        if first <= .findTemplate {
            plan.foundTemplate = nil
            templateID = nil
            expectedTemplateID = nil
            template = nil
            builtTemplate = false
        }
        for step in Step.allCases where step >= first {
            statuses[step] = .pending
            durations[step] = nil
        }
        isRunning = true
        startedFrom = first
        task = Task { await run(from: first) }
    }

    func cancel() {
        task?.cancel()
    }

    private func run(from first: Step) async {
        defer {
            isRunning = false
            endedAt = Date()
            current = nil
            downloadFraction = nil
            dfu?.terminate()
            dfu = nil
        }
        var next: Step? = first
        while let step = next {
            current = step
            statuses[step] = .running
            let began = Date()
            do {
                // Launching the bundle (including `vm launch --dfu` on
                // `vphone-hv`) needs the bundle's execution policy exception
                // prepared first, so the version is checked before any step
                // runs. A failure shows on the step that was about to run.
                if step == first {
                    try await prepareBundle()
                }
                try await perform(step)
                try Task.checkCancellation()
                statuses[step] = .passed
                durations[step] = Date().timeIntervalSince(began)
                if step == .firstBoot {
                    await removeUnneededRestoreFiles()
                }
            } catch {
                statuses[step] = .failed
                durations[step] = Date().timeIntervalSince(began)
                wasCancelled = error is CancellationError || Task.isCancelled
                if wasCancelled {
                    failure = VPhoneLaunchpadError(String(localized: "\(step.title) was cancelled."))
                } else {
                    failure = error as? VPhoneLaunchpadError
                        ?? VPhoneLaunchpadError(String(localized: "\(step.title) failed."), detail: error.localizedDescription)
                }
                leftNoMachine = ![machine, buildMachine].compactMap(\.self).contains { FileManager.default.fileExists(atPath: $0.url.path) }
                append("✕ \(failure?.message ?? step.title)")
                // The output of a command is in the log already.
                if let detail = failure?.detail, failure?.command == nil, plan.buildsTemplate(step) || step == .findTemplate || step == .cloneTemplate || step == .applyGuestPatches {
                    append("  \(detail.replacingOccurrences(of: "\n", with: "\n  "))")
                }
                await stopFailedDFU(at: step)
                await library?.refresh()
                return
            }
            // Read after the step: Find Template decides what follows.
            next = plan.step(after: step)
        }
        append("● \(options.name) is ready.")
    }

    /// Removes the `iPhone*_Restore` tree once the machine has booted, as
    /// `cfw install` does without `--keep-artifacts`. Only a real folder is
    /// removed; a link by that name is left alone. A failure here does not
    /// fail the creation. A template build needs none of this: adopting it
    /// removes the tree.
    ///
    /// The machine is usable from there; the tree is no longer the way back to
    /// a failed boot, and a bootstrap step that fails should not keep it.
    private func removeUnneededRestoreFiles() async {
        guard !options.keepArtifacts, !plan.usesTemplate else {
            return
        }
        let bundle = machine.url
        let lines = await Task.detached { () -> [String] in
            let manager = FileManager.default
            let entries = (try? manager.contentsOfDirectory(atPath: bundle.path)) ?? []
            var lines: [String] = []
            for name in entries where name.hasPrefix("iPhone") && name.hasSuffix("_Restore") {
                let url = bundle.appendingPathComponent(name)
                let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                guard values?.isDirectory == true, values?.isSymbolicLink == false else {
                    continue
                }
                do {
                    try manager.removeItem(at: url)
                    lines.append("removed restore files \(name)/ to save space")
                } catch {
                    lines.append("warning: could not remove \(name)/: \(error.localizedDescription)")
                }
            }
            return lines
        }.value
        lines.forEach(append)
    }

    private func append(_ line: String) {
        log.write(line)
    }

    // MARK: - Steps

    /// Checks the machine's Core Bundle once per Launchpad session; later
    /// runs return at once.
    private func prepareBundle() async throws {
        let version = options.bundleVersion
        if !bundles.isChecked(version) {
            append("checking Core Bundle \(version)")
        }
        try await bundles.prepare(version)
    }

    private func perform(_ step: Step) async throws {
        let version = options.bundleVersion
        guard let commandLine = bundles.commandLine(version: version) else {
            throw VPhoneLaunchpadError(String(localized: "VPhone.bundle \(version) is not installed."))
        }
        let target = path(for: step)
        let name = target.name
        let library = target.libraryArguments
        let bundle = target.url
        let log = log
        let output: @Sendable (String) -> Void = { line in log.write(line) }

        @discardableResult
        func run(
            _ arguments: [String],
            onLine: @escaping @Sendable (String) -> Void = output,
            onProgress: (@Sendable (Double) -> Void)? = nil,
        ) async throws -> VPhoneLaunchpadCommandResult {
            onLine("$ \(VPhoneLaunchpadCommandLine.display(arguments))")
            return try await commandLine.runChecked(arguments, onLine: onLine, onProgress: onProgress)
        }

        switch step {
        case .findTemplate:
            try await findTemplate { try await run($0, onLine: $1) }

        case .create:
            try await run(["vm", "new", name, "--cpu", String(options.cpuCount),
                           "--memory", String(options.memoryMB), "--disk-size", String(options.diskSizeGB)] + library)
            // The folder exists now. Every later command, here and after
            // creation, runs with the version recorded in it.
            do {
                try self.library?.bind(target, VPhoneLaunchpadMachineBinding(bundle: version, bootChain: version))
            } catch {
                throw VPhoneLaunchpadError(
                    String(localized: "Unable to record the Core Bundle of \(name)."),
                    detail: error.localizedDescription,
                )
            }
            // A template keeps the default network; its clone gets this one.
            if options.network != "nat", !plan.usesTemplate {
                try await run(["vm", "config", name, "--network", options.network] + library)
            }
            await self.library?.refresh()

        case .prepare:
            // Progress arrives on the reader thread and may land after the
            // step has moved on, so only the firmware step takes it. A finished
            // download clears it: extraction follows with no progress of its own.
            defer { downloadFraction = nil }
            // `fw prepare` stages what the selection needs (the GPU driver, the
            // seal tool, cryptexctl for trusted darwinOS), so the preset and the
            // overrides this machine's build takes are on record before it
            // runs. The patch step writes the same record again.
            let buildOverrides = options.patchOverrides
            if !options.patches.presetArguments.isEmpty || buildOverrides.hasBootChainOverrides {
                let preset = options.patches.presetArguments.isEmpty ? ["--preset", options.patches.preset] : options.patches.presetArguments
                try await run(["fw", "set-patches", name] + preset
                    + buildOverrides.bootChainBlocked.sorted().flatMap { ["--block", $0] }
                    + buildOverrides.bootChainAllowed.sorted().flatMap { ["--allow", $0] }
                    + library)
            }
            try await run(["fw", "prepare", name, "--iphone-source", options.iphoneSource,
                           "--cloudos-source", options.cloudOSSource] + deviceArguments + library,
                          onProgress: { [weak self] fraction in
                              Task { @MainActor in
                                  guard let self, self.current == .prepare else { return }
                                  self.downloadFraction = fraction < 1 ? fraction : nil
                              }
                          })

        case .patch:
            // The preset rides on `fw patch` itself; per-patch overrides are
            // recorded first, the way `vm config` follows `vm new` above. Both
            // lines reach the log. The creation log starts over on a retry, so
            // the patch output is also kept in a log of its own for later
            // diagnosis.
            let patchLog = VPhoneLaunchpadLogWriter(url: VPhoneLaunchpadMachineLibrary.consoleLog(target, suffix: "-patch"))
            patchLog.write("# \(name), \(Date().formatted(.iso8601)), Core Bundle \(version)")
            let tee: @Sendable (String) -> Void = { line in
                log.write(line)
                patchLog.write(line)
            }
            // A template build takes the boot-chain overrides only: they are
            // what its key holds. The guest ones go to the clone.
            let overrides = options.patchOverrides
            let includesGuest = !plan.usesTemplate
            if includesGuest ? options.patches.hasOverrides : overrides.hasBootChainOverrides {
                try await run(
                    VPhoneLaunchpadTemplateCommands.setPatches(name, overrides, includingGuest: includesGuest) + library,
                    onLine: tee,
                )
            }
            let libraryRoot = Self.canonicalPath(URL(fileURLWithPath: options.libraryRoot, isDirectory: true))
            // A machine whose cloudOS has no vphone600 components (the release's
            // own cloudOS, a watch, an iOS 18 guest) gets its kernelcache mixed
            // first, and `fw patch` takes the mix from the cache. `fw kernelcache`
            // decides whether a mix is needed and says "[=] … needs no mix"
            // otherwise, so it runs for every machine. It stages and links the
            // mix as the user, with the kmutil the base names. A 2.17 bundle only
            // stages it ("[+] Staged.") and the helper links it as root.
            let kernelcache = ["fw", "kernelcache", name] + library
            if try await run(kernelcache, onLine: tee).lines.contains(where: { $0.hasPrefix("[+] Staged.") }) {
                let status = try await helper.linkKernelcache(
                    bundleVersion: version,
                    machineName: name,
                    libraryRoot: libraryRoot,
                    onLine: tee,
                )
                guard status == 0 else {
                    throw VPhoneLaunchpadError(String(localized: "Unable to link the kernelcache. Check the log for details."), detail: log.tail)
                }
            }
            guard options.patches.customisesRestoredSystem else {
                try await run(patchArguments(name) + library, onLine: tee)
                return
            }
            // The Minimal preset merges and reseals the system image, which
            // needs root: the helper runs `fw patch` with the selection
            // recorded before `fw prepare` and above, as it runs `cfw install`.
            let status = try await helper.patchRestoreImage(
                bundleVersion: version,
                machineName: name,
                libraryRoot: libraryRoot,
                onLine: tee,
            )
            guard status == 0 else {
                throw VPhoneLaunchpadError(String(localized: "Unable to patch the firmware. Check the log for details."), detail: log.tail)
            }

        case .bootDFU:
            try await stopIfRunning(target, commandLine: commandLine)
            let identity = bundle.appendingPathComponent("udid-prediction.txt")
            // Remove any previous run's prediction so the readiness check waits
            // for this DFU launch (config.plist preserves the ECID and vphone-hv
            // rewrites udid-prediction.txt once the new DFU boot starts).
            try? FileManager.default.removeItem(at: identity)
            let arguments = ["vm", "launch", name, "--dfu"] + library
            append("$ \(VPhoneLaunchpadCommandLine.display(arguments))")
            dfuPanicked = false
            dfu = try commandLine.start(
                arguments,
                logFile: VPhoneLaunchpadMachineLibrary.consoleLog(target, suffix: "-dfu"),
            ) { [weak self] line in
                log.write("dfu  \(line)")
                if Self.isPanic(line) {
                    Task { @MainActor in self?.dfuPanicked = true }
                }
            }
            for _ in 0 ..< 30 {
                if FileManager.default.fileExists(atPath: identity.path) {
                    return
                }
                try requireDFURunning()
                try await Task.sleep(for: .seconds(1))
            }
            throw VPhoneLaunchpadError(String(localized: "The machine did not enter DFU mode within 30 seconds."))

        case .waitDFU:
            let ecid = try Self.ecid(in: bundle)
            let probeEnvironment = [
                VPhoneHypervisorBootPlanner.usbSocketEnvironmentVariable:
                    VPhoneHypervisorBootPlanner.usbSocketURL(in: bundle).path,
            ]
            append("$ vphone-cli recovery-probe --ecid \(ecid) --timeout 2  (up to 90 attempts)")
            for attempt in 1 ... 90 {
                try Task.checkCancellation()
                try requireDFURunning()
                let result = try await commandLine.run(
                    ["recovery-probe", "--ecid", ecid, "--timeout", "2"],
                    recordInHistory: attempt == 1,
                    environment: probeEnvironment,
                )
                if result.succeeded {
                    append("device endpoint is reachable")
                    return
                }
                try await Task.sleep(for: .seconds(2))
            }
            throw VPhoneLaunchpadError(String(localized: "The machine did not respond in DFU mode."))

        case .restore:
            try requireDFURunning()
            try await run(["restore", name] + library)

        case .stopDFU:
            append("waiting up to 30s for the post-restore reboot")
            for _ in 0 ..< 30 {
                if dfu?.isRunning != true || dfuPanicked {
                    break
                }
                try await Task.sleep(for: .seconds(1))
            }
            try await run(["vm", "stop", name, "--timeout", "20"] + library)
            dfu?.terminate()
            dfu = nil
            append("waiting 5s for cleanup before CFW install")
            try await Task.sleep(for: .seconds(5))

        case .installCFW:
            let status = try await helper.installCustomFirmware(
                bundleVersion: version,
                machineName: name,
                libraryRoot: Self.canonicalPath(URL(fileURLWithPath: options.libraryRoot, isDirectory: true)),
                // The restore tree stays until first boot succeeds, so a
                // failed boot can still be restored again without preparing
                // the firmware anew. `removeRestoreFiles()` reclaims it then;
                // for a template build, adopting it does.
                keepArtifacts: true,
                onLine: output,
            )
            guard status == 0 else {
                throw VPhoneLaunchpadError(String(localized: "Unable to install custom firmware. Check the log for details."), detail: log.tail)
            }
            self.library?.recordGuestEnvironment(target, version)

        case .trimTemplate:
            try await stopIfRunning(target, commandLine: commandLine)
            if let arguments = VPhoneLaunchpadTemplateCommands.trim(name, options.slimming) {
                try await run(arguments + library)
            }

        case .setUpTemplate:
            try await stopIfRunning(target, commandLine: commandLine)
            try await run(VPhoneLaunchpadTemplateCommands.setup(name, options.slimming) + library)
            // Slimmed without a template: the record the setup boot wrote is
            // for adopting, which this machine is not, so it goes and the
            // machine is an ordinary one, as a clone is.
            if !plan.usesTemplate {
                try? FileManager.default.removeItem(at: target.url.appendingPathComponent("Template.plist"))
            }

        case .adoptTemplate:
            try await adoptTemplate(target, { try await run($0, onLine: $1) }, commandLine: commandLine)

        case .cloneTemplate:
            guard let templateID else {
                throw VPhoneLaunchpadError(String(localized: "No template to create the machine from. Retry from Find Template."))
            }
            try await run(VPhoneLaunchpadTemplateCommands.clone(
                name, template: templateID, cpuCount: options.cpuCount, memoryMB: options.memoryMB, network: options.network,
            ) + library)
            bindClone(target, version: version)
            await self.library?.refresh()
            self.library?.selection = [target]

        case .applyGuestPatches:
            try await stopIfRunning(target, commandLine: commandLine)
            try await run(VPhoneLaunchpadTemplateCommands.setPatches(name, options.patchOverrides, includingGuest: true) + library)
            output("$ vphone-cli cfw update-environment \(name)")
            let status = try await helper.updateGuestEnvironment(
                bundleVersion: version,
                machineName: name,
                libraryRoot: Self.canonicalPath(URL(fileURLWithPath: options.libraryRoot, isDirectory: true)),
                onLine: output,
            )
            guard status == 0 else {
                throw VPhoneLaunchpadError(String(localized: "Unable to apply the guest patches. Check the log for details."), detail: log.tail)
            }
            self.library?.recordGuestEnvironment(target, version)

        case .firstBoot:
            try await firstBoot()

        case .installBootstrap:
            append("$ vphoned bootstrap.install (\(options.bootstrapLayout))")
            append(try await runBootstrap("bootstrap.install", layout: options.bootstrapLayout, within: 900))

        case .installBootstrapPackages:
            append("$ vphoned bootstrap.packages")
            append(try await runBootstrap("bootstrap.packages", layout: nil, within: 1800))
        }
    }

    // MARK: - Bootstrap

    /// vphoned's `bootstrap.install` or `bootstrap.packages` on the machine
    /// left running by First boot, as `vm create --bootstrap` runs them.
    /// Returns the line to log.
    private func runBootstrap(_ method: String, layout: String?, within seconds: Int) async throws -> String {
        let bundleURL = machine.url
        let name = options.name
        // The machine First boot left running. Nil when Launchpad did not
        // start it, which leaves the panic check alone to notice a dead guest.
        let child = library?.launchedProcess(machine)
        let machine = machine
        let library = library
        let stopped: @Sendable () -> Bool = {
            child?.isRunning == false
                || DispatchQueue.main.sync { MainActor.assumeIsolated { library?.panicked.contains(machine) == true } }
        }
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            // The call blocks for minutes and polls with Thread.sleep, so it
            // gets its own thread rather than one of the cooperative pool's.
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, any Error>) in
                Thread.detachNewThread {
                    do {
                        continuation.resume(returning: try Self.bootstrap(
                            method, layout: layout, machine: name, bundleURL: bundleURL, within: seconds,
                            cancelled: { cancelled.withLock { $0 } }, stopped: stopped,
                        ))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    /// vphoned's error code for a second `bootstrap.install`
    /// (`GuestIrisinInstaller.alreadyInstalledCode`). An older guest sends only
    /// the message.
    nonisolated private static let alreadyInstalledCode = "bootstrap_already_installed"

    /// One bootstrap call. The VM gives up relaying a request after 180 s while
    /// the guest carries on, so a lost reply is followed by `bootstrap.status`
    /// until a status for this call ends. A retried step finds the install
    /// already done, which vphoned refuses and this reads as a pass.
    nonisolated private static func bootstrap(
        _ method: String,
        layout: String?,
        machine: String,
        bundleURL: URL,
        within seconds: Int,
        cancelled: @Sendable () -> Bool,
        stopped: @Sendable () -> Bool,
    ) throws -> String {
        // A step is retried on its own, by which time the machine First boot
        // left running may have been stopped.
        guard VPhoneControlSocket.pingAny(in: bundleURL) else {
            throw VPhoneLaunchpadError(String(localized: "vphoned does not answer on \(machine). Start the machine, then retry this step."))
        }
        let params: [String: Any] = layout.map { ["layout": $0] } ?? [:]
        // `bootstrap.status` reports both calls; only the packages one names
        // the packages.
        let isPackages = method == "bootstrap.packages"
        do {
            return summary(try VPhoneControlSocket.rpcAny(method, params: params, in: bundleURL, timeout: seconds))
        } catch let error as VPhoneGuestCallError where error.kind == .refused {
            guard error.code == Self.alreadyInstalledCode
                || error.message.hasPrefix("Irisin bootstrap already completed")
            else {
                // irisin-cli's Bootstrap Install is for a first installation,
                // so it also refuses a guest that already has the packages and
                // one left half-installed; both are undone by uninstalling.
                throw VPhoneLaunchpadError(isPackages
                    ? String(localized: "The guest refused to install the bootstrap packages. Uninstall the bootstrap and install it again; Bootstrap Install only works on a guest that has none of them.")
                    : String(localized: "The guest refused to install the bootstrap."),
                    detail: error.message)
            }
            return "the bootstrap is already installed"
        } catch {
            // No reply within the relay timeout; the guest carries on.
        }
        let deadline = Date().addingTimeInterval(TimeInterval(seconds))
        while Date() < deadline {
            if cancelled() {
                throw CancellationError()
            }
            if stopped() {
                throw VPhoneLaunchpadError(String(localized: "\(machine) stopped while the bootstrap was installing."))
            }
            if let status = try? VPhoneControlSocket.rpcAny("bootstrap.status", params: [:], in: bundleURL, timeout: 10),
               (status["packages"] != nil) == isPackages
            {
                switch status["phase"] as? String {
                case "completed":
                    return summary(status)
                case "failed":
                    throw VPhoneLaunchpadError(
                        String(localized: "The bootstrap installation failed in the guest."),
                        detail: status["message"] as? String,
                    )
                default:
                    break
                }
            }
            Thread.sleep(forTimeInterval: 2)
        }
        throw VPhoneLaunchpadError(String(localized: "The bootstrap installation did not finish in time."))
    }

    /// The log line for a finished `bootstrap.install` or `bootstrap.packages`.
    nonisolated private static func summary(_ result: [String: Any]) -> String {
        if let packages = result["packages"] as? [String] {
            if let skipped = result["skipped"] as? String {
                return "no packages installed: \(skipped)"
            }
            return "installed \(packages.joined(separator: ", ")) with Bootstrap Install"
        }
        let warning = (result["service_start_warning"] as? String).map { " (\($0))" } ?? ""
        return "Irisin \(result["version"] as? String ?? "") installed in \(result["jbroot"] as? String ?? "")" + warning
    }

    // MARK: - Template steps

    /// `vm template find`: a usable template skips the build. A stale one
    /// with the same key would make the adopt fail at the end, so it is
    /// reported at once.
    private func findTemplate(
        _ run: ([String], @escaping @Sendable (String) -> Void) async throws -> VPhoneLaunchpadCommandResult,
    ) async throws {
        let log = log
        let result = try await run(
            VPhoneLaunchpadTemplateCommands.find(options.templateRequest) + options.machine.libraryArguments,
            { line in log.write(line) },
        )
        guard let data = result.jsonData, let found = try? VPhoneLaunchpadTemplateFind.decode(data) else {
            throw VPhoneLaunchpadError(String(localized: "Unable to read the template search."), detail: result.tail)
        }
        expectedTemplateID = found.id
        replacesStaleTemplate = false
        let upgradeCandidate: VPhoneLaunchpadTemplate? = if found.template?.canUpgrade == true {
            found.template
        } else {
            found.upgradeCandidate
        }
        if let candidate = upgradeCandidate {
            append("● upgrading template \(candidate.id) offline…")
            do {
                let upgradeResult = try await run(
                    VPhoneLaunchpadTemplateCommands.upgrade(candidate.id, json: true) + options.machine.libraryArguments,
                    { line in log.write(line) },
                )
                if let upgradeData = upgradeResult.jsonData,
                   let decoded = try? VPhoneLaunchpadTemplateUpgradeResult.decode(upgradeData),
                   let refreshed = decoded.upgraded.first?.template ?? decoded.unchanged.first
                {
                    templateID = refreshed.id
                    template = refreshed
                    builtTemplate = false
                    plan.foundTemplate = true
                    append("● using upgraded template \(refreshed.id)\(refreshed.machines.isEmpty ? "" : ", \(refreshed.machines.count) machine(s) use it")")
                    return
                }
            } catch {
                append("● warning: offline template upgrade failed; falling back")
            }
            if found.usable, let id = found.id, let existing = found.template {
                templateID = id
                template = existing
                builtTemplate = false
                plan.foundTemplate = true
                append("● using existing template \(id)")
                return
            }
            if found.template != nil {
                replacesStaleTemplate = true
            }
            plan.foundTemplate = false
            append("● building replacement template in \(plan.buildName ?? "")")
            return
        }
        if found.usable, let id = found.id {
            templateID = id
            template = found.template
            builtTemplate = false
            plan.foundTemplate = true
            append("● using template \(id)\(found.template.map { ", \($0.machines.count) machine(s) use it" } ?? "")")
            return
        }
        if let stale = found.template {
            if stale.refusesReplacement {
                throw VPhoneLaunchpadError(
                    String(localized: "An outdated template has the key this machine needs."),
                    detail: String(localized: "Delete template \(stale.id) in Templates, then retry. Machines created from it keep working.")
                        + "\n" + stale.staleReasons.joined(separator: "\n"),
                )
            }
            replacesStaleTemplate = true
            plan.foundTemplate = false
            append("● template \(stale.id) is outdated; building replacement in \(plan.buildName ?? "")")
            return
        }
        if found.building {
            throw VPhoneLaunchpadError(
                String(localized: "Another creation is building this template."),
                detail: String(localized: "Retry once it has finished; the machine is then created from that template."),
            )
        }
        plan.foundTemplate = false
        append("● no template yet (\(found.reason ?? found.id ?? "")); building one in \(plan.buildName ?? "")")
    }

    /// `vm template adopt`, expecting the id Find Template computed: a build
    /// that came out with another key (an app its setup boot could not
    /// remove) fails here, saying why, instead of being saved under an id no
    /// later creation finds. When another creation saved the same template
    /// first, this build is not needed: it is deleted and that template used.
    private func adoptTemplate(
        _ target: VPhoneLaunchpadMachinePath,
        _ run: ([String], @escaping @Sendable (String) -> Void) async throws -> VPhoneLaunchpadCommandResult,
        commandLine: VPhoneLaunchpadCommandLine,
    ) async throws {
        let log = log
        let output: @Sendable (String) -> Void = { line in log.write(line) }
        // Find could not compute the key while the IPSWs were not downloaded
        // and no template recorded them; the restore has downloaded them.
        if expectedTemplateID == nil {
            let again = try? await commandLine.run(
                VPhoneLaunchpadTemplateCommands.find(options.templateRequest) + target.libraryArguments,
                recordInHistory: false,
            )
            expectedTemplateID = again?.jsonData.flatMap { try? VPhoneLaunchpadTemplateFind.decode($0) }?.id
        }
        do {
            let result = try await run(VPhoneLaunchpadTemplateCommands.adopt(
                target.name,
                iphoneSource: options.iphoneSource,
                cloudOSSource: options.cloudOSSource,
                expect: expectedTemplateID,
                replaceStale: replacesStaleTemplate,
            ) + target.libraryArguments, output)
            guard let data = result.jsonData, let adopted = try? VPhoneLaunchpadTemplate.decoder().decode(VPhoneLaunchpadTemplate.self, from: data)
            else {
                throw VPhoneLaunchpadError(String(localized: "Unable to read the saved template."), detail: result.tail)
            }
            templateID = adopted.id
            template = adopted
            builtTemplate = true
            append("● template \(adopted.id) saved")
        } catch {
            let again = try? await commandLine.run(
                VPhoneLaunchpadTemplateCommands.find(options.templateRequest) + target.libraryArguments,
                recordInHistory: false,
            )
            guard let data = again?.jsonData, let found = try? VPhoneLaunchpadTemplateFind.decode(data), found.usable, let id = found.id else {
                throw error
            }
            append("● template \(id) was saved by another creation meanwhile; removing \(target.name)")
            _ = try? await commandLine.run(["vm", "delete", target.name, "--force"] + target.libraryArguments)
            templateID = id
            template = found.template
            builtTemplate = false
        }
        await library?.refresh()
    }

    /// The clone carries the template's `launchpad.json`, if Launchpad built
    /// it; it runs with this creation's bundle either way. A template the CLI
    /// built has none: its record names the bundles.
    private func bindClone(_ target: VPhoneLaunchpadMachinePath, version: String) {
        var binding = VPhoneLaunchpadMachineBinding.load(target) ?? VPhoneLaunchpadMachineBinding(
            bundle: version,
            bootChain: template?.bootChainBundleVersion,
            guestEnvironment: template?.builtWithBundleVersion,
        )
        binding.bundle = version
        try? library?.bind(target, binding)
    }

    /// The trim and the setup boot need the build stopped; a retry may find
    /// it started since.
    private func stopIfRunning(_ target: VPhoneLaunchpadMachinePath, commandLine: VPhoneLaunchpadCommandLine) async throws {
        guard let library, await library.isMachineRunning(target) else {
            return
        }
        let arguments = ["vm", "stop", target.name, "--timeout", "20"] + target.libraryArguments
        append("$ \(VPhoneLaunchpadCommandLine.display(arguments))")
        try await commandLine.runChecked(arguments, onLine: { [log] line in log.write(line) })
    }

    /// Stops any DFU VM started by this pipeline before refreshing library
    /// state after a failure or cancellation so `vphone-hv` is not left holding
    /// the disk or stale DFU state into a retry.
    private func stopFailedDFU(at step: Step) async {
        let runningDFU = dfu
        dfu = nil
        runningDFU?.interrupt()
        let isDFUStep = step == .bootDFU || step == .waitDFU || step == .restore || step == .stopDFU
        guard runningDFU != nil || isDFUStep else {
            return
        }
        let commandLine = bundles.commandLine(version: options.bundleVersion)
        let target = path(for: .bootDFU)
        let arguments = ["vm", "stop", target.name, "--timeout", "10"] + target.libraryArguments
        // Run teardown on an unstructured Task so parent cancellation does not
        // cancel `vm stop` or interrupt waiting for the DFU child to exit.
        await Task {
            if let commandLine {
                _ = try? await commandLine.run(arguments, recordInHistory: false)
            }
            guard let runningDFU, runningDFU.isRunning else {
                return
            }
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while runningDFU.isRunning, clock.now < deadline {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if runningDFU.isRunning {
                runningDFU.terminate()
            }
        }.value
    }

    /// Boots with a window, as `vm create` does, and waits for vphoned to
    /// answer on the VM's automation socket. The machine keeps running. A retry
    /// also takes a machine that runs already.
    private func firstBoot() async throws {
        guard let library else {
            return
        }
        let name = options.name
        if startedFrom == .firstBoot, await library.isMachineRunning(machine) {
            append("\(name) is running")
        } else {
            append("$ vphone-cli vm launch \(name)")
            await library.start(machine)
            guard library.launchedProcess(machine) != nil else {
                throw VPhoneLaunchpadError(String(localized: "\(name) could not be started."))
            }
        }
        // Nil when it was started outside Launchpad: then its disk tells.
        let child = library.launchedProcess(machine)
        let bundleURL = machine.url
        append("waiting for vphoned")
        let machine = machine
        let outcome = await Self.waitForGuest(
            bundleURL: bundleURL,
            budget: .attempts(300),
            pollInterval: 1,
            panicked: { DispatchQueue.main.sync { MainActor.assumeIsolated { library.panicked.contains(machine) } } },
            exited: { child.map { !$0.isRunning } ?? !VPhoneLaunchpadMachineLibrary.isDiskOfRunningMachine(machine) },
        )
        switch outcome {
        case .answered:
            append("vphoned answered")
        case .cancelled:
            throw CancellationError()
        case .panicked:
            throw VPhoneLaunchpadError(String(localized: "The machine had a kernel panic during first boot."), detail: String(localized: "See the machine's console."))
        case .exited:
            throw VPhoneLaunchpadError(String(localized: "The machine stopped before first boot finished."))
        case .timedOut:
            throw VPhoneLaunchpadError(String(localized: "The machine did not finish starting; vphoned did not answer. See the machine's console log."))
        }
    }

    private func requireDFURunning() throws {
        guard dfu?.isRunning == true else {
            throw VPhoneLaunchpadError(String(localized: "The machine stopped while in DFU mode."), detail: log.tail)
        }
    }

    // MARK: - Helpers

    nonisolated static func isPanic(_ line: String) -> Bool {
        VPhoneLaunchpadPanicLine.matches(line)
    }

    /// The ECID the DFU boot wrote into udid-prediction.txt.
    nonisolated static func ecid(in machine: URL) throws -> String {
        let text = (try? String(contentsOf: machine.appendingPathComponent("udid-prediction.txt"), encoding: .utf8)) ?? ""
        var udid = ""
        for line in text.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else {
                continue
            }
            if pair[0] == "ECID", !pair[1].isEmpty {
                return pair[1]
            }
            if pair[0] == "UDID" {
                udid = pair[1]
            }
        }
        if let suffix = udid.split(separator: "-", maxSplits: 1).last, udid.contains("-") {
            return String(suffix)
        }
        throw VPhoneLaunchpadError(String(localized: "Unable to read the device ECID. Try again."))
    }

    nonisolated static func canonicalPath(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else {
            return url.path
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Runs the kit's guest wait on a dedicated thread. `panicked` reads main-actor
    /// state through `DispatchQueue.main.sync`; cancelling the calling task stops
    /// the wait at its next poll.
    nonisolated static func waitForGuest(
        bundleURL: URL,
        budget: VPhoneGuestWait.Budget,
        pollInterval: TimeInterval,
        panicked: @escaping @Sendable () -> Bool,
        exited: @escaping @Sendable () -> Bool,
        progress: @escaping @Sendable (Int) -> Void = { _ in },
    ) async -> VPhoneGuestWait.Outcome {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            // The wait sleeps and blocks on the main queue for up to minutes, so
            // it gets its own thread rather than one of the cooperative pool's.
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(returning: VPhoneGuestWait.run(
                        budget: budget,
                        pollInterval: pollInterval,
                        ping: { VPhoneControlSocket.pingAny(in: bundleURL) },
                        exited: exited,
                        panicked: panicked,
                        cancelled: { cancelled.withLock { $0 } },
                        progress: progress,
                    ))
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
}

#if DEBUG
    extension VPhoneLaunchpadCreationPipeline {
        enum PreviewState {
            /// Restoring the machine itself, without a template.
            case restoring
            /// Failed in the first step, before there was a machine.
            case notCreated
            /// Failed while preparing firmware.
            case failed
            /// Failed while installing the custom firmware.
            case installFailed
            /// The guest did not answer in First Boot.
            case firstBootFailed
            /// Stopped by the user while preparing firmware.
            case cancelled
            /// Partway through downloading an IPSW.
            case downloading(Double)
            /// Building a template: in its setup boot.
            case settingUpTemplate
            /// Built a template, cloned the machine and booted it.
            case builtTemplate
            /// Found a template and cloned from it.
            case clonedFromTemplate
            /// Cloned from a template, writing guest patch overrides into
            /// the clone.
            case applyingGuestPatches
            /// The setup boot failed.
            case setupFailed
        }

        func applyPreview(_ state: PreviewState) {
            defer { endedAt = isRunning ? nil : Date() }
            wasCancelled = false
            leftNoMachine = false
            isRepaired = false
            statuses = [:]
            durations = [:]
            downloadFraction = nil
            failure = nil
            current = nil
            isRunning = false
            templateID = nil
            expectedTemplateID = nil
            template = nil
            builtTemplate = false
            plan.appliesGuestPatches = false
            func failed(_ step: Step, _ reason: String) -> VPhoneLaunchpadError {
                VPhoneLaunchpadError(
                    command: "vphone-cli \(command(for: step)) --library-root \(options.libraryRoot)",
                    output: VPhoneLaunchpadCommandResult(status: 1, lines: ["Checking the options", "Error: \(reason)"]),
                )
            }
            func passed(_ steps: [(Step, TimeInterval)]) {
                for (step, duration) in steps {
                    statuses[step] = .passed
                    durations[step] = duration
                }
            }
            let restored: [(Step, TimeInterval)] = [
                (.create, 1), (.prepare, 862), (.patch, 48), (.bootDFU, 6), (.waitDFU, 3), (.restore, 87), (.stopDFU, 10), (.installCFW, 61),
            ]
            switch state {
            case .restoring:
                plan.foundTemplate = plan.usesTemplate ? false : nil
                passed((plan.usesTemplate ? [(.findTemplate, 0)] : []) + Array(restored.prefix(5)))
                statuses[.restore] = .running
                current = .restore
                isRunning = true
            case .notCreated:
                passed(plan.usesTemplate ? [(.findTemplate, 0)] : [])
                plan.foundTemplate = plan.usesTemplate ? false : nil
                statuses[.create] = .failed
                durations[.create] = 0
                failure = failed(.create, "The library is on a volume that is mounted read-only, so no machine can be created in it. Choose another library.")
                leftNoMachine = true
            case .failed:
                passed([(.findTemplate, 0), (.create, 0)])
                plan.foundTemplate = false
                statuses[.prepare] = .failed
                durations[.prepare] = 6
                failure = failed(.prepare, "Unable to download the IPSW from https://updates.cdn-apple.com/. Try again later.")
            case .installFailed:
                plan.foundTemplate = false
                passed([(.findTemplate, 0)] + restored.dropLast())
                statuses[.installCFW] = .failed
                durations[.installCFW] = 12
                failure = VPhoneLaunchpadError(
                    String(localized: "Unable to install custom firmware. Check the log for details."),
                    detail: "Mounting the disk image\nError: Unable to mount the disk image.",
                )
            case .firstBootFailed:
                plan.foundTemplate = plan.usesTemplate ? true : nil
                passed(plan.usesTemplate ? [(.findTemplate, 0), (.cloneTemplate, 1)] : restored)
                statuses[.firstBoot] = .failed
                durations[.firstBoot] = 300
                failure = VPhoneLaunchpadError(String(localized: "The machine did not finish starting; vphoned did not answer. See the machine's console log."))
            case .cancelled:
                passed([(.findTemplate, 0), (.create, 0)])
                plan.foundTemplate = false
                statuses[.prepare] = .failed
                durations[.prepare] = 6
                wasCancelled = true
                failure = VPhoneLaunchpadError(String(localized: "\(Step.prepare.title) was cancelled."))
            case let .downloading(fraction):
                plan.foundTemplate = false
                passed([(.findTemplate, 0), (.create, 1)])
                statuses[.prepare] = .running
                downloadFraction = fraction
                current = .prepare
                isRunning = true
            case .settingUpTemplate:
                plan.foundTemplate = false
                passed([(.findTemplate, 0)] + restored + [(.trimTemplate, 3)])
                statuses[.setUpTemplate] = .running
                current = .setUpTemplate
                isRunning = true
            case .builtTemplate:
                plan.foundTemplate = false
                passed([(.findTemplate, 0)] + restored + [(.trimTemplate, 3), (.setUpTemplate, 121), (.adoptTemplate, 0), (.cloneTemplate, 1), (.firstBoot, 9)])
                templateID = VPhoneLaunchpadPreview.templates.first?.id
                template = VPhoneLaunchpadPreview.templates.first
                builtTemplate = true
            case .clonedFromTemplate:
                plan.foundTemplate = true
                passed([(.findTemplate, 0), (.cloneTemplate, 1)])
                statuses[.firstBoot] = .running
                templateID = VPhoneLaunchpadPreview.templates.first?.id
                template = VPhoneLaunchpadPreview.templates.first
                current = .firstBoot
                isRunning = true
            case .applyingGuestPatches:
                plan.foundTemplate = true
                plan.appliesGuestPatches = true
                passed([(.findTemplate, 0), (.cloneTemplate, 1)])
                statuses[.applyGuestPatches] = .running
                templateID = VPhoneLaunchpadPreview.templates.first?.id
                template = VPhoneLaunchpadPreview.templates.first
                current = .applyGuestPatches
                isRunning = true
            case .setupFailed:
                plan.foundTemplate = false
                passed([(.findTemplate, 0)] + restored + [(.trimTemplate, 3)])
                statuses[.setUpTemplate] = .failed
                durations[.setUpTemplate] = 214
                failure = failed(.setUpTemplate, "Setup boot failed at step settle (b. wait for first-boot work): not settled within 300 s: staged_system_apps not empty")
            }
        }
    }
#endif
