# vphone Manual

New to vphone? Read [Overview](get-started/overview.md), then follow [Quick Start](get-started/quick-start.md).

## Get Started

| Page | Use it for |
| --- | --- |
| [Overview](get-started/overview.md) | What vphone is, what it needs, and the programs it ships |
| [Quick Start](get-started/quick-start.md) | Your first VM with Launchpad, or with a coding agent |
| [Host Setup](get-started/host-setup.md) | What your Mac needs: Apple Silicon, macOS 15.2 or newer, SIP left on |
| [Downloads](get-started/downloads.md) | Notarized Launchpad versions and matching `VPhone.bundle` versions |

## Machines

| Page | Use it for |
| --- | --- |
| [Create and Run](machines/create-and-run.md) | Creating, starting and stopping a VM from Terminal |
| [Xcode and Finder](machines/xcode-and-finder.md) | Using a running guest in Xcode, Finder and `devicectl` |
| [Automation API](machines/automation-api.md) | The optional local HTTP and WebSocket interface |
| [Device Name and Clock](machines/device-name-and-clock.md) | What the guest takes from the VM name and the Mac's clock |
| [Package Environment](machines/package-environment.md) | Installing and removing a package manager in the guest |
| [Cryptexes](machines/cryptexes.md) | Installing your own programs in a trusted darwinOS guest as a cryptex |
| [Bluetooth HCI Transport](machines/bluetooth-hci.md) | Giving a guest real Bluetooth through a USB Bluetooth dongle plugged into the Mac |
| [Memory Dumps](machines/memory-dumps.md) | Saving a running guest's physical RAM, or one process's memory, for LLDB and offline analysis |

## Firmware and Devices

| Page | Use it for |
| --- | --- |
| [Compatibility](firmware/compatibility.md) | Verified iPhone and cloudOS firmware pairs |
| [Firmware Preparation](firmware/firmware-preparation.md) | GPU driver restore, kernelcache mixes for newer cloudOS |
| [Other iPhone Models](firmware/iphone-models.md) | Running iOS from another iPhone model's IPSW |
| [iPadOS Guests](firmware/ipados.md) | Running iPadOS instead of iOS |

## Storage and Backups

| Page | Use it for |
| --- | --- |
| [Library and Backups](storage/library-and-backups.md) | Where VMs and caches live, clones and exports |
| [Snapshots](storage/snapshots.md) | Saving a stopped VM's disk and reverting to it |
| [Templates](storage/templates.md) | Reusing one restore for many VMs |
| [Building Templates](storage/template-building.md) | Turning a VM into a template and finding templates |
| [Sharing Disk Space](storage/sharing-disk-space.md) | `vm rebase` for VMs restored separately |
| [Remote Disks](storage/remote-disks.md) | Making a VM whose disk is on an NBD server |
| [Create Many Machines](storage/many-machines.md) | `vm create-bulk` from a plist |
| [Shader Caches](storage/shader-cache.md) | Persistent shader caches on an existing VM |

## Networking

| Page | Use it for |
| --- | --- |
| [Network Modes](networking/overview.md) | Choosing a mode, unplugging a running VM |
| [Tunnel Mode](networking/tunnel.md) | Guest connections through a SOCKS5 proxy, and how the guest network works |
| [MAC and IP Addresses](networking/addresses.md) | The saved MAC and fixed addresses |
| [Port Forwarding](networking/port-forwarding.md) | Carrying a port on the Mac into the guest |
| [Host Link](networking/host-link.md) | Putting the Mac on the guest's subnet to reach the guest's own address |
| [Custom CA Certificates](networking/custom-ca.md) | Trusting a root CA in the guest with `vm ca` |
| [Names on the Network](networking/names.md) | The guest's `.local` name and the Mac's name in the guest |

## Launchpad and Bundles

| Page | Use it for |
| --- | --- |
| [USB Connection](launchpad/usb-connection.md) | Showing a running VM in Finder and Xcode over USB |
| [Launchpad Command Line](launchpad/launchpad-cli.md) | Driving Launchpad with `vphone-launchpad-cli` |
| [Core Bundles and Local Builds](launchpad/core-bundles.md) | Binding machines to bundles, testing local builds |
| [Bundle Integration](launchpad/bundle-integration.md) | What `VPhone.bundle` contains and how an app uses it |

## Help

| Page | Use it for |
| --- | --- |
| [Troubleshooting](help/troubleshooting.md) | Launch refusals, restore failures, guest problems |

## Legacy (Deprecated)

| Page | Use it for |
| --- | --- |
| [Legacy Versions (Deprecated)](legacy/versions.md) | Moving a 2.x machine to the current version, old downloads |
| [Legacy Firmware Results (Deprecated)](legacy/firmware-results.md) | Firmware test results made with 2.x or earlier |

Implementation notes, patch records and the full API reference are in the [research notes](../../Research/README.md), in English only.
