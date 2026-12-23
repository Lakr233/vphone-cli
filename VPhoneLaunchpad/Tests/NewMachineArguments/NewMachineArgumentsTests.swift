import AppKit
import VPhoneInterfaceKit

/// Writes down what New Machine and a machine's settings ask `vphone-cli` and
/// the helper for, one block for each way they are set up.
@main
enum NewMachineArgumentsTests {
    static func main() {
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
