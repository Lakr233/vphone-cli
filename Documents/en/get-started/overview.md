# Overview

vphone-cli runs a virtual iPhone on an Apple Silicon Mac. Read this page to learn what it does, what your Mac needs, and which program does what.

> [!WARNING]
> This project has never issued or authorized any cryptocurrency or token, and does not accept cryptocurrency payments or donations. Any cryptocurrency or token issued or promoted in this project's name, or claiming any affiliation with it, is a scam.

![Virtual iPhone running on macOS](../../demo.jpeg)

vphone-cli runs iOS and cloudOS on Apple Silicon Macs for security research, reverse engineering, and debugging. With [`VPhoneHypervisor`](../../../VPhoneHypervisor/README.md) (`vphone-hv`), it runs directly on Apple's public `Hypervisor.framework` under **Full System Integrity Protection (`csrutil status: enabled`)**; the legacy `Virtualization.framework` PV=3 (`vphone-vm`) backend remains available in `VPhone.bundle`.

## Features

- **Graphical window:** Use the virtual iPhone's screen on your Mac, browse apps and files, and take screenshots and screen recordings.
- **Custom firmware:** The system comes pre-patched, and you can install a [package environment](../machines/package-environment.md).
- **Backup and cloning:** Export, import, and clone VMs.
- **Automation API:** An optional local HTTP and WebSocket interface. See [Automation API](../machines/automation-api.md).
- **No extra dependencies:** Needs no Xcode, Python, or Homebrew at runtime.

## Requirements

- A physical Apple Silicon Mac running macOS 15 or newer. It does not work in a macOS VM.
- Free disk space. Each VM has a 64 GB virtual disk by default, and firmware takes more.
- A network connection. Restoring the system fetches signing tickets online.
- **Full SIP supported:** Keep `csrutil status: enabled` with `VPhoneHypervisor` (public `com.apple.security.hypervisor` entitlement only — no macOS Recovery changes or AMFI allowlist needed). See [Host Setup](host-setup.md). For the legacy `Virtualization.framework` PV=3 (`vphone-vm`) backend, see [Legacy Host Setup](legacy-sip-host-setup.md).

## The five programs

| Program | What it does |
| --- | --- |
| `vphone-hv` | Default Full-SIP `Hypervisor.framework` VMM (`VPhoneHypervisor`) using only `com.apple.security.hypervisor` (bundled in `VPhone.bundle` and buildable standalone). |
| `vphone-launchpad` | A Mac app that downloads and installs `VPhone.bundle` and manages machines. Released separately. |
| `vphone-cli` | Prepares firmware, patches it, restores the system, and manages VMs. |
| `vphone-vm` | Optional `Virtualization.framework` PV=3 advanced research VM and window process (`--backend pv3`). |
| `vphoned` | The control service inside the VM. The window's features and the API work through it. |

`vphone-cli`, `vphone-hv`, `vphone-vm` and `vphoned` ship together in `VPhone.bundle`. Launchpad drives each VM through the `vphone-cli` inside that bundle; you can also run `vphone-cli` yourself in Terminal.

## See also

- [Quick Start](quick-start.md)
- [Host Setup](host-setup.md)
- [Downloads](downloads.md)
- [Create and Run a VM](../machines/create-and-run.md)
