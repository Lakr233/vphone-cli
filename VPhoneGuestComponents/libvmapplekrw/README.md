# libvmapplekrw

Kernel read and write for iOS in a virtual machine. It stands for a kernel that an attacker has already broken, so that what comes after can be tested: what the PPL, the SPTM, KTRR, PAC and the rest still hold back.

It switches nothing off and goes around nothing:

- `kr64` is one load in the kernel, `kw64` is one store. There is no check before them and no second mapping of the page.
- An access that the kernel is not allowed, such as a write to a page table or to the kernel's text, panics as on a phone. So does an address that is not mapped.
- There is no physical read or write, no call of kernel functions and no allocation.

## What is in it

| Product | What it is |
|---|---|
| `libvmapplekrw.kext` | The kernel extension, `dev.owngoal.libvmapplekrw`. It has to be linked into the kernelcache |
| `vmapplekrw` | The command for iOS |
| `libvmapplekrw.a` | The same for programs in C, see [`vmapplekrw.h`](include/vmapplekrw/vmapplekrw.h) |
| `libkrw-vmapplekrw.dylib` | A plugin for [libkrw](https://github.com/Siguza/libkrw) with `kbase`, `kread` and `kwrite` |

A program needs the entitlement `dev.owngoal.libvmapplekrw.allow`, and `com.apple.security.iokit-user-client-class` with `VMAppleKRWUserClient`.

## In C

```c
vmapplekrw_client_t *client;
vmapplekrw_info_t info;
uint64_t value;

vmapplekrw_open(&client);
vmapplekrw_get_info(client, VMAPPLEKRW_PAC_NONE, 0, &info);
kr64(client, info.kernel_base, &value);
kw64(client, address, value);
```

`vmapplekrw_info_t` says where the kernel is: its slide, its base, the base of the kernelcache, the registers of its page tables and its linear mappings of physical memory. With a key (`VMAPPLEKRW_PAC_IA`, `IB`, `DA` or `DB`) and a context the three bases come signed, and `pac_key` says with what. `vmapplekrw_phystokv()` turns a physical address into the kernel's own address for it.

## On the command line

```sh
vmapplekrw info                       # add --pac ia --context 0x1234 for signed bases
vmapplekrw kexts --filter Sandbox
vmapplekrw kr64 0xfffffff007004000 4
vmapplekrw kw64 0xffffffe000123450 0x41
vmapplekrw ptwalk 0xfffffff007004000  # the entries, and where the kernel has them mapped
```

`--json` works with each of them. `kexts` needs a kernelcache of iOS 16 or later. `ptwalk` reads the tables with `kr64`.

## The kernel's address

Whoever links the kext into a kernelcache can fill in `gVMAppleKRWAnchor` (see [`vmapplekrw_anchor.h`](include/vmapplekrw/vmapplekrw_anchor.h)), which it finds by its magic number. Then the slide is exact. Otherwise the kext looks for the kernel's header below a function of the kernel.

## Building

Xcode with the SDKs of macOS and iOS is needed.

```sh
make        # build/libvmapplekrw.kext and build/guest
make test   # unit tests on the Mac
```

## License

MIT, see [`LICENSE`](LICENSE). This project was called OpenKRW before version 2.
