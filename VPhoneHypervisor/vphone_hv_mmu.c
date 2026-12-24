#define _DARWIN_C_SOURCE
#include "vphone_hv_main_internal.h"

#include <string.h>

typedef struct {
    atomic_uint_fast64_t tag, l1, va, applied;
    atomic_uint_fast32_t npages;
} va_ring_ent_t;
static va_ring_ent_t g_va_ring[VA_RING_SZ];

atomic_uint_fast64_t vphone_hv_g_root_epoch[ROOT_EPOCH_SZ] = {0};
atomic_uint_fast64_t vphone_hv_g_root_va_pending[ROOT_EPOCH_SZ] = {0};
atomic_uint_fast64_t vphone_hv_g_root_va_done[ROOT_EPOCH_SZ] = {0};
atomic_uint_fast64_t vphone_hv_g_shared_va_pending = 0;
atomic_uint_fast64_t vphone_hv_g_shared_va_done = 0;
atomic_uint_fast64_t vphone_hv_g_nested_full_seq = 0;
atomic_uint_fast64_t vphone_hv_g_va_seq = 0;
atomic_uint_fast8_t vphone_hv_g_is_nested_pmap[ROOT_EPOCH_SZ] = {0};
atomic_int vphone_hv_g_ap_in_gxf[VPHONE_MAX_AP_CPUS] = {0};

static inline bool rd_pte64(uint64_t pa, uint64_t *out) {
    const uint8_t *p = vphone_hv_gpa_to_host_const(pa, 8ULL);
    if (!p) return false;
    memcpy(out, p, 8ULL);
    return true;
}

static uint64_t walk_pt_geom(uint64_t ttbr, uint32_t tsz, uint32_t page_bits, bool is_upper, uint64_t va) {
    if (tsz < 16U || tsz > 48U) return 0;
    uint32_t ia_bits = 64U - tsz;
    uint32_t stride = page_bits - 3U;
    uint64_t masked55 = va & 0x007fffffffffffffULL;
    if (is_upper) {
        if (ia_bits < 55U && (masked55 >> ia_bits) != (0x007fffffffffffffULL >> ia_bits)) return 0;
    } else {
        if (ia_bits < 55U && (masked55 >> ia_bits) != 0ULL) return 0;
    }
    uint32_t start_lvl = 0U;
    while (start_lvl < 3U && ia_bits <= page_bits + (3U - start_lvl) * stride) start_lvl++;
    uint32_t start_shift = page_bits + (3U - start_lvl) * stride;
    uint32_t root_idx_bits = ia_bits - start_shift;
    uint64_t root_bytes = (1ULL << root_idx_bits) * 8ULL;
    uint64_t align_bytes = (root_bytes < 16ULL) ? 16ULL : root_bytes;
    uint64_t page_mask = ~((1ULL << page_bits) - 1ULL) & 0x0000ffffffffffffULL;
    uint64_t cur = ttbr & ~(align_bytes - 1ULL) & 0x0000ffffffffffffULL;
    for (uint32_t lvl = start_lvl; lvl <= 3U; lvl++) {
        uint32_t shift = page_bits + (3U - lvl) * stride;
        uint32_t idx_bits = (lvl == start_lvl) ? root_idx_bits : stride;
        uint64_t idx = (va >> shift) & ((1ULL << idx_bits) - 1ULL);
        uint64_t e = 0ULL;
        if (!rd_pte64(cur + idx * 8ULL, &e)) return 0;
        if (lvl >= 1U && lvl < 3U && (e & 3ULL) == 1ULL) {
            uint64_t bmask = ~((1ULL << shift) - 1ULL) & 0x0000ffffffffffffULL;
            return (e & bmask) | (va & ((1ULL << shift) - 1ULL));
        }
        if ((e & 3ULL) != 3ULL) return 0;
        if (lvl == 3U) return (e & page_mask) | (va & ((1ULL << page_bits) - 1ULL));
        cur = e & page_mask;
    }
    return 0;
}

uint64_t vphone_hv_va_to_pa(uint64_t ttbr, uint64_t va) {
    uint64_t l1 = ttbr & 0x0000ffffffffc000ULL, e1 = 0ULL, e2 = 0ULL, e3 = 0ULL;
    if (!rd_pte64(l1 + ((va >> 36) & 0x7ffULL) * 8ULL, &e1)) return 0;
    if ((e1 & 3ULL) == 1ULL) return (e1 & 0x0000fff000000000ULL) | (va & 0xfffffffffULL);
    if ((e1 & 3ULL) != 3ULL) return 0;
    if (!rd_pte64((e1 & 0x0000ffffffffc000ULL) + ((va >> 25) & 0x7ffULL) * 8ULL, &e2)) return 0;
    if ((e2 & 3ULL) == 1ULL) return (e2 & 0x0000fffffe000000ULL) | (va & 0x1ffffffULL);
    if ((e2 & 3ULL) != 3ULL) return 0;
    if (!rd_pte64((e2 & 0x0000ffffffffc000ULL) + ((va >> 14) & 0x7ffULL) * 8ULL, &e3)) return 0;
    return ((e3 & 3ULL) == 3ULL) ? ((e3 & 0x0000ffffffffc000ULL) | (va & 0x3fffULL)) : 0;
}

uint64_t vphone_hv_va_to_pa_tcr(uint64_t ttbr, uint64_t tcr, uint64_t va) {
    if ((va >> 55) & 1ULL) {
        uint32_t t1sz = (uint32_t)((tcr >> 16) & 0x3fULL);
        uint32_t tg1 = (uint32_t)((tcr >> 30) & 3ULL);
        uint32_t pbits = (tg1 == 1U) ? 14U : ((tg1 == 2U) ? 12U : ((tg1 == 3U) ? 16U : 0U));
        if (!pbits || t1sz < 16U || t1sz > 48U) return vphone_hv_va_to_pa(ttbr, va);
        return walk_pt_geom(ttbr, t1sz, pbits, true, va);
    }
    uint32_t t0sz = (uint32_t)(tcr & 0x3fULL);
    uint32_t tg0 = (uint32_t)((tcr >> 14) & 3ULL);
    uint32_t pbits = (tg0 == 0U) ? 12U : ((tg0 == 2U) ? 14U : ((tg0 == 1U) ? 16U : 0U));
    if (!pbits || t0sz < 16U || t0sz > 48U) return vphone_hv_va_to_pa(ttbr, va);
    return walk_pt_geom(ttbr, t0sz, pbits, false, va);
}

