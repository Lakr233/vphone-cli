[`kern.hv_vmm_present` user-mode call sites — iPhone17,3 26.1 (23B85)](../hv_vmm_present_usermode_xrefs.md)

# Patcher and passthrough

## Patcher implementation (Dev + JB only)

Implemented as part of the existing `cfw_install_dev.sh` /
`cfw_install_jb.sh` flows; the regular `cfw_install.sh` is left
untouched (per design — the regular variant stays "as honest as
possible", and the device-likeness layer is opt-in via the dev or
jb variants).

**Patch shape, every site** — 1-byte cstring mangle:

```
cstring "kern.hv_vmm_present\0"    →    "Xern.hv_vmm_present\0"
        ^ byte 0 = 'k' (0x6B)           ^ byte 0 = 'X' (0x58)
```

The kernel returns `ENOENT` for the mangled name; the canonical
post-call error check (`cbnz w0, skip` / `cmp w0,#0 ; b.ne skip`)
takes the skip-cache path, so the cached "is_vmm" byte stays at its
initial 0 (stack pre-zeroed by `stur wzr` or BSS-zero for a global
`oldp`). Idempotent: a re-run can't find the unmangled cstring and
no-ops.

We don't touch executable code — only one byte of string data in
`__TEXT,__cstring`. The kernel call still happens (so sysctl
instrumentation still sees activity), it just fails the
name-to-MIB translation.

**What gets patched**

| Tier             | Scope                | Where applied                                             |
| ---------------- | -------------------- | --------------------------------------------------------- |
| DSC dylibs (20)  | Identity / store / consumer-services (see list above) | DSC chunks inside the SystemOS Cryptex DMG, while it is mounted on the host |
| Standalone (6)   | MobileActivationMigrator, CheckerBoard, StoreKitUISceneService, storekitd, appstored, CorePrescriptionService.xpc | Pulled from the device rootfs over SSH, patched, ldid-signed, pushed back |
| Compute / accel (10) | CoreML, Espresso, ANE, CoreRE, RenderBox, WebGPU, caulk, IOSurfaceAccelerator, HostInferenceProviderService | **Not patched** — leaving these alone preserves their VM-aware fast-path bypasses |

**Source files**

* `scripts/patchers/cfw_patch_hv_vmm.py` — standalone cstring patcher
  (`patch_hv_vmm(filepath)`): finds occurrences of `"kern.hv_vmm_present\0"`
  in `__cstring` (and the objc method/class name pools, for safety) and
  rewrites byte 0 from `'k'` to `'X'`.
* `scripts/patchers/cfw_dsc_chunks.py` — chunked-DSC byte-level helper:
  vmaddr ↔ chunk-fileoff mapping, executable-mapping cstring scan,
  byte read/write at a vmaddr, and Mach-O header walk-back to resolve
  a vmaddr to the containing dylib's install name.
