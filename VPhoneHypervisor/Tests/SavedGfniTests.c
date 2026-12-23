/* Apple's GF(2^8) instructions: the arithmetic against plain tables, and the way a result takes to the program.
 * The registers and the kernel's saved state are fakes, the rest is the real code, so this needs neither a guest
 * nor the hypervisor entitlement. */
#define _DARWIN_C_SOURCE
#include "../vphone_hv_main_internal.h"
#include "../vphone_hv_xlat.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const uint64_t k_dram_base = VPHONE_DRAM_BASE;
static const uint64_t k_dram_size = 1024ULL * 1024ULL;
static const uint64_t k_tt1 = VPHONE_DRAM_BASE + 0x4000ULL;
static const uint64_t k_state_pa = VPHONE_DRAM_BASE + 0x10000ULL, k_code_pa = VPHONE_DRAM_BASE + 0x20000ULL;
static const uint64_t k_page_va = 0xfffffe1000000000ULL;
static const uint64_t k_state = 0xfffffe1000003dd0ULL; /* q15 and the following lie on the next page */
static const uint64_t k_kernel_pa = VPHONE_DRAM_BASE + 0x30000ULL, k_kernel_va = 0xfffffe1000020000ULL;
static const uint64_t k_slide = 0x4000ULL; /* the kernel lies one page above its own addresses */
static const uint64_t k_hook = 0xfffffe0008000000ULL, k_sign = 0xfffffe0008100000ULL, k_fallback = 0xfffffe0008200000ULL;
static const uint32_t k_q0_off = 0x140U;

// MARK: - Fake vCPU

static uint64_t g_regs[64], g_sys_regs[65536];

hv_return_t hv_vcpu_get_reg(hv_vcpu_t vcpu, hv_reg_t reg, uint64_t *value) {
    (void)vcpu;
    *value = g_regs[(uint32_t)reg & 63U];
    return HV_SUCCESS;
}

hv_return_t hv_vcpu_set_reg(hv_vcpu_t vcpu, hv_reg_t reg, uint64_t value) {
    (void)vcpu;
    g_regs[(uint32_t)reg & 63U] = value;
    return HV_SUCCESS;
}

hv_return_t hv_vcpu_get_sys_reg(hv_vcpu_t vcpu, hv_sys_reg_t reg, uint64_t *value) {
    (void)vcpu;
    *value = g_sys_regs[(uint16_t)reg];
    return HV_SUCCESS;
}

hv_return_t hv_vcpu_set_sys_reg(hv_vcpu_t vcpu, hv_sys_reg_t reg, uint64_t value) {
    (void)vcpu;
    g_sys_regs[(uint16_t)reg] = value;
    return HV_SUCCESS;
}

/* While the kernel runs, the vCPU's vector registers are the kernel's. */
hv_return_t hv_vcpu_get_simd_fp_reg(hv_vcpu_t vcpu, hv_simd_fp_reg_t reg, hv_simd_fp_uchar16_t *value) {
    (void)vcpu; (void)reg; (void)value;
    assert(!"read a vector register of the vCPU");
    return HV_ERROR;
}

hv_return_t hv_vcpu_set_simd_fp_reg(hv_vcpu_t vcpu, hv_simd_fp_reg_t reg, hv_simd_fp_uchar16_t value) {
    (void)vcpu; (void)reg; (void)value;
    assert(!"wrote a vector register of the vCPU");
    return HV_ERROR;
}

// MARK: - Tables

static uint8_t g_mul[256][256], g_parity[256];

/* Multiplication from logarithms to the base 3, which has nothing in common with the shift and add of the emulator. */
static void make_tables(void) {
    uint8_t power[255], log[256] = {0};
    unsigned v = 1U;
    for (unsigned i = 0; i < 255U; i++) {
        power[i] = (uint8_t)v;
        log[v] = (uint8_t)i;
        v ^= v << 1; /* times 3 */
        if (v & 0x100U) v ^= 0x11bU;
    }
    assert(v == 1U);
    for (unsigned a = 0; a < 256U; a++) {
        for (unsigned b = 0; b < 256U; b++) g_mul[a][b] = (a && b) ? power[(log[a] + log[b]) % 255U] : 0U;
        for (unsigned bit = 0; bit < 8U; bit++) g_parity[a] ^= (uint8_t)((a >> bit) & 1U);
    }
    assert(g_mul[0x57][0x83] == 0xc1U && g_mul[0x53][0xca] == 0x01U);
}