uint64_t vphone_hv_guest_va_to_pa_raw(hv_vcpu_t vcpu, uint64_t guest_ttbr0, uint64_t va) {
    uint64_t sctlr = 0, ttbr = 0, tcr = 0;
    hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &sctlr);
    if (!(sctlr & 1ULL)) return va;
    hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TCR_EL1, &tcr);
    if ((va >> 55) & 1ULL) {
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR1_EL1, &ttbr);
        return vphone_hv_va_to_pa_tcr(ttbr, tcr, va);
    }
    if (guest_ttbr0) ttbr = guest_ttbr0;
    else hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR0_EL1, &ttbr);
    return vphone_hv_va_to_pa_tcr(ttbr, tcr, va);
}

void vphone_hv_kick_peer_cpus_for_l1s(uint32_t self_id, const uint64_t *targets, uint32_t ntargets, bool broadcast) {
    if (vphone_hv_g_smp_cpus <= 1U) return;
    if (!broadcast && ntargets == 0U) return;
    atomic_thread_fence(memory_order_seq_cst);
    hv_vcpu_t list[VPHONE_MAX_AP_CPUS]; uint32_t n = 0;
    for (uint32_t c = 0; c < vphone_hv_g_smp_cpus; c++) {
        if (c == self_id || !atomic_load_explicit(&vphone_hv_g_ap_active[c], memory_order_acquire)) continue;
        /* A peer executing inside GXF always runs incremental shadow sync on GEXIT after clearing in_gxf. */
        if (atomic_load_explicit(&vphone_hv_g_ap_in_gxf[c], memory_order_seq_cst)) continue;
        uint64_t pl1 = atomic_load_explicit(&vphone_hv_g_ap_active_l1[c], memory_order_seq_cst);
        if (!pl1) continue;
        bool match = broadcast;
        if (!match) {
            for (uint32_t i = 0; i < ntargets; i++) {
                if (pl1 == targets[i]) { match = true; break; }
            }
        }
        if (match) list[n++] = vphone_hv_g_ap_vcpus[c];
    }
    if (n) {
        vphone_hv_vcpu_notify_irq();
        hv_vcpus_exit(list, n);
    }
}

void vphone_hv_kick_peer_cpus_for_l1(uint32_t self_id, uint64_t target_l1, bool broadcast) {
    vphone_hv_kick_peer_cpus_for_l1s(self_id, target_l1 ? &target_l1 : NULL, target_l1 ? 1U : 0U, broadcast);
}

/* What each CPU has changed in the shadow tables and not yet flushed on every CPU: the TLBI kind in
 * the low bits, the page address above. Only the CPU itself writes its entry.
 * g_tlbi_owed_seq[c] increments under the shadow lock on every change; g_tlbi_flushed_seq[c] is
 * advanced only AFTER a broadcast flush covering that sequence has completed on all CPUs, so later
 * peers do not re-broadcast an already-globally-flushed debt while CPU c is still descheduled.
 * So a sequence number stands only for changes made before it was published (note_change). */
static _Atomic uint64_t g_tlbi_owed[VPHONE_MAX_AP_CPUS];
static _Atomic uint64_t g_tlbi_owed_seq[VPHONE_MAX_AP_CPUS];
static _Atomic uint64_t g_tlbi_flushed_seq[VPHONE_MAX_AP_CPUS];

static inline void tlbi_advance_flushed_seq(uint32_t cpu_id, uint64_t seq) {
    if (cpu_id >= VPHONE_MAX_AP_CPUS || seq == 0ULL) return;
    uint64_t cur = atomic_load_explicit(&g_tlbi_flushed_seq[cpu_id], memory_order_acquire);
    while (cur < seq) {
        if (atomic_compare_exchange_weak_explicit(&g_tlbi_flushed_seq[cpu_id], &cur, seq,
                                                  memory_order_acq_rel, memory_order_acquire))
            break;
    }
}

/* Runs under the shadow lock (vphone_shadow_set_change_cb). */
static void shadow_on_change(uint64_t va, uint32_t npages) {
    vphone_hv_ap_cpu_t *cpu = vphone_hv_t_cpu;
    if (!cpu || vphone_hv_g_smp_cpus <= 1U) return;
    uint32_t id = cpu->cpu_id;
    uint64_t owed = atomic_load_explicit(&g_tlbi_owed[id], memory_order_relaxed);
    uint8_t kind = (uint8_t)(owed & 7ULL);
    uint64_t page = owed & ~(VPHONE_PAGE_SZ - 1ULL);
    if (npages == 1U) vphone_hv_tlbi_merge(&kind, &page, TLBI_VAA_IS, va & ~(VPHONE_PAGE_SZ - 1ULL));
    else vphone_hv_tlbi_merge(&kind, &page, TLBI_ALL_IS, 0ULL);
    atomic_store_explicit(&g_tlbi_owed[id], (kind == TLBI_VAA_IS ? page : 0ULL) | kind, memory_order_release);
    uint64_t next_seq = atomic_load_explicit(&g_tlbi_owed_seq[id], memory_order_relaxed) + 1ULL;
    atomic_store_explicit(&g_tlbi_owed_seq[id], next_seq, memory_order_release);
}

/* XNU goes on after an SPTM call as if every TLB had dropped what is no longer mapped. The CPU that
 * carried the change into the shadow owes that flush and may be another one, which has not got to it
 * yet. This CPU saw nothing to flush then, so it does the other's flush as well. */
void vphone_hv_tlbi_merge_owed_by_peers(uint32_t self_id, uint8_t *kind, uint64_t *va) {
    vphone_hv_ap_cpu_t *self_cpu = (self_id < VPHONE_MAX_AP_CPUS) ? &vphone_hv_g_cpu_ctxs[self_id] : NULL;
    for (uint32_t c = 0; c < vphone_hv_g_smp_cpus && c < VPHONE_MAX_AP_CPUS; c++) {
        if (c == self_id) continue;
        uint64_t seq = atomic_load_explicit(&g_tlbi_owed_seq[c], memory_order_acquire);
        uint64_t owed = atomic_load_explicit(&g_tlbi_owed[c], memory_order_acquire);
        uint64_t seq2 = atomic_load_explicit(&g_tlbi_owed_seq[c], memory_order_acquire);
        if (seq2 != seq) {
            seq = seq2;
            owed = atomic_load_explicit(&g_tlbi_owed[c], memory_order_acquire);
        }
        uint8_t okind = (uint8_t)(owed & 7ULL);
        if (okind == TLBI_NONE) continue;
        uint64_t done = atomic_load_explicit(&g_tlbi_flushed_seq[c], memory_order_acquire);
        if (seq <= done) continue;
        vphone_hv_tlbi_merge(kind, va, okind, owed & ~(VPHONE_PAGE_SZ - 1ULL));
        if (self_cpu && seq > self_cpu->tlbi_taken_seq[c]) {
            self_cpu->tlbi_taken_seq[c] = seq;
        }
    }
}

