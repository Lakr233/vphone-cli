#define _DARWIN_C_SOURCE
#include "vphone_hv.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#define SHADOW_HASH_SZ    65536U
#define SHADOW_MASK_WORDS 32U
#define SHADOW_MAX_ROOTS  512U
#define L2_OWNER_SZ       16384U
#define PTE_PA_MASK       0x0000ffffffffc000ULL

static atomic_uint_fast64_t g_l2_owner[L2_OWNER_SZ];

static inline uint32_t l2_owner_idx(uint64_t g_l2_pa) {
    return (uint32_t)(((g_l2_pa >> 14) * 11400714819323198485ULL) & (L2_OWNER_SZ - 1U));
}

static inline void mark_l2_owner(uint64_t g_l2_pa, uint64_t guest_l1_pa) {
    uint32_t h = l2_owner_idx(g_l2_pa);
    uint64_t cur = atomic_load_explicit(&g_l2_owner[h], memory_order_relaxed);
    if (cur == guest_l1_pa || cur == 1ULL) return;
    if (cur == 0ULL) {
        uint64_t expected = 0ULL;
        if (atomic_compare_exchange_strong_explicit(&g_l2_owner[h], &expected, guest_l1_pa,
                                                    memory_order_release, memory_order_relaxed))
            return;
        if (expected == guest_l1_pa || expected == 1ULL) return;
    }
    atomic_store_explicit(&g_l2_owner[h], 1ULL, memory_order_release);
}

uint64_t vphone_shadow_get_l2_owner(uint64_t g_l2_pa) {
    return atomic_load_explicit(&g_l2_owner[l2_owner_idx(g_l2_pa)], memory_order_acquire);
}

typedef struct { uint64_t guest_pa; uint32_t sh_idx_plus1; } shadow_map_entry_t;
typedef struct { uint64_t sprr0, sprr1, used_mask[SHADOW_MASK_WORDS]; uint16_t idx_mask; bool initialized; } shadow_page_meta_t;

struct vphone_shadow {
    uint8_t *guest_ram, *arena, *cache;
    uint64_t dram_base, dram_size, ipa_base, next_page;
    shadow_map_entry_t *map;
    shadow_page_meta_t *meta;
    uint64_t roots[SHADOW_MAX_ROOTS], full_syncs, va_syncs, ptes, tlbis, arena_gen;
    uint32_t root_cnt;
    bool vm_mapped;
};

static inline bool valid_pa(const vphone_shadow_t *sh, uint64_t pa) {
    return pa >= sh->dram_base && pa + VPHONE_PAGE_SZ <= sh->dram_base + sh->dram_size;
}
static inline void set_used(shadow_page_meta_t *m, uint32_t i) { m->used_mask[i >> 6] |= 1ULL << (i & 63U); }
static inline void clr_used(shadow_page_meta_t *m, uint32_t i) { m->used_mask[i >> 6] &= ~(1ULL << (i & 63U)); }

static inline uint32_t pte_sprr_idx(uint64_t pte) {
    return (uint32_t)(((pte >> 4) & 0xcULL) | ((pte >> 53) & 0x3ULL));
}
static inline uint16_t sprr_diff_mask(uint64_t a0, uint64_t a1, uint64_t b0, uint64_t b1) {
    uint64_t d0 = a0 ^ b0, d1 = a1 ^ b1;
    if (!d0 && !d1) return 0;
    uint16_t m = 0;
    for (uint32_t k = 0; k < 16U; k++) {
        uint64_t nib = 0xfULL << (k * 4U);
        if ((d0 & nib) || (d1 & nib)) m |= (uint16_t)(1U << k);
    }
    return m;
}
static inline uint64_t translate_sprr_pte(uint64_t pte, uint64_t sprr0, uint64_t sprr1) {
    if (!(pte & 1ULL)) return 0ULL;
    uint32_t idx = pte_sprr_idx(pte);
    uint32_t n0 = (uint32_t)((sprr0 >> (idx * 4U)) & 0xfULL), n1 = (uint32_t)((sprr1 >> (idx * 4U)) & 0xfULL);
    uint64_t out = pte & ~((0x3ULL << 6) | (1ULL << 53) | (1ULL << 54));
    if (n0 == 3) return out | (1ULL << 6) | (1ULL << 54) | (1ULL << 53);
    if (n0 == 1) return out | (3ULL << 6) | (1ULL << 53);
    if (n0 == 2) return out | (3ULL << 6) | (1ULL << 54) | (1ULL << 53);
    if (n0 == 7) return out | (1ULL << 6) | (1ULL << 53);
    if ((n1 & 0x3U) == 2U) return out | (2ULL << 6) | (1ULL << 54) | (1ULL << 53);
    if ((n1 & 0x3U) != 0U) return out | (1ULL << 54) | ((pte & (1ULL << 53)) ? (1ULL << 53) : 0ULL);
    return 0ULL;
}