static void expected(bool mul, const uint8_t d[16], const uint8_t n[16], uint8_t out[16]) {
    for (unsigned i = 0; i < 16U; i++) {
        out[i] = 0U;
        if (mul) { out[i] = g_mul[d[i]][n[i]]; continue; }
        for (unsigned row = 0; row < 8U; row++) out[i] |= (uint8_t)(g_parity[d[i] & n[(i & 8U) + row]] << (7U - row));
    }
}

static void test_every_product(void) {
    for (unsigned a = 0; a < 256U; a++) {
        for (unsigned b = 0; b < 256U; b += 16U) {
            uint8_t d[16], n[16], want[16];
            for (unsigned i = 0; i < 16U; i++) { d[i] = (uint8_t)a; n[i] = (uint8_t)(b + i); }
            expected(true, d, n, want);
            assert(vphone_xlat_emulate_gfni(0x00201C20U, d, n) && memcmp(d, want, 16) == 0);
        }
    }
}

/* One bit of the result depends on one byte and one row of the matrix, so every byte with every row is everything. */
static void test_every_byte_with_every_matrix_row(void) {
    for (unsigned row = 0; row < 8U; row++) {
        for (unsigned bits = 0; bits < 256U; bits++) {
            for (unsigned x = 0; x < 256U; x += 16U) {
                uint8_t d[16], n[16], want[16];
                for (unsigned i = 0; i < 16U; i++) {
                    d[i] = (uint8_t)(x + i);
                    n[i] = (i & 7U) == row ? (uint8_t)(i < 8U ? bits : ~bits) : 0U;
                }
                expected(false, d, n, want);
                assert(vphone_xlat_emulate_gfni(0x00201820U, d, n) && memcmp(d, want, 16) == 0);
            }
        }
    }
}

// MARK: - Trap

static void put_entry(uint32_t *code, uint32_t q0_off) {
    *code++ = 0xf9007c1eU; /* str x30, [x0, #0xf8] */
    for (uint32_t q = 0; q < 32U; q += 2U) *code++ = 0xad000000U | ((q0_off / 16U + q) << 15) | ((q + 1U) << 10) | q;
}

static uint8_t *g_ram;
static vphone_hv_vmm_ctx_t g_vctx;

static uint8_t *at(uint64_t pa) { return g_ram + (pa - k_dram_base); }
static uint64_t load64(uint64_t pa) { uint64_t v; memcpy(&v, at(pa), 8); return v; }
static void store64(uint64_t pa, uint64_t v) { memcpy(at(pa), &v, 8); }

/* The state's two pages are not neighbours in memory. */
static uint64_t state_pa(uint64_t off) {
    uint64_t va = k_state + off;
    return (va < k_page_va + VPHONE_PAGE_SZ) ? k_state_pa + (va - k_page_va) : k_state_pa + 0x8000ULL + (va - k_page_va - VPHONE_PAGE_SZ);
}

static void trap(uint32_t insn) {
    memcpy(at(k_code_pa), &insn, 4);
    store64(state_pa(0x108U), k_code_pa); /* EL0 runs without an MMU here, so its address is the page's */
    g_regs[HV_REG_X0 + 19] = k_state;
    g_regs[HV_REG_PC] = 0ULL;
    assert(vphone_hv_handle_hvc(&g_vctx, vphone_hv_t_cpu->vcpu, 0x5058U, k_hook + k_slide + 4ULL));
}

static void test_result_reaches_the_saved_registers(void) {
    uint64_t done = 0;
    for (uint32_t insn = 0x00201800U; insn <= 0x00201fffU; insn++) {
        uint32_t rd = insn & 31U, rn = (insn >> 5) & 31U;
        uint8_t q[32][16], want[16];
        arc4random_buf(q, sizeof(q));
        for (uint32_t i = 0; i < 32U; i++) memcpy(at(state_pa(k_q0_off + i * 16U)), q[i], 16);
        expected((insn & 0x400U) != 0U, q[rd], q[rn], want);
        memcpy(q[rd], want, 16);

        trap(insn);
        for (uint32_t i = 0; i < 32U; i++) assert(memcmp(at(state_pa(k_q0_off + i * 16U)), q[i], 16) == 0);
        assert(load64(state_pa(0x108U)) == k_code_pa + 4ULL);
        assert(g_regs[HV_REG_PC] == k_sign + k_slide && g_regs[HV_REG_X1] == k_code_pa + 4ULL);
        assert(vphone_hv_t_cpu->el0_gfni_cnt == ++done);
    }
}

