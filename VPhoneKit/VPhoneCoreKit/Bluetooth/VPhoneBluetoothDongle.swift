import Foundation

/// A USB Bluetooth dongle plugged into the Mac, as the IOKit registry shows it.
public struct VPhoneBluetoothDongle: Sendable, Equatable {
    public let vendorID: UInt16, productID: UInt16, serialNumber: String, locationID: UInt32, productName: String
    /// Who holds the dongle; nil when it is free.
    public let owner: String?

    public init(vendorID: UInt16, productID: UInt16, serialNumber: String, locationID: UInt32, productName: String, owner: String?) {
        self.vendorID = vendorID
        self.productID = productID
        self.serialNumber = serialNumber
        self.locationID = locationID
        self.productName = productName
        self.owner = owner
    }

    public var isClaimed: Bool {
        owner != nil
    }

    /// "<productName> (vvvv:pppp, serial <serialNumber or none>, location 0xllllllll)", lower-case hex.
    public var label: String {
        let serial = serialNumber.isEmpty ? "none" : serialNumber
        return "\(productName) (\(Self.hex(vendorID, digits: 4)):\(Self.hex(productID, digits: 4)), "
            + "serial \(serial), location 0x\(Self.hex(locationID, digits: 8)))"
    }

    public func claimed(by owner: String) -> VPhoneBluetoothDongle {
        VPhoneBluetoothDongle(
            vendorID: vendorID, productID: productID, serialNumber: serialNumber,
            locationID: locationID, productName: productName, owner: owner,
        )
    }

    /// Same vendor id, product id and serial number.
    public func hasSameIdentity(as other: VPhoneBluetoothDongle) -> Bool {
        vendorID == other.vendorID && productID == other.productID && serialNumber == other.serialNumber
    }

    /// Vendor id, then product id, then serial number, then location id, ascending.
    public static func stableOrder(_ a: VPhoneBluetoothDongle, _ b: VPhoneBluetoothDongle) -> Bool {
        if a.vendorID != b.vendorID { return a.vendorID < b.vendorID }
        if a.productID != b.productID { return a.productID < b.productID }
        if a.serialNumber != b.serialNumber { return a.serialNumber < b.serialNumber }
        return a.locationID < b.locationID
    }

    /// The composite driver that publishes a device's interfaces; every free dongle has one.
    static let compositeDriverClass = "AppleUSBHostCompositeDevice"

    /// Who holds `device`, first match wins: the device's exclusive owner; for each interface its
    /// exclusive owner, then its first child's user-client creator or driver class; the class of
    /// any other device driver child except the composite driver. A user client directly under the
    /// device never holds it: a browser keeps one on every USB device without stopping a plain
    /// open. Nil when none holds it.
    public static func owner(of device: VPhoneUSBRegistryEntry) -> String? {
        if let owner = device.exclusiveOwner { return owner }
        for interface in device.children where interface.isInterface {
            if let owner = interface.exclusiveOwner { return owner }
            // Any child of an interface holds it, so the first one decides.
            if let child = interface.children.first {
                guard child.isUserClient else { return "driver \(child.className)" }
                return child.userClientCreator ?? "user client \(child.className)"
            }
        }
        for child in device.children where !child.isInterface && !child.isUserClient {
            if child.className != compositeDriverClass { return "driver \(child.className)" }
        }
        return nil
    }

    private static func hex(_ value: some BinaryInteger, digits: Int) -> String {
        let text = String(value, radix: 16)
        return String(repeating: "0", count: max(0, digits - text.count)) + text
    }
}

/// One IOKit registry entry under a USB device: the device itself, an interface, or a driver or
/// user client attached to either.
public struct VPhoneUSBRegistryEntry: Sendable, Equatable {
    public let className: String, isInterface: Bool, exclusiveOwner: String?, isUserClient: Bool, userClientCreator: String?
    public let children: [VPhoneUSBRegistryEntry]

    public init(className: String, isInterface: Bool = false, exclusiveOwner: String? = nil, isUserClient: Bool = false, userClientCreator: String? = nil, children: [VPhoneUSBRegistryEntry] = []) {
        self.className = className
        self.isInterface = isInterface
        self.exclusiveOwner = exclusiveOwner
        self.isUserClient = isUserClient
        self.userClientCreator = userClientCreator
        self.children = children
    }
}

/// What vphone-vm does at boot with the dongles that are plugged in.
public enum VPhoneBluetoothDongleChoice: Sendable, Equatable {
    case use(VPhoneBluetoothDongle), choose([VPhoneBluetoothDongle]), confirmClaimed([VPhoneBluetoothDongle]), confirmNone, fail(String)

    /// The boot decision for `present`, sorted with `stableOrder` first. Only free dongles count:
    /// one free is used, more than one free is a chooser (window) or the first free (headless).
    public static func resolve(_ present: [VPhoneBluetoothDongle], headless: Bool) -> Self {
        let sorted = present.sorted(by: VPhoneBluetoothDongle.stableOrder)
        guard !sorted.isEmpty else {
            return headless ? .fail("no USB Bluetooth dongle is plugged in") : .confirmNone
        }
        let free = sorted.filter { !$0.isClaimed }
        guard let first = free.first else {
            if !headless { return .confirmClaimed(sorted) }
            let held = sorted.map { "\($0.label) by \($0.owner ?? "")" }.joined(separator: "; ")
            return .fail("every USB Bluetooth dongle is in use: \(held)")
        }
        if free.count == 1 || headless { return .use(first) }
        return .choose(free)
    }
}