static bool find_or_alloc(vphone_shadow_t *sh, uint64_t gpa, bool alloc,
                          uint32_t *out_idx, bool *out_new, bool *out_reset) {
    uint64_t h = ((gpa >> 14) * 11400714819323198485ULL) & (SHADOW_HASH_SZ - 1U);
    for (uint64_t p = 0; p < SHADOW_HASH_SZ; p++) {
        uint64_t slot = (h + p) & (SHADOW_HASH_SZ - 1U);
        if (sh->map[slot].sh_idx_plus1) {
            if (sh->map[slot].guest_pa == gpa) {
                *out_idx = sh->map[slot].sh_idx_plus1 - 1U;
                if (out_new) *out_new = false;
                return true;
            }
            continue;
        }
        if (!alloc) return false;
        if (sh->next_page >= VPHONE_SHADOW_PAGES) {
            memset(sh->map, 0, SHADOW_HASH_SZ * sizeof(shadow_map_entry_t));
            memset(sh->arena, 0, VPHONE_SHADOW_ARENA_SZ);
            memset(sh->meta, 0, VPHONE_SHADOW_PAGES * sizeof(shadow_page_meta_t));
            sh->next_page = 0;
            sh->arena_gen++;
            if (out_reset) *out_reset = true;
            slot = h;
        }
        uint32_t idx = (uint32_t)sh->next_page++;
        memset(sh->arena + (size_t)idx * VPHONE_PAGE_SZ, 0, VPHONE_PAGE_SZ);
        memset(&sh->meta[idx], 0, sizeof(sh->meta[idx]));
        sh->map[slot] = (shadow_map_entry_t){gpa, idx + 1U};
        *out_idx = idx;
        if (out_new) *out_new = true;
        return true;
    }
    return false;
}

static bool link_child(vphone_shadow_t *sh, uint64_t *s_tbl, shadow_page_meta_t *m_tbl, uint32_t idx,
                       uint64_t e, uint64_t *child_gpa, uint32_t *child_idx, bool *is_new, bool *tlbi, bool *reset) {
    uint64_t gpa = e & PTE_PA_MASK;
    if ((e & 3ULL) != 3ULL || !valid_pa(sh, gpa)) {
        if (s_tbl[idx]) { s_tbl[idx] = 0; *tlbi = true; }
        clr_used(m_tbl, idx);
        return false;
    }
    if (!find_or_alloc(sh, gpa, true, child_idx, is_new, reset) || *reset) return false;
    uint64_t spa = sh->ipa_base + (uint64_t)(*child_idx) * VPHONE_PAGE_SZ;
    uint64_t new_se = (e & ~PTE_PA_MASK & ~(0x1fULL << 59)) | spa;
    if (s_tbl[idx] != new_se) { if (s_tbl[idx] & 3ULL) *tlbi = true; s_tbl[idx] = new_se; }
    set_used(m_tbl, idx);
    *child_gpa = gpa;
    return true;
}

