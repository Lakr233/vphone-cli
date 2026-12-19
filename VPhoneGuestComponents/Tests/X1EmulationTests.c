#include "VPhoneX1Emulation.h"

#include <assert.h>
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>

static sigjmp_buf probe_jump;
static void probe_sigill(int sig) {
    (void)sig;
    siglongjmp(probe_jump, 1);
}

static bool host_executes_gfni(void) {
    struct sigaction prev = {0};
    struct sigaction action = {0};
    action.sa_handler = probe_sigill;
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGILL, &action, &prev) != 0) return false;
    bool ok = false;
    if (sigsetjmp(probe_jump, 1) == 0) {
        __asm__ volatile(
            "movi v0.16b, #0\n"
            "movi v1.16b, #0\n"
            ".long 0x00201820\n"
            ".long 0x00201C20\n"
            ::: "v0", "v1"
        );
        ok = true;
    }
    sigaction(SIGILL, &prev, NULL);
    return ok;
}

static void hw_gf2p8_affine_v0_v1(const uint8_t d[16], const uint8_t n[16],
    uint8_t out[16]) {
    uint8x16_t vd = vld1q_u8(d);
    uint8x16_t vn = vld1q_u8(n);
    __asm__ volatile(
        "mov v0.16b, %0.16b\n"
        "mov v1.16b, %1.16b\n"
        ".long 0x00201820\n"
        "mov %0.16b, v0.16b\n"
        : "+w"(vd) : "w"(vn) : "v0", "v1"
    );
    vst1q_u8(out, vd);
}

static void hw_gf2p8_mul_v0_v1(const uint8_t d[16], const uint8_t n[16],
    uint8_t out[16]) {
    uint8x16_t vd = vld1q_u8(d);
    uint8x16_t vn = vld1q_u8(n);
    __asm__ volatile(
        "mov v0.16b, %0.16b\n"
        "mov v1.16b, %1.16b\n"
        ".long 0x00201C20\n"
        "mov %0.16b, v0.16b\n"
        : "+w"(vd) : "w"(vn) : "v0", "v1"
    );
    vst1q_u8(out, vd);
}
#endif

static uint8_t ref_gf_mul(uint8_t a, uint8_t b) {
    uint16_t acc = 0;
    for (int i = 0; i < 8; i++) {
        if ((b >> i) & 1u) {
            acc ^= (uint16_t)a << i;
        }
    }
    for (int i = 14; i >= 8; i--) {
        if ((acc >> i) & 1u) {
            acc ^= (uint16_t)(0x11Bu << (i - 8));
        }
    }
    return (uint8_t)acc;
}

static void test_decoder_boundaries(void) {
    uint8_t vregs[32][16];
    memset(vregs, 0x5A, sizeof(vregs));

    assert(vp_x1_is_emulated_simd_instruction(0x00201800u));
    assert(vp_x1_is_emulated_simd_instruction(0x00201AC0u)); // APFoundation +0xe4424
    assert(vp_x1_is_emulated_simd_instruction(0x00201BFFu));
    assert(vp_x1_is_emulated_simd_instruction(0x00201C00u));
    assert(vp_x1_is_emulated_simd_instruction(0x00201CA1u)); // APFoundation +0xe444c
    assert(vp_x1_is_emulated_simd_instruction(0x00201FFFu));

    // Nearby proprietary / X1 / standard instructions must be rejected.
    const uint32_t rejected[] = {
        0x00000000u,
        0x00201000u, // AMX
        0x00201220u, // AMX SET
        0x00201400u, // GEXIT
        0x00201420u, // GENTER
        0x002017FFu,
        0x00202000u,
        0xDAC1A7FEu, // PACIBSPPC
        0xD503201Fu, // NOP
    };
    for (size_t i = 0; i < sizeof(rejected) / sizeof(rejected[0]); i++) {
        assert(!vp_x1_is_emulated_simd_instruction(rejected[i]));
        assert(!vp_x1_emulate_simd_instruction(rejected[i], vregs));
    }
    assert(!vp_x1_emulate_simd_instruction(0x00201AC0u, NULL));
}

