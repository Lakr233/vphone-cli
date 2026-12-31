import AppKit
import VPhoneInterfaceKit

/// Opens the machine menus with the preview's machines.
@main
enum MachineMenusTests {
    static func main() {
        // The preview's stand-ins for what the app reads and runs.
        setenv("VPHONE_LAUNCHPAD_SNAPSHOT_DIR", "/var/empty", 1)
        NSApplication.shared.setActivationPolicy(.accessory)
        Task {
            await MachineMenusRun().run()
        }
        NSApplication.shared.run()
    }
}

final class MachineMenusRun {
    private let model = VPhoneLaunchpadModel()
    private var failures: [String] = []

    /// What every machine's menu has, with its shortcut in the main menu.
    private static let always = [
        "Settings…": "⌘i", "Guest System…": "", "Snapshots…": "⇧⌘s", "Rename…": "", "Clone…": "⌘d", "Export…": "⌘e",
        "Show in Finder": "⇧⌘r", "Delete…": "",
        "Change Core Bundle…": "", "Install Custom Firmware": "", "Update Guest Environment": "", "Mount Guest Disk": "",
        "Open Console": "⌥⌘l", "Show Console Log": "", "Show Patch Log": "", "Show Maintenance Log": "", "Show Creation Steps": "",
    ]
    private static let stopped = ["Start": "⌘↩", "Start Headless": "⌥⌘↩"]
    private static let running = ["Stop": "⇧⌘.", "Terminate": "", "Connect over USB": ""]
    private static let several = [
        "Start": "⌘↩", "Start Headless": "⌥⌘↩", "Stop": "⇧⌘.", "Terminate": "", "Settings…": "⌘i",
        "Change Core Bundle…": "", "Install Custom Firmware": "", "Update Guest Environment": "", "Mount Guest Disk": "",
        "Export…": "⌘e", "Show in Finder": "⇧⌘r", "Delete…": "",
    ]

    func run() async {
        let creation = VPhoneLaunchpadCreationPipeline(
            options: VPhoneLaunchpadPreview.creationOptions,
            bundles: model.bundles,
            helper: model.helper,
            library: model.machines,
        )
        model.bundles.applyPreview(installing: false)
        creation.applyPreview(.restoring)
        model.machines.applyPreview(creation: creation)
        model.usb.applyPreview()

        let machines = model.machines.machines
        let running = machines.filter { model.machines.state(of: $0.path) == .running }
        let stopped = machines.filter { model.machines.state(of: $0.path) == .stopped }
        let busy = machines.filter { !(running + stopped).map(\.path).contains($0.path) }
        guard let first = running.first, let second = stopped.first, let third = busy.first else {
            fatalError("the preview lacks a machine that runs, is stopped or is busy")
        }
        check("running", [first], Self.always.merging(Self.running) { $1 })
        check("stopped", [second], Self.always.merging(Self.stopped) { $1 })
        check("busy", [third], Self.always)
        check("several", [first, second], Self.several)
        menuBar(busy: third)

        failures.forEach { print("FAIL \($0)") }
        print("Machine menus: \(failures.count) failures")
        exit(failures.isEmpty ? 0 : 1)
    }

    // MARK: - A machine's menu

    private func check(_ name: String, _ machines: [VPhoneLaunchpadMachine], _ expected: [String: String]) {
        func menu(_ placement: VPhoneLaunchpadMachineActions.Placement) -> [NSMenuItem] {
            VPhoneLaunchpadMachineActions.items(model: model, machines: machines, placement: placement)
        }
        let full = menu(.full)
        let rows = full.filter { !$0.isSeparatorItem }
        let separators = full.count - rows.count
        if rows.count > 13 {
            failures.append("\(name): \(rows.count) rows")
        }
        if separators > 2 {
            failures.append("\(name): \(separators) separators")
        }
        if full.first?.isSeparatorItem == true || full.last?.isSeparatorItem == true {
            failures.append("\(name): a separator at the end")
        }
        for row in rows where row.action == nil && row.submenu == nil {
            failures.append("\(name): “\(row.title)” only informs")
        }
        compare("\(name) menu", Self.actions(full).map(\.title), Array(expected.keys))
        let maintenance = full.first { $0.title == "Maintenance" }?.submenu?.items ?? []
        if maintenance.first?.title != "Change Core Bundle…" {
            failures.append("\(name): Maintenance begins with “\(maintenance.first?.title ?? "nothing")”")
        }
        if machines.count > 1, maintenance.dropFirst().contains(where: \.isEnabled) {
            failures.append("\(name): Maintenance offers what is for one machine")
        }

        // The main menu has them in Machine and Edit, whose own Delete is this one.
        let main = Self.actions(menu(.machineMenu) + menu(.editMenu))
        compare("\(name) in the main menu", main.map(\.title), expected.keys.filter { $0 != "Delete…" })
        for item in main where Self.shortcut(item) != expected[item.title] {
            failures.append("\(name): “\(item.title)” has “\(Self.shortcut(item))”, not “\(expected[item.title] ?? "")”")
        }
        for item in Self.actions(full) where !item.keyEquivalent.isEmpty {
            failures.append("\(name): “\(item.title)” claims a shortcut outside the main menu")
        }
    }

    private func compare(_ name: String, _ found: [String], _ expected: [String]) {
        if found.sorted() != expected.sorted() {
            let lost = Set(expected).subtracting(found).sorted(), new = Set(found).subtracting(expected).sorted()
            failures.append("\(name): lost \(lost), new \(new), \(found.count) of \(expected.count)")
        }
    }

    /// The items that do something, those in submenus too.
    private static func actions(_ items: [NSMenuItem]) -> [NSMenuItem] {
        items.flatMap { item in item.submenu.map { actions($0.items) } ?? (item.action == nil ? [] : [item]) }
    }

    private static func shortcut(_ item: NSMenuItem) -> String {
        guard !item.keyEquivalent.isEmpty else { return "" }
        let modifiers = item.keyEquivalentModifierMask
        return (modifiers.contains(.option) ? "⌥" : "") + (modifiers.contains(.shift) ? "⇧" : "") + (modifiers.contains(.command) ? "⌘" : "")
            + (item.keyEquivalent == VPhoneShortcut.returnKey ? "↩" : item.keyEquivalent)
    }

    // MARK: - Menu bar

    private func menuBar(busy: VPhoneLaunchpadMachine) {
        let few = VPhoneLaunchpadStatusItem.machineItems(model) {}
        compare("menu bar", few.map(\.title), model.machines.machines.map(\.name))
        let activity = few.first { $0.title == busy.name }?.subtitle
        if activity?.isEmpty != false {
            failures.append("menu bar: \(busy.name) does not say what it is busy with")
        }

        let more = (1 ... 12).map { index in
            var machine = try! JSONDecoder().decode(VPhoneLaunchpadMachine.self, from: Data(#"""
            {"name":"more-\#(index)","cpuCount":4,"memoryMB":8192,"diskSizeBytes":64000000000,"network":{"mode":"nat","macAddress":"5a:94:ef:12:30:01"}}
            """#.utf8))
            machine.libraryRoot = busy.libraryRoot
            return machine
        }
        model.machines.applyPreview(adding: more)
        let many = VPhoneLaunchpadStatusItem.machineItems(model) {}
        let machines = model.machines.machines
        let up = machines.filter { model.machines.state(of: $0.path) != .stopped }.map(\.name)
        compare("long menu bar", many.map(\.title), up + ["Stopped"])
        compare("stopped machines", many.last?.submenu?.items.map(\.title) ?? [], machines.map(\.name).filter { !up.contains($0) })
    }
}
