#define _DARWIN_C_SOURCE
#include "../vphone_hv_main_internal.h"
#include "../vphone_hv_snap.h"

#include <assert.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>

/* The debt code is compiled in here with a hook, so a test can let other CPUs act between two notes of one change. */
static void (*_Atomic g_note_debt)(uint64_t va, uint32_t npages);
static void (*_Atomic g_after_note)(void); /* Runs once. */

static void note_debt_with_hook(uint64_t va, uint32_t npages) {
    atomic_load(&g_note_debt)(va, npages);
    void (*hook)(void) = atomic_exchange(&g_after_note, NULL);
    if (hook) hook();
}

static void set_change_cb_with_hook(vphone_shadow_t *sh, void (*cb)(uint64_t va, uint32_t npages)) {
    atomic_store(&g_note_debt, cb);
    vphone_shadow_set_change_cb(sh, note_debt_with_hook);
}

#define vphone_shadow_set_change_cb(sh, cb) set_change_cb_with_hook(sh, cb)
#include "../vphone_hv_mmu.c"
#undef vphone_shadow_set_change_cb

static const uint64_t k_dram_base = VPHONE_DRAM_BASE;
static const uint64_t k_dram_size = 4ULL * 1024ULL * 1024ULL;
static const uint64_t k_shadow_ipa = VPHONE_DRAM_BASE + 0x10000000ULL;
static const uint64_t k_sprr0_rw = 0x2010002030100000ULL;
static const uint64_t k_sprr0_ro = 0x2010002020100000ULL;
static const uint64_t k_sprr1 = 0x2020a52a302abaf5ULL;

static void write_guest_pte(uint8_t *ram, uint64_t tbl_pa, uint32_t idx, uint64_t val) {
    uint64_t off = (tbl_pa - k_dram_base) + (uint64_t)idx * 8ULL;
    memcpy(ram + off, &val, sizeof(val));
}

static uint64_t make_leaf_pte(uint64_t pa, uint32_t sprr_idx) {
    /* Valid L3 leaf (bits [1:0] = 3) with AF=1 and SPRR index encoded across bits {54,53,7,6}. */
    uint64_t pte = (pa & 0x0000ffffffffc000ULL) | 3ULL | (1ULL << 10);
    if (sprr_idx & 1U) pte |= (1ULL << 6);
    if (sprr_idx & 2U) pte |= (1ULL << 7);
    if (sprr_idx & 4U) pte |= (1ULL << 53);
    if (sprr_idx & 8U) pte |= (1ULL << 54);
    return pte;
}

static void test_tlbi_merge_matrix(void) {
    uint8_t k;
    uint64_t va;

    /* Local + local */
    k = TLBI_VA; va = 0x10000ULL;
    vphone_hv_tlbi_merge(&k, &va, TLBI_VA, 0x10000ULL);
    assert(k == TLBI_VA && va == 0x10000ULL);

    vphone_hv_tlbi_merge(&k, &va, TLBI_VA, 0x14000ULL);
    assert(k == TLBI_ASID);

    vphone_hv_tlbi_merge(&k, &va, TLBI_ALL, 0ULL);
    assert(k == TLBI_ALL);

    /* Broadcast VAA_IS + matching local VA stays VAA_IS */
    k = TLBI_VAA_IS; va = 0x20000ULL;
    vphone_hv_tlbi_merge(&k, &va, TLBI_VA, 0x20000ULL);
    assert(k == TLBI_VAA_IS && va == 0x20000ULL);

    /* Broadcast VAA_IS + different VA upgrades to ALL_IS */
    vphone_hv_tlbi_merge(&k, &va, TLBI_VAA_IS, 0x24000ULL);
    assert(k == TLBI_ALL_IS);

    /* Local VA + matching broadcast VAA_IS upgrades to VAA_IS */
    k = TLBI_VA; va = 0x30000ULL;
    vphone_hv_tlbi_merge(&k, &va, TLBI_VAA_IS, 0x30000ULL);
    assert(k == TLBI_VAA_IS && va == 0x30000ULL);

    /* Broadcast VAA_IS + local ASID upgrades to ALL_IS (VAA_IS may target another ASID) */
    vphone_hv_tlbi_merge(&k, &va, TLBI_ASID, 0ULL);
    assert(k == TLBI_ALL_IS);

    /* Broadcast ASID_IS + local VA/ASID stays ASID_IS */
    k = TLBI_ASID_IS; va = 0ULL;
    vphone_hv_tlbi_merge(&k, &va, TLBI_VA, 0x40000ULL);
    assert(k == TLBI_ASID_IS);
    vphone_hv_tlbi_merge(&k, &va, TLBI_ASID, 0ULL);
    assert(k == TLBI_ASID_IS);
    vphone_hv_tlbi_merge(&k, &va, TLBI_ALL, 0ULL);
    assert(k == TLBI_ALL_IS);

    /* Local ALL + broadcast VAA_IS -> ALL_IS */
    k = TLBI_ALL; va = 0ULL;
    vphone_hv_tlbi_merge(&k, &va, TLBI_VAA_IS, 0x50000ULL);
    assert(k == TLBI_ALL_IS);
}

static void test_l2_owner_retype_reset(uint8_t *ram, vphone_shadow_t *sh) {
    uint64_t l1_a = k_dram_base + 0x010000ULL;
    uint64_t l1_b = k_dram_base + 0x014000ULL;
    uint64_t l2_p = k_dram_base + 0x018000ULL;
    uint64_t l3_p = k_dram_base + 0x01c000ULL;
    uint64_t data_p = k_dram_base + 0x020000ULL;

    write_guest_pte(ram, l1_a, 0U, l2_p | 3ULL);
    write_guest_pte(ram, l2_p, 0U, l3_p | 3ULL);
    write_guest_pte(ram, l3_p, 1U, make_leaf_pte(data_p, 7U));

    bool tlbi = false;
    uint64_t sr_a = vphone_shadow_sync_full(sh, l1_a, k_sprr0_rw, k_sprr1, &tlbi);
    assert(sr_a != 0ULL);
    assert(vphone_shadow_get_l2_owner(l2_p) == l1_a);

    /* Simulate SPTM_RETYPE of l2_p before reuse by l1_b: must NOT stick at owner=1 (shared). */
    write_guest_pte(ram, l1_a, 0U, 0ULL);
    uint64_t inv_own = 0ULL;
    uint32_t inv = vphone_shadow_invalidate_pa(sh, l2_p, &inv_own);
    assert((inv & VPHONE_SHADOW_INV_L2) != 0U);
    assert(inv_own == l1_a);
    vphone_shadow_clear_l2_owner(l2_p);
    assert(vphone_shadow_get_l2_owner(l2_p) == 0ULL);

    write_guest_pte(ram, l1_b, 0U, l2_p | 3ULL);
    uint64_t sr_b = vphone_shadow_sync_full(sh, l1_b, k_sprr0_rw, k_sprr1, &tlbi);
    assert(sr_b != 0ULL);
    assert(vphone_shadow_get_l2_owner(l2_p) == l1_b);

    /* Exact shared L2 tables stay shared even if clear_l2_owner is called. */
    uint64_t shared_l2 = k_dram_base + 0x024000ULL;
    vphone_shadow_mark_shared_l2(shared_l2);
    write_guest_pte(ram, l1_a, 1U, shared_l2 | 3ULL);
    write_guest_pte(ram, l1_b, 1U, shared_l2 | 3ULL);
    (void)vphone_shadow_sync_full(sh, l1_a, k_sprr0_rw, k_sprr1, &tlbi);
    (void)vphone_shadow_sync_full(sh, l1_b, k_sprr0_rw, k_sprr1, &tlbi);
    assert(vphone_shadow_get_l2_owner(shared_l2) == 1ULL);
    vphone_shadow_clear_l2_owner(shared_l2);
    assert(vphone_shadow_get_l2_owner(shared_l2) == 1ULL);
}

static void test_resync_variants_and_publish_shootdown(uint8_t *ram, vphone_shadow_t *sh) {
    uint64_t l1_a = k_dram_base + 0x040000ULL;
    uint64_t l1_other = k_dram_base + 0x044000ULL;
    uint64_t l2_a = k_dram_base + 0x048000ULL;
    uint64_t l3_a = k_dram_base + 0x04c000ULL;
    uint64_t data_p = k_dram_base + 0x050000ULL;
    uint64_t va = 2ULL * VPHONE_PAGE_SZ;

    write_guest_pte(ram, l1_a, 0U, l2_a | 3ULL);
    write_guest_pte(ram, l2_a, 0U, l3_a | 3ULL);
    write_guest_pte(ram, l3_a, 2U, make_leaf_pte(data_p, 7U));
    write_guest_pte(ram, l3_a, 3U, make_leaf_pte(data_p + VPHONE_PAGE_SZ, 7U));

    bool tlbi = false;
    uint64_t sr_rw = vphone_shadow_sync_full(sh, l1_a, k_sprr0_rw, k_sprr1, &tlbi);
    uint64_t sr_ro = vphone_shadow_sync_full(sh, l1_a, k_sprr0_ro, k_sprr1, &tlbi);
    assert(sr_rw != 0ULL && sr_ro != 0ULL && sr_rw != sr_ro);

    vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[0];
    memset(cpu, 0, sizeof(*cpu));
    cpu->shadow = sh;
    cpu->asid_tlb_epoch = 1U;
    cpu->asid_arena_gen = vphone_shadow_arena_gen(sh);
    cpu->gxf.guest_ttbr0_el1 = (7ULL << 48) | l1_a;
    cpu->gxf.active_shadow_guest_l1 = l1_a;
    cpu->gxf.active_shadow_root_pa = sr_rw;
    vphone_hv_t_cpu = cpu;

    /* Single-page unmap must request synchronous TLBI_VAA_IS(va). */
    write_guest_pte(ram, l3_a, 2U, 0ULL);
    uint64_t kl1 = 0ULL, tlbi_va = 0ULL;
    bool kb = false;
    uint8_t tk = TLBI_NONE;
    vphone_hv_publish_user_range(l1_a, va, 1U, l1_a, &kl1, &kb, &tk, &tlbi_va);
    assert(kl1 == l1_a && !kb);
    assert(tk == TLBI_VAA_IS && tlbi_va == va);

    /* Multi-page unmap on active root with non-zero ASID requests TLBI_ASID_IS. */
    write_guest_pte(ram, l3_a, 3U, 0ULL);
    kl1 = 0ULL; kb = false; tk = TLBI_NONE; tlbi_va = 0ULL;
    vphone_hv_publish_user_range(l1_a, va, 2U, l1_a, &kl1, &kb, &tk, &tlbi_va);
    assert(tk == TLBI_ASID_IS);

    /* Multi-page unmap on a DIFFERENT root (cross-process) must request TLBI_ALL_IS. */
    write_guest_pte(ram, l3_a, 2U, make_leaf_pte(data_p, 7U));
    write_guest_pte(ram, l3_a, 3U, make_leaf_pte(data_p + VPHONE_PAGE_SZ, 7U));
    vphone_shadow_bump_l3_dirty_gen();
    bool r_tlbi = false;
    assert(vphone_shadow_resync_root_variants(sh, l1_a, &r_tlbi));
    assert(!r_tlbi); /* 0 -> valid does not require TLBI */

    write_guest_pte(ram, l3_a, 2U, 0ULL);
    write_guest_pte(ram, l3_a, 3U, 0ULL);
    kl1 = 0ULL; kb = false; tk = TLBI_NONE; tlbi_va = 0ULL;
    vphone_hv_publish_user_range(l1_a, va, 2U, l1_other, &kl1, &kb, &tk, &tlbi_va);
    assert(tk == TLBI_ALL_IS);

    /* vphone_shadow_resync_root_variants clears stale PTEs across all SPRR variants and reports tlbi. */
    write_guest_pte(ram, l3_a, 2U, make_leaf_pte(data_p, 7U));
    vphone_shadow_bump_l3_dirty_gen();
    assert(vphone_shadow_resync_root_variants(sh, l1_a, &r_tlbi));
    write_guest_pte(ram, l3_a, 2U, 0ULL);
    vphone_shadow_bump_l3_dirty_gen();
    r_tlbi = false;
    assert(vphone_shadow_resync_root_variants(sh, l1_a, &r_tlbi));
    assert(r_tlbi);
}

