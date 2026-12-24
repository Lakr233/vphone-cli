# Machine templates

A template is a complete machine that boots once, for its setup boot, before
it is frozen, and never after. New machines are cloned
from it with `clonefile(2)` and a new identity (see
[machine identity and clone](machine_identity_and_clone.md)), so a second
machine for the same firmware costs a clone and a few hundred MB of first-boot
writes instead of a 20 GB restore. User-facing behavior is in
[Create and run](../../Documents/en/storage/templates.md). What
templates save against the alternatives that were measured, and the build and
clone timings, are in [disk space](disk_space.md).

Code: `VPhoneKit/VPhoneCoreKit/Bundle/VPhoneMachineTemplateKey.swift` (the key,
pure), `VPhoneMachineTemplates.swift` (storage, freeze, adopt, clone, boot
refusal), `VPhoneTemplateSlimmingRequest.swift` (switches to slimming),
`VPhoneTemplateSetupBoot.swift` (the setup boot's steps, against a
`VPhoneTemplateSetupMachine`),
`VPhoneExecutable/VPhoneCommand/VPhoneCommand/VirtualMachine/VPhoneMachineTemplateKeys.swift`
(resolving a key from options or from a machine's records),
`VPhoneTemplateSetup.swift` (the switches, the `vphone-vm` the setup boot
drives over `vphone.sock`), `VPhoneVirtualMachineCreator.swift` (`vm create`)
and `VPhoneVirtualMachineTemplateCommand.swift` (`vm template`). Tests:
`VPhoneKit/VPhoneCoreKitTests/Bundle/MachineTemplate*Tests.swift`,
`TemplateSlimmingRequestTests.swift`, `TemplateSetupBootTests.swift` (the
step machine against a scripted guest).

## Pages

- [Key, storage and disk use](machine_templates/key-and-storage.md)
- [Slimming and offline trim](machine_templates/slimming.md)
- [Setup boot](machine_templates/setup-boot.md)
- [Lifecycle, staleness and secrets](machine_templates/lifecycle.md)
