import AppKit
import VPhoneInterfaceKit

/// Opens the forms of Launchpad with the preview's data and takes each through
/// its states. Fails when the height of the content changes on the way, a row
/// moves, or a line of the console shows, and ends at any exception of AppKit.
/// `FORM_PICTURES=<folder>` also draws each state.
@main
enum FormHeightTests {
    static func main() {
        // The preview's stand-ins for what the app reads and runs.
        setenv("VPHONE_LAUNCHPAD_SNAPSHOT_DIR", "/var/empty", 1)
        endAtExceptions()
        NSApplication.shared.setActivationPolicy(.accessory)
        Task {
            await FormHeightRun().run()
        }
        NSApplication.shared.run()
    }

    /// AppKit catches an exception in a form and goes on, and the test would
    /// wait for good or pass. The crash names no reason, so each exception is
    /// printed as it is raised.
    private static func endAtExceptions() {
        UserDefaults.standard.register(defaults: ["NSApplicationCrashOnExceptions": true])
        _ = objc_setExceptionPreprocessor { raised in
            if let exception = raised as? NSException {
                fputs("exception \(exception.name.rawValue): \(exception.reason ?? "")\n", stderr)
            }
            return raised
        }
    }
}

// MARK: - Run

final class FormHeightRun {
    typealias Preview = VPhoneLaunchpadPreview

    let model = VPhoneLaunchpadModel()
    var failures: [String] = []
    private var checked = 0
    let only = ProcessInfo.processInfo.environment["FORM_ONLY"]

    var library: VPhoneLaunchpadMachineLibrary {
        model.machines
    }

    func run() async {
        let creation = VPhoneLaunchpadCreationPipeline(
            options: Preview.creationOptions,
            bundles: model.bundles,
            helper: model.helper,
            library: library,
        )
        model.helper.applyPreview(.ready("1"))
        model.host.applyPreview(blocked: false)
        model.bundles.applyPreview(installing: false)
        creation.applyPreview(.restoring)
        library.applyPreview(creation: creation)

        await stateRow()
        await inspector(creation)
        await newMachine()
        await advancedOptions()
        await machineSettings()
        await patchSettings()
        await creating(creation)
        await guestSystem()
        await coreBundleInstall()
        await usbClient()
        await softwareUpdate()
        await hostSetup()
        await names()
        await noteKeys()
        await firmware()
        await templates()
        await snapshots()

        for failure in failures {
            print("FAIL \(failure)")
        }
        print("\(checked) forms, \(failures.count) failures")
        exit(failures.isEmpty ? 0 : 1)
    }

    /// `check` is called once per state; the form is closed at the end.
    func form(
        _ name: String,
        size: NSSize? = nil,
        _ make: () -> NSViewController,
        states: (FormStage) async -> Void,
    ) async {
        if let only, !name.contains(only) { return }
        let stage = FormStage(name, size: size, make())
        await states(stage)
        stage.close()
        checked += 1
        failures += stage.failures
    }

    static func controller(_ content: NSView) -> NSViewController {
        let controller = NSViewController()
        controller.view = NSView()
        controller.view.embed(content)
        return controller
    }

    static func all<View: NSView>(_: View.Type, in view: NSView) -> [View] {
        view.subviews.flatMap { (($0 as? View).map { [$0] } ?? []) + all(View.self, in: $0) }
    }

    static func first<View: NSView>(_: View.Type, in view: NSView) -> View? {
        for child in view.subviews {
            if let found = child as? View ?? first(View.self, in: child) { return found }
        }
        return nil
    }
}
