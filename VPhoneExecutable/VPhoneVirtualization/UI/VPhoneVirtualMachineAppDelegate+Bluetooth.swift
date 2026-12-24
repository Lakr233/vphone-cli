import AppKit
import Foundation
import VPhoneCoreKit

extension VPhoneVirtualMachineAppDelegate {
    // MARK: - Bluetooth controller

    @MainActor
    func connectBluetooth() {
        if let bluetoothHCIServer {
            bluetoothHCIServer.guestDidConnect()
        } else {
            bluetoothIdentity?.synchronize(nil)
        }
    }

    typealias BluetoothController = (backend: any VPhoneHCIBackend, capture: VPhoneBTSnoopWriter?)

    func bluetoothPreference(for vm: VPhoneVirtualMachine) -> VPhoneBluetoothPreference {
        VPhoneBluetoothPreference(machine: vm.ecidHex)
    }

    /// The Bluetooth controller the VM boots with, opened, and its capture writer when capture is
    /// on, or nil to boot without one. A window asks when there is no single free dongle; a
    /// headless VM takes the first free one or fails. Throws when the user cancels or no dongle
    /// can be used headless.
    @MainActor
    func selectBluetoothController(
        for vm: VPhoneVirtualMachine, machineDirectory: URL,
    ) async throws -> BluetoothController? {
        guard !command.dfu, vm.usesHardwareBluetooth else { return nil }
        let vmName = VPhoneDockName.name(forConfig: command.config)
        func serial(_ backend: VPhoneSerialHCIBackend) async throws -> BluetoothController {
            let capture = try await createCapture(
                for: vm, in: machineDirectory, closingOnFailure: backend, vmName: vmName,
            )
            return (backend, capture)
        }
        if let path = command.bluetoothSerial {
            return try await serial(VPhoneSerialHCIBackend(path: path))
        }
        if let raw = command.bluetoothTCP {
            guard let endpoint = VPhoneBluetoothTCPEndpoint.parse(raw) else {
                throw VPhoneVirtualMachineError.bluetoothDongleUnavailable(
                    "`--bluetooth-tcp` requires host:port with a nonzero port", vmName: vmName,
                )
            }
            if !endpoint.isLoopback {
                print("[bluetooth-hci] warning: \(endpoint.displayAddress) is not a loopback address; H4 TCP carries plaintext pairing keys and ACL data")
            }
            let backend = VPhoneTCPHCIBackend(endpoint: endpoint)
            let capture = try await createCapture(
                for: vm, in: machineDirectory, closingOnFailure: backend, vmName: vmName,
            )
            print("[bluetooth-hci] using TCP H4 at \(endpoint.displayAddress)")
            return (backend, capture)
        }
        let preference = bluetoothPreference(for: vm)
        var present = VPhoneUSBBluetoothDongles.present()
        let usbAvailable = present.contains { !$0.isClaimed }
        let saved = preference.selected != nil
        if saved || (!command.noGraphics && !usbAvailable) {
            var ports = VPhoneBluetoothSerialPort.present()
            if let port = preference.resolve(in: ports) {
                let backend: VPhoneSerialHCIBackend?
                do {
                    backend = try VPhoneSerialHCIBackend(path: port.path)
                } catch {
                    if command.noGraphics { throw error }
                    print("[bluetooth-hci] \(error)")
                    ports.removeAll { $0 == port }
                    backend = nil
                }
                if let backend { return try await serial(backend) }
            }
            if command.noGraphics {
                throw VPhoneVirtualMachineError.bluetoothDongleUnavailable(
                    "The saved serial controller is unavailable.", vmName: vmName,
                )
            }
            if saved || !ports.isEmpty {
                guard let choice = await VPhoneBluetoothControllerPicker.atBoot(
                    ports: ports, usbAvailable: usbAvailable, unavailable: saved,
                ) else { throw VPhoneVirtualMachineError.bluetoothBootDeclined(vmName: vmName) }
                switch choice {
                case .off:
                    // Booting without the controller once keeps the saved selection.
                    return nil
                case .usb:
                    preference.save(nil)
                case let .serial(port):
                    let backend = try VPhoneSerialHCIBackend(path: port.path)
                    backend.onFirstReset = { preference.save(port) }
                    return try await serial(backend)
                }
            }
        }
        while true {
            let dongle: VPhoneBluetoothDongle
            switch VPhoneBluetoothDongleChoice.resolve(present, headless: command.noGraphics) {
            case let .use(chosen):
                dongle = chosen
            case let .choose(dongles):
                guard let chosen = await chooseBluetoothDongle(from: dongles) else {
                    throw VPhoneVirtualMachineError.bluetoothBootDeclined(vmName: vmName)
                }
                dongle = chosen
            case .confirmNone:
                return try await confirmBootWithoutBluetooth(
                    title: "No Bluetooth Dongle",
                    message: "Hardware Bluetooth is on for this VM, but no USB Bluetooth dongle is plugged in. Boot without Bluetooth?",
                    vmName: vmName,
                )
            case let .confirmClaimed(dongles):
                let lines = dongles
                    .map { VPhoneLocalization.format("%@ is in use by %@.", $0.label, $0.owner ?? "") }
                    .joined(separator: "\n")
                return try await confirmBootWithoutBluetooth(
                    title: "Bluetooth Dongle In Use",
                    message: VPhoneLocalization.format("%@ Boot without Bluetooth?", lines),
                    vmName: vmName,
                )
            case let .fail(reason):
                throw VPhoneVirtualMachineError.bluetoothDongleUnavailable(reason, vmName: vmName)
            }
            let transport: VPhoneIOUSBHostTransport
            do {
                transport = try VPhoneUSBBluetoothDongles.open(dongle)
            } catch {
                // Each failed open claims one more dongle, so the loop ends.
                let claimed = dongle.claimed(by: "\(error)")
                present = present.map { $0 == dongle ? claimed : $0 }
                continue
            }
            print("[bluetooth-hci] using \(dongle.label)")
            let backend = VPhoneUSBHCIBackend(
                transport: transport, reopen: { try VPhoneUSBBluetoothDongles.open(dongle) },
            )
            let capture = try await createCapture(
                for: vm, in: machineDirectory, closingOnFailure: backend, vmName: vmName,
            )
            return (backend, capture)
        }
    }

