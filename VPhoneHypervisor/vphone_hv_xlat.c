#define _DARWIN_C_SOURCE
#include "vphone_hv_xlat.h"

#include <string.h>

enum {
    VP_XLAT_PACIASP    = 0xD503233FU,
    VP_XLAT_PACIBSP    = 0xD503237FU,
    VP_XLAT_AUTIASP    = 0xD50323BFU,
    VP_XLAT_AUTIBSP    = 0xD50323FFU,
    VP_XLAT_RETAA      = 0xD65F0BFFU,
    VP_XLAT_RETAB      = 0xD65F0FFFU,
    VP_XLAT_AUTIA1716  = 0xD503219FU,
    VP_XLAT_AUTIB1716  = 0xD50321DFU,
    VP_XLAT_MRS_SPRR0  = 0xD53EF1A0U,
    VP_XLAT_MRS_SCXT0  = 0xD53BD0E0U,
};

static inline bool lower_fixed_pac(uint32_t insn, uint32_t *rep) {
    switch (insn) {
    case 0xDAC1A3FEU: /* PACIASPPC */
    case 0xDAC183FEU: /* PACNBIASPPC */
        *rep = VP_XLAT_PACIASP;
        return true;
    case 0xDAC1A7FEU: /* PACIBSPPC */
    case 0xDAC187FEU: /* PACNBIBSPPC */
        *rep = VP_XLAT_PACIBSP;
        return true;
    case 0xDAC1BBFEU: /* AUTIA171615 */
        *rep = VP_XLAT_AUTIA1716;
        return true;
    case 0xDAC1BFFEU: /* AUTIB171615 */
        *rep = VP_XLAT_AUTIB1716;
        return true;
    default:
        return false;
    }
}

static inline bool lower_pc_pac(uint32_t insn, uint32_t *rep) {
    switch (insn & 0xFFE0001FU) {
    case 0xF380001FU: /* AUTIASPPCi */
        *rep = VP_XLAT_AUTIASP;
        return true;
    case 0xF3A0001FU: /* AUTIBSPPCi */
        *rep = VP_XLAT_AUTIBSP;
        return true;
    case 0x5500001FU: /* RETAASPPCi */
        *rep = VP_XLAT_RETAA;
        return true;
    case 0x5520001FU: /* RETABSPPCi */
        *rep = VP_XLAT_RETAB;
        return true;
    default:
        break;
    }
    switch (insn & 0xFFFFFC1FU) {
    case 0xDAC1901EU: /* AUTIASPPCr */
        *rep = VP_XLAT_AUTIASP;
        return true;
    case 0xDAC1941EU: /* AUTIBSPPCr */
        *rep = VP_XLAT_AUTIBSP;
        return true;
    default:
        break;
    }
    switch (insn & 0xFFFFFFE0U) {
    case 0xD65F0BE0U: /* RETAASPPCr */
        *rep = VP_XLAT_RETAA;
        return true;
    case 0xD65F0FE0U: /* RETABSPPCr */
        *rep = VP_XLAT_RETAB;
        return true;
    default:
        return false;
    }
}

static inline bool lower_checked_add_sub(uint32_t insn, uint32_t *rep) {
    uint32_t fixed = insn & 0xFFE0E000U;
    bool sub;
    if (fixed == 0x9A002000U) sub = false;      /* ADDPT */
    else if (fixed == 0xDA002000U) sub = true;  /* SUBPT */
    else return false;

    uint32_t rd = insn & 31U;
    uint32_t rn = (insn >> 5) & 31U;
    uint32_t shift = (insn >> 10) & 7U;
    uint32_t rm = (insn >> 16) & 31U;
    if (rd == 31U || rn == 31U) {
        if (shift > 4U) return false;
        *rep = (sub ? 0xCB206000U : 0x8B206000U) | (rm << 16) | (shift << 10) | (rn << 5) | rd;
    } else {
        *rep = (sub ? 0xCB000000U : 0x8B000000U) | (rm << 16) | (shift << 10) | (rn << 5) | rd;
    }
    return true;
}

static inline bool lower_checked_madd_sub(uint32_t insn, uint32_t *rep) {
    uint32_t fixed = insn & 0xFFE08000U;
    bool sub;
    if (fixed == 0x9B600000U) sub = false;      /* MADDPT */
    else if (fixed == 0x9B608000U) sub = true;  /* MSUBPT */
    else return false;

    *rep = (sub ? 0x9B008000U : 0x9B000000U) | (insn & 0x001F7FFFU);
    return true;
}

