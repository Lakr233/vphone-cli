/* Calls into SPTM and back: HVC #0x4740 (GENTER) and HVC #0x4760 (GEXIT). The vCPU's registers are fakes, the rest is
 * the real code, so this needs neither a guest nor the hypervisor entitlement. */
#define _DARWIN_C_SOURCE
#include "../vphone_hv_main_internal.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// MARK: - Fake vCPU

static const hv_vcpu_t k_vcpu = 1U;
static uint64_t g_regs[64], g_sys_regs[65536];
static uint32_t g_reads, g_writes; /* calls into Hypervisor.framework */

hv_return_t hv_vcpu_get_reg(hv_vcpu_t vcpu, hv_reg_t reg, uint64_t *value) {
    (void)vcpu;
    g_reads++;
    assert((uint32_t)reg < 64U);
    *value = g_regs[reg];
    return HV_SUCCESS;
}

hv_return_t hv_vcpu_set_reg(hv_vcpu_t vcpu, hv_reg_t reg, uint64_t value) {
    (void)vcpu;
    g_writes++;
    assert((uint32_t)reg < 64U);
    g_regs[reg] = value;
    return HV_SUCCESS;
}

hv_return_t hv_vcpu_get_sys_reg(hv_vcpu_t vcpu, hv_sys_reg_t reg, uint64_t *value) {
    (void)vcpu;
    g_reads++;
    *value = g_sys_regs[(uint16_t)reg];
    return HV_SUCCESS;
}

hv_return_t hv_vcpu_set_sys_reg(hv_vcpu_t vcpu, hv_sys_reg_t reg, uint64_t value) {
    (void)vcpu;
    g_writes++;
    g_sys_regs[(uint16_t)reg] = value;
    return HV_SUCCESS;
}

static vphone_hv_vmm_ctx_t g_vctx;

static vphone_hv_ap_cpu_t *fresh_cpu(uint32_t id) {
    vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[id];
    memset(cpu, 0, sizeof(*cpu));
    cpu->cpu_id = id;
    cpu->vcpu = k_vcpu;
    g_regs[HV_REG_CPSR] = 0x3c5ULL;
    vphone_hv_t_cpu = cpu;
    return cpu;
}

static uint32_t g_exits;

static void hvc(uint32_t imm, uint64_t pc) {
    g_exits++;
    g_regs[HV_REG_PC] = pc;
    assert(vphone_hv_handle_hvc(&g_vctx, k_vcpu, imm, pc));
}

static void genter(uint32_t imm, uint64_t x16) {
    g_regs[HV_REG_X16] = x16;
    hvc(0x4740U + imm, 0xfffffe0008000004ULL);
}

static void gexit(void) { hvc(0x4760U, 0xfffffe0007000004ULL); }

// MARK: - Statistics

static char *written_stats(uint32_t cpus) {
    char *text = NULL;
    size_t len = 0;
    FILE *f = open_memstream(&text, &len);
    assert(f != NULL);
    vphone_hv_write_call_stats(f, vphone_hv_g_cpu_ctxs, cpus);
    fclose(f);
    return text;
}

static void expect(const char *text, const char *part) {
    if (strstr(text, part)) return;
    fprintf(stderr, "missing: %s\nin: %s\n", part, text);
    abort();
}

static void test_calls_are_counted_by_kind(void) {
    static const struct { uint32_t cpu, imm; uint64_t x16; } calls[] = {
        {0U, 0U, 1ULL}, {0U, 0U, 1ULL}, {1U, 0U, 1ULL},  /* RETYPE, on two CPUs */
        {0U, 0U, 13ULL}, {1U, 0U, 13ULL},                /* SWITCH_ROOT changes no page table */
        {0U, 0U, 0ULL},
        {0U, 0U, 126ULL}, {0U, 0U, 127ULL}, {0U, 0U, 0xffffULL},
        {0U, 0U, 0x0000000700000001ULL}, {0U, 0U, 0x0000ffff00000001ULL},
        {0U, 0U, 0x0003000000000005ULL},
        {0U, 0U, 0x0500000000000000ULL}, {1U, 0U, 0x0200000000000000ULL},
        {0U, 1U, 13ULL}, {1U, 31U, 0ULL},
    };
    fresh_cpu(0U);
    fresh_cpu(1U);
    for (size_t i = 0; i < sizeof(calls) / sizeof(calls[0]); i++) {
        vphone_hv_t_cpu = &vphone_hv_g_cpu_ctxs[calls[i].cpu];
        genter(calls[i].imm, calls[i].x16);
        gexit();
    }
    char *text = written_stats(2U);
    expect(text, "\"page_table\": 3, \"no_page_table\": 6, \"ops\": ["
                 "{\"op\": 0, \"page_table\": false, \"hits\": 1}, {\"op\": 1, \"page_table\": true, \"hits\": 3}, "
                 "{\"op\": 13, \"page_table\": false, \"hits\": 2}, {\"op\": 126, \"page_table\": false, \"hits\": 1}, "
                 "{\"op\": 127, \"page_table\": false, \"hits\": 2}]");
    expect(text, "\"tables\": [{\"table\": 7, \"hits\": 1}, {\"table\": 31, \"hits\": 1}]");
    expect(text, "\"domains\": [{\"domain\": 3, \"hits\": 1}]");
    expect(text, "\"entries\": [{\"type\": 2, \"hits\": 1}, {\"type\": 5, \"hits\": 1}]");
    expect(text, "\"genter_imm\": [{\"imm\": 1, \"hits\": 1}, {\"imm\": 31, \"hits\": 1}]");
    free(text);

    text = written_stats(1U);
    expect(text, "{\"op\": 1, \"page_table\": true, \"hits\": 2}");
    free(text);
}

