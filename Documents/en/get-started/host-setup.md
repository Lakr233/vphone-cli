# Host Setup

Check that your Mac can run vphone. vphone runs guests with `vphone-hv`, which uses Apple's public `Hypervisor.framework`, so System Integrity Protection (SIP) stays fully enabled.

## Requirements

- An Apple Silicon Mac with an M2 chip or newer. vphone is checked on M2, M3, M4, M5 and M6.
- macOS 15.2 or newer.
- A physical Mac. `vphone-hv` does not run inside a macOS VM.

You do not change any host security setting: no macOS Recovery, no `csrutil` and no boot-args.

## Macs with M1

vphone 3.x does not start on M1, where it has not been tested. Keep using a 2.x release on those Macs. 2.x releases stay available for download; see [Downloads](downloads.md#version-2x). They need SIP relaxed, as described in [the 2.21 manual's Host Setup](https://github.com/Lakr233/vphone-cli/blob/2.21.0/Documents/en/get-started/host-setup.md).

## Check the Mac

`vphone-hv` ships in `VPhone.bundle/Contents/MacOS` and carries only the public `com.apple.security.hypervisor` entitlement. Every machine runs on it: `vm create`, `vm launch`, DFU restore, template setup and **New Machine** in Launchpad.

Check that it can start on this Mac:

```sh
vphone-cli host preflight
```

The preflight fails when the Mac has an M1 chip, runs a macOS older than 15.2, or is itself a VM, or when `vphone-hv` is missing its entitlement.

## Administrator password

`vphone-cli` creates, updates and runs machines as you, without `sudo`. For a completely `sudo`-less workflow with no administrator password or Touch ID prompt at all, download `VPhone.bundle` and invoke `VPhone.bundle/Contents/MacOS/vphone-cli` by hand (see [Create and Run a VM](../machines/create-and-run.md)).

Launchpad intentionally keeps its `SMJobBless` privileged helper and asks for an administrator password or Touch ID when installing the helper and authorizing privileged operations. `vphone-launchpad-launcher` lets guests reuse Launchpad's microphone, camera and location permissions, so Launchpad stores Core Bundles in a root-owned directory (`/Library/Application Support/vphone-launchpad/Bundles`) to prevent local unprivileged processes from replacing bundle binaries and borrowing those permissions. Replacing that root-owned store with Developer ID signature verification would require submitting `VPhone.bundle` for Apple notarization, which is unsuitable because `VPhone.bundle` contains code that patches firmware and system components and is prone to antivirus false positives. `VPhone.bundle` therefore stays ad hoc signed, and Launchpad keeps its helper architecture.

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
