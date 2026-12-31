# Remote Disks

A machine's disk can be an export of an NBD (Network Block Device) server instead of `Disk.img` in its folder. Use it when a storage system serves the disks of many machines: you copy a template's disk there, then make each machine around its copy. vphone does not make, copy or delete the export.

NBD here has no encryption and no authentication. Serve it only on a network you trust.

## Prepare the state

The disk is not enough to boot. Make the machine's folder yourself, with nothing in it but `MachineState/`. That directory can be a mounted volume. Copy these from the template folder (`~/.vphone/machines/.templates/<id>/`) whose disk the export is a copy of:

| In `MachineState/` | Needed | What it is |
| --- | --- | --- |
| `SEPStorage` | Yes | Secure Enclave state, which must match the disk |
| `nvram.bin` | Yes | The boot firmware and the guest's NVRAM |
| `hv-fw/` | Yes, the whole folder with its hidden `.staged-manifest` | Kernel and boot firmware, about 45 MB. A machine with a local disk reads them from the disk. |
| `PatchPlan.plist`, `PatchReceipt.plist`, `restore-info.json` | Recommended | Which patches and versions the guest has. Without them the memory balloon stays off and `vm info` shows no version. |
| `PatchSelection.plist`, `PatchPreset.plist` | If the template has them | The template's patch choice |

A template made by an older vphone may have no complete `hv-fw/`. Clone a machine from it, start and stop the clone once, and copy the clone's `hv-fw/`.

`SEPStorage` is different for every machine once it has booted. `hv-fw/` is only read and never changes.

## Make the machine

```sh
vphone-cli vm create phone1 \
  --remote-disk nbd://192.0.2.10:10809/phone1 \
  --from-manifest template-config.plist \
  --nbd-timeout 120 --disk-epoch "$epoch" \
  --skip-first-boot --cpu 4 --memory 6144
```

- `--from-manifest` is the template's `config.plist`. The machine takes its settings and, unless you [keep an identity](#move-it-to-another-mac), becomes a new device at its first start, as a clone with `--new-identity` does.
- `--nbd-timeout`, 60 to 600 seconds, is how long the guest's disk waits for a server that went away. After that the disk fails for good.
- Two addresses of one volume are separated by a comma: `nbd://192.0.2.10/phone1,nbd://192.0.2.11/phone1`. If one server goes away, or stays reachable but reports I/O errors or stops answering, the machine moves to the other and sends the unconfirmed writes again. It alternates between them until a server works or `--nbd-timeout` has passed since the first error. With one address, an I/O error on a write ends the disk at once.
- Nothing is copied, downloaded or booted. If the command fails, the folder is as it was.

`--json` prints the new machine, including `identity_kept`, and `missing_records` for recommended files that were not there.

Start, stop and list the machine as any other. `vm stop` waits up to the NBD timeout plus 20 seconds, or plus 80 seconds with two addresses, because the machine first writes back what the server has not confirmed. Killing it earlier loses those writes. If they cannot be written, the machine says `DATA LOSS` and exits with 3.

## The read cache and the epoch

What the guest reads is cached in `RemoteDisk.cache` in the machine folder, up to 4096 MB or `--disk-cache-mb`.

`--disk-epoch` is a text of up to 255 bytes that names the volume and its write generation, for example `<volume>/<generation>`. With the same epoch the next start reuses the cache, even if the URL, the export name or the order of two addresses is different. Without one, the cache starts empty every time.

> [!WARNING]
> vphone trusts the epoch and cannot check it. Never use one epoch for two volumes, and change it whenever anything but this machine may have written the volume: another Mac that ran it, a restored backup, a rollback. Otherwise the guest gets wrong or old blocks, and its file system can be destroyed.

The cache is also discarded when the machine was killed.

## Point it at another export

```sh
vphone-cli vm storage phone1              # or --json
vphone-cli vm storage phone1 --disk nbd://192.0.2.11/phone1 --nbd-timeout 120 --disk-epoch "$new_epoch"
```

The machine must be stopped, and the export must hold the same volume: its `SEPStorage` fits no other. `--disk` without `--disk-epoch` clears the epoch. The other options keep their values when you leave them out. The cache is kept as long as the epoch is the same.

## Move it to another Mac

The first start gives the machine its identity, the ECID (and so the UDID) and the MAC address, and records it in `MachineState/identity.plist` before the guest runs. To run the machine on another Mac as the same device:

1. Stop it, and unmount its `MachineState`.
2. On the other Mac, make an empty machine folder and mount the same `MachineState` in it.
3. Run the same `vm create` command with `--keep-identity` and a new epoch.

`--keep-identity` refuses when `identity.plist` is missing or damaged. It is missing only when the machine never started; then leave the option out. Without the option, `vm create` removes an existing `identity.plist` and the machine becomes a new device.

A machine whose `config.plist` and `identity.plist` differ does not start: the wrong state is mounted. `vm config --mac` refuses once the identity is recorded.

> [!WARNING]
> Never run one machine on two Macs at once. vphone cannot see the other Mac.

## Delete

`vm delete` removes the machine's folder and cache and does not contact the server. While `MachineState` is a mounted volume it refuses and changes nothing; unmount it first. `vm rename` refuses then too.

## What needs a local disk

These refuse with a message: `vm clone`, `vm snapshot`, `vm rebase`, `vm export`, `vm template setup`, `adopt` and `trim`, `vm launch --dfu`, warm snapshots, `restore`, `cfw install` and the `cfw update-` commands, `fw prepare`, `patch`, `set-patches`, `kernelcache`, and standalone OTA installation. Snapshot and copy the volume on the storage side, together with its `MachineState`, while the machine is stopped. To change the firmware, change the template and copy its disk again.

An external storage coordinator can use `fw ota` with `--operation-id` and an `--external-snapshot` at checkpoint. It must hold the exclusive storage lease, snapshot and restore the disk together with `MachineState`, and verify writeback from a detached staging directory. The CLI alone cannot perform this update. Read-only `fw ota-preflight` and `fw ota status` also work on remote machines.

## See also

- [Templates](templates.md)
- [Library and backups](library-and-backups.md)
