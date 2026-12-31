import AppKit
import VPhoneInterfaceKit

/// Writes down what New Machine and a machine's settings ask `vphone-cli` and
/// the helper for, one block for each way they are set up.
@main
enum NewMachineArgumentsTests {
    static func main() {
        // The default library, whose place is read once.
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".vphone/machines")
        try? FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        // The preview's stand-ins for what the app reads.
        setenv("VPHONE_LAUNCHPAD_SNAPSHOT_DIR", "/var/empty", 1)
        NSApplication.shared.setActivationPolicy(.accessory)
        Task {
            do {
                try await NewMachineArgumentsRun().run()
            } catch {
                print("FAIL \(error)")
                exit(1)
            }
        }
        NSApplication.shared.run()
    }
}

final class NewMachineArgumentsRun {
    typealias SetUp = (NewMachineForm) async -> Void

    private let work = URL(fileURLWithPath: ProcessInfo.processInfo.environment["NEW_MACHINE_WORK"]!)
    private let model = VPhoneLaunchpadModel()
    private var failures: [String] = []
    private var versions: [String] = []
    private var blocks: [(name: String, library: URL, header: () -> [String])] = []
    private var creations: [VPhoneLaunchpadCreationPipeline] = []

    private var library: VPhoneLaunchpadMachineLibrary {
        model.machines
    }

    func run() async throws {
        model.helper.applyPreview(.ready("1"))
        model.host.applyPreview(blocked: false)
        model.bundles.applyPreview(installing: false)
        versions = model.bundles.installed.map(\.version)
        try installStandIn()
        await library.refreshTemplates()
        guard library.templates?.count == 1 else {
            throw VPhoneLaunchpadError("the stand-in's template was not read: \(library.templatesError ?? "")")
        }

        for (name, setUp) in Self.newMachines {
            try await create(name, setUp)
        }
        // Most of a creation is waiting, so they run side by side.
        let deadline = Date().addingTimeInterval(240)
        while creations.contains(where: \.isRunning), Date() < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        failures += creations.filter(\.isRunning).map { "\($0.options.libraryRoot): still at \($0.current.map { "\($0)" } ?? "nothing")" }
        for (name, machine, setUp) in Self.settings {
            do {
                try await change(name, machine, setUp)
            } catch {
                failures.append("\(name): \(error)")
            }
        }
        for (name, setUp) in Self.refused {
            await refuse(name, setUp)
        }
        try await names()
        try await physRWLaunch()
        try await repairs()

        try write()
        failures.forEach { print("FAIL \($0)") }
        exit(failures.isEmpty ? 0 : 1)
    }

    // MARK: - Stand-in

    private func installStandIn() throws {
        let files = FileManager.default
        let store = VPhoneLaunchpadBundleStore.root
        let script = URL(fileURLWithPath: ProcessInfo.processInfo.environment["NEW_MACHINE_CLI"]!)
        for bundle in model.bundles.installed {
            let executable = VPhoneLaunchpadBundleStore.executable(version: bundle.version, named: "vphone-cli")
            try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.copyItem(at: script, to: executable)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }
        try #"{"templates":[\#(NewMachineFixtures.template)],"building":[],"damaged":[]}"#
            .write(to: store.appendingPathComponent("templates.json"), atomically: true, encoding: .utf8)
        try NewMachineFixtures.template.write(to: store.appendingPathComponent("template.json"), atomically: true, encoding: .utf8)
    }

