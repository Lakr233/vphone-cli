import Foundation
import Testing
@testable import VPhoneCoreKit

struct VPhoneBluetoothDongleTests {
    private func dongle(
        vendor: UInt16 = 0x0a12, product: UInt16 = 0x0001, serial: String = "S1",
        location: UInt32 = 0x0110_0000, name: String = "CSR8510 A10", owner: String? = nil,
    ) -> VPhoneBluetoothDongle {
        VPhoneBluetoothDongle(vendorID: vendor, productID: product, serialNumber: serial, locationID: location, productName: name, owner: owner)
    }

    private func device(_ children: [VPhoneUSBRegistryEntry], exclusiveOwner: String? = nil) -> VPhoneUSBRegistryEntry {
        VPhoneUSBRegistryEntry(className: "IOUSBHostDevice", exclusiveOwner: exclusiveOwner, children: children)
    }

    private func interface(_ children: [VPhoneUSBRegistryEntry] = [], exclusiveOwner: String? = nil) -> VPhoneUSBRegistryEntry {
        VPhoneUSBRegistryEntry(className: "IOUSBHostInterface", isInterface: true, exclusiveOwner: exclusiveOwner, children: children)
    }

    private let composite = VPhoneUSBRegistryEntry(className: "AppleUSBHostCompositeDevice")

    // MARK: - Label, order, identity

