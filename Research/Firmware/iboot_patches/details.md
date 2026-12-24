[iBoot Patch Analysis: iBSS / iBEC / LLB](../iboot_patches.md)

# Patch Details (RELEASE variant, 26.3)

## Patch 1: Serial Labels

**Purpose:** Replace two `===...===` banner strings with descriptive labels for
serial log identification.

**Anchoring:** Find runs of ≥20 `=` characters in the binary. There are exactly
4 such runs, but only the first 2 are the banners (the other 2 are
`"Start of %s serial output"` / `"End of %s serial output"` format strings).

| Patch   | File Offset | VA           | Original   | Patched       |
| ------- | ----------- | ------------ | ---------- | ------------- |
| Label 1 | `0x084549`  | `0x700F0549` | `=====...` | `Loaded iBSS` |
| Label 2 | `0x0845F4`  | `0x700F05F4` | `=====...` | `Loaded iBSS` |

Label text changes per mode: `Loaded iBSS` / `Loaded iBEC` / `Loaded LLB`.

**Containing function:** `sub_7006F71C` (main boot function, ~0x9B4 bytes).

## Patch 2: image4_validate_property_callback

**Purpose:** Force the image4 property validation callback to always return 0
(success), bypassing signature/property verification for all image4 objects.

**Function:** `sub_70075350` (~0xA98 bytes) — the image4 property callback handler.
Dispatches on 4-char property tags (BORD, CHIP, CEPO, CSEC, DICE, BNCH, etc.)
and validates each against expected values.

**Anchoring pattern:**

1. `B.NE` followed immediately by `MOV X0, X22`
2. `CMP` within 8 instructions before the `B.NE`
3. `MOVN W22, #0` or `MOV W22, #-1` (setting error return = -1) within 64 instructions before

The `B.NE` is the stack canary check at the function epilogue. `X22` holds the
computed return value (0 = success, -1 = failure). The patch forces return 0
regardless of validation results.

| Patch       | File Offset | VA           | Original          | Patched      |
| ----------- | ----------- | ------------ | ----------------- | ------------ |
| NOP b.ne    | `0x009D14`  | `0x70075D14` | `B.NE 0x70075E50` | `NOP`        |
| Force ret=0 | `0x009D18`  | `0x70075D18` | `MOV X0, X22`     | `MOV X0, #0` |

**Context (function epilogue):**

```
70075CFC  MOV     W22, #0xFFFFFFFF      ; error return code
70075D00  LDUR    X8, [X29, #var_60]    ; load stack canary
70075D04  ADRL    X9, "160D"            ; expected canary
70075D0C  LDR     X9, [X9]
70075D10  CMP     X9, X8                ; canary check
70075D14  B.NE    loc_70075E50          ; → panic if mismatch  ← NOP
70075D18  MOV     X0, X22              ; return x22           ← MOV X0, #0
70075D1C  LDP     X29, X30, [SP, ...]  ; epilogue
...
70075D38  RETAB
```

## Patch 3: Boot-args (iBEC / LLB only)

**Purpose:** Replace the default boot-args format string `"%s"` with
`"serial=3 -v debug=0x2014e %s"` to enable serial output, verbose boot,
and debug flags.

This is the only source of the guest's boot-args. iBoot formats the kernel
command line with this string, and the trailing `%s` takes the `boot-args`
from iBoot's own NVRAM banks in `nvram.bin`, which are empty after a restore.
The host cannot add to them: `VZMacAuxiliaryStorage`'s
`_setDataValue:forNVRAMVariableNamed:` writes a different store, which this
iBoot never reads. vphone-vm wrote `serial=3 debug=0x104c04` there before every
boot until 2026-10; the guest never saw it, and the write was removed. A custom
variable written the same way does not reach the guest's
`IODeviceTree:/options` either. To change the guest's boot-args, change
`IBootPatcher.bootArgs` or `extraBootArgs` and run `cfw install` again.

**Anchoring:**

1. Find `"rd=md0"` string → search nearby for standalone `"%s"` (NUL-terminated)
2. Find `ADRP+ADD X2` pair referencing that `"%s"` offset
3. Write new string to a NUL-padded area, redirect ADRP+ADD to it

| Patch   | File Offset | VA           | Description            |
| ------- | ----------- | ------------ | ---------------------- |
| String  | `0x023F40`  | `0x700D5F40` | New boot-args string   |
| ADRP x2 | `0x0122E0`  | `0x700DE2E0` | Redirect to new page   |
| ADD x2  | `0x0122E4`  | `0x700DE2E4` | Redirect to new offset |