static void test_per_asid_shadow_root_tracking(vphone_shadow_t *sh) {
    vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[0];
    memset(cpu, 0, sizeof(*cpu));
    cpu->shadow = sh;
    cpu->asid_tlb_epoch = 1U;
    cpu->asid_arena_gen = vphone_shadow_arena_gen(sh);

    uint64_t sr_a1 = k_shadow_ipa + 1ULL * VPHONE_PAGE_SZ;
    uint64_t sr_a2 = k_shadow_ipa + 2ULL * VPHONE_PAGE_SZ;
    uint64_t sr_b  = k_shadow_ipa + 3ULL * VPHONE_PAGE_SZ;
    uint64_t asid_a = 7ULL << 48;
    uint64_t asid_b = 8ULL << 48;

    uint8_t tk = TLBI_NONE;
    uint64_t tva = 0ULL;

    /* Initial load of ASID A -> sr_a1: no prior TLB state for ASID A. */
    vphone_hv_check_asid_tlb_on_load(cpu, asid_a, sr_a1, &tk, &tva);
    assert(tk == TLBI_NONE);

    /* Context switch to ASID B -> sr_b: no prior TLB state for ASID B. */
    vphone_hv_check_asid_tlb_on_load(cpu, asid_b, sr_b, &tk, &tva);
    assert(tk == TLBI_NONE);

    /* Switch back to ASID A with the SAME sr_a1: no TLBI needed. */
    vphone_hv_check_asid_tlb_on_load(cpu, asid_a, sr_a1, &tk, &tva);
    assert(tk == TLBI_NONE);

    /* Switch to ASID B, then back to ASID A with a DIFFERENT SPRR variant sr_a2: MUST flush ASID A! */
    vphone_hv_check_asid_tlb_on_load(cpu, asid_b, sr_b, &tk, &tva);
    assert(tk == TLBI_NONE);
    vphone_hv_check_asid_tlb_on_load(cpu, asid_a, sr_a2, &tk, &tva);
    assert(tk == TLBI_ASID);

    /* Loading ASID A with sr_a2 again: already recorded, no extra TLBI. */
    tk = TLBI_NONE;
    vphone_hv_check_asid_tlb_on_load(cpu, asid_a, sr_a2, &tk, &tva);
    assert(tk == TLBI_NONE);

    /* Transitioning shadowed -> unshadowed on ASID A must flush ASID A. */
    vphone_hv_check_asid_tlb_on_load(cpu, asid_a, 0ULL, &tk, &tva);
    assert(tk == TLBI_ASID);

    /* Simulated bank switch (arena_gen mismatch) must trigger TLBI_ALL. */
    tk = TLBI_NONE;
    cpu->asid_arena_gen = vphone_shadow_arena_gen(sh) + 1ULL;
    vphone_hv_check_asid_tlb_on_load(cpu, asid_b, sr_b, &tk, &tva);
    assert(tk == TLBI_ALL);
    assert(cpu->asid_arena_gen == vphone_shadow_arena_gen(sh));
}

static void test_eff_perm_key_dedup(uint8_t *ram, vphone_shadow_t *sh) {
    /* XNU toggles SPRR_PERM_EL1 nibble 2 between 0xa and 0xb (both decode to EL1 RO, NX). */
    const uint64_t k_sprr1_a = 0x2020a52a302abaf5ULL;
    const uint64_t k_sprr1_b = 0x2020a52a302abbf5ULL;
    assert(vphone_shadow_eff_perm_key(k_sprr0_rw, k_sprr1_a) ==
           vphone_shadow_eff_perm_key(k_sprr0_rw, k_sprr1_b));
    assert(vphone_shadow_eff_perm_key(k_sprr0_rw, k_sprr1_a) !=
           vphone_shadow_eff_perm_key(k_sprr0_ro, k_sprr1_a));

    uint64_t l1_p = k_dram_base + 0x060000ULL;
    uint64_t l2_p = k_dram_base + 0x064000ULL;
    uint64_t l3_p = k_dram_base + 0x068000ULL;
    uint64_t data_p = k_dram_base + 0x06c000ULL;
    write_guest_pte(ram, l1_p, 0U, l2_p | 3ULL);
    write_guest_pte(ram, l2_p, 0U, l3_p | 3ULL);
    write_guest_pte(ram, l3_p, 1U, make_leaf_pte(data_p, 7U));

    bool tlbi = false;
    uint64_t sr_a = vphone_shadow_sync_full(sh, l1_p, k_sprr0_rw, k_sprr1_a, &tlbi);
    uint64_t sr_b = vphone_shadow_sync_full(sh, l1_p, k_sprr0_rw, k_sprr1_b, &tlbi);
    uint64_t sr_ro = vphone_shadow_sync_full(sh, l1_p, k_sprr0_ro, k_sprr1_a, &tlbi);
    assert(sr_a != 0ULL && sr_a == sr_b);
    assert(sr_ro != 0ULL && sr_ro != sr_a);
}

