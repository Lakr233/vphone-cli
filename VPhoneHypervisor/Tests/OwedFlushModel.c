/* Random interleaving of SPTM calls on several vCPUs with modelled TLBs, over the real shadow and debt code. */
#define _DARWIN_C_SOURCE
#include "../vphone_hv_main_internal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define NCPU_MAX 6
#define NROOT 3          /* processes; root index NROOT is the shared region's own root */
#define NSLOT 4          /* slots 0..2 private, slot 3 shared */
#define SHSLOT 3
#define NPG 6
#define PAGES (NSLOT * NPG)
/* The rule of vphone-hv, and two that are wrong on purpose: no debt is taken over, and a call for a table takes none
 * over and does not flush either if it finds nothing left to change. The second shows that the model notices a table call
 * that does nothing, not that both protections are needed: each of them is enough in scene 3. */
enum { RULE_REAL, RULE_NONE, RULE_TABLE, NRULE };

static const uint64_t B = VPHONE_DRAM_BASE, SZ = 96ULL << 20, SHIPA = VPHONE_DRAM_BASE + 0x10000000ULL;
static const uint64_t RW = 0x2010002030100000ULL, RO = 0x2010002020100000ULL, P1 = 0x2020a52a302abaf5ULL;
static uint8_t *ram; static vphone_shadow_t *sh;
static uint64_t seed; static uint32_t ncpu = 4, rule, stub_mode; static uint64_t kicks[NCPU_MAX];
static uint64_t rnd(void) { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return seed * 0x2545F4914F6CDD1DULL >> 16; }
static uint64_t noted(void) { uint32_t a, b; uint64_t x, t = 0; vphone_shadow_get_stats(sh, &a, &x, &x, &x, &x, &t, &b); return t; }
#define R(n) ((uint32_t)(rnd() % (n)))

hv_return_t hv_vcpu_get_reg(hv_vcpu_t v, hv_reg_t r, uint64_t *x) { (void)v; (void)r; *x = 0; return 0; }
hv_return_t hv_vcpu_set_reg(hv_vcpu_t v, hv_reg_t r, uint64_t x) { (void)v; (void)r; (void)x; return 0; }
hv_return_t hv_vcpu_get_sys_reg(hv_vcpu_t v, hv_sys_reg_t r, uint64_t *x) { (void)v; (void)r; *x = 0; return 0; }
hv_return_t hv_vcpu_set_sys_reg(hv_vcpu_t v, hv_sys_reg_t r, uint64_t x) { (void)v; (void)r; (void)x; return 0; }
hv_return_t hv_vcpus_exit(hv_vcpu_t *v, uint32_t n) { for (uint32_t i = 0; i < n; i++) kicks[v[i] - 1] = 1; return 0; }

static uint64_t rootpa(uint32_t r) { return B + 0x100000ULL + r * 0x4000ULL; }
static uint64_t l2pa(uint32_t r) { return B + 0x120000ULL + r * 0x4000ULL; }
static uint64_t l3pa(uint32_t r, uint32_t s) { return s == SHSLOT ? B + 0x13c000ULL : B + 0x140000ULL + (r * 4U + s) * 0x4000ULL; }
static uint64_t vaof(uint32_t p) { return ((uint64_t)(p / NPG) << 25) + ((uint64_t)(p % NPG + 1U) << 14); }
static uint64_t *gp(uint64_t pa) { return (uint64_t *)(ram + (pa - B)); }
/* key of a translation: private per root, shared once */
static uint32_t keyof(uint32_t r, uint32_t p) { return (p / NPG == SHSLOT ? NROOT : r) * PAGES + p; }
#define NKEY ((NROOT + 1) * PAGES)
static uint64_t ver[NKEY], floorv[NKEY]; static uint8_t locked[NKEY], xlock[NKEY]; static bool table_gone[NROOT][NSLOT];
#define DP0 1024U
#define NDP 4096U
static struct { uint32_t key; uint64_t ver; } dp[NDP]; static uint32_t dpn;

typedef struct { uint64_t e[NROOT + 1][PAGES]; } tlb_t; /* by ASID (root + 1) */
static tlb_t tlb[NCPU_MAX];
enum { GUEST, SPTM, PUB, SYNC, FLUSH, SETTLE };
typedef struct { uint32_t r, p, n; bool table; } item_t;
typedef struct {
    int st; uint32_t root; bool ro;
    item_t it[6]; uint32_t nit, mod, pub; bool call, retype, unmap_table, map_table; uint32_t keys[40]; uint64_t kver[40]; uint32_t nk;
    uint8_t tk; uint64_t tva; uint64_t kl[16]; uint32_t nkl; bool bc; uint8_t fk; uint64_t fva; bool instub;
} cs_t;
static cs_t cs[NCPU_MAX];
static uint64_t bad, uses, calls, flushes[8], taken;
static uint32_t stall[NCPU_MAX], slow = 6, noise = 1, trace;
static bool strict; /* a table goes only when no call for one of its pages is on its way (XNU 12377) */
/* The last events, printed with the first error of a rule that has to hold. */
static struct { uint8_t c, what, k; uint32_t a, b; uint64_t va; } logv[64]; static uint64_t logn; static bool scripted, script_unmaps;
static void note(uint32_t c, char what, uint8_t k, uint64_t va, uint32_t a, uint32_t b) { logv[logn++ % 64U] = (__typeof__(logv[0])){(uint8_t)c, (uint8_t)what, k, a, b, va}; }
static void dump(void) {
    if (!trace) return;
    trace--;
    for (uint64_t i = logn > 64 ? logn - 64 : 0; i < logn; i++)
        printf("    cpu%u %c kind %u va %llx %u %u\n", logv[i % 64].c, logv[i % 64].what, logv[i % 64].k, (unsigned long long)logv[i % 64].va, logv[i % 64].a, logv[i % 64].b);
}

