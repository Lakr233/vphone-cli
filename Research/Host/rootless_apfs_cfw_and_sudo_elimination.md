# Rootless APFS Guest Installation & Complete `sudo` Elimination

## Summary

Historically, `vphone-cli` required `sudo` (and `vphone-launchpad` required its `SMJobBless` privileged helper `com.vphone.launchpad.helper`) across five host surfaces:

1. **AMFI private-entitlement admission (`vphone-escalator`)** — superseded on the default `--backend hypervisor` (`vphone-hv`), which uses only the public `com.apple.security.hypervisor` entitlement under Full SIP.
2. **Orphaned `vmnet` DHCP lease cleanup (`vm leases --release-orphans`)** — superseded on `vphone-hv` by in-process `VPhoneUserspaceNetwork`, which never invokes `bootpd` or writes `/var/db/dhcpd_leases`.
3. **Host `deviceinterfaced` daemon suspension during DFU restore** — superseded on `vphone-hv --dfu` by per-VM Unix domain socket VirtualUSB (`VPhoneUSBSocketScope`), bypassing host IOKit USB arbitration.
4. **Read-only PCC GPU & `cryptexctl` extraction (`VPhonePCCGPURecovery`)** — migrated from `/sbin/mount_apfs -o rdonly` to unprivileged `diskutil mount -readOnly -mountOptions nobrowse`.
5. **Guest APFS filesystem installation, environment/kernel updates, and `minimal` preset sealing (`cfw install`, `cfw update-environment`, `cfw update-kernel`, `fw patch --preset minimal`)** — migrated to unprivileged `diskutil` (`noowners`) mounts paired with offline APFS B-tree `J_OBJ_TYPE_INODE` ownership restoration (`VPhoneAPFSInodeTable` + `VPhoneAPFSOwnershipLedger`).

With these changes, every `vphone-cli` workflow (`vm create`, `vm create-bulk`, `fw prepare`, `fw patch` including `--preset minimal`, `fw kernelcache`, `restore`, `cfw install`, `cfw update-environment`, `cfw update-kernel`, `host recover-pcc-gpu`, and `vm launch`) runs start-to-finish as an ordinary macOS user (`geteuid() != 0`) under **Full SIP** without `sudo`. `geteuid() == 0` invocations remain supported because `vphone-launchpad` continues to drive bundle installation and firmware steps through its `SMJobBless` helper, and manual `sudo` runs still work.

---

## Empirical macOS / XNU Constraints

Testing unprivileged APFS image operations on macOS 15–27 established four kernel invariants:

1. **User-owned `/dev/disk*` nodes**: `diskutil image attach -noMount` attaches both GPT-partitioned raw images and whole-file APFS containers without root, assigning ownership of `/dev/diskN`, `/dev/diskMsK`, and `/dev/rdiskMsK` (`0640`) to the invoking user. User-space APFS block tools (`/sbin/newfs_apfs`, `/sbin/fsck_apfs`, `apfs_sealvolume`) operate directly on those descriptors without root.
2. **Mandatory `MNT_IGNORE_OWNERSHIP` (`noowners`) on VFS mounts**: `mount_common()` in XNU unconditionally forces `MNT_IGNORE_OWNERSHIP | MNT_NOSUID | MNT_NODEV` on every non-root mount—including `-readOnly` mounts:
   - **On write**: Newly created or `rename`-replaced inodes receive `owner = 99` (`UNKNOWNUID`) and `group = 99` (`UNKNOWNGID`) in their on-disk `j_inode_val_t` record, and set-user-ID / set-group-ID bits cannot be set via `fchmod`. If left as `99:99`, guest iOS `launchd` (which mounts `/` without `noowners`) rejects LaunchDaemon plists such as `com.vphone.vphoned.plist`.
   - **On read**: `stat(2)` / `lstat(2)` masks every on-disk owner (`0:0` `root:wheel`, `501:501` `mobile`, `25:25` `_wireless`, etc.) into the host caller's `getuid():getgid()` (`501:20`). Consequently, `/usr/sbin/mtree -c` on a non-root read-only mount emits `uid=501 gid=20` instead of true guest ownership, which would fail `restored_external` verification during a `minimal` restore.
3. **`/usr/bin/aa extract` EPERM mode drop**: When extracting OTA AppleArchive (`.aa`) payloads as non-root onto a `noowners` mount, `/usr/bin/aa extract` ignores `EPERM` from `fchown` and exits `0`, **but skips applying `MOD` whenever `fchown` fails**, leaving extracted executables at `0644` instead of `0755` / `04555` (even with `-exclude-field uid,gid`). `VPhoneCustomFirmwareInstaller.recordArchiveMetadata` solves this by streaming the archive headers via `AppleArchive.framework`, restoring regular-file permissions via `setMode`, and recording exact `(uid, gid, mode)` entries into `VPhoneAPFSOwnershipLedger`.
4. **Sealed `OS.dmg` fext volumes**: Apple's IPSW `OS.dmg` carries `APFS_INCOMPAT_SEALED_VOLUME` with extents stored in `apfs_fext_tree_oid`; non-root cannot break an APFS seal via `mount -u -w`. Creating a fresh unsealed RAW APFS image matching the source topology (whole-file APFS container via `newfs_apfs` when `APFSPhysicalStore` is partitionless, or GPT via `diskutil image create blank` when partitioned) allows full unprivileged read-write merging before `apfs_sealvolume` seals the final image from scratch.

---

## Architecture: `VPhoneAPFSInodeTable` & `VPhoneAPFSOwnershipLedger`

