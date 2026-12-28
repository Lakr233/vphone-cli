# Host Setup

Check that your Mac can run vphone. You change no host security setting: System Integrity Protection (SIP) stays fully enabled, with no macOS Recovery step, no `csrutil` and no boot-args.

## Requirements

- An Apple Silicon Mac. vphone is checked on M1, M2, M3, M4, M5 and M6.
- macOS 26 or newer (tested and supported; errors on older macOS versions are not supported).
- A physical Mac. `vphone-hv` does not run inside a macOS VM.

## Macs with M1

M1 needs vphone 3.3.0 or newer. Earlier 3.x releases refuse to start on it.

16 GB of memory is recommended. On a Mac with 8 GB, give a machine 4 GB (`--memory 4096`) and run one machine at a time. Under heavy load iOS can end apps there.

## Check the Mac

Every machine runs in `vphone-hv`, which ships in `VPhone.bundle/Contents/MacOS` and carries only the public `com.apple.security.hypervisor` entitlement. Check that it can start on this Mac:

```sh
vphone-cli host preflight
```

The preflight fails when the Mac runs a macOS older than 15.2 or is itself a VM, or when `vphone-hv` is missing its entitlement, and warns on macOS versions older than 26 (which are unsupported). Launchpad also displays an unsupported-macOS notice on every launch when running on macOS older than 26.

## Administrator password

`vphone-cli` creates, updates and runs machines as you, without `sudo`. To work with no administrator password or Touch ID prompt at all, download `VPhone.bundle` and run `VPhone.bundle/Contents/MacOS/vphone-cli` yourself (see [Create and Run a VM](../machines/create-and-run.md)).

Launchpad asks for an administrator password or Touch ID to install its privileged helper and to authorize privileged operations. The reasons:

- Guests started by Launchpad use its microphone, camera and location permissions. Launchpad therefore keeps Core Bundles in a root-owned folder, `/Library/Application Support/vphone-launchpad/Bundles`, so that no other program running as you can replace a bundle and borrow those permissions.
- Checking a Developer ID signature instead would need a notarized `VPhone.bundle`. The bundle contains code that patches firmware and system components, which antivirus software can flag by mistake, so it stays ad hoc signed.

## Build vphone-hv on its own

`VPhoneHypervisor` also builds outside the Xcode workspace. It needs only the Xcode Command Line Tools (`xcode-select --install`):

```sh
cd VPhoneHypervisor
make clean && make
codesign -d --entitlements - ./vphone-hv
```

The only entitlement listed is:

```xml
com.apple.security.hypervisor = true
```

To run the standalone binary on staged firmware, see the [`VPhoneHypervisor` manual](../../../VPhoneHypervisor/README.md). The [Full-SIP verification report](../../../Research/Host/sip_free_hypervisor_vphone600_verification.md) has the test matrix.

## See also

- [Quick Start](quick-start.md)
- [Downloads](downloads.md)
- [Create and Run a VM](../machines/create-and-run.md)
- [Troubleshooting](../help/troubleshooting.md)