## Patch 4: Rootfs Bypass (LLB only)

**Purpose:** 5 patches that bypass root filesystem signature verification,
allowing modified rootfs to boot.

| #   | File Offset | VA           | Original      | Patched | Anchor                |
| --- | ----------- | ------------ | ------------- | ------- | --------------------- |
| 4a  | `0x02B068`  | `0x700D7068` | `CBZ W0, ...` | `B ...` | error code `0x3B7`    |
| 4b  | `0x02AD20`  | `0x700D6D20` | `B.HS ...`    | `NOP`   | `CMP X8, #0x400`      |
| 4c  | `0x02B0BC`  | `0x700D70BC` | `CBZ W0, ...` | `B ...` | error code `0x3C2`    |
| 4d  | `0x02ED6C`  | `0x700DAD6C` | `CBZ X8, ...` | `NOP`   | `LDR X8, [xN, #0x78]` |
| 4e  | `0x02EF68`  | `0x700DAF68` | `CBZ W0, ...` | `B ...` | error code `0x110`    |

**Anchoring techniques:**

- **4a, 4c, 4e:** Find unique `MOV W8, #<error>` instruction, the `CBZ` is 4 bytes
  before. Convert conditional branch to unconditional `B` (same target).
- **4b:** Find unique `CMP X8, #0x400`, NOP the `B.HS` that follows.
- **4d:** Scan backwards from error `0x110` for `LDR X8, [xN, #0x78]` + `CBZ X8`,
  NOP the `CBZ`.

## Patch 5: Panic Bypass (LLB only)

**Purpose:** Prevent panic when a specific boot check fails.

**Anchoring:** Find `MOV W8, #0x328` followed by `MOVK W8, #0x40, LSL #16`
(forming constant `0x400328`), walk forward to `BL; CBNZ W0`, NOP the `CBNZ`.

| Patch    | File Offset | VA           | Original       | Patched |
| -------- | ----------- | ------------ | -------------- | ------- |
| NOP cbnz | `0x01A038`  | `0x70086038` | `CBNZ W0, ...` | `NOP`   |

## Patch 6: Skip generate_nonce (iBSS only, JB flow)

**Purpose:** Skip nonce generation to preserve the existing AP nonce. Required for
deterministic DFU restore — without this, iBSS generates a random nonce on each
boot, which can interfere with the restore process.

**Function:** `sub_70077064` (~0x1C00 bytes) — iBSS platform initialization.

**Anchoring:** Find `"boot-nonce"` string reference via ADRP+ADD, then scan forward
for: `TBZ/TBNZ W0, #0` + `MOV W0, #0` + `BL` pattern. Convert `TBZ/TBNZ` to unconditional `B`.

| Patch      | File Offset | VA           | Original                 | Patched        |
| ---------- | ----------- | ------------ | ------------------------ | -------------- |
| Skip nonce | `0x00B7B8`  | `0x700777B8` | `TBZ W0, #0, 0x700777F0` | `B 0x700777F0` |

**Disassembly context:**

```
70077750  ADD     X8, X8, #("boot-nonce" - ...)   ; 1st ref: read nonce env var
70077754  BL      sub_70079590                     ; env_get
...
7007778C  ADRL    X8, "boot-nonce"                 ; 2nd ref: nonce generation block
70077798  ADD     X8, X8, #("dram-vendor" - ...)
7007779C  BL      sub_70079570                     ; env_set
700777A0  BL      sub_700797B4
...
700777B4  BL      sub_7009F620                     ; check if nonce needed
700777B8  TBZ     W0, #0, loc_700777F0             ; skip if bit0=0  ← patch to B
700777BC  MOV     W0, #0
700777C0  BL      sub_70087414                     ; generate_nonce(0)
700777C4  STR     X0, [SP, ...]                    ; store nonce
...
700777F0  ADRL    X8, "dram-vendor"                ; continue init
```

The `generate_nonce` function (`sub_70087414`) calls a random number generator
(`sub_70083FA4`) to create a new 64-bit nonce and stores it in the platform state.
The patch makes the `TBZ` unconditional so the nonce generation block is always
skipped, preserving whatever nonce was already set (or leaving it empty).

**Current placement (rewrite/JB path):**
This patch is intentionally kept in the JB extension path (`fw_patch_jb.py` +
`IBootJBPatcher`) so the base flow remains unchanged. Use JB flow when you need
deterministic nonce behavior for restore/research scenarios.
