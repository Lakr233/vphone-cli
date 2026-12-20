import AppKit
import VPhoneCoreKit

@MainActor
enum VPhoneBluetoothControllerPicker {
    enum Choice {
        case off, usb, serial(VPhoneBluetoothSerialPort)

        var port: VPhoneBluetoothSerialPort? {
            if case let .serial(port) = self { return port }
            return nil
        }

        var title: String {
            switch self {
            case .off: VPhoneLocalization.text("Off")
            case .usb: VPhoneLocalization.text("USB Bluetooth Dongle (Automatic)")
            case let .serial(port): "\(port.product) — \(port.path)"
            }
        }
    }

    static func settings(config: URL, preference: VPhoneBluetoothPreference) async {
        do {
            let manifest = try VPhoneVirtualMachineManifest.load(from: config)
            let ports = VPhoneBluetoothSerialPort.present()
            let selected = preference.resolve(in: ports)
            let choices: [Choice] = [.off, .usb] + ports.map(Choice.serial)
            let index = manifest.usesHardwareBluetooth ? (ports.firstIndex { $0 == selected }.map { $0 + 2 } ?? 1) : 0
            guard let choice = await pick(
                choices, selected: index, atBoot: false,
                unavailable: preference.selected != nil && selected == nil
            ) else { return }
            let enabled = if case .off = choice { false } else { true }
            // The user may have changed other settings while the sheet was open.
            let current = try VPhoneVirtualMachineManifest.load(from: config)
            if current.usesHardwareBluetooth != enabled {
                try current.updating(hardwareBluetooth: enabled).write(to: config)
                try VPhoneHostFilePermissions.makeAccessible(at: config)
            }
            preference.save(choice.port)
        } catch {
            VPhoneAlert.present(title: "Unable to Save Bluetooth Settings", message: error.localizedDescription, style: .warning)
        }
    }

    /// A serial adapter may be connected to unrelated hardware. Only list it
    /// as an alternative when USB selection would otherwise fail, or when the
    /// saved controller can't be opened. Never infer HCI from a USB UART.
    static func atBoot(
        ports: [VPhoneBluetoothSerialPort], usbAvailable: Bool, unavailable: Bool,
    ) async -> Choice? {
        var choices: [Choice] = usbAvailable ? [.usb] : []
        choices += ports.map(Choice.serial)
        return await pick(choices, selected: 0, atBoot: true, unavailable: unavailable)
    }

    private static func pick(_ choices: [Choice], selected: Int, atBoot: Bool, unavailable: Bool) async -> Choice? {
        let alert = NSAlert()
        alert.messageText = VPhoneLocalization.text("Bluetooth Controller")
        var lines = [String]()
        if unavailable {
            lines.append(VPhoneLocalization.text("The saved serial controller is unavailable."))
        } else if atBoot {
            lines.append(VPhoneLocalization.text("No USB Bluetooth dongle is available."))
        }
        if !choices.isEmpty {
            lines.append(VPhoneLocalization.text("Only select a serial device running Bluetooth H4 firmware at 921600 baud. This Mac remembers your choice for this VM."))
        }
        if !atBoot {
            lines.append(VPhoneLocalization.text("Stop and start the VM to apply changes."))
        }
        alert.informativeText = lines.joined(separator: "\n\n")
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 420, height: 26), pullsDown: false)
        if !choices.isEmpty {
            picker.addItems(withTitles: choices.map(\.title))
            picker.selectItem(at: selected)
            alert.accessoryView = picker
            alert.addButton(withTitle: VPhoneLocalization.text(atBoot ? "Use Controller" : "Save"))
        }
        if atBoot { alert.addButton(withTitle: VPhoneLocalization.text("Boot Without Bluetooth")) }
        alert.addButton(withTitle: VPhoneLocalization.text("Cancel")).keyEquivalent = "\u{1b}"
        let response = await withCheckedContinuation { continuation in
            VPhoneAlert.present(alert) { continuation.resume(returning: $0) }
        }
        if atBoot, response == (choices.isEmpty ? .alertFirstButtonReturn : .alertSecondButtonReturn) { return .off }
        guard response == .alertFirstButtonReturn, choices.indices.contains(picker.indexOfSelectedItem) else { return nil }
        return choices[picker.indexOfSelectedItem]
    }
}
