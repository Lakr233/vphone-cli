[iBoot Patch Analysis: iBSS / iBEC / LLB](../iboot_patches.md)

# Files, layout and patches

## Source Files

All six vresearch101 iBoot variants share just two unique **payload** binaries
(after IM4P decode/decompress):

| Variant       | IM4P Size | Raw Size | Payload SHA256 (first 16) | Fourcc |
| ------------- | --------- | -------- | ------------------------- | ------ |
| iBSS RELEASE  | 303068    | 605312   | `4c9e7df663af76fa`        | ibss   |
| iBEC RELEASE  | 303098    | 605312   | `4c9e7df663af76fa`        | ibec   |
| LLB RELEASE   | 303068    | 605312   | `4c9e7df663af76fa`        | illb   |
| iBSS RESEARCH | 308188    | 622512   | `8c3cc980f25f9027`        | ibss   |
| iBEC RESEARCH | 308218    | 622512   | `8c3cc980f25f9027`        | ibec   |
| LLB RESEARCH  | 308188    | 622512   | `8c3cc980f25f9027`        | illb   |

**Key finding:** This "identical" claim is strictly about the decoded payload bytes.
At the IM4P container level, iBSS/iBEC/LLB are still different files (different
fourcc and full-file hashes). Within each build variant (RELEASE or RESEARCH),
the decoded payload bytes are identical.

Mode/stage identity is therefore not encoded as different payload binaries in
these pristine IPSW extracts; it comes from how the boot chain loads and treats
each image.

`fw_patch.py` targets the RELEASE variants, matching the BuildManifest identity
(`PCC RELEASE` for LLB/iBSS/iBEC). The dynamic patcher works on both variants.

> Note: if you compare files under `vm/...` **after** running patch scripts,
> RELEASE payloads will no longer be identical (expected), because mode-specific
> patches are applied to iBEC/LLB.

## Binary Layout

Single flat ROM segment (no Mach-O, no sections):

| Property    | RELEASE           | RESEARCH          |
| ----------- | ----------------- | ----------------- |
| Base VA     | `0x7006C000`      | `0x7006C000`      |
| Size        | 605312 (591.1 KB) | 622512 (607.9 KB) |
| Compression | BVX2 (LZFSE)      | BVX2 (LZFSE)      |
| Encrypted   | No                | No                |

File offset = VA − `0x7006C000`.

## Patch Summary

### Base Patches (`fw_patch.py` via `IBootPatcher`)

| #   | Patch                  | iBSS  | iBEC  |  LLB   | Total |
| --- | ---------------------- | :---: | :---: | :----: | :---: |
| 1   | Serial labels (×2)     |  ✅   |  ✅   |   ✅   |   2   |
| 2   | image4 callback bypass |  ✅   |  ✅   |   ✅   |   2   |
| 3   | Boot-args redirect     |   —   |  ✅   |   ✅   |   3   |
| 4   | Rootfs bypass          |   —   |   —   |   ✅   |   5   |
| 5   | Panic bypass           |   —   |   —   |   ✅   |   1   |
|     | **Subtotal**           | **4** | **7** | **13** |       |

### JB Extension Patch (implemented)

| #   | Patch                               | Base | JB  |
| --- | ----------------------------------- | :--: | :-: |
| 6   | **Skip generate_nonce** (iBSS only) |  —   | ✅  |

Status: implemented in `IBootJBPatcher.patch_skip_generate_nonce()` and applied
by `fw_patch_jb.py` (JB flow). This follows the current pipeline split where
base boot patching stays minimal and nonce control is handled in JB/research flow.

## RELEASE vs RESEARCH_RELEASE Variants

Both variants work with all dynamic patches. Offsets differ but the patcher
finds them by pattern matching:

| Patch                             | RELEASE offset | RESEARCH offset |
| --------------------------------- | -------------- | --------------- |
| Serial label 1                    | `0x084549`     | `0x0861C9`      |
| Serial label 2                    | `0x0845F4`     | `0x086274`      |
| image4 callback (nop)             | `0x009D14`     | `0x00A0DC`      |
| image4 callback (mov)             | `0x009D18`     | `0x00A0E0`      |
| Skip generate*nonce *(JB patch)\_ | `0x00B7B8`     | `0x00BC08`      |

`fw_patch.py` targets RELEASE, matching the BuildManifest identity
(PCC RELEASE for LLB/iBSS/iBEC). The reference script used RESEARCH_RELEASE.
Both work — the dynamic patcher is variant-agnostic.

## Cross-Version Comparison (26.1 → 26.3)

Reference hardcoded offsets (26.1 RESEARCH_RELEASE) vs dynamic patcher results
(26.3 RELEASE):

| Patch          | 26.1 (hardcoded) | 26.3 RELEASE (dynamic) | 26.3 RESEARCH (dynamic) |
| -------------- | ---------------- | ---------------------- | ----------------------- |
| Serial label 1 | `0x84349`        | `0x84549`              | `0x861C9`               |
| Serial label 2 | `0x843F4`        | `0x845F4`              | `0x86274`               |
| image4 nop     | `0x09D10`        | `0x09D14`              | `0x0A0DC`               |
| image4 mov     | `0x09D14`        | `0x09D18`              | `0x0A0E0`               |
| generate_nonce | `0x1B544`        | `0x0B7B8`              | `0x0BC08`               |

Offsets shift significantly between versions and variants, confirming that
hardcoded offsets would break. The dynamic patcher handles all combinations.

## Status

`patch_skip_generate_nonce()` is active in the JB path via
`IBootJBPatcher` and `fw_patch_jb.py` (iBSS JB component enabled).
