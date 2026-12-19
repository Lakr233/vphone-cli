# Host Setup

Check that your Mac can run vphone. From 3.0, vphone runs guests with `vphone-hv`, which uses Apple's public `Hypervisor.framework`, so System Integrity Protection (SIP) stays fully enabled.

## Requirements

- An Apple Silicon Mac with an M3 chip or newer. vphone is checked on M3, M4, M5 and M6. M1 and M2 are not tested.
- macOS 15.2 or newer.
- A physical Mac. `vphone-hv` does not run inside a macOS VM.

You do not change any host security setting: no macOS Recovery, no `csrutil`, no boot-args and no AMFI allowlist. Research Guests can stay off.

## The default backend

`vphone-hv` ships in `VPhone.bundle/Contents/MacOS` and carries only the public `com.apple.security.hypervisor` entitlement. It is the default backend (`--backend hypervisor`) for:

- `vphone-cli vm create` and `vphone-cli vm launch`
- DFU restore: `vphone-cli vm launch --dfu`, then `vphone-cli restore`
- template setup
- **New Machine** in Launchpad

Check that it can start on this Mac:

```sh
vphone-cli host preflight
```

The preflight fails when the Mac is itself a VM or when `vphone-hv` is missing its entitlement.

## Administrator password

Creating a machine from IPSWs asks for an administrator password once, because `cfw install` mounts the guest disk as root. Launchpad does this through its helper. Cloning a machine from an existing template needs no root. Neither step involves SIP.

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

## PV=3 backend

The PV=3 backend, `vphone-vm`, uses Apple-private `Virtualization.framework` entitlements. Only this backend needs SIP relaxed in macOS Recovery, Research Guests enabled and the `vphone-escalator` allowlist. To use it for one machine:

```sh
vphone-cli vm config myphone --backend pv3        # use vphone-vm
vphone-cli vm config myphone --backend hypervisor # back to vphone-hv
```

Set up the host first as described in [Legacy Host Setup (SIP Relaxation / PV=3)](legacy-sip-host-setup.md).

## See also

- [Legacy Host Setup (SIP Relaxation / PV=3)](legacy-sip-host-setup.md)
- [Quick Start](quick-start.md)
- [Create and Run a VM](../machines/create-and-run.md)
- [Troubleshooting](../help/troubleshooting.md)
