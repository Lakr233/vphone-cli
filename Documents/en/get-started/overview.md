# Overview

vphone-cli runs a virtual iPhone on an Apple Silicon Mac, for security research, reverse engineering, and debugging. Read this page to learn what it does, what your Mac needs, and which program does what.

> [!WARNING]
> - This project is purely academic research. It has never made any money and does not accept donations of any kind.
> - Please do not sell it. vphone-cli is free to download from this project's GitHub releases.
> - This project has never issued or authorized any cryptocurrency or token. Any that uses this project's name or claims a connection with it is a scam.

![Virtual iPhone running on macOS](../../demo.jpeg)

## Features

- **Graphical window:** Use the virtual iPhone's screen on your Mac, browse apps and files, and take screenshots and screen recordings.
- **Xcode and Finder:** Connect a running VM to your Mac over USB, like an iPhone on a cable. See [USB Connection](../launchpad/usb-connection.md).
- **Custom firmware:** The system comes pre-patched, and you can install a [package environment](../machines/package-environment.md).
- **Backup and cloning:** Export, import, and clone VMs.
- **Automation API:** An optional local HTTP and WebSocket interface. See [Automation API](../machines/automation-api.md).
- **No extra dependencies:** Needs no Xcode, Python, or Homebrew at runtime.

## Requirements

- A physical Apple Silicon Mac running macOS 26 or newer (tested and supported; older macOS versions are unsupported). It does not work in a macOS VM.
- Free disk space. Each VM has a 64 GB virtual disk by default, and firmware takes more.
- A network connection. Restoring the system fetches signing tickets online.
- No host security changes. System Integrity Protection (SIP) stays fully enabled, with no macOS Recovery step. See [Host Setup](host-setup.md).

## The four programs

| Program | What it does |
| --- | --- |
| `vphone-hv` | The VM and window process. It runs the guest on Apple's public `Hypervisor.framework`. Its source is [`VPhoneHypervisor`](../../../VPhoneHypervisor/README.md). |
| `vphone-launchpad` | A Mac app that downloads and installs `VPhone.bundle` and manages machines. Released separately. |
| `vphone-cli` | Prepares firmware, patches it, restores the system, and manages VMs. |
| `vphoned` | The control service inside the VM. The window's features and the API work through it. |

`vphone-cli`, `vphone-hv` and `vphoned` ship together in `VPhone.bundle`. Launchpad drives each VM through the `vphone-cli` inside that bundle; you can also run `vphone-cli` yourself in Terminal.

## See also

- [Quick Start](quick-start.md)
- [Host Setup](host-setup.md)
- [Downloads](downloads.md)
- [Create and Run a VM](../machines/create-and-run.md)
