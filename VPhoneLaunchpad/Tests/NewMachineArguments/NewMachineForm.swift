import AppKit
import VPhoneInterfaceKit

/// New Machine with the test's catalog.
final class NewMachineForm: FormControls {
    let form: VPhoneLaunchpadNewMachineForm
    private var page: NSWindow?
    private let created: Created

    private final class Created {
        var machine: VPhoneLaunchpadMachinePath?
    }

    init(_ name: String, model: VPhoneLaunchpadModel, library: String) async {
        let created = Created()
        self.created = created
        let controller = VPhoneLaunchpadNewMachineController(model: model) { created.machine = $0 }
        form = Mirror(reflecting: controller).children.first { $0.label == "form" }!.value as! VPhoneLaunchpadNewMachineForm
        super.init(name)
        open(controller)
        await settle(300)
        await useCatalog()
        form.location = library
        await type("Name", "Apricot")
        // Half of this Mac's cores otherwise.
        form.cpu = 4
        await settle()
    }

    /// The test's catalog in place of the preview's, also after another Core
    /// Bundle was chosen, which reads its own.
    func useCatalog() async {
        form.catalog = NewMachineFixtures.catalog
        form.choose("iPhone17,3")
        await settle()
    }

    /// A page of Advanced Options.
    func open(_ page: VPhoneLaunchpadNewMachineController.Page) async {
        if let page = self.page {
            close(page)
        }
        let controller = NSViewController()
        controller.view = NSView()
        controller.view.embed(VPhoneLaunchpadNewMachineAdvancedView(page: page, form: form))
        controller.view.width(520)
        controller.view.height(900)
        self.page = open(controller)
        await settle()
    }

    /// Chooses a preset, and waits until its patches are read.
    func preset(_ title: String) async {
        await choose("Preset", title)
        await settle(200)
    }

    /// Turns boxes of Patch Settings… over, and presses Done.
    func editPatches(_ patches: [String]) async {
        let editor = VPhoneLaunchpadPatchSettingsController(
            model: form.model, initial: form.patches, bundleVersion: form.bundleVersion,
        ) { [form] in form.choosePatches($0) }
        let window = open(editor)
        window.setContentSize(NSSize(width: 900, height: 680))
        await settle(500)
        let table = Self.all(NSTableView.self, in: editor.view).first
        for patch in patches {
            let row = table.flatMap { table in
                (0 ..< table.numberOfRows).first { row in
                    (0 ..< table.numberOfColumns).contains { column in
                        guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) else { return false }
                        return ((Self.all(NSTextField.self, in: cell) + [cell as? NSTextField].compactMap(\.self)).contains { $0.stringValue == patch })
                    }
                }
            }
            guard let table, let row, let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true),
                  let box = Self.all(NSButton.self, in: cell).first ?? cell as? NSButton, box.isEnabled
            else {
                failures.append("\(name): there is no box for “\(patch)”")
                continue
            }
            box.performClick(nil)
            await settle()
        }
        await press("Done")
        await settle(200)
        close(window)
    }

    /// Unchecks apps under Choose….
    func keepApps(_ apps: [String]) async {
        await press("Choose…")
        await settle(300)
        let popover = NSApp.windows.filter { window in !windows.contains { $0 === window } }
        let boxes = popover.compactMap(\.contentView).flatMap { Self.all(NSButton.self, in: $0) }
        for app in apps {
            guard let box = boxes.first(where: { $0.title == app && $0.state == .on }) else {
                failures.append("\(name): “\(app)” cannot be kept")
                continue
            }
            box.performClick(nil)
        }
        await settle()
    }

    /// Create, once it is on.
    func create() async -> VPhoneLaunchpadCreationPipeline? {
        guard await press("Create") else {
            failures.append("\(name): \(form.nameProblem ?? form.advancedProblem?.text ?? "no firmware")")
            return nil
        }
        guard let pipeline = created.machine.flatMap({ form.model.machines.creations[$0] }) else {
            failures.append("\(name): nothing was created")
            return nil
        }
        return pipeline
    }
}