// MARK: - Exceptions inside GXF

static const uint64_t k_vbar_gl1 = VPHONE_DRAM_BASE + 0x8000ULL;

/* SPTM sets VBAR_GL1. The VMM puts an HVC in each slot and keeps what was there: here a NOP. */
static void set_vbar_gl1(void) {
    for (uint32_t slot = 0; slot < 16U; slot++) {
        uint32_t nop = 0xd503201fU;
        memcpy(vphone_hv_g_ram + (k_vbar_gl1 - vphone_hv_g_dram_base) + slot * 0x80U, &nop, sizeof(nop));
    }
    g_regs[HV_REG_X1] = k_vbar_gl1;
    vphone_hv_handle_s3_access(&vphone_hv_t_cpu->gxf, 0U, 1U, 3U, 6U, 15U, 10U, 2U, 0ULL);
}

static void take_exception(uint32_t slot) { hvc(0x47e0U + slot, k_vbar_gl1 + slot * 0x80U + 4U); }

static void test_exceptions_are_counted_by_slot(void) {
    vphone_hv_ap_cpu_t *cpu = fresh_cpu(0U);
    set_vbar_gl1();
    genter(0U, 1ULL);
    take_exception(1U);
    take_exception(1U);
    take_exception(6U);
    take_exception(4U);
    cpu->gxf.in_gl0 = 1; /* TXM was running. */
    take_exception(1U);
    gexit();
    vphone_hv_spi_cb(40U, true, NULL);
    vphone_hv_spi_cb(40U, false, NULL);
    char *text = written_stats(1U);
    expect(text, "\"gxf_exceptions\": {\"sync\": 1, \"irq\": 3, \"fiq\": 1, \"serror\": 0, \"slots\": ["
                 "{\"slot\": 1, \"hits\": 2}, {\"slot\": 4, \"hits\": 1}, {\"slot\": 6, \"hits\": 1}, {\"slot\": 9, \"hits\": 1}]}");
    expect(text, "\"interrupts\": {\"in_gxf\": 4, \"raised_by_devices\": 1},\n");
    free(text);
}

hv_return_t hv_gic_set_spi(uint32_t intid, bool level) {
    (void)intid;
    (void)level;
    return HV_SUCCESS;
}

// MARK: - SPTM's code

static uint64_t sys(hv_sys_reg_t reg) { return g_sys_regs[(uint16_t)reg]; }

/* An SPTM of a few functions. The real ones look the same in cloudOS 26.4 and 27.2. */
static const uint64_t k_sptm = VPHONE_DRAM_BASE + 0x10000ULL, k_sptm_size = 0x8000ULL;
static const uint64_t k_sprr0_const = 0x2010002030100000ULL, k_sprr1_const = 0x2020a52a302abae6ULL;
enum { SET_SPRR0 = 0x100, SET_SPRR1 = 0x120, GET_SPRR0 = 0x140, GET_SPRR1 = 0x150, SET_SPRR0_X0 = 0x160,
       SET_SPRR1_KERNEL = 0x180, SET_SPRR1_X0 = 0x1a0, INLINE_SPRR0 = 0x1c0, INLINE_SPRR1 = 0x1e0 };

static uint32_t sptm_word(uint32_t off) {
    uint32_t w = 0U;
    memcpy(&w, vphone_hv_g_ram + (k_sptm - vphone_hv_g_dram_base) + off, sizeof(w));
    return w;
}

