# Machines on a remote disk

How `vm create --remote-disk` and `vm storage` give a machine a disk that is
an NBD export, and what had to replace the local `Disk.img`. The user's side is
[Remote Disks](../../Documents/en/storage/remote-disks.md); the block engine
and its guarantees are in the
[hypervisor README](../../VPhoneHypervisor/README.md#remote-disk). The code is
`VPhoneRemoteDisk.swift` and `VPhoneRemoteDiskMachine.swift` in
`VPhoneCoreKit`.

## Manifest

`diskImage` holds the URL, `remoteDisk` the timeout, epoch and cache size, and
`nvramStorage` and `sepStorage` point into `MachineState/`. The schema version
is unchanged: builds without remote disks refuse all three names because they
are not plain file names, so none of them boots a stale image or makes an empty
`SEPStorage`. A manifest that mixes a URL with local state files, or an image
with `remoteDisk`, does not load.

## What a boot reads from the disk on the host

Only the direct-boot firmware. `stageFirmwareIfNeeded` mounts the image's
Preboot volume and copies these into `hv-fw/`:

| File | Source on Preboot, below the boot manifest hash |
| --- | --- |
| `sptm.img4`, `txm.img4`, `trustcache.img4` | `usr/standalone/firmware/FUD` |
| `devicetree.img4`, `sep-firmware.img4`, `root_hash.img4` | `usr/standalone/firmware` |
| `kernelcache.img4` | `System/Library/Caches/com.apple.kernelcaches` |
| `boot-manifest-hash.txt`, `.staged-manifest` | Written by the staging |

One staged folder of an iPadOS guest took 45 MB, 41 MB of it the kernelcache.

These files belong to the disk's contents, not to the machine. A restore writes
them with a ticket for the ECID the template had then, and `vm clone
--new-identity` has always copied them to machines with other ECIDs: the
patched image4 callback and OpenSEP ignore the ECID in the ticket
([machine identity](machine_identity_and_clone.md)). The machine's own ECID
reaches the guest through the device tree at boot. `vphone-hv` only reads the
folder; its translation cache is elsewhere, keyed by content.

They change only with the disk's Preboot, which `restore`, `cfw install`,
`cfw update-kernel` and `cfw update-environment` write. All of them need the
image, so on a remote disk they never change, and `MachineState/hv-fw/` stays
valid for as long as the export descends from the template it was copied from.
A machine boots from it in place. `sep-firmware.img4` is optional when staging,
but required here: the staging record does not mention it, so a partial copy
would otherwise only show as a guest that never gets its SEP.

A normal boot reads other files of the template too, from the machine folder:
`PatchReceipt.plist` decides whether the memory balloon is offered,
`PatchPlan.plist` whether vphoned may be updated, `restore-info.json` what is
reported. `vm create` copies them out of `MachineState`. `nvram.bin` holds the
[guest's NVRAM](guest_nvram.md); `vm create` empties it unless the machine keeps an
identity.

DFU boots and warm snapshots read the image as a file in the hypervisor, and
are refused.

## Identity

A machine generates two values for itself, both in `config.plist`: the ECID
(`machineIdentifier`) and the MAC address. The guest derives everything else
from the ECID. On a remote disk they are also in `MachineState/identity.plist`,
which is what moves to another Mac.

`VPhoneMachineIdentity.settle` runs before the VM is built. It writes the record
to a temporary file in `MachineState`, syncs it, renames it and syncs the
directory, and only then writes `config.plist`:

| Interrupted | Next start |
| --- | --- |
| Before the rename | No identity anywhere, no guest ran: a new one is made |
| Between the rename and `config.plist`, or `config.plist` lost in a power loss | The record is adopted |
| Later | Both agree |

Where both have a value and the values differ, the start is refused. So is an
unreadable record, which is never treated as a missing one. `vm create` without
`--keep-identity` moves an old record aside before `config.plist` exists, so
that no interruption leaves a new machine that would adopt it.

## Stopping

A guest that powers itself off used to end `vphone-hv` with `exit` from the
vCPU thread. With a remote disk that would drop the write-behind buffer and
leave the cache marked dirty, so it was never warm. The process now closes the
session on the main thread first, and exits with 3 when acknowledged writes
could not be delivered. `vm stop` allows for the time that can take before it
sends SIGKILL.

The cache file is locked and open for as long as the disk is attached. It
replaces `Disk.img` as the file by which a running machine is recognised.

## Never serving old blocks

| Case | What prevents it |
| --- | --- |
| Changed epoch, or none | The engine compares the epoch and never trusts an empty one |
| Killed VM, host crash | The cache is durably dirty from before the first request until a clean close |
| A run that could not open the cache | It removes the file, or does not open the disk |
| `vm storage` with another epoch, or a disk without one | It deletes the cache before it writes the manifest |

`cache_trust` in `VPhoneHypervisor/Tests/BlkioTests.c` changes the volume
behind the engine for each engine case and compares every block read.
`RemoteDiskMachineTests` covers the host side.

The epoch is passed to the engine as it is, and the URL is not part of the
comparison. Storage systems hand out a fresh export name for every attachment,
so a cache tied to the URL would never be warm. `cache_endpoints` covers another
export name, both orders of two endpoints, and an endpoint lost during a run
together with its unflushed writes.

The rest is the caller's part of the contract: the epoch names the volume and
its write generation. Nothing here can detect an epoch that is used for another
volume or that did not change when the volume was written elsewhere.

## Deleting

`vm delete` refuses while `MachineState` is on another device than the machine
folder, and deletes with `removefile` without `REMOVEFILE_CROSS_MOUNT`, which
stops at a volume mounted after that check.