/* Not found in this kernel, or not readable there: the kernel gets its exception, and launchd emulates. */
static void test_unknown_state_goes_to_the_kernel(void) {
    uint64_t done = vphone_hv_t_cpu->el0_gfni_cnt;
    const uint32_t bad[] = {UINT32_MAX, k_q0_off + 8U, 0x100000U};
    for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
        atomic_store(&vphone_hv_g_saved_q0_off, bad[i]);
        trap(0x00201C20U);
        assert(g_regs[HV_REG_PC] == k_fallback + k_slide && load64(state_pa(0x108U)) == k_code_pa);
    }
    memset(at(k_kernel_pa), 0, 2U * VPHONE_PAGE_SZ);
    atomic_store(&vphone_hv_g_saved_q0_off, 0U);
    trap(0x00201C20U);
    assert(g_regs[HV_REG_PC] == k_fallback + k_slide && atomic_load(&vphone_hv_g_saved_q0_off) == UINT32_MAX);
    assert(vphone_hv_t_cpu->el0_gfni_cnt == done);
}

// MARK: - Finding the offset

static void test_offset_comes_from_the_kernel(void) {
    uint32_t code[256] = {0};
    assert(vphone_fw_find_saved_q0((const uint8_t *)code, sizeof(code)) == 0U);
    put_entry(code + 40, 0x140U);
    put_entry(code + 120, 0x140U);
    assert(vphone_fw_find_saved_q0((const uint8_t *)code, sizeof(code)) == 0x140U);
    code[130] ^= 1U; /* not a store of all 32 */
    assert(vphone_fw_find_saved_q0((const uint8_t *)code, sizeof(code)) == 0x140U);
    assert(vphone_fw_find_saved_q0((const uint8_t *)code, 50U * 4U) == 0U);
    put_entry(code + 120, 0x150U);
    assert(vphone_fw_find_saved_q0((const uint8_t *)code, sizeof(code)) == 0U);
}

int main(void) {
    make_tables();
    test_every_product();
    test_every_byte_with_every_matrix_row();
    test_offset_comes_from_the_kernel();

    vphone_hv_reset_globals();
    g_ram = calloc(1U, (size_t)k_dram_size);
    assert(g_ram != NULL);
    vphone_hv_g_ram = g_ram;
    vphone_hv_g_dram_base = k_dram_base;
    vphone_hv_g_dram_size = k_dram_size;
    vphone_hv_g_smp_cpus = 1U;
    g_sys_regs[(uint16_t)HV_SYS_REG_TTBR1_EL1] = k_tt1;
    store64(k_tt1 + ((k_page_va >> 36) & 0x7ffULL) * 8ULL, (k_tt1 + 0x4000ULL) | 3ULL);
    store64(k_tt1 + 0x4000ULL + ((k_page_va >> 25) & 0x7ffULL) * 8ULL, (k_tt1 + 0x8000ULL) | 3ULL);
    uint64_t leaf = k_tt1 + 0x8000ULL + ((k_page_va >> 14) & 0x7ffULL) * 8ULL;
    store64(leaf, k_state_pa | 3ULL);
    store64(leaf + 8ULL, (k_state_pa + 0x8000ULL) | 3ULL);
    for (uint64_t i = 0; i < 2ULL; i++) store64(leaf + 64ULL + i * 8ULL, (k_kernel_pa + i * VPHONE_PAGE_SZ) | 3ULL);
    put_entry((uint32_t *)(void *)at(k_kernel_pa + VPHONE_PAGE_SZ - 24ULL), k_q0_off); /* across its two pages */
    g_vctx.hooks.el0_ec0_hook_va = k_hook;
    g_vctx.hooks.ml_sign_state_va = k_sign;
    g_vctx.kc_rx_va = k_kernel_va - k_slide;
    g_vctx.el0_ec0_fallback_va = k_fallback;
    vphone_hv_t_cpu = &vphone_hv_g_cpu_ctxs[0];
    vphone_hv_t_cpu->vcpu = 1U;
    test_result_reaches_the_saved_registers();
    test_unknown_state_goes_to_the_kernel();

    vphone_hv_t_cpu = NULL;
    vphone_hv_g_ram = NULL;
    free(g_ram);
    printf("SavedGfniTests: all tests passed\n");
    return 0;
}