/* Everything this CPU owed (and any peer debts it took over) has been flushed on every CPU. */
void vphone_hv_tlbi_settle(uint32_t cpu_id) {
    if (cpu_id < VPHONE_MAX_AP_CPUS) {
        uint64_t self_seq = atomic_load_explicit(&g_tlbi_owed_seq[cpu_id], memory_order_acquire);
        tlbi_advance_flushed_seq(cpu_id, self_seq);
        atomic_store_explicit(&g_tlbi_owed[cpu_id], 0ULL, memory_order_release);
        vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[cpu_id];
        for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) {
            uint64_t tseq = cpu->tlbi_taken_seq[c];
            if (tseq) {
                tlbi_advance_flushed_seq(c, tseq);
                cpu->tlbi_taken_seq[c] = 0ULL;
            }
        }
    }
}

static void shadow_on_bank_switch(void) {
    atomic_fetch_add_explicit(&vphone_hv_g_nested_full_seq, 1ULL, memory_order_release);
    vphone_hv_kick_peer_cpus_for_l1s(vphone_hv_t_cpu ? vphone_hv_t_cpu->cpu_id : UINT32_MAX, NULL, 0U, true);
}

static inline void emit_va_ring_entry(uint64_t target_l1, uint64_t va, uint32_t npages,
                                      uint64_t applied_gen, uint8_t applied_state) {
    uint64_t s = atomic_fetch_add_explicit(&vphone_hv_g_va_seq, 1ULL, memory_order_acq_rel);
    va_ring_ent_t *e = &g_va_ring[s & (VA_RING_SZ - 1U)];
    atomic_store_explicit(&e->tag, 0ULL, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&e->l1, target_l1, memory_order_relaxed);
    atomic_store_explicit(&e->va, va, memory_order_relaxed);
    atomic_store_explicit(&e->npages, npages ? npages : 1U, memory_order_relaxed);
    atomic_store_explicit(&e->applied, (applied_gen << 2) | (uint64_t)(applied_state & 3U), memory_order_relaxed);
    atomic_store_explicit(&e->tag, s + 1ULL, memory_order_release);
}

static inline void asid_tlb_reset_epoch(vphone_hv_ap_cpu_t *cpu) {
    if (++cpu->asid_tlb_epoch == 0U) {
        memset(cpu->asid_tlb_state, 0, sizeof(cpu->asid_tlb_state));
        cpu->asid_tlb_epoch = 1U;
    }
    if (cpu->shadow) cpu->asid_arena_gen = vphone_shadow_arena_gen(cpu->shadow);
}

void vphone_hv_check_asid_tlb_on_load(vphone_hv_ap_cpu_t *cpu, uint64_t guest_ttbr0,
                                      uint64_t shadow_root_pa, uint8_t *out_tlbi, uint64_t *out_va) {
    if (!cpu) return;
    if (cpu->asid_tlb_epoch == 0U) cpu->asid_tlb_epoch = 1U;
    uint64_t cur_agen = cpu->shadow ? vphone_shadow_arena_gen(cpu->shadow) : 0ULL;
    if (cur_agen != cpu->asid_arena_gen) {
        asid_tlb_reset_epoch(cpu);
        vphone_hv_tlbi_merge(out_tlbi, out_va, TLBI_ALL, 0);
    }
    uint16_t asid16 = (uint16_t)(guest_ttbr0 >> 48);
    uint16_t tag = vphone_shadow_root_tag(cpu->shadow, shadow_root_pa);
    uint32_t prev = cpu->asid_tlb_state[asid16];
    uint16_t prev_ep = (uint16_t)(prev >> 16);
    uint16_t prev_tag = (uint16_t)(prev & 0xffffU);
    if (prev_ep == cpu->asid_tlb_epoch && prev_tag != 0U && prev_tag != tag) {
        vphone_hv_tlbi_merge(out_tlbi, out_va, asid16 ? TLBI_ASID : TLBI_ALL, 0);
    }
    cpu->asid_tlb_state[asid16] = ((uint32_t)cpu->asid_tlb_epoch << 16) | (uint32_t)tag;
}

void vphone_hv_resync_active_roots_for_shootdown(vphone_shadow_t *sh, uint64_t extra_root,
                                                 bool all_active, uint8_t *out_tlbi, uint64_t *out_tlbi_va) {
    if (sh) {
        uint64_t roots[VPHONE_MAX_AP_CPUS + 1U];
        uint32_t nroots = 0U;
        if (extra_root && vphone_hv_valid_dram(extra_root, VPHONE_PAGE_SZ))
            roots[nroots++] = extra_root;
        if (all_active) {
            for (uint32_t c = 0; c < vphone_hv_g_smp_cpus && c < VPHONE_MAX_AP_CPUS; c++) {
                if (!atomic_load_explicit(&vphone_hv_g_ap_active[c], memory_order_acquire)) continue;
                uint64_t r = atomic_load_explicit(&vphone_hv_g_ap_active_l1[c], memory_order_acquire);
                if (!r || !vphone_hv_valid_dram(r, VPHONE_PAGE_SZ)) continue;
                bool dup = false;
                for (uint32_t i = 0; i < nroots; i++) { if (roots[i] == r) { dup = true; break; } }
                if (!dup && nroots < VPHONE_MAX_AP_CPUS + 1U) roots[nroots++] = r;
            }
        }
        for (uint32_t i = 0; i < nroots; i++) {
            bool vt = false;
            uint32_t reidx = vphone_hv_epoch_idx(roots[i]);
            (void)vphone_shadow_resync_root_variants_atomic(
                sh, roots[i], &vphone_hv_g_root_epoch[reidx], &vphone_hv_g_nested_full_seq,
                &vphone_hv_g_root_va_done[reidx], &vphone_hv_g_root_va_pending[reidx],
                &vphone_hv_g_shared_va_done, &vphone_hv_g_shared_va_pending, &vt);
        }
    }
    if (out_tlbi && out_tlbi_va)
        vphone_hv_tlbi_merge(out_tlbi, out_tlbi_va, TLBI_ALL_IS, 0);
}

