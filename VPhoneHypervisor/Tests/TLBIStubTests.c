/* The way a TLB flush takes on hosts without hv_vcpu_invalidate_tlb: the vCPU is sent through a stub in the
 * guest's EL1 and comes back with HVC #0x5057. The registers and hv_vcpu_run are fakes, the rest is the real
 * code, so this needs neither a guest nor the hypervisor entitlement. */
#define _DARWIN_C_SOURCE
#include "../vphone_hv_main_internal.h"

#include <assert.h>
#include <dispatch/dispatch.h>
#include <pthread.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const uint64_t k_dram_base = VPHONE_DRAM_BASE;
static const uint64_t k_dram_size = 4ULL * 1024ULL * 1024ULL;
static const uint64_t k_shadow_ipa = VPHONE_DRAM_BASE + 0x10000000ULL;
static const uint64_t k_stub_va = 0xfffffe0007004000ULL;
static const uint64_t k_stub_va_one_page = 20ULL, k_stub_all_is = 60ULL, k_stub_vaa_is = 80ULL;
static const uint64_t k_tt1 = VPHONE_DRAM_BASE + 0x8000ULL;
static const uint64_t k_app_x0 = 0x1122334455667788ULL;
static const uint64_t k_asid = 7ULL << 48;
static const uint64_t k_el0 = 0ULL, k_el1h = 4ULL, k_el1h_masked = 0x3c5ULL;

// MARK: - Fake vCPU

static uint64_t g_regs[64], g_sys_regs[65536];
static hv_vcpu_exit_t g_exit;
static void (*g_guest)(uint32_t run_no);
static uint32_t g_runs;
static dispatch_semaphore_t g_kicked;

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

hv_return_t hv_vcpu_run(hv_vcpu_t vcpu) {
    (void)vcpu;
    g_exit.reason = HV_EXIT_REASON_CANCELED;
    g_guest(++g_runs);
    return HV_SUCCESS;
}

hv_return_t hv_vcpus_exit(hv_vcpu_t *vcpus, uint32_t count) {
    (void)vcpus;
    if (count > 0U && g_kicked) dispatch_semaphore_signal(g_kicked);
    return HV_SUCCESS;
}

static uint64_t pc(void) { return g_regs[HV_REG_PC]; }
static uint64_t cpsr(void) { return g_regs[HV_REG_CPSR]; }
static uint64_t x0(void) { return g_regs[HV_REG_X0]; }

static void guest_is_at(uint64_t at_pc, uint64_t at_cpsr) {
    g_regs[HV_REG_PC] = at_pc;
    g_regs[HV_REG_CPSR] = at_cpsr;
    g_regs[HV_REG_X0] = k_app_x0;
}

static vphone_hv_vmm_ctx_t g_vctx;

static vphone_hv_ap_cpu_t *fresh_cpu(uint32_t id) {
    vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[id];
    memset(cpu, 0, sizeof(*cpu));
    cpu->cpu_id = id;
    cpu->vcpu = id + 1U;
    cpu->asid_tlb_epoch = 1U;
    cpu->gxf.guest_ttbr0_el1 = k_asid;
    cpu->tlbi_stub_tt1 = k_tt1; /* As if the stub's mapping had been checked. */
    return cpu;
}

/* Maps page 1 of the root and lets every CPU look at it anew. */
static uint64_t *map_page_1(uint8_t *ram, uint64_t l1) {
    uint64_t l2 = l1 + 0x4000ULL, l3 = l1 + 0x8000ULL, page = l1 + 0xc000ULL;
    ((uint64_t *)(void *)(ram + (l1 - k_dram_base)))[0] = l2 | 3ULL;
    ((uint64_t *)(void *)(ram + (l2 - k_dram_base)))[0] = l3 | 3ULL;
    uint64_t *leaf = (uint64_t *)(void *)(ram + (l3 - k_dram_base)) + 1;
    *leaf = page | 0x0060000000000f23ULL;
    vphone_shadow_bump_l3_dirty_gen();
    atomic_fetch_add(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(l1)], 1ULL);
    return leaf;
}

static void flush(uint8_t kind, uint64_t va) {
    vphone_hv_arm_tlbi_or_jump(&g_vctx, vphone_hv_t_cpu->vcpu, kind, va, pc());
}

static void stub_done(void) {
    assert(vphone_hv_handle_hvc(&g_vctx, vphone_hv_t_cpu->vcpu, 0x5057U, pc() + 8U));
}

// MARK: - Stub

