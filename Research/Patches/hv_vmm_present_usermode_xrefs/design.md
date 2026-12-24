[`kern.hv_vmm_present` user-mode call sites — iPhone17,3 26.1 (23B85)](../hv_vmm_present_usermode_xrefs.md)

# Design and method

## The design — blacklist-flip + kernel rename (opt-in since 2026-09-28)

**Not applied by default any more.** Both halves are blocked by the `standard`
preset and reachable only through `--preset extended` or two per-VM checkmarks,
because on a freshly restored 26.4 guest they mean a permanent black screen. The
reason is `bluetoothd`, and it is written out under B.3 below. What follows
describes the patch as it works when it *is* selected.

The patch pipeline takes a **kernel-rename + user-mode-blacklist**
approach. Summary:

* The Swift kernel patch `patch_hv_vmm_rename` (JB-26, Group B) renames
  the kernel's `hv_vmm_present` sysctl OID name in place to
  `Xv_vmm_present` (single byte change at offset 0 of the 14-byte
  cstring `\0hv_vmm_present\0`). After this kernel patch:
  - `sysctlbyname("kern.hv_vmm_present", ...)` returns ENOENT.
  - `sysctlbyname("kern.Xv_vmm_present", ...)` returns 1, the OID's
    real int value.
* The user-mode mangle pattern moved from byte 0 (`'k' → 'X'`,
  producing `Xern.hv_vmm_present` — unroutable because `Xern` isn't a
  top-level namespace) to byte 5 (`'h' → 'X'`, producing
  `kern.Xv_vmm_present` — keeps `kern.` intact, routes to the renamed
  OID).
* `scripts/patchers/cfw_patch_hv_vmm_dsc.py` now applies the mangle as
  a BLACKLIST. The list `DONT_PATCH_INSTALL_NAMES` names dylibs whose
  cstring is LEFT untouched — they query the original (now
  ENOENT-returning) name and cache 0 ("not in a VM"). Every other DSC
  dylib with the cstring gets the byte-5 mangle, queries the new name,
  and caches 1 ("in a VM", same as stock) — keeping graphics +
  compute/accel fast paths intact.
* The standalone-binary patch step over SSH (originally `cfw_install_jb.sh`
  JB-3.5 and `cfw_install_dev.sh` 6.5/7) was removed. With the kernel
  rename in place, those 6 rootfs binaries fall into the "unpatched → ENOENT
  → cache 0" bucket automatically.

  **This is the step that bricks a 26.4 guest.** "Cache 0" is not harmless for
  every rootfs binary: on 23E246 `bluetoothd` reads the sysctl (it did not on
  23B85), and a cached 0 sends it down a device-type table that has no entry for a
  virtual iPhone, so it crash-loops. The mangle covered only the 37 cstrings inside
  the shared cache; standalone executables were never touched. See the correction
  under B.3 for the full chain from there to a black screen.

The earlier whitelist-only design (no kernel patch, mangle a chosen
subset to ENOENT) is preserved for reference in the section
"Pre-blacklist whitelist enumeration" below, since the per-caller
classification work is still the source-of-truth for what each
binary's cstring usage actually looks like.

## What the sysctl is

`kern.hv_vmm_present` is defined in XNU at
`bsd/kern/hvg_sysctl.c:176`:

> `static SYSCTL_PROC(_kern, OID_AUTO, hv_vmm_present,`
> `    CTLTYPE_INT | CTLFLAG_ANYBODY | CTLFLAG_KERN | CTLFLAG_LOCKED, …)`

Backing handler `sysctl_vmm_present` (line 136 in the same file) returns
an `int`, computed on arm64 from `IODTGetDefault("vmm-present", …)` —
i.e. a device-tree key that Apple's Virtualization.framework /
PCC bring-up plants in the guest. On real hardware the key is absent
and the read returns `0`; on PCC/research VMs it returns `1`. That is
exactly the path you are flipping today by patching the kernel.

Because this is a single named OID with `CTLFLAG_ANYBODY`, every user-mode
reader funnels through the canonical `sysctlbyname()` shape:

```
adrp  x0, <page>            ; x0 = "kern.hv_vmm_present"
add   x0, x0, #<off>
sub   x1, x29, #4            ; x1 = &result (int)
mov   x2, sp                 ; x2 = &len (= 4)
mov   x3, #0                 ; newp
mov   x4, #0                 ; newlen
bl    _sysctlbyname
```