bool vphone_xlat_lower_x1_insn(uint32_t insn, uint32_t *out_replacement) {
    if (!out_replacement) return false;
    return lower_fixed_pac(insn, out_replacement) ||
           lower_pc_pac(insn, out_replacement) ||
           lower_checked_add_sub(insn, out_replacement) ||
           lower_checked_madd_sub(insn, out_replacement);
}

static inline bool is_pac_epilogue(uint32_t insn, size_t *distance, bool *key_b) {
    switch (insn & 0xFFE0001FU) {
    case 0x5500001FU: /* RETAASPPCi */
    case 0xF380001FU: /* AUTIASPPCi */
        *key_b = false;
        break;
    case 0x5520001FU: /* RETABSPPCi */
    case 0xF3A0001FU: /* AUTIBSPPCi */
        *key_b = true;
        break;
    default:
        return false;
    }
    *distance = (size_t)((insn >> 5) & 0xFFFFU);
    return true;
}

static inline bool is_pac_prologue(uint32_t insn, bool key_b) {
    if (key_b) return insn == 0xDAC1A7FEU || insn == 0xDAC187FEU;
    return insn == 0xDAC1A3FEU || insn == 0xDAC183FEU;
}

size_t vphone_xlat_lower_x1_page(
    const uint32_t *orig_words,
    uint32_t *copy_words,
    size_t count,
    size_t fault_word_idx,
    bool also_sprr_scxtnum0
) {
    if (!orig_words || !copy_words || count == 0U) return 0U;
    size_t rewrites = 0U;

    /* 1. Lower the exact faulting instruction word first. */
    if (fault_word_idx < count) {
        uint32_t rep = 0U;
        if (copy_words[fault_word_idx] == orig_words[fault_word_idx] &&
            vphone_xlat_lower_x1_insn(orig_words[fault_word_idx], &rep)) {
            copy_words[fault_word_idx] = rep;
            rewrites++;
        }
    }

    /* 2. Lower all verified paired PAuth_LR prologue/epilogue pairs on this page
     * (and any SPRR_PERM_EL0 reads if SCXTNUM_EL0 is active). */
    for (size_t i = 0; i < count; i++) {
        uint32_t w = orig_words[i];
        if (also_sprr_scxtnum0 && (w & ~0x1FU) == VP_XLAT_MRS_SPRR0 && copy_words[i] == w) {
            copy_words[i] = VP_XLAT_MRS_SCXT0 | (w & 0x1FU);
            rewrites++;
            continue;
        }
        size_t dist = 0U;
        bool key_b = false;
        if (is_pac_epilogue(w, &dist, &key_b) && dist > 0U && dist <= i &&
            is_pac_prologue(orig_words[i - dist], key_b)) {
            uint32_t rep = 0U;
            if (copy_words[i] == w && vphone_xlat_lower_x1_insn(w, &rep)) {
                copy_words[i] = rep;
                rewrites++;
            }
            size_t pidx = i - dist;
            if (copy_words[pidx] == orig_words[pidx] && vphone_xlat_lower_x1_insn(orig_words[pidx], &rep)) {
                copy_words[pidx] = rep;
                rewrites++;
            }
        }
    }
    return rewrites;
}

static inline uint8_t gf2p8_mul_byte(uint8_t a, uint8_t b) {
    uint8_t p = 0U;
    for (int bit = 0; bit < 8; bit++) {
        uint8_t mask = (uint8_t)-(b & 1U);
        p ^= (uint8_t)(a & mask);
        uint8_t hi = (uint8_t)-(a >> 7);
        a = (uint8_t)((a << 1) ^ (0x1BU & hi));
        b >>= 1;
    }
    return p;
}

bool vphone_xlat_emulate_gfni(uint32_t insn, uint8_t vd[16], const uint8_t vn[16]) {
    if (!vd || !vn || !vphone_xlat_is_gfni_insn(insn)) return false;
    uint8_t out[16];
    if ((insn & 0x00000400U) != 0U) {
        /* GF2P8MULB */
        for (size_t i = 0; i < 16U; i++) {
            out[i] = gf2p8_mul_byte(vd[i], vn[i]);
        }
    } else {
        /* GF2P8AFFINEQB (imm8 = 0) */
        for (size_t lane = 0; lane < 2U; lane++) {
            size_t base = lane * 8U;
            for (size_t b = 0; b < 8U; b++) {
                uint8_t x = vd[base + b];
                uint8_t res = 0U;
                for (size_t r = 0; r < 8U; r++) {
                    uint8_t p = (uint8_t)__builtin_parity((unsigned)(x & vn[base + r]));
                    res |= (uint8_t)(p << (7U - r));
                }
                out[base + b] = res;
            }
        }
    }
    memcpy(vd, out, 16U);
    return true;
}