/* A second flush while the stub runs has to wait: the return state of the first one must survive. */
static void check_two_flushes(uint64_t app_pc, uint64_t app_cpsr) {
    vphone_hv_ap_cpu_t *cpu = fresh_cpu(0U);
    vphone_hv_t_cpu = cpu;
    uint64_t in_stub = (app_cpsr & 0xfULL) ? (app_cpsr | 0xc0ULL) : k_el1h_masked;
    guest_is_at(app_pc, app_cpsr);

    flush(TLBI_ALL_IS, 0ULL);
    assert(cpu->gxf.pending_tlbi_stub);
    assert(pc() == k_stub_va + k_stub_all_is && cpsr() == in_stub);

    g_regs[HV_REG_PC] += 4U;
    flush(TLBI_VAA_IS, 0x4000ULL);
    assert(pc() == k_stub_va + k_stub_all_is + 4U && cpsr() == in_stub);
    assert(cpu->gxf.deferred_tlbi == TLBI_VAA_IS && cpu->gxf.deferred_tlbi_va == 0x4000ULL);

    /* The first flush is done. The second one follows before the guest goes on. */
    stub_done();
    assert(cpu->gxf.pending_tlbi_stub && cpu->gxf.deferred_tlbi == TLBI_NONE);
    assert(pc() == k_stub_va + k_stub_vaa_is && cpsr() == in_stub && x0() == 4ULL);

    stub_done();
    assert(!cpu->gxf.pending_tlbi_stub);
    assert(pc() == app_pc && cpsr() == app_cpsr && x0() == k_app_x0);
}

static void test_second_flush_waits_for_the_stub(void) {
    check_two_flushes(0x104c3a000ULL, k_el0);
    check_two_flushes(0xfffffe0008123450ULL, k_el1h);
    /* An app that called a NULL function pointer and has not taken the fault yet. */
    check_two_flushes(0ULL, k_el0);
}

/* A CPU stays in debt until the flush that was asked for during the stub is done as well. */
static void test_debt_lasts_until_the_second_flush(uint8_t *ram, vphone_shadow_t *sh) {
    uint64_t l1 = k_dram_base + 0x100000ULL;
    uint64_t *leaf = map_page_1(ram, l1);

    vphone_hv_ap_cpu_t *cpu = fresh_cpu(0U);
    vphone_hv_t_cpu = cpu;
    cpu->shadow = sh;
    cpu->asid_arena_gen = vphone_shadow_arena_gen(sh);
    cpu->gxf.normal_sprr_perm_el0 = 0x2010002030100000ULL;
    cpu->gxf.normal_sprr_perm_el1 = 0x2020a52a302abaf5ULL;
    cpu->gxf.guest_ttbr0_el1 = k_asid | l1;
    bool changed = false;
    assert(vphone_hv_sync_cpu_shadow_full(cpu, l1, &changed) != 0ULL);
    vphone_hv_tlbi_settle(0U);

    *leaf = 0ULL;
    uint64_t kick_l1 = 0ULL, va = 0ULL;
    bool kick_all = false;
    uint8_t kind = TLBI_NONE, owed = TLBI_NONE;
    vphone_hv_publish_user_range(l1, VPHONE_PAGE_SZ, 1U, l1, &kick_l1, &kick_all, &kind, &va);
    assert(kind == TLBI_VAA_IS && va == VPHONE_PAGE_SZ);

    guest_is_at(0x104c3a000ULL, k_el0);
    flush(kind, va);
    flush(TLBI_ALL_IS, 0ULL);
    stub_done();
    vphone_hv_tlbi_merge_owed_by_peers(1U, 0ULL, 0U, &owed, &va);
    assert(owed == TLBI_VAA_IS);
    stub_done();
    owed = TLBI_NONE;
    vphone_hv_tlbi_merge_owed_by_peers(1U, 0ULL, 0U, &owed, &va);
    assert(owed == TLBI_NONE);
}

/* The flag is in what was padding, so older snapshots load. In those only the return PC tells. */
static void test_snapshot_layout_and_older_snapshots(void) {
    assert(offsetof(vphone_hv_gxf_state_t, pending_tlbi_stub) == 29U);
    assert(offsetof(vphone_hv_gxf_state_t, genter_ret_pc) == 32U);
    vphone_hv_gxf_state_t gxf = {0};
    vphone_hv_gxf_after_load(&gxf);
    assert(!gxf.pending_tlbi_stub);
    gxf.pending_tlbi_ret_pc = 0x104c3a000ULL;
    vphone_hv_gxf_after_load(&gxf);
    assert(gxf.pending_tlbi_stub);
    gxf.pending_tlbi_ret_pc = 0ULL;
    vphone_hv_gxf_after_load(&gxf);
    assert(gxf.pending_tlbi_stub);
}

// MARK: - Kick and Pause

static const uint64_t k_run_l1 = VPHONE_DRAM_BASE + 0x200000ULL;
static const uint64_t k_run_pc = 0x104c3a000ULL;
static bool g_with_pause;
static vphone_shadow_t *g_shadow;
static uint64_t *g_leaf;
static pthread_t g_pauser;
static uint64_t g_pc_after_kick, g_x0_after_kick;

