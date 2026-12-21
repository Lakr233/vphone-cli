import Foundation
import MobileRecoveryCore
import MobileRestoreCore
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

    @Test func `maps cloudOS and iOS 27 restore AMROperation names`() {
        let expected: [(UInt32, String)] = [
            (45, "Personalizing restore bundle"),
            (78, "Preserving source boot objects"),
            (79, "Updating AppleTCON"),
            (80, "Fetching personalized data"),
            (81, "Unknown operation"),
            (82, "Updating AppleTypeCRetimer"),
            (84, "Updating PS190"),
            (85, "Updating Ace3"),
            (88, "Updating MantaMCU"),
            (89, "Updating PFX"),
            (90, "Updating Vinyl"),
            (92, "Updating AppleTconUARP"),
            (93, "Updating Banyan"),
            (95, "Updating Veloz"),
            (96, "Updating AppleTCONTwoStage"),
        ]
        for (op, name) in expected {
            let actual = vphone_restore_operation_name(op).map { String(cString: $0) }
            #expect(actual == name, "operation \(op)")
        }
    }
}