static void test_sptm_preempted_pt_resume_27_2(void) {
    vphone_hv_trap_reset();
    vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[0];
    memset(cpu, 0, sizeof(*cpu));

    const uint64_t tid_a = 0xfffffe1000012340ULL;
    const uint64_t vbar = 0xfffffe0008d18000ULL;
    const uint64_t exc_ret_27_2 = vbar + 0x3a80ULL; /* outside [VBAR_EL1, VBAR_EL1 + 0x800) */
    const uint64_t orig_ret_pc = 0xfffffe0009001234ULL;
    const uint64_t resume_pc = 0xfffffe0008d1ba74ULL;
    const uint64_t op6_x0 = 0x1111ULL, op6_x1 = k_dram_base + 0x80000ULL, op6_x2 = 3ULL;
    cpu->gxf.el1_saved[1] = vbar;

    /* 1. cloudOS 27.2+: op 6 preempted on a TXM user thread, fleh ack (0x0200<<48), then 0x0500<<48
     *    resumed, preempted a second time to vbar+0x3a80, then resumed again to completion. */
    vphone_hv_sptm_on_genter(cpu, 0U, orig_ret_pc, tid_a, 6ULL, op6_x0, op6_x1, op6_x2);
    assert(cpu->pending_op == 6U);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, exc_ret_27_2) == 6U);

    /* fleh exception-entry acknowledgement (0x0200<<48) must NOT arm 0xff or clear tid_a. */
    vphone_hv_sptm_on_genter(cpu, 0U, vbar + 0x200ULL, tid_a, 0x0200000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0U);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, vbar + 0x200ULL) == 0U);

    /* First 0x0500<<48 resume interrupted again -> stays 0xff and keeps tid_a marked until real completion. */
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0xffU);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, exc_ret_27_2) == 0xffU);

    /* Second 0x0500<<48 resume returns to orig_ret_pc -> op 6 is a disjoint-buffer op whose
     * per-CPU guest scratch buffer may have been overwritten while preempted, so it must fall
     * through to full 0xffU dirty-L3 + shared-L2 resync and clear tid_a. */
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0xffU);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, orig_ret_pc) == 0xffU);

    /* tid_a is now cleared: a subsequent resume must leave pending_op == 0. */
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0U);

    /* 2. Verify 0x0400<<48, 0x0600<<48, and legacy genter #1 resume paths as well. */
    const struct { uint32_t gimm; uint64_t x16; uint64_t deleg_elr; } cases[] = {
        { 0U, 0x0400000000000000ULL, exc_ret_27_2 },
        { 0U, 0x0600000000000000ULL, exc_ret_27_2 },
        { 1U, 0ULL,                  vbar + 0x280ULL },
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        vphone_hv_sptm_on_genter(cpu, 0U, orig_ret_pc, tid_a, 2ULL, op6_x0, op6_x1, 1ULL);
        assert(vphone_hv_sptm_on_gexit(cpu, tid_a, cases[i].deleg_elr) == 2U);

        vphone_hv_sptm_on_genter(cpu, cases[i].gimm, resume_pc, tid_a, cases[i].x16, 0ULL, 0ULL, 0ULL);
        assert(cpu->pending_op == 0xffU);
        assert(vphone_hv_sptm_on_gexit(cpu, tid_a, cases[i].deleg_elr) == 0xffU);

        vphone_hv_sptm_on_genter(cpu, cases[i].gimm, resume_pc, tid_a, cases[i].x16, 0ULL, 0ULL, 0ULL);
        assert(cpu->pending_op == 0xffU);
        assert(vphone_hv_sptm_on_gexit(cpu, tid_a, orig_ret_pc) == 2U);

        vphone_hv_sptm_on_genter(cpu, cases[i].gimm, resume_pc, tid_a, cases[i].x16, 0ULL, 0ULL, 0ULL);
        assert(cpu->pending_op == 0U);
    }

    /* 3. Non-PT TXM call interrupted and resumed via 0x0500<<48 must leave pending_op == 0. */
    vphone_hv_sptm_on_genter(cpu, 0U, orig_ret_pc, tid_a, (0x0002ULL << 48) | 1ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0U);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, exc_ret_27_2) == 0U);
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0U);

    /* 4. tid == 0 fallback (no per-thread ret_pc): g_sptm_delegate_pc preserves the mark across
     *    a second interruption to an XNU delegation entry far outside [VBAR_EL1, VBAR_EL1 + 0x800). */
    const uint64_t deleg_27_3 = vbar + 0x8b0000ULL;
    vphone_hv_sptm_on_genter(cpu, 0U, orig_ret_pc, 0ULL, 6ULL, op6_x0, op6_x1, op6_x2);
    assert(vphone_hv_sptm_on_gexit(cpu, 0ULL, deleg_27_3) == 6U);
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, 0ULL, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0xffU);
    assert(vphone_hv_sptm_on_gexit(cpu, 0ULL, deleg_27_3) == 0xffU);
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, 0ULL, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0xffU);
    assert(vphone_hv_sptm_on_gexit(cpu, 0ULL, orig_ret_pc) == 0xffU);
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, 0ULL, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0U);

    /* 5. Snapshot save/load round-trip preserves return-PC stack and g_sptm_delegate_pc, and
     *    nested interrupted PT calls on the same tid stay tracked until outer ret_pc completes. */
    const uint64_t ret1 = 0xfffffe002f508348ULL;
    const uint64_t ret2 = 0xfffffe002f508294ULL;
    vphone_hv_sptm_on_genter(cpu, 0U, ret1, tid_a, 5ULL, op6_x0, op6_x1, 4ULL);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, exc_ret_27_2) == 5U);
    vphone_hv_sptm_on_genter(cpu, 0U, ret2, tid_a, 2ULL, op6_x0, op6_x1, 1ULL);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, exc_ret_27_2) == 2U);

    size_t ext_sz = vphone_hv_trap_save_ext(NULL, 0);
    assert(ext_sz > 0U);
    void *snap = malloc(ext_sz);
    assert(snap != NULL);
    assert(vphone_hv_trap_save_ext(snap, ext_sz) == ext_sz);
    vphone_hv_trap_reset();
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0U);
    assert(vphone_hv_trap_load_ext(snap, ext_sz) == 0);
    free(snap);

    /* Interrupted again to an arbitrary GL1 handler address != ret2: must stay tracked at depth 2. */
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0xffU);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, exc_ret_27_2 + 0x40ULL) == 0xffU);

    /* Inner call finishes at ret2 -> full 0xffU resync, depth 2 -> 1, tid_a stays tracked. */
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0xffU);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, ret2) == 0xffU);

    /* Outer call finishes at ret1 -> full 0xffU resync, depth 1 -> 0, tid_a cleared. */
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0xffU);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, ret1) == 0xffU);

    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0U);

    /* 6. Same-ret_pc nested SPTM interruption: inner exit must NOT clear outer tracking. */
    const uint64_t same_ret = 0xfffffe002f509000ULL;
    vphone_hv_sptm_on_genter(cpu, 0U, same_ret, tid_a, 2ULL, op6_x0, op6_x1, 1ULL);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, exc_ret_27_2) == 2U);
    vphone_hv_sptm_on_genter(cpu, 0U, same_ret, tid_a, 2ULL, op6_x0, op6_x1, 1ULL);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, exc_ret_27_2) == 2U);

    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0xffU);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, same_ret) == 0xffU);

    /* Outer call with the same ret_pc must still be tracked. */
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0xffU);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, same_ret) == 0xffU);

    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0U);

    /* 7. tid == 0 sptm_delegate_pc snapshot round-trip: g_sptm_delegate_pc must survive
     *    save/reset/load so a second delegation to deleg_27_3 does not clear tid == 0 tracking. */
    vphone_hv_trap_reset();
    vphone_hv_sptm_on_genter(cpu, 0U, orig_ret_pc, 0ULL, 6ULL, op6_x0, op6_x1, op6_x2);
    assert(vphone_hv_sptm_on_gexit(cpu, 0ULL, deleg_27_3) == 6U);

    snap = malloc(ext_sz);
    assert(snap != NULL);
    assert(vphone_hv_trap_save_ext(snap, ext_sz) == ext_sz);
    vphone_hv_trap_reset();
    assert(vphone_hv_trap_load_ext(snap, ext_sz) == 0);
    free(snap);

    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, 0ULL, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0xffU);
    assert(vphone_hv_sptm_on_gexit(cpu, 0ULL, deleg_27_3) == 0xffU);

    /* Must still be tracked because deleg_27_3 matched the restored g_sptm_delegate_pc. */
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, 0ULL, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0xffU);
    assert(vphone_hv_sptm_on_gexit(cpu, 0ULL, orig_ret_pc) == 0xffU);

    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, 0ULL, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0U);

    /* 8. v1 snapshot backward-compat load & truncated length rejection. */
    vphone_hv_trap_reset();
    vphone_hv_sptm_on_genter(cpu, 0U, orig_ret_pc, tid_a, 2ULL, op6_x0, op6_x1, 1ULL);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, vbar + 0x200ULL) == 2U);

    snap = malloc(ext_sz);
    assert(snap != NULL);
    assert(vphone_hv_trap_save_ext(snap, ext_sz) == ext_sz);
    const size_t v2_tail_sz = 128U * sizeof(uint32_t) + 128U * 4U * sizeof(uint64_t) + sizeof(uint64_t);
    assert(ext_sz > v2_tail_sz);
    const size_t v1_sz = ext_sz - v2_tail_sz;

    assert(vphone_hv_trap_load_ext(NULL, ext_sz) != 0);
    assert(vphone_hv_trap_load_ext(snap, 0U) != 0);
    assert(vphone_hv_trap_load_ext(snap, v1_sz - 1U) != 0);
    assert(vphone_hv_trap_load_ext(snap, v1_sz + 1U) != 0);
    assert(vphone_hv_trap_load_ext(snap, ext_sz - 1U) != 0);

    vphone_hv_trap_reset();
    assert(vphone_hv_trap_load_ext(snap, v1_sz) == 0);
    free(snap);

    /* v1 load synthesizes depth=1, ret_pc=0 -> falls back to VBAR check, then replays op=2. */
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0xffU);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, vbar + 0x200ULL) == 0xffU);

    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0xffU);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, orig_ret_pc) == 2U);
    assert(cpu->pending_x0 == op6_x0 && cpu->pending_x1 == op6_x1 && cpu->pending_x2 == 1ULL);

    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0U);

    /* 9. op == 42U (SURT_FREE) tracking and depth > PREEMPTED_PT_MAX_DEPTH (5 nested calls). */
    vphone_hv_trap_reset();
    vphone_hv_sptm_on_genter(cpu, 0U, orig_ret_pc, tid_a, 42ULL, op6_x0, 0ULL, 0ULL);
    assert(cpu->pending_op == 42U);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, exc_ret_27_2) == 42U);
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0xffU);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, orig_ret_pc) == 0xffU);
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0U);

    const uint64_t deep_rets[5] = {
        0xfffffe002f50a000ULL, 0xfffffe002f50a100ULL, 0xfffffe002f50a200ULL,
        0xfffffe002f50a300ULL, 0xfffffe002f50a400ULL,
    };
    for (size_t i = 0; i < 5U; i++) {
        vphone_hv_sptm_on_genter(cpu, 0U, deep_rets[i], tid_a, 42ULL, op6_x0, 0ULL, 0ULL);
        assert(cpu->pending_op == 42U);
        assert(vphone_hv_sptm_on_gexit(cpu, tid_a, exc_ret_27_2) == 42U);
    }
    /* At depth 5 (> PREEMPTED_PT_MAX_DEPTH), another delegation to exc_ret_27_2 must keep depth 5. */
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0xffU);
    assert(vphone_hv_sptm_on_gexit(cpu, tid_a, exc_ret_27_2) == 0xffU);

    /* Unwind all 5 nested calls in LIFO order. */
    for (int i = 4; i >= 0; i--) {
        vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
        assert(cpu->pending_op == 0xffU);
        assert(vphone_hv_sptm_on_gexit(cpu, tid_a, deep_rets[i]) == 0xffU);
    }
    vphone_hv_sptm_on_genter(cpu, 0U, resume_pc, tid_a, 0x0500000000000000ULL, 0ULL, 0ULL, 0ULL);
    assert(cpu->pending_op == 0U);
}

static void test_preempted_disjoint_af_resync(uint8_t *ram, vphone_shadow_t *sh) {
    /* Only register-argument range ops may replay their saved registers directly on resume.
     * Disjoint-buffer ops (6, 8, 21) must either snapshot bounded (root_pa, va) entries at first
     * preemption (0xfeU) or fall back to 0xffU full resync rather than re-reading guest DRAM later. */
    const uint32_t range_ops[] = {2U, 3U, 4U, 5U, 7U, 43U, 44U};
    for (size_t i = 0; i < sizeof(range_ops) / sizeof(range_ops[0]); i++) {
        assert(vphone_hv_is_range_sptm_op(range_ops[i]));
    }
    const uint32_t non_range_ops[] = {0U, 1U, 6U, 8U, 9U, 10U, 11U, 12U, 13U, 14U, 15U, 21U, 39U, 42U};
    for (size_t i = 0; i < sizeof(non_range_ops) / sizeof(non_range_ops[0]); i++) {
        assert(!vphone_hv_is_range_sptm_op(non_range_ops[i]));
    }

    uint64_t l1_a = k_dram_base + 0x080000ULL;
    uint64_t l1_b = k_dram_base + 0x084000ULL;
    uint64_t l2_shared = k_dram_base + 0x088000ULL;
    uint64_t l3_a = k_dram_base + 0x08c000ULL;
    uint64_t data_p = k_dram_base + 0x090000ULL;
    uint64_t va = (1ULL << 36) | (0x65dULL << 25) | (0x500ULL << 14);

    vphone_shadow_mark_shared_l2(l2_shared);
    write_guest_pte(ram, l1_a, 1U, l2_shared | 3ULL);
    write_guest_pte(ram, l1_b, 1U, l2_shared | 3ULL);
    write_guest_pte(ram, l2_shared, 0x65dU, l3_a | 3ULL);
    /* Start with AF=0 in guest L3 (matching the EL0 fast-fault entry state). */
    write_guest_pte(ram, l3_a, 0x500U, make_leaf_pte(data_p, 7U) & ~(1ULL << 10));

    vphone_hv_ap_cpu_t *cpu0 = &vphone_hv_g_cpu_ctxs[0];
    vphone_hv_ap_cpu_t *cpu1 = &vphone_hv_g_cpu_ctxs[1];
    memset(cpu0, 0, sizeof(*cpu0));
    memset(cpu1, 0, sizeof(*cpu1));
    cpu0->cpu_id = 0U;
    cpu0->shadow = sh;
    cpu0->asid_tlb_epoch = 1U;
    cpu0->asid_arena_gen = vphone_shadow_arena_gen(sh);
    cpu0->gxf.normal_sprr_perm_el0 = k_sprr0_rw;
    cpu0->gxf.normal_sprr_perm_el1 = k_sprr1;
    cpu0->gxf.guest_ttbr0_el1 = (0x17ULL << 48) | l1_a;
    cpu1->cpu_id = 1U;
    cpu1->shadow = sh;
    cpu1->asid_tlb_epoch = 1U;
    cpu1->asid_arena_gen = vphone_shadow_arena_gen(sh);
    cpu1->gxf.normal_sprr_perm_el0 = k_sprr0_rw;
    cpu1->gxf.normal_sprr_perm_el1 = k_sprr1;
    cpu1->gxf.guest_ttbr0_el1 = (0x18ULL << 48) | l1_b;

    bool tlbi = false;
    vphone_hv_t_cpu = cpu0;
    uint64_t sr_a = vphone_hv_sync_cpu_shadow_full(cpu0, l1_a, &tlbi);
    assert(sr_a != 0ULL);
    cpu0->gxf.active_shadow_guest_l1 = l1_a;
    cpu0->gxf.active_shadow_root_pa = sr_a;
    atomic_store(&vphone_hv_g_ap_active[0], 1);
    atomic_store(&vphone_hv_g_ap_active_l1[0], l1_a);

    vphone_hv_t_cpu = cpu1;
    uint64_t sr_b = vphone_hv_sync_cpu_shadow_full(cpu1, l1_b, &tlbi);
    assert(sr_b != 0ULL);
    cpu1->gxf.active_shadow_guest_l1 = l1_b;
    cpu1->gxf.active_shadow_root_pa = sr_b;
    atomic_store(&vphone_hv_g_ap_active[1], 1);
    atomic_store(&vphone_hv_g_ap_active_l1[1], l1_b);

    /* Shadow L3 PTE must initially reflect AF=0. */
    uint64_t pte_before = vphone_shadow_lookup_pte(sh, sr_a, va);
    assert((pte_before & 3ULL) == 3ULL);
    assert((pte_before & (1ULL << 10)) == 0ULL);

    /* SPTM finishes a preempted op=6 (UPDATE_DISJOINT) and sets AF=1 in guest RAM,
     * while the per-CPU disjoint buffer was overwritten; pop=0xffU runs on resume gexit. */
    write_guest_pte(ram, l3_a, 0x500U, make_leaf_pte(data_p, 7U));
    uint8_t tk = TLBI_NONE;
    uint64_t tva = 0ULL;
    vphone_shadow_bump_l3_dirty_gen();
    vphone_shadow_bump_shared_l2_gen();
    atomic_fetch_add_explicit(&vphone_hv_g_nested_full_seq, 1ULL, memory_order_release);
    vphone_hv_resync_active_roots_for_shootdown(sh, l1_b, true, &tk, &tva);
    vphone_hv_t_cpu = cpu0;
    vphone_hv_sync_cpu_shadow_incremental(cpu0, l1_a, &tk, &tva);

    uint64_t pte_after = vphone_shadow_lookup_pte(sh, cpu0->gxf.active_shadow_root_pa, va);
    assert((pte_after & 3ULL) == 3ULL);
    assert((pte_after & (1ULL << 10)) != 0ULL);
    assert(tk == TLBI_ALL_IS);

    atomic_store(&vphone_hv_g_ap_active[0], 0);
    atomic_store(&vphone_hv_g_ap_active[1], 0);
    atomic_store(&vphone_hv_g_ap_active_l1[0], 0ULL);
    atomic_store(&vphone_hv_g_ap_active_l1[1], 0ULL);
}