static void *pause_and_resume(void *arg) {
    (void)arg;
    vphone_hv_vcpu_pause_user(); /* Comes back once the vCPU is parked. */
    vphone_hv_vcpu_resume_user();
    return NULL;
}

/* Run 1: a peer takes a page away and kicks this CPU, in one case while a pause is asked for as well.
 * Run 2: the guest goes on, and must not get there without the flush. */
static void guest_loses_a_page(uint32_t run_no) {
    vphone_hv_ap_cpu_t *cpu = vphone_hv_t_cpu;
    if (run_no == 2U) {
        g_pc_after_kick = pc();
        g_x0_after_kick = x0();
        atomic_store(&vphone_hv_g_clean_exit, 1);
        return;
    }
    assert(run_no == 1U);
    bool changed = false;
    cpu->gxf.guest_ttbr0_el1 = k_asid | k_run_l1;
    assert(vphone_hv_sync_cpu_shadow_full(cpu, k_run_l1, &changed) != 0ULL);
    guest_is_at(k_run_pc, k_el0);

    vphone_hv_ap_cpu_t *peer = fresh_cpu(1U);
    peer->shadow = g_shadow;
    peer->gxf.normal_sprr_perm_el0 = cpu->gxf.normal_sprr_perm_el0;
    peer->gxf.normal_sprr_perm_el1 = cpu->gxf.normal_sprr_perm_el1;
    *g_leaf = 0ULL;
    uint64_t kick_l1 = 0ULL, va = 0ULL;
    bool kick_all = false;
    uint8_t kind = TLBI_NONE;
    vphone_hv_t_cpu = peer;
    vphone_hv_publish_user_range(k_run_l1, VPHONE_PAGE_SZ, 1U, k_run_l1, &kick_l1, &kick_all, &kind, &va);
    vphone_hv_t_cpu = cpu;
    assert(kick_l1 == k_run_l1);

    if (g_with_pause) {
        assert(pthread_create(&g_pauser, NULL, pause_and_resume, NULL) == 0);
        dispatch_semaphore_wait(g_kicked, DISPATCH_TIME_FOREVER);
    }
}

static void test_kick_is_not_lost(uint8_t *ram, vphone_shadow_t *sh, bool with_pause) {
    g_leaf = map_page_1(ram, k_run_l1);

    fresh_cpu(0U)->shadow = sh;
    g_shadow = sh;
    g_with_pause = with_pause;
    g_guest = guest_loses_a_page;
    g_runs = 0U;
    g_kicked = with_pause ? dispatch_semaphore_create(0) : NULL;
    atomic_store(&vphone_hv_g_clean_exit, 0);
    vphone_hv_ap_vcpu_run(0U, 1U, &g_exit, 0ULL, 0ULL, &g_vctx);
    if (with_pause) assert(pthread_join(g_pauser, NULL) == 0);
    atomic_store(&vphone_hv_g_clean_exit, 0);

    assert(g_runs == 2U);
    assert(g_pc_after_kick == k_stub_va + k_stub_va_one_page);
    assert(g_x0_after_kick == (k_asid | (VPHONE_PAGE_SZ >> 12)));
    assert(vphone_hv_g_cpu_ctxs[0].gxf.pending_tlbi_ret_pc == k_run_pc);
}

int main(void) {
    vphone_hv_reset_globals();
    uint8_t *ram = calloc(1U, (size_t)k_dram_size);
    assert(ram != NULL);
    vphone_hv_g_ram = ram;
    vphone_hv_g_dram_base = k_dram_base;
    vphone_hv_g_dram_size = k_dram_size;
    vphone_hv_g_smp_cpus = 2U;
    vphone_hv_g_has_host_tlbi = false;
    g_vctx.tlbi_stub_pa = k_dram_base + 0x4000ULL;
    g_vctx.tlbi_stub_va = k_stub_va;
    g_sys_regs[(uint16_t)HV_SYS_REG_SCTLR_EL1] = 1ULL;
    g_sys_regs[(uint16_t)HV_SYS_REG_TTBR1_EL1] = k_tt1;
    vphone_shadow_t *sh = vphone_shadow_create(ram, k_dram_base, k_dram_size, k_shadow_ipa);
    assert(sh != NULL);

    test_second_flush_waits_for_the_stub();
    test_debt_lasts_until_the_second_flush(ram, sh);
    test_snapshot_layout_and_older_snapshots();
    test_kick_is_not_lost(ram, sh, false);
    test_kick_is_not_lost(ram, sh, true);

    vphone_hv_t_cpu = NULL;
    vphone_shadow_destroy(sh);
    free(ram);
    vphone_hv_g_ram = NULL;
    printf("TLBIStubTests: all tests passed\n");
    return 0;
}
