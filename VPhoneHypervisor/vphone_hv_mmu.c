#define _DARWIN_C_SOURCE
#include "vphone_hv_main_internal.h"

#include <string.h>

typedef struct { atomic_uint_fast64_t tag, l1, va; atomic_uint_fast32_t npages; } va_ring_ent_t;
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

static uint64_t va_to_pa_l2(uint64_t ttbr, uint64_t va) {
    uint64_t l2 = ttbr & 0x0000ffffffffc000ULL;
    const uint8_t *p2 = vphone_hv_gpa_to_host_const(l2, VPHONE_PAGE_SZ);
    if (!p2) return 0;
    uint64_t e2 = *(const uint64_t *)(p2 + ((va >> 25) & 0x7ffULL) * 8);
    if ((e2 & 3ULL) == 1ULL) return (e2 & 0x0000fffffe000000ULL) | (va & 0x1ffffffULL);
    if ((e2 & 3ULL) != 3ULL) return 0;
    const uint8_t *p3 = vphone_hv_gpa_to_host_const(e2 & 0x0000ffffffffc000ULL, VPHONE_PAGE_SZ);
    if (!p3) return 0;
    uint64_t e3 = *(const uint64_t *)(p3 + ((va >> 14) & 0x7ffULL) * 8);
    return ((e3 & 3ULL) == 3ULL) ? ((e3 & 0x0000ffffffffc000ULL) | (va & 0x3fffULL)) : 0;
}

uint64_t vphone_hv_va_to_pa(uint64_t ttbr, uint64_t va) {
    uint64_t l1 = ttbr & 0x0000ffffffffc000ULL;
    const uint8_t *p1 = vphone_hv_gpa_to_host_const(l1, VPHONE_PAGE_SZ);
    if (!p1) return 0;
    uint64_t e1 = *(const uint64_t *)(p1 + ((va >> 36) & 0x7ffULL) * 8);
    if ((e1 & 3ULL) != 3ULL) return 0;
    return va_to_pa_l2(e1, va);
}

uint64_t vphone_hv_guest_va_to_pa_raw(hv_vcpu_t vcpu, uint64_t guest_ttbr0, uint64_t va) {
    uint64_t sctlr = 0, ttbr = 0;
    hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &sctlr);
    if (!(sctlr & 1ULL)) return va;
    if ((va >> 55) & 1ULL) {
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR1_EL1, &ttbr);
        return vphone_hv_va_to_pa(ttbr, va);
    }
    if (guest_ttbr0) ttbr = guest_ttbr0;
    else hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR0_EL1, &ttbr);
    uint64_t tcr = 0;
    hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TCR_EL1, &tcr);
    uint32_t t0sz = (uint32_t)(tcr & 0x3fULL);
    uint32_t tg0 = (uint32_t)((tcr >> 14) & 3ULL);
    if (tg0 == 2U && t0sz >= 28U && t0sz <= 38U) return va_to_pa_l2(ttbr, va);
    return vphone_hv_va_to_pa(ttbr, va);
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
    if (n) hv_vcpus_exit(list, n);
}

void vphone_hv_kick_peer_cpus_for_l1(uint32_t self_id, uint64_t target_l1, bool broadcast) {
    vphone_hv_kick_peer_cpus_for_l1s(self_id, target_l1 ? &target_l1 : NULL, target_l1 ? 1U : 0U, broadcast);
}

static inline void publish_va_ring(uint64_t target_l1, uint64_t va, uint32_t npages) {
    /* Paired pre-publish (pending) and post-publish (done) counters prevent torn reader snapshots. */
    uint32_t eidx = 0;
    if (target_l1 == 1ULL) {
        vphone_shadow_bump_shared_l2_gen();
        atomic_fetch_add_explicit(&vphone_hv_g_shared_va_pending, 1ULL, memory_order_seq_cst);
    } else {
        eidx = vphone_hv_epoch_idx(target_l1);
        atomic_fetch_add_explicit(&vphone_hv_g_root_va_pending[eidx], 1ULL, memory_order_seq_cst);
    }
    uint64_t s = atomic_fetch_add_explicit(&vphone_hv_g_va_seq, 1ULL, memory_order_acq_rel);
    va_ring_ent_t *e = &g_va_ring[s & (VA_RING_SZ - 1U)];
    atomic_store_explicit(&e->tag, 0, memory_order_relaxed);
    atomic_store_explicit(&e->l1, target_l1, memory_order_relaxed);
    atomic_store_explicit(&e->va, va, memory_order_relaxed);
    atomic_store_explicit(&e->npages, npages ? npages : 1U, memory_order_relaxed);
    atomic_store_explicit(&e->tag, s + 1ULL, memory_order_release);
    if (target_l1 == 1ULL) {
        atomic_fetch_add_explicit(&vphone_hv_g_shared_va_done, 1ULL, memory_order_release);
    } else {
        atomic_fetch_add_explicit(&vphone_hv_g_root_va_done[eidx], 1ULL, memory_order_release);
    }
}