static void load_sptm(void) {
    static const uint32_t set_sprr0[] = {0xd503245fU, 0xd2a60208U, 0xf2c00408U, 0xf2e40208U, 0xd51ef1a8U, 0xd65f03c0U};
    static const uint32_t set_sprr1[] = {0xd503245fU, 0xd2975cc8U, 0xf2a60548U, 0xf2d4a548U, 0xf2e40408U, 0xd51ef1c8U, 0xd65f03c0U};
    static const uint32_t get_sprr0[] = {0xd503245fU, 0xd53ef1a0U, 0xd65f03c0U};
    static const uint32_t get_sprr1[] = {0xd503245fU, 0xd53ef1c0U, 0xd65f03c0U};
    static const uint32_t set_sprr0_x0[] = {0xd503245fU, 0xd51ef1a0U, 0xd65f03c0U};
    static const uint32_t set_sprr1_kernel[] = {0xd503245fU, 0xd2801808U, 0xf2a78208U, 0xf2c40608U, 0xf2e40208U, 0xd51ef1c8U, 0xd65f03c0U};
    static const uint32_t set_sprr1_x0[] = {0xd503245fU, 0xd51ef1c0U, 0xd65f03c0U};
    /* In the middle of other code, where X16 and X17 can be in use. */
    static const uint32_t inline_sprr0[] = {0xf9400149U, 0xd51ef1a9U, 0xd65f03c0U};
    static const uint32_t inline_sprr1[] = {0xd503245fU, 0xd2800008U, 0xd51ef1c8U, 0xd503201fU, 0xd65f03c0U};
    uint8_t *text = vphone_hv_g_ram + (k_sptm - vphone_hv_g_dram_base);
    memset(text, 0, (size_t)k_sptm_size);
    memcpy(text + SET_SPRR0, set_sprr0, sizeof(set_sprr0));
    memcpy(text + SET_SPRR1, set_sprr1, sizeof(set_sprr1));
    memcpy(text + GET_SPRR0, get_sprr0, sizeof(get_sprr0));
    memcpy(text + GET_SPRR1, get_sprr1, sizeof(get_sprr1));
    memcpy(text + SET_SPRR0_X0, set_sprr0_x0, sizeof(set_sprr0_x0));
    memcpy(text + SET_SPRR1_KERNEL, set_sprr1_kernel, sizeof(set_sprr1_kernel));
    memcpy(text + SET_SPRR1_X0, set_sprr1_x0, sizeof(set_sprr1_x0));
    memcpy(text + INLINE_SPRR0, inline_sprr0, sizeof(inline_sprr0));
    memcpy(text + INLINE_SPRR1, inline_sprr1, sizeof(inline_sprr1));
    vphone_hv_g_s3_desc_cnt = 0U;
    vphone_hv_patch_loaded_images(&g_vctx, VPHONE_DRAM_BASE + vphone_hv_g_dram_size, 0ULL, ~0ULL, k_sptm, k_sptm_size,
                                  ~0ULL, 0ULL, ~0ULL, 0ULL, ~0ULL, 0ULL, ~0ULL, 0ULL, 0xfffffe0007000000ULL);
    assert(g_vctx.sptm_fast_state_pa != 0ULL);
    vphone_hv_g_active_vctx = &g_vctx;
    vphone_hv_sync_fast_vcpu_state(vphone_hv_t_cpu->cpu_id, &vphone_hv_t_cpu->gxf);
}

/* Runs a function of SPTM instruction by instruction, with the vCPU's fake registers, until it returns. Knows only what the
 * functions and the VMM's stubs consist of. None of that may set the flags. */