    /// A library with nothing in it but the list of calls.
    private func makeLibrary(foundTemplate: Bool) throws -> URL {
        let folder = work.appendingPathComponent("\(blocks.count)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent("calls"))
        try NewMachineFixtures.found(foundTemplate).write(to: folder.appendingPathComponent("find.json"), atomically: true, encoding: .utf8)
        return folder
    }

    // MARK: - Blocks

    private func create(_ name: String, _ setUp: SetUp) async throws {
        let folder = try makeLibrary(foundTemplate: name.hasSuffix("template found"))
        let controls = await NewMachineForm(name, model: model, library: folder.path)
        await setUp(controls)
        let pipeline = await controls.create()
        controls.close()
        failures += controls.failures
        guard let pipeline else { return }
        creations.append(pipeline)
        blocks.append((name, folder, {
            // What no command says: done through vphoned, or once it has booted.
            let options = pipeline.options
            return [
                "steps: \(pipeline.plan.steps.map { "\($0)" }.joined(separator: " "))",
                "bootstrap: \(options.installsBootstrap ? options.bootstrapLayout : "no"), packages: \(options.installsBootstrapPackages)",
                "keeps restore files: \(options.keepArtifacts)",
            ]
        }))
    }

    private func change(_ name: String, _ network: [String], _ setUp: (FormControls) async -> Void) async throws {
        let folder = try makeLibrary(foundTemplate: false)
        let version = model.bundles.defaultVersion!
        let machines = try network.enumerated().map { index, network in
            let json = #"{"name":"Machine-\#(index)","cpuCount":4,"memoryMB":8192,"diskSizeBytes":64000000000,"network":\#(network)}"#
            var machine = try JSONDecoder().decode(VPhoneLaunchpadMachine.self, from: Data(json.utf8))
            machine.libraryRoot = folder.path
            try FileManager.default.createDirectory(at: machine.path.url, withIntermediateDirectories: true)
            try library.bind(machine.path, VPhoneLaunchpadMachineBinding(bundle: version, bootChain: version))
            return machine
        }
        let controls = FormControls(name)
        controls.open(VPhoneLaunchpadMachineSettingsController(model: model, machines: machines))
        await controls.settle(200)
        await setUp(controls)
        await controls.press("Save")
        let calls = folder.appendingPathComponent("calls")
        for _ in 0 ..< 100 where try String(contentsOf: calls, encoding: .utf8).split(separator: "\n").count < machines.count {
            await controls.settle()
        }
        controls.close()
        failures += controls.failures
        blocks.append((name, folder, { [] }))
    }

    // MARK: - Names

    /// What Launchpad knows of a machine follows it to its new name, goes with
    /// it when it is deleted, and stays when either is refused.
    private func names() async throws {
        // The last of the refused ones has no Core Bundle.
        model.bundles.applyPreview(installing: false)
        let creation = VPhoneLaunchpadCreationPipeline(
            options: VPhoneLaunchpadPreview.creationOptions,
            bundles: model.bundles,
            helper: model.helper,
            library: library,
        )
        creation.applyPreview(.installFailed)
        library.applyPreview(creation: creation)
        let machine = creation.machine
        let renamed = VPhoneLaunchpadMachinePath(libraryRoot: machine.libraryRoot, name: "Renamed")
        // Its console log has the name of the first one's patch log.
        let neighbour = VPhoneLaunchpadMachinePath(libraryRoot: machine.libraryRoot, name: machine.name + "-patch")
        func log(_ machine: VPhoneLaunchpadMachinePath, _ suffix: String = "") -> URL {
            VPhoneLaunchpadMachineLibrary.consoleLog(machine, suffix: suffix)
        }
        func text(_ log: URL) -> String? {
            try? String(contentsOf: log, encoding: .utf8)
        }
        func expect(_ isTrue: Bool, _ what: String) {
            if !isTrue {
                failures.append("names: \(what)")
            }
        }
        expect(log(neighbour) == log(machine, "-patch"), "the two machines share no log")

        try list([machine, neighbour])
        try library.bind(machine, VPhoneLaunchpadMachineBinding(bundle: model.bundles.defaultVersion!))
        await library.refresh()
        let run = VPhoneLaunchpadMaintenanceRun(kind: .installCustomFirmware, machine: machine)
        _ = try await library.runMaintenance(run) { onLine in
            onLine("a line of maintenance")
            return 1
        }
        _ = await run.log.flush()
        _ = await creation.flushLog()
        try "console".write(to: log(machine), atomically: true, encoding: .utf8)
        try "dfu".write(to: log(machine, "-dfu"), atomically: true, encoding: .utf8)
        try "neighbour".write(to: log(neighbour), atomically: true, encoding: .utf8)
        // Of an earlier machine of the new name.
        try "earlier".write(to: log(renamed, "-dfu"), atomically: true, encoding: .utf8)
        try "earlier".write(to: log(renamed, "-usb"), atomically: true, encoding: .utf8)

        let refuse = machine.url.appendingPathComponent("refuse")
        try Data().write(to: refuse)
        await library.rename(machine, to: renamed.name)
        expect(library.actionError != nil, "the name was not refused")
        library.actionError = nil
        await library.delete(machine)
        expect(library.actionError != nil, "the deletion was not refused")
        library.actionError = nil
        expect(library.maintenance[machine] === run && library.creations[machine] === creation, "a refused change took its results")
        expect(text(log(machine, "-maintenance"))?.contains("a line of maintenance") == true, "a refused change took its log")
        expect(text(log(renamed, "-dfu")) == "earlier", "a refused name took a log")
        try FileManager.default.removeItem(at: refuse)

        try list([renamed, neighbour])
        library.setPhysRWEnabled(true, for: machine)
        await library.rename(machine, to: renamed.name)
        expect(!library.isPhysRWEnabled(machine) && library.isPhysRWEnabled(renamed), "the renamed machine lost its phyrw toggle")
        expect(library.creations[machine] == nil && library.maintenance[machine] == nil, "the old name keeps its results")
        for suffix in ["-create", "-dfu", "-maintenance", "-usb"] {
            expect(text(log(machine, suffix)) == nil, "the old name keeps its log \(suffix)")
        }
        expect(library.maintenance[renamed] === run, "the renamed machine lost its maintenance")
        expect(text(log(renamed, "-maintenance"))?.contains("a line of maintenance") == true, "the renamed machine lost its maintenance log")
        expect(text(log(renamed, "-create")) != nil, "the renamed machine lost its creation log")
        expect(text(log(renamed, "-dfu")) == "dfu", "the renamed machine has another one's log")
        expect(text(log(renamed, "-usb")) == nil, "the renamed machine has a log of an earlier one")
        expect(text(log(neighbour)) == "neighbour", "the new name took a log of another machine")

        try list([neighbour])
        await library.delete(renamed)
        expect(!library.isPhysRWEnabled(renamed), "a deleted machine keeps its phyrw toggle")
        expect(library.maintenance[renamed] == nil, "a deleted machine keeps its maintenance")
        for suffix in ["-create", "-patch", "-dfu", "-maintenance", "-usb"] {
            expect(text(log(renamed, suffix)) == nil, "a deleted machine keeps its log \(suffix)")
        }
        // The console log is vphone-cli's too.
        expect(text(log(machine))?.hasPrefix("console") == true, "the console log is gone")
        expect(text(log(neighbour)) == "neighbour", "the deletion took a log of another machine")
        expect(library.actionError == nil, "\(library.actionError?.message ?? "") \(library.actionError?.detail ?? "")")
    }

    // MARK: - Physical Memory Access

    /// `--enable-feature phyrw` is passed only when toggled on for a machine
    /// whose bound Core Bundle advertises `--enable-feature`, applies to that
    /// single boot only, does not lock the cache on failed `--help` probes, and
    /// is never written to `config.plist`.
    private func physRWLaunch() async throws {
        let files = FileManager.default
        let folder = work.appendingPathComponent("phyrw")
        let calls = folder.appendingPathComponent("calls")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: calls)
        let supported = versions[0]
        let unsupported = versions[1]
        let helpFailMarker = VPhoneLaunchpadBundleStore.root.appendingPathComponent("\(supported)-help-fail")
        try Data().write(to: VPhoneLaunchpadBundleStore.root.appendingPathComponent("\(unsupported)-no-feature"))
        model.bundles.applyPreview(launchFeatureSupport: [:])

        let machine = VPhoneLaunchpadMachinePath(libraryRoot: folder.path, name: "phyrw-vm")
        try files.createDirectory(at: machine.url, withIntermediateDirectories: true)
        try library.bind(machine, VPhoneLaunchpadMachineBinding(bundle: supported))

        func expect(_ isTrue: Bool, _ what: String) {
            if !isTrue {
                failures.append("phyrw: \(what)")
            }
        }
        func callLines() throws -> [String] {
            try String(contentsOf: calls, encoding: .utf8).split(separator: "\n").map(String.init)
        }

        // A failing --help probe (e.g. before execution policy registration)
        // must return false without caching so a subsequent probe can succeed.
        try Data().write(to: helpFailMarker)
        expect(await model.bundles.probeLaunchFeatureSupport(supported) == false, "failing --help probe returned true")
        expect(model.bundles.supportsLaunchFeature(supported) == nil, "failing --help probe locked cache to false")
        try files.removeItem(at: helpFailMarker)
        expect(await model.bundles.probeLaunchFeatureSupport(supported) == true, "retry after --help failure did not succeed")
        expect(model.bundles.supportsLaunchFeature(supported) == true, "successful probe did not cache true")
        expect(model.bundles.supportsRamdisk(supported) == true, "successful probe did not cache ramdisk support")

        await library.start(machine)
        try await Task.sleep(for: .milliseconds(200))
        expect(try callLines().last == "\(supported) vm launch phyrw-vm --library-root \(folder.path)", "off passed unexpected args: \(try callLines().last ?? "")")

        // Enabling phyrw applies to the next single launch only and clears
        // after launch so a second start does not carry --enable-feature phyrw.
        library.setPhysRWEnabled(true, for: machine)
        await library.start(machine)
        try await Task.sleep(for: .milliseconds(200))
        expect(try callLines().last == "\(supported) vm launch phyrw-vm --library-root \(folder.path) --enable-feature phyrw", "on did not pass --enable-feature phyrw: \(try callLines().last ?? "")")
        expect(!library.isPhysRWEnabled(machine), "one-shot phyrw toggle was not cleared after start")
        expect(library.runningPhysRWState(machine) == nil, "activePhysRW stayed set after process exited")

        await library.start(machine)
        try await Task.sleep(for: .milliseconds(200))
        expect(try callLines().last == "\(supported) vm launch phyrw-vm --library-root \(folder.path)", "second launch still passed --enable-feature phyrw: \(try callLines().last ?? "")")

        // Unsupported Core Bundle: does not pass --enable-feature phyrw even if toggled on.
        try library.bind(machine, VPhoneLaunchpadMachineBinding(bundle: unsupported))
        library.setPhysRWEnabled(true, for: machine)
        await library.start(machine)
        try await Task.sleep(for: .milliseconds(200))
        expect(try callLines().last == "\(unsupported) vm launch phyrw-vm --library-root \(folder.path)", "unsupported bundle received --enable-feature phyrw: \(try callLines().last ?? "")")
        expect(model.bundles.supportsLaunchFeature(unsupported) == false, "unsupported bundle probe cached true")
        expect(model.bundles.supportsRamdisk(unsupported) == false, "unsupported bundle probe cached ramdisk true")
        expect(!files.fileExists(atPath: machine.url.appendingPathComponent("config.plist").path), "phyrw wrote config.plist")

        // External process argv parsing (KERN_PROCARGS2 format and flag variants).
        var procArgs = Data()
        var argc = Int32(4)
        withUnsafeBytes(of: &argc) { procArgs.append(contentsOf: $0) }
        procArgs.append(contentsOf: "/usr/local/bin/vphone-hv\0\0\0".utf8)
        procArgs.append(contentsOf: "vphone-hv\0--config\0--enable-feature\0phyrw\0".utf8)
        let parsed = VPhoneLaunchpadDiskHolder.parseProcArgs2(procArgs)
        expect(parsed == ["vphone-hv", "--config", "--enable-feature", "phyrw"], "parseProcArgs2 returned \(String(describing: parsed))")
        expect(VPhoneLaunchpadDiskHolder.enablesPhysRW(in: parsed ?? []), "enablesPhysRW missed --enable-feature phyrw")
        expect(VPhoneLaunchpadDiskHolder.enablesPhysRW(in: ["vphone-hv", "--enable-feature=phyrw"]), "enablesPhysRW missed =phyrw")
        expect(VPhoneLaunchpadDiskHolder.enablesPhysRW(in: ["vphone-hv", "--enable-feature", "other,phyrw"]), "enablesPhysRW missed comma list")
        expect(!VPhoneLaunchpadDiskHolder.enablesPhysRW(in: ["vphone-hv", "--config", "/tmp/phyrw/config.plist"]), "enablesPhysRW falsely matched path")

        library.setPhysRWEnabled(false, for: machine)
        model.bundles.applyPreview(launchFeatureSupport: Dictionary(uniqueKeysWithValues: versions.map { ($0, true) }))
    }

