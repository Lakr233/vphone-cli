# Kernelcache recipes

Only the 26.1–26.4 beta cloudOS releases ship vphone600 components. On any
other cloudOS, `fw patch` takes the research board's (vresearch101) and rebuilds
its `kernelcache.release.vresearch101` with the iPhone virtualization kexts of a
donor kernelcache (`kernel-boot-vresearch101_kext_mix`, `KernelCacheMixer`).
These recipes say how, one per supported kernelcache. Details are in
`Research/0_binary_patch_comparison.md` ("The research board's kernelcache").

## Layout

```
bases/<iOS version>_<iPhone build>/
  manifest.json      the recipe (below)
  symbols.json.gz    symbol map: kernelcache address (decimal) to name(s)
  kexts.txt          bundle identifiers of the mix
donors/<id>/
  manifest.json      the donor kernelcache and the IPSW it is read from
  symbols.json.gz    symbol map, for a stripped donor
kernels/<id>/
  manifest.json      a kernelcache a guest boots unmixed (below)
  symbols.json.gz    its symbol map
```

Base `manifest.json`:

| Key | Meaning |
|---|---|
| `kernel.sha256`, `kernel.decompressedSHA256` | identify the research board kernelcache (IM4P or decompressed) |
| `kernel.kdk` | the KDK its extraction makes; a kernelcache whose kexts carry no `DTPlatformBuild` (26.6, 26.7) takes the build from here |
| `donor` | `donors/<id>`, which supplies the virtualization kexts |
| `builderLayout` | `kernel-last` (iOS 26.4+, kmutil of macOS 26.4+) or `kernel-first` |
| `guest`, `sources` | the guest family of a recipe of its own (`watch`, `homePod`), and its kext sources in order: each kext from the first that has it |
| `kextOverrides` | bundle identifier to the source it is taken from although an earlier one has it (`homepod_26.5_23L471`: AMFI, corecrypto, AppleImage4 and IOTimeSyncFamily from the base, IOgPTPPlugin from `vphone600_26.4_23E5207q`) |

