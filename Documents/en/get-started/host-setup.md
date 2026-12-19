# Host Setup

Check that your Mac can run vphone. vphone runs guests with `vphone-hv`, which uses Apple's public `Hypervisor.framework`, so System Integrity Protection (SIP) stays fully enabled.

## Requirements

- An Apple Silicon Mac with an M3 chip or newer. vphone is checked on M3, M4, M5 and M6.
- macOS 15.2 or newer.
- A physical Mac. `vphone-hv` does not run inside a macOS VM.

You do not change any host security setting: no macOS Recovery, no `csrutil` and no boot-args.

## Macs with M1 or M2

vphone 3.0 does not run on M1 or M2. Keep using a 2.x release on those Macs. 2.x releases stay available for download; see [Downloads](downloads.md#version-2x). They need SIP relaxed, as described in [the 2.21 manual's Host Setup](https://github.com/Lakr233/vphone-cli/blob/2.21.0/Documents/en/get-started/host-setup.md).

## Check the Mac

`vphone-hv` ships in `VPhone.bundle/Contents/MacOS` and carries only the public `com.apple.security.hypervisor` entitlement. Every machine runs on it: `vm create`, `vm launch`, DFU restore, template setup and **New Machine** in Launchpad.

Check that it can start on this Mac:

```sh
vphone-cli host preflight
```

The preflight fails when the Mac has an M1 or M2 chip, runs a macOS older than 15.2, or is itself a VM, or when `vphone-hv` is missing its entitlement.

## Administrator password

Creating a machine from IPSWs asks for an administrator password once, because `cfw install` mounts the guest disk as root. Launchpad does this through its helper. Cloning a machine from an existing template needs no root unless it overrides guest patches, and running a machine needs none.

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
