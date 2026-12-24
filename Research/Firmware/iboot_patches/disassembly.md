[iBoot Patch Analysis: iBSS / iBEC / LLB](../iboot_patches.md)

# Appendix: IDA Pseudocode / Disassembly

## A. Serial Label Banners (`ibss_main` @ `0x7006F71C`)

```
ibss_main (ROM @ 0x7006fa98):
; --- banner 1 ---
7006faa8  ADRL    X0, "\n\n=======================================\n"   ; 0x700F0546
7006fab0  BL      serial_printf
7006fab4  ADRL    X20, "::\n"
7006fabc  MOV     X0, X20
7006fac0  BL      serial_printf
...
; :: <build info lines> ::
...
7006fc30  BL      serial_printf
7006fc34  MOV     X0, X20
7006fc38  BL      serial_printf
; --- banner 2 ---
7006fc3c  ADRL    X0, "=======================================\n\n"    ; 0x700F05F3
7006fc44  BL      serial_printf
7006fc48  BL      sub_700C8674
```

Patcher writes `"Loaded iBSS"` at banner+1 (offset into the `===...===` run).

## B. image4_validate_property_callback (`0x70075350`)

**Pseudocode:**

```c
// image4_validate_property_callback — dispatches on image4 property tags.
// Returns 0 on success, -1 on failure.
// X22 accumulates the return code throughout the function.
//
// Property tags handled (FourCC → hex):
//   BORD=0x424F5244  CHIP=0x43484950  CEPO=0x4345504F  CSEC=0x43534543
//   DICE=0x45434944  EPRO=0x4550524F  ESEC=0x45534543  EKEY=0x454B4559
//   DPRO=0x4450524F  SDOM=0x53444F4D  CPRO=0x4350524F  BNCH=0x424E4348
//   pndp=0x706E6470  osev=0x6F736576  nrde=0x6E726465  slvn=0x736C766E
//   dpoc=0x64706F63  anrd=0x616E7264  exrm=0x6578726D  hclo=0x68636C6F
//   AMNM=0x414D4E4D
//
int64_t image4_validate_property_callback(tag, a2, capture_mode, a4, ...) {
    if (MEMORY[0x701004D8] != 1)
        goto dispatch;

    // Handle ASN1 types 1, 2, 4 via registered callbacks
    switch (*(_QWORD *)(a2 + 16)) {
        case 1: if (callback_bool) callback_bool(tag, capture_mode == 1, value); break;
        case 2: if (callback_int)  callback_int(tag, capture_mode == 1, value);  break;
        case 4: if (callback_data) callback_data(tag, capture_mode == 1, ptr, ptr, end, ...); break;
        default: log_printf(0, "Unknown ASN1 type %llu\n"); return -1;
    }

dispatch:
    // Main tag dispatch (capture_mode: 0=verify, 1=capture)
    if (capture_mode == 1) {
        switch (tag) {
            case 'BORD': ... // board ID
            case 'CHIP': ... // chip ID
            ...
        }
    } else if (capture_mode == 0) {
        switch (tag) {
            case 'BNCH': ... // boot nonce hash
            case 'CEPO': ... // certificate epoch
            ...
        }
    }
    // ... (21 property handlers)
    return x22;  // 0=success, -1=failure
}
```

**Epilogue disassembly (patch site):**

```
; At this point X22 = return value (0 or -1)
70075CFC  MOV     W22, #0xFFFFFFFF      ; set error return = -1
70075D00  LDUR    X8, [X29, #var_60]    ; load saved stack cookie
70075D04  ADRL    X9, "160D"            ; expected cookie value
70075D0C  LDR     X9, [X9]
70075D10  CMP     X9, X8                ; stack canary check
70075D14  B.NE    loc_70075E50          ; → stack_chk_fail   ◄── PATCH 2a: NOP
70075D18  MOV     X0, X22              ; return x22          ◄── PATCH 2b: MOV X0, #0
70075D1C  LDP     X29, X30, [SP, ...]  ; restore callee-saved
70075D20  LDP     X20, X19, [SP, ...]
70075D24  LDP     X22, X21, [SP, ...]
70075D28  LDP     X24, X23, [SP, ...]
70075D2C  LDP     X26, X25, [SP, ...]
70075D30  LDP     X28, X27, [SP, ...]
70075D34  ADD     SP, SP, #0x110
70075D38  RETAB
```