    /// The capture writer when capture is on, created before the VM starts, or nil when capture
    /// is off or the user continues without it. When the file cannot be created, a headless VM
    /// fails and a window asks; a failure or Cancel closes `transport` and throws.
    @MainActor
    func createCapture(
        for vm: VPhoneVirtualMachine, in machineDirectory: URL,
        closingOnFailure transport: any VPhoneHCIBackend, vmName: String,
    ) async throws -> VPhoneBTSnoopWriter? {
        guard vm.capturesBluetooth else { return nil }
        let url = machineDirectory.appendingPathComponent(VPhoneBluetoothHCIServer.captureFileName)
        do {
            let writer = try VPhoneBTSnoopWriter(url: url)
            do {
                try VPhoneInvokingUser.current?.restoreOwnership(at: url)
            } catch {
                writer.close()
                throw error
            }
            print("[bluetooth-hci] capture \(url.path)")
            return writer
        } catch {
            let confirmed: Bool? = if command.noGraphics {
                nil
            } else {
                await withCheckedContinuation { continuation in
                    VPhoneAlert.present(
                        title: "Cannot Record Bluetooth Capture",
                        message: VPhoneLocalization.format(
                            "%@ cannot be created: %@. Continue without capture?", url.path, "\(error)",
                        ),
                        style: .warning,
                        buttons: ["Continue Without Capture", "Cancel"],
                    ) { continuation.resume(returning: $0 == .alertFirstButtonReturn) }
                }
            }
            switch VPhoneBluetoothCaptureChoice.resolve(headless: command.noGraphics, confirmed: confirmed) {
            case .continueWithoutCapture:
                print("[bluetooth-hci] booting without capture")
                return nil
            case .cancel, .fail:
                transport.close()
                throw VPhoneVirtualMachineError.bluetoothCaptureUnavailable(
                    path: url.path, reason: "\(error)", vmName: vmName,
                )
            }
        }
    }

    /// Asks to boot without Bluetooth: nil to boot, a throw for Cancel.
    @MainActor
    func confirmBootWithoutBluetooth(
        title: String, message: String, vmName: String,
    ) async throws -> BluetoothController? {
        let response = await withCheckedContinuation { continuation in
            VPhoneAlert.present(
                title: title, message: message, style: .warning,
                buttons: ["Boot Without Bluetooth", "Cancel"],
            ) { continuation.resume(returning: $0) }
        }
        guard response == .alertFirstButtonReturn else {
            throw VPhoneVirtualMachineError.bluetoothBootDeclined(vmName: vmName)
        }
        print("[bluetooth-hci] booting without Bluetooth")
        return nil
    }

    /// The free dongle picked in the chooser, or nil for Cancel. `dongles` holds only free ones.
    @MainActor
    func chooseBluetoothDongle(from dongles: [VPhoneBluetoothDongle]) async -> VPhoneBluetoothDongle? {
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 340, height: 26), pullsDown: false)
        picker.addItems(withTitles: dongles.map(\.label))
        let alert = NSAlert()
        alert.messageText = VPhoneLocalization.text("Choose a Bluetooth Dongle")
        alert.informativeText = VPhoneLocalization.text("More than one free USB Bluetooth dongle is plugged in.")
        alert.addButton(withTitle: VPhoneLocalization.text("Boot"))
        alert.addButton(withTitle: VPhoneLocalization.text("Cancel")).keyEquivalent = "\u{1b}"
        alert.accessoryView = picker
        let response = await withCheckedContinuation { continuation in
            VPhoneAlert.present(alert) { continuation.resume(returning: $0) }
        }
        guard response == .alertFirstButtonReturn, picker.indexOfSelectedItem >= 0 else { return nil }
        return dongles[picker.indexOfSelectedItem]
    }

}