void vphone_hv_publish_user_range(uint64_t root_pa, uint64_t va, uint32_t npages, uint64_t al1,
                                  uint64_t *kick_l1, bool *kick_bcast, uint8_t *out_tlbi, uint64_t *out_tlbi_va) {
    uint32_t np_count = npages & ~VPHONE_VA_RING_TABLE_OP;
    uint32_t np_flags = npages & VPHONE_VA_RING_TABLE_OP;
    if (np_count == 0U) np_count = 1U;
    bool table_op = (np_flags & VPHONE_VA_RING_TABLE_OP) != 0U;

    /* Never mutate vphone_hv_g_is_nested_pmap[root_pa] here: only subord/shared_region pmaps
     * registered by SPTM nest_region / set_shared_region are submaps themselves. */
    bool va_in_shared_l2 = atomic_load_explicit(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(root_pa)], memory_order_acquire) != 0;
    if (!va_in_shared_l2) {
        const uint64_t max_user_va = (0x800ULL << 36) - 1ULL;
        uint64_t span_bytes = (uint64_t)(np_count - 1U) * VPHONE_PAGE_SZ;
        if (va > max_user_va) {
            va_in_shared_l2 = true;
        } else {
            uint64_t end_va = (span_bytes > max_user_va - va) ? max_user_va : (va + span_bytes);
            for (uint64_t s1 = (va >> 36) & 0x7ffULL, e1 = (end_va >> 36) & 0x7ffULL; s1 <= e1; s1++) {
                uint64_t probe_va = s1 << 36;
                uint64_t l2_pa = vphone_hv_guest_l1_to_l2(root_pa, probe_va);
                uint64_t owner = l2_pa ? vphone_shadow_get_l2_owner(l2_pa) : 0;
                if ((owner != 0 && owner != root_pa) ||
                    (al1 && root_pa != al1 && l2_pa && vphone_hv_guest_l1_to_l2(al1, probe_va) == l2_pa)) {
                    va_in_shared_l2 = true;
                    break;
                }
            }
        }
    }

    vphone_shadow_t *sh = vphone_hv_t_cpu ? vphone_hv_t_cpu->shadow : NULL;
    uint64_t self_asid = vphone_hv_t_cpu ? (vphone_hv_t_cpu->gxf.guest_ttbr0_el1 & 0xffff000000000000ULL) : 0ULL;
    if (sh) {
        vphone_shadow_set_bank_switch_cb(sh, shadow_on_bank_switch);
        vphone_shadow_set_change_cb(sh, shadow_on_change);
    }
    if (va_in_shared_l2) {
        uint64_t prev_sv = atomic_fetch_add_explicit(&vphone_hv_g_shared_va_pending, 1ULL, memory_order_seq_cst);
        uint64_t done_before = atomic_load_explicit(&vphone_hv_g_shared_va_done, memory_order_acquire);
        uint64_t new_sv = (done_before == prev_sv) ? (prev_sv + 1ULL) : ~0ULL;
        bool vt = false, tables = false; uint64_t cur_agen = 0ULL;
        if (sh && vphone_shadow_apply_shared_range(sh, root_pa, va, np_count, prev_sv, new_sv, &vt, &tables, &cur_agen)) {
            if (tables) np_flags = VPHONE_VA_RING_TABLE_OP;
            emit_va_ring_entry(1ULL, va, np_count | np_flags, cur_agen, vt ? 2U : 1U);
            atomic_fetch_add_explicit(&vphone_hv_g_shared_va_done, 1ULL, memory_order_release);
            if (vt || table_op) {
                *kick_bcast = true;
                if (out_tlbi && out_tlbi_va) {
                    vphone_hv_tlbi_merge(out_tlbi, out_tlbi_va,
                                         (!table_op && !tables && np_count <= 1U) ? TLBI_VAA_IS : TLBI_ALL_IS, va);
                }
            }
        } else {
            vphone_shadow_bump_l3_dirty_gen();
            vphone_shadow_bump_shared_l2_gen();
            atomic_fetch_add_explicit(&vphone_hv_g_nested_full_seq, 1ULL, memory_order_release);
            atomic_fetch_add_explicit(&vphone_hv_g_shared_va_done, 1ULL, memory_order_release);
            *kick_bcast = true;
            vphone_hv_resync_active_roots_for_shootdown(sh, root_pa, true, out_tlbi, out_tlbi_va);
        }
    } else {
        uint32_t eidx = vphone_hv_epoch_idx(root_pa);
        uint64_t prev_rv = atomic_fetch_add_explicit(&vphone_hv_g_root_va_pending[eidx], 1ULL, memory_order_seq_cst);
        uint64_t done_before = atomic_load_explicit(&vphone_hv_g_root_va_done[eidx], memory_order_acquire);
        uint64_t new_rv = (done_before == prev_rv) ? (prev_rv + 1ULL) : ~0ULL;
        bool vt = false, tables = false; uint64_t cur_agen = 0ULL;
        if (sh && vphone_shadow_apply_published_range(sh, root_pa, va, np_count, prev_rv, new_rv, &vt, &tables, &cur_agen)) {
            if (tables) np_flags = VPHONE_VA_RING_TABLE_OP;
            emit_va_ring_entry(root_pa, va, np_count | np_flags, cur_agen, vt ? 2U : 1U);
            atomic_fetch_add_explicit(&vphone_hv_g_root_va_done[eidx], 1ULL, memory_order_release);
            if (vt || table_op) {
                if (!*kick_l1 || *kick_l1 == root_pa) *kick_l1 = root_pa;
                else *kick_bcast = true;
                if (out_tlbi && out_tlbi_va) {
                    uint8_t ik = (!table_op && np_count <= 1U) ? TLBI_VAA_IS :
                                 ((root_pa == al1 && self_asid != 0ULL) ? TLBI_ASID_IS : TLBI_ALL_IS);
                    /* A call for pages found a table changed. This CPU owes everything then, and its flush settles that. */
                    if (tables && !table_op) ik = TLBI_ALL_IS;
                    vphone_hv_tlbi_merge(out_tlbi, out_tlbi_va, ik, va);
                }
            }
        } else {
            vphone_shadow_bump_l3_dirty_gen();
            atomic_fetch_add_explicit(&vphone_hv_g_root_epoch[eidx], 1ULL, memory_order_release);
            atomic_fetch_add_explicit(&vphone_hv_g_root_va_done[eidx], 1ULL, memory_order_release);
            if (!*kick_l1 || *kick_l1 == root_pa) *kick_l1 = root_pa;
            else *kick_bcast = true;
            vphone_hv_resync_active_roots_for_shootdown(sh, root_pa, false, out_tlbi, out_tlbi_va);
        }
    }
}