static void sync_l3_full(vphone_shadow_t *sh, uint64_t g_pa, uint32_t s_idx,
                         uint64_t sprr0, uint64_t sprr1, bool *tlbi) {
    size_t off = (size_t)s_idx * VPHONE_PAGE_SZ;
    const uint64_t *g = (const uint64_t *)(sh->guest_ram + (g_pa - sh->dram_base));
    uint64_t *s = (uint64_t *)(sh->arena + off), *c = (uint64_t *)(sh->cache + off);
    shadow_page_meta_t *m = &sh->meta[s_idx];
    if (m->initialized && !memcmp(g, c, VPHONE_PAGE_SZ)) {
        uint16_t diff = sprr_diff_mask(m->sprr0, m->sprr1, sprr0, sprr1);
        if (!diff || !(diff & m->idx_mask)) { m->sprr0 = sprr0; m->sprr1 = sprr1; return; }
        m->sprr0 = sprr0; m->sprr1 = sprr1;
        for (uint32_t i = 0; i < 2048U; i++) {
            if ((c[i] & 3ULL) != 3ULL || !(diff & (uint16_t)(1U << pte_sprr_idx(c[i])))) continue;
            uint64_t n = translate_sprr_pte(c[i], sprr0, sprr1);
            if (s[i] != n) { if (s[i] & 3ULL) *tlbi = true; s[i] = n; sh->ptes++; }
        }
        return;
    }
    memcpy(c, g, VPHONE_PAGE_SZ);
    m->sprr0 = sprr0; m->sprr1 = sprr1; m->initialized = true;
    uint16_t im = 0;
    for (uint32_t i = 0; i < 2048U; i++) {
        uint64_t ge = g[i], n = 0ULL;
        if ((ge & 3ULL) == 3ULL) { im |= (uint16_t)(1U << pte_sprr_idx(ge)); n = translate_sprr_pte(ge, sprr0, sprr1); }
        if (s[i] != n) { if (s[i] & 3ULL) *tlbi = true; s[i] = n; sh->ptes++; }
    }
    m->idx_mask = im;
}

static void sync_l2_entry(vphone_shadow_t *sh, uint64_t e2, uint32_t i2, uint64_t *s_l2,
                          shadow_page_meta_t *m2, uint64_t sprr0, uint64_t sprr1, bool *tlbi, bool *reset) {
    if ((e2 & 3ULL) == 1ULL) {
        uint64_t n = translate_sprr_pte(e2, sprr0, sprr1);
        if (s_l2[i2] != n) { if (s_l2[i2] & 3ULL) *tlbi = true; s_l2[i2] = n; sh->ptes++; }
        if (n) set_used(m2, i2); else clr_used(m2, i2);
        return;
    }
    uint64_t g_l3 = 0; uint32_t sh_l3 = 0; bool new3 = false;
    if (link_child(sh, s_l2, m2, i2, e2, &g_l3, &sh_l3, &new3, tlbi, reset))
        sync_l3_full(sh, g_l3, sh_l3, sprr0, sprr1, tlbi);
}

static void sync_l2_full(vphone_shadow_t *sh, uint64_t g_l2_pa, uint32_t sh_l2_idx,
                         uint64_t sprr0, uint64_t sprr1, bool *tlbi, bool *reset) {
    size_t off = (size_t)sh_l2_idx * VPHONE_PAGE_SZ;
    const uint64_t *g = (const uint64_t *)(sh->guest_ram + (g_l2_pa - sh->dram_base));
    uint64_t *s = (uint64_t *)(sh->arena + off), *c = (uint64_t *)(sh->cache + off);
    shadow_page_meta_t *m = &sh->meta[sh_l2_idx];
    bool full = !(m->initialized && !memcmp(g, c, VPHONE_PAGE_SZ));
    bool diff = full || (m->sprr0 != sprr0 || m->sprr1 != sprr1);
    if (full) { memcpy(c, g, VPHONE_PAGE_SZ); memset(m->used_mask, 0, sizeof(m->used_mask)); m->initialized = true; }
    m->sprr0 = sprr0; m->sprr1 = sprr1;
    for (uint32_t w = 0; w < SHADOW_MASK_WORDS && !*reset; w++) {
        for (uint64_t bits = full ? ~0ULL : m->used_mask[w]; bits && !*reset; bits &= bits - 1ULL) {
            uint32_t i2 = w * 64U + (uint32_t)__builtin_ctzll(bits);
            if ((g[i2] || s[i2]) && ((g[i2] & 3ULL) == 3ULL || diff))
                sync_l2_entry(sh, g[i2], i2, s, m, sprr0, sprr1, tlbi, reset);
        }
    }
}