static void test_apply_published_range_nl3_overflow_bumps_shared_l2_gen(uint8_t *ram, vphone_shadow_t *sh) {
    uint64_t l1_holder = k_dram_base + 0x0a0000ULL;
    uint64_t l1_unshadowed = k_dram_base + 0x0a4000ULL;
    uint64_t l2_shared = k_dram_base + 0x0a8000ULL;
    uint64_t l3_target = k_dram_base + 0x0ac000ULL;
    uint64_t data_p1 = k_dram_base + 0x0b0000ULL;
    uint64_t data_p2 = k_dram_base + 0x0b4000ULL;
    uint64_t va = (2ULL << 36) | (1ULL << 14);

    vphone_shadow_mark_shared_l2(l2_shared);
    write_guest_pte(ram, l1_holder, 2U, l2_shared | 3ULL);
    write_guest_pte(ram, l1_unshadowed, 2U, l2_shared | 3ULL);
    write_guest_pte(ram, l2_shared, 0U, l3_target | 3ULL);
    write_guest_pte(ram, l3_target, 1U, make_leaf_pte(data_p1, 0U));

    /* Populate 65 (> SHADOW_MAX_VARS == 64) distinct SPRR variants of l3_target via l1_holder,
     * leaving l1_unshadowed with zero initialized L1 shadow variants (nl1 == 0). */
    uint64_t sr0 = 0ULL;
    uint64_t sprr0_0 = 0ULL;
    for (uint32_t k = 0; k < 65U; k++) {
        uint64_t sprr0 = 0ULL;
        for (uint32_t bit = 0; bit < 7U; bit++) {
            uint64_t nib = ((k >> bit) & 1U) ? 0x3ULL : 0x2ULL;
            sprr0 |= (nib << (bit * 4U));
        }
        bool tlbi = false;
        uint64_t sr = vphone_shadow_sync_full(sh, l1_holder, sprr0, 0ULL, &tlbi);
        assert(sr != 0ULL);
        if (k == 0U) {
            sr0 = sr;
            sprr0_0 = sprr0;
        }
    }

    assert((vphone_shadow_lookup_pte(sh, sr0, va) & 0x0000ffffffffc000ULL) == data_p1);

    /* Mutate guest L3 under the shared L2 and trigger the nl1 == 0, nl3 > SHADOW_MAX_VARS overflow. */
    write_guest_pte(ram, l3_target, 1U, make_leaf_pte(data_p2, 0U));
    uint64_t tlbis_before = 0ULL, tlbis_after = 0ULL;
    vphone_shadow_get_stats(sh, NULL, NULL, NULL, NULL, NULL, &tlbis_before, NULL);

    bool pub_tlbi = false;
    assert(!vphone_shadow_apply_published_range(sh, l1_unshadowed, va, 1U, 0ULL, ~0ULL, &pub_tlbi, NULL, NULL));
    assert(pub_tlbi);
    vphone_shadow_get_stats(sh, NULL, NULL, NULL, NULL, NULL, &tlbis_after, NULL);
    assert(tlbis_after == tlbis_before + 1ULL);

    /* If shared_l2_gen was bumped on overflow, full sync must descend into l2_shared and refresh
     * the shadow L3 PTE to data_p2 instead of skipping l2_shared as unchanged. */
    bool sync_tlbi = false;
    uint64_t sr0_after = vphone_shadow_sync_full(sh, l1_holder, sprr0_0, 0ULL, &sync_tlbi);
    assert(sr0_after == sr0);
    assert(sync_tlbi);
    assert((vphone_shadow_lookup_pte(sh, sr0_after, va) & 0x0000ffffffffc000ULL) == data_p2);
}

typedef struct {
    uint8_t *ram;
    vphone_shadow_t *sh;
    uint64_t l1_pa;
    uint64_t l3_pa;
    uint32_t tid;
} shadow_mt_arg_t;

static void *shadow_mt_worker(void *p) {
    shadow_mt_arg_t *a = (shadow_mt_arg_t *)p;
    uint64_t base_va = (uint64_t)a->tid * (32ULL << 20); /* disjoint 32 MiB L3 region per thread */
    uint64_t data_pa = k_dram_base + 0x280000ULL + (uint64_t)a->tid * VPHONE_PAGE_SZ;
    for (uint32_t iter = 0; iter < 500U; iter++) {
        uint32_t slot = iter & 15U;
        uint64_t va = base_va + (uint64_t)slot * VPHONE_PAGE_SZ;
        write_guest_pte(a->ram, a->l3_pa, slot, (iter & 1U) ? make_leaf_pte(data_pa, 7U) : 0ULL);
        bool tlbi = false;
        uint64_t agen = 0ULL;
        assert(vphone_shadow_apply_published_range(a->sh, a->l1_pa, va, 1U, ~0ULL, ~0ULL, &tlbi, NULL, &agen));
        assert(vphone_shadow_sync_va(a->sh, a->l1_pa, va, k_sprr0_rw, k_sprr1, &tlbi));
        uint64_t sr = vphone_shadow_sync_full_coherent(a->sh, a->l1_pa, k_sprr0_rw, k_sprr1,
                                                       1ULL, 1ULL, 1ULL, 1ULL, &tlbi);
        assert(sr != 0ULL);
        /* Exercise lock-free miss path of invalidate_pa concurrently with syncs. */
        (void)vphone_shadow_invalidate_pa(a->sh, k_dram_base + 0x3f0000ULL, NULL);
    }
    return NULL;
}

static void test_concurrent_shadow_sync_and_invalidate(uint8_t *ram, vphone_shadow_t *sh) {
    const uint32_t k_threads = 6U;
    uint64_t l1_p = k_dram_base + 0x200000ULL;
    uint64_t l2_p = k_dram_base + 0x204000ULL;
    write_guest_pte(ram, l1_p, 0U, l2_p | 3ULL);
    uint64_t l3_pas[6];
    for (uint32_t i = 0; i < k_threads; i++) {
        l3_pas[i] = k_dram_base + 0x208000ULL + (uint64_t)i * VPHONE_PAGE_SZ;
        write_guest_pte(ram, l2_p, i, l3_pas[i] | 3ULL);
        write_guest_pte(ram, l3_pas[i], 0U, make_leaf_pte(k_dram_base + 0x280000ULL, 7U));
    }
    bool tlbi = false;
    assert(vphone_shadow_sync_full_coherent(sh, l1_p, k_sprr0_rw, k_sprr1,
                                            1ULL, 1ULL, 1ULL, 1ULL, &tlbi) != 0ULL);

    pthread_t ths[6];
    shadow_mt_arg_t args[6];
    for (uint32_t i = 0; i < k_threads; i++) {
        args[i] = (shadow_mt_arg_t){ .ram = ram, .sh = sh, .l1_pa = l1_p, .l3_pa = l3_pas[i], .tid = i };
        assert(pthread_create(&ths[i], NULL, shadow_mt_worker, &args[i]) == 0);
    }
    for (uint32_t i = 0; i < k_threads; i++) assert(pthread_join(ths[i], NULL) == 0);
}


static void test_atomic_quiescent_tags_and_shared_unmapped_skip(uint8_t *ram, vphone_shadow_t *sh) {
    uint64_t l1_p = k_dram_base + 0x120000ULL;
    uint64_t l2_p = k_dram_base + 0x124000ULL;
    uint64_t l3_p = k_dram_base + 0x128000ULL;
    uint64_t data_p1 = k_dram_base + 0x12c000ULL;
    uint64_t data_p2 = k_dram_base + 0x130000ULL;
    uint64_t va = (3ULL << 36) | (2ULL << 14);

    write_guest_pte(ram, l1_p, 3U, l2_p | 3ULL);
    write_guest_pte(ram, l2_p, 0U, l3_p | 3ULL);
    write_guest_pte(ram, l3_p, 2U, make_leaf_pte(data_p1, 7U));

    vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[0];
    memset(cpu, 0, sizeof(*cpu));
    cpu->cpu_id = 0U;
    cpu->shadow = sh;
    cpu->gxf.normal_sprr_perm_el0 = k_sprr0_rw;
    cpu->gxf.normal_sprr_perm_el1 = k_sprr1;
    vphone_hv_t_cpu = cpu;

    uint64_t fs_before = 0ULL, fs_mid = 0ULL, fs_after = 0ULL;
    vphone_shadow_get_stats(sh, NULL, NULL, &fs_before, NULL, NULL, NULL, NULL);
    bool tlbi = false;
    uint64_t sr1 = vphone_hv_sync_cpu_shadow_full(cpu, l1_p, &tlbi);
    assert(sr1 != 0ULL);
    vphone_shadow_get_stats(sh, NULL, NULL, &fs_mid, NULL, NULL, NULL, NULL);
    assert(fs_mid == fs_before + 1ULL);

    write_guest_pte(ram, l3_p, 2U, make_leaf_pte(data_p2, 7U));
    uint64_t kl1 = 0ULL, tva = 0ULL;
    bool kb = false;
    uint8_t tk = TLBI_NONE;
    vphone_hv_publish_user_range(l1_p, va, 1U, l1_p, &kl1, &kb, &tk, &tva);

    uint64_t sr2 = vphone_hv_sync_cpu_shadow_full(cpu, l1_p, &tlbi);
    assert(sr2 == sr1);
    assert(!tlbi);
    vphone_shadow_get_stats(sh, NULL, NULL, &fs_after, NULL, NULL, NULL, NULL);
    assert(fs_after == fs_mid);
    assert((vphone_shadow_lookup_pte(sh, sr2, va) & 0x0000ffffffffc000ULL) == data_p2);

    uint64_t shared_l1 = k_dram_base + 0x134000ULL;
    uint64_t shared_l2 = k_dram_base + 0x138000ULL;
    uint64_t shared_l3 = k_dram_base + 0x13c000ULL;
    vphone_shadow_mark_shared_l2(shared_l2);
    write_guest_pte(ram, shared_l1, 5U, shared_l2 | 3ULL);
    write_guest_pte(ram, shared_l2, 0U, shared_l3 | 3ULL);
    write_guest_pte(ram, shared_l3, 0U, make_leaf_pte(data_p1, 7U));
    bool sh_tlbi = false;
    uint64_t span_start = (5ULL << 36) - VPHONE_PAGE_SZ;
    assert(vphone_shadow_apply_shared_range(sh, shared_l1, span_start, 2U, ~0ULL, ~0ULL, &sh_tlbi, NULL, NULL));

    /* Verify that non-quiescent pre-walk state (rp != rd) prevents stamping tag_valid,
     * and that pre-walk epochs are returned rather than post-walk epochs. */
    _Atomic uint_fast64_t fake_ep = 10ULL, fake_nf = 20ULL;
    _Atomic uint_fast64_t fake_rd = 4ULL, fake_rp = 5ULL, fake_sd = 1ULL, fake_sp = 1ULL;
    uint64_t out_ep = 0ULL, out_nf = 0ULL, out_rv = 0ULL, out_sv = 0ULL;
    write_guest_pte(ram, l3_p, 3U, make_leaf_pte(data_p1, 7U));
    uint64_t sr_nq = vphone_shadow_sync_full_coherent_atomic(
        sh, l1_p, k_sprr0_rw, k_sprr1, &fake_ep, &fake_nf,
        &fake_rd, &fake_rp, &fake_sd, &fake_sp,
        &out_ep, &out_nf, &out_rv, &out_sv, &tlbi);
    assert(sr_nq == sr1);
    assert(out_ep == 10ULL && out_nf == 20ULL);
    assert(out_rv == ~0ULL && out_sv == ~0ULL);
    /* Even after rp catches up to rd, the previous non-quiescent walk must not hit tag_valid. */
    atomic_store(&fake_rd, 5ULL);
    uint64_t fs_pre_recheck = 0ULL, fs_post_recheck = 0ULL;
    vphone_shadow_get_stats(sh, NULL, NULL, &fs_pre_recheck, NULL, NULL, NULL, NULL);
    uint64_t sr_q = vphone_shadow_sync_full_coherent_atomic(
        sh, l1_p, k_sprr0_rw, k_sprr1, &fake_ep, &fake_nf,
        &fake_rd, &fake_rp, &fake_sd, &fake_sp,
        &out_ep, &out_nf, &out_rv, &out_sv, &tlbi);
    assert(sr_q == sr1);
    vphone_shadow_get_stats(sh, NULL, NULL, &fs_post_recheck, NULL, NULL, NULL, NULL);
    assert(fs_post_recheck == fs_pre_recheck + 1ULL);
    assert(out_rv == 5ULL && out_sv == 1ULL);
}

