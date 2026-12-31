# Downloads

Pick the Launchpad version to download and the `VPhone.bundle` that goes with it. Use this page when the latest release has no notarized Launchpad, or when you need to match versions by hand.

## What each release contains

Each [release](https://github.com/Lakr233/vphone-cli/releases) has up to four files:

| File | Contents |
| --- | --- |
| `vphone-launchpad-<version>-notarized.zip` | Launchpad, signed and notarized by Apple. Download this one when it is available. |
| `vphone-launchpad-<version>.zip` | Launchpad, not notarized. macOS blocks it the first time you open it. |
| `VPhone-<version>.zip` | `VPhone.bundle` (ad hoc signed, not notarized). Launchpad downloads and installs it for you. Download it yourself only to [use `vphone-cli` without Launchpad](host-setup.md#administrator-password). |
| `vphone-skills-<version>.zip` | The `vphone-guest-control` agent skill, which lets a coding agent such as Claude Code or Codex drive vphone. |

To open a version that is not notarized, open it once, then go to **System Settings > Privacy & Security** and click **Open Anyway**.

## Notarized Launchpad versions

| Series | Notarized | Not Notarized |
| --- | --- | --- |
| 3.6 | 3.6.0 | — |
| 3.5 | 3.5.1 | 3.5.0 |
| 3.4 | 3.4.0, 3.4.3, 3.4.6, 3.4.7 | 3.4.1, 3.4.2, 3.4.4, 3.4.5 |
| 3.3 | 3.3.0, 3.3.1, 3.3.2, 3.3.3 | — |
| 3.2 | 3.2.0 | 3.2.2 |
| 3.1 | 3.1.1 | 3.1.0 |
| 3.0 | 3.0.0, 3.0.1 | — |

1.x and 2.x are deprecated. See [Legacy Versions](../legacy/versions.md).

## Matching Launchpad and VPhone.bundle

Use a `VPhone.bundle` from the same series as Launchpad. The series is the first two numbers of the version: Launchpad 3.5.0 works with any `VPhone.bundle` 3.5.x and refuses every other series, older or newer.

Within a series, install the newest `VPhone.bundle`. Patch releases fix problems without changing how Launchpad and the bundle work together.

### Update Launchpad

From 3.4.3, a notarized Launchpad can replace itself. Choose **Check for Updates…** in the app menu, then **Update and Relaunch**. Launchpad checks only when you choose this, never by itself. It installs a release only when that is notarized and signed with the same Developer ID as the copy you have.

Replace the app by hand with the new version from the release page if you have 3.4.2 or older, or a Launchpad that is not notarized.

### Move your machines to a new series

After you replace Launchpad with one of a newer series, your machines and their data are still there, but Launchpad does not start them: each is bound to a `VPhone.bundle` of the old series.

1. In **Core Bundle**, install the new `VPhone.bundle`.
2. In **Machines**, select the stopped machines, one or several, and choose **Maintenance**, **Change Core Bundle…** in their menu.
3. Pick the new version, leave **Update guest environment** on, and click **Apply**. Fixes inside the guest arrive only with this update.

On the command line, for each stopped machine: `vphone-launchpad-cli vm set-bundle <name> <version> --update-environment`.

3.4 cannot load a guest state saved with 3.3 or earlier; start the machine normally.

## What recent series add

| Series | Adds |
| --- | --- |
| 3.7 | Restores `bridged` networking: the guest joins a host LAN through a root `vphone-vmnet-relay` started by Launchpad's helper. `vphone-hv` stays unprivileged. |
| 3.5 | Lets running machines on the same subnet reach each other directly (Bonjour and IPv6 link-local included, so a virtual Apple Watch can pair with a virtual iPhone), with automatic non-conflicting DHCP leases and `--nat-peers off` / **Reach other machines** to isolate a machine. |
| 3.4 | Upgrades machine [templates](../storage/templates.md) in place when `VPhone.bundle` is updated, without a download or a restore. Loads a saved guest state with several CPU cores at once. |
| 3.3 | Runs on every Apple Silicon Mac, M1 included. [Connects a running machine to your Mac over USB](../launchpad/usb-connection.md) for Xcode and Finder, runs machines whose [disk is on another computer](../storage/remote-disks.md), takes the Mac's keyboard again, and shows iOS 27.3 in the window. |
| 3.2 | Runs on M2. Adds warm snapshots, network conditioning, and cellular, barometer and WebGPU support. |
| 3.1 | `vphone-cli` creates and updates machines as you, without `sudo`. |
| 3.0 | Runs every machine in `vphone-hv` with SIP fully enabled. Needs a Mac with M3 or newer. |

## See also

- [Quick Start](quick-start.md)
- [Core Bundles](../launchpad/core-bundles.md)
- [Launchpad Command Line](../launchpad/launchpad-cli.md)