uint64_t vphone_shadow_sync_full(vphone_shadow_t *sh, uint64_t guest_l1_pa,
                                 uint64_t sprr0, uint64_t sprr1, bool *out_tlbi) {
    if (!sh || !valid_pa(sh, guest_l1_pa)) return 0;
    sh->full_syncs++;
    bool seen = false;
    for (uint32_t i = 0; i < sh->root_cnt && i < SHADOW_MAX_ROOTS; i++) if (sh->roots[i] == guest_l1_pa) seen = true;
    if (!seen) { if (sh->root_cnt < SHADOW_MAX_ROOTS) sh->roots[sh->root_cnt] = guest_l1_pa; sh->root_cnt++; }

    bool tlbi = false; uint32_t sh_l1 = 0;
    for (int attempt = 0; attempt < 2; attempt++) {
        bool reset = false, new1 = false;
        if (!find_or_alloc(sh, guest_l1_pa, true, &sh_l1, &new1, &reset)) return 0;
        if (reset) tlbi = true;
        size_t off = (size_t)sh_l1 * VPHONE_PAGE_SZ;
        const uint64_t *g = (const uint64_t *)(sh->guest_ram + (guest_l1_pa - sh->dram_base));
        uint64_t *s = (uint64_t *)(sh->arena + off), *c = (uint64_t *)(sh->cache + off);
        shadow_page_meta_t *m = &sh->meta[sh_l1];
        bool full = !(m->initialized && !memcmp(g, c, VPHONE_PAGE_SZ));
        if (full) { memcpy(c, g, VPHONE_PAGE_SZ); memset(m->used_mask, 0, sizeof(m->used_mask)); m->initialized = true; }
        m->sprr0 = sprr0; m->sprr1 = sprr1;
        for (uint32_t w = 0; w < SHADOW_MASK_WORDS && !reset; w++) {
            for (uint64_t bits = full ? ~0ULL : m->used_mask[w]; bits && !reset; bits &= bits - 1ULL) {
                uint32_t i1 = w * 64U + (uint32_t)__builtin_ctzll(bits);
                uint64_t g_l2 = 0; uint32_t sh_l2 = 0; bool new2 = false;
                if ((g[i1] || s[i1]) && link_child(sh, s, m, i1, g[i1], &g_l2, &sh_l2, &new2, &tlbi, &reset)) {
                    mark_l2_owner(g_l2, guest_l1_pa);
                    sync_l2_full(sh, g_l2, sh_l2, sprr0, sprr1, &tlbi, &reset);
                }
            }
        }
        if (!reset) break;
        tlbi = true;
    }
    if (tlbi) sh->tlbis++;
    if (out_tlbi) *out_tlbi = tlbi;
    return sh->ipa_base + (uint64_t)sh_l1 * VPHONE_PAGE_SZ;
}