Rather than reimplementing APFS block allocation, B-tree balancing, or space-manager accounting in user space, all structural filesystem mutations continue to be performed by macOS's native `apfs.kext` over a confined `nosuid,nodev,noowners,nobrowse` mount:

1. **Pre-mount true-inode snapshot (`readVolumeInodes`)**:
   - Before mounting an unencrypted guest volume (`System`, `xART`, `Preboot`, or source `OS.dmg` / Cryptex DMGs), `VPhoneAPFSInodeTable` locates the `Apple_APFS` container (at offset `0` or via the GPT `7C3457EF-0000-11AA-AA11-00306543ECAC` partition entry), selects the highest-`o_xid` valid-checksum `NXSB` checkpoint superblock, resolves the target volume's `APSB` superblock (`apfs_fs_flags` at `+264`, `apfs_vol_uuid` at `+240`, `apfs_volname` at `+704`, `apfs_role` at `+964`) through the container Omap B-tree, and walks the volume's FS Root B-tree via the volume Omap B-tree.
   - For every `J_OBJ_TYPE_INODE` (`3`) leaf record, it reads fixed-offset `j_inode_val_t` fields `owner` (`+72`), `group` (`+76`), and `mode` (`+80`), seeding `VPhoneAPFSOwnershipLedger`.
2. **In-mount confinement overlay (`VPhoneConfinedDirectory`)**:
   - With `ownershipLedger` attached under `geteuid() != 0`, `metadata()`, `status(_:)`, `openRegularFile(_:)`, and `copyTree` overlay the ledger's effective `(uid, gid, mode)` onto `stat`, while write operations (`writeFile`, `replaceFile`, `copyFile`, `copyTree`, `directory(create: true)`, `createSymlink`, `setOwner`, `setMode`, `setPermissions`) skip `fchown`, apply `0o0777` host permissions via `fchmod`, and record full `0o7777` modes (including `S_ISUID` / `S_ISGID` / `S_ISVTX`) and `(uid, gid)` by `st_ino`.
3. **Post-unmount fixed-width B-tree writeback (`applyLedger` / `applyOwnership`)**:
   - After `diskutil unmount` and `diskutil eject` flush `apfs.kext`'s latest checkpoint to the private `Disk.img` (or `disk.dmg`) clone, `VPhoneAPFSInodeTable` rewrites `owner`, `group`, and `mode & 0o7777` in place inside modified `J_OBJ_TYPE_INODE` leaf records (converting any remaining `99:99` `UNKNOWNUID` inodes to `0:0`), recomputes each dirty 4 KiB leaf block's Fletcher-64 checksum (`VPhoneAPFSSnapshot.checksum`), `fsync`s the image, and atomically swaps the clone into place.
   - Key order, record sizes, extent trees, object maps, and space-manager bitmaps remain untouched, passing `/sbin/fsck_apfs -n` cleanly.
   - `fw patch --preset minimal` then renames the merged `disk.dmg` to `new-filesystem.dmg`. It is RAW already: `diskutil image create from -format RAW` wrote the same bytes a second time (compared on small images with and without a partition map), about 22 GiB for an iPhone on iOS 27.0.1.
4. **Rootless `mtree` reconstruction (`CryptexFilesystemPatcherSealing.rewriteMtreeOwnership`)**:
   - For `fw patch --preset minimal`, `createMtree` reads the finalized on-disk inode map from `new-filesystem.dmg`, decodes BSD `vis(3)` paths across `/usr/sbin/mtree -c` directory stacks and continuation lines, resolves each entry's `st_ino` via `lstat` on the read-only mount, normalizes `/set` defaults to `uid=0 gid=0`, and emits exact on-disk `uid=`, `gid=`, and `mode=` attributes prior to `apfs_sealvolume`.

---

## Launchpad Helper Retention and Fully `sudo`-less Usage

The legacy `Virtualization.framework` PV=3 backend (`vphone-vm`) and `vphone-escalator` were retired in 3.0, and `vphone-cli` itself no longer needs root for machine creation, patching, restore, or updates. Even so, `vphone-launchpad` intentionally keeps its `SMJobBless` helper (`com.vphone.launchpad.helper`) and root-owned bundle store (`/Library/Application Support/vphone-launchpad/Bundles`):

1. **Launcher trust boundary (`VPhoneLaunchpadLauncherPolicy`)**: `vphone-launchpad-launcher` runs `vphone-cli` / `vphone-hv` under the Developer ID–signed Launchpad app's responsibility so guests reuse Launchpad's microphone, camera, and location grants. Because any local process can execute `vphone-launchpad-launcher`, it must verify that the target binary cannot be modified by an unprivileged user; that guarantee comes from root-only ownership of `/Library/Application Support/vphone-launchpad/Bundles`.
2. **Why `VPhone.bundle` is not submitted for notarization**: Replacing root-owned directory checks with `SecStaticCode` Team ID verification would require signing and notarizing `VPhone.bundle` releases with Developer ID. `VPhone.bundle` is deliberately **not** submitted for Apple notarization because it ships firmware/kernel patchers and binary modifications targeting Apple system components, which are prone to antivirus and security-scanner false positives. `VPhone.bundle` therefore stays ad hoc signed, and Launchpad keeps its root-owned store and `SMJobBless` helper rather than removing them.
3. **Fully `sudo`-less / zero-root workflow**: If you want a completely unprivileged setup with no helper installation and no administrator password or Touch ID prompts, skip Launchpad and invoke `VPhone.bundle/Contents/MacOS/vphone-cli` directly from a downloaded or locally built `VPhone.bundle`.