static void test_op9_op10_above_4gb_dram(void) {
    /* Simulate an 8 GiB guest DRAM [0x80000000, 0x280000000) where SHARED_CACHE_BASE
     * (0x180000000) lies well inside valid DRAM. */
    const uint64_t big_dram_size = 8ULL * 1024ULL * 1024ULL * 1024ULL;
    uint8_t *big_ram = mmap(NULL, (size_t)big_dram_size, PROT_READ | PROT_WRITE,
                            MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(big_ram != MAP_FAILED);

    uint8_t *saved_ram = vphone_hv_g_ram;
    uint64_t saved_base = vphone_hv_g_dram_base;
    uint64_t saved_size = vphone_hv_g_dram_size;
    vphone_hv_ap_cpu_t *saved_cpu = vphone_hv_t_cpu;

    vphone_hv_g_ram = big_ram;
    vphone_hv_g_dram_base = k_dram_base;
    vphone_hv_g_dram_size = big_dram_size;
    vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[0];
    memset(cpu, 0, sizeof(*cpu));
    cpu->cpu_id = 0U;
    cpu->shadow = NULL;
    vphone_hv_t_cpu = cpu;

    const uint64_t sc_base = 0x180000000ULL;
    const uint64_t sc_npages = (0x300000000ULL - sc_base) / VPHONE_PAGE_SZ;
    const uint64_t shared_ttep = k_dram_base + 0x200000ULL;
    const uint64_t user_ttep = k_dram_base + 0x204000ULL;
    const uint64_t fake_l2_at_sc = k_dram_base + 0x208000ULL;
    const uint64_t real_shared_l2 = k_dram_base + 0x20c000ULL;

    /* Plant a valid-looking L1 table descriptor at physical 0x180000000 to catch any
     * accidental guest_l1_to_l2(x1=0x180000000, x2) walk during CONFIGURE_SHAREDREGION. */
    write_guest_pte(big_ram, sc_base, 0U, fake_l2_at_sc | 3ULL);
    atomic_store(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(shared_ttep)], 0U);
    atomic_store(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(sc_base)], 0U);

    uint64_t kick_l1s[16] = {0};
    uint32_t kick_cnt = 0U;
    bool kick_bcast = false;
    uint8_t tlbi_k = TLBI_NONE;
    uint64_t tlbi_va = 0ULL;

    /* 1. CONFIGURE_SHAREDREGION on both 26.x (op 9) and 27.1+ (op 10) with >4 GiB DRAM:
     *    shared_ttep (x0) must be marked nested, while physical 0x180000000 (x1 = vaddr)
     *    must NOT be marked nested and fake_l2_at_sc must NOT be marked shared_l2. */
    vphone_hv_sptm_handle_shared_or_nest_op(9U, shared_ttep, sc_base, sc_npages,
                                            kick_l1s, &kick_cnt, &kick_bcast, &tlbi_k, &tlbi_va);
    assert(atomic_load(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(shared_ttep)]) == 1U);
    assert(atomic_load(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(sc_base)]) == 0U);
    assert(!vphone_shadow_is_shared_l2(fake_l2_at_sc));

    atomic_store(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(shared_ttep)], 0U);
    kick_cnt = 0U; kick_bcast = false; tlbi_k = TLBI_NONE; tlbi_va = 0ULL;
    vphone_hv_sptm_handle_shared_or_nest_op(10U, shared_ttep, sc_base, sc_npages,
                                            kick_l1s, &kick_cnt, &kick_bcast, &tlbi_k, &tlbi_va);
    assert(atomic_load(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(shared_ttep)]) == 1U);
    assert(atomic_load(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(sc_base)]) == 0U);
    assert(!vphone_shadow_is_shared_l2(fake_l2_at_sc));

    /* 2. NEST_REGION on >4 GiB DRAM even when subord_ttep (x1) is allocated right at
     *    physical 0x180000000: x1 must be marked nested, user_ttep (x0) must stay non-nested,
     *    and the shared L2 referenced by x1 at vaddr=sc_base must be marked shared_l2. */
    uint32_t sc_i1 = (uint32_t)((sc_base >> 36) & 0x7ffULL);
    write_guest_pte(big_ram, sc_base, sc_i1, real_shared_l2 | 3ULL);
    atomic_store(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(user_ttep)], 0U);
    atomic_store(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(sc_base)], 0U);
    kick_cnt = 0U; kick_bcast = false; tlbi_k = TLBI_NONE; tlbi_va = 0ULL;

    vphone_hv_sptm_handle_shared_or_nest_op(10U, user_ttep, sc_base, sc_base,
                                            kick_l1s, &kick_cnt, &kick_bcast, &tlbi_k, &tlbi_va);
    assert(atomic_load(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(sc_base)]) == 1U);
    assert(atomic_load(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(user_ttep)]) == 0U);
    assert(vphone_shadow_is_shared_l2(real_shared_l2));

    munmap(big_ram, (size_t)big_dram_size);
    vphone_hv_g_ram = saved_ram;
    vphone_hv_g_dram_base = saved_base;
    vphone_hv_g_dram_size = saved_size;
    vphone_hv_t_cpu = saved_cpu;
}

static vphone_hv_ap_cpu_t *running_cpu(uint32_t id, vphone_shadow_t *sh, uint64_t l1) {
    vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[id];
    memset(cpu, 0, sizeof(*cpu));
    cpu->cpu_id = id;
    cpu->shadow = sh;
    cpu->asid_tlb_epoch = 1U;
    cpu->asid_arena_gen = vphone_shadow_arena_gen(sh);
    cpu->gxf.guest_ttbr0_el1 = (7ULL << 48) | l1;
    cpu->gxf.normal_sprr_perm_el0 = k_sprr0_rw;
    cpu->gxf.normal_sprr_perm_el1 = k_sprr1;
    return cpu;
}

/* CPU 0 takes a page away inside SPTM. Before it leaves, CPU 1 syncs the same root and carries the change
 * into the shadow. CPU 0 finds nothing left to change, and must still flush until CPU 1 has. */
static void test_change_carried_by_another_cpu_is_flushed(uint8_t *ram, vphone_shadow_t *sh) {
    vphone_hv_ap_cpu_t *saved_cpu = vphone_hv_t_cpu;
    uint64_t l1 = k_dram_base + 0x300000ULL, l2 = k_dram_base + 0x304000ULL, l3 = k_dram_base + 0x308000ULL;
    uint64_t data_p = k_dram_base + 0x30c000ULL, va = 2ULL * VPHONE_PAGE_SZ, va2 = 3ULL * VPHONE_PAGE_SZ;
    write_guest_pte(ram, l1, 0U, l2 | 3ULL);
    write_guest_pte(ram, l2, 0U, l3 | 3ULL);
    write_guest_pte(ram, l3, 2U, make_leaf_pte(data_p, 7U));
    write_guest_pte(ram, l3, 3U, make_leaf_pte(data_p, 7U));

    vphone_hv_ap_cpu_t *cpu0 = running_cpu(0U, sh, l1), *cpu1 = running_cpu(1U, sh, l1);
    bool ft = false;
    vphone_hv_t_cpu = cpu0;
    assert(vphone_hv_sync_cpu_shadow_full(cpu0, l1, &ft) != 0ULL);
    vphone_hv_t_cpu = cpu1;
    assert(vphone_hv_sync_cpu_shadow_full(cpu1, l1, &ft) != 0ULL);
    vphone_hv_tlbi_settle(0U);
    vphone_hv_tlbi_settle(1U);

    write_guest_pte(ram, l3, 2U, 0ULL);
    vphone_shadow_bump_l3_dirty_gen();
    atomic_fetch_add(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(l1)], 1ULL);
    ft = false;
    assert(vphone_hv_sync_cpu_shadow_full(cpu1, l1, &ft) != 0ULL);
    assert(ft);

    vphone_hv_t_cpu = cpu0;
    uint64_t kl1 = 0ULL, tva = 0ULL;
    bool kb = false;
    uint8_t tk = TLBI_NONE;
    vphone_hv_publish_user_range(l1, va, 1U, l1, &kl1, &kb, &tk, &tva);
    assert(tk == TLBI_NONE);
    vphone_hv_tlbi_merge_owed_by_peers(0U, &tk, &tva);
    assert(tk == TLBI_ALL_IS);

    /* Once CPU 1 has flushed, nobody else has to. */
    vphone_hv_tlbi_settle(1U);
    tk = TLBI_NONE;
    vphone_hv_tlbi_merge_owed_by_peers(0U, &tk, &tva);
    assert(tk == TLBI_NONE);

    /* One page stays one page, and a CPU does not repeat what it owes itself. */
    write_guest_pte(ram, l3, 3U, 0ULL);
    vphone_hv_t_cpu = cpu1;
    tk = TLBI_NONE; tva = 0ULL;
    vphone_hv_publish_user_range(l1, va2, 1U, l1, &kl1, &kb, &tk, &tva);
    assert(tk == TLBI_VAA_IS && tva == va2);
    tk = TLBI_NONE; tva = 0ULL;
    vphone_hv_tlbi_merge_owed_by_peers(1U, &tk, &tva);
    assert(tk == TLBI_NONE);
    vphone_hv_tlbi_merge_owed_by_peers(0U, &tk, &tva);
    assert(tk == TLBI_VAA_IS && tva == va2);
    vphone_hv_tlbi_settle(1U);
    vphone_hv_t_cpu = saved_cpu;
}