static void run_sptm(uint32_t function) {
    static const uint64_t k_return = 0xfffffe0007003000ULL;
    uint64_t *x = &g_regs[HV_REG_X0], pc = k_sptm + function, before[31];
    g_regs[HV_REG_LR] = k_return;
    memcpy(before, x, sizeof(before));
    for (uint32_t steps = 0; pc != k_return; steps++) {
        assert(steps < 64U && pc >= k_sptm && pc < k_sptm + k_sptm_size);
        uint32_t w = sptm_word((uint32_t)(pc - k_sptm)), rd = w & 31U, rn = (w >> 5) & 31U, rm = (w >> 16) & 31U;
        uint32_t hw = ((w >> 21) & 3U) * 16U;
        uint64_t imm16 = (w >> 5) & 0xffffU, next = pc + 4U;
        hv_sys_reg_t reg = (hv_sys_reg_t)(0x8000U | ((w >> 5) & 0x7fffU));
        if (w == 0xd503245fU) { /* bti c */
        } else if (w == 0xd65f03c0U) next = x[30];
        else if ((w & 0xff800000U) == 0xd2800000U) x[rd] = imm16 << hw;
        else if ((w & 0xff800000U) == 0xf2800000U) x[rd] = (x[rd] & ~(0xffffULL << hw)) | imm16 << hw;
        else if ((w & 0xfff00000U) == 0xd5300000U) x[rd] = reg == HV_SYS_REG_MPIDR_EL1 ? 0x80000000ULL | vphone_hv_t_cpu->cpu_id : sys(reg);
        else if ((w & 0xfff00000U) == 0xd5100000U) g_sys_regs[(uint16_t)reg] = x[rd];
        else if ((w & 0xfffffc00U) == 0x92401400U) x[rd] = x[rn] & 0x3fULL;
        else if ((w & 0x9f000000U) == 0x10000000U)
            x[rd] = pc + (uint64_t)(((int64_t)((uint64_t)w << 40) >> 45) * 4 + (int64_t)((w >> 29) & 3U));
        else if ((w & 0xffe00000U) == 0x8b000000U) x[rd] = x[rn] + (x[rm] << ((w >> 10) & 63U));
        else if ((w & 0xffe0fc00U) == 0xca000000U) x[rd] = x[rn] ^ x[rm];
        else if ((w & 0xffe0fc00U) == 0xaa000000U) x[rd] = x[rn] | x[rm];
        else if ((w & 0xffc00000U) == 0xf9400000U || (w & 0xffc00000U) == 0xa9400000U) {
            bool pair = (w >> 29) == 5U;
            uint64_t at = x[rn] + (pair ? (w >> 15) & 0x7fU : (w >> 10) & 0xfffU) * 8ULL, v[2] = {0};
            assert(vphone_hv_valid_dram(at, sizeof(v)));
            memcpy(v, vphone_hv_g_ram + (at - vphone_hv_g_dram_base), sizeof(v));
            x[rd] = v[0];
            if (pair) x[(w >> 10) & 31U] = v[1];
        } else if ((w & 0xff000000U) == 0xb5000000U) {
            if (x[rd] != 0ULL) next = pc + (uint64_t)(((int64_t)((uint64_t)w << 40) >> 45) * 4);
        } else if ((w & 0xff000000U) == 0x36000000U) {
            if (!((x[rd] >> ((w >> 19) & 31U)) & 1ULL)) next = pc + (uint64_t)(((int64_t)((uint64_t)w << 45) >> 50) * 4);
        } else if ((w & 0xfc000000U) == 0x14000000U) next = pc + (uint64_t)(((int64_t)((uint64_t)w << 38) >> 38) * 4);
        else if ((w & 0xffe0001fU) == 0xd4000002U) {
            hvc((uint32_t)imm16, next);
            assert(g_regs[HV_REG_PC] == next);
        } else {
            fprintf(stderr, "unknown instruction %08x at +0x%llx\n", w, (unsigned long long)(pc - k_sptm));
            abort();
        }
        pc = next;
    }
    /* X0 to X2 carry results or are the scratch of older stubs, X8 is the functions' own, X16 and X17 belong to nobody. */
    for (uint32_t r = 3; r < 31U; r++) assert(r == 8U || r == 16U || r == 17U || x[r] == before[r]);
}

static uint32_t exits_of(uint32_t function) {
    uint32_t before = g_exits;
    run_sptm(function);
    return g_exits - before;
}

// MARK: - Registers

/* Which registers the start-up probe finds usable. M1 to M6 as in the table of
 * Research/Host/cross_silicon_benchmark_and_static_translation.md, the others are what older macOS versions gave. */
typedef struct {
    const char *name;
    bool dbg45, csv2_2, amair, afsr0, afsr1, mdccint, scxtnum0, scxtnum1;
    uint32_t reads, writes; /* of a call and its return, without what runs in between */
} silicon_t;

static const silicon_t k_silicon[] = {
    {.name = "M1, M2", .dbg45 = true, .amair = true, .reads = 14U, .writes = 14U},
    {.name = "M2 with SCXTNUM_EL0", .dbg45 = true, .amair = true, .scxtnum0 = true, .reads = 16U, .writes = 14U},
    {.name = "M3", .dbg45 = true, .amair = true, .afsr1 = true, .reads = 15U, .writes = 14U},
    {.name = "M4, M5", .dbg45 = true, .amair = true, .afsr1 = true, .scxtnum0 = true, .scxtnum1 = true, .reads = 17U, .writes = 14U},
    {.name = "M6", .dbg45 = true, .afsr1 = true, .scxtnum0 = true, .scxtnum1 = true, .reads = 17U, .writes = 14U},
    {.name = "AFSR0_EL1", .dbg45 = true, .amair = true, .afsr0 = true, .afsr1 = true, .reads = 15U, .writes = 14U},
    {.name = "MDCCINT_EL1", .dbg45 = true, .amair = true, .mdccint = true, .afsr1 = true, .reads = 15U, .writes = 14U},
    {.name = "CSV2_2 alone", .csv2_2 = true, .amair = true, .afsr1 = true, .reads = 14U, .writes = 13U},
    {.name = "none", .reads = 11U, .writes = 12U},
};