bool vphone_shadow_sync_sprr(vphone_shadow_t *sh, uint64_t guest_l1_pa,
                             uint64_t sprr0, uint64_t sprr1, bool *out_tlbi) {
    uint32_t sh_l1 = 0;
    if (!sh || !valid_pa(sh, guest_l1_pa) || !find_or_alloc(sh, guest_l1_pa, false, &sh_l1, NULL, NULL))
        return false;
    shadow_page_meta_t *m1 = &sh->meta[sh_l1];
    if (!m1->initialized) return false;
    bool tlbi = false;
    const uint64_t *c1 = (const uint64_t *)(sh->cache + (size_t)sh_l1 * VPHONE_PAGE_SZ);
    m1->sprr0 = sprr0; m1->sprr1 = sprr1;
    for (uint32_t w1 = 0; w1 < SHADOW_MASK_WORDS; w1++) {
        for (uint64_t b1 = m1->used_mask[w1]; b1; b1 &= b1 - 1ULL) {
            uint32_t i1 = w1 * 64U + (uint32_t)__builtin_ctzll(b1);
            uint64_t e1 = c1[i1];
            if ((e1 & 3ULL) != 3ULL) continue;
            uint32_t sh_l2 = 0;
            if (!find_or_alloc(sh, e1 & PTE_PA_MASK, false, &sh_l2, NULL, NULL)) return false;
            shadow_page_meta_t *m2 = &sh->meta[sh_l2];
            if (!m2->initialized) return false;
            const uint64_t *c2 = (const uint64_t *)(sh->cache + (size_t)sh_l2 * VPHONE_PAGE_SZ);
            uint64_t *s2 = (uint64_t *)(sh->arena + (size_t)sh_l2 * VPHONE_PAGE_SZ);
            m2->sprr0 = sprr0; m2->sprr1 = sprr1;
            for (uint32_t w2 = 0; w2 < SHADOW_MASK_WORDS; w2++) {
                for (uint64_t b2 = m2->used_mask[w2]; b2; b2 &= b2 - 1ULL) {
                    uint32_t i2 = w2 * 64U + (uint32_t)__builtin_ctzll(b2);
                    uint64_t e2 = c2[i2];
                    if ((e2 & 3ULL) == 1ULL) {
                        uint64_t n = translate_sprr_pte(e2, sprr0, sprr1);
                        if (s2[i2] != n) { if (s2[i2] & 3ULL) tlbi = true; s2[i2] = n; sh->ptes++; }
                    } else if ((e2 & 3ULL) == 3ULL) {
                        uint32_t sh_l3 = 0;
                        if (!find_or_alloc(sh, e2 & PTE_PA_MASK, false, &sh_l3, NULL, NULL)) return false;
                        shadow_page_meta_t *m3 = &sh->meta[sh_l3];
                        if (!m3->initialized) return false;
                        uint16_t diff = sprr_diff_mask(m3->sprr0, m3->sprr1, sprr0, sprr1);
                        if (!diff || !(diff & m3->idx_mask)) { m3->sprr0 = sprr0; m3->sprr1 = sprr1; continue; }
                        m3->sprr0 = sprr0; m3->sprr1 = sprr1;
                        const uint64_t *c3 = (const uint64_t *)(sh->cache + (size_t)sh_l3 * VPHONE_PAGE_SZ);
                        uint64_t *s3 = (uint64_t *)(sh->arena + (size_t)sh_l3 * VPHONE_PAGE_SZ);
                        for (uint32_t i3 = 0; i3 < 2048U; i3++) {
                            uint64_t ge = c3[i3];
                            if ((ge & 3ULL) != 3ULL || !(diff & (uint16_t)(1U << pte_sprr_idx(ge)))) continue;
                            uint64_t n = translate_sprr_pte(ge, sprr0, sprr1);
                            if (s3[i3] != n) { if (s3[i3] & 3ULL) tlbi = true; s3[i3] = n; sh->ptes++; }
                        }
                    }
                }
            }
        }
    }
    if (tlbi) sh->tlbis++;
    if (out_tlbi) *out_tlbi = tlbi;
    return true;
}

bool vphone_shadow_sync_va(vphone_shadow_t *sh, uint64_t guest_l1_pa, uint64_t va,
                           uint64_t sprr0, uint64_t sprr1, bool *out_tlbi) {
    uint32_t sh_l1 = 0;
    if (!sh || !valid_pa(sh, guest_l1_pa) || !find_or_alloc(sh, guest_l1_pa, false, &sh_l1, NULL, NULL))
        return false;
    shadow_page_meta_t *m1 = &sh->meta[sh_l1];
    if (!m1->initialized || m1->sprr0 != sprr0 || m1->sprr1 != sprr1) return false;

    uint32_t i1 = (uint32_t)((va >> 36) & 0x7ffULL), i2 = (uint32_t)((va >> 25) & 0x7ffULL), i3 = (uint32_t)((va >> 14) & 0x7ffULL);
    bool tlbi = false, reset = false, new2 = false, new3 = false;
    size_t off1 = (size_t)sh_l1 * VPHONE_PAGE_SZ;
    const uint64_t *g1 = (const uint64_t *)(sh->guest_ram + (guest_l1_pa - sh->dram_base));
    uint64_t *s1 = (uint64_t *)(sh->arena + off1), *c1 = (uint64_t *)(sh->cache + off1), g_l2 = 0;
    c1[i1] = g1[i1];
    uint32_t sh_l2 = 0;
    if (!link_child(sh, s1, m1, i1, g1[i1], &g_l2, &sh_l2, &new2, &tlbi, &reset)) goto end;
    mark_l2_owner(g_l2, guest_l1_pa);

    shadow_page_meta_t *m2 = &sh->meta[sh_l2];
    if (new2 || !m2->initialized || m2->sprr0 != sprr0 || m2->sprr1 != sprr1) {
        sync_l2_full(sh, g_l2, sh_l2, sprr0, sprr1, &tlbi, &reset); goto end;
    }
    size_t off2 = (size_t)sh_l2 * VPHONE_PAGE_SZ;
    const uint64_t *g2 = (const uint64_t *)(sh->guest_ram + (g_l2 - sh->dram_base));
    uint64_t *s2 = (uint64_t *)(sh->arena + off2), *c2 = (uint64_t *)(sh->cache + off2), g_l3 = 0;
    c2[i2] = g2[i2];
    if ((g2[i2] & 3ULL) != 3ULL) { sync_l2_entry(sh, g2[i2], i2, s2, m2, sprr0, sprr1, &tlbi, &reset); goto end; }

    uint32_t sh_l3 = 0;
    if (!link_child(sh, s2, m2, i2, g2[i2], &g_l3, &sh_l3, &new3, &tlbi, &reset)) goto end;
    shadow_page_meta_t *m3 = &sh->meta[sh_l3];
    if (new3 || !m3->initialized || m3->sprr0 != sprr0 || m3->sprr1 != sprr1) {
        sync_l3_full(sh, g_l3, sh_l3, sprr0, sprr1, &tlbi);
    } else {
        size_t off3 = (size_t)sh_l3 * VPHONE_PAGE_SZ;
        const uint64_t *g3 = (const uint64_t *)(sh->guest_ram + (g_l3 - sh->dram_base));
        uint64_t *s3 = (uint64_t *)(sh->arena + off3), *c3 = (uint64_t *)(sh->cache + off3);
        c3[i3] = g3[i3];
        uint64_t ge = g3[i3], n = 0ULL;
        if ((ge & 3ULL) == 3ULL) { m3->idx_mask |= (uint16_t)(1U << pte_sprr_idx(ge)); n = translate_sprr_pte(ge, sprr0, sprr1); }
        if (s3[i3] != n) { if (s3[i3] & 3ULL) tlbi = true; s3[i3] = n; sh->ptes++; }
    }
end:
    if (reset) { if (out_tlbi) *out_tlbi = true; sh->tlbis++; return false; }
    sh->va_syncs++;
    if (tlbi) sh->tlbis++;
    if (out_tlbi) *out_tlbi = tlbi;
    return true;
}