/* Uses up one bank of shadow pages, so that the other one takes over. */
static void switch_shadow_bank(vphone_shadow_t *sh) {
    uint64_t gen = vphone_shadow_arena_gen(sh);
    for (uint64_t perms = 0; perms < 0x10000ULL && vphone_shadow_arena_gen(sh) == gen; perms++)
        for (uint64_t root = 0; root < k_dram_size && vphone_shadow_arena_gen(sh) == gen; root += VPHONE_PAGE_SZ)
            (void)vphone_shadow_sync_full(sh, k_dram_base + root, (k_sprr0_rw & ~0xffffULL) | perms, k_sprr1, NULL);
    assert(vphone_shadow_arena_gen(sh) != gen);
}

/* An entry of the VA ring from before a bank switch says nothing about the new bank, so the CPU looks for
 * itself. A change that it finds there has not been flushed by anybody, so it flushes for every CPU. */
static void test_change_found_by_draining_is_flushed_everywhere(uint8_t *ram, vphone_shadow_t *sh) {
    vphone_hv_ap_cpu_t *saved_cpu = vphone_hv_t_cpu;
    uint64_t l1 = k_dram_base + 0x340000ULL, l2 = k_dram_base + 0x344000ULL, l3 = k_dram_base + 0x348000ULL;
    uint64_t data_p = k_dram_base + 0x34c000ULL, va = 2ULL * VPHONE_PAGE_SZ;
    write_guest_pte(ram, l1, 0U, l2 | 3ULL);
    write_guest_pte(ram, l2, 0U, l3 | 3ULL);
    write_guest_pte(ram, l3, 2U, make_leaf_pte(data_p, 7U));

    vphone_hv_ap_cpu_t *cpu0 = running_cpu(0U, sh, l1), *cpu1 = running_cpu(1U, sh, l1);
    vphone_hv_t_cpu = cpu1;
    uint64_t from = atomic_load(&vphone_hv_g_va_seq), kl1 = 0ULL, tva = 0ULL;
    bool kb = false, ft = false;
    uint8_t tk = TLBI_NONE;
    assert(vphone_hv_sync_cpu_shadow_full(cpu1, l1, &ft) != 0ULL);
    vphone_hv_publish_user_range(l1, va, 1U, l1, &kl1, &kb, &tk, &tva);
    uint64_t to = atomic_load(&vphone_hv_g_va_seq);
    assert(to == from + 1ULL);

    switch_shadow_bank(sh);
    vphone_hv_t_cpu = cpu0;
    assert(vphone_hv_sync_cpu_shadow_full(cpu0, l1, &ft) != 0ULL);

    /* Nothing new: nothing to flush. */
    tk = TLBI_NONE; tva = 0ULL;
    assert(vphone_hv_drain_va_ring_for_root(cpu0, l1, from, to, &tk, &tva));
    assert(tk == TLBI_NONE);

    write_guest_pte(ram, l3, 2U, 0ULL);
    assert(vphone_hv_drain_va_ring_for_root(cpu0, l1, from, to, &tk, &tva));
    assert(tk == TLBI_VAA_IS && tva == va);
    vphone_hv_tlbi_settle(0U);
    vphone_hv_tlbi_settle(1U);
    vphone_hv_t_cpu = saved_cpu;
}

/* Whether a flush of `kind` (for one page: `flushed`) drops the translation of `va` in the running address space. */
static bool flush_covers(uint8_t kind, uint64_t flushed, uint64_t va, bool shared) {
    return kind == TLBI_ALL_IS || (kind == TLBI_ASID_IS && !shared) || (kind == TLBI_VAA_IS && flushed == va);
}

/* A table that leaves the shadow takes all its pages along, not only the one that the CPU was looking for.
 * CPU 0 is in a call that took `page` away when CPU 1 carries the removal of the whole table and stops before
 * its flush: with a call for the table, with a call for another page of it, or by draining the ring. No second
 * CPU is needed when one call names both pages (SAME_CALL). */
static void test_removed_table_owes_all_its_pages(uint8_t *ram, vphone_shadow_t *sh) {
    vphone_hv_ap_cpu_t *saved_cpu = vphone_hv_t_cpu;
    uint64_t l1 = k_dram_base + 0x360000ULL, l2 = k_dram_base + 0x364000ULL, l3 = k_dram_base + 0x368000ULL;
    uint64_t data_p = k_dram_base + 0x36c000ULL, page = 5ULL * VPHONE_PAGE_SZ, other = 9ULL * VPHONE_PAGE_SZ;
    write_guest_pte(ram, l1, 0U, l2 | 3ULL);
    vphone_hv_ap_cpu_t *cpu0 = running_cpu(0U, sh, l1), *cpu1 = running_cpu(1U, sh, l1);
    enum { TABLE_CALL, PAGE_CALL, DRAIN, SAME_CALL, NWAYS };
    uint32_t missed = 0U;

    for (uint32_t shared = 0U; shared < 2U; shared++) {
        atomic_store(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(l1)], (uint_fast8_t)shared);
        for (uint32_t way = TABLE_CALL; way < NWAYS; way++) {
            write_guest_pte(ram, l2, 0U, l3 | 3ULL);
            write_guest_pte(ram, l3, 5U, make_leaf_pte(data_p, 7U));
            write_guest_pte(ram, l3, 9U, make_leaf_pte(data_p, 7U));
            bool ft = false, kb = false;
            uint64_t kl1 = 0ULL, tva = 0ULL, from = atomic_load(&vphone_hv_g_va_seq);
            uint8_t tk = TLBI_NONE;
            vphone_hv_t_cpu = cpu1;
            if (way == DRAIN) {
                vphone_hv_publish_user_range(l1, other, 1U, l1, &kl1, &kb, &tk, &tva);
                switch_shadow_bank(sh);
            }
            vphone_shadow_bump_l3_dirty_gen();
            vphone_shadow_bump_shared_l2_gen();
            atomic_fetch_add(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(l1)], 1ULL);
            assert(vphone_hv_sync_cpu_shadow_full(cpu1, l1, &ft) != 0ULL);
            vphone_hv_t_cpu = cpu0;
            uint64_t root = vphone_hv_sync_cpu_shadow_full(cpu0, l1, &ft);
            assert((vphone_shadow_lookup_pte(sh, root, page) & 3ULL) == 3ULL && (vphone_shadow_lookup_pte(sh, root, other) & 3ULL) == 3ULL);
            vphone_hv_tlbi_settle(0U);
            vphone_hv_tlbi_settle(1U);

            write_guest_pte(ram, l3, 5U, 0ULL);
            write_guest_pte(ram, l2, 0U, 0ULL);
            vphone_hv_t_cpu = way == SAME_CALL ? cpu0 : cpu1;
            tk = TLBI_NONE; tva = 0ULL;
            if (way == DRAIN)
                assert(vphone_hv_drain_va_ring_for_root(cpu1, l1, from, from + 1ULL, &tk, &tva));
            else
                vphone_hv_publish_user_range(l1, way == TABLE_CALL ? 0ULL : other,
                                             1U | (way == TABLE_CALL ? VPHONE_VA_RING_TABLE_OP : 0U), l1, &kl1, &kb, &tk, &tva);
            /* What this CPU flushes before its debt is settled. */
            uint8_t peer_tk = tk;
            uint64_t peer_tva = tva;

            /* CPU 0 finds nothing left to change for its page, and its flush has to cover it all the same. */
            vphone_hv_t_cpu = cpu0;
            if (way != SAME_CALL) { tk = TLBI_NONE; tva = 0ULL; }
            vphone_hv_publish_user_range(l1, page, 1U, l1, &kl1, &kb, &tk, &tva);
            vphone_hv_tlbi_merge_owed_by_peers(0U, &tk, &tva);
            bool own_ok = flush_covers(tk, tva, page, shared != 0U);
            bool peer_ok = way == TABLE_CALL ? flush_covers(peer_tk, peer_tva, page, shared != 0U) : peer_tk == TLBI_ALL_IS;
            if (!own_ok || !peer_ok)
                printf("shared %u way %u: the call flushes %u (%s), the peer %u (%s)\n", shared, way, tk,
                       own_ok ? "covers the page" : "MISSES IT", peer_tk, peer_ok ? "covers the page" : "MISSES IT");
            missed += !own_ok + !peer_ok;
            vphone_hv_tlbi_settle(0U);
            vphone_hv_tlbi_settle(1U);
        }
    }
    atomic_store(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(l1)], 0U);
    vphone_hv_t_cpu = saved_cpu;
    assert(missed == 0U);
}

/* Three pages go away in one range, with their table in place. The flush has to cover all three: for the CPU that
 * made the call, for one that finds the change by draining the ring before anybody else did (FOUND), and for one
 * that drains an entry another CPU has already carried and only drops its own old translations (CARRIED). */
static void test_range_flushes_all_its_pages(uint8_t *ram, vphone_shadow_t *sh) {
    vphone_hv_ap_cpu_t *saved_cpu = vphone_hv_t_cpu;
    uint64_t l1 = k_dram_base + 0x370000ULL, l2 = k_dram_base + 0x374000ULL, l3 = k_dram_base + 0x378000ULL;
    uint64_t data_p = k_dram_base + 0x37c000ULL, first = 5ULL * VPHONE_PAGE_SZ;
    write_guest_pte(ram, l1, 0U, l2 | 3ULL);
    write_guest_pte(ram, l2, 0U, l3 | 3ULL);
    vphone_hv_ap_cpu_t *cpu0 = running_cpu(0U, sh, l1), *cpu1 = running_cpu(1U, sh, l1);
    enum { CALL, FOUND, CARRIED, NWAYS };
    uint32_t missed = 0U;

    for (uint32_t shared = 0U; shared < 2U; shared++) {
        atomic_store(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(l1)], (uint_fast8_t)shared);
        for (uint32_t way = CALL; way < NWAYS; way++) {
            for (uint32_t i = 5U; i < 8U; i++) write_guest_pte(ram, l3, i, make_leaf_pte(data_p, 7U));
            bool ft = false, kb = false;
            uint64_t kl1 = 0ULL, tva = 0ULL, from = atomic_load(&vphone_hv_g_va_seq);
            uint8_t tk = TLBI_NONE;
            vphone_hv_t_cpu = cpu1;
            if (way == FOUND) {
                vphone_hv_publish_user_range(l1, first, 3U, l1, &kl1, &kb, &tk, &tva);
                switch_shadow_bank(sh);
            }
            vphone_shadow_bump_l3_dirty_gen();
            vphone_shadow_bump_shared_l2_gen();
            atomic_fetch_add(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(l1)], 1ULL);
            assert(vphone_hv_sync_cpu_shadow_full(cpu1, l1, &ft) != 0ULL);
            vphone_hv_t_cpu = cpu0;
            uint64_t root = vphone_hv_sync_cpu_shadow_full(cpu0, l1, &ft);
            for (uint64_t i = 0ULL; i < 3ULL; i++) assert((vphone_shadow_lookup_pte(sh, root, first + i * VPHONE_PAGE_SZ) & 3ULL) == 3ULL);
            vphone_hv_tlbi_settle(0U);
            vphone_hv_tlbi_settle(1U);

            for (uint32_t i = 5U; i < 8U; i++) write_guest_pte(ram, l3, i, 0ULL);
            if (way == CARRIED) {
                from = atomic_load(&vphone_hv_g_va_seq);
                vphone_hv_t_cpu = cpu1;
                vphone_hv_publish_user_range(l1, first, 3U, l1, &kl1, &kb, &tk, &tva);
                vphone_hv_t_cpu = cpu0;
            }
            tk = TLBI_NONE; tva = 0ULL;
            if (way == CALL)
                vphone_hv_publish_user_range(l1, first, 3U, l1, &kl1, &kb, &tk, &tva);
            else
                assert(vphone_hv_drain_va_ring_for_root(cpu0, l1, from, from + 1ULL, &tk, &tva));
            bool own_only = way == CARRIED && (tk == TLBI_ALL || (tk == TLBI_ASID && shared == 0U));
            for (uint64_t i = 0ULL; i < 3ULL; i++) {
                if (own_only || flush_covers(tk, tva, first + i * VPHONE_PAGE_SZ, shared != 0U)) continue;
                printf("shared %u way %u: the flush %u misses page %llu of the range\n", shared, way, tk, i);
                missed++;
            }
            vphone_hv_tlbi_settle(0U);
            vphone_hv_tlbi_settle(1U);
        }
    }
    atomic_store(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(l1)], 0U);
    vphone_hv_t_cpu = saved_cpu;
    assert(missed == 0U);
}