void vphone_hv_publish_user_range(uint64_t root_pa, uint64_t va, uint32_t npages, uint64_t al1, uint64_t *kick_l1, bool *kick_bcast) {
    uint32_t np_count = npages & ~VPHONE_VA_RING_TABLE_OP;
    uint32_t np_flags = npages & VPHONE_VA_RING_TABLE_OP;
    if (np_count == 0U) np_count = 1U;
    uint64_t l2_pa = vphone_hv_guest_l1_to_l2(root_pa, va);
    uint64_t owner = l2_pa ? vphone_shadow_get_l2_owner(l2_pa) : 0;
    bool is_nested = atomic_load_explicit(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(root_pa)], memory_order_acquire) != 0 ||
                     (owner != 0 && owner != root_pa) ||
                     (al1 && root_pa != al1 && l2_pa && vphone_hv_guest_l1_to_l2(al1, va) == l2_pa);
    if (!is_nested && np_count > 1U) {
        uint64_t end_va = va + (uint64_t)(np_count - 1U) * VPHONE_PAGE_SZ;
        if ((va >> 36) != (end_va >> 36)) {
            uint64_t l2_end = vphone_hv_guest_l1_to_l2(root_pa, end_va);
            uint64_t o_end = l2_end ? vphone_shadow_get_l2_owner(l2_end) : 0;
            if ((o_end != 0 && o_end != root_pa) || (al1 && root_pa != al1 && l2_end && vphone_hv_guest_l1_to_l2(al1, end_va) == l2_end))
                is_nested = true;
        }
    }
    if (is_nested) {
        atomic_store_explicit(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(root_pa)], 1, memory_order_release);
        publish_va_ring(1ULL, va, np_count | np_flags);
        *kick_bcast = true;
    } else {
        publish_va_ring(root_pa, va, np_count | np_flags);
        if (!*kick_l1 || *kick_l1 == root_pa) *kick_l1 = root_pa;
        else *kick_bcast = true;
    }
}

static inline vphone_hv_root_cache_ent_t *root_cache_slot_for_insert(vphone_hv_ap_cpu_t *cpu, uint64_t root_pa) {
    uint32_t set = (uint32_t)((root_pa >> 14) & (ROOT_CACHE_SETS - 1U));
    for (uint32_t w = 0; w < ROOT_CACHE_WAYS; w++)
        if (cpu->root_cache[set][w].guest_l1 == root_pa || cpu->root_cache[set][w].guest_l1 == 0)
            return &cpu->root_cache[set][w];
    uint32_t victim = (cpu->root_cache_rr[set]++) & (ROOT_CACHE_WAYS - 1U);
    return &cpu->root_cache[set][victim];
}

