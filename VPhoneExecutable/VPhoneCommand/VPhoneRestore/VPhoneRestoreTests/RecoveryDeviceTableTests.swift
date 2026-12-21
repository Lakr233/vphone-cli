import Foundation
import MobileRecoveryCore
import Testing

/// Pins the built-in libirecovery device table (`devices.c` / `devicedb.c`) and
/// command classification helpers across vendored upstream updates.
struct RecoveryDeviceTableTests {
    @Test func `reports updated libirecovery version`() {
        let version = String(cString: irecv_version())
        #expect(version == "1.4.0")
    }

    @Test func `resolves PCC research board and newly added device models`() {
        var device: irecv_device_t?

        #expect(irecv_devices_get_device_by_hardware_model("vresearch101ap", &device) == IRECV_E_SUCCESS)
        #expect(device?.pointee.product_type.map { String(cString: $0) } == "iPhone99,11")
        #expect(device?.pointee.board_id == 0x90)
        #expect(device?.pointee.chip_id == 0xFE01)

        device = nil
        #expect(irecv_devices_get_device_by_hardware_model("v68ap", &device) == IRECV_E_SUCCESS)
        #expect(device?.pointee.product_type.map { String(cString: $0) } == "iPhone19,4")

        device = nil
        #expect(irecv_devices_get_device_by_hardware_model("j490ap", &device) == IRECV_E_SUCCESS)
        #expect(device?.pointee.product_type.map { String(cString: $0) } == "HomeAccessory17,1")
    }

    @Test func `classifies boot and reboot recovery commands`() {
        #expect(irecv_command_is_breq("go") == 1)
        #expect(irecv_command_is_breq("bootx") == 1)
        #expect(irecv_command_is_breq("reboot") == 1)
        #expect(irecv_command_is_breq("memboot") == 1)
        #expect(irecv_command_is_breq("  bootx\n") == 1)
        #expect(irecv_command_is_breq("setenv auto-boot true") == 0)
        #expect(irecv_command_is_breq(nil) == 0)
    }
}
