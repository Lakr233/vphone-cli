# Legacy Versions (Deprecated)

vphone 1.x and 2.x are deprecated and get no fixes. No Mac needs them: from 3.3.0, vphone runs on every Apple Silicon Mac with macOS 15.2 or newer. Install the current version from [Downloads](../get-started/downloads.md). Read this page only to move an old machine, or if you still have an old release.

## Move a 2.x machine to the current version

Machines created by 2.x start in 3.x with their data. In Launchpad, first [bind each one to a bundle of Launchpad's series](../get-started/downloads.md#move-your-machines-to-a-new-series); Launchpad does not start a machine bound to a 2.x bundle. Updating the guest environment of a 2.x machine can take several minutes without printing anything. Let it finish.

What changes for the machine:

- **Network:** 3.x has no `bridged` mode. Such a machine starts in `nat`, and its fixed address is dropped because it belonged to the LAN. It gets an address from DHCP; set a new fixed one with [`vm config --ip`](../networking/addresses.md) if you need it.
- **Boot ROMs:** A machine that 2.x set to Apple's boot ROMs starts with the bundle's OpenAVB and OpenSEP instead.
- **Patch plan:** The update of the guest environment needs the machine's recorded `PatchPlan.plist`. Machines made before 2.1.0 have none and cannot use it; change their bundle with **Update guest environment** off. Do not run `fw set-patches` on such a machine: `cfw update-kernel` then refuses it as well.
- **Screen:** An iPhone17,3 machine made with an older bundle keeps the 1290x2796 panel recorded in its configuration. A new one gets the 1179x2556 panel of the iPhone 16.
- **Templates:** Creating a machine upgrades a matching [template](../storage/templates.md) made with 2.9 or later. One made before 2.9 is built again.
- **DHCP leases:** 2.x machines in `nat` mode took addresses from the Mac's shared network, and macOS keeps those leases after a machine is gone. 3.x takes none. `vphone-launchpad-cli vm leases` lists them, and `vphone-launchpad-cli vm leases --release` frees the ones no machine in any library uses.

A machine that still runs under a 2.x bundle uses the processes `vphone-vm` and Virtualization's VM service instead of `vphone-hv`. The current `vm list` and `vm stop` recognize them.

## 1.x machines

vphone starts only machines whose `config.plist` has `schemaVersion=2`, which 2.0.0 introduced. A 1.x machine does not start in 2.x or 3.x and cannot be upgraded. Create a new one with `vm create`. The last 1.x manual and files are in the [1.0.14 release](https://github.com/Lakr233/vphone-cli/releases/tag/1.0.14).

## If you still run 2.x

- **SIP:** 2.x needs System Integrity Protection relaxed and Research Guests enabled in macOS Recovery. Follow [Host Setup in the 2.21 manual](https://github.com/Lakr233/vphone-cli/blob/2.21.0/Documents/en/get-started/host-setup.md) only for 2.x. 3.x needs none of it.
- **Matching:** Use Launchpad and `VPhone.bundle` of the same series, the first two numbers of the version. Launchpad 2.21 and older check only a minimum version, so they may offer a 3.x `VPhone.bundle`. Do not install it there; update Launchpad first.
- **Intercepting proxy:** Releases before 2.17.2 ignore the `intercept` setting and drop it from the machine's configuration when they save. Do not open an intercepted machine with one.

## 2.x Launchpad downloads

All files are on the [releases page](https://github.com/Lakr233/vphone-cli/releases).

| Series | Notarized | Not Notarized |
| --- | --- | --- |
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

## See also

- [Legacy Firmware Results (Deprecated)](firmware-results.md)
- [Downloads](../get-started/downloads.md)
- [Host Setup](../get-started/host-setup.md)