This shape is the matcher I used to flag “real readers” below.

## Method

1. Located the literal `"kern.hv_vmm_present\0"` inside every Mach-O of the
   rebuilt rootfs (the split DSC dylibs and every executable). 56 binaries
   matched on bytes alone.
2. For each match, parsed the LC\_SEGMENT\_64 layout and located the
   actual section. Anything that wasn't in `__TEXT,__cstring` (or another
   section flagged `S_CSTRING_LITERALS`, flag `0x2`) was investigated
   separately.
3. For each cstring hit, looked for ADRP+ADD or ADRP+LDR pairs in any
   executable section that compute the string's vm address, then walked
   forward up to ~24 instructions tracking simple register propagation
   (`mov xN, xM`).
4. Classified each xref:
   * `CANONICAL` — string ends up in `x0`, `x3=x4=0`, BL within the window.
     Matches `sysctlbyname(name, oldp, oldlenp, NULL, 0)`.
   * `PROBABLE` — string in `x0` and a BL in window, but `x3`/`x4` zeroing
     not seen.
   * `REFERENCED` — xref exists but it is loaded into a non-x0 register or
     used as an address anchor for adjacent data, not handed to a syscall.
   * `STORED` — string written into a struct (i.e. a registry, not a
     direct caller).
   * `DEAD` — string lives in `__cstring` but no executable instruction
     points at its page.

The full per-binary results (snippets, addresses, classification) are
saved at `outputs/hv_vmm_present_xref.json`.

## Recommended patch surface

Given the vphone-cli design intent ("VM-aware where it has to be,
device-like where it can be"), the smallest set that buys the most is:

1. **`libMobileGestalt.dylib`** — single biggest fan-in. Many other
   processes ask MG instead of calling `sysctlbyname` directly, so this
   one patch propagates.
2. **`CorePrescription`, `WatchdogServiceManagement`, `EmailFoundation`,
   `PhotoFoundation`, `FindMyBase`, `AirPlaySupport`, `TrialServer`,
   `CoreCDP`, `VisionKitCore`** — the consumer apps/services. Patching
   them gives the device-like surface for sync, mail, photos, find-my,
   etc.
3. **`AAAFoundation`, `AuthKit`, `IDSFoundation`, `DeviceIdentity`,
   `DeviceCheckInternal`, `MobileActivation`, `MobileActivationMigrator`,
   `ApplePushService`** — identity / push / activation. Patching here
   normalises the device's posture against Apple's anti-abuse signals.
4. **`StoreKit/storekitd`, `AppStoreDaemon/appstored`, `AppStoreUtilities`,
   `StoreKitUISceneService`** — App Store + IAP. Patch as a group.
5. **DO NOT patch (most likely):** `CoreML`, `CoreRE`, `Espresso`,
   `AppleNeuralEngine`, `RenderBox`, `WebGPU`, `caulk`, `CoreVideo`,
   `IOSurfaceAccelerator`, `HostInferenceProviderService`. These are the
   compute/accel libraries — pushing them onto the silicon path on a VM
   is the most likely way to cause new failures (no real ANE / no real
   AGX / no real H.265 hardware encoder available to take the call).
6. Ignore the false positives in section B entirely — they don't read
   the sysctl.

The exact byte-level patch shape that works for every CANONICAL site is
identical to what you already have in the kernel: turn the 1-bit boolean
that gets cached after the call into a constant 0. The ARM64 idiom
`cset wN, ne` (after `cmp wM, #0`) → `mov wN, #0` (3 byte-pattern
substitutions: `0x9f1f00b1` zero immediate move, etc.) is a one-instruction
patch per consumer.

If you'd rather skip the call entirely, replace the `bl <sysctlbyname>`
with `mov w0, #0` (success) and zero the result on the stack — also
one instruction, but now `w0=0` is read as the int result so the
post-call boolean naturally becomes 0.

## Files

* `outputs/hv_vmm_present_xref.json` — full per-binary xref dump
  (string addresses, xref addresses, classification, surrounding
  disassembly).
* `Research/hv_vmm_present_xref.json` — same dump committed in-tree.