static void use_silicon(const silicon_t *s) {
    vphone_hv_g_has_dbg45 = s->dbg45;
    vphone_hv_g_has_csv2_2 = s->csv2_2;
    vphone_hv_g_has_amair = s->amair;
    vphone_hv_g_has_afsr0 = s->afsr0;
    vphone_hv_g_has_afsr1 = s->afsr1;
    vphone_hv_g_has_mdccint = s->mdccint;
    vphone_hv_g_has_scxtnum0 = s->scxtnum0;
    vphone_hv_g_has_scxtnum1 = s->scxtnum1;
}

static uint64_t g_seed;

static uint64_t rnd(void) { /* xorshift64 */
    g_seed ^= g_seed << 13;
    g_seed ^= g_seed >> 7;
    g_seed ^= g_seed << 17;
    return g_seed;
}

/* The guest reads and writes the registers that stand for ASPSR_GL1 and GXF_STATUS itself. */
static uint64_t guest_aspsr(const vphone_hv_gxf_state_t *gxf) {
    if (vphone_hv_g_has_afsr0) return g_sys_regs[(uint16_t)HV_SYS_REG_AFSR0_EL1];
    if (vphone_hv_g_has_mdccint) return g_sys_regs[(uint16_t)HV_SYS_REG_MDCCINT_EL1];
    if (vphone_hv_afsr1_backs_aspsr()) return g_sys_regs[(uint16_t)HV_SYS_REG_AFSR1_EL1] >> 1;
    if (vphone_hv_amair_backs_aspsr()) return g_sys_regs[(uint16_t)HV_SYS_REG_AMAIR_EL1];
    return gxf->s3_shadow[6][10][4];
}

static void guest_sets_aspsr(vphone_hv_gxf_state_t *gxf, uint64_t v) {
    if (vphone_hv_g_has_afsr0) g_sys_regs[(uint16_t)HV_SYS_REG_AFSR0_EL1] = v;
    else if (vphone_hv_g_has_mdccint) g_sys_regs[(uint16_t)HV_SYS_REG_MDCCINT_EL1] = v;
    else if (vphone_hv_afsr1_backs_aspsr()) g_sys_regs[(uint16_t)HV_SYS_REG_AFSR1_EL1] = v << 1 | 1ULL;
    else if (vphone_hv_amair_backs_aspsr()) g_sys_regs[(uint16_t)HV_SYS_REG_AMAIR_EL1] = v;
    else gxf->s3_shadow[6][10][4] = v;
}


/* SPTM's accesses to the kernel's exception registers: SPSR, ELR, ESR, FAR and VBAR_EL1 in the order of their HVCs. */
static uint32_t exc_reg_hvc(uint32_t which, bool write) {
    return (which < 4U ? 0x4600U + which * 0x40U : 0x47a0U) + (write ? 0x20U : 0U) + 2U; /* X2 */
}

static void guest_writes_s3(uint32_t op1, uint32_t crm, uint32_t op2, uint64_t v) {
    g_regs[HV_REG_X1] = v;
    vphone_hv_handle_s3_access(&vphone_hv_t_cpu->gxf, 0U, 1U, 3U, op1, 15U, crm, op2, 0ULL);
}

/* A kernel with random registers calls SPTM, which touches what it can and may be interrupted. Every register has to hold
 * what the architecture says at each point where the guest goes on. */