    // MARK: - Repairs

    /// What ends the failure of a creation, and what does not.
    private func repairs() async throws {
        let files = FileManager.default
        let folder = work.appendingPathComponent("repairs")
        var guests: [GuestStandIn] = []
        func expect(_ isTrue: Bool, _ what: String) {
            if !isTrue {
                failures.append("repairs: \(what)")
            }
        }
        func failed(
            _ name: String,
            _ state: VPhoneLaunchpadCreationPipeline.PreviewState = .firstBootFailed,
            _ setUp: (inout VPhoneLaunchpadCreationPipeline.Options) -> Void = { _ in },
        ) throws -> VPhoneLaunchpadCreationPipeline {
            var options = VPhoneLaunchpadPreview.creationOptions
            options.libraryRoot = folder.path
            options.name = name
            options.usesTemplate = false
            setUp(&options)
            let creation = VPhoneLaunchpadCreationPipeline(options: options, bundles: model.bundles, helper: model.helper, library: library)
            creation.applyPreview(state)
            library.applyPreview(creation: creation)
            try files.createDirectory(at: tree(creation), withIntermediateDirectories: true)
            try Data().write(to: creation.machine.url.appendingPathComponent("stays"))
            try library.bind(creation.machine, VPhoneLaunchpadMachineBinding(bundle: model.bundles.defaultVersion!))
            return creation
        }
        func tree(_ creation: VPhoneLaunchpadCreationPipeline) -> URL {
            creation.machine.url.appendingPathComponent("iPhone17,3_27.0_24A435_Restore/Firmware")
        }
        func hasTree(_ creation: VPhoneLaunchpadCreationPipeline) -> Bool {
            files.fileExists(atPath: tree(creation).path)
        }
        /// Whether the failure ends within some refreshes. Each asks the guest.
        func ends(_ creation: VPhoneLaunchpadCreationPipeline) async throws -> Bool {
            for _ in 0 ..< 8 where creation.end?.result != .succeeded {
                await library.refresh()
                try await Task.sleep(for: .milliseconds(200))
            }
            return creation.end?.result == .succeeded && creation.failure == nil && creation.isFinished
        }
        func settle(_ creation: VPhoneLaunchpadCreationPipeline) async throws {
            for _ in 0 ..< 50 where creation.isRunning {
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        func stop(_ creation: VPhoneLaunchpadCreationPipeline) throws {
            try files.removeItem(at: creation.machine.url.appendingPathComponent("stays"))
        }

        let late = try failed("late")
        await library.start(late.machine)
        expect(try await !ends(late), "First Boot passes while the guest does not answer")
        // The machine runs already: a retry only waits for the answer.
        late.start(from: .firstBoot)
        expect(try await !ends(late) && late.isRunning && hasTree(late), "a retry that waits lost the restore files")
        late.cancel()
        try await settle(late)
        expect(late.end?.result == .cancelled && hasTree(late), "a cancelled retry lost the restore files")
        try guests.append(GuestStandIn(late.machine))
        expect(try await ends(late), "First Boot stays failed although the guest answers")
        for _ in 0 ..< 20 where hasTree(late) {
            try await Task.sleep(for: .milliseconds(100))
        }
        expect(!hasTree(late), "the restore files stay after a late answer")
        late.applyPreview(.firstBootFailed)
        late.start(from: .firstBoot)
        try await settle(late)
        expect(late.isFinished && late.failure == nil, "the retry failed: \(late.failure?.message ?? "it still runs")")
        let launches = try String(contentsOf: folder.appendingPathComponent("calls"), encoding: .utf8).split(separator: "\n").count { $0.contains(" vm launch late ") }
        expect(launches == 1, "the machine was started \(launches) times")
        try stop(late)

        let kept = try failed("kept") { $0.keepArtifacts = true }
        await library.start(kept.machine)
        try guests.append(GuestStandIn(kept.machine))
        expect(try await ends(kept) && hasTree(kept), "restore files that were to be kept are gone")
        try stop(kept)

        let bare = try failed("bare") { $0.installsBootstrap = true }
        await library.start(bare.machine)
        try guests.append(GuestStandIn(bare.machine))
        expect(try await !ends(bare) && hasTree(bare), "the missing bootstrap is forgotten")
        try stop(bare)

        // Nobody is asked while something works on the machine.
        let busy = try failed("busy")
        await library.start(busy.machine)
        try guests.append(GuestStandIn(busy.machine))
        busy.applyPreview(.restoring)
        expect(try await !ends(busy) && busy.isRunning && hasTree(busy), "a restore lost its files")
        busy.applyPreview(.firstBootFailed)
        _ = try await library.runMaintenance(VPhoneLaunchpadMaintenanceRun(kind: .updateGuestEnvironment, machine: busy.machine)) { _ in
            expect(try await !ends(busy) && hasTree(busy), "a maintenance run lost the restore files")
            return 0
        }
        expect(try await ends(busy), "First Boot stays failed after a maintenance run")
        try stop(busy)

        // Started outside Launchpad, and stopped while a retry waits.
        let outside = try failed("outside")
        let disk = outside.machine.url.appendingPathComponent("Disk.img")
        try Data().write(to: disk)
        let process = Process()
        process.executableURL = work.appendingPathComponent("vphone-hv")
        try files.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: process.executableURL!)
        // Re-sign ad hoc so macOS 26 AMFI admits a copied platform binary outside /bin.
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["-f", "-s", "-", process.executableURL!.path]
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        process.arguments = ["60"]
        process.standardInput = try FileHandle(forReadingFrom: disk)
        try process.run()
        outside.start(from: .firstBoot)
        try await Task.sleep(for: .seconds(3))
        expect(outside.isRunning, "a machine started outside is not waited for: \(outside.failure?.message ?? "")")
        process.terminate()
        try await settle(outside)
        expect(outside.failure?.message == "The machine stopped before first boot finished.", "a machine that stopped is still waited for: \(outside.failure?.message ?? "")")
        outside.cancel()

        // Its firmware is in the temporary machine a template is built in.
        let templated = try failed("templated", .installFailed) { $0.usesTemplate = true }
        _ = try await library.runMaintenance(VPhoneLaunchpadMaintenanceRun(kind: .installCustomFirmware, machine: templated.buildMachine!)) { _ in 0 }
        expect(templated.end?.result == .failed, "a repair of the temporary machine made the machine asked for")
        withExtendedLifetime(guests) {}
    }

    /// What the stand-in answers to `vm list` for the default library.
    private func list(_ machines: [VPhoneLaunchpadMachinePath]) throws {
        let entries = machines.map { machine in
            #"{"name":"\#(machine.name)","cpuCount":4,"memoryMB":8192,"diskSizeBytes":64000000000,"network":{"mode":"nat","macAddress":"5a:94:ef:12:30:01"}}"#
        }
        let file = URL(fileURLWithPath: library.libraryRoot).appendingPathComponent("list.json")
        try "[\(entries.joined(separator: ","))]".write(to: file, atomically: true, encoding: .utf8)
        for machine in machines {
            try FileManager.default.createDirectory(at: machine.url, withIntermediateDirectories: true)
        }
    }

    // MARK: - Refused

    /// Create must be on before and off after.
    private func refuse(_ name: String, _ setUp: SetUp) async {
        let controls = await NewMachineForm(name, model: model, library: work.path)
        if !controls.canPress("Create") {
            failures.append("\(name): Create is off from the start")
        }
        await setUp(controls)
        await controls.settle(200)
        if controls.canPress("Create") {
            failures.append("\(name): Create stays on")
        }
        controls.close()
        failures += controls.failures
    }

    private func write() throws {
        var text = ""
        for block in blocks {
            let calls = try String(contentsOf: block.library.appendingPathComponent("calls"), encoding: .utf8)
            if calls.isEmpty {
                failures.append("\(block.name): nothing was called")
            }
            text += "== \(block.name)\n" + block.header().map { $0 + "\n" }.joined()
                + calls.replacing(block.library.path, with: "LIBRARY").replacing(/template-[0-9a-f]{8}/, with: "template-ID") + "\n"
        }
        for (index, version) in versions.enumerated() {
            text = text.replacing(/(?m)^\S+/, with: { match in
                match.output == version ? "bundle-\(index)" : String(match.output)
            })
        }
        try text.write(to: work.appendingPathComponent("calls.txt"), atomically: true, encoding: .utf8)
    }
}
