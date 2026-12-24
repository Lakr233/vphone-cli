# Downloads

Pick the Launchpad version to download and the `VPhone.bundle` that goes with it. Use this page when the latest release has no notarized Launchpad, or when you need to match versions by hand.

## What each release contains

Each [release](https://github.com/Lakr233/vphone-cli/releases) has up to four files:

| File | Contents |
| --- | --- |
| `vphone-launchpad-<version>-notarized.zip` | Launchpad, signed and notarized by Apple. Download this one when it is available. |
| `vphone-launchpad-<version>.zip` | Launchpad, not notarized. macOS blocks it the first time you open it. |
| `VPhone-<version>.zip` | `VPhone.bundle` (ad hoc signed, not notarized). Launchpad downloads and installs it for you; download it directly only if you invoke `vphone-cli` by hand for a completely `sudo`-less workflow without Launchpad. |
| `vphone-skills-<version>.zip` | The `vphone-guest-control` agent skill, which lets a coding agent such as Claude Code or Codex drive vphone. Releases made before this file was added do not have it. |

To open a version that is not notarized, open it once, then go to **System Settings > Privacy & Security** and click **Open Anyway**.

## Notarized Launchpad versions

| Series | Notarized | Not Notarized |
| --- | --- | --- |
| 3.4 | — | 3.4.0 |
| 3.3 | 3.3.0, 3.3.1, 3.3.2, 3.3.3 | — |
| 3.2 | 3.2.0 | 3.2.2 |
| 3.1 | 3.1.1 | 3.1.0 |
| 3.0 | 3.0.0, 3.0.1 | — |
| 2.21 | — | 2.21.0 |
| 2.20 | — | 2.20.0 |
| 2.19 | 2.19.0 | — |
| 2.18 | 2.18.0 | — |
| 2.17 | 2.17.0, 2.17.1, 2.17.2 | — |
| 2.16 | — | 2.16.0, 2.16.1 |
| 2.15 | 2.15.0 | 2.15.1, 2.15.2 |
| 2.14 | 2.14.0 | 2.14.1, 2.14.2 |
| 2.13 | 2.13.0 | 2.13.1, 2.13.2, 2.13.3, 2.13.4, 2.13.5, 2.13.6, 2.13.7, 2.13.8 |
| 2.12 | 2.12.0, 2.12.2 | 2.12.1 |
| 2.11 | 2.11.0 | — |
| 2.10 | 2.10.1 | — |
| 2.9 | 2.9.0, 2.9.1, 2.9.2 | 2.9.3, 2.9.4, 2.9.5 |
| 2.8 | 2.8.0 | — |
| 2.7 | 2.7.0 | — |
| 2.6 | 2.6.0 | 2.6.1 |
| 2.5 | 2.5.0 | 2.5.1 |
| 2.4 | 2.4.0, 2.4.1 | 2.4.2 |
| 2.3 | 2.3.0 | 2.3.1, 2.3.2 |
| 2.2 | 2.2.0, 2.2.2, 2.2.3, 2.2.4, 2.2.5 | 2.2.1 |
| 2.1 | 2.1.0, 2.1.1, 2.1.2 | 2.1.3, 2.1.4, 2.1.5, 2.1.6, 2.1.7 |
| 2.0 | 2.0.4, 2.0.5, 2.0.6, 2.0.8, 2.0.9 | — |

There is no 2.0.7 or 2.10.0 release.

## Matching Launchpad and VPhone.bundle

Use a `VPhone.bundle` from the same series as Launchpad. The series is the first two numbers of the version: Launchpad 3.4.0 belongs to 3.4 and works with any `VPhone.bundle` 3.4.x.

| Launchpad | VPhone.bundle |
| --- | --- |
| 3.4.x | 3.4.x |
| 3.3.x | 3.3.x |
| 3.2.x | 3.2.x |
| 3.1.x | 3.1.x |
| 3.0.x | 3.0.x |
| 2.21.x | 2.21.x |
| 2.20.x | 2.20.x |
| 2.19.x | 2.19.x |
| 2.18.x | 2.18.x |
| 2.17.x | 2.17.x |
| 2.16.x | 2.16.x |
| 2.15.x | 2.15.x |
| 2.14.x | 2.14.x |
| 2.13.x | 2.13.x |
| 2.12.x | 2.12.x |
| 2.11.x | 2.11.x |
| 2.10.x | 2.10.x |
| 2.9.x | 2.9.x |
| 2.8.x | 2.8.x |
| 2.7.x | 2.7.x |
| 2.6.x | 2.6.x |
| 2.5.x | 2.5.x |
| 2.4.x | 2.4.x |
| 2.3.x | 2.3.x |
| 2.2.x | 2.2.x |
| 2.1.x | 2.1.x |
| 2.0.x | 2.0.x |

Within a series, install the newest `VPhone.bundle`. Patch releases fix problems without changing how Launchpad and the bundle work together.

From 3.0, Launchpad accepts only a `VPhone.bundle` from its own series. Launchpad 3.4.y works with every `VPhone.bundle` 3.4.x and refuses every other series, older (3.3, 3.2, 3.1, 3.0 and 2.x) or newer (3.5 and later). Launchpad 2.21 and older check only a minimum version, so they may list and offer a 3.x `VPhone.bundle`. Do not install it there; update Launchpad first.

> [!NOTE]
> Launchpad does not update itself. Download the new version from the release page and replace the old app.

### Move your machines to a new series

After you replace Launchpad with one of a newer series, your machines and their data are still there, but Launchpad does not start them: each is bound to a `VPhone.bundle` of the old series.

1. In **Core Bundle**, install the new `VPhone.bundle`.
2. In **Machines**, select the stopped machines, one or several, and choose **Maintenance**, **Change Core Bundle…** in their menu.
3. Pick the new version, leave **Update guest environment** on, and click **Apply**. Fixes inside the guest arrive only with this update.

On the command line, for each stopped machine: `vphone-launchpad-cli vm set-bundle <name> <version> --update-environment`.

## What recent series add

| Series | Adds | Note |
| --- | --- | --- |
| 3.4 | Keeps machine templates when `VPhone.bundle` is updated: they are upgraded in place, without a download or a restore. Loads the memory of a saved guest state with several CPU cores at once. | Launchpad 3.4 needs a 3.4 bundle. It cannot load a guest state saved with 3.3 or earlier; start the machine normally. |
| 3.3 | Connects a running machine to your Mac over USB for Xcode and Finder, runs machines whose disk is on another computer, takes the Mac's keyboard again, and shows iOS 27.3 in the window. Runs on Macs with M1. | Launchpad 3.3 needs a 3.3 bundle. |
| 3.2 | Runs on Macs with M2 or newer, plus warm snapshots, network conditioning, cellular/barometer/WebGPU support, and hypervisor/restore reliability fixes. | Launchpad 3.2 needs a 3.2 bundle. |
| 3.1 | `vphone-cli` creates and updates machines as you, without `sudo`. | Launchpad 3.1 needs a 3.1 bundle. |
| 3.0 | One configuration: `vphone-hv` with SIP fully enabled. It needs a Mac with M3 or newer and macOS 15.2 or newer. See [Host Setup](host-setup.md). | Launchpad 3.0 needs a 3.0 bundle. Macs with M1 or M2 need a later release. |
| 2.15 | HomeView | Use Launchpad 2.15 with its bundle so New Machine selects the `homeview` preset for `HomeAccessory17,1` and `HomeAccessory17,2`. |
| 2.14 | Patch presets from a file: **Other…** in the preset picker, or `--preset <path>` | Launchpad 2.14 needs a 2.14 bundle. |
| 2.13 | Apple TV 4K (4th generation) | Use Launchpad 2.13 with its bundle so New Machine selects the `tvos-4k` preset for `AppleTV18,1`. |

## Version 2.x

3.0 and 3.1 run only on Macs with M3 or newer. 3.2 also runs on M2, and 3.3.0 and later run on M1, so no Mac needs 2.x any more. 2.x releases stay on the [releases page](https://github.com/Lakr233/vphone-cli/releases) with their Launchpad and `VPhone.bundle`, and need the SIP setup in [the 2.21 manual's Host Setup](https://github.com/Lakr233/vphone-cli/blob/2.21.0/Documents/en/get-started/host-setup.md).

Machines created by 2.x boot in 3.x on any Mac that release supports. In Launchpad, [bind each one to a bundle of Launchpad's series](#move-your-machines-to-a-new-series) first; Launchpad does not start a machine bound to a 2.x bundle. A machine that 2.x set to Apple's boot ROMs starts with the bundle's OpenAVB and OpenSEP instead. A machine set to `bridged` networking, which 3.x no longer has, runs with NAT and gets its address from DHCP. Up to 3.3, templates are kept per series, so 3.x does not reuse 2.x templates, and 3.3 does not reuse those of 3.2. From 3.4, creating a machine first upgrades a matching [template](../storage/templates.md) of an earlier version, and builds a new one only when that is not possible.

## Version 1.x

VMs created by 1.x do not start in 2.x. For 1.x, see the [1.0.14 release](https://github.com/Lakr233/vphone-cli/releases/tag/1.0.14).

## See also

- [Quick Start](quick-start.md)
- [Core Bundles](../launchpad/core-bundles.md)
- [Launchpad Command Line](../launchpad/launchpad-cli.md)
