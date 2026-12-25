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
| 3.4 | 3.4.0 | 3.4.1, 3.4.2 |
| 3.3 | 3.3.0, 3.3.1, 3.3.2, 3.3.3 | — |
| 3.2 | 3.2.0 | 3.2.2 |
| 3.1 | 3.1.1 | 3.1.0 |
| 3.0 | 3.0.0, 3.0.1 | — |

1.x and 2.x are deprecated. See [Legacy Versions](../legacy/versions.md).

## Matching Launchpad and VPhone.bundle

Use a `VPhone.bundle` from the same series as Launchpad. The series is the first two numbers of the version: Launchpad 3.4.0 works with any `VPhone.bundle` 3.4.x and refuses every other series, older or newer.

Within a series, install the newest `VPhone.bundle`. Patch releases fix problems without changing how Launchpad and the bundle work together.

> [!NOTE]
> Launchpad does not update itself. Download the new version from the release page and replace the old app.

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
| 3.4 | Upgrades machine [templates](../storage/templates.md) in place when `VPhone.bundle` is updated, without a download or a restore. Loads a saved guest state with several CPU cores at once. |
| 3.3 | Runs on every Apple Silicon Mac, M1 included. [Connects a running machine to your Mac over USB](../launchpad/usb-connection.md) for Xcode and Finder, runs machines whose [disk is on another computer](../storage/remote-disks.md), takes the Mac's keyboard again, and shows iOS 27.3 in the window. |
| 3.2 | Runs on M2. Adds warm snapshots, network conditioning, and cellular, barometer and WebGPU support. |
| 3.1 | `vphone-cli` creates and updates machines as you, without `sudo`. |
| 3.0 | Runs every machine in `vphone-hv` with SIP fully enabled. Needs a Mac with M3 or newer. |

## See also

- [Quick Start](quick-start.md)
- [Core Bundles](../launchpad/core-bundles.md)
- [Launchpad Command Line](../launchpad/launchpad-cli.md)