static uint64_t newleaf(uint32_t key) {
    for (;;) {
        uint32_t i = dpn++ % NDP; uint64_t pa = B + (uint64_t)(DP0 + i) * VPHONE_PAGE_SZ; bool used = false;
        for (uint32_t c = 0; c < ncpu && !used; c++) for (uint32_t a = 0; a < NROOT && !used; a++) for (uint32_t p = 0; p < PAGES; p++)
            if ((tlb[c].e[a][p] & 0x0000ffffffffc000ULL) == pa) { used = true; break; }
        for (uint32_t r = 0; r < NROOT && !used; r++) for (uint32_t p = 0; p < PAGES; p++)
            if ((gp(l3pa(r, p / NPG))[p % NPG + 1U] & 0x0000ffffffffc000ULL) == pa) { used = true; break; }
        if (used) continue;
        dp[i].key = key; dp[i].ver = ver[key];
        return pa | 3ULL | (1ULL << 10) | (1ULL << 6) | (1ULL << 7) | (1ULL << 53);
    }
}
static void ev(const char *fmt, uint32_t c, uint32_t p, uint64_t a, uint64_t b) {
    if (rule == RULE_REAL && bad < 4 && !scripted) printf(fmt, c, p, (unsigned long long)a, (unsigned long long)b);
}
static void walk(uint32_t c, uint32_t p, bool use) {
    vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[c]; uint32_t r = cs[c].root;
    uint64_t *e = &tlb[c].e[r][p];
    bool hit = (*e & 3ULL) != 0;
    if (!hit) { uint64_t v = vphone_shadow_lookup_pte(sh, cpu->gxf.active_shadow_root_pa, vaof(p)); if ((v & 3ULL) == 3ULL) *e = v; }
    if (!use || !(*e & 3ULL)) return;
    uses++;
    uint32_t i = (uint32_t)(((*e & 0x0000ffffffffc000ULL) - B) / VPHONE_PAGE_SZ) - DP0;
    uint32_t k = keyof(r, p);
    if (i >= NDP || dp[i].key != k) { ev("  cpu%u page %u: wrong mapping %llx %llu\n", c, p, *e, i < NDP ? dp[i].key : 0); bad++; *e = 0; }
    else if (dp[i].ver < floorv[k]) {
        ev(hit ? "  cpu%u page %u: stale TLB entry, version %llu, the call for %llu is complete\n"
               : "  cpu%u page %u: stale shadow entry, version %llu, the call for %llu is complete\n", c, p, dp[i].ver, floorv[k]);
        dump(); bad++; *e = 0;
    }
}
static void do_tlbi(uint32_t c, uint8_t k, uint64_t va) {
    flushes[k]++; note(c, 'F', k, va, cs[c].root, 0);
    for (uint32_t t = 0; t < ncpu; t++) {
        if (k <= TLBI_ALL && t != c) continue;
        for (uint32_t a = 0; a < NROOT; a++) for (uint32_t p = 0; p < PAGES; p++) {
            bool m = k == TLBI_ALL || k == TLBI_ALL_IS || (k == TLBI_VAA_IS && vaof(p) == va) ||
                     ((k == TLBI_ASID || k == TLBI_ASID_IS) && a == cs[c].root) || (k == TLBI_VA && a == cs[c].root && vaof(p) == va);
            if (m) tlb[t].e[a][p] = 0;
        }
    }
}
static void touch(cs_t *s, uint32_t k) { ver[k]++; s->keys[s->nk] = k; s->kver[s->nk++] = ver[k]; }
static void finish(uint32_t c) {
    cs_t *s = &cs[c];
    if (s->call) {
        for (uint32_t i = 0; i < s->nk; i++) {
            if (s->kver[i] > floorv[s->keys[i]]) floorv[s->keys[i]] = s->kver[i];
            if (s->it[0].table) xlock[s->keys[i]] = 0; else locked[s->keys[i]]--;
        }
        /* The call is over: whoever runs guest code now may use any of its pages at once. */
        s->st = GUEST; note(c, 'E', 0, 0, s->nk, 0);
        for (uint32_t i = 0; i < s->nk; i++) for (uint32_t t = 0; t < ncpu; t++) {
            uint32_t k = s->keys[i], p = k % PAGES;
            if (cs[t].st == GUEST && keyof(cs[t].root, p) == k) walk(t, p, true);
        }
        s->call = false; s->nk = 0;
    }
    s->st = GUEST; s->instub = false;
}
/* what vphone_hv_arm_tlbi_or_jump does with a flush: guarded or stub busy -> kept for later */
static void arm(uint32_t c, uint8_t k, uint64_t va) {
    vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[c]; cs_t *s = &cs[c];
    if (k == TLBI_NONE) { if (s->st != FLUSH && s->st != SETTLE) finish(c); return; }
    if (s->st == FLUSH || s->st == SETTLE) { vphone_hv_tlbi_merge(&cpu->gxf.deferred_tlbi, &cpu->gxf.deferred_tlbi_va, k, va); return; }
    s->fk = k; s->fva = va; s->st = FLUSH; stall[c] = (scripted || R(slow)) ? 0 : R(80); /* the host may run this vCPU late */
    if (k == TLBI_ALL || k == TLBI_ALL_IS) {
        if (++cpu->asid_tlb_epoch == 0) cpu->asid_tlb_epoch = 1;
        cpu->asid_arena_gen = vphone_shadow_arena_gen(sh);
        cpu->asid_tlb_state[s->root + 1U] = ((uint32_t)cpu->asid_tlb_epoch << 16) | vphone_shadow_root_tag(sh, cpu->gxf.active_shadow_root_pa);
    }
}
static void sync_root(uint32_t c, uint8_t *k, uint64_t *va, bool sw) {
    vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[c]; uint64_t root = rootpa(cs[c].root);
    if (sw) { /* The TTBR0 trap flushes for another root only if the ASID was used with another one. */
        uint64_t ek = vphone_shadow_eff_perm_key(cpu->gxf.normal_sprr_perm_el0, cpu->gxf.normal_sprr_perm_el1);
        for (uint32_t a = 0; a < ROOT_CACHE_SETS; a++) for (uint32_t w = 0; w < ROOT_CACHE_WAYS; w++) {
            vphone_hv_root_cache_ent_t *e = &cpu->root_cache[a][w];
            if (e->guest_l1 == root && vphone_shadow_eff_perm_key(e->sprr0, e->sprr1) == ek) cpu->gxf.active_shadow_root_pa = e->shadow_root;
        }
    }
    vphone_hv_sync_cpu_shadow_sprr(cpu, root, k, va);
}
static void kladd(cs_t *s, uint64_t l) {
    if (!l) return;
    for (uint32_t i = 0; i < s->nkl; i++) if (s->kl[i] == l) return;
    if (s->nkl < 16) s->kl[s->nkl++] = l; else s->bc = true;
}
static void enter_sptm(uint32_t c) {
    cs_t *s = &cs[c]; vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[c];
    cpu->gxf.guarded = 1; atomic_store(&vphone_hv_g_ap_in_gxf[c], 1);
    s->call = true; s->tk = TLBI_NONE; s->tva = 0; s->nkl = 0; s->bc = false; s->st = SPTM; calls++;
}
static void begin_call(uint32_t c) {
    cs_t *s = &cs[c]; s->nit = s->mod = s->pub = 0; s->nk = 0; s->retype = s->unmap_table = s->map_table = false;
    uint32_t kind = R(100), r = R(NROOT);
    if (R(100) < 70) r = s->root;
    if (kind < 80) {
        uint32_t n = kind < 60 ? 1 : 2 + R(3);
        for (uint32_t i = 0; i < n; i++) {
            uint32_t rr = (n > 1 && R(2)) ? R(NROOT) : r, sl = R(NSLOT), p = R(NPG), len = (kind >= 45 && kind < 60) ? 1 + R(NPG - p) : 1; bool ok = true;
            const cs_t *o = &cs[R(ncpu)];
            if (R(3) == 0 && o != s && o->call && !o->it[0].table) { /* the same pages as another CPU, or a range around them */
                const item_t *x = &o->it[R(o->nit)]; rr = x->r; sl = x->p / NPG; p = x->p % NPG; len = x->n;
                if (p && R(2)) { p--; len++; }
            }
            if (sl == SHSLOT) rr = NROOT; else if (rr == NROOT || table_gone[rr][sl]) continue;
            for (uint32_t j = 0; j < len; j++) if (xlock[keyof(rr, sl * NPG + p + j)]) ok = false;
            for (uint32_t q = 0; q < s->nit; q++) if (s->it[q].r == rr && p < s->it[q].p % NPG + s->it[q].n && s->it[q].p % NPG < p + len && s->it[q].p / NPG == sl) ok = false;
            if (!ok) continue;
            for (uint32_t j = 0; j < len; j++) locked[keyof(rr, sl * NPG + p + j)]++;
            s->it[s->nit++] = (item_t){rr, sl * NPG + p, len, false};
        }
    } else {
        uint32_t sl = R(SHSLOT); bool ok = true;
        for (uint32_t j = 0; j < NPG; j++) if (xlock[keyof(r, sl * NPG + j)]) ok = false;
        /* A leaf call may still be on its way out, but all its writes are done. */
        for (uint32_t o = 0; o < ncpu; o++) if (cs[o].st == SPTM) for (uint32_t q = 0; q < cs[o].nit; q++) if (cs[o].it[q].r == r && cs[o].it[q].p / NPG == sl) ok = false;
        if (strict) for (uint32_t j = 0; j < NPG; j++) if (locked[keyof(r, sl * NPG + j)]) ok = false;
        if (!ok) return;
        for (uint32_t j = 0; j < NPG; j++) xlock[keyof(r, sl * NPG + j)] = 1;
        s->it[s->nit++] = (item_t){r, sl * NPG, NPG, true};
        if (!table_gone[r][sl]) s->unmap_table = true; else if (gp(l3pa(r, sl))[0] == 1) s->retype = true; else s->map_table = true;
    }
    if (!s->nit) return;
    enter_sptm(c);
}
static void modify(cs_t *s) {
    item_t *t = &s->it[s->mod++]; note((uint32_t)(s - cs), 'M', s->unmap_table ? 1 : s->retype ? 2 : s->map_table ? 3 : 0, vaof(t->p), t->r, t->n); uint32_t sl = t->p / NPG; uint64_t *l3 = gp(l3pa(t->r, sl)), *l2 = gp(l2pa(t->r));
    if (s->unmap_table) { l2[sl] = 0; l3[0] = 1; /* marks: to be retyped */ table_gone[t->r][sl] = true; for (uint32_t j = 0; j < NPG; j++) touch(s, keyof(t->r, t->p + j)); return; }
    if (s->retype) { memset(l3, 0, 16384); for (uint32_t j = 0; j < NPG; j++) touch(s, keyof(t->r, t->p + j)); return; }
    if (s->map_table) { l2[sl] = l3pa(t->r, sl) | 3ULL; table_gone[t->r][sl] = false; for (uint32_t j = 0; j < NPG; j++) touch(s, keyof(t->r, t->p + j)); return; }
    bool unmap = scripted ? script_unmaps : R(3) == 0;
    for (uint32_t j = 0; j < t->n; j++) { uint32_t k = keyof(t->r, t->p + j); touch(s, k); l3[(t->p + j) % NPG + 1U] = unmap ? 0ULL : newleaf(k); }
}
static void do_retype(uint32_t c, uint64_t x0) {
    cs_t *s = &cs[c]; vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[c];
    uint64_t own = vphone_shadow_get_l2_owner(x0), io = 0; uint32_t inv = vphone_shadow_invalidate_pa(cpu->shadow, x0, &io);
    vphone_shadow_clear_l2_owner(x0);
    if (own && own != 1) { atomic_fetch_add(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(own)], 1); kladd(s, own); }
    if (io && io != own) { atomic_fetch_add(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(io)], 1); kladd(s, io); }
    if (own == 1 || (inv & VPHONE_SHADOW_INV_SHARED)) { if (!(inv & VPHONE_SHADOW_INV_SHARED)) vphone_shadow_bump_shared_l2_gen(); atomic_fetch_add(&vphone_hv_g_nested_full_seq, 1); s->bc = true; }
    if (inv || own) vphone_hv_tlbi_merge(&s->tk, &s->tva, TLBI_ALL_IS, 0);
}
static void step(uint32_t c) {
    cs_t *s = &cs[c]; vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[c]; vphone_hv_t_cpu = cpu;
    if (stall[c]) { stall[c]--; return; }
    if (!scripted && R(4) == 0) walk(c, R(PAGES), false); /* the hardware may walk at any time */
    switch (s->st) {
    case GUEST: {
        uint8_t k = TLBI_NONE; uint64_t va = 0; uint32_t w = R(100);
        assert(!cpu->gxf.guarded && cpu->gxf.deferred_tlbi == TLBI_NONE);
        if (kicks[c] && w < 40) { kicks[c] = 0; vphone_hv_sync_cpu_shadow_incremental(cpu, rootpa(s->root), &k, &va); arm(c, k, va); }
        else if (w < 75) walk(c, R(PAGES), true);
        else if (w < 76 + 2 * noise) { s->root = R(NROOT); cpu->gxf.guest_ttbr0_el1 = ((uint64_t)(s->root + 1U) << 48) | rootpa(s->root); sync_root(c, &k, &va, true); arm(c, k, va); }
        else if (w < 76 + 3 * noise) { s->ro = !s->ro; cpu->gxf.normal_sprr_perm_el0 = s->ro ? RO : RW; sync_root(c, &k, &va, false); arm(c, k, va); }
        else begin_call(c);
        break; }
    case SPTM: if (s->mod < s->nit) modify(s); else s->st = PUB; break;
    case PUB:
        if (s->pub < s->nit) {
            item_t *t = &s->it[s->pub++]; uint64_t kl = 0, al1 = cpu->gxf.active_shadow_guest_l1, x0 = t->r == NROOT ? rootpa(NROOT) : rootpa(t->r);
            if (s->retype) do_retype(c, l3pa(t->r, t->p / NPG));
            else {
                uint64_t from = t->table ? vaof(t->p) & ~0x1ffffffULL : vaof(t->p), n0 = noted(), v1 = 0;
                uint32_t np = t->table ? (1U | VPHONE_VA_RING_TABLE_OP) : t->n;
                uint8_t k1 = TLBI_NONE;
                vphone_hv_publish_user_range(x0, from, np, al1, &kl, &s->bc, &k1, &v1);
                if (rule != RULE_TABLE || !t->table || noted() != n0) vphone_hv_tlbi_merge(&s->tk, &s->tva, k1, v1);
                kladd(s, kl); note(c, t->table ? 'T' : 'P', s->tk, from, t->n, (uint32_t)(noted() - n0));
            }
        } else s->st = SYNC;
        break;
    case SYNC:
        cpu->gxf.guarded = 0; atomic_store(&vphone_hv_g_ap_in_gxf[c], 0);
        if (cpu->gxf.active_shadow_guest_l1) vphone_hv_sync_cpu_shadow_incremental(cpu, cpu->gxf.active_shadow_guest_l1, &s->tk, &s->tva);
        if (s->nkl || s->bc) vphone_hv_kick_peer_cpus_for_l1s(c, s->kl, s->nkl, s->bc);
        if (rule == RULE_REAL || (rule == RULE_TABLE && !s->it[0].table)) {
            uint8_t before = s->tk; uint64_t bva = s->tva;
            vphone_hv_tlbi_merge_owed_by_peers(c, &s->tk, &s->tva);
            if (s->tk != before || s->tva != bva) taken++;
        }
        vphone_hv_tlbi_merge(&s->tk, &s->tva, cpu->gxf.deferred_tlbi, cpu->gxf.deferred_tlbi_va);
        cpu->gxf.deferred_tlbi = TLBI_NONE; cpu->gxf.deferred_tlbi_va = 0;
        arm(c, s->tk, s->tva);
        break;
    case FLUSH: case SETTLE:
        if (stub_mode && kicks[c] && R(2)) { /* a kick while the CPU is in the stub */
            uint8_t k = TLBI_NONE; uint64_t va = 0; kicks[c] = 0;
            vphone_hv_sync_cpu_shadow_incremental(cpu, cpu->gxf.active_shadow_guest_l1, &k, &va); arm(c, k, va); break;
        }
        if (s->st == FLUSH) { do_tlbi(c, s->fk, s->fva); s->st = SETTLE; break; }
        if (cpu->gxf.deferred_tlbi != TLBI_NONE) {
            uint8_t k = cpu->gxf.deferred_tlbi; uint64_t va = cpu->gxf.deferred_tlbi_va;
            cpu->gxf.deferred_tlbi = TLBI_NONE; cpu->gxf.deferred_tlbi_va = 0; s->st = SYNC; arm(c, k, va); break;
        }
        vphone_hv_tlbi_settle(c); finish(c); break;
    }
}
static void start(uint32_t cpus, uint64_t with_seed, uint32_t stub, bool one_root) {
    seed = with_seed; ncpu = cpus; stub_mode = stub; bad = 0; logn = 0; dpn = 0;
    memset(ram, 0, 0x400000); memset(tlb, 0, sizeof(tlb)); memset(cs, 0, sizeof(cs)); memset(ver, 0, sizeof(ver)); memset(floorv, 0, sizeof(floorv));
    memset(locked, 0, sizeof(locked)); memset(xlock, 0, sizeof(xlock)); memset(table_gone, 0, sizeof(table_gone));
    memset(kicks, 0, sizeof(kicks)); memset(stall, 0, sizeof(stall)); memset(dp, 0, sizeof(dp));
    vphone_hv_mmu_reset(); vphone_hv_g_smp_cpus = ncpu;
    sh = vphone_shadow_create(ram, B, SZ, SHIPA); assert(sh);
    for (uint32_t r = 0; r <= NROOT; r++) {
        gp(rootpa(r))[0] = l2pa(r) | 3ULL;
        for (uint32_t s = 0; s < NSLOT; s++) if (s == SHSLOT || r < NROOT) gp(l2pa(r))[s] = l3pa(r, s) | 3ULL;
    }
    atomic_store(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(rootpa(NROOT))], 1);
    for (uint32_t c = 0; c < ncpu; c++) {
        vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[c]; memset(cpu, 0, sizeof(*cpu));
        cpu->cpu_id = c; cpu->vcpu = c + 1; cpu->shadow = sh; cpu->asid_tlb_epoch = 1; cpu->asid_arena_gen = vphone_shadow_arena_gen(sh);
        vphone_hv_g_ap_vcpus[c] = c + 1; atomic_store(&vphone_hv_g_ap_active[c], 1); atomic_store(&vphone_hv_g_ap_in_gxf[c], 0);
        cs[c].root = one_root ? 0U : c % NROOT; cpu->gxf.guest_ttbr0_el1 = ((uint64_t)(cs[c].root + 1U) << 48) | rootpa(cs[c].root);
        cpu->gxf.normal_sprr_perm_el0 = RW; cpu->gxf.normal_sprr_perm_el1 = P1; vphone_hv_t_cpu = cpu;
        bool ft = false; uint64_t got = vphone_hv_sync_cpu_shadow_full(cpu, rootpa(cs[c].root), &ft); assert(got); (void)got;
        uint8_t k = 0; uint64_t v = 0; vphone_hv_check_asid_tlb_on_load(cpu, cpu->gxf.guest_ttbr0_el1, cpu->gxf.active_shadow_root_pa, &k, &v);
        vphone_hv_tlbi_settle(c);
    }
}
static void stop(void) {
    for (uint32_t c = 0; c < NCPU_MAX; c++) atomic_store(&vphone_hv_g_ap_active[c], 0);
    vphone_shadow_destroy(sh); sh = NULL;
}
static void enter(uint32_t c, uint32_t r, uint32_t p, uint32_t n, bool table) {
    cs_t *s = &cs[c]; assert(s->st == GUEST);
    s->nit = s->mod = s->pub = s->nk = 0; s->retype = s->map_table = false; s->unmap_table = table;
    for (uint32_t j = 0; j < n; j++) { if (table) xlock[keyof(r, p + j)] = 1; else locked[keyof(r, p + j)]++; }
    s->it[s->nit++] = (item_t){r, p, n, table}; enter_sptm(c);
}
/* The call of s does not name this page, but its caller relies on what other calls did to it. */
static void left_out(cs_t *s, uint32_t k) { locked[k]++; s->keys[s->nk] = k; s->kver[s->nk++] = ver[k]; }
static void until(uint32_t c, int st) { while (cs[c].st != st) step(c); }
static void whole(uint32_t c, uint32_t r, uint32_t p, uint32_t n) { enter(c, r, p, n, false); step(c); until(c, GUEST); }