vphone_shadow_t *vphone_shadow_create(uint8_t *guest_ram, uint64_t dram_base, uint64_t dram_size, uint64_t ipa_base) {
    vphone_shadow_t *sh = calloc(1, sizeof(*sh));
    if (!sh) return NULL;
    sh->guest_ram = guest_ram; sh->dram_base = dram_base; sh->dram_size = dram_size; sh->ipa_base = ipa_base;
    sh->arena = mmap(NULL, VPHONE_SHADOW_ARENA_SZ, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    sh->cache = mmap(NULL, VPHONE_SHADOW_ARENA_SZ, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    sh->map = calloc(SHADOW_HASH_SZ, sizeof(shadow_map_entry_t));
    sh->meta = calloc(VPHONE_SHADOW_PAGES, sizeof(shadow_page_meta_t));
    if (sh->arena == MAP_FAILED || sh->cache == MAP_FAILED || !sh->map || !sh->meta) { vphone_shadow_destroy(sh); return NULL; }
    if (hv_vm_map(sh->arena, ipa_base, VPHONE_SHADOW_ARENA_SZ, HV_MEMORY_READ | HV_MEMORY_WRITE) == HV_SUCCESS) sh->vm_mapped = true;
    return sh;
}

void vphone_shadow_destroy(vphone_shadow_t *sh) {
    if (!sh) return;
    if (sh->vm_mapped) hv_vm_unmap(sh->ipa_base, VPHONE_SHADOW_ARENA_SZ);
    if (sh->arena && sh->arena != MAP_FAILED) munmap(sh->arena, VPHONE_SHADOW_ARENA_SZ);
    if (sh->cache && sh->cache != MAP_FAILED) munmap(sh->cache, VPHONE_SHADOW_ARENA_SZ);
    free(sh->map); free(sh->meta); free(sh);
}

uint64_t vphone_shadow_arena_gen(const vphone_shadow_t *sh) { return sh ? sh->arena_gen : 0ULL; }

void vphone_shadow_get_stats(const vphone_shadow_t *sh, uint32_t *roots, uint64_t *pages,
                             uint64_t *full_syncs, uint64_t *va_syncs, uint64_t *ptes, uint64_t *tlbis) {
    if (!sh) return;
    if (roots) *roots = sh->root_cnt; if (pages) *pages = sh->next_page;
    if (full_syncs) *full_syncs = sh->full_syncs; if (va_syncs) *va_syncs = sh->va_syncs;
    if (ptes) *ptes = sh->ptes; if (tlbis) *tlbis = sh->tlbis;
}
