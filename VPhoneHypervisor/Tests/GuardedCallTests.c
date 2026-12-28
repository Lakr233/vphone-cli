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

hv_return_t hv_vcpu_get_reg(hv_vcpu_t vcpu, hv_reg_t reg, uint64_t *value) {
    (void)vcpu;
    assert((uint32_t)reg < 64U);
    *value = g_regs[reg];
    return HV_SUCCESS;
}

hv_return_t hv_vcpu_set_reg(hv_vcpu_t vcpu, hv_reg_t reg, uint64_t value) {
    (void)vcpu;
    assert((uint32_t)reg < 64U);
    g_regs[reg] = value;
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

static void hvc(uint32_t imm, uint64_t pc) {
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

    vphone_hv_g_ram = NULL;
    free(ram);
    printf("GuardedCallTests passed\n");
    return 0;
}