static void check_random_calls(const silicon_t *s) {
    static const hv_sys_reg_t exc[5] = {HV_SYS_REG_SPSR_EL1, HV_SYS_REG_ELR_EL1, HV_SYS_REG_ESR_EL1, HV_SYS_REG_FAR_EL1, HV_SYS_REG_VBAR_EL1};
    use_silicon(s);
    vphone_hv_ap_cpu_t *cpu = fresh_cpu(0U);
    vphone_hv_gxf_state_t *gxf = &cpu->gxf;
    memset(g_sys_regs, 0, sizeof(g_sys_regs));
    load_sptm();
    uint64_t sprr0 = k_sprr0_const, sprr1 = 0x2020a52a302abaf5ULL, sp_gl1 = 0xfffffe0007700000ULL, aspsr = 0ULL;
    guest_writes_s3(6U, 1U, 5U, sprr0);
    guest_writes_s3(6U, 1U, 6U, sprr1);
    set_vbar_gl1();
    gxf->sp_gl1 = sp_gl1;
    gxf->s3_shadow[6][8][1] = 0xfffffe0007001000ULL;
    for (uint32_t n = 0; n < 2000U; n++) {
        uint64_t k[5], k_sp = rnd(), k_cpsr = (rnd() & 0xf0000000ULL) | 0x3c4ULL;
        for (uint32_t i = 0; i < 5U; i++) k[i] = g_sys_regs[(uint16_t)exc[i]] = rnd();
        g_sys_regs[(uint16_t)HV_SYS_REG_SP_EL1] = k_sp;
        if (s->scxtnum0 && (rnd() & 1ULL)) g_sys_regs[(uint16_t)HV_SYS_REG_SCXTNUM_EL0] = rnd(); /* a program did it */
        g_regs[HV_REG_CPSR] = k_cpsr;
        uint32_t imm = (rnd() & 7ULL) ? 0U : 1U;
        genter(imm, 16ULL);

        uint64_t in_sprr0 = sprr0, in_sprr1 = sprr1; /* until GEXIT */
        assert(g_regs[HV_REG_PC] == gxf->s3_shadow[6][8][1] && g_regs[HV_REG_CPSR] == 0x3c5ULL);
        assert(sys(HV_SYS_REG_SP_EL1) == sp_gl1 && sys(HV_SYS_REG_VBAR_EL1) == k_vbar_gl1);
        assert((sys(HV_SYS_REG_AFSR1_EL1) & 1ULL) == 1ULL);
        assert(guest_aspsr(gxf) == ((aspsr | 1ULL) & 0xffffffffULL));
        assert(sys(HV_SYS_REG_CONTEXTIDR_EL1) == ((0x16ULL << 26) | imm));
        if (s->dbg45) assert(sys(HV_SYS_REG_DBGBVR4_EL1) == 0xfffffe0008000004ULL && sys(HV_SYS_REG_DBGBVR5_EL1) == k_cpsr);
        if (s->scxtnum0) assert(sys(HV_SYS_REG_SCXTNUM_EL0) == sprr0);

        for (uint32_t step = (uint32_t)(rnd() % 6ULL); step > 0U; step--) {
            uint32_t which = (uint32_t)(rnd() % 5ULL);
            switch (rnd() % 11ULL) {
            case 0:
                g_regs[HV_REG_X2] = k[which] = rnd();
                hvc(exc_reg_hvc(which, true), 0xfffffe0007002004ULL);
                break;
            case 1:
                hvc(exc_reg_hvc(which, false), 0xfffffe0007002004ULL);
                assert(g_regs[HV_REG_X2] == k[which]);
                break;
            case 2: { /* an interrupt */
                uint64_t e[4];
                for (uint32_t i = 0; i < 4U; i++) e[i] = g_sys_regs[(uint16_t)exc[i]] = rnd();
                take_exception(5U);
                assert(sys(HV_SYS_REG_CONTEXTIDR_EL1) == (e[2] & 0xffffffffULL));
                if (s->dbg45) assert(sys(HV_SYS_REG_DBGBVR4_EL1) == e[1] && sys(HV_SYS_REG_DBGBVR5_EL1) == e[0]);
                break;
            }
            case 3: /* TXM starts and calls SPTM */
                g_sys_regs[(uint16_t)HV_SYS_REG_DBGBVR5_EL1] = gxf->s3_shadow[6][10][3] = 0ULL;
                if (!s->dbg45 && s->csv2_2) g_sys_regs[(uint16_t)HV_SYS_REG_SCXTNUM_EL1] = 0ULL;
                hvc(0x4761U, 0xfffffe0007002004ULL);
                assert(gxf->in_gl0 == 1);
                hvc(0x4800U, 0xfffffe0007800004ULL);
                assert(gxf->in_gl0 == 0 && sys(HV_SYS_REG_CONTEXTIDR_EL1) == 0x56000000ULL);
                break;
            case 4:
                in_sprr0 = sprr0 = rnd();
                guest_writes_s3(6U, 1U, 5U, sprr0);
                break;
            case 5: /* SPTM on its way to TXM */
                in_sprr0 = 0x8004000c8080ULL;
                guest_writes_s3(6U, 1U, 5U, in_sprr0);
                break;
            case 6:
                in_sprr1 = rnd();
                guest_writes_s3(6U, 1U, 6U, in_sprr1);
                break;
            case 7:
                in_sprr1 = sprr1 = VPHONE_SPRR1_OF_KERNEL;
                guest_writes_s3(6U, 1U, 6U, sprr1);
                break;
            case 8: {
                bool same = in_sprr0 == k_sprr0_const && sprr0 == k_sprr0_const;
                assert(exits_of(SET_SPRR0) == (same ? 0U : 1U));
                in_sprr0 = sprr0 = k_sprr0_const;
                break;
            }
            case 9:
                assert(exits_of(SET_SPRR1) == (vphone_hv_amair_backs_sprr1() || vphone_hv_scxt1_backs_sprr1() ? 0U : 1U));
                in_sprr1 = k_sprr1_const;
                break;
            default: /* the rest of an address-space switch */
                g_regs[HV_REG_X2] = rnd() << 48;
                hvc(0x4522U, 0xfffffe0007002004ULL);
                assert(sys(HV_SYS_REG_TTBR0_EL1) == g_regs[HV_REG_X2]);
                break;
            }
            if (s->scxtnum0 || s->csv2_2) assert(sys(HV_SYS_REG_SCXTNUM_EL0) == in_sprr0);
            run_sptm(GET_SPRR0);
            assert(g_regs[HV_REG_X0] == in_sprr0);
            run_sptm(GET_SPRR1);
            assert(g_regs[HV_REG_X0] == in_sprr1);
            if (rnd() & 1ULL) { /* The same register by its other name, which exits. The VMM learns the value, so not each time. */
                vphone_hv_handle_s3_access(gxf, 1U, 1U, 3U, 4U, 15U, 2U, 3U, 0ULL);
                assert(g_regs[HV_REG_X1] == in_sprr1);
            }
            /* What no exit handler may leave behind for GEXIT to repair. */
            for (uint32_t i = 0; i < 4U; i++) assert(g_sys_regs[(uint16_t)exc[i]] == k[i]);
        }
        guest_sets_aspsr(gxf, aspsr = rnd() & 0xffffffULL);
        g_sys_regs[(uint16_t)HV_SYS_REG_SP_EL1] = sp_gl1 = rnd();
        uint64_t ret = s->dbg45 ? sys(HV_SYS_REG_DBGBVR4_EL1) : gxf->s3_shadow[6][10][6];
        gexit();

        assert(g_regs[HV_REG_PC] == ret);
        assert(sys(HV_SYS_REG_SP_EL1) == k_sp);
        for (uint32_t i = 0; i < 5U; i++) assert(g_sys_regs[(uint16_t)exc[i]] == k[i]);
        assert(sys(HV_SYS_REG_AFSR1_EL1) == 0ULL);
        if (s->scxtnum0) assert(sys(HV_SYS_REG_SCXTNUM_EL0) == sprr0);
        assert(gxf->normal_sprr_perm_el0 == sprr0 && gxf->normal_sprr_perm_el1 == sprr1);
        if (vphone_hv_amair_backs_sprr1()) assert(sys(HV_SYS_REG_AMAIR_EL1) == sprr1);
        if (vphone_hv_scxt1_backs_sprr1()) assert(sys(HV_SYS_REG_SCXTNUM_EL1) == sprr1);
    }
}