/* The orders of events that each broken rule must not survive, forced instead of left to chance.
 * U is the CPU whose call returns, X carries the change and stops before its flush, T uses the page. */
enum { U, X, T, V, NSCENE = 17 };
/* Uses up the shadow's active bank. What the ring says about the old bank no longer counts then. */
static void new_bank(void) {
    uint64_t gen = vphone_shadow_arena_gen(sh);
    vphone_hv_t_cpu = &vphone_hv_g_cpu_ctxs[U];
    for (uint64_t perms = 0; perms < 0x10000ULL && vphone_shadow_arena_gen(sh) == gen; perms++)
        for (uint64_t root = 0; root < SZ && vphone_shadow_arena_gen(sh) == gen; root += VPHONE_PAGE_SZ)
            (void)vphone_shadow_sync_full(sh, B + root, (RW & ~0xffffULL) | perms, P1, NULL);
    assert(vphone_shadow_arena_gen(sh) != gen);
    for (uint32_t c = 0; c < ncpu; c++) { /* every CPU loads its root from the new bank, with an empty TLB */
        vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[c]; bool ft = false; vphone_hv_t_cpu = cpu;
        uint64_t got = vphone_hv_sync_cpu_shadow_full(cpu, rootpa(cs[c].root), &ft); assert(got); (void)got;
    }
    for (uint32_t c = 0; c < ncpu; c++) vphone_hv_tlbi_settle(c);
    memset(tlb, 0, sizeof(tlb)); memset(kicks, 0, sizeof(kicks));
}
static uint64_t scene(uint32_t n) {
    start(n == 6 || n == 11 ? 4 : 3, 1, 0, true); scripted = true;
    if (n == 7 || n == 9 || n == 10 || n >= 12) { /* U runs another process, so it does not drain what X writes to the ring for this one. */
        uint8_t k = TLBI_NONE; uint64_t va = 0; vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[U]; vphone_hv_t_cpu = cpu;
        if (n == 9 || n == 10 || n == 16) { gp(l2pa(1U))[SHSLOT] = 0; table_gone[1][SHSLOT] = true; } /* and that process has no entry for the shared table */
        cs[U].root = 1U; cpu->gxf.guest_ttbr0_el1 = (2ULL << 48) | rootpa(1U); sync_root(U, &k, &va, true);
        for (uint32_t c = 0; c < ncpu; c++) vphone_hv_tlbi_settle(c);
    }
    bool shared = n == 1 || n == 9 || n == 10 || n == 16; uint32_t r = shared ? NROOT : 0U, first = shared ? SHSLOT * NPG : 0U; uint64_t told = 0;
    if (n != 2) whole(U, r, first, 1);
    whole(U, r, first + 1, 1); whole(U, r, first + 2, 1);
    if (n == 11) { told = atomic_load(&vphone_hv_g_va_seq); whole(U, r, first + 1, 1); new_bank(); }
    for (uint32_t p = 0; p < 3; p++) { walk(T, first + p, true); assert((tlb[T].e[0][first + p] & 3ULL) || (n == 2 && p == 0)); }
    switch (n) {
    case 0: case 1: /* One page, of a process or of the shared region: X has a call for it as well. */
        enter(X, r, first, 1, false); until(X, PUB);
        enter(U, r, first, 1, false); until(U, PUB);
        until(X, FLUSH); until(U, GUEST); break;
    case 2: /* Two pages. The first was not mapped before, X carries the second. */
        enter(X, r, first + 1, 1, false); until(X, PUB);
        enter(U, r, first, 2, false); until(U, PUB);
        until(X, FLUSH); until(U, GUEST); break;
    case 3: /* X looks for page 0 and finds the whole table gone. */
        enter(X, r, first, 1, false); until(X, PUB);
        enter(U, r, first, NPG, true); until(U, PUB);
        until(X, FLUSH); until(U, GUEST); break;
    case 5: case 7: /* U changes page 1. Before U returns, X removes the whole table and owes the flush for it. */
        enter(U, r, first + 1, 1, false); until(U, PUB);
        enter(X, r, first, NPG, true); until(X, PUB);
        until(X, FLUSH); until(U, GUEST); break;
    case 6: /* The same, but V carries the removal, in a call for page 2, and has flushed when U returns. */
        enter(U, r, first + 1, 1, false); until(U, PUB); enter(V, r, first + 2, 1, false); until(V, PUB);
        enter(X, r, first, NPG, true); until(X, PUB);
        until(V, GUEST); until(U, GUEST); break;
    case 8: case 12: /* One call of U for pages 1 and 2, as a list. U carries the removal itself, with the first of them. In 12 U runs another process, so it does not read its own entry in the ring. */
        enter(U, r, first + 1, 1, false); cs[U].it[cs[U].nit++] = (item_t){r, first + 2, 1, false}; locked[keyof(r, first + 2)]++; until(U, PUB);
        enter(X, r, first, NPG, true); until(X, PUB);
        until(U, GUEST); break;
    case 9: /* U changes a page of the shared region. X takes the shared table out of process 0, which T runs. Nothing is lost: the region's own tables still lead to the page. */
        enter(U, r, first + 1, 1, false); until(U, PUB);
        enter(X, 0U, first, NPG, true); until(X, PUB);
        until(X, FLUSH); until(U, GUEST); break;
    case 10: { /* The same with the way that a call for it takes in the hypervisor when the range is not known: the whole root. */
        enter(U, r, first + 1, 1, false); until(U, PUB);
        uint8_t k = TLBI_NONE; uint64_t va = 0; vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[X]; vphone_hv_t_cpu = cpu;
        gp(l2pa(0))[SHSLOT] = 0; vphone_shadow_bump_l3_dirty_gen(); vphone_shadow_bump_shared_l2_gen();
        atomic_fetch_add(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(rootpa(0))], 1);
        vphone_hv_resync_active_roots_for_shootdown(sh, rootpa(0), false, &k, &va); arm(X, k, va); assert(cs[X].st == FLUSH);
        until(U, GUEST); break; }
    case 16: { /* The same with the way that XNU's call for it, sptm_unnest_region, takes: its range, in the process and in the region. */
        enter(U, r, first + 1, 1, false); until(U, PUB);
        uint8_t k = TLBI_NONE; uint64_t va = 0, kl[16] = {0}; uint32_t nkl = 0; bool bc = false;
        vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[X]; vphone_hv_t_cpu = cpu; gp(l2pa(0))[SHSLOT] = 0;
        cpu->pending_x0 = rootpa(0); cpu->pending_x1 = rootpa(NROOT); cpu->pending_x2 = (uint64_t)SHSLOT << 25; cpu->pending_x3 = 2048;
        vphone_hv_sptm_publish_unnest(cpu, rootpa(0), kl, &nkl, &bc, &k, &va); arm(X, k, va); assert(cs[X].st == FLUSH);
        until(U, GUEST); break; }
    /* X removes page 0. U's call is for page 1 and leaves page 0 out, because its entry is empty already, as XNU does when it
     * write-protects a page or clears its attributes. U runs another process, so the ring tells it nothing about page 0. With no
     * page 1, U would make no call at all, and the window would last until X has flushed under every rule. */
    case 13: case 14: /* In 13 X owes the flush by then. In 14 it is still in its call, where hardware also still has the old translation. */
        script_unmaps = true; enter(X, r, first, 1, false); until(X, PUB); script_unmaps = false; if (n == 13) until(X, FLUSH);
        enter(U, r, first + 1, 1, false); until(U, PUB); left_out(&cs[U], keyof(r, first)); until(U, GUEST); break;
    case 15: /* X removes page 0 and owes the flush. U, which runs another process, maps a new page there. Hardware would let U wait. */
        script_unmaps = true; enter(X, r, first, 1, false); until(X, PUB); script_unmaps = false; until(X, FLUSH);
        whole(U, r, first, 1); break;
    case 11: { /* V reads in the ring about page 1, in a new bank, and is the one that finds the table gone. */
        enter(U, r, first + 2, 1, false); until(U, PUB);
        enter(X, r, first, NPG, true); until(X, PUB);
        uint8_t k = TLBI_NONE; uint64_t va = 0; vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[V]; vphone_hv_t_cpu = cpu;
        bool ok = vphone_hv_drain_va_ring_for_root(cpu, rootpa(0), told, told + 1U, &k, &va); assert(ok); (void)ok;
        arm(V, k, va); assert(cs[V].st == FLUSH); until(V, GUEST); until(U, GUEST); break; }
    default: { /* X syncs the whole root and owes "everything". */
        enter(U, r, first, 1, false); until(U, PUB);
        uint8_t k = TLBI_NONE; uint64_t va = 0; vphone_hv_ap_cpu_t *cpu = &vphone_hv_g_cpu_ctxs[X]; vphone_hv_t_cpu = cpu;
        vphone_shadow_bump_l3_dirty_gen(); atomic_fetch_add(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(rootpa(0))], 1);
        vphone_hv_sync_cpu_shadow_incremental(cpu, rootpa(0), &k, &va); arm(X, k, va); assert(cs[X].st == FLUSH);
        until(U, GUEST); break; }
    }
    uint64_t found = bad; scripted = false; stop();
    return found;
}
int main(int argc, char **argv) {
    uint64_t runs = argc > 1 ? strtoull(argv[1], 0, 0) : 20, steps = argc > 2 ? strtoull(argv[2], 0, 0) : 200000; uint32_t only = argc > 3 ? (uint32_t)atoi(argv[3]) : 99;
    if (argc > 4) slow = (uint32_t)atoi(argv[4]);
    if (argc > 5) noise = (uint32_t)atoi(argv[5]);
    if (argc > 6) strict = atoi(argv[6]) != 0;
    uint64_t firstrun = argc > 7 ? strtoull(argv[7], 0, 0) : 0;
    vphone_hv_reset_globals();
    ram = calloc(1, SZ); assert(ram); vphone_hv_g_ram = ram; vphone_hv_g_dram_base = B; vphone_hv_g_dram_size = SZ;
    static const char *names[] = {"real rule", "no take-over", "table takes none"};
    bool wrong = false;
    /* Which rule must fail in which scene. All fail in 14: that window is known, and hardware has it too. */
    static const bool fails[NRULE][NSCENE] = {
        [RULE_REAL] = {[14] = 1},
        [RULE_NONE] = {[0] = 1, [1] = 1, [2] = 1, [4] = 1, [5] = 1, [7] = 1, [13] = 1, [14] = 1, [15] = 1, [16] = 1},
        [RULE_TABLE] = {[3] = 1, [14] = 1},
    };
    for (rule = 0; rule < NRULE; rule++) {
        printf("%-17s forced:", names[rule]); trace = 0;
        for (uint32_t n = 0; n < NSCENE; n++) {
            uint64_t b = 0, e = 0; b = scene(n); e = fails[rule][n];
            printf(" %s%s", b ? "error" : "ok", (b != 0) == (e != 0) ? "" : " (NOT EXPECTED)");
            if ((b != 0) != (e != 0)) wrong = true;
        }
        puts("");
    }
    for (uint32_t ru = 0; ru < NRULE; ru++) {
        if (only != 99 && only != ru) continue;
        rule = ru; trace = ru == RULE_REAL ? 3 : 0; uint64_t tbad = 0, badruns = 0; memset(flushes, 0, sizeof(flushes)); uses = calls = taken = 0;
        for (uint64_t run = firstrun; run < firstrun + runs; run++) {
            start(2U + (uint32_t)(run % 5), 0x9E3779B97F4A7C15ULL * (run + 1), (run / 5) & 1, false);
            for (uint64_t i = 0; i < steps; i++) step(R(ncpu));
            tbad += bad; badruns += bad != 0; stop();
        }
        printf("%-17s runs %llu (with an error %llu) calls %llu uses %llu errors %llu | taken over %llu | VA %llu ASID %llu ALL %llu VAA_IS %llu ASID_IS %llu ALL_IS %llu\n", names[ru],
               (unsigned long long)runs, (unsigned long long)badruns, (unsigned long long)calls, (unsigned long long)uses, (unsigned long long)tbad, (unsigned long long)taken,
               (unsigned long long)flushes[1], (unsigned long long)flushes[2], (unsigned long long)flushes[3], (unsigned long long)flushes[4], (unsigned long long)flushes[5], (unsigned long long)flushes[6]);
        fflush(stdout);
        if (ru == RULE_REAL && tbad != 0) wrong = true; /* a broken rule has to fail in its scene; here only by chance */
    }
    puts(wrong ? "OwedFlushModel: FAILED" : "OwedFlushModel: passed (the real rule holds, each broken one fails in its scenes)");
    return wrong;
}