Effect: function always returns 0 (success) regardless of property validation.

## C. generate_nonce (`0x70087414`)

**Pseudocode:**

```c
// generate_nonce — creates a random 64-bit AP nonce.
// Called from platform_init when boot-nonce environment needs a new nonce.
//
uint64_t generate_nonce() {
    platform_state *ps = get_platform_state();

    if (ps->flags & 2)                     // nonce already generated?
        goto return_existing;

    uint64_t nonce = random64(0);           // generate random 64-bit value
    ps->nonce = nonce;                      // store at offset +40
    ps->flags |= 2;                         // mark nonce as valid

    if (ps->nonce_lo == 0) {                // sanity check
        get_platform_state2();
        log_assert(1630);                   // "nonce is zero" assertion
    return_existing:
        nonce = ps->nonce;
    }
    return nonce;
}
```

## D. Skip generate_nonce — `platform_init` (`0x70077064`)

**Disassembly (boot-nonce handling region):**

```
; --- Phase 1: read existing boot-nonce from env ---
70077744  ADRL    X8, "effective-security-mode-ap"
7007774C  STP     X8, X8, [SP, #var_238]
70077750  ADD     X8, X8, #("boot-nonce" - ...)    ; 1st ref to "boot-nonce"
70077754  BL      env_get                           ; read boot-nonce env var
70077758  STP     X24, X24, [SP, #var_2F0]
7007775C  ADRL    X7, ...
70077764  BL      sub_7007968C
70077768  ADD     X6, X19, #0x20
7007776C  BL      env_check_property                ; check if boot-nonce exists
70077770  TBZ     W0, #0, loc_7007778C              ; if no existing nonce, skip
70077774  BL      sub_700BF1D8                      ; get security mode
70077778  MOV     X23, X0
7007777C  BL      sub_700795D8
70077780  CCMP    X0, X2, #2, CS
70077784  B.CS    loc_70078C44                      ; error path
70077788  BL      sub_700798D0

; --- Phase 2: generate new nonce (PATCHED OUT) ---
7007778C  ADRL    X8, "boot-nonce"                  ; 2nd ref to "boot-nonce"
70077794  STP     X8, X8, [SP, #var_238]
70077798  ADD     X8, X8, #("dram-vendor" - ...)
7007779C  BL      env_set                           ; set boot-nonce env key
700777A0  BL      env_clear
700777A4  ADRL    X7, ...
700777AC  BL      sub_7007968C
700777B0  ADD     X6, X19, #0x20
700777B4  BL      env_check_property                ; check if nonce generation needed
700777B8  TBZ     W0, #0, loc_700777F0              ; ◄── PATCH 6: change to B (always skip)
700777BC  MOV     W0, #0
700777C0  BL      generate_nonce                    ; generate_nonce(0) — SKIPPED
700777C4  STR     X0, [SP, #var_190]                ; store nonce result
700777C8  BL      sub_70079680
700777CC  ADD     X8, SP, #var_190
700777D0  LDR     W9, [SP, #var_214]
700777D4  STR     X9, [SP, #var_2F0]
700777D8  ADRL    X7, ...
700777E0  ADD     X4, SP, #var_190
700777E4  ADD     X5, SP, #var_190
700777E8  ADD     X6, X8, #8
700777EC  BL      sub_700A8F24                      ; commit nonce to env

; --- Phase 3: continue with dram-vendor init ---
700777F0  ADRL    X8, "dram-vendor"                 ; ◄── branch target (skip lands here)
700777F8  STP     X8, X8, [SP, #var_238]
700777FC  ADD     X8, X8, #("dram-vendor-id" - ...)
70077800  BL      env_get
```

**Patch effect:** `TBZ W0, #0, 0x700777F0` → `B 0x700777F0`

Unconditionally skips the `generate_nonce(0)` call and all nonce storage logic,
jumping directly to the "dram-vendor" init. Preserves any existing AP nonce from
a previous boot or NVRAM.
