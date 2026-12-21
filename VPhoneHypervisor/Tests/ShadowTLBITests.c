#define _DARWIN_C_SOURCE
#include "../vphone_hv_main_internal.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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
}

static void test_preempted_disjoint_af_resync(uint8_t *ram, vphone_shadow_t *sh) {
    /* Only register-argument range ops may replay their saved registers on resume.
     * Disjoint-buffer ops (6, 8, 21) point to mutable per-CPU guest DRAM and must NOT. */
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
    test_sptm_preempted_pt_resume_27_2();
    test_preempted_disjoint_af_resync(ram, sh);

    vphone_shadow_destroy(sh);
    free(ram);
    vphone_hv_g_ram = NULL;
    vphone_hv_t_cpu = NULL;
    printf("ShadowTLBITests: all tests passed\n");
    return 0;
}
