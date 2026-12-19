#include "VPhoneX1Emulation.h"

#include <stddef.h>
#include <string.h>

// Apple Silicon proprietary GF(2^8) SIMD instructions emitted in arm64e.x1
// system frameworks (APFoundation, AppleMediaServices, CoreALD, etc.):
//   0x00201800 | (rn << 5) | rd : GF2P8AFFINEQB (imm8 = 0)
//   0x00201C00 | (rn << 5) | rd : GF2P8MULB (mod x^8 + x^4 + x^3 + x + 1)
//
// Hypervisor.framework disables this proprietary 0x00201800..0x00201FFF space
// at EL2, delivering ESR_EL1 EC=0x00 (EXC_BAD_INSTRUCTION) to guest EL1.
enum {
    VP_GFNI_MASK = 0xFFFFF800u,
    VP_GFNI_BASE = 0x00201800u,
    VP_GFNI_MUL_BIT = 0x00000400u,
};

static uint8_t vp_parity8(uint8_t value) {
    value ^= (uint8_t)(value >> 4);
    value ^= (uint8_t)(value >> 2);
    value ^= (uint8_t)(value >> 1);
    return (uint8_t)(value & 1u);
}

static uint8_t vp_gf2p8_mul(uint8_t a, uint8_t b) {
    uint8_t product = 0;
    for (int bit = 0; bit < 8; bit++) {
        if ((b & 1u) != 0) {
            product ^= a;
        }
        uint8_t high = (uint8_t)(a & 0x80u);
        a = (uint8_t)(a << 1);
        if (high != 0) {
            a ^= 0x1Bu;
        }
        b >>= 1;
    }
    return product;
}

static void vp_gf2p8_affine(const uint8_t src[16], const uint8_t mat[16],
    uint8_t dst[16]) {
    for (size_t lane = 0; lane < 2; lane++) {
        size_t base = lane * 8;
        for (size_t byte = 0; byte < 8; byte++) {
            uint8_t x = src[base + byte];
            uint8_t out = 0;
            for (size_t row = 0; row < 8; row++) {
                if (vp_parity8((uint8_t)(x & mat[base + row])) != 0) {
                    out |= (uint8_t)(1u << (7u - row));
                }
            }
            dst[base + byte] = out;
        }
    }
}

bool vp_x1_is_emulated_simd_instruction(uint32_t instruction) {
    return (instruction & VP_GFNI_MASK) == VP_GFNI_BASE;
}

bool vp_x1_emulate_simd_instruction(uint32_t instruction, uint8_t vregs[32][16]) {
    if (vregs == NULL || !vp_x1_is_emulated_simd_instruction(instruction)) {
        return false;
    }

    uint32_t rd = instruction & 31u;
    uint32_t rn = (instruction >> 5) & 31u;

    uint8_t src_d[16];
    uint8_t src_n[16];
    uint8_t dst[16];
    memcpy(src_d, vregs[rd], sizeof(src_d));
    memcpy(src_n, vregs[rn], sizeof(src_n));

    if ((instruction & VP_GFNI_MUL_BIT) != 0) {
        for (size_t i = 0; i < 16; i++) {
            dst[i] = vp_gf2p8_mul(src_d[i], src_n[i]);
        }
    } else {
        vp_gf2p8_affine(src_d, src_n, dst);
    }

    memcpy(vregs[rd], dst, sizeof(dst));
    return true;
}
