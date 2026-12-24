[iBoot Patch Analysis: iBSS / iBEC / LLB](../iboot_patches.md)

# Appendix E: Nonce Skip — IDA Pseudocode Before/After

## generate_nonce (`sub_70087414`)

```c
unsigned __int64 generate_nonce()
{
  platform_state *ps = get_platform_state();

  if ( (ps->flags & 2) != 0 )           // nonce already generated?
    goto return_existing;

  uint64_t nonce = random64(0);          // generate random 64-bit value
  *(uint64_t *)(ps + 40) = nonce;        // store nonce
  *(uint32_t *)ps |= 2u;                // mark nonce as valid

  if ( !*(uint32_t *)(ps + 40) )         // sanity: nonce_lo == 0?
  {
    v4 = get_platform_state2();
    log_assert(v4, 1630);                // "nonce is zero" assertion
  return_existing:
    nonce = *(uint64_t *)(ps + 40);      // return existing nonce
  }
  return nonce;
}
```

## platform_init — boot-nonce region: BEFORE patch

```c
  // --- Phase 1: read existing boot-nonce from env ---
  env_get(...,                                    /*0x70077754*/
    "effective-security-mode-ap",
    "effective-security-mode-ap", ...);
  env_check_property(...);                        /*0x7007776c*/
  if ( (v271 & 1) != 0 )                         /*0x70077770*/
  {
    // existing nonce found — security mode check
    v97 = get_security_mode();                    /*0x70077778*/
    v279 = validate_security(v97);                /*0x7007777c*/
    if ( !v42 || v279 >= v280 )                   /*0x70077780*/
      goto LABEL_311;                             // error path
  }

  // --- Phase 2: set boot-nonce env, check if generation needed ---
  env_set(...,                                    /*0x7007779c*/
    "boot-nonce",
    "boot-nonce", ...);
  env_clear();                                    /*0x700777a0*/
  v290 = env_check_property(...);                 /*0x700777b4*/

  if ( (v290 & 1) != 0 )                         /*0x700777b8  ← TBZ W0, #0*/
  {
    nonce = generate_nonce();                     /*0x700777c4  ← BL generate_nonce*/
    sub_70079680(nonce);                          /*0x700777c8*/
    sub_700A8F24(...);                            /*0x700777ec  — commit nonce to env*/
  }

  // --- Phase 3: continue with dram-vendor init ---
  env_get(...,                                    /*0x70077800*/
    "dram-vendor",
    "dram-vendor", ...);
```

## platform_init — boot-nonce region: AFTER patch

```c
  // --- Phase 2: set boot-nonce env ---
  env_set(...,                                    /*0x7007779c*/
    "boot-nonce",
    "boot-nonce", ...);
  env_clear();                                    /*0x700777a0*/
  v290 = env_check_property(...);                 /*0x700777b4*/

  // generate_nonce() block ELIMINATED by decompiler
  // (unconditional B at 0x700777B8 makes it dead code)

  // --- Phase 3: continue with dram-vendor init ---
  v298 = env_get(...,                             /*0x70077800*/
    "dram-vendor",
    "dram-vendor", ...);
```

**Patch effect in decompiler:** The entire `if` block containing `generate_nonce()`
is removed. The decompiler recognizes the unconditional `B` creates dead code and
eliminates it entirely — execution flows straight from `env_check_property()` to
the `"dram-vendor"` env_get.

## Byte Comparison

Reference: `patch(0x1b544, 0x1400000e)` (26.1 RESEARCH, hardcoded)

|              | Reference (26.1)    | Dynamic (26.3 RELEASE) | Dynamic (26.3 RESEARCH) |
| ------------ | ------------------- | ---------------------- | ----------------------- |
| **Offset**   | `0x1B544`           | `0x0B7B8`              | `0x0BC08`               |
| **Original** | `TBZ W0, #0, +0x38` | `TBZ W0, #0, +0x38`    | `TBZ W0, #0, +0x38`     |
| **Patched**  | `B +0x38`           | `B +0x38`              | `B +0x38`               |
| **Bytes**    | `0E 00 00 14`       | `0E 00 00 14`          | `0E 00 00 14`           |

All three produce byte-identical `0x1400000E` — same branch delta `+0x38` (14 words)
across all variants. Only the file offset differs between versions.