static inline vphone_hv_root_cache_ent_t *root_cache_lookup_sprr(
    vphone_hv_ap_cpu_t *cpu, uint64_t root_pa, uint64_t sprr0, uint64_t sprr1) {
    uint32_t set = (uint32_t)((root_pa >> 14) & (ROOT_CACHE_SETS - 1U));
    uint64_t ek = vphone_shadow_eff_perm_key(sprr0, sprr1);
    for (uint32_t w = 0; w < ROOT_CACHE_WAYS; w++) {
        vphone_hv_root_cache_ent_t *e = &cpu->root_cache[set][w];
        if (e->guest_l1 == root_pa && vphone_shadow_eff_perm_key(e->sprr0, e->sprr1) == ek)
            return e;
    }
    return NULL;
}

static inline vphone_hv_root_cache_ent_t *root_cache_slot_for_insert(
    vphone_hv_ap_cpu_t *cpu, uint64_t root_pa, uint64_t shadow_root,
    uint64_t sprr0, uint64_t sprr1) {
    uint32_t set = (uint32_t)((root_pa >> 14) & (ROOT_CACHE_SETS - 1U));
    uint64_t ek = vphone_shadow_eff_perm_key(sprr0, sprr1);
    vphone_hv_root_cache_ent_t *slot = NULL;
    for (uint32_t w = 0; w < ROOT_CACHE_WAYS; w++) {
        vphone_hv_root_cache_ent_t *e = &cpu->root_cache[set][w];
        bool exact = (e->guest_l1 == root_pa && vphone_shadow_eff_perm_key(e->sprr0, e->sprr1) == ek);
        bool same_sr = (shadow_root != 0ULL && e->shadow_root == shadow_root);
        if (exact || same_sr) {
            if (!slot) slot = e;
            else memset(e, 0, sizeof(*e));
        }
    }
    if (slot) return slot;
    for (uint32_t w = 0; w < ROOT_CACHE_WAYS; w++) {
        if (cpu->root_cache[set][w].guest_l1 == 0ULL)
            return &cpu->root_cache[set][w];
    }
    uint32_t victim = (cpu->root_cache_rr[set]++) & (ROOT_CACHE_WAYS - 1U);
    return &cpu->root_cache[set][victim];
}

uint64_t vphone_hv_sync_cpu_shadow_full(vphone_hv_ap_cpu_t *cpu, uint64_t root_pa, bool *out_tlbi) {
    if (cpu->shadow) {
        vphone_shadow_set_bank_switch_cb(cpu->shadow, shadow_on_bank_switch);
        vphone_shadow_set_change_cb(cpu->shadow, shadow_on_change);
    }
    if (cpu->last_sprr0 != cpu->gxf.normal_sprr_perm_el0 || cpu->last_sprr1 != cpu->gxf.normal_sprr_perm_el1)
        cpu->sprr_gen++;
    /* Register root and publish active L1 before sampling epochs/ring so concurrent writers
     * (including SPTM_RETYPE) cannot miss epoch bumps or kicking us. */
    vphone_shadow_mark_known_root(root_pa);
    atomic_store_explicit(&vphone_hv_g_ap_active_l1[cpu->cpu_id], root_pa, memory_order_seq_cst);
    uint32_t eidx = vphone_hv_epoch_idx(root_pa);
    uint64_t vseq = atomic_load_explicit(&vphone_hv_g_va_seq, memory_order_acquire);
    uint64_t ep = 0ULL, nfseq = 0ULL, rv = ~0ULL, sv = ~0ULL;
    uint64_t sr = vphone_shadow_sync_full_coherent_atomic(
        cpu->shadow, root_pa, cpu->gxf.normal_sprr_perm_el0, cpu->gxf.normal_sprr_perm_el1,
        &vphone_hv_g_root_epoch[eidx], &vphone_hv_g_nested_full_seq,
        &vphone_hv_g_root_va_done[eidx], &vphone_hv_g_root_va_pending[eidx],
        &vphone_hv_g_shared_va_done, &vphone_hv_g_shared_va_pending,
        &ep, &nfseq, &rv, &sv, out_tlbi);
    cpu->gxf.active_shadow_guest_l1 = sr ? root_pa : 0; cpu->gxf.active_shadow_root_pa = sr;
    if (!sr) atomic_store_explicit(&vphone_hv_g_ap_active_l1[cpu->cpu_id], 0, memory_order_seq_cst);
    if (sr) {
        cpu->last_root_epoch = ep; cpu->last_nested_full_seq = nfseq;
        cpu->last_va_seq = vseq; cpu->last_root_va_seq = rv; cpu->last_shared_va_seq = sv;
        cpu->last_sprr0 = cpu->gxf.normal_sprr_perm_el0; cpu->last_sprr1 = cpu->gxf.normal_sprr_perm_el1;
        vphone_hv_root_cache_ent_t *rc = root_cache_slot_for_insert(cpu, root_pa, sr, cpu->last_sprr0, cpu->last_sprr1);
        *rc = (vphone_hv_root_cache_ent_t){
            root_pa, sr, ep, nfseq, vseq, rv, sv, vphone_shadow_arena_gen(cpu->shadow), cpu->sprr_gen, cpu->last_sprr0, cpu->last_sprr1
        };
    }
    return sr;
}

bool vphone_hv_drain_va_ring_for_root(vphone_hv_ap_cpu_t *cpu, uint64_t root_pa, uint64_t from_seq, uint64_t to_seq, uint8_t *out_tlbi, uint64_t *out_va) {
    if (to_seq - from_seq >= VA_RING_SZ) return false;
    for (uint64_t s = from_seq; s < to_seq; s++) {
        va_ring_ent_t *e = &g_va_ring[s & (VA_RING_SZ - 1U)];
        if (atomic_load_explicit(&e->tag, memory_order_acquire) != s + 1ULL) return false;
        uint64_t el1 = atomic_load_explicit(&e->l1, memory_order_relaxed);
        uint64_t eva = atomic_load_explicit(&e->va, memory_order_relaxed);
        uint32_t enp = atomic_load_explicit(&e->npages, memory_order_relaxed);
        uint64_t eapp = atomic_load_explicit(&e->applied, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&e->tag, memory_order_relaxed) != s + 1ULL) return false;
        if (el1 != root_pa && el1 != 1ULL) continue;
        bool table_op = (enp & VPHONE_VA_RING_TABLE_OP) != 0U;
        uint32_t enp_count = enp & ~VPHONE_VA_RING_TABLE_OP;
        if (enp_count == 0U) enp_count = 1U;
        uint64_t cur_agen = vphone_shadow_arena_gen(cpu->shadow);
        uint8_t st = (uint8_t)(eapp & 3ULL);
        uint64_t agen = eapp >> 2;
        bool vt = false, tables = false, found_here = false;
        if (st != 0U && agen == cur_agen) {
            vt = (st == 2U);
        } else {
            if (!vphone_shadow_sync_range(cpu->shadow, root_pa, eva, enp_count,
                                          cpu->gxf.normal_sprr_perm_el0,
                                          cpu->gxf.normal_sprr_perm_el1, &vt, &tables)) {
                if (vt) vphone_hv_tlbi_merge(out_tlbi, out_va, (vphone_hv_g_smp_cpus > 1U) ? TLBI_ALL_IS : TLBI_ALL, 0);
                return false;
            }
            table_op = table_op || tables;
            found_here = vt && vphone_hv_g_smp_cpus > 1U;
        }
        if (found_here) {
            /* Nobody has flushed this change yet, so the flush is for every CPU. */
            vphone_hv_tlbi_merge(out_tlbi, out_va, (!table_op && enp_count <= 1U) ? TLBI_VAA_IS : TLBI_ALL_IS, eva);
        } else if (vt) {
            uint8_t k = (!table_op && enp_count <= 1U) ? TLBI_VA : ((el1 == 1ULL) ? TLBI_ALL : TLBI_ASID);
            vphone_hv_tlbi_merge(out_tlbi, out_va, k, eva);
        }
    }
    return true;
}