static void test_gf2p8_mul_exhaustive(void) {
    uint8_t vregs[32][16];
    memset(vregs, 0, sizeof(vregs));

    // Exhaustively test all 65,536 byte pairs using APFoundation's rd=1, rn=5 (0x00201CA1).
    for (int a = 0; a < 256; a++) {
        for (int b = 0; b < 256; b += 16) {
            for (int k = 0; k < 16; k++) {
                vregs[1][k] = (uint8_t)a;
                vregs[5][k] = (uint8_t)(b + k);
            }
            assert(vp_x1_emulate_simd_instruction(0x00201CA1u, vregs));
            for (int k = 0; k < 16; k++) {
                assert(vregs[1][k] == ref_gf_mul((uint8_t)a, (uint8_t)(b + k)));
                // Source register rn must remain untouched.
                assert(vregs[5][k] == (uint8_t)(b + k));
            }
        }
    }

    // Aliasing: rd == rn (squaring in GF(2^8)).
    for (int k = 0; k < 16; k++) {
        vregs[31][k] = (uint8_t)(k * 17);
    }
    uint32_t insn_alias = 0x00201C00u | (31u << 5) | 31u;
    assert(vp_x1_emulate_simd_instruction(insn_alias, vregs));
    for (int k = 0; k < 16; k++) {
        uint8_t x = (uint8_t)(k * 17);
        assert(vregs[31][k] == ref_gf_mul(x, x));
    }
}

static void test_gf2p8_affine_known_vectors(void) {
    uint8_t vregs[32][16];
    memset(vregs, 0, sizeof(vregs));

    // Identity matrix in lane 0 (row r has bit (7-r) set -> output == input)
    // and bit-reversal matrix in lane 1 (row r has bit r set).
    uint64_t id_mat = 0x0102040810204080ULL;
    uint64_t rev_mat = 0x8040201008040201ULL;
    memcpy(&vregs[22][0], &id_mat, 8);
    memcpy(&vregs[22][8], &rev_mat, 8);

    const uint8_t input[16] = {
        0x00, 0x01, 0x02, 0x55, 0xAA, 0xC3, 0xF0, 0xFF,
        0x00, 0x01, 0x02, 0x0F, 0x80, 0xB4, 0x5A, 0xFF,
    };
    const uint8_t expected[16] = {
        0x00, 0x01, 0x02, 0x55, 0xAA, 0xC3, 0xF0, 0xFF,
        0x00, 0x80, 0x40, 0xF0, 0x01, 0x2D, 0x5A, 0xFF,
    };
    memcpy(vregs[0], input, 16);

    // 0x00201AC0 = GF2P8AFFINEQB v0, v22
    assert(vp_x1_emulate_simd_instruction(0x00201AC0u, vregs));
    assert(memcmp(vregs[0], expected, 16) == 0);

    // Verify rd == rn aliasing preserves original matrix bytes while computing.
    memcpy(vregs[7], &id_mat, 8);
    memcpy(vregs[7] + 8, &id_mat, 8);
    uint8_t before[16];
    memcpy(before, vregs[7], 16);
    assert(vp_x1_emulate_simd_instruction(0x00201800u | (7u << 5) | 7u, vregs));
    assert(memcmp(vregs[7], before, 16) == 0);
}

#if defined(__aarch64__)
static void test_against_host_hardware(void) {
    if (!host_executes_gfni()) {
        puts("X1EmulationTests: host does not execute 0x00201800/0x00201C00 natively; skipping HW cross-check");
        return;
    }
    uint64_t seed = 0x123456789ABCDEF0ULL;
    for (int iter = 0; iter < 2000; iter++) {
        uint8_t d[16], n[16], hw_out[16];
        for (int i = 0; i < 2; i++) {
            seed = seed * 6364136223846793005ULL + 1442695040888963407ULL;
            memcpy(d + i * 8, &seed, 8);
            seed = seed * 6364136223846793005ULL + 1442695040888963407ULL;
            memcpy(n + i * 8, &seed, 8);
        }

        uint8_t vregs[32][16];
        memset(vregs, 0, sizeof(vregs));
        memcpy(vregs[0], d, 16);
        memcpy(vregs[1], n, 16);
        assert(vp_x1_emulate_simd_instruction(0x00201820u, vregs));
        hw_gf2p8_affine_v0_v1(d, n, hw_out);
        assert(memcmp(vregs[0], hw_out, 16) == 0);

        memcpy(vregs[0], d, 16);
        memcpy(vregs[1], n, 16);
        assert(vp_x1_emulate_simd_instruction(0x00201C20u, vregs));
        hw_gf2p8_mul_v0_v1(d, n, hw_out);
        assert(memcmp(vregs[0], hw_out, 16) == 0);
    }
    puts("X1EmulationTests: 2000x hardware cross-check against Apple Silicon passed");
}
#endif

int main(void) {
    test_decoder_boundaries();
    test_gf2p8_mul_exhaustive();
    test_gf2p8_affine_known_vectors();
#if defined(__aarch64__)
    test_against_host_hardware();
#endif
    puts("X1EmulationTests: GF2P8AFFINEQB and GF2P8MULB emulation passed");
    return 0;
}
