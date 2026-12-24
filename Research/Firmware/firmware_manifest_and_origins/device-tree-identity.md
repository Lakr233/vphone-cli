[Firmware Manifest & Component Origins](../firmware_manifest_and_origins.md)

# DeviceTree identity rewrites

## 9. DeviceTree identity rewrite

The vphone600ap DT carries 13 properties whose values contain the literals
`vphone600` / `VPHONE600` / `iPhone99,11` / `vmapple` / `vresearch`. Most are
load-bearing (kernel kext-matching, restore-time identity, IORegistry path
structure) and cannot be rewritten without breaking boot or restore.
`DeviceTreePatcher` rewrites the 8 that are either userland-facing identity
fields or SoC-generation descriptors with non-binding semantics.

| #  | Path                                                 | Property             | Original                                                  | Patched                                                  | Slot | Risk          |
|----|------------------------------------------------------|----------------------|-----------------------------------------------------------|----------------------------------------------------------|------|---------------|
| 2  | `device-tree`                                        | `target-sub-type`    | `"VPHONE600AP"`                                           | `"D47AP"`                                                | 12   | HIGHER        |
| 3  | `device-tree`                                        | `compatible[1]`      | secondary `"iPhone99,11"` (multi-string)                  | `"iPhone17,3"` (multi-string, primary `"VPHONE600AP"` preserved) | 48 | LOW |
| 10 | `device-tree/product`                                | `fdr-product-type`   | `"iPhone99,11"`                                           | `"iPhone17,3"`                                           | 12   | HIGHER        |
| 11 | `device-tree/product`                                | `sub-product-type`   | `"iPhone99,11"`                                           | `"iPhone17,3"`                                           | 12   | LOW           |
| 12 | `device-tree/product`                                | `unique-model`       | `"VPHONE600AP"`                                           | `"D47AP"`                                                | 12   | LOW           |
| 6  | `device-tree/arm-io`                                 | `device_type`        | `"vresearch1-io"`                                         | `"t8140-io"` (matches d47ap)                             | 14   | MEDIUM        |
| 7  | `device-tree/arm-io`                                 | `soc-generation`     | `"VResearch1"`                                            | `"H17"` (matches d47ap)                                  | 11   | MEDIUM-LOW    |
| 13 | `device-tree/product/vphone600-gestalt-variants`     | `name` (node name)   | `"vphone600-gestalt-variants"`                            | `"d47-gestalt-variants"`                                 | 27   | LOW-MEDIUM    |

**Properties intentionally left at vphone600 values** (with the empirical
reason for each):

- `device-tree.target-type` (`"VPHONE600"`) — Tier 2 attempt broke restore;
  iBoot / restored_external read this and reject the device when the value
  doesn't match the BuildManifest's signed identity.
- `device-tree.model` (`"iPhone99,11"`) — Tier 1 attempt broke restore;
  same reason as `target-type`.
- `device-tree.compatible[0]` (`"VPHONE600AP"`) — IOKit's platform-expert
  matching at boot binds against the FIRST entry of `compatible`. Rewriting
  it to `D47AP` forces `_PE_init_platform_expert` to look for a D47AP-claiming
  kext, which doesn't exist in our kernelcache. Panic guaranteed.
- `device-tree/arm-io.compatible` / `device_type` / `soc-generation`
  (vmapple1 / vresearch1-io / VResearch1) — bind the vmapple1 IO controller
  kext, GIC, and PCIe drivers. Rename → no kext claims the SoC IO → boot
  panic.
- `device-tree/arm-io/gic.compatible`, `device-tree/arm-io/pcie.compatible` —
  same family as arm-io entries.
- `device-tree/product/vphone600-gestalt-variants` (node name) — referenced
  by libMobileGestalt-equivalent code that looks up the subtree by literal
  node name. Rename breaks the lookup.

**Compatible multi-string surgical rewrite** (#3). The original blob is:

```
[0..10]  "VPHONE600AP"       (11 bytes)
[11]     NUL
[12..22] "iPhone99,11"       (11 bytes)
[23]     NUL
[24..46] "AppleVirtualPlatformARM" (23 bytes)
[47]     NUL
```

Patched (slot length preserved at 48):

```
[0..10]  "VPHONE600AP"        ← unchanged: platform-expert bind site
[11]     NUL
[12..21] "iPhone17,3"
[22]     NUL
[23..45] "AppleVirtualPlatformARM"
[46]     NUL
[47]     NUL (pad)
```

`AppleVirtualPlatformARM` shifts 1 byte earlier but every consumer walks
the blob by NUL-terminators, none depend on a fixed byte offset within
the property. IOKit's platform-expert match against `VPHONE600AP` (first
entry) is unaffected; the second entry, which userland walks of the
compatible[] list see when enumerating identifiers, now reports
`iPhone17,3`.

**Risk classification.**

