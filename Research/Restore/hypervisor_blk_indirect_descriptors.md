# iPhone and iPad restores on vphone-hv failed with ENOMEM in `fixup_var`

> 2026-12-19. **Fixed:** vphone-hv's virtio-blk now offers
> `VIRTIO_RING_F_INDIRECT_DESC`, and `vphone_pci_int_vq_pop` walks one step
> more so a full indirect table fits.

## Symptom

On M4 Mac minis (16 GB, macOS 27.2) every iPhone and iPad DFU restore under
vphone-hv stopped in `fixup_var`, while it copied `/mnt1/private/var` to
`/mnt2`:

```
copier_file_error ... Cannot allocate memory
```

It failed on the same file each time for a given image: the FaceLiveliness
`weight.bin` asset on iPhone19,4 27.2, `Freeform.app/Freeform` on iPhone17,3
26.6.2. tvOS, HomePod and cloudOS images restored cleanly on the same hosts.

These did not change it: the commit that added hv DFU restore (#1072) failed
the same way, 12 GB of guest memory failed the same way, and a preset that
blocks `kernel-cfw-virtio_balloon` failed the same way (the balloon is off in
DFU anyway). No file in that `/var` is over 100 MB.

## What the kernel said

With `serial=3 -v` added to the restore boot-args (`recovery.c`, scratch build
only) the guest kernel log, which vphone-hv's PL011 writes to its stdout,
showed the read that failed:

```
IOBlockStorageDriver[IOBlockStorageDriver]; executeRequest: request failed to start!
disk1: memory allocation error.
apfs_nstream_read:804: disk1s1 namedstream ### obj-id ... retval 12 filesize 40008 offset 39958 resid 50 residual io 50 ###
.../AppleFSCompression/Common/ChunkCompression.cpp:288: /mnt1/private/var/MobileAsset/PreinstalledAsset...
apfs_update_phys_range:6200: disk1s1 Couldn't acquire lock on 2576397-2578787, err=12
```

A 50-byte read at an unaligned offset of a compressed file's resource fork
never reached the device: Apple's virtio-blk driver refused to start it with
`kIOReturnNoMemory`, and APFS reported that as ENOMEM. The host saw no failed
request, because none arrived.

## The device, against Virtualization.framework's

Both present the same Apple virtio-blk device (`IOVirtIOPrimaryMatch
0x1a00106b`), which the guest drives with `AppleVirtIODiskStorageDevice`.
What that driver published in a VZ guest, read with `ioreg`:

| Property | VZ |
| --- | --- |
| `IOMaximumSegmentByteCountRead`/`Write` | 4194304 |
| `IOMaximumSegmentCountRead`/`Write` | 254 |
| `IOMinimumSegmentAlignmentByteCount` | 4 |
| `IOStorageFeatures` | Barrier, Unmap |

vphone-hv offered `VERSION_1`, `SEG_MAX` (126), `BLK_SIZE` (512), `FLUSH` and
`DISCARD`, and no indirect descriptors. Without them every segment of a
request takes a descriptor in the ring itself. Offering
`VIRTIO_RING_F_INDIRECT_DESC` was the first change tried, and it alone made
the failing read go through. Why this driver fails the request rather than
waiting for ring space was not established.

## The second bug the fix uncovered

The first build with indirect descriptors no longer hit ENOMEM but hung at
`seputil --gigalocker-init`, the first write to the new xART volume. The
descriptor walk in `vphone_pci_int_vq_pop` allowed `VIRTIO_MAX_IOV` (128)
steps. A request that fills an indirect table to `seg_max + 2` entries (126
data segments, the header and the status byte) needs 129: one for the ring
descriptor that points at the table, then 128 inside it. The walk gave up,
the request was consumed without a completion, and the guest waited for it
forever. The walk now allows `VIRTIO_MAX_IOV + 1` steps. The per-direction
segment limits still cap each request at 128 readable and 128 writable
segments.

## Validation

- iPhone19,4 iOS 27.2 (`24B91020`) with cloudOS 26.4 (`23E5207q`) on an M4
  Mac mini, macOS 27.2, 12 GB guest: the restore that failed before reached
  `Status: Restore Finished`, with no `memory allocation error` in the kernel
  log.

## Reproducing the kernel log

Add `serial=3 -v` to the boot-args string in
`VPhoneExecutable/VPhoneCommand/VPhoneRestore/MobileRestoreCore/Recovery/recovery.c`
in a scratch build, run the restore, and read vphone-hv's stdout. Do not
commit the change: restore boot-args stay as they are.