uint64_t vphone_hv_sync_cpu_shadow_full(vphone_hv_ap_cpu_t *cpu, uint64_t root_pa, bool *out_tlbi) {
    if (cpu->last_sprr0 != cpu->gxf.normal_sprr_perm_el0 || cpu->last_sprr1 != cpu->gxf.normal_sprr_perm_el1)
        cpu->sprr_gen++;
    /* Register root and publish active L1 before sampling epochs/ring so concurrent writers
     * (including SPTM_RETYPE) cannot miss epoch bumps or kicking us. */
    vphone_shadow_mark_known_root(root_pa);
    atomic_store_explicit(&vphone_hv_g_ap_active_l1[cpu->cpu_id], root_pa, memory_order_seq_cst);
    uint32_t eidx = vphone_hv_epoch_idx(root_pa);
    uint64_t ep = atomic_load_explicit(&vphone_hv_g_root_epoch[eidx], memory_order_acquire),
             nfseq = atomic_load_explicit(&vphone_hv_g_nested_full_seq, memory_order_acquire),
             r_done = atomic_load_explicit(&vphone_hv_g_root_va_done[eidx], memory_order_acquire),
             s_done = atomic_load_explicit(&vphone_hv_g_shared_va_done, memory_order_acquire),
             vseq = atomic_load_explicit(&vphone_hv_g_va_seq, memory_order_acquire),
             r_pending = atomic_load_explicit(&vphone_hv_g_root_va_pending[eidx], memory_order_acquire),
             s_pending = atomic_load_explicit(&vphone_hv_g_shared_va_pending, memory_order_acquire);
    uint64_t sr = vphone_shadow_sync_full(cpu->shadow, root_pa, cpu->gxf.normal_sprr_perm_el0, cpu->gxf.normal_sprr_perm_el1, out_tlbi);
    cpu->gxf.active_shadow_guest_l1 = sr ? root_pa : 0; cpu->gxf.active_shadow_root_pa = sr;
    if (!sr) atomic_store_explicit(&vphone_hv_g_ap_active_l1[cpu->cpu_id], 0, memory_order_seq_cst);
    if (sr) {
        uint64_t rv = (r_done == r_pending) ? r_done : ~0ULL;
        uint64_t sv = (s_done == s_pending) ? s_done : ~0ULL;
        cpu->last_root_epoch = ep; cpu->last_nested_full_seq = nfseq;
        cpu->last_va_seq = vseq; cpu->last_root_va_seq = rv; cpu->last_shared_va_seq = sv;
        cpu->last_sprr0 = cpu->gxf.normal_sprr_perm_el0; cpu->last_sprr1 = cpu->gxf.normal_sprr_perm_el1;
        vphone_hv_root_cache_ent_t *rc = root_cache_slot_for_insert(cpu, root_pa);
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
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&e->tag, memory_order_relaxed) != s + 1ULL) return false;
        if (el1 != root_pa && el1 != 1ULL) continue;
        bool table_op = (enp & VPHONE_VA_RING_TABLE_OP) != 0U;
        uint32_t enp_count = enp & ~VPHONE_VA_RING_TABLE_OP;
        if (enp_count == 0U) enp_count = 1U;
        bool vt = false;
        if (!vphone_shadow_sync_range(cpu->shadow, root_pa, eva, enp_count,
                                      cpu->gxf.normal_sprr_perm_el0,
                                      cpu->gxf.normal_sprr_perm_el1, &vt)) {
            if (vt) vphone_hv_tlbi_merge(out_tlbi, out_va, TLBI_ALL, 0);
            return false;
        }
        if (vt) {
            uint8_t k = (el1 == 1ULL) ? TLBI_ALL : ((!table_op && enp_count <= 1U) ? TLBI_VA : TLBI_ASID);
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
    if (sr != prev_sr) {
        uint64_t asid = cpu->gxf.guest_ttbr0_el1 & 0xffff000000000000ULL;
        hv_vcpu_set_sys_reg(cpu->vcpu, HV_SYS_REG_TTBR0_EL1,
                            sr ? (asid | sr) : cpu->gxf.guest_ttbr0_el1);
        ft = true;
    }
    if (ft) vphone_hv_tlbi_merge(out_tlbi, out_va, TLBI_ALL, 0);
}