* `scripts/patchers/cfw_patch_hv_vmm_dsc.py` — DSC-native orchestrator.
  No external `ipsw` dependency. For every `"kern.hv_vmm_present\0"`
  occurrence found in any executable mapping, walks back to the
  containing dylib's Mach-O header, reads `LC_ID_DYLIB`, and — if the
  install name is in the explicit `PATCH_INSTALL_NAMES` whitelist —
  rewrites the first byte of the cstring through
  `DSCChunks.write_at_vma`. After all whitelisted byte-mangles, calls
  `cfw_dsc_codesign.reattest_modified_pages` to recompute the SHA-256
  slot hash in the containing DSC chunk's `CS_CodeDirectory` for every
  affected 16 KiB page (see below — this is required on hardware with
  `codeSigningMonitor == 2`). The whitelist is one entry per line in
  the source file so an operator can comment out individual dylibs
  during bisection. (An earlier draft used `bl _sysctlbyname` →
  `movn w0,#0` instruction patching and an `ipsw dyld extract` path;
  both were scrapped — the former because it modifies executable
  bytes which has the same per-page-hash risk as the cstring approach
  but a larger surface area, and the latter because `ipsw` returns a
  Mach-O whose load-command file offsets reference the original DSC
  chunk's file layout, making it unparseable as a standalone Mach-O.)
* `scripts/patchers/cfw_dsc_codesign.py` — page-hash re-attestation.
  Without this pass, every byte-mangle invalidates the affected 16 KiB
  page's SHA-256 slot hash in the chunk-level `CS_CodeDirectory`. On
  iPhone17,3 / iOS 26.1 (`codeSigningMonitor == 2`), TXM enforces
  per-page integrity at demand-page-in (XNU defers exec-page
  validation to TXM for `csm_associated` mappings —
  `research/reference/xnu/osfmk/vm/vm_fault.c:2763-2780`). Concrete
  repro before re-attestation: `lsd-2026-05-11-035240.ips` faults
  inside MobileActivation's __TEXT at offset `0x13DC0`, in the same
  16 KiB page as the mangled cstring (offset `0x106C6`). The
  re-attestation rewrites only the 32-byte slot whose page contains
  a modified byte; the CDHash side-effect (CD blob hash changes
  when slots change) is accepted by TXM at DSC mount time
  (empirically verified — device boots with re-attested DSC).
* `scripts/patchers/cfw.py` — adds the `patch-hv-vmm-dsc <chunks_dir>`
  subcommand. (A `patch-hv-vmm <binary>` subcommand existed when this
  was written and no longer does: it and `cfw_patch_hv_vmm_rootfs.py`
  were removed in the blacklist-flip redesign, which made the
  standalone rootfs mangle unnecessary. See item 8 in
  `Research/0_binary_patch_comparison.md`.)
* `scripts/patch_hv_vmm_userland.sh` — thin wrapper used by the
  install scripts.
* `scripts/cfw_install_dev.sh` — DSC patch is applied while the
  SystemOS Cryptex DMG is still mounted on the host (inside step
  `[1/7]`); standalone binaries are patched over SSH in new step
  `[6.5/7]`.
* `scripts/cfw_install_jb.sh` — pre-step before invoking the
  regular `cfw_install.sh`: decrypts the SysOS Cryptex into the
  same cache file `cfw_install.sh` would, mounts it, applies the
  DSC patch, unmounts. The unmodified `cfw_install.sh` then sees
  the cached (already-patched) DMG. Standalone binaries are patched
  in new step `[EXP-JB-3.5]` after the base install completes (EXP variant only).

## Dylibs that must keep seeing VM=1 (graphics + accel passthrough)

Empirically validated: lying to these dylibs about VM presence breaks
the boot graphics path or the compute/accel fast paths. They MUST
read 1 (or the original truthful value) at runtime to function. Under
the new blacklist-flip design they are therefore NOT in
`DONT_PATCH_INSTALL_NAMES` — which means the byte-5 mangle IS applied
to their cstrings, they query the renamed kernel sysctl
`kern.Xv_vmm_present`, and the kernel returns 1 to them just like a
stock device would.

| Dylib                                                          | Why a lie breaks it                                                                                                                                                                                              |
| -------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `/usr/lib/libMobileGestalt.dylib`                              | Highest fan-in answer source. Forcing it to think "not a VM" sends the whole display-init chain into paths that demand real silicon display hardware.                                                            |
| `PrivateFrameworks/PhotoFoundation.framework/PhotoFoundation`  | Photos / image pipeline ties into the boot display path (asset decode + thumbnail rendering touches the same Metal surfaces the boot UI uses).                                                                   |
| `PrivateFrameworks/AirPlaySupport.framework/AirPlaySupport`    | AirPlay screen-mirroring plumbing registers as a display source at boot; lying about VM mode flips the registration path.                                                                                        |
| `PrivateFrameworks/VisionKitCore.framework/VisionKitCore`      | Camera / vision-intelligence stack hooks into the boot-time display chain on this device.                                                                                                                        |
| `Frameworks/CoreVideo.framework/CoreVideo`                     | Directly in the display pipeline — lying routes the boot display path through code that assumes physical capture surfaces.                                                                                       |
| `Frameworks/CoreML.framework/CoreML`                           | Compute fast-path. The VM-aware bypass is what prevents CoreML from trying to drive real ANE.                                                                                                                    |
| `PrivateFrameworks/Espresso.framework/Espresso`                | Same — neural-net inference dispatch.                                                                                                                                                                            |
| `PrivateFrameworks/AppleNeuralEngine.framework/AppleNeuralEngine` | ANE driver bring-up.                                                                                                                                                                                          |
| `PrivateFrameworks/CoreRE.framework/CoreRE`                    | Reality Engine dispatch.                                                                                                                                                                                         |
| `PrivateFrameworks/RenderBox.framework/RenderBox`              | Graphics dispatch.                                                                                                                                                                                               |
| `PrivateFrameworks/WebGPU.framework/WebGPU`                    | GPU dispatch.                                                                                                                                                                                                    |
| `PrivateFrameworks/caulk.framework/caulk`                      | HW codec dispatch.                                                                                                                                                                                               |
| `PrivateFrameworks/IOSurfaceAccelerator.framework/IOSurfaceAccelerator` | IOSurface accelerator dispatch.                                                                                                                                                                          |
| `ExtensionKit/Extensions/HostInferenceProviderService.appex/HostInferenceProviderService` | On-device ML inference host.                                                                                                                                                                  |

Under the new design these libs are not enumerated in code — they
implicitly fall into "not blacklisted → patched → sees VM=1" by
virtue of NOT being in `DONT_PATCH_INSTALL_NAMES`. To explicitly
exclude a different lib from the patch (force it to lie about VM
presence), add its install name to the blacklist. The build / install
flow is idempotent in re-attestation (`cfw_patch_hv_vmm_dsc.py` will
detect already-mangled cstrings on a re-run and re-sync slot hashes
for their pages), so toggling an entry in or out of the blacklist
doesn't require a fresh IPSW unpack — but doing so after a previous
install requires `rm -f vm/.cfw_temp/CryptexSystemOS.dmg` to force a
fresh DSC mount.

## What is verified vs. inferred

Verified by direct disassembly + Mach-O byte inspection:
* The 35 CANONICAL sites use `sysctlbyname("kern.hv_vmm_present", &int, &len, NULL, 0)`.
* The 4 entitlement-plist-only matches are pure plist substring hits.
* The 7 sandbox-profile-only matches are inside a compiled SBPL blob
  (string lives in `__TEXT,__const`, no executable xref, identical
  byte signature across the seven binaries).
* The 9 DEAD-string matches really are unreferenced (no ADRP/LDR
  computes the address; no 8-byte little-endian or 36-bit chained-fixup
  shape contains it).
* `SoundAnalysis` uses our string only as an offset anchor.

Inferred from framework / binary path and the canonical caching shape
(not from runtime tracing): the mapping in the table above of "what
each caller uses the result for". The disassembly proves *that* they
read the OID and how; it does not prove *what they branch on*. Every
"likely role" / "patching effect" claim above should be confirmed by
running the patched dylib and observing behaviour.