static void sync_cpu_shadow_full_and_reload(vphone_hv_ap_cpu_t *cpu, uint64_t root_pa,
                                            uint8_t *out_tlbi, uint64_t *out_va) {
    uint64_t prev_sr = cpu->gxf.active_shadow_root_pa;
    bool ft = false;
    uint64_t sr = vphone_hv_sync_cpu_shadow_full(cpu, root_pa, &ft);
    uint64_t asid = cpu->gxf.guest_ttbr0_el1 & 0xffff000000000000ULL;
    if (sr != prev_sr) {
        hv_vcpu_set_sys_reg(cpu->vcpu, HV_SYS_REG_TTBR0_EL1,
                            sr ? (asid | sr) : cpu->gxf.guest_ttbr0_el1);
        vphone_hv_tlbi_merge(out_tlbi, out_va, (sr && asid) ? TLBI_ASID : TLBI_ALL, 0);
    }
    vphone_hv_check_asid_tlb_on_load(cpu, cpu->gxf.guest_ttbr0_el1, sr, out_tlbi, out_va);
    if (ft) vphone_hv_tlbi_merge(out_tlbi, out_va, (vphone_hv_g_smp_cpus > 1U) ? TLBI_ALL_IS : TLBI_ALL, 0);
}

void vphone_hv_sync_cpu_shadow_incremental(vphone_hv_ap_cpu_t *cpu, uint64_t al1, uint8_t *out_tlbi, uint64_t *out_va) {
    if (cpu->last_sprr0 != cpu->gxf.normal_sprr_perm_el0 || cpu->last_sprr1 != cpu->gxf.normal_sprr_perm_el1) {
        if (vphone_shadow_eff_perm_key(cpu->last_sprr0, cpu->last_sprr1) ==
            vphone_shadow_eff_perm_key(cpu->gxf.normal_sprr_perm_el0, cpu->gxf.normal_sprr_perm_el1)) {
            cpu->last_sprr0 = cpu->gxf.normal_sprr_perm_el0;
            cpu->last_sprr1 = cpu->gxf.normal_sprr_perm_el1;
        } else {
            vphone_hv_sync_cpu_shadow_sprr(cpu, al1, out_tlbi, out_va);
            return;
        }
    }
    uint32_t eidx = vphone_hv_epoch_idx(al1);
    uint64_t ep = atomic_load_explicit(&vphone_hv_g_root_epoch[eidx], memory_order_acquire),
             nfseq = atomic_load_explicit(&vphone_hv_g_nested_full_seq, memory_order_acquire);
    if (ep == cpu->last_root_epoch && nfseq == cpu->last_nested_full_seq) {
        uint64_t r_done = atomic_load_explicit(&vphone_hv_g_root_va_done[eidx], memory_order_acquire),
                 s_done = atomic_load_explicit(&vphone_hv_g_shared_va_done, memory_order_acquire),
                 vseq = atomic_load_explicit(&vphone_hv_g_va_seq, memory_order_acquire),
                 r_pending = atomic_load_explicit(&vphone_hv_g_root_va_pending[eidx], memory_order_acquire),
                 s_pending = atomic_load_explicit(&vphone_hv_g_shared_va_pending, memory_order_acquire);
        if (vseq == cpu->last_va_seq) return;
        if (r_done == r_pending && r_done == cpu->last_root_va_seq &&
            s_done == s_pending && s_done == cpu->last_shared_va_seq) {
            cpu->last_va_seq = vseq;
            vphone_hv_root_cache_ent_t *rc = root_cache_lookup_sprr(cpu, al1, cpu->last_sprr0, cpu->last_sprr1);
            if (rc) rc->va_seq = vseq;
            return;
        }
        if (vphone_hv_drain_va_ring_for_root(cpu, al1, cpu->last_va_seq, vseq, out_tlbi, out_va)) {
            cpu->last_va_seq = vseq;
            if (r_done == r_pending) cpu->last_root_va_seq = r_done;
            if (s_done == s_pending) cpu->last_shared_va_seq = s_done;
            vphone_hv_root_cache_ent_t *rc = root_cache_lookup_sprr(cpu, al1, cpu->last_sprr0, cpu->last_sprr1);
            if (rc) {
                rc->va_seq = vseq;
                if (r_done == r_pending) rc->root_va_seq = r_done;
                if (s_done == s_pending) rc->shared_va_seq = s_done;
            }
            return;
        }
    }
    sync_cpu_shadow_full_and_reload(cpu, al1, out_tlbi, out_va);
}