/* One call changes two shadow tables: those of two permission variants for one page, or those of two pages on both
 * sides of a table border. */
typedef struct {
    vphone_shadow_t *sh;
    uint64_t l1, first;
    uint32_t npages;
    uint64_t roots[2];
} two_tables_t;

static two_tables_t g_two;
static uint64_t g_refilled;

static void two_tables_map(uint8_t *ram, bool mapped) {
    uint64_t l3 = g_two.l1 + 0x8000ULL, data_p = g_two.l1 + 0x10000ULL;
    for (uint32_t i = 0U; i < g_two.npages; i++) {
        uint32_t idx = (uint32_t)(g_two.first / VPHONE_PAGE_SZ) + i;
        write_guest_pte(ram, l3 + (uint64_t)(idx >> 11) * VPHONE_PAGE_SZ, idx & 2047U, mapped ? make_leaf_pte(data_p, 7U) : 0ULL);
    }
}

/* CPUs 0 to 2 run with one permission set, CPU 3 with another if `variants`. All pages are mapped and no flush is owed. */
static void two_tables_setup(uint8_t *ram, vphone_shadow_t *sh, uint64_t l1, bool variants) {
    g_two = (two_tables_t){ .sh = sh, .l1 = l1, .first = 2047ULL * VPHONE_PAGE_SZ, .npages = variants ? 1U : 2U };
    write_guest_pte(ram, l1, 0U, (l1 + 0x4000ULL) | 3ULL);
    write_guest_pte(ram, l1 + 0x4000ULL, 0U, (l1 + 0x8000ULL) | 3ULL);
    write_guest_pte(ram, l1 + 0x4000ULL, 1U, (l1 + 0xc000ULL) | 3ULL);
    two_tables_map(ram, true);
    for (uint32_t i = 0U; i < 4U; i++) {
        vphone_hv_ap_cpu_t *cpu = running_cpu(i, sh, l1);
        if (variants && i == 3U) cpu->gxf.normal_sprr_perm_el0 = k_sprr0_ro;
        bool ft = false;
        vphone_hv_t_cpu = cpu;
        uint64_t root = vphone_hv_sync_cpu_shadow_full(cpu, l1, &ft);
        assert(root != 0ULL);
        if (i == 0U || i == 3U) g_two.roots[i / 3U] = root;
    }
    assert((g_two.roots[0] != g_two.roots[1]) == variants);
    for (uint32_t i = 0U; i < 4U; i++) vphone_hv_tlbi_settle(i);
}

/* Any valid entry that is left in the shadow for the pages. */
static uint64_t two_tables_walk(void) {
    for (uint32_t r = 0U; r < 2U; r++) {
        for (uint32_t i = 0U; i < g_two.npages; i++) {
            uint64_t pte = vphone_shadow_lookup_pte(g_two.sh, g_two.roots[r], g_two.first + (uint64_t)i * VPHONE_PAGE_SZ);
            if (pte & 1ULL) return pte;
        }
    }
    return 0ULL;
}

static uint8_t two_tables_publish(uint64_t *tva) {
    uint64_t kl1 = 0ULL;
    bool kb = false;
    uint8_t tk = TLBI_NONE;
    *tva = 0ULL;
    vphone_hv_publish_user_range(g_two.l1, g_two.first, g_two.npages, g_two.l1, &kl1, &kb, &tk, tva);
    return tk;
}

/* CPU 2 returns from a call, takes the debt over and is done with the flush. Then CPU 3 uses a page again and
 * walks to the table that CPU 1 has not changed yet. */
static void peer_flushes_and_page_is_used(void) {
    uint8_t tk = TLBI_NONE;
    uint64_t tva = 0ULL;
    vphone_hv_tlbi_merge_owed_by_peers(2U, &tk, &tva);
    assert(tk != TLBI_NONE);
    g_refilled = two_tables_walk();
    vphone_hv_tlbi_settle(2U);
}

/* CPU 0 takes the pages away inside SPTM and CPU 1 carries that into the shadow. The debt of the first table may be
 * flushed and settled before the second table changes. CPU 0 then finds nothing left to change and must still flush. */
static void test_each_changed_table_owes_its_own_flush(uint8_t *ram, vphone_shadow_t *sh) {
    vphone_hv_ap_cpu_t *saved_cpu = vphone_hv_t_cpu;
    uint32_t missed = 0U;
    for (uint32_t variants = 0U; variants < 2U; variants++) {
        two_tables_setup(ram, sh, k_dram_base + 0x140000ULL + variants * 0x20000ULL, variants != 0U);
        two_tables_map(ram, false);
        g_refilled = 0ULL;
        uint64_t tva = 0ULL;
        vphone_hv_t_cpu = &vphone_hv_g_cpu_ctxs[1];
        atomic_store(&g_after_note, peer_flushes_and_page_is_used);
        assert(two_tables_publish(&tva) != TLBI_NONE);
        assert(atomic_load(&g_after_note) == NULL);
        assert((g_refilled & 1ULL) != 0ULL && two_tables_walk() == 0ULL);

        vphone_hv_t_cpu = &vphone_hv_g_cpu_ctxs[0];
        uint8_t tk = two_tables_publish(&tva);
        vphone_hv_tlbi_merge_owed_by_peers(0U, &tk, &tva);
        for (uint32_t i = 0U; i < g_two.npages; i++) {
            if (flush_covers(tk, tva, g_two.first + (uint64_t)i * VPHONE_PAGE_SZ, true)) continue;
            printf("%s: the flush %u misses page %u, whose old entry is in a TLB again\n",
                   variants ? "one page, two variants" : "two pages, two tables", tk, i);
            missed++;
        }

        /* Once CPU 1 has flushed, nobody has to do it again. */
        vphone_hv_tlbi_settle(1U);
        tk = TLBI_NONE;
        vphone_hv_tlbi_merge_owed_by_peers(0U, &tk, &tva);
        assert(tk == TLBI_NONE);
        vphone_hv_tlbi_settle(0U);
    }
    vphone_hv_t_cpu = saved_cpu;
    assert(missed == 0U);
}

/* The same CPUs as threads, in whatever order they come. One lock stands for what a flush guarantees: a walk has
 * filled the TLB before the flush and is dropped, or starts after it. */
static os_unfair_lock g_tlb_lock = OS_UNFAIR_LOCK_INIT;
static uint64_t g_tlb;
static _Atomic uint32_t g_round, g_carried;
static _Atomic bool g_stop;

static void tlb_flush(void) {
    os_unfair_lock_lock(&g_tlb_lock);
    g_tlb = 0ULL;
    os_unfair_lock_unlock(&g_tlb_lock);
}

static uint64_t tlb_use(bool walk) {
    os_unfair_lock_lock(&g_tlb_lock);
    if (walk && !g_tlb) g_tlb = two_tables_walk();
    uint64_t pte = g_tlb;
    os_unfair_lock_unlock(&g_tlb_lock);
    return pte;
}

static void *carry_changes(void *arg) {
    (void)arg;
    vphone_hv_t_cpu = &vphone_hv_g_cpu_ctxs[1];
    for (uint32_t done = 0U;;) {
        uint32_t round = atomic_load(&g_round);
        if (round == done) {
            if (atomic_load(&g_stop)) return NULL;
            continue;
        }
        uint64_t tva = 0ULL;
        (void)two_tables_publish(&tva);
        for (uint32_t i = 0U; i < 200U; i++) __asm__ volatile("isb"); /* The way to its own flush. */
        tlb_flush();
        vphone_hv_tlbi_settle(1U);
        done = round;
        atomic_store(&g_carried, done);
    }
}

static void *take_debts_over(void *arg) {
    (void)arg;
    vphone_hv_t_cpu = &vphone_hv_g_cpu_ctxs[2];
    while (!atomic_load(&g_stop)) {
        uint8_t tk = TLBI_NONE;
        uint64_t tva = 0ULL;
        vphone_hv_tlbi_merge_owed_by_peers(2U, &tk, &tva);
        if (tk == TLBI_NONE) continue;
        tlb_flush();
        (void)tlb_use(true);
        vphone_hv_tlbi_settle(2U);
    }
    return NULL;
}

static void test_changed_tables_and_flushes_race(uint8_t *ram, vphone_shadow_t *sh) {
    vphone_hv_ap_cpu_t *saved_cpu = vphone_hv_t_cpu;
    two_tables_setup(ram, sh, k_dram_base + 0x180000ULL, true);
    pthread_t carrier, taker;
    assert(pthread_create(&carrier, NULL, carry_changes, NULL) == 0);
    assert(pthread_create(&taker, NULL, take_debts_over, NULL) == 0);
    vphone_hv_t_cpu = &vphone_hv_g_cpu_ctxs[0];
    uint32_t lost = 0U, rounds = 0U;
    uint64_t end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 2000000000ULL;
    while (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < end) {
        uint64_t tva = 0ULL;
        two_tables_map(ram, true);
        (void)two_tables_publish(&tva);
        (void)tlb_use(true);
        two_tables_map(ram, false);
        atomic_store(&g_round, ++rounds);
        while (two_tables_walk() != 0ULL) {}
        uint8_t tk = two_tables_publish(&tva);
        vphone_hv_tlbi_merge_owed_by_peers(0U, &tk, &tva);
        if (tk == TLBI_NONE && tlb_use(false) != 0ULL) lost++;
        if (tk != TLBI_NONE) tlb_flush();
        vphone_hv_tlbi_settle(0U);
        while (atomic_load(&g_carried) != rounds) {}
    }
    atomic_store(&g_stop, true);
    assert(pthread_join(carrier, NULL) == 0 && pthread_join(taker, NULL) == 0);
    vphone_hv_t_cpu = saved_cpu;
    if (lost) printf("%u of %u calls returned while an old entry was still in a TLB\n", lost, rounds);
    assert(rounds > 0U && lost == 0U);
}

