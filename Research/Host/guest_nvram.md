# The guest's NVRAM

Where a guest's NVRAM is, who reads and writes it in a normal boot, and what
`vphone-hv` does in iBoot's place. The code is `VPhoneHypervisor/vphone_hv_nvram.c`,
its tests `VPhoneHypervisor/Tests/NvramBankTests.c` (`make test-nvram-bank`).

A 2.x guest booted through LLB and iBoot, which own the NVRAM. A 3.x guest boots
its kernel directly. From 3.0 to 3.3.2 every boot started with a new, empty NVRAM and
nothing the guest wrote was kept. The visible loss was Developer Mode on `minimal`
and `watchos` machines: Settings leaves its request in the NVRAM and restarts, and the
request was gone.

## Where it is

`nvram.bin` is the util disk that a restore writes the boot firmware to. In a file
that Virtualization made, the disk begins after a header of 0x4000 bytes; in one that
3.x made, it begins at 0. The device tree's `util` node lists its regions in
`regions`, entries of three 32-bit words: id, offset, size. Region 2 is the NVRAM. On
cloudOS 18.6 (22G86), 26.4 (23E5207q) and 27.2 (24B115) it is at 0xA00000 and 1 MiB
long: two banks of 512 KiB.

A bank is a row of CHRP partitions, as in XNU's `IONVRAMCHRPHandler`:

| Offset | Contents |
| --- | --- |
| 0x00 | Header of the `nvram` partition: 0x5A, checksum of the header, length in 16-byte units, name |
| 0x10 | Adler-32 of the bank from 0x14 to its end |
| 0x14 | Generation |
| 0x20 | `common` partition: the same header with 0x71, then `name=value` strings, each ended by a zero byte |

That is what a restore leaves (read from machines with iOS 18.6 and 27.3), with
`auto-boot`, `boot-args`, `bootdelay` and `boot-breadcrumbs` in it and generations
from 11 to 14. XNU also knows a `system` partition before `common`, for variables
with Apple's system GUID, and looks for a name without a GUID in `common`.

The bank with the higher generation is the current one. A save goes to the other
bank with a higher generation, so a save that is cut short leaves the current one.

### Versions

| Version | First partition | Partitions with variables | Check |
| --- | --- | --- | --- |
| 1 | `nvram` | `system`, `common` | Adler-32 from 0x14 |
| 2 | `2nvram` | `2system`, `2common` | the same |
| 3 | none: a store with the signature `NVV3` | one list of variables | a CRC for each variable |

XNU reads versions 1 and 2 in all public sources from xnu-8019.41.5 (the iOS 15
generation) to xnu-12377.121.6 (iOS 26), and version 3 since xnu-8020.101.4. None of
them converts: a save keeps the version of the bank that the kernel was given, so what
decides is who made the bank. The kernel of iOS 27.2 (xnu-13432.42.3, no public source)
has the same names and the same two handlers, and iBEC and LLB of cloudOS 27.2 know
`2nvram` too. The restored machines read so far (iOS 18.6, 18.7.2, 27.2 and 27.3) have
version 1 in both banks.

XNU compares only the beginning of the first name, because some devices have other
bytes after it. `vphone-hv` and the code that empties a copy's banks do the same.

## Who uses it in a normal boot

The kernel gets the bank from the device tree, not from the disk: `/chosen` has
`nvram-proxy-data` (the whole bank), `nvram-bank-size`, `nvram-bank-count` and
`nvram-current-bank`. XNU refuses proxy data whose length is not the bank size, and
panics on a wrong Adler-32.

To save, XNU needs an `IONVRAMController`. `AppleVirtIONVRAM` in
`com.apple.iokit.AppleVirtIOStorage` is one, and it exists only when the util disk
(Apple's VirtIO block device with role 2) is attached. When it appears, XNU looks for
the current bank on the disk again, and there it compares only the headers.

Before the kernel starts, `vphone-hv`:

1. reads both banks and takes the newest one whose Adler-32 is right. With none, it
   makes a new bank of the same size, with the partitions of a restored one. The
   kernel then saves to the disk as usual.
2. overwrites the header of a bank of version 1 or 2 whose Adler-32 is wrong. XNU would
   take it for the current one and save over the good bank.
3. carries out the Developer Mode request (below).
4. adds `com.apple.System.rtc-offset` when it is missing
   ([host clock sync](../Guest/host_clock_sync.md)).

A flush of the util disk is a full sync, unlike one of the root disk. The guest
flushes after each bank, and the next save goes over the bank before it.

A bank that holds data in another form is never written to: one with a right Adler-32
and a header that is not of version 1 or 2, or one of version 3. The guest's next save
could go over it, so this start is not saved at all.

Without a usable region or file, or with such a bank, the guest gets a small bank that
is not saved, as up to 3.3.2, and `[nvram]` lines in the machine's log say so. The util
disk is not attached then. A warm snapshot of an older version has no util disk; it is
attached when the snapshot is loaded and that guest, which looked for its disks long
before, does not use it.

## The Developer Mode request

AMFI writes `security-mode-change-enable` (`2`) when Settings asks for a restart.
iBoot reads it, deletes it, saves, and sets a 32-bit
`/chosen/security-mode-change-enable`. AMFI takes 1 or 2 there as "started for a
change" and waits for the user's answer in PreBoard; anything else, or no property,
means that this start cannot turn Developer Mode on.

`vphone-hv` does the same. The bank without the request is on the disk before the
property is set, so a request is good for one start. If it cannot be saved, the
property is not set and the request stays for the next start.

`vphone-hv` reads no other variable. iBoot's own (`boot-command`,
`recovery-boot-mode`, `auto-boot`, `boot-args` and the panic counters) have no effect
on a normal boot, and the PCC scrub that LLB does
([patch comparison](../0_binary_patch_comparison.md)) does not take place.

Whether Developer Mode is on is not in the NVRAM. AMFI asks the Secure Enclave's
credential manager ("trying to get developer mode status from ACM").

## Copies

The NVRAM goes with the identity.

| Copy | NVRAM |
| --- | --- |
| `vm clone`, snapshot, export | Kept: the copy is the same device |
| `vm clone --new-identity`, a machine made from a template | Emptied |
| A machine on a remote disk | Emptied, unless it keeps an identity |

Emptying writes zeros over both banks and leaves the boot firmware
(`VPhoneKit/VPhoneCoreKit/Bundle/VPhoneMachineNVRAM.swift`). It finds banks of versions 1
and 2; one in another form stays in the copy's file and never reaches its guest in a
normal boot.

In DFU mode iBoot, the restore and the guest use the same two banks.
