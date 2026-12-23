import AppKit
import VPhoneInterfaceKit

/// Clone, with the choice of a device of its own. A new identity is the
/// default: a clone that keeps the original's ECID, UDID and MAC cannot run
/// at the same time as it, and the host sees them as one device.
final class VPhoneLaunchpadCloneSheetController: VPhoneLaunchpadNameSheetController {
    init(
        model _: VPhoneLaunchpadModel,
        machine: VPhoneLaunchpadMachinePath,
        onConfirm: @escaping (_ name: String, _ newIdentity: Bool) -> Void,
    ) {
        let newIdentity = VPhoneSwitch(isOn: true)
        let section = VPhoneFormSection(
            [VPhoneFormRow.toggle(String(localized: "New device identity"), newIdentity)],
            footer: Self.note(newIdentity: true),
            footerLines: 2,
        )
        newIdentity.onChange = { [weak section] in section?.footer = Self.note(newIdentity: $0) }
        super.init(
            title: String(localized: "Clone \(machine.name)"),
            action: String(localized: "Clone"),
            initial: "\(machine.name)-clone",
            machine: machine,
            options: [section],
        ) { name in
            onConfirm(name, newIdentity.isOn)
        }
    }

    private static func note(newIdentity: Bool) -> String {
        newIdentity
            ? String(localized: "The clone gets its own ECID, UDID and MAC address, so it can run alongside the original. The guest asks to trust this Mac again the first time it connects.")
            : String(localized: "The clone is the same device as the original. Run only one of them at a time.")
    }
}