/* XNU's calls to give a process its own tables for part of the shared region. Launching an app makes hundreds of them. */
static void test_unnest_syncs_its_range(uint8_t *ram, vphone_shadow_t *sh) {
    vphone_hv_ap_cpu_t *saved_cpu = vphone_hv_t_cpu;
    const uint64_t at = k_dram_base + 0x380000ULL, pg = VPHONE_PAGE_SZ;
    const uint64_t proc = at, proc_l2 = at + pg, own_l3 = at + 2U * pg, other = at + 3U * pg, other_l2 = at + 4U * pg;
    const uint64_t region = at + 5U * pg, region_l2 = at + 6U * pg, l3a = at + 7U * pg, l3b = at + 8U * pg;
    const uint64_t data = at + 9U * pg, copy = at + 10U * pg, ng = 1ULL << 11;
    const uint64_t va = 0x180000000ULL, va_b = va + (32ULL << 20);
    const uint32_t slot = (uint32_t)(va >> 25) & 2047U;

    const uint64_t l1s[3] = {proc, other, region}, l2s[3] = {proc_l2, other_l2, region_l2};
    for (uint32_t i = 0; i < 3U; i++) {
        write_guest_pte(ram, l1s[i], 0U, l2s[i] | 3ULL);
        write_guest_pte(ram, l2s[i], slot, l3a | 3ULL);
        write_guest_pte(ram, l2s[i], slot + 1U, l3b | 3ULL);
    }
    for (uint32_t i = 0; i < 2048U; i += 5U) {
        write_guest_pte(ram, l3a, i, make_leaf_pte(data, 7U));
        write_guest_pte(ram, l3b, i, make_leaf_pte(data, 7U));
    }
    atomic_store(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(proc)], 0U);
    atomic_store(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(other)], 0U);
    atomic_store(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(region)], 1U);
    vphone_hv_ap_cpu_t *cpu0 = running_cpu(0U, sh, proc), *cpu1 = running_cpu(1U, sh, other);
    bool ft = false;
    vphone_hv_t_cpu = cpu1;
    assert(vphone_hv_sync_cpu_shadow_full(cpu1, other, &ft) != 0ULL);
    vphone_hv_t_cpu = cpu0;
    assert(vphone_hv_sync_cpu_shadow_full(cpu0, proc, &ft) != 0ULL);

    /* The call: the process gets a table of its own, one of its pages differs, and the region's pages become non-global. */
    for (uint32_t i = 0; i < 2048U; i += 5U) {
        write_guest_pte(ram, own_l3, i, make_leaf_pte(i == 10U ? copy : data, 7U) | ng);
        write_guest_pte(ram, l3a, i, make_leaf_pte(data, 7U) | ng);
    }
    write_guest_pte(ram, proc_l2, slot, own_l3 | 3ULL);

    cpu0->pending_x0 = proc; cpu0->pending_x1 = region; cpu0->pending_x2 = va; cpu0->pending_x3 = 2048ULL;
    assert(vphone_hv_unnest_is_ranged(cpu0));
    uint64_t l3_gen_seq = atomic_load(&vphone_hv_g_nested_full_seq), epoch = atomic_load(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(proc)]);
    uint64_t kl[16] = {0}, tva = 0ULL;
    uint32_t nkl = 0U;
    bool kb = false;
    uint8_t tk = TLBI_NONE;
    vphone_hv_sptm_publish_unnest(cpu0, proc, kl, &nkl, &kb, &tk, &tva);
    assert(kb && tk == TLBI_ALL_IS);
    /* No other process loses what it has cached. */
    assert(atomic_load(&vphone_hv_g_nested_full_seq) == l3_gen_seq);
    assert(atomic_load(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(proc)]) == epoch);

    /* The other CPU, which runs another process, catches up when it is kicked. */
    uint8_t k1 = TLBI_NONE;
    uint64_t v1 = 0ULL;
    vphone_hv_t_cpu = cpu1;
    vphone_hv_sync_cpu_shadow_incremental(cpu1, other, &k1, &v1);

    /* A walk of every table afterwards finds nothing left to change, in either process. */
    uint64_t root0 = cpu0->gxf.active_shadow_root_pa, root1 = cpu1->gxf.active_shadow_root_pa, seen[2][2][2048];
    assert(root0 != 0ULL && root1 != 0ULL);
    for (uint32_t i = 0; i < 2048U; i++) {
        for (uint32_t b = 0; b < 2U; b++) {
            seen[0][b][i] = vphone_shadow_lookup_pte(sh, root0, (b ? va_b : va) + i * pg);
            seen[1][b][i] = vphone_shadow_lookup_pte(sh, root1, (b ? va_b : va) + i * pg);
        }
    }
    assert((seen[0][0][10] & ng) != 0ULL && (seen[1][0][10] & ng) != 0ULL);
    assert((seen[0][0][10] & 0x0000ffffffffc000ULL) != (seen[1][0][10] & 0x0000ffffffffc000ULL));
    assert((seen[0][1][10] & 3ULL) == 3ULL && (seen[0][1][10] & ng) == 0ULL);
    vphone_shadow_bump_l3_dirty_gen();
    vphone_shadow_bump_shared_l2_gen();
    atomic_fetch_add(&vphone_hv_g_nested_full_seq, 1ULL);
    vphone_hv_t_cpu = cpu0;
    root0 = vphone_hv_sync_cpu_shadow_full(cpu0, proc, &ft);
    vphone_hv_t_cpu = cpu1;
    root1 = vphone_hv_sync_cpu_shadow_full(cpu1, other, &ft);
    for (uint32_t i = 0; i < 2048U; i++) {
        for (uint32_t b = 0; b < 2U; b++) {
            assert(vphone_shadow_lookup_pte(sh, root0, (b ? va_b : va) + i * pg) == seen[0][b][i]);
            assert(vphone_shadow_lookup_pte(sh, root1, (b ? va_b : va) + i * pg) == seen[1][b][i]);
        }
    }

    /* Arguments that XNU does not give are not taken as a range. */
    cpu0->pending_x3 = 0ULL; assert(!vphone_hv_unnest_is_ranged(cpu0));
    cpu0->pending_x3 = 8193ULL; assert(!vphone_hv_unnest_is_ranged(cpu0));
    cpu0->pending_x3 = 2048ULL; cpu0->pending_x2 = va + 1ULL; assert(!vphone_hv_unnest_is_ranged(cpu0));
    cpu0->pending_x2 = va - pg; assert(!vphone_hv_unnest_is_ranged(cpu0));
    cpu0->pending_x2 = va; cpu0->pending_x1 = other; assert(!vphone_hv_unnest_is_ranged(cpu0));
    cpu0->pending_x1 = 0ULL; assert(!vphone_hv_unnest_is_ranged(cpu0));

    atomic_store(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(region)], 0U);
    vphone_hv_tlbi_settle(0U);
    vphone_hv_tlbi_settle(1U);
    vphone_hv_t_cpu = saved_cpu;
}

/* A call that was interrupted and has run on is handled as the call it was, not with a walk of every table. */
static void test_resumed_calls_are_replayed(void) {
    vphone_hv_trap_reset();
    vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[0];
    memset(cpu, 0, sizeof(*cpu));
    const uint64_t tid = 0xfffffe1000012340ULL, vbar = 0xfffffe0008d18000ULL, back = 0xfffffe0009001234ULL, resume = 0x0500000000000000ULL;
    const uint64_t a0 = k_dram_base + 0x4000ULL, a1 = k_dram_base + 0x8000ULL, a2 = 0x182000000ULL, a3 = 2048ULL;
    cpu->gxf.el1_saved[1] = vbar;
    static const uint64_t ops[] = {1ULL, 9ULL, 10ULL, 11ULL, 12ULL, 14ULL, 15ULL, 39ULL};
    for (uint32_t i = 0; i < sizeof(ops) / sizeof(ops[0]); i++) {
        for (uint32_t stored = 0; stored < 2U; stored++) {
            cpu->pending_x3 = a3;
            vphone_hv_sptm_on_genter(cpu, 0U, back, tid, ops[i], a0, a1, a2);
            assert(vphone_hv_sptm_on_gexit(cpu, tid, vbar + 0x280ULL) == ops[i]);
            if (stored) {
                size_t sz = vphone_hv_trap_save_ext(NULL, 0);
                void *snap = malloc(sz);
                assert(snap != NULL && vphone_hv_trap_save_ext(snap, sz) == sz);
                vphone_hv_trap_reset();
                assert(vphone_hv_trap_load_ext(snap, sz) == 0);
                free(snap);
            }
            cpu->pending_x0 = cpu->pending_x1 = cpu->pending_x2 = cpu->pending_x3 = cpu->pending_x16 = 0xdeadULL;
            vphone_hv_sptm_on_genter(cpu, 0U, back + 0x100ULL, tid, resume, 0ULL, 0ULL, 0ULL);
            uint32_t pop = vphone_hv_sptm_on_gexit(cpu, tid, back);
            assert(pop == 0xffU && vphone_hv_sptm_take_replay(cpu, pop) == ops[i]);
            assert(cpu->pending_x16 == ops[i] && cpu->pending_x0 == a0 && cpu->pending_x1 == a1 && cpu->pending_x2 == a2);
            assert(cpu->pending_x3 == (stored ? 0ULL : a3)); /* A snapshot does not hold it. */
            assert(vphone_hv_sptm_take_replay(cpu, 0xffU) == 0xffU);
        }
    }
    vphone_hv_trap_reset();
}

int main(void) {
    vphone_hv_reset_globals();
    uint8_t *ram = calloc(1U, (size_t)k_dram_size);
    assert(ram != NULL);
    vphone_hv_g_ram = ram;
    vphone_hv_g_dram_base = k_dram_base;
    vphone_hv_g_dram_size = k_dram_size;
    vphone_hv_g_smp_cpus = 4U;

    vphone_shadow_t *sh = vphone_shadow_create(ram, k_dram_base, k_dram_size, k_shadow_ipa);
    assert(sh != NULL);

    test_tlbi_merge_matrix();
    test_l2_owner_retype_reset(ram, sh);
    test_resync_variants_and_publish_shootdown(ram, sh);
    test_per_asid_shadow_root_tracking(sh);
    test_eff_perm_key_dedup(ram, sh);
    test_concurrent_shadow_sync_and_invalidate(ram, sh);
    test_sptm_preempted_pt_resume_27_2();
    test_preempted_disjoint_af_resync(ram, sh);
    test_apply_published_range_nl3_overflow_bumps_shared_l2_gen(ram, sh);
    test_atomic_quiescent_tags_and_shared_unmapped_skip(ram, sh);
    test_op9_op10_above_4gb_dram();
    test_change_carried_by_another_cpu_is_flushed(ram, sh);
    test_change_found_by_draining_is_flushed_everywhere(ram, sh);
    test_removed_table_owes_all_its_pages(ram, sh);
    test_range_flushes_all_its_pages(ram, sh);
    test_each_changed_table_owes_its_own_flush(ram, sh);
    test_changed_tables_and_flushes_race(ram, sh);
    test_unnest_syncs_its_range(ram, sh);
    test_resumed_calls_are_replayed();

    vphone_shadow_destroy(sh);
    free(ram);
    vphone_hv_g_ram = NULL;
    vphone_hv_t_cpu = NULL;
    printf("ShadowTLBITests: all tests passed\n");
    return 0;
}
