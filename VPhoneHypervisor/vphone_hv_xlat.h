#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/*
 * Rosetta 2-style static ARM64E_X1 instruction translator and Apple GFNI SIMD
 * emulator for VPhoneHypervisor shadow CodeCopy pages and HVC #0x5058 traps.
 */

/* Lowers a single ARM64E_X1 (FEAT_PAuth_LR / FEAT_CPA) instruction word to its
 * plain arm64e equivalent. Returns true if lowered, false otherwise. */
bool vphone_xlat_lower_x1_insn(uint32_t insn, uint32_t *out_replacement);

/* Lowers all verified paired PAuth_LR (PAC*SPPC <-> AUT/RET*SPPCi) sites within
 * a 16 KiB code page (`count` 32-bit words) plus the faulting instruction at
 * `fault_word_idx` (if < count). Optionally also rewrites MRS SPRR_PERM_EL0 ->
 * MRS SCXTNUM_EL0 on the same page. Returns number of words rewritten. */
size_t vphone_xlat_lower_x1_page(
    const uint32_t *orig_words,
    uint32_t *copy_words,
    size_t count,
    size_t fault_word_idx,
    bool also_sprr_scxtnum0
);

/* Apple Silicon proprietary GF(2^8) SIMD instructions (0x00201800..0x00201FFF):
 *   0x00201800 | (rn << 5) | rd : GF2P8AFFINEQB (imm8 = 0)
 *   0x00201C00 | (rn << 5) | rd : GF2P8MULB (mod x^8 + x^4 + x^3 + x + 1) */
static inline bool vphone_xlat_is_gfni_insn(uint32_t insn) {
    return (insn & 0xFFFFF800U) == 0x00201800U;
}

/* Emulates Apple GF2P8AFFINEQB / GF2P8MULB on 16-byte SIMD vectors (in-place on vd). */
bool vphone_xlat_emulate_gfni(uint32_t insn, uint8_t vd[16], const uint8_t vn[16]);