void vphone_hv_arm_tlbi_or_jump(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint8_t tlbi_kind, uint64_t tlbi_va, uint64_t ret_pc) {
    if (tlbi_kind != TLBI_NONE) {
        if (vphone_hv_t_cpu->gxf.guarded) {
            vphone_hv_tlbi_merge(&vphone_hv_t_cpu->gxf.deferred_tlbi, &vphone_hv_t_cpu->gxf.deferred_tlbi_va, tlbi_kind, tlbi_va);
            vphone_hv_update_dbgbvr0(vcpu, &vphone_hv_t_cpu->gxf);
            return;
        }
        if (vphone_hv_g_has_host_tlbi && (vphone_hv_g_host_tlbi_all || tlbi_kind >= TLBI_VAA_IS)) {
            if (__builtin_available(macOS 27.0, *)) {
                uint64_t asid = vphone_hv_t_cpu->gxf.guest_ttbr0_el1 & 0xffff000000000000ULL;
                hv_tlbi_op_t op = HV_TLBI_OP_VMALLE1IS;
                uint64_t param = 0ULL;
                bool reset_all = false;
                if (tlbi_kind == TLBI_VA && asid != 0ULL) {
                    op = HV_TLBI_OP_VAE1IS;
                    param = asid | ((tlbi_va >> 12) & 0xfffffffffffULL);
                } else if ((tlbi_kind == TLBI_ASID || tlbi_kind == TLBI_ASID_IS) && asid != 0ULL) {
                    op = HV_TLBI_OP_ASIDE1IS;
                    param = asid;
                } else if (tlbi_kind == TLBI_VAA_IS) {
                    op = HV_TLBI_OP_VAAE1IS;
                    param = (tlbi_va >> 12) & 0xfffffffffffULL;
                } else {
                    op = HV_TLBI_OP_VMALLE1IS;
                    param = 0ULL;
                    reset_all = true;
                }
                if (hv_vcpu_invalidate_tlb(vcpu, op, param) == HV_SUCCESS) {
                    if (reset_all) {
                        asid_tlb_reset_epoch(vphone_hv_t_cpu);
                        if (vphone_hv_t_cpu->gxf.active_shadow_root_pa) {
                            uint16_t a16 = (uint16_t)(asid >> 48);
                            uint16_t tag = vphone_shadow_root_tag(vphone_hv_t_cpu->shadow, vphone_hv_t_cpu->gxf.active_shadow_root_pa);
                            vphone_hv_t_cpu->asid_tlb_state[a16] = ((uint32_t)vphone_hv_t_cpu->asid_tlb_epoch << 16) | (uint32_t)tag;
                        }
                    }
                    atomic_fetch_add_explicit(&vphone_hv_g_tlbi_cnt, 1ULL, memory_order_relaxed);
                    /* A flush that waits in the guest stub settles at its HVC #0x5057, not here. */
                    if (vphone_hv_t_cpu->gxf.deferred_tlbi == TLBI_NONE && !vphone_hv_t_cpu->gxf.pending_tlbi_stub)
                        vphone_hv_tlbi_settle(vphone_hv_t_cpu->cpu_id);
                    hv_vcpu_set_reg(vcpu, HV_REG_PC, ret_pc);
                    return;
                }
            }
        }
        uint64_t sct1 = 0, tt1 = 0, ret_cpsr = 0;
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &sct1); hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR1_EL1, &tt1);
        hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &ret_cpsr);
        bool stub_ok = (sct1 & 1ULL) && vctx->tlbi_stub_pa && !vphone_hv_t_cpu->gxf.pending_tlbi_stub;
        if (stub_ok && vphone_hv_t_cpu->tlbi_stub_tt1 != tt1) {
            if (vphone_hv_va_to_pa(tt1, vctx->tlbi_stub_va) == vctx->tlbi_stub_pa) vphone_hv_t_cpu->tlbi_stub_tt1 = tt1;
            else stub_ok = false;
        }
        if (stub_ok) {
            vphone_hv_t_cpu->gxf.pending_tlbi_stub = true;
            vphone_hv_t_cpu->gxf.pending_tlbi_ret_pc = ret_pc; vphone_hv_t_cpu->gxf.pending_tlbi_cpsr = ret_cpsr;
            /* A guest app must not run on with the old translation either: the stub then runs at EL1h with
             * every exception masked, touches no register but X0, and HVC #0x5057 goes back to the app. */
            hv_vcpu_set_reg(vcpu, HV_REG_CPSR, (ret_cpsr & 0xfULL) ? (ret_cpsr | 0xc0ULL) : 0x3c5ULL);
            uint64_t asid = vphone_hv_t_cpu->gxf.guest_ttbr0_el1 & 0xffff000000000000ULL;
            if (tlbi_kind == TLBI_VA && asid != 0) {
                vphone_hv_t_cpu->gxf.pending_tlbi_x0 = vphone_hv_get_gpr(0); vphone_hv_t_cpu->gxf.pending_tlbi_restore_x0 = true;
                hv_vcpu_set_reg(vcpu, HV_REG_X0, asid | ((tlbi_va >> 12) & 0xfffffffffffULL));
                hv_vcpu_set_reg(vcpu, HV_REG_PC, vctx->tlbi_stub_va + 20ULL);
            } else if (tlbi_kind == TLBI_ASID && asid != 0) {
                vphone_hv_t_cpu->gxf.pending_tlbi_x0 = vphone_hv_get_gpr(0); vphone_hv_t_cpu->gxf.pending_tlbi_restore_x0 = true;
                hv_vcpu_set_reg(vcpu, HV_REG_X0, asid);
                hv_vcpu_set_reg(vcpu, HV_REG_PC, vctx->tlbi_stub_va + 40ULL);
            } else if (tlbi_kind == TLBI_VAA_IS) {
                vphone_hv_t_cpu->gxf.pending_tlbi_x0 = vphone_hv_get_gpr(0); vphone_hv_t_cpu->gxf.pending_tlbi_restore_x0 = true;
                hv_vcpu_set_reg(vcpu, HV_REG_X0, (tlbi_va >> 12) & 0xfffffffffffULL);
                hv_vcpu_set_reg(vcpu, HV_REG_PC, vctx->tlbi_stub_va + 80ULL);
            } else if (tlbi_kind == TLBI_ASID_IS && asid != 0) {
                vphone_hv_t_cpu->gxf.pending_tlbi_x0 = vphone_hv_get_gpr(0); vphone_hv_t_cpu->gxf.pending_tlbi_restore_x0 = true;
                hv_vcpu_set_reg(vcpu, HV_REG_X0, asid);
                hv_vcpu_set_reg(vcpu, HV_REG_PC, vctx->tlbi_stub_va + 100ULL);
            } else if (tlbi_kind >= TLBI_VAA_IS) {
                asid_tlb_reset_epoch(vphone_hv_t_cpu);
                if (vphone_hv_t_cpu->gxf.active_shadow_root_pa) {
                    uint16_t a16 = (uint16_t)(asid >> 48);
                    uint16_t tag = vphone_shadow_root_tag(vphone_hv_t_cpu->shadow, vphone_hv_t_cpu->gxf.active_shadow_root_pa);
                    vphone_hv_t_cpu->asid_tlb_state[a16] = ((uint32_t)vphone_hv_t_cpu->asid_tlb_epoch << 16) | (uint32_t)tag;
                }
                vphone_hv_t_cpu->gxf.pending_tlbi_restore_x0 = false;
                hv_vcpu_set_reg(vcpu, HV_REG_PC, vctx->tlbi_stub_va + 60ULL);
            } else {
                asid_tlb_reset_epoch(vphone_hv_t_cpu);
                if (vphone_hv_t_cpu->gxf.active_shadow_root_pa) {
                    uint16_t a16 = (uint16_t)(asid >> 48);
                    uint16_t tag = vphone_shadow_root_tag(vphone_hv_t_cpu->shadow, vphone_hv_t_cpu->gxf.active_shadow_root_pa);
                    vphone_hv_t_cpu->asid_tlb_state[a16] = ((uint32_t)vphone_hv_t_cpu->asid_tlb_epoch << 16) | (uint32_t)tag;
                }
                vphone_hv_t_cpu->gxf.pending_tlbi_restore_x0 = false;
                hv_vcpu_set_reg(vcpu, HV_REG_PC, vctx->tlbi_stub_va);
            }
            return;
        }
        vphone_hv_tlbi_merge(&vphone_hv_t_cpu->gxf.deferred_tlbi, &vphone_hv_t_cpu->gxf.deferred_tlbi_va, tlbi_kind, tlbi_va);
        vphone_hv_update_dbgbvr0(vcpu, &vphone_hv_t_cpu->gxf);
    }
    hv_vcpu_set_reg(vcpu, HV_REG_PC, ret_pc);
}

