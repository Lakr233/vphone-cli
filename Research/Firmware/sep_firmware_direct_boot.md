# The SEP firmware in a direct boot

Who gives the SEP its firmware when a guest boots without iBoot, and why iOS 16 and 17
need it in memory before the kernel starts. The code is `vphone_sep_preload_firmware`
in `VPhoneHypervisor/vphone_hv_sep.c`, called by `vphone_hv_boot.c`; its tests are
`VPhoneHypervisor/Tests/SepFirmwareTests.c` (`make test-sep-firmware`).

## Two ways

| | In memory | By `seputil` |
| --- | --- | --- |
| Who loads `sep-firmware.img4` | iBoot, before the kernel | `seputil`, which launchd starts first |
| Range `SEPFW` in `/chosen/memory-map` | the image | not used |
| `sepfw-loaded` on `/arm-io/sep` | 4 bytes, 1 | not there |
| Who tells the SEP | the kernel, when the SEP ROM is ready | the kernel, on request 6 of `AppleSEPManager`'s user client |

Both need `sepfw-load-at-boot` in `/chosen`. A 2.x guest booted through iBoot and took
the first way. A direct boot reserved the range but left it empty and did not set the
property, so from 3.0 every guest took the second.

## Why iOS 16 and 17 did not start

Request 6 takes 4 numbers in the cloudOS 26.1 kernel (23B85); the fourth is the boot
slot. `seputil` of iOS 16.6.1 and 17.7 passes 3. The kernel compares the count before it
calls the function and answers `kIOReturnBadArgument`; `seputil` exits with 5 and
launchd stops the guest about 2 seconds after it started:

```text
init_data_protection: load fw returned 0xe00002c2
```

`seputil` of iOS 18.0, 18.6.2, 26.4 and 27.2 passes 4. The function checks the count a
second time and panics when it differs, so a change of the table alone would not help.

All of them look for `sepfw-loaded` first. With 4 bytes that are not 0 they set up the
gigalocker and leave the load out. A property with another type or size is an error.

## What vphone-hv does

`VPhoneHypervisorBootPlanner.preloadsSEPFirmware` decides by the iOS version in the
machine's `restore-info.json`, the record that also decides about `if_attach_nx=0x3`:
iOS 16 and 17 find the firmware in memory. For every other version, for DFU, and without
a recorded version nothing changes. There is no option.

For these guests a direct boot, on every start:

1. reads `sep-firmware.img4` from the staged firmware. The unsigned `.im4p` that a
   firmware folder may have instead is not used: the kernel takes the manifest from the
   image.
2. copies it to the reserved range, 4 MiB below the end of the kernel's boot memory. The
   image of cloudOS 26.1 has 3.3 MB.
3. sets `SEPFW` to that address and the image's length, rounded up to a 16 KiB page. The
   kernel reads the real length from the image's DER header. It frees the range when the
   SEP runs, whole pages only, so an unrounded length would lose the last one.
4. sets `sepfw-loaded` to 1. The kernel looks only whether the property exists, so it is
   left out completely when there is no firmware in memory.

If the file is missing, is not an IMG4 or does not fit, the log has `[SEP] firmware not
preloaded` with the reason, and the guest gets the same device tree as before.

A guest that restarts gets new memory and a new copy. A machine that resumes from a
saved state does not run this code.

## How to check it on another version

- `seputil` is in the restore ramdisk. Find the string `load fw returned`, go to the
  `IOConnectCallMethod` before it, and read the count of numbers there (`w3`). The
  selector is an argument of the function, 6 in its caller (`w4`).
- In the kernel, the request table of `AppleSEPManager`'s user client has the count
  after the function pointer of entry 6.
- In a guest's log, `SEP firmware preloaded in memory` is the first way and `Loading SEP
  FW` the second. `SEP/OS is alive` follows in both.