/* SPTM also runs outside GXF while the machine starts. What it sets there is the kernel's as well. */
static void test_setters_outside_gxf(void) {
    for (size_t i = 0; i < sizeof(k_silicon) / sizeof(k_silicon[0]); i++) {
        use_silicon(&k_silicon[i]);
        vphone_hv_ap_cpu_t *cpu = fresh_cpu(0U);
        memset(g_sys_regs, 0, sizeof(g_sys_regs));
        load_sptm();
        assert(exits_of(SET_SPRR0) == 1U && exits_of(SET_SPRR0) == 0U);
        assert(exits_of(SET_SPRR1) == 1U);
        assert(cpu->gxf.normal_sprr_perm_el0 == k_sprr0_const && cpu->gxf.normal_sprr_perm_el1 == k_sprr1_const);
        run_sptm(GET_SPRR1);
        assert(g_regs[HV_REG_X0] == k_sprr1_const);
    }
}

/* Which setters get a stub, and what the stub for SPRR_PERM_EL0 compares. */
static void test_setters_that_keep_the_exit(void) {
    for (size_t i = 0; i < sizeof(k_silicon) / sizeof(k_silicon[0]); i++) {
        use_silicon(&k_silicon[i]);
        fresh_cpu(0U);
        memset(g_sys_regs, 0, sizeof(g_sys_regs));
        load_sptm();
        assert((sptm_word(SET_SPRR1_KERNEL + 20U) & 0xffe0001fU) == 0xd4000002U);
        assert((sptm_word(SET_SPRR1_X0 + 4U) & 0xffe0001fU) == 0xd4000002U);
        assert((sptm_word(INLINE_SPRR0 + 4U) & 0xffe0001fU) == 0xd4000002U);
        assert((sptm_word(INLINE_SPRR1 + 8U) & 0xffe0001fU) == 0xd4000002U);
        genter(0U, 13ULL);
        static const uint64_t k_values[] = {0x8004000c8080ULL, 0x8004000c8080ULL, 5ULL, 0x8004000c8080ULL, 5ULL, 0x1000000000000005ULL};
        for (size_t n = 0; n < sizeof(k_values) / sizeof(k_values[0]); n++) {
            g_regs[HV_REG_X0] = k_values[n];
            assert(exits_of(SET_SPRR0_X0) == 1U && g_regs[HV_REG_X0] == k_values[n]);
        }
        assert(exits_of(SET_SPRR0_X0) == 0U);
        if (vphone_hv_g_has_scxtnum0) { /* Something else is in the register: the VMM has to put it right. */
            g_sys_regs[(uint16_t)HV_SYS_REG_SCXTNUM_EL0] = 1ULL;
            assert(exits_of(SET_SPRR0_X0) == 1U && sys(HV_SYS_REG_SCXTNUM_EL0) == g_regs[HV_REG_X0]);
        }
        gexit();
    }
}