void vphone_hv_sync_cpu_shadow_sprr(vphone_hv_ap_cpu_t *cpu, uint64_t root_pa, uint8_t *out_tlbi, uint64_t *out_va) {
    uint64_t sprr0 = cpu->gxf.normal_sprr_perm_el0, sprr1 = cpu->gxf.normal_sprr_perm_el1;
    vphone_hv_root_cache_ent_t *rc = root_cache_lookup_sprr(cpu, root_pa, sprr0, sprr1);
    if (rc && rc->shadow_root && rc->arena_gen == vphone_shadow_arena_gen(cpu->shadow)) {
        uint32_t eidx = vphone_hv_epoch_idx(root_pa);
        uint64_t ep = atomic_load_explicit(&vphone_hv_g_root_epoch[eidx], memory_order_acquire),
                 nfseq = atomic_load_explicit(&vphone_hv_g_nested_full_seq, memory_order_acquire);
        if (rc->root_epoch == ep && rc->nested_full_seq == nfseq) {
            uint64_t r_done = atomic_load_explicit(&vphone_hv_g_root_va_done[eidx], memory_order_acquire),
                     s_done = atomic_load_explicit(&vphone_hv_g_shared_va_done, memory_order_acquire),
                     vseq = atomic_load_explicit(&vphone_hv_g_va_seq, memory_order_acquire),
                     r_pending = atomic_load_explicit(&vphone_hv_g_root_va_pending[eidx], memory_order_acquire),
                     s_pending = atomic_load_explicit(&vphone_hv_g_shared_va_pending, memory_order_acquire);
            bool va_ok = false;
            if (rc->va_seq == vseq ||
                (r_done == r_pending && r_done == rc->root_va_seq &&
                 s_done == s_pending && s_done == rc->shared_va_seq)) {
                rc->va_seq = vseq;
                va_ok = true;
            } else if (vphone_hv_drain_va_ring_for_root(cpu, root_pa, rc->va_seq, vseq, out_tlbi, out_va)) {
                rc->va_seq = vseq;
                if (r_done == r_pending) rc->root_va_seq = r_done;
                if (s_done == s_pending) rc->shared_va_seq = s_done;
                va_ok = true;
            }
            if (va_ok) {
                if (cpu->last_sprr0 != sprr0 || cpu->last_sprr1 != sprr1) cpu->sprr_gen++;
                cpu->last_sprr0 = sprr0; cpu->last_sprr1 = sprr1;
                rc->sprr_gen = cpu->sprr_gen;
                uint64_t prev_sr = cpu->gxf.active_shadow_root_pa, sr = rc->shadow_root;
                cpu->gxf.active_shadow_guest_l1 = root_pa; cpu->gxf.active_shadow_root_pa = sr;
                cpu->last_root_epoch = ep; cpu->last_nested_full_seq = nfseq;
                cpu->last_va_seq = vseq; cpu->last_root_va_seq = rc->root_va_seq; cpu->last_shared_va_seq = rc->shared_va_seq;
                if (sr != prev_sr) {
                    uint64_t asid = cpu->gxf.guest_ttbr0_el1 & 0xffff000000000000ULL;
                    hv_vcpu_set_sys_reg(cpu->vcpu, HV_SYS_REG_TTBR0_EL1, asid | sr);
                    vphone_hv_tlbi_merge(out_tlbi, out_va, asid ? TLBI_ASID : TLBI_ALL, 0);
                }
                vphone_hv_check_asid_tlb_on_load(cpu, cpu->gxf.guest_ttbr0_el1, sr, out_tlbi, out_va);
                return;
            }
        }
    }
    sync_cpu_shadow_full_and_reload(cpu, root_pa, out_tlbi, out_va);
}

void vphone_hv_mmu_reset(void) {
    memset(g_va_ring, 0, sizeof(g_va_ring));
    for (uint32_t i = 0; i < ROOT_EPOCH_SZ; i++) {
        atomic_store(&vphone_hv_g_root_epoch[i], 0ULL);
        atomic_store(&vphone_hv_g_root_va_pending[i], 0ULL);
        atomic_store(&vphone_hv_g_root_va_done[i], 0ULL);
        atomic_store(&vphone_hv_g_is_nested_pmap[i], 0U);
    }
    atomic_store(&vphone_hv_g_shared_va_pending, 0ULL);
    atomic_store(&vphone_hv_g_shared_va_done, 0ULL);
    atomic_store(&vphone_hv_g_nested_full_seq, 0ULL);
    atomic_store(&vphone_hv_g_va_seq, 0ULL);
    for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) {
        atomic_store(&vphone_hv_g_ap_in_gxf[c], 0);
        atomic_store(&g_tlbi_owed[c], 0ULL);
        atomic_store(&g_tlbi_owed_seq[c], 0ULL);
        atomic_store(&g_tlbi_flushed_seq[c], 0ULL);
        memset(vphone_hv_g_cpu_ctxs[c].tlbi_taken_seq, 0, sizeof(vphone_hv_g_cpu_ctxs[c].tlbi_taken_seq));
    }
}