void vphone_hv_sync_cpu_shadow_incremental(vphone_hv_ap_cpu_t *cpu, uint64_t al1, uint8_t *out_tlbi, uint64_t *out_va) {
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
            vphone_hv_root_cache_ent_t *rc = vphone_hv_root_cache_lookup(cpu, al1);
            if (rc) rc->va_seq = vseq;
            return;
        }
        if (vphone_hv_drain_va_ring_for_root(cpu, al1, cpu->last_va_seq, vseq, out_tlbi, out_va)) {
            cpu->last_va_seq = vseq;
            if (r_done == r_pending) cpu->last_root_va_seq = r_done;
            if (s_done == s_pending) cpu->last_shared_va_seq = s_done;
            vphone_hv_root_cache_ent_t *rc = vphone_hv_root_cache_lookup(cpu, al1);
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
        uint64_t sct1 = 0, tt1 = 0, ret_cpsr = 0;
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &sct1); hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR1_EL1, &tt1);
        hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &ret_cpsr);
        bool stub_ok = (sct1 & 1ULL) && (ret_cpsr & 0xfULL) && vctx->tlbi_stub_pa && !vphone_hv_t_cpu->gxf.pending_tlbi_ret_pc;
        if (stub_ok && vphone_hv_t_cpu->tlbi_stub_tt1 != tt1) {
            if (vphone_hv_va_to_pa(tt1, vctx->tlbi_stub_va) == vctx->tlbi_stub_pa) vphone_hv_t_cpu->tlbi_stub_tt1 = tt1;
            else stub_ok = false;
        }
        if (stub_ok) {
            vphone_hv_t_cpu->gxf.pending_tlbi_ret_pc = ret_pc; vphone_hv_t_cpu->gxf.pending_tlbi_cpsr = ret_cpsr;
            hv_vcpu_set_reg(vcpu, HV_REG_CPSR, ret_cpsr | 0xc0ULL);
            uint64_t asid = vphone_hv_t_cpu->gxf.guest_ttbr0_el1 & 0xffff000000000000ULL;
            if (tlbi_kind == TLBI_VA && asid != 0) {
                vphone_hv_t_cpu->gxf.pending_tlbi_x0 = vphone_hv_get_gpr(0); vphone_hv_t_cpu->gxf.pending_tlbi_restore_x0 = true;
                hv_vcpu_set_reg(vcpu, HV_REG_X0, asid | ((tlbi_va >> 12) & 0xfffffffffffULL));
                hv_vcpu_set_reg(vcpu, HV_REG_PC, vctx->tlbi_stub_va + 20ULL);
            } else if (tlbi_kind == TLBI_ASID && asid != 0) {
                vphone_hv_t_cpu->gxf.pending_tlbi_x0 = vphone_hv_get_gpr(0); vphone_hv_t_cpu->gxf.pending_tlbi_restore_x0 = true;
                hv_vcpu_set_reg(vcpu, HV_REG_X0, asid);
                hv_vcpu_set_reg(vcpu, HV_REG_PC, vctx->tlbi_stub_va + 40ULL);
            } else {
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
    uint32_t eidx = vphone_hv_epoch_idx(root_pa);
    uint64_t ep = atomic_load_explicit(&vphone_hv_g_root_epoch[eidx], memory_order_acquire),
             nfseq = atomic_load_explicit(&vphone_hv_g_nested_full_seq, memory_order_acquire);
    if (ep == cpu->last_root_epoch && nfseq == cpu->last_nested_full_seq) {
        uint64_t r_done = atomic_load_explicit(&vphone_hv_g_root_va_done[eidx], memory_order_acquire),
                 s_done = atomic_load_explicit(&vphone_hv_g_shared_va_done, memory_order_acquire),
                 vseq = atomic_load_explicit(&vphone_hv_g_va_seq, memory_order_acquire),
                 r_pending = atomic_load_explicit(&vphone_hv_g_root_va_pending[eidx], memory_order_acquire),
                 s_pending = atomic_load_explicit(&vphone_hv_g_shared_va_pending, memory_order_acquire);
        bool drained = (vseq == cpu->last_va_seq);
        if (!drained && r_done == r_pending && r_done == cpu->last_root_va_seq &&
            s_done == s_pending && s_done == cpu->last_shared_va_seq) {
            cpu->last_va_seq = vseq;
            vphone_hv_root_cache_ent_t *rc = vphone_hv_root_cache_lookup(cpu, root_pa);
            if (rc) rc->va_seq = vseq;
            drained = true;
        } else if (!drained && vphone_hv_drain_va_ring_for_root(cpu, root_pa, cpu->last_va_seq, vseq, out_tlbi, out_va)) {
            cpu->last_va_seq = vseq;
            if (r_done == r_pending) cpu->last_root_va_seq = r_done;
            if (s_done == s_pending) cpu->last_shared_va_seq = s_done;
            vphone_hv_root_cache_ent_t *rc = vphone_hv_root_cache_lookup(cpu, root_pa);
            if (rc) {
                rc->va_seq = vseq;
                if (r_done == r_pending) rc->root_va_seq = r_done;
                if (s_done == s_pending) rc->shared_va_seq = s_done;
            }
            drained = true;
        }
        bool st = false;
        if (drained && vphone_shadow_sync_sprr(cpu->shadow, root_pa, cpu->gxf.normal_sprr_perm_el0, cpu->gxf.normal_sprr_perm_el1, &st)) {
            if (st) vphone_hv_tlbi_merge(out_tlbi, out_va, TLBI_ALL, 0);
            if (cpu->last_sprr0 != cpu->gxf.normal_sprr_perm_el0 || cpu->last_sprr1 != cpu->gxf.normal_sprr_perm_el1)
                cpu->sprr_gen++;
            cpu->last_sprr0 = cpu->gxf.normal_sprr_perm_el0; cpu->last_sprr1 = cpu->gxf.normal_sprr_perm_el1;
            vphone_hv_root_cache_ent_t *rc = vphone_hv_root_cache_lookup(cpu, root_pa);
            if (rc) {
                rc->sprr_gen = cpu->sprr_gen;
                rc->sprr0 = cpu->last_sprr0;
                rc->sprr1 = cpu->last_sprr1;
            }
            return;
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
    for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++)
        atomic_store(&vphone_hv_g_ap_in_gxf[c], 0);
}