Every manifest of a kernel a guest can boot (the iPhone bases, the vphone600
donors and `kernels/`) also names that kernel, for host-side kernel
introspection (the host reads the guest's memory and finds its symbols by
the booted kernel's UUID):

| Key | Meaning |
|---|---|
| `kernelUUID` | LC_UUID of the `com.apple.kernel` fileset entry, uppercase with hyphens |
| `kernelSegments` | that entry's segments, name to `[vmaddr, vmsize]` in the map's address space (zero-size ones left out) |

A mix moves the kernel's segments but keeps its UUID and every offset within
a segment, so a map address is carried over as segment plus offset. The watch
and HomePod bases share the kernel of `26.4_23E246` and `26.5_23F77` and do not
repeat it.

`kernels/` holds the vphone600 kernels that a guest of the beta cloudOS 26.2 and
26.3 boots as shipped, without a mix. They are not used to build anything; they
are there so that the host can read a running guest's kernel. Their manifests
have the donors' keys (`cloudOSSource`: the cloudOS the kernelcache comes from).
The 26.2 map is the earlier BinDiff symbolication of that kernelcache. The 26.3
one is carried over by function alignment from the 26.2, 26.1 and 26.4 beta maps,
as described under [Adding a base](#adding-a-base).

The bundle list is the base's kexts without the research-board-only ones
(CIOMesh, MLX5, Thunderbolt, RDMA, ...), plus the donor kexts that link against
the base kernel.

The donor `vphone600_26.4_23E5207q` is the vphone600 kernelcache of the 26.4
beta cloudOS, the last one with vphone600 components. Only that file is read
from the cloudOS IPSW, once, and kept with its extraction in
`~/.vphone/kernelcache/donors`.

The donors of the watch and HomePod recipes are kernelcaches of a Watch7,18 or
AudioAccessory5,1 IPSW. They are read the same way, from the IPSW in
`cloudOSSource`, so a recipe does not depend on the build of the guest: a later
watchOS links the kexts of the release the recipe was made for.

A new base also needs its cloudOS in `VPhoneFirmwareCatalog.researchBoardCloudOS`,
with the guest families that have a recipe of their own. The catalog derives
every pairing from that list, and a test compares it with these manifests.

The iOS 18 bases (18.1 to 18.7.2, the research board kernels of their own
release's cloudOS) take their kexts from `vphone600_26.1_23B78`, the vphone600
kernelcache of the public cloudOS 26.1. Mixing across versions cannot go by
name: each donor import was resolved by code identity in every base, and both
maps carry the names those targets have. 18.1 to 18.3.1 leave out the audio
kexts whose imports have no counterpart there (15 donor kexts instead of 18).

`kernels/vphone600_26.4_23E5207q_research` is the kernelcache a guest of the
26.4 beta cloudOS boots (`kernelcache.research.vphone600`), and the only native
one an extra kext (VMAppleKRW) can be linked into. The donor of that cloudOS is its
release kernelcache: the same kernel by LC_UUID, at other addresses, with the
release AppleMobileFileIntegrity and without AppleFirmwareKit and
EndpointSecurity. Its map is the donor's, each address carried over as image,
segment and offset. All images both have, AppleMobileFileIntegrity too, have
segments of the same size. The offsets of AppleMobileFileIntegrity's names were
checked against the calls and pointers other kexts have to them, which are the
same instructions in both. The research kernelcaches of cloudOS 26.1 to 26.3
have no recipe: they also need the kmutil of their own macOS release.

## Requirements

- KDK extraction is native to VPhone.bundle; no external `ipsw` is required.
  The recipe's gzip symbol map is decompressed in process.
- The kmutil the base was built with. Every kernelcache records it
  (`_PrelinkKCID`, `KernelManagement_host-<version>`), and only that
  version's kernel collection builder lays the mix out as Apple did: macOS 15
  and 26.0–26.3 link kernel-first, 26.4 and later kernel-last, 27 keeps the
  auth stubs. `KernelCollectionToolchain` takes this Mac's kmutil when it is
  that version, else the kmutil of the macOS release that ships it, read once
  out of that IPSW's recoveryOS image, with
  `libKernelCollectionBuilder.dylib` lifted out of its dyld shared cache
  (`DyldCacheDylibExtractor`, using `dyld_shared_cache_arm64e_x1` and the
  `arm64e.x1` slice on X1-only macOS 27+ hosts). They are kept in `~/.vphone/kernelcache/kmutil/<version>`.
  A base whose version no release in `KernelCollectionToolchain.releases`
  ships is refused before anything is extracted; adding a base of a new
  kmutil version means adding its macOS release there, after checking that
  release's recovery kmutil reports the version.
- No root. kmutil reads only kexts owned by root:wheel and not group- or
  world-writable, and links the host's own kexts in place of any others
  without a word; `libvphone-kmutil-shim.dylib` (inserted into the ad hoc
  signed kmutil) shows it the user's files that way, and gives it its own
  release's KernelManagement configuration.
- The kmutil of macOS 27 keeps every kext's `__auth_stubs`. After the link,
  `KernelCollectionStubCalls` makes the calls through them direct again and
  seals corecrypto's FIPS HMAC again, so the kernel patches find the call
  sites they find on a macOS 26 link
  (`Research/0_binary_patch_comparison.md`, "macOS 27's kmutil keeps auth stubs").

`vphone-cli fw kernelcache <vm>` stages the mix (the extractions and the
volume, in `~/.vphone/kernelcache/staged`) and links it, as the user. The
volume is linked from a clone in `/private/var/tmp` whose path has the length
of Apple's build root (below). `fw patch` takes the mix from the cache, and
builds it first when it runs as the user; root only reads it from the cache.

The native extractor revision participates in both donor and mix cache keys,
so older external-tool extractions are rebuilt.

Mixed kernelcaches are cached in `~/.vphone/kernelcache/mix`, keyed by the recipe,
with kmutil's log beside each. Remove `~/.vphone/kernelcache` to rebuild them.

kmutil records the absolute path of every codeless kext, so the volume is linked
at a path as long as the build root Apple linked the base in, read from the
base. The mix then does not depend on where it is built.

## Adding a base

A recipe comes from research, not from this repository:

1. Symbolicate the stripped kernelcache with BinDiff against a symbolicated KDK of
   the same family (`ipsw kernel symbolicate --bindiff <kdk> <kc> --json
   --aliases`, which writes every name of an address, as step 4 needs).
2. Fix wrong binds, checked against link symbols, PAC discriminators,
   same-generation macOS KDKs and C++ vtables, until every donor import binds
   and the extraction links. For example, BinDiff put `_get_task_map` on the
   wrong address in twelve maps and missed it in six. In the macOS KDKs
   (15.7.3 for iOS 18, 26.5.1 for 26 and later) `_get_task_map` loads
   `task->map` (`ldr x16, [x0, #0x28]`; from 26.4 with writeback,
   `ldr x16, [x0, #0x28]!`), returns 0 if it is NULL, otherwise authenticates
   it with discriminator `0x5ef8` and returns it (`mov x0, x16; ret`).
   `_get_task_pmap` loads and authenticates `task->map` the same way, then
   loads `map->pmap` (at `+0x40` up to 26.1, including the vphone600 26.1
   donor; at `+0x58` from 26.4), authenticates that with `0x250c` and returns
   it. Other functions begin with the same load but go on to call or load
   more; each of the 16 kernels the maps describe has exactly one function of
   either shape, and the maps now name those (`ipsw macho disass <kc>
   --fileset-entry com.apple.kernel --vaddr <address>`). Kexts that call
   `_get_task_map` (IOSurface, IOGPUFamily) import it under its `_kc.`
   placeholder, which stays the first name at that address (step 4).
3. Check the base: its extraction, linked again with Apple's bundle list, must be
   byte-identical to the shipped kernelcache.
4. For a stripped donor, put the import names of the donor extraction the maps
   were built against first in its map. Several names often share an address
   (folded stubs, inherited `_kc.` placeholders), and an import binds to the
   first one; another order makes kmutil fail with "could not find a kext which
   exports this symbol".
5. Build the mix, boot it, and add the map, bundle list and manifest here.
6. Name the kernel in the manifest (`kernelUUID`, `kernelSegments`), for every
   kernel a guest can boot: read the `LC_UUID` and the `LC_SEGMENT_64`s
   (`vmaddr`, `vmsize`) of the kernelcache's `com.apple.kernel` fileset entry,
   for example with `ipsw macho info --fileset-entry com.apple.kernel <kc>`, and
   leave out zero-size segments. The addresses are those of the kernelcache the
   map was made for. A base whose kernel is another recipe's (watch, HomePod)
   does not repeat them. `VPhoneVirtualization/Tests/run-guest-memory-tests.sh`
   checks that each map with a `kernelUUID` places `_kernproc` and
   `_kernel_pmap` inside those segments. The mixer reads neither key.

A kernel under `kernels/` is not mixed, so steps 2 to 5 do not apply; it needs
a map with `_kernproc` and `_kernel_pmap` right, and step 6. When no symbolicated
KDK of its family exists, as for the vphone600 26.3 kernel, the map can be carried
over from neighbouring builds by function alignment:

1. Take the functions of both kernels from `LC_FUNCTION_STARTS`.
2. Anchor on names defined at a function start in both (not `_kc.`
   placeholders), and keep the longest chain of anchors in the same address
   order in both; one xnu tree links in one order, so an anchor outside the
   chain marks a wrong name in one map.
3. Between two anchors, pair functions by position when both gaps hold the
   same number of them, and by similarity of their code with addresses and
   immediates masked otherwise.
4. Align against more than one neighbour and keep a name where at least two
   agree; for 26.3 the neighbours were 26.2, 26.1 and the 26.4 beta, and 26.2's
   name was kept where it was the only one.
5. Check `_kernproc` and `_kernel_pmap` by their uses: `_proc_pid` compares
   with `kernproc`, and `kernel_pmap` is a constant pointer to
   `kernel_pmap_store` that well over a hundred functions read.