    @Test func `label with a serial number`() {
        #expect(dongle(vendor: 0x0A12, product: 0x0001, serial: "ABC123", location: 0x0110_0000).label
            == "CSR8510 A10 (0a12:0001, serial ABC123, location 0x01100000)")
    }

    @Test func `label without a serial number`() {
        #expect(dongle(vendor: 0x0BDA, product: 0xA725, serial: "", location: 0x1F, name: "Bluetooth dongle").label
            == "Bluetooth dongle (0bda:a725, serial none, location 0x0000001f)")
    }

    @Test func `stable order compares vendor, product, serial, then location`() {
        let pairs: [(VPhoneBluetoothDongle, VPhoneBluetoothDongle)] = [
            (dongle(vendor: 1, product: 9, serial: "Z", location: 9), dongle(vendor: 2, product: 1, serial: "A", location: 1)),
            (dongle(vendor: 1, product: 1, serial: "Z", location: 9), dongle(vendor: 1, product: 2, serial: "A", location: 1)),
            (dongle(vendor: 1, product: 1, serial: "A", location: 9), dongle(vendor: 1, product: 1, serial: "B", location: 1)),
            (dongle(vendor: 1, product: 1, serial: "A", location: 1), dongle(vendor: 1, product: 1, serial: "A", location: 2)),
        ]
        for (lower, higher) in pairs {
            #expect(VPhoneBluetoothDongle.stableOrder(lower, higher))
            #expect(!VPhoneBluetoothDongle.stableOrder(higher, lower))
        }
    }

    @Test func `same identity ignores only the location`() {
        let base = dongle(location: 7)
        #expect(!base.hasSameIdentity(as: dongle(vendor: 0x0a13, location: 7)))
        #expect(!base.hasSameIdentity(as: dongle(product: 0x0002, location: 7)))
        #expect(!base.hasSameIdentity(as: dongle(serial: "S2", location: 7)))
        #expect(base.hasSameIdentity(as: dongle(location: 8)))
    }

    // MARK: - Owner rules

    @Test func `a device with only the composite driver and free interfaces is free`() {
        #expect(VPhoneBluetoothDongle.owner(of: device([composite, interface(), interface()])) == nil)
    }

    @Test func `an exclusive owner on the device holds it`() {
        #expect(VPhoneBluetoothDongle.owner(of: device([composite, interface()], exclusiveOwner: "vphone-vm (pid 42)"))
            == "vphone-vm (pid 42)")
    }

    @Test func `an exclusive owner on an interface holds it`() {
        #expect(VPhoneBluetoothDongle.owner(of: device([composite, interface(), interface(exclusiveOwner: "Other (pid 7)")]))
            == "Other (pid 7)")
    }

    @Test func `the Bluetooth driver under an interface holds it`() {
        let driver = VPhoneUSBRegistryEntry(className: "IOBluetoothHostControllerUSBTransport")
        #expect(VPhoneBluetoothDongle.owner(of: device([composite, interface([driver])]))
            == "driver IOBluetoothHostControllerUSBTransport")
    }

    @Test func `a browser's user client under the device does not hold it`() {
        let client = VPhoneUSBRegistryEntry(className: "AppleUSBHostDeviceUserClient", isUserClient: true, userClientCreator: "pid 23137, Microsoft Edge")
        #expect(VPhoneBluetoothDongle.owner(of: device([composite, interface(), client])) == nil)
    }

    @Test func `a user client under an interface holds it`() {
        let client = VPhoneUSBRegistryEntry(className: "AppleUSBHostFrameworkInterfaceClient", isUserClient: true, userClientCreator: "pid 12, vphone-vm")
        #expect(VPhoneBluetoothDongle.owner(of: device([composite, interface([client])])) == "pid 12, vphone-vm")
    }

    @Test func `a user client under an interface without a creator holds it by class`() {
        let client = VPhoneUSBRegistryEntry(className: "AppleUSBHostFrameworkInterfaceClient", isUserClient: true)
        #expect(VPhoneBluetoothDongle.owner(of: device([composite, interface([client])]))
            == "user client AppleUSBHostFrameworkInterfaceClient")
    }

    @Test func `a non-composite driver directly under the device holds it`() {
        let driver = VPhoneUSBRegistryEntry(className: "AppleUSBVendorDriver")
        #expect(VPhoneBluetoothDongle.owner(of: device([driver, interface()])) == "driver AppleUSBVendorDriver")
    }

    // MARK: - Boot choice in a window

    @Test func `window with no dongle asks to boot without one`() {
        #expect(VPhoneBluetoothDongleChoice.resolve([], headless: false) == .confirmNone)
    }

    @Test func `window with one free dongle uses it`() {
        let free = dongle()
        #expect(VPhoneBluetoothDongleChoice.resolve([free], headless: false) == .use(free))
    }

    @Test func `window with one claimed dongle asks`() {
        let held = dongle(owner: "X")
        #expect(VPhoneBluetoothDongleChoice.resolve([held], headless: false) == .confirmClaimed([held]))
    }

    @Test func `window with two claimed dongles asks about both in order`() {
        let a = dongle(vendor: 1, owner: "X"), b = dongle(vendor: 2, owner: "Y")
        #expect(VPhoneBluetoothDongleChoice.resolve([b, a], headless: false) == .confirmClaimed([a, b]))
    }

    @Test func `window with one free and others claimed uses the free one`() {
        let a = dongle(vendor: 1, owner: "X"), b = dongle(vendor: 2), c = dongle(vendor: 3, owner: "Z")
        #expect(VPhoneBluetoothDongleChoice.resolve([c, a, b], headless: false) == .use(b))
    }

    @Test func `window with two free and one claimed lists only the free ones in order`() {
        let a = dongle(vendor: 1, owner: "X"), b = dongle(vendor: 2), c = dongle(vendor: 3)
        #expect(VPhoneBluetoothDongleChoice.resolve([c, a, b], headless: false) == .choose([b, c]))
    }

    // MARK: - Boot choice headless

    @Test func `headless with no dongle fails`() {
        #expect(VPhoneBluetoothDongleChoice.resolve([], headless: true) == .fail("no USB Bluetooth dongle is plugged in"))
    }

    @Test func `headless with one claimed dongle fails naming it`() {
        let a = dongle(vendor: 1, product: 2, serial: "", location: 3, name: "A", owner: "X")
        #expect(VPhoneBluetoothDongleChoice.resolve([a], headless: true)
            == .fail("every USB Bluetooth dongle is in use: A (0001:0002, serial none, location 0x00000003) by X"))
    }

    @Test func `headless with two claimed dongles fails naming both`() {
        let a = dongle(vendor: 1, product: 2, serial: "", location: 3, name: "A", owner: "X")
        let b = dongle(vendor: 4, product: 5, serial: "Q", location: 6, name: "B", owner: "Y")
        #expect(VPhoneBluetoothDongleChoice.resolve([b, a], headless: true)
            == .fail("every USB Bluetooth dongle is in use: "
                + "A (0001:0002, serial none, location 0x00000003) by X; "
                + "B (0004:0005, serial Q, location 0x00000006) by Y"))
    }

    @Test func `headless takes the first free dongle in stable order`() {
        let a = dongle(vendor: 1, owner: "X"), b = dongle(vendor: 2), c = dongle(vendor: 3)
        #expect(VPhoneBluetoothDongleChoice.resolve([c, b, a], headless: true) == .use(b))
    }
}
