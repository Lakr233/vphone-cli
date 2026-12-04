import Testing
@testable import VPhoneCoreKit

struct VPhoneBluetoothConfigurationWarningTests {
    typealias Warning = VPhoneBluetoothConfigurationWarning

    @Test func `Host on with the patch not selected warns`() {
        #expect(Warning.line(hardwareBluetooth: true, patchSelected: false, vmName: "vm1")
            == "warning: hardware Bluetooth is on but guest patch system-bluetoothd-exp-hci_transport is not selected; the guest cannot use the dongle. Select it with fw set-patches, then run cfw update-environment.")
    }

    @Test func `Host off with the patch selected warns and names the VM`() {
        #expect(Warning.line(hardwareBluetooth: false, patchSelected: true, vmName: "vm1")
            == "warning: guest patch system-bluetoothd-exp-hci_transport is selected but hardware Bluetooth is off; turn it on with vm config vm1 --hardware-bluetooth.")
    }

    @Test func `Agreeing settings print nothing`() {
        #expect(Warning.line(hardwareBluetooth: true, patchSelected: true, vmName: "vm1") == nil)
        #expect(Warning.line(hardwareBluetooth: false, patchSelected: false, vmName: "vm1") == nil)
    }
}