- **LOW** (#3, #11, #12) — read only by userland identity APIs
  (libMobileGestalt, IORegistry queries, App Store device class).
  No iBoot / restored_external / TSS dependency.
- **HIGHER** (#2, #10) — `target-sub-type` is in the same restore-signed
  family as `target-type` (already proven to break restore);
  `fdr-product-type` is read by Factory-Data-Restore code paths that may
  check it against the BuildManifest. If restore fails after a build that
  enables these, remove them first and try the remaining LOW-risk three
  in isolation.

Wiring: all 5 patches are declared in
`Sources/FirmwarePatcher/DeviceTree/DeviceTreePatcher.swift` under
`propertyPatches`. The serializer rebuilds the entire tree on every run,
so each new value is written at the same slot length as the original.
The `compatible` patch uses a new `PropertyValue.bytes(Data)` case that
takes a pre-built byte blob (necessary because the multi-string layout
contains embedded NULs).

## 10. Post-restore DT identity rewrite (EXP-JB-6)

The properties under "known-bad from prior rounds" (root `model`, root
`target-type`) cannot be edited at fw_patch time because
`restored_external` / iBoot's restore mode cross-checks them against the
BuildManifest's signed `SupportedProductTypes`. But that cross-check
fires **only during installation**. After restore completes, the boot
path is

```
AVPBooter (patched), or OpenAVB on new machines
   → iBSS / iBEC (image4_validate_property_callback bypass patches)
   → LLB (image4 bypass + rootfs bypass patches)
   → iBoot (research) → DT loaded from disk
   → kernel → sysctls populated from DT
```

The image4 bypass patches we already ship are what allow every
fw_patch-time IM4P modification to boot at all — they make the IM4M's
stored digest irrelevant on subsequent boots. So an additional IM4P
modification applied **after** restore completes is in-policy with the
project's existing trust-chain bypass.

The **EXP-JB-6** install step exploits this (in `cfw_install_exp.sh`
only — JB and DEV variants do NOT run it). While the install pipeline
still has `/mnt5` (the preboot volume) mounted in ramdisk mode, it:

1. Pulls `/mnt5/<boot-hash>/usr/standalone/firmware/devicetree.img4` to
   the host.
2. Runs `scripts/patchers/cfw_patch_post_restore_dt.py`, which:
   - Unwraps img4 → IM4P → decompresses LZFSE → DT blob (via pyimg4).
   - Applies the three restore-unsafe edits (table below).
   - Re-compresses LZFSE → repacks IM4P → repacks IMG4 with the original
     IM4M.
3. Pushes the modified img4 back to the same path.
4. The device reboots out of ramdisk; iBoot loads the modified DT;
   kernel populates `machine_info` from the new property values.

| Property                  | Before (post-Tier-1b state on disk)                                       | After (EXP-JB-6 rewrites to)                                            | Slot |
|---------------------------|---------------------------------------------------------------------------|-------------------------------------------------------------------------|------|
| `device-tree.model`       | `"iPhone99,11"`                                                           | `"iPhone17,3"`                                                          | 12   |
| `device-tree.target-type` | `"VPHONE600"`                                                             | `"D47"`                                                                 | 10   |
| `device-tree.compatible`  | `["VPHONE600AP", "iPhone17,3", "AppleVirtualPlatformARM"]` (post-Tier-1b) | `["D47AP", "VPHONE600AP", "AppleVirtualPlatformARM"]` (reordered)       | 48   |

The `compatible` rewrite is a **reorder**, not a replacement: VPHONE600AP
stays in the list (now as the second entry), so IOKit's platform-expert
match against the AppleVMApple1IO kext still binds. `compatible[0]`
becomes D47AP, which is what userland's `hw.model` resolves to.

Userland-visible effects after the next boot:

- `sysctl hw.machine` → `"iPhone17,3"` (was `"iPhone99,11"`)
- `sysctl hw.product` → `"iPhone17,3"` (was `"iPhone99,11"`)
- `sysctl hw.model`   → `"D47AP"`      (was `"VPHONE600AP"`)
- Settings → General → About → Model Identifier reflects the new
  ProductType.
- Every `MGCopyAnswer` key backed by `IOPlatformExpertDevice` properties
  picks up the new values.

Idempotence: the patcher reads the existing DT, applies edits, and
writes back only if there's a difference. A second run on an
already-patched devicetree.img4 detects target-state-already-met and
exits without rewriting.

Wiring:

* `scripts/patchers/cfw_patch_post_restore_dt.py` — host-side patcher.
  Uses pyimg4 for img4↔IM4P+LZFSE round-trip; mirrors the DT format
  parser/serializer from `DeviceTreePatcher.swift`.
* `scripts/cfw_install_exp.sh [EXP-JB-6]` — install step that runs after
  JB-5 (LaunchDaemon deploy) and before the CLEANUP/umount block, in the
  EXP install script only. Discovers the boot-manifest-hash via the same
  `get_boot_manifest_hash` helper used by earlier install steps. Tolerates
  a missing devicetree.img4 with warn-and-skip rather than aborting the
  install. JB and DEV install scripts do NOT carry this step.

Why this is restore-safe (and the fw_patch-time version was not):

- **fw_patch-time path** modifies the IM4P bytes that are sent during
  restore. iBoot's restore mode reads each IM4P and (via the image4
  validation callback the iBSS/iBEC/LLB patches already neuter) accepts
  its digest mismatch — but some other path inside `restored_external`
  enforces the top-level `SupportedProductTypes` check independently and
  rejects DT.model values that don't appear in that list.
- **EXP-JB-6 post-restore path** never re-runs the BuildManifest check.
  Subsequent boots validate IM4P contents against the IM4M only — which
  the image4 bypass patches already wave through. So the same byte
  change that's fatal at restore is harmless after restore.
