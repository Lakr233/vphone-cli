import Foundation
import IOKit
import VPhoneCoreKit

/// Why a dongle could not be found again or opened. The text is what the boot choice shows as
/// the dongle's owner.
struct VPhoneUSBDongleError: Error, CustomStringConvertible {
    let description: String
}

/// The USB Bluetooth dongles plugged into the Mac, read from the IOKit registry.
@MainActor enum VPhoneUSBBluetoothDongles {
    // MARK: - Registry keys

    private static let deviceClass = "IOUSBHostDevice"
    private static let interfaceClass = "IOUSBHostInterface"
    /// Wireless controller, RF controller, Bluetooth programming interface.
    private static let bluetoothTriple: [Int] = [0xe0, 0x01, 0x01]

    // MARK: - Enumeration

    /// Every plugged-in dongle in stable order, with its owner. Opens nothing.
    static func present() -> [VPhoneBluetoothDongle] {
        var dongles: [VPhoneBluetoothDongle] = []
        forEachDevice { device in
            guard isBluetooth(device) else { return }
            dongles.append(dongle(for: device))
        }
        return dongles.sorted(by: VPhoneBluetoothDongle.stableOrder)
    }

    /// Finds `dongle` again by vendor id, product id and serial number, preferring the one at its
    /// location, and opens it plainly. Throws `claimed by <owner>` when something holds it.
    static func open(_ dongle: VPhoneBluetoothDongle) throws -> VPhoneIOUSBHostTransport {
        var match: io_service_t = IO_OBJECT_NULL
        defer { if match != IO_OBJECT_NULL { IOObjectRelease(match) } }
        forEachDevice { device in
            let candidate = self.dongle(for: device)
            guard candidate.hasSameIdentity(as: dongle) else { return }
            if match == IO_OBJECT_NULL || candidate.locationID == dongle.locationID {
                if match != IO_OBJECT_NULL { IOObjectRelease(match) }
                IOObjectRetain(device)
                match = device
            }
        }
        guard match != IO_OBJECT_NULL else {
            throw VPhoneUSBDongleError(description: "\(dongle.label) is no longer plugged in")
        }
        if let owner = VPhoneBluetoothDongle.owner(of: registryEntry(for: match)) {
            throw VPhoneUSBDongleError(description: "claimed by \(owner)")
        }
        return try VPhoneIOUSBHostTransport(service: match)
    }

    // MARK: - Devices

    /// Calls `body` with each `IOUSBHostDevice`, releasing it afterwards.
    private static func forEachDevice(_ body: (io_service_t) -> Void) {
        var iterator: io_iterator_t = IO_OBJECT_NULL
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(deviceClass), &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        while case let device = IOIteratorNext(iterator), device != IO_OBJECT_NULL {
            body(device)
            IOObjectRelease(device)
        }
    }

    /// Calls `body` with each child of `entry` in the service plane, releasing it afterwards.
    static func forEachChild(of entry: io_registry_entry_t, _ body: (io_registry_entry_t) -> Void) {
        var children: io_iterator_t = IO_OBJECT_NULL
        guard IORegistryEntryGetChildIterator(entry, kIOServicePlane, &children) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(children) }
        while case let child = IOIteratorNext(children), child != IO_OBJECT_NULL {
            body(child)
            IOObjectRelease(child)
        }
    }

    static func isInterface(_ entry: io_registry_entry_t) -> Bool {
        IOObjectConformsTo(entry, interfaceClass) != 0
    }

    /// The device triple or any interface triple is Bluetooth.
    private static func isBluetooth(_ device: io_service_t) -> Bool {
        let triple = { (entry: io_registry_entry_t, prefix: String) in
            ["Class", "SubClass", "Protocol"].map { integer(entry, "b\(prefix)\($0)") ?? -1 }
        }
        if triple(device, "Device") == bluetoothTriple { return true }
        var found = false
        forEachChild(of: device) { child in
            if !found, isInterface(child), triple(child, "Interface") == bluetoothTriple { found = true }
        }
        return found
    }

    private static func dongle(for device: io_service_t) -> VPhoneBluetoothDongle {
        VPhoneBluetoothDongle(
            vendorID: UInt16(truncatingIfNeeded: integer(device, "idVendor") ?? 0),
            productID: UInt16(truncatingIfNeeded: integer(device, "idProduct") ?? 0),
            serialNumber: string(device, "kUSBSerialNumberString") ?? string(device, "USB Serial Number") ?? "",
            locationID: UInt32(truncatingIfNeeded: integer(device, "locationID") ?? 0),
            productName: string(device, "kUSBProductString") ?? string(device, "USB Product Name") ?? "Bluetooth dongle",
            owner: VPhoneBluetoothDongle.owner(of: registryEntry(for: device)),
        )
    }

    /// The device, its children and its interfaces' children, as the owner rules read them.
    private static func registryEntry(for device: io_service_t) -> VPhoneUSBRegistryEntry {
        var children: [VPhoneUSBRegistryEntry] = []
        forEachChild(of: device) { child in
            let interface = isInterface(child)
            var grandchildren: [VPhoneUSBRegistryEntry] = []
            if interface {
                forEachChild(of: child) { grandchildren.append(entry(for: $0, isInterface: false, children: [])) }
            }
            children.append(entry(for: child, isInterface: interface, children: grandchildren))
        }
        return entry(for: device, isInterface: false, children: children)
    }

    private static func entry(for object: io_registry_entry_t, isInterface: Bool, children: [VPhoneUSBRegistryEntry]) -> VPhoneUSBRegistryEntry {
        VPhoneUSBRegistryEntry(
            className: IOObjectCopyClass(object).takeRetainedValue() as String,
            isInterface: isInterface,
            exclusiveOwner: string(object, "UsbExclusiveOwner"),
            isUserClient: IOObjectConformsTo(object, "IOUserClient") != 0,
            userClientCreator: string(object, "IOUserClientCreator"),
            children: children,
        )
    }

    // MARK: - Properties

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func integer(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        (property(entry, key) as? NSNumber)?.intValue
    }

    private static func string(_ entry: io_registry_entry_t, _ key: String) -> String? {
        property(entry, key) as? String
    }
}