/* Each CPU has a slot of its own. */
static void test_setter_on_two_cpus(void) {
    use_silicon(&k_silicon[0]);
    fresh_cpu(0U);
    fresh_cpu(1U);
    load_sptm();
    assert(exits_of(SET_SPRR0) == 1U && exits_of(SET_SPRR0) == 0U);
    vphone_hv_t_cpu = &vphone_hv_g_cpu_ctxs[0];
    assert(exits_of(SET_SPRR0) == 1U && exits_of(SET_SPRR0) == 0U);
}

static void test_registers_across_calls(void) {
    for (size_t i = 0; i < sizeof(k_silicon) / sizeof(k_silicon[0]); i++) {
        g_seed = 0x9e3779b97f4a7c15ULL + i;
        check_random_calls(&k_silicon[i]);
    }
}

/* The second of two calls that change nothing. The VMM reads the PC of every HVC before it gets here. */
static void test_register_accesses_of_a_call(void) {
    for (size_t i = 0; i < sizeof(k_silicon) / sizeof(k_silicon[0]); i++) {
        const silicon_t *s = &k_silicon[i];
        use_silicon(s);
        fresh_cpu(0U);
        memset(g_sys_regs, 0, sizeof(g_sys_regs));
        set_vbar_gl1();
        genter(0U, 16ULL);
        gexit();
        g_reads = g_writes = 0U;
        genter(0U, 16ULL);
        gexit();
        if (g_reads != s->reads || g_writes != s->writes)
            fprintf(stderr, "%s: %u reads and %u writes, expected %u and %u\n", s->name, g_reads, g_writes, s->reads, s->writes);
        assert(g_reads == s->reads && g_writes == s->writes);
    }
}

/* A call before SPTM has set VBAR_GL1: an exception inside it does not reach the VMM. */
static void test_call_without_vectors(void) {
    use_silicon(&k_silicon[0]);
    fresh_cpu(0U);
    g_sys_regs[(uint16_t)HV_SYS_REG_ELR_EL1] = 1ULL;
    genter(0U, 0ULL);
    g_sys_regs[(uint16_t)HV_SYS_REG_ELR_EL1] = 2ULL;
    gexit();
    assert(sys(HV_SYS_REG_ELR_EL1) == 1ULL);
}

int main(void) {
    static const size_t ram_size = 0x40000U;
    vphone_hv_reset_globals();
    uint8_t *ram = calloc(1U, ram_size);
    assert(ram != NULL);
    vphone_hv_g_ram = ram;
    vphone_hv_g_dram_base = VPHONE_DRAM_BASE;
    vphone_hv_g_dram_size = ram_size;
    vphone_hv_g_smp_cpus = 1U;

    test_calls_are_counted_by_kind();
    test_exceptions_are_counted_by_slot();
    test_registers_across_calls();
    test_setters_outside_gxf();
    test_setters_that_keep_the_exit();
    test_setter_on_two_cpus();
    test_register_accesses_of_a_call();
    test_call_without_vectors();

    vphone_hv_g_active_vctx = NULL;
    vphone_hv_g_ram = NULL;
    free(ram);
    printf("GuardedCallTests passed\n");
    return 0;
}
