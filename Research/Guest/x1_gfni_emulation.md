# Emulate Apple proprietary GFNI SIMD instructions under `vphone-hv`

## Failure and reproduction

Booting an iPhone Duo (`iPhone19,4`, iOS 27.2 `24B91020`, `arm64e.x1`) guest on
`vphone-hv` (`Hypervisor.framework`) causes `promotedcontentd` to crash-loop on
startup with `EXC_BAD_INSTRUCTION (SIGILL)`:

- Faulting site: `APFoundation + 0xe4424` (`0x00201AC0`), followed in the same
  function by `0x00201CA1` (`+0xe444c`).
- `ESR_EL1 = 0x02000000` (`EC = 0x00`, unknown / undefined instruction).
- `termination`: `Illegal instruction: 4`, `byProc: exc handler`, `byPid: 1`.

Scanning the `iPhone19,4` `dyld_shared_cache_arm64e_x1` executable mappings
finds the same two proprietary Apple Silicon instruction encodings across
multiple `arm64e.x1` system frameworks (absent from `arm64e` iPadOS 27.0.1):

| Instruction family | Encoding | Operation | Example counts in `24B91020` cache |
| --- | --- | --- | --- |
| `0x00201800..0x00201BFF` | `0x00201800 \| (rn << 5) \| rd` | `GF2P8AFFINEQB` (`imm8 = 0`, 8×8 GF(2) bit-matrix affine transform per 64-bit lane) | `CoreALD` (1,513), `APFoundation` (163), `AppleMediaServices` (163), `AppleMediaServicesKitInternal` (163) |
| `0x00201C00..0x00201FFF` | `0x00201C00 \| (rn << 5) \| rd` | `GF2P8MULB` (byte-wise GF(2^8) multiplication mod `x^8 + x^4 + x^3 + x + 1`) | `CoreALD` (3,450), `APFoundation` (205), `AppleMediaServices` (205), `AppleMediaServicesKitInternal` (205) |

Both instructions execute natively on Apple Silicon macOS hosts (verified
against Apple M5 Pro hardware with 0 mismatches across all 65,536 byte pairs
for `0x00201C00` and 160,000 random bytes for `0x00201800`). Under public
`Hypervisor.framework` (`hv_vcpu_run`), EL2 disables this proprietary
`0x00201800..0x00201FFF` space (`ACTLR_EL1` cannot enable it) and delivers
`ESR_EL1 = 0x02000000` directly to guest EL1.

## Change and boundaries

`VPhoneGuestComponents/LaunchHook` now emulates `0x00201800..0x00201FFF` inside
PID 1's `EXC_BAD_INSTRUCTION` handler (`VPhoneX1Exception.c`) via a standalone,
host-testable module (`VPhoneX1Emulation.c`):

- `vp_probe_native_capabilities` probes both X1 (`PACIBSPPC` + `ADDPT`) and
  Apple GFNI (`0x00201820` + `0x00201C20`) independently in the startup `fork()`
  child. Either missing capability enables the PID 1 exception service (so
  GFNI emulation stays active under `vphone-hv` even on hosts with native
  `FEAT_PAuth_LR` + `FEAT_CPA`, and disables automatically if native).
- On a matching `EXC_BAD_INSTRUCTION` fault whose `code[1]` matches the word
  read at `pc`, `vp_emulate_simd_fault` reads `ARM_NEON_STATE64`, updates
  `v[rd]`, writes `ARM_NEON_STATE64` back, and advances `pc` by 4 bytes via
  `thread_convert_thread_state` (`TO_SELF` → `arm_thread_state64_set_pc_fptr`
  → `FROM_SELF`) and `thread_set_state`.
- No firmware patch declaration or preset is added. Non-X1 guests are
  untouched. Unrelated instructions continue through `vp_forward`.

## Validation

- `make -C VPhoneGuestComponents test-x1-emulation test-x1-lowering test-x1-task-exceptions`:
  ASan + UBSan host tests pass, including exhaustive 65,536-pair `GF2P8MULB`
  checks, `rd == rn` aliasing checks, decoder rejection boundaries, and a
  2,000-iteration cross-check against native Apple Silicon hardware.
- Full `VPhone` Debug bundle build + `Build/ValidateBundle.sh`: passed.
- Live verification on `iPhone19,4` (iOS 27.2 `24B91020` / cloudOS 26.4
  `23E5207q`) under `vphone-hv`:
  - Before fix: `promotedcontentd` crash-looped continuously (`last_exit_status: 4`,
    8+ crashes in ~2 minutes at `APFoundation + 0xe4424`, `0x00201AC0`).
  - After fix: `promotedcontentd` stayed alive (`last_exit_status: 0`, stable
    PID) with 0 crashes across ~75 seconds of boot and steady-state operation.

## The hypervisor's own emulation

Since 3.2.0 `vphone-hv` answers these instructions itself, before the guest's
kernel sees them. launchd's probe then finds no fault and leaves its emulation
off.

From 3.2.0 to 3.3.2 every result was lost. When a program traps, the kernel stores its
registers in the state of the thread (`stp q0, q1, [x0, #0x140]` and the 15
pairs after it, right behind `str x30, [x0, #0xf8]`), and loads them from there
when it returns. `vphone-hv` moved the program counter on in that state, but
wrote the result to the register of the virtual CPU. The program went on with
the old value: `0x57 × 0x83` gave `0x57` instead of `0xc1`, on cloudOS 26.4 and
27.2.

`vphone-hv` now reads and writes the saved registers. It takes their offset from
the stores in the kernel's text when a program first uses such an instruction.
The search over all 42 MiB of a 27.2 kernel cache took 3 to 8 ms, measured in a
virtual machine on an M4. The offset is not part of a saved machine state or of
the firmware cache, so both stay valid. If the stores are not found, vphone-hv
prints a warning, the kernel gets its exception and launchd emulates.

`make -C VPhoneHypervisor test-saved-gfni` compares all 65,536 products with a
table made from logarithms and every byte with every matrix row, and sends all
2,048 encodings through the trap.

A test program in the guest (iPhone19,4, iOS 27.2, host with M4) runs the
instructions themselves. The bundle was the same both times and had a switch that
wrote the result to the virtual CPU's register as before. The numbers are the same
on cloudOS 26.4 and 27.2:

| Compared with tables | Result in the virtual CPU's register | In the saved register |
| --- | --- | --- |
| 65,536 products, 16 in each register | 4,080 of 4,096 registers wrong | all right |
| Every byte with every matrix row | 32,768 of 32,768 registers wrong | all right |
| 8 threads, 13 pairs of registers, `v0`, `v31` and equal ones included | 160,000 of 160,000 runs wrong | all right |
| Other registers changed | 0 | 0 |

No host with M5 was tested with this change. Under Hypervisor.framework the
instructions trap on M5 as well (see above), so the same code answers them there.
On M1 and M4 they are illegal in macOS too.
