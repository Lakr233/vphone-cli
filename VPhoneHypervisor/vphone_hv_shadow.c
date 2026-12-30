#define _DARWIN_C_SOURCE
#include "vphone_hv.h"
#include "vphone_hv_xlat.h"

#include <arm_neon.h>
#include <libkern/OSCacheControl.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#pragma clang optimize on

#define SHADOW_BANKS         2U
#define SHADOW_BANK_PAGES    (VPHONE_SHADOW_PAGES / SHADOW_BANKS)
#define SHADOW_CHUNK_PAGES   1024U
#define SHADOW_NUM_CHUNKS    (VPHONE_SHADOW_PAGES / SHADOW_CHUNK_PAGES)
#define SHADOW_HASH_BITS     16U
#define SHADOW_HASH_SZ       (1U << SHADOW_HASH_BITS)
#define SHADOW_GPA_HASH_BITS 16U
#define SHADOW_GPA_HASH_SZ   (1U << SHADOW_GPA_HASH_BITS)
#define SHADOW_MAX_ROOTS     512U
#define SHADOW_QUAR_SZ       256U
#define SHADOW_MAX_VARS      64U
#define SHADOW_LEAF_LOCKS    64U
#define L2_OWNER_SZ          16384U
#define L2_OWNER_PROBE_MAX   64U
#define KNOWN_ROOT_SZ        16384U
#define KNOWN_ROOT_PROBE_MAX 64U
#define MAX_SHARED_L2_PAS    16U
#define PTE_PA_MASK          0x0000ffffffffc000ULL
#define PTE_EL0_PERM_MASK    ((3ULL << 6) | (1ULL << 53) | (1ULL << 54))
#define PTE_EL0_RX           ((3ULL << 6) | (1ULL << 53))
#define CODE_COPY_MAX        16384U
#define CODE_COPY_CHUNK_PGS  256U
#define CODE_COPY_NUM_CHUNKS (CODE_COPY_MAX / CODE_COPY_CHUNK_PGS)
#define CODE_COPY_SZ         ((size_t)CODE_COPY_MAX * VPHONE_PAGE_SZ)
#define CODE_COPY_HTAB_SZ    (CODE_COPY_MAX * 2U)

_Static_assert(CODE_COPY_MAX < 65535U && CODE_COPY_NUM_CHUNKS <= 64U &&
                   (CODE_COPY_MAX % CODE_COPY_CHUNK_PGS) == 0U &&
                   (CODE_COPY_HTAB_SZ & (CODE_COPY_HTAB_SZ - 1U)) == 0U &&
                   CODE_COPY_HTAB_SZ >= CODE_COPY_MAX * 2U,
               "CODE_COPY_MAX must fit in uint16_t 1-based slots, 64-bit chunk mask, and <=50% load hash table");

_Static_assert(VPHONE_SHADOW_PAGES <= 65534U && SHADOW_NUM_CHUNKS <= 64U &&
                   (VPHONE_SHADOW_PAGES % SHADOW_BANKS) == 0U &&
                   (VPHONE_SHADOW_PAGES % SHADOW_CHUNK_PAGES) == 0U,
               "VPHONE_SHADOW_PAGES must fit in 1-based uint16_t root tags (< 0xffff) and 64-bit chunk mask");

typedef struct { atomic_uint_fast64_t l2_pa, owner; } l2_owner_slot_t;

static l2_owner_slot_t g_l2_owner[L2_OWNER_SZ];
static atomic_int g_l2_owner_overflow = 0;
static atomic_uint_fast64_t g_known_roots[KNOWN_ROOT_SZ];
static atomic_int g_known_roots_overflow = 0;
static atomic_uint_fast64_t g_shared_l2_gen = 1ULL;
static atomic_uint_fast64_t g_l3_dirty_gen = 1ULL;
static atomic_uint_fast64_t g_shared_l2_pas[MAX_SHARED_L2_PAS];

// MARK: - Global Root & Shared-L2 Tracking

void vphone_shadow_bump_shared_l2_gen(void) {
    atomic_fetch_add_explicit(&g_shared_l2_gen, 1ULL, memory_order_release);
}

/* Not enough on its own when the changed L3 table is not known: a full sync skips an L2 table marked shared,
 * and every L3 table below it, for as long as the shared generation stays the same. */
void vphone_shadow_bump_l3_dirty_gen(void) {
    atomic_fetch_add_explicit(&g_l3_dirty_gen, 1ULL, memory_order_release);
}

void vphone_shadow_mark_shared_l2(uint64_t g_l2_pa) {
    if (!g_l2_pa) return;
    for (uint32_t i = 0; i < MAX_SHARED_L2_PAS; i++) {
        uint64_t cur = atomic_load_explicit(&g_shared_l2_pas[i], memory_order_acquire), exp = 0ULL;
        if (cur == g_l2_pa) return;
        if (cur == 0ULL && atomic_compare_exchange_strong_explicit(&g_shared_l2_pas[i], &exp, g_l2_pa,
                                                                   memory_order_release, memory_order_acquire)) {
            vphone_shadow_bump_shared_l2_gen();
            return;
        }
        if (exp == g_l2_pa) return;
    }
}

static inline bool is_exact_shared_l2(uint64_t g_l2_pa) {
    for (uint32_t i = 0; i < MAX_SHARED_L2_PAS; i++) {
        uint64_t cur = atomic_load_explicit(&g_shared_l2_pas[i], memory_order_acquire);
        if (!cur || cur == g_l2_pa) return cur == g_l2_pa;
    }
    return false;
}

bool vphone_shadow_is_shared_l2(uint64_t g_l2_pa) {
    return is_exact_shared_l2(g_l2_pa);
}

static inline uint32_t known_root_idx(uint64_t pa) {
    return (uint32_t)(((pa >> 14) * 11400714819323198485ULL) & (KNOWN_ROOT_SZ - 1U));
}

void vphone_shadow_mark_known_root(uint64_t guest_l1_pa) {
    if (!guest_l1_pa || atomic_load_explicit(&g_known_roots_overflow, memory_order_acquire)) return;
    uint32_t h = known_root_idx(guest_l1_pa);
    for (uint32_t p = 0; p < KNOWN_ROOT_PROBE_MAX; p++) {
        uint32_t slot = (h + p) & (KNOWN_ROOT_SZ - 1U);
        uint64_t cur = atomic_load_explicit(&g_known_roots[slot], memory_order_acquire);
        if (cur == guest_l1_pa) return;
        if (cur == 0ULL && (atomic_compare_exchange_strong_explicit(&g_known_roots[slot], &cur, guest_l1_pa,
                                                                    memory_order_seq_cst, memory_order_acquire) ||
                            cur == guest_l1_pa))
            return;
    }
    atomic_store_explicit(&g_known_roots_overflow, 1, memory_order_seq_cst);
}

bool vphone_shadow_is_known_root(uint64_t guest_l1_pa) {
    if (!guest_l1_pa) return false;
    if (atomic_load_explicit(&g_known_roots_overflow, memory_order_acquire)) return true;
    uint32_t h = known_root_idx(guest_l1_pa);
    for (uint32_t p = 0; p < KNOWN_ROOT_PROBE_MAX; p++) {
        uint64_t cur = atomic_load_explicit(&g_known_roots[(h + p) & (KNOWN_ROOT_SZ - 1U)], memory_order_acquire);
        if (!cur || cur == guest_l1_pa) return cur == guest_l1_pa;
    }
    return true;
}

static inline uint32_t l2_owner_idx(uint64_t g_l2_pa) {
    return (uint32_t)(((g_l2_pa >> 14) * 11400714819323198485ULL) & (L2_OWNER_SZ - 1U));
}

static inline void mark_l2_owner(uint64_t g_l2_pa, uint64_t guest_l1_pa) {
    if (!g_l2_pa || !guest_l1_pa || atomic_load_explicit(&g_l2_owner_overflow, memory_order_acquire)) return;
    uint32_t h = l2_owner_idx(g_l2_pa);
    for (uint32_t p = 0; p < L2_OWNER_PROBE_MAX; p++) {
        uint32_t slot = (h + p) & (L2_OWNER_SZ - 1U);
        uint64_t cur_pa = atomic_load_explicit(&g_l2_owner[slot].l2_pa, memory_order_acquire);
        if (cur_pa == 0ULL) {
            if (!atomic_compare_exchange_strong_explicit(&g_l2_owner[slot].l2_pa, &cur_pa, g_l2_pa,
                                                         memory_order_acq_rel, memory_order_acquire) &&
                cur_pa != g_l2_pa) continue;
        } else if (cur_pa != g_l2_pa) continue;
        uint64_t cur = atomic_load_explicit(&g_l2_owner[slot].owner, memory_order_acquire);
        if (cur == guest_l1_pa || cur == 1ULL) return;
        if (cur == 0ULL || cur == 2ULL) {
            uint64_t exp = cur;
            if (atomic_compare_exchange_strong_explicit(&g_l2_owner[slot].owner, &exp, guest_l1_pa,
                                                        memory_order_release, memory_order_acquire) ||
                exp == guest_l1_pa || exp == 1ULL)
                return;
        }
        atomic_store_explicit(&g_l2_owner[slot].owner, 1ULL, memory_order_release);
        vphone_shadow_bump_shared_l2_gen();
        return;
    }
    atomic_store_explicit(&g_l2_owner_overflow, 1, memory_order_release);
    vphone_shadow_bump_shared_l2_gen();
}

uint64_t vphone_shadow_get_l2_owner(uint64_t g_l2_pa) {
    if (!g_l2_pa) return 0ULL;
    if (atomic_load_explicit(&g_l2_owner_overflow, memory_order_acquire)) return 1ULL;
    uint32_t h = l2_owner_idx(g_l2_pa);
    for (uint32_t p = 0; p < L2_OWNER_PROBE_MAX; p++) {
        uint32_t slot = (h + p) & (L2_OWNER_SZ - 1U);
        uint64_t cur_pa = atomic_load_explicit(&g_l2_owner[slot].l2_pa, memory_order_acquire);
        if (cur_pa == 0ULL) return 0ULL;
        if (cur_pa == g_l2_pa) {
            uint64_t own = atomic_load_explicit(&g_l2_owner[slot].owner, memory_order_acquire);
            while (own == 0ULL) {
                __asm__ volatile("yield" ::: "memory");
                own = atomic_load_explicit(&g_l2_owner[slot].owner, memory_order_acquire);
            }
            return (own == 2ULL) ? 0ULL : own;
        }
    }
    return 1ULL;
}

void vphone_shadow_clear_l2_owner(uint64_t g_l2_pa) {
    if (!g_l2_pa || is_exact_shared_l2(g_l2_pa) ||
        atomic_load_explicit(&g_l2_owner_overflow, memory_order_acquire))
        return;
    uint32_t h = l2_owner_idx(g_l2_pa);
    for (uint32_t p = 0; p < L2_OWNER_PROBE_MAX; p++) {
        uint32_t slot = (h + p) & (L2_OWNER_SZ - 1U);
        uint64_t cur_pa = atomic_load_explicit(&g_l2_owner[slot].l2_pa, memory_order_acquire);
        if (cur_pa == 0ULL) return;
        if (cur_pa == g_l2_pa) {
            uint64_t own = atomic_load_explicit(&g_l2_owner[slot].owner, memory_order_acquire);
            if (own != 0ULL) {
                atomic_store_explicit(&g_l2_owner[slot].owner, 2ULL, memory_order_release);
            }
            return;
        }
    }
}

// MARK: - Unified VM-Wide Shadow Pool Data Structures

typedef void (*vphone_shadow_bank_switch_fn)(void);
typedef void (*vphone_shadow_change_fn)(uint64_t va, uint32_t npages);

typedef struct {
    uint64_t guest_pa, sprr0, sprr1, eff_key, shared_gen, last_sync_seq;
    uint64_t tag_ep, tag_nf, tag_rv, tag_sv;
    uint32_t refcnt;
    int32_t  parent_idx, next_hash, next_gpa, next_free;
    uint16_t parent_slot;
    uint8_t  level, bank, in_use, initialized, tag_valid;
} shadow_page_meta_t;

typedef struct {
    os_unfair_lock lock;
    uint8_t _pad[128U - sizeof(os_unfair_lock)];
} shadow_leaf_lock_t;

struct vphone_shadow {
    pthread_rwlock_t rwlock;
    shadow_leaf_lock_t leaf_locks[SHADOW_LEAF_LOCKS];
    shadow_leaf_lock_t root_tag_locks[SHADOW_LEAF_LOCKS];
    _Atomic uint64_t root_va_applied[1024], shared_va_applied;
    atomic_uint_fast64_t arena_gen;
    _Atomic vphone_shadow_bank_switch_fn on_bank_switch;
    _Atomic vphone_shadow_change_fn on_change;
    uint8_t *guest_ram, *arena;
    uint64_t dram_base, dram_size, ipa_base, sync_seq;
    shadow_page_meta_t *meta;
    int32_t  key_heads[SHADOW_HASH_SZ], gpa_heads[SHADOW_GPA_HASH_SZ];
    uint32_t active_bank, bank_bump[SHADOW_BANKS], bank_live[SHADOW_BANKS];
    uint64_t chunk_mapped_mask;
    int32_t  free_head[SHADOW_BANKS], quarantine[SHADOW_BANKS][SHADOW_QUAR_SZ];
    uint16_t qpos[SHADOW_BANKS];
    uint64_t roots[SHADOW_MAX_ROOTS];
    _Atomic uint64_t full_syncs, va_syncs, ptes, tlbis;
    uint32_t root_cnt;
    uint8_t  *code_orig, *code_copy; /* what each page held when it was copied, and the copy that EL0 runs */
    uint64_t *code_hash;             /* 64-bit NEON fingerprint of code_orig[i] for O(1) dedup filtering */
    uint16_t *code_htab;             /* open-addressed 1-based slot index into code_hash/code_orig */
    _Atomic uint16_t *copy_of_page;  /* by guest page: number of its copy plus one, or 0 */
    uint32_t copy_cnt;
    uint64_t code_chunk_mapped_mask;
};

static inline bool valid_pa(const vphone_shadow_t *sh, uint64_t pa) {
    return pa >= sh->dram_base && VPHONE_PAGE_SZ <= sh->dram_size && (pa - sh->dram_base) <= sh->dram_size - VPHONE_PAGE_SZ;
}
static inline const uint64_t *guest_u64(const vphone_shadow_t *sh, uint64_t gpa) {
    return (const uint64_t *)(const void *)(sh->guest_ram + (gpa - sh->dram_base));
}
static inline uint64_t *page_u64(const vphone_shadow_t *sh, uint32_t idx) {
    return (uint64_t *)(void *)(sh->arena + (size_t)idx * VPHONE_PAGE_SZ);
}
static inline uint32_t gpa_hash(uint64_t gpa) {
    return (uint32_t)(((gpa >> 14) * 11400714819323198485ULL) >> (64U - SHADOW_GPA_HASH_BITS));
}
static inline uint32_t key_hash(uint64_t gpa, uint64_t eff_key, uint8_t level) {
    uint64_t x = ((gpa >> 14) * 11400714819323198485ULL) ^ (eff_key * 14029467366897019727ULL) ^
                 ((uint64_t)level * 9650029242287828579ULL);
    x = (x ^ (x >> 33)) * 0xff51afd7ed558ccdULL;
    return (uint32_t)((x ^ (x >> 33)) & (SHADOW_HASH_SZ - 1U));
}
static inline void meta_init_empty(shadow_page_meta_t *m, uint32_t bank) {
    memset(m, 0, sizeof(*m));
    m->bank = (uint8_t)bank;
    m->parent_idx = m->next_hash = m->next_gpa = m->next_free = -1;
}

// MARK: - Apple Silicon 4-Bit SPRR Permission Translation

static inline uint32_t pte_sprr_idx(uint64_t pte) {
    return (uint32_t)(((pte >> 4) & 0xcULL) | ((pte >> 53) & 0x3ULL));
}

/*
 * Decode Apple Silicon 4-bit SPRR permission nibbles (SPRR_PERM_EL0 & SPRR_PERM_EL1):
 * Each nibble holds two 2-bit permission fields (bits [1:0] and bits [3:2]):
 * 0 = no access, 1 = RX, 2 = RO, 3 = RW. Returns ~0ULL when unmapped at EL0 & EL1.
 */
static inline uint64_t decode_sprr_perm_bits(uint32_t n0, uint32_t n1) {
    if (n0 != 0U) {
        if (n0 == 0x7U || n0 == 0xdU) return (1ULL << 6) | (1ULL << 53); /* EL0 RWX, PXN=1 */
        uint32_t p0 = (n0 & 0x3U) ? (n0 & 0x3U) : ((n0 >> 2) & 0x3U);
        if (p0 == 3U) return (1ULL << 6) | (1ULL << 54) | (1ULL << 53);  /* EL0 RW, NX */
        if (p0 == 1U) return (3ULL << 6) | (1ULL << 53);                 /* EL0 RX, PXN=1 */
        return (3ULL << 6) | (1ULL << 54) | (1ULL << 53);                /* EL0 RO, NX */
    }
    if (n1 != 0U) {
        uint32_t hi1 = (n1 >> 2) & 0x3U, lo1 = n1 & 0x3U;
        if ((hi1 == 3U && lo1 == 1U) || (hi1 == 1U && lo1 == 3U)) return (1ULL << 54); /* EL1 RWX */
        uint32_t p1 = hi1 ? hi1 : lo1;
        if (p1 == 3U) return (1ULL << 54) | (1ULL << 53);                /* EL1 RW, NX (0xc / 0x3) */
        if (p1 == 1U) return (2ULL << 6) | (1ULL << 54);                 /* EL1 RX     (0x4 / 0x1) */
        return (2ULL << 6) | (1ULL << 54) | (1ULL << 53);                /* EL1 RO, NX (0x8 / 0x2) */
    }
    return ~0ULL;
}

static inline uint32_t decode_sprr_perm_code(uint32_t n0, uint32_t n1) {
    if (n0 != 0U) {
        if (n0 == 0x7U || n0 == 0xdU) return 1U;                         /* EL0 RWX, PXN=1 */
        uint32_t p0 = (n0 & 0x3U) ? (n0 & 0x3U) : ((n0 >> 2) & 0x3U);
        if (p0 == 3U) return 2U;                                         /* EL0 RW, NX */
        if (p0 == 1U) return 3U;                                         /* EL0 RX, PXN=1 */
        return 4U;                                                       /* EL0 RO, NX */
    }
    if (n1 != 0U) {
        uint32_t hi1 = (n1 >> 2) & 0x3U, lo1 = n1 & 0x3U;
        if ((hi1 == 3U && lo1 == 1U) || (hi1 == 1U && lo1 == 3U)) return 5U; /* EL1 RWX */
        uint32_t p1 = hi1 ? hi1 : lo1;
        if (p1 == 3U) return 6U;                                         /* EL1 RW, NX */
        if (p1 == 1U) return 7U;                                         /* EL1 RX */
        return 8U;                                                       /* EL1 RO, NX */
    }
    return 0U;                                                           /* unmapped */
}

uint64_t vphone_shadow_eff_perm_key(uint64_t sprr_el0, uint64_t sprr_el1) {
    uint64_t key = 0ULL;
    for (uint32_t idx = 0; idx < 16U; idx++) {
        uint32_t code = decode_sprr_perm_code((uint32_t)((sprr_el0 >> (idx * 4U)) & 0xfULL),
                                              (uint32_t)((sprr_el1 >> (idx * 4U)) & 0xfULL));
        key |= ((uint64_t)code << (idx * 4U));
    }
    return key;
}

typedef struct { uint64_t perm[16]; } sprr_lut_t;

static inline void build_sprr_lut(sprr_lut_t *lut, uint64_t sprr0, uint64_t sprr1) {
    for (uint32_t idx = 0; idx < 16U; idx++) {
        lut->perm[idx] = decode_sprr_perm_bits((uint32_t)((sprr0 >> (idx * 4U)) & 0xfULL),
                                               (uint32_t)((sprr1 >> (idx * 4U)) & 0xfULL));
    }
}
static inline uint64_t translate_sprr_pte(uint64_t pte, uint64_t sprr0, uint64_t sprr1) {
    if (!(pte & 1ULL)) return 0ULL;
    uint32_t idx = pte_sprr_idx(pte);
    uint64_t p = decode_sprr_perm_bits((uint32_t)((sprr0 >> (idx * 4U)) & 0xfULL),
                                       (uint32_t)((sprr1 >> (idx * 4U)) & 0xfULL));
    return (p == ~0ULL) ? 0ULL : ((pte & ~((0x3ULL << 6) | (1ULL << 53) | (1ULL << 54))) | p);
}
static inline uint64_t translate_lut_leaf_pte(uint64_t pte, const sprr_lut_t *lut) {
    uint64_t p = lut->perm[pte_sprr_idx(pte)];
    return (p == ~0ULL) ? 0ULL : ((pte & ~((0x3ULL << 6) | (1ULL << 53) | (1ULL << 54))) | p);
}
static inline uint64_t translate_lut_block_pte(uint64_t pte, const sprr_lut_t *lut) {
    return ((pte & 3ULL) == 1ULL) ? translate_lut_leaf_pte(pte, lut) : 0ULL;
}

// MARK: - Code Copies

/*
 * EL0 reads SPRR_PERM_EL0 some ten million times while iOS boots, nearly always from a few pages of the shared
 * cache, and each time takes an exception into the kernel and a trap out of it. EL0 gets a copy of such a page in
 * which these instructions read SCXTNUM_EL0 instead, which holds the same value. The guest's own page must stay as
 * it is: the kernel may check it against the code signature again at any time, and kills whoever runs it if it
 * differs.
 */
static inline uint64_t code_copy_ipa(const vphone_shadow_t *sh) { return sh->ipa_base + VPHONE_SHADOW_ARENA_SZ; }

static inline bool page_eq_16k_neon(const void *a, const void *b) {
    const uint64_t *pa = (const uint64_t *)a, *pb = (const uint64_t *)b;
    for (uint32_t i = 0; i < 2048U; i += 16U) {
        uint64x2_t d0 = veorq_u64(vld1q_u64(pa + i),       vld1q_u64(pb + i));
        uint64x2_t d1 = veorq_u64(vld1q_u64(pa + i + 2U),  vld1q_u64(pb + i + 2U));
        uint64x2_t d2 = veorq_u64(vld1q_u64(pa + i + 4U),  vld1q_u64(pb + i + 4U));
        uint64x2_t d3 = veorq_u64(vld1q_u64(pa + i + 6U),  vld1q_u64(pb + i + 6U));
        uint64x2_t d4 = veorq_u64(vld1q_u64(pa + i + 8U),  vld1q_u64(pb + i + 8U));
        uint64x2_t d5 = veorq_u64(vld1q_u64(pa + i + 10U), vld1q_u64(pb + i + 10U));
        uint64x2_t d6 = veorq_u64(vld1q_u64(pa + i + 12U), vld1q_u64(pb + i + 12U));
        uint64x2_t d7 = veorq_u64(vld1q_u64(pa + i + 14U), vld1q_u64(pb + i + 14U));
        uint64x2_t acc = vorrq_u64(vorrq_u64(vorrq_u64(d0, d1), vorrq_u64(d2, d3)),
                                   vorrq_u64(vorrq_u64(d4, d5), vorrq_u64(d6, d7)));
        if (__builtin_expect(vmaxvq_u32(vreinterpretq_u32_u64(acc)) != 0U, 0)) return false;
    }
    return true;
}

static inline uint64_t page_hash_16k_neon(const void *p) {
    const uint64_t *w = (const uint64_t *)p;
    uint64x2_t h0 = vdupq_n_u64(0x9e3779b97f4a7c15ULL);
    uint64x2_t h1 = vdupq_n_u64(0xbf58476d1ce4e5b9ULL);
    for (uint32_t i = 0; i < 2048U; i += 8U) {
        h0 = veorq_u64(vaddq_u64(h0, vld1q_u64(w + i)),      vld1q_u64(w + i + 2U));
        h1 = veorq_u64(vaddq_u64(h1, vld1q_u64(w + i + 4U)), vld1q_u64(w + i + 6U));
    }
    uint64_t x = vgetq_lane_u64(h0, 0) ^ (vgetq_lane_u64(h0, 1) * 0x94d049bb133111ebULL) ^
                 (vgetq_lane_u64(h1, 0) * 0xff51afd7ed558ccdULL) ^ vgetq_lane_u64(h1, 1);
    return x ^ (x >> 33);
}

/* The guest can put other contents into a page that was copied, but only while the page is not mapped, so it is
 * enough to look when an entry for it is made. */
static __attribute__((noinline)) uint64_t use_code_copy(vphone_shadow_t *sh, uint64_t ns, _Atomic uint16_t *copy_no, uint16_t val) {
    size_t off = (size_t)(val - 1U) * VPHONE_PAGE_SZ;
    if (!page_eq_16k_neon(guest_u64(sh, ns & PTE_PA_MASK), sh->code_orig + off)) {
        atomic_store_explicit(copy_no, 0U, memory_order_relaxed);
        return ns;
    }
    return (ns & ~PTE_PA_MASK) | (code_copy_ipa(sh) + off);
}
static inline uint64_t with_code_copy(vphone_shadow_t *sh, uint64_t ns) {
    if (__builtin_expect(sh->copy_cnt == 0U || (ns & PTE_EL0_PERM_MASK) != PTE_EL0_RX || !valid_pa(sh, ns & PTE_PA_MASK), 1))
        return ns;
    _Atomic uint16_t *copy_no = &sh->copy_of_page[((ns & PTE_PA_MASK) - sh->dram_base) / VPHONE_PAGE_SZ];
    uint16_t val = atomic_load_explicit(copy_no, memory_order_relaxed);
    return val ? use_code_copy(sh, ns, copy_no, val) : ns;
}
static inline uint64_t shadow_leaf(vphone_shadow_t *sh, uint64_t pte, const sprr_lut_t *lut) {
    return ((pte & 3ULL) == 3ULL) ? with_code_copy(sh, translate_lut_leaf_pte(pte, lut)) : 0ULL;
}

// MARK: - Two-Bank Allocator, Recycling & Reference Management

static inline void recycle_zeroed_page(vphone_shadow_t *sh, uint32_t idx) {
    uint32_t b = sh->meta[idx].bank;
    uint16_t qp = sh->qpos[b];
    int32_t old = sh->quarantine[b][qp];
    sh->quarantine[b][qp] = (int32_t)idx;
    sh->qpos[b] = (uint16_t)((qp + 1U) & (SHADOW_QUAR_SZ - 1U));
    if (old >= 0) { sh->meta[old].next_free = sh->free_head[b]; sh->free_head[b] = old; }
}

static void reset_bank_meta(vphone_shadow_t *sh, uint32_t b, bool reset_bump) {
    uint32_t base = b * SHADOW_BANK_PAGES, n = sh->bank_bump[b];
    if (reset_bump) sh->bank_bump[b] = 0U;
    for (uint32_t k = 0; k < n; k++) meta_init_empty(&sh->meta[base + k], b);
    sh->bank_live[b] = 0U; sh->free_head[b] = -1; sh->qpos[b] = 0U;
    memset(sh->quarantine[b], 0xff, sizeof(sh->quarantine[b]));
}

static void switch_active_bank(vphone_shadow_t *sh) {
    uint32_t old_b = sh->active_bank, new_b = old_b ^ 1U;
    memset(sh->key_heads, 0xff, sizeof(sh->key_heads));
    memset(sh->gpa_heads, 0xff, sizeof(sh->gpa_heads));
    reset_bank_meta(sh, old_b, false); /* Leave old_b PTE bytes intact for in-flight vCPUs. */
    reset_bank_meta(sh, new_b, true);
    sh->active_bank = new_b;
    atomic_fetch_add_explicit(&sh->arena_gen, 1ULL, memory_order_release);
    vphone_shadow_bank_switch_fn cb = atomic_load_explicit(&sh->on_bank_switch, memory_order_acquire);
    if (cb) cb();
}

void vphone_shadow_set_bank_switch_cb(vphone_shadow_t *sh, void (*cb)(void)) {
    if (sh && atomic_load_explicit(&sh->on_bank_switch, memory_order_relaxed) != cb)
        atomic_store_explicit(&sh->on_bank_switch, cb, memory_order_release);
}

void vphone_shadow_set_change_cb(vphone_shadow_t *sh, void (*cb)(uint64_t va, uint32_t npages)) {
    if (sh && atomic_load_explicit(&sh->on_change, memory_order_relaxed) != cb)
        atomic_store_explicit(&sh->on_change, cb, memory_order_release);
}

/* A valid entry was changed or removed, so a TLB may hold the old translation: tell the host before
 * the lock is released. Whoever takes the lock next finds the entry already up to date and could not
 * know otherwise. `npages` 0 stands for everything: a table that left the shadow took all its pages along,
 * and other CPUs may be in calls for any of them, so it counts as everything too.
 * A note stands for the changes before it only. Another CPU may flush and settle it at once, also under the read
 * lock, so every change needs a note after it, before the lock of its table is released. */
static inline void note_change(vphone_shadow_t *sh, uint64_t va, uint32_t npages) {
    atomic_fetch_add_explicit(&sh->tlbis, 1ULL, memory_order_relaxed);
    vphone_shadow_change_fn cb = atomic_load_explicit(&sh->on_change, memory_order_acquire);
    if (cb) cb(va, npages);
}

/* What a call for a range changed: `pages`, entries of its own pages, and `tables`, a table or block on the way. */
static inline void note_range_change(vphone_shadow_t *sh, uint64_t va, uint32_t npages, bool pages, bool tables,
                                     bool *out_tlbi, bool *out_tables) {
    if (tables) note_change(sh, 0ULL, 0U);
    else if (pages) note_change(sh, va, npages ? npages : 1U);
    if (out_tlbi) *out_tlbi = pages || tables;
    if (out_tables) *out_tables = tables;
}

static bool find_or_alloc(vphone_shadow_t *sh, uint64_t gpa, uint64_t sprr0, uint64_t sprr1,
                          uint8_t level, bool alloc, uint32_t *out_idx, bool *out_reset) {
    uint64_t eff_key = vphone_shadow_eff_perm_key(sprr0, sprr1);
    uint32_t kh = key_hash(gpa, eff_key, level);
    for (int32_t cur = sh->key_heads[kh]; cur >= 0; cur = sh->meta[cur].next_hash) {
        const shadow_page_meta_t *m = &sh->meta[cur];
        if (m->guest_pa == gpa && m->eff_key == eff_key && m->level == level) {
            *out_idx = (uint32_t)cur;
            return true;
        }
    }
    if (!alloc) return false;
    uint32_t b = sh->active_bank, idx = 0;
    if (sh->free_head[b] >= 0) { idx = (uint32_t)sh->free_head[b]; sh->free_head[b] = sh->meta[idx].next_free; }
    else if (sh->bank_bump[b] < SHADOW_BANK_PAGES) idx = b * SHADOW_BANK_PAGES + sh->bank_bump[b]++;
    else { switch_active_bank(sh); if (out_reset) *out_reset = true; return false; }

    uint32_t chunk = idx / SHADOW_CHUNK_PAGES;
    if (!(sh->chunk_mapped_mask & (1ULL << chunk))) {
        size_t chunk_off = (size_t)chunk * SHADOW_CHUNK_PAGES * VPHONE_PAGE_SZ;
        size_t chunk_sz = (size_t)SHADOW_CHUNK_PAGES * VPHONE_PAGE_SZ;
        if (hv_vm_map(sh->arena + chunk_off, sh->ipa_base + chunk_off, chunk_sz,
                      HV_MEMORY_READ | HV_MEMORY_WRITE) == HV_SUCCESS)
            sh->chunk_mapped_mask |= (1ULL << chunk);
    }
    uint8_t *page_ptr = sh->arena + (size_t)idx * VPHONE_PAGE_SZ;
    memset(page_ptr, 0, VPHONE_PAGE_SZ);
    __asm__ volatile("dsb ishst" ::: "memory");
    shadow_page_meta_t *m = &sh->meta[idx];
    meta_init_empty(m, b);
    m->guest_pa = gpa; m->sprr0 = sprr0; m->sprr1 = sprr1; m->eff_key = eff_key;
    m->level = level; m->in_use = 1U;
    m->next_hash = sh->key_heads[kh]; sh->key_heads[kh] = (int32_t)idx;
    uint32_t gh = gpa_hash(gpa);
    m->next_gpa = sh->gpa_heads[gh]; sh->gpa_heads[gh] = (int32_t)idx;
    sh->bank_live[b]++;
    *out_idx = idx;
    return true;
}

static inline void unlink_child_slot(vphone_shadow_t *sh, uint64_t old_se,
                                     uint32_t parent_idx, uint32_t slot) {
    uint64_t spa = old_se & PTE_PA_MASK;
    if (spa < sh->ipa_base || (spa - sh->ipa_base) >= VPHONE_SHADOW_ARENA_SZ) return;
    uint32_t cidx = (uint32_t)((spa - sh->ipa_base) / VPHONE_PAGE_SZ);
    shadow_page_meta_t *cm = &sh->meta[cidx];
    if (cm->refcnt > 0U) {
        cm->refcnt--;
        if (cm->parent_idx == (int32_t)parent_idx && cm->parent_slot == (uint16_t)slot)
            cm->parent_idx = -1;
        if (cm->refcnt == 0U && !cm->in_use && cm->bank == sh->active_bank)
            recycle_zeroed_page(sh, cidx);
    }
}

static inline void clear_shadow_slot(vphone_shadow_t *sh, uint64_t *s_tbl,
                                     uint32_t parent_idx, uint32_t slot, bool *tlbi) {
    uint64_t old_se = s_tbl[slot];
    if (!old_se) return;
    if ((old_se & 3ULL) == 3ULL) unlink_child_slot(sh, old_se, parent_idx, slot);
    if (old_se & 3ULL) *tlbi = true;
    s_tbl[slot] = 0ULL;
}

static inline void set_l2_block_slot(vphone_shadow_t *sh, uint64_t *s_l2, uint32_t sh_l2_idx,
                                     uint32_t i2, uint64_t e2, const sprr_lut_t *lut, bool *tlbi) {
    uint64_t ns = translate_lut_block_pte(e2, lut), old_se = s_l2[i2];
    if (old_se == ns) return;
    if ((old_se & 3ULL) == 3ULL) unlink_child_slot(sh, old_se, sh_l2_idx, i2);
    if (old_se & 3ULL) *tlbi = true;
    s_l2[i2] = ns;
    atomic_fetch_add_explicit(&sh->ptes, 1ULL, memory_order_relaxed);
}

static bool link_child(vphone_shadow_t *sh, uint32_t parent_idx, uint32_t slot,
                       uint64_t e, uint64_t sprr0, uint64_t sprr1, uint8_t child_level,
                       uint64_t *out_child_gpa, uint32_t *out_child_idx, bool *tlbi, bool *reset) {
    uint64_t *s_tbl = page_u64(sh, parent_idx), gpa = e & PTE_PA_MASK;
    if ((e & 3ULL) != 3ULL || !valid_pa(sh, gpa)) {
        clear_shadow_slot(sh, s_tbl, parent_idx, slot, tlbi);
        return false;
    }
    uint32_t cidx = 0;
    if (!find_or_alloc(sh, gpa, sprr0, sprr1, child_level, true, &cidx, reset) || *reset)
        return false;
    uint64_t spa = sh->ipa_base + (uint64_t)cidx * VPHONE_PAGE_SZ;
    uint64_t new_se = (e & ~PTE_PA_MASK & ~(0x1fULL << 59)) | spa, old_se = s_tbl[slot];
    if (old_se != new_se) {
        if ((old_se & 3ULL) == 3ULL) unlink_child_slot(sh, old_se, parent_idx, slot);
        if (old_se & 3ULL) *tlbi = true;
        s_tbl[slot] = new_se;
        shadow_page_meta_t *cm = &sh->meta[cidx];
        if (++cm->refcnt == 1U) { cm->parent_idx = (int32_t)parent_idx; cm->parent_slot = (uint16_t)slot; }
        else cm->parent_idx = -1;
    }
    *out_child_gpa = gpa; *out_child_idx = cidx;
    return true;
}

static uint32_t collect_gpa_variants(const vphone_shadow_t *sh, uint64_t gpa, uint8_t level,
                                     bool require_init, uint32_t *out, uint32_t max_out) {
    uint32_t cnt = 0, gh = gpa_hash(gpa);
    for (int32_t cur = sh->gpa_heads[gh]; cur >= 0; cur = sh->meta[cur].next_gpa) {
        const shadow_page_meta_t *m = &sh->meta[cur];
        if (m->guest_pa == gpa && m->level == level && (!require_init || m->initialized)) {
            if (cnt < max_out) out[cnt] = (uint32_t)cur;
            cnt++;
        }
    }
    return cnt;
}

// MARK: - Cacheless NEON Shadow Table Synchronization

static inline uint64_t sync_l3_quad(vphone_shadow_t *sh, const uint64_t *g, uint64_t *s,
                                    const sprr_lut_t *lut, bool *tlbi) {
    uint64_t added = 0ULL;
    for (uint32_t j = 0; j < 4U; j++) {
        uint64_t ns = shadow_leaf(sh, g[j], lut);
        if (s[j] != ns) { if (s[j] & 3ULL) *tlbi = true; s[j] = ns; added++; }
    }
    return added;
}

static void sync_l3_full(vphone_shadow_t *sh, uint64_t g_l3_pa, uint32_t sh_l3_idx,
                         const sprr_lut_t *lut, uint64_t sync_seq, bool *tlbi) {
    shadow_page_meta_t *m = &sh->meta[sh_l3_idx];
    uint64_t cur_l3_gen = atomic_load_explicit(&g_l3_dirty_gen, memory_order_acquire);
    if (m->initialized && (m->last_sync_seq == sync_seq || m->shared_gen == cur_l3_gen)) {
        m->last_sync_seq = sync_seq;
        return;
    }
    const uint64_t *g = guest_u64(sh, g_l3_pa);
    uint64_t *s = page_u64(sh, sh_l3_idx);
    uint64_t pte_adds = 0ULL;

    if (!m->initialized) {
        for (uint32_t i = 0; i < 2048U; i += 8U) {
            uint64x2_t g0 = vld1q_u64(g + i),      g1 = vld1q_u64(g + i + 2U);
            uint64x2_t g2 = vld1q_u64(g + i + 4U), g3 = vld1q_u64(g + i + 6U);
            uint64x2_t gor = vorrq_u64(vorrq_u64(g0, g1), vorrq_u64(g2, g3));
            if (__builtin_expect(vmaxvq_u32(vreinterpretq_u32_u64(gor)) == 0U, 1)) continue;
            for (uint32_t j = i; j < i + 8U; j++) {
                uint64_t ns = shadow_leaf(sh, g[j], lut);
                if (ns) { s[j] = ns; pte_adds++; }
            }
        }
        if (pte_adds) atomic_fetch_add_explicit(&sh->ptes, pte_adds, memory_order_relaxed);
        m->initialized = 1U;
        m->shared_gen = cur_l3_gen;
        m->last_sync_seq = sync_seq;
        return;
    }

    for (uint32_t i = 0; i < 2048U; i += 8U) {
        uint64x2_t g0 = vld1q_u64(g + i),      g1 = vld1q_u64(g + i + 2U);
        uint64x2_t g2 = vld1q_u64(g + i + 4U), g3 = vld1q_u64(g + i + 6U);
        uint64x2_t s0 = vld1q_u64(s + i),      s1 = vld1q_u64(s + i + 2U);
        uint64x2_t s2 = vld1q_u64(s + i + 4U), s3 = vld1q_u64(s + i + 6U);
        uint64x2_t lo = vorrq_u64(vorrq_u64(g0, g1), vorrq_u64(s0, s1));
        uint64x2_t hi = vorrq_u64(vorrq_u64(g2, g3), vorrq_u64(s2, s3));
        if (__builtin_expect(vmaxvq_u32(vreinterpretq_u32_u64(vorrq_u64(lo, hi))) == 0U, 1)) continue;
        if (vmaxvq_u32(vreinterpretq_u32_u64(lo)) != 0U) pte_adds += sync_l3_quad(sh, g + i, s + i, lut, tlbi);
        if (vmaxvq_u32(vreinterpretq_u32_u64(hi)) != 0U) pte_adds += sync_l3_quad(sh, g + i + 4U, s + i + 4U, lut, tlbi);
    }
    if (pte_adds) atomic_fetch_add_explicit(&sh->ptes, pte_adds, memory_order_relaxed);
    m->shared_gen = cur_l3_gen;
    m->last_sync_seq = sync_seq;
}

static void sync_l2_full(vphone_shadow_t *sh, uint64_t g_l2_pa, uint32_t sh_l2_idx,
                         uint64_t sprr0, uint64_t sprr1, const sprr_lut_t *lut,
                         uint64_t sync_seq, bool *tlbi, bool *reset) {
    shadow_page_meta_t *m = &sh->meta[sh_l2_idx];
    if (m->initialized && m->last_sync_seq == sync_seq) return;
    uint64_t cur_sgen = atomic_load_explicit(&g_shared_l2_gen, memory_order_acquire);
    if (m->initialized &&
        (is_exact_shared_l2(g_l2_pa) || vphone_shadow_get_l2_owner(g_l2_pa) == 1ULL) &&
        m->shared_gen == cur_sgen) {
        m->last_sync_seq = sync_seq;
        return;
    }

    const uint64_t *g = guest_u64(sh, g_l2_pa);
    uint64_t *s = page_u64(sh, sh_l2_idx);
    for (uint32_t i = 0; i < 2048U && !*reset; i += 4U) {
        uint64x2_t g0 = vld1q_u64(g + i), g1 = vld1q_u64(g + i + 2U);
        uint64x2_t s0 = vld1q_u64(s + i), s1 = vld1q_u64(s + i + 2U);
        uint64x2_t nz = vorrq_u64(vorrq_u64(g0, g1), vorrq_u64(s0, s1));
        if (__builtin_expect(vmaxvq_u32(vreinterpretq_u32_u64(nz)) == 0U, 1)) continue;
        for (uint32_t i2 = i; i2 < i + 4U && !*reset; i2++) {
            uint64_t e2 = g[i2];
            if (!e2 && !s[i2]) continue;
            if ((e2 & 3ULL) == 1ULL) {
                set_l2_block_slot(sh, s, sh_l2_idx, i2, e2, lut, tlbi);
            } else if ((e2 & 3ULL) == 3ULL) {
                uint64_t g_l3 = 0; uint32_t sh_l3 = 0;
                if (link_child(sh, sh_l2_idx, i2, e2, sprr0, sprr1, 3U, &g_l3, &sh_l3, tlbi, reset))
                    sync_l3_full(sh, g_l3, sh_l3, lut, sync_seq, tlbi);
            } else {
                clear_shadow_slot(sh, s, sh_l2_idx, i2, tlbi);
            }
        }
    }
    if (!*reset) { m->initialized = 1U; m->shared_gen = cur_sgen; m->last_sync_seq = sync_seq; }
}

static void sync_l1_tree(vphone_shadow_t *sh, uint64_t guest_l1_pa, uint32_t sh_l1_idx,
                         uint64_t sprr0, uint64_t sprr1, const sprr_lut_t *lut,
                         uint64_t sync_seq, bool *tlbi, bool *reset) {
    const uint64_t *g = guest_u64(sh, guest_l1_pa);
    uint64_t *s = page_u64(sh, sh_l1_idx);
    for (uint32_t i = 0; i < 2048U && !*reset; i += 4U) {
        uint64x2_t g0 = vld1q_u64(g + i), g1 = vld1q_u64(g + i + 2U);
        uint64x2_t s0 = vld1q_u64(s + i), s1 = vld1q_u64(s + i + 2U);
        uint64x2_t nz = vorrq_u64(vorrq_u64(g0, g1), vorrq_u64(s0, s1));
        if (__builtin_expect(vmaxvq_u32(vreinterpretq_u32_u64(nz)) == 0U, 1)) continue;
        for (uint32_t i1 = i; i1 < i + 4U && !*reset; i1++) {
            uint64_t e1 = g[i1], g_l2 = 0; uint32_t sh_l2 = 0;
            if ((e1 || s[i1]) && link_child(sh, sh_l1_idx, i1, e1, sprr0, sprr1, 2U, &g_l2, &sh_l2, tlbi, reset)) {
                mark_l2_owner(g_l2, guest_l1_pa);
                sync_l2_full(sh, g_l2, sh_l2, sprr0, sprr1, lut, sync_seq, tlbi, reset);
            }
        }
    }
    if (!*reset) { sh->meta[sh_l1_idx].initialized = 1U; sh->meta[sh_l1_idx].last_sync_seq = sync_seq; }
}

uint64_t vphone_shadow_sync_full_coherent(vphone_shadow_t *sh, uint64_t guest_l1_pa,
                                          uint64_t sprr0, uint64_t sprr1,
                                          uint64_t root_ep, uint64_t nf_seq,
                                          uint64_t root_va, uint64_t shared_va, bool *out_tlbi) {
    if (!sh || !valid_pa(sh, guest_l1_pa)) return 0ULL;
    vphone_shadow_mark_known_root(guest_l1_pa);
    if (root_va != ~0ULL && shared_va != ~0ULL) {
        pthread_rwlock_rdlock(&sh->rwlock);
        uint32_t fast_l1 = 0;
        if (find_or_alloc(sh, guest_l1_pa, sprr0, sprr1, 1U, false, &fast_l1, NULL)) {
            os_unfair_lock *lk = &sh->leaf_locks[fast_l1 & (SHADOW_LEAF_LOCKS - 1U)].lock;
            os_unfair_lock_lock(lk);
            const shadow_page_meta_t *m = &sh->meta[fast_l1];
            bool hit = (m->initialized && m->tag_valid && m->tag_ep == root_ep &&
                        m->tag_nf == nf_seq && m->tag_rv == root_va && m->tag_sv == shared_va);
            os_unfair_lock_unlock(lk);
            if (hit) {
                uint64_t fast_ipa = sh->ipa_base + (uint64_t)fast_l1 * VPHONE_PAGE_SZ;
                if (out_tlbi) *out_tlbi = false;
                pthread_rwlock_unlock(&sh->rwlock);
                return fast_ipa;
            }
        }
        pthread_rwlock_unlock(&sh->rwlock);
    }
    pthread_rwlock_wrlock(&sh->rwlock);
    uint32_t sh_l1 = 0;
    if (root_va != ~0ULL && shared_va != ~0ULL &&
        find_or_alloc(sh, guest_l1_pa, sprr0, sprr1, 1U, false, &sh_l1, NULL)) {
        const shadow_page_meta_t *m = &sh->meta[sh_l1];
        if (m->initialized && m->tag_valid && m->tag_ep == root_ep &&
            m->tag_nf == nf_seq && m->tag_rv == root_va && m->tag_sv == shared_va) {
            uint64_t fast_ipa = sh->ipa_base + (uint64_t)sh_l1 * VPHONE_PAGE_SZ;
            if (out_tlbi) *out_tlbi = false;
            pthread_rwlock_unlock(&sh->rwlock);
            return fast_ipa;
        }
    }
    atomic_fetch_add_explicit(&sh->full_syncs, 1ULL, memory_order_relaxed);
    bool seen = false;
    for (uint32_t i = 0; i < sh->root_cnt; i++) if (sh->roots[i] == guest_l1_pa) { seen = true; break; }
    if (!seen && sh->root_cnt < SHADOW_MAX_ROOTS) sh->roots[sh->root_cnt++] = guest_l1_pa;
    sprr_lut_t lut;
    build_sprr_lut(&lut, sprr0, sprr1);
    bool tlbi = false, finished = false;
    for (int attempt = 0; attempt < 2; attempt++) {
        bool reset = false;
        if (!find_or_alloc(sh, guest_l1_pa, sprr0, sprr1, 1U, true, &sh_l1, &reset)) {
            if (reset) { tlbi = true; continue; }
            break;
        }
        sync_l1_tree(sh, guest_l1_pa, sh_l1, sprr0, sprr1, &lut, ++sh->sync_seq, &tlbi, &reset);
        if (!reset) { finished = true; break; }
        tlbi = true;
    }
    if (finished && root_va != ~0ULL && shared_va != ~0ULL) {
        shadow_page_meta_t *m = &sh->meta[sh_l1];
        m->tag_ep = root_ep; m->tag_nf = nf_seq; m->tag_rv = root_va; m->tag_sv = shared_va;
        m->tag_valid = 1U;
    } else if (finished) {
        sh->meta[sh_l1].tag_valid = 0U;
    }
    if (!finished || tlbi) note_change(sh, 0ULL, 0U);
    if (out_tlbi) *out_tlbi = finished ? tlbi : true;
    uint64_t root_ipa = finished ? (sh->ipa_base + (uint64_t)sh_l1 * VPHONE_PAGE_SZ) : 0ULL;
    __asm__ volatile("dsb ishst" ::: "memory");
    pthread_rwlock_unlock(&sh->rwlock);
    return root_ipa;
}

static inline uint32_t shadow_epoch_idx(uint64_t pa) {
    return (uint32_t)(((pa >> 14) * 11400714819323198485ULL) & 1023U);
}

static inline bool shadow_sample_quiescent_tags(
    const vphone_shadow_t *sh, uint64_t guest_l1_pa,
    const _Atomic uint_fast64_t *ep_ptr, const _Atomic uint_fast64_t *nf_ptr,
    const _Atomic uint_fast64_t *rd_ptr, const _Atomic uint_fast64_t *rp_ptr,
    const _Atomic uint_fast64_t *sd_ptr, const _Atomic uint_fast64_t *sp_ptr,
    uint64_t *ep, uint64_t *nf, uint64_t *ra, uint64_t *sa, uint64_t *rd_out, uint64_t *sd_out) {
    *ep = ep_ptr ? atomic_load_explicit((_Atomic uint_fast64_t *)ep_ptr, memory_order_acquire) : 0ULL;
    *nf = nf_ptr ? atomic_load_explicit((_Atomic uint_fast64_t *)nf_ptr, memory_order_acquire) : 0ULL;
    if (!rd_ptr || !rp_ptr || !sd_ptr || !sp_ptr) {
        *ra = ~0ULL; *sa = ~0ULL;
        if (rd_out) *rd_out = ~0ULL;
        if (sd_out) *sd_out = ~0ULL;
        return false;
    }
    uint32_t eidx = shadow_epoch_idx(guest_l1_pa);
    uint64_t cur_ra = atomic_load_explicit((_Atomic uint64_t *)&sh->root_va_applied[eidx], memory_order_acquire);
    uint64_t cur_sa = atomic_load_explicit((_Atomic uint64_t *)&sh->shared_va_applied, memory_order_acquire);
    uint64_t rd = atomic_load_explicit((_Atomic uint_fast64_t *)rd_ptr, memory_order_acquire);
    uint64_t sd = atomic_load_explicit((_Atomic uint_fast64_t *)sd_ptr, memory_order_acquire);
    uint64_t rp = atomic_load_explicit((_Atomic uint_fast64_t *)rp_ptr, memory_order_acquire);
    uint64_t sp = atomic_load_explicit((_Atomic uint_fast64_t *)sp_ptr, memory_order_acquire);
    if (rd == rp && sd == sp) {
        *ra = cur_ra; *sa = cur_sa;
        if (rd_out) *rd_out = rd;
        if (sd_out) *sd_out = sd;
        return true;
    }
    *ra = ~0ULL; *sa = ~0ULL;
    if (rd_out) *rd_out = ~0ULL;
    if (sd_out) *sd_out = ~0ULL;
    return false;
}

uint64_t vphone_shadow_sync_full_coherent_atomic(
    vphone_shadow_t *sh, uint64_t guest_l1_pa, uint64_t sprr0, uint64_t sprr1,
    const _Atomic uint_fast64_t *ep_ptr, const _Atomic uint_fast64_t *nf_ptr,
    const _Atomic uint_fast64_t *rd_ptr, const _Atomic uint_fast64_t *rp_ptr,
    const _Atomic uint_fast64_t *sd_ptr, const _Atomic uint_fast64_t *sp_ptr,
    uint64_t *out_ep, uint64_t *out_nf, uint64_t *out_rv, uint64_t *out_sv, bool *out_tlbi) {
    if (!sh || !valid_pa(sh, guest_l1_pa)) return 0ULL;
    vphone_shadow_mark_known_root(guest_l1_pa);
    uint64_t ep = 0ULL, nf = 0ULL, ra = ~0ULL, sa = ~0ULL, rd = ~0ULL, sd = ~0ULL;
    pthread_rwlock_rdlock(&sh->rwlock);
    if (shadow_sample_quiescent_tags(sh, guest_l1_pa, ep_ptr, nf_ptr, rd_ptr, rp_ptr, sd_ptr, sp_ptr, &ep, &nf, &ra, &sa, &rd, &sd)) {
        uint32_t fast_l1 = 0;
        if (find_or_alloc(sh, guest_l1_pa, sprr0, sprr1, 1U, false, &fast_l1, NULL)) {
            os_unfair_lock *lk = &sh->leaf_locks[fast_l1 & (SHADOW_LEAF_LOCKS - 1U)].lock;
            os_unfair_lock_lock(lk);
            const shadow_page_meta_t *m = &sh->meta[fast_l1];
            bool hit = (m->initialized && m->tag_valid && m->tag_ep == ep &&
                        m->tag_nf == nf && m->tag_rv == ra && m->tag_sv == sa);
            os_unfair_lock_unlock(lk);
            if (hit) {
                uint64_t fast_ipa = sh->ipa_base + (uint64_t)fast_l1 * VPHONE_PAGE_SZ;
                if (out_ep) *out_ep = ep;
                if (out_nf) *out_nf = nf;
                if (out_rv) *out_rv = rd;
                if (out_sv) *out_sv = sd;
                if (out_tlbi) *out_tlbi = false;
                pthread_rwlock_unlock(&sh->rwlock);
                return fast_ipa;
            }
        }
    }
    pthread_rwlock_unlock(&sh->rwlock);

    pthread_rwlock_wrlock(&sh->rwlock);
    uint32_t sh_l1 = 0;
    uint64_t ep_pre = 0ULL, nf_pre = 0ULL, ra_pre = ~0ULL, sa_pre = ~0ULL, rd_pre = ~0ULL, sd_pre = ~0ULL;
    bool q_pre = shadow_sample_quiescent_tags(sh, guest_l1_pa, ep_ptr, nf_ptr, rd_ptr, rp_ptr, sd_ptr, sp_ptr,
                                              &ep_pre, &nf_pre, &ra_pre, &sa_pre, &rd_pre, &sd_pre);
    if (q_pre && find_or_alloc(sh, guest_l1_pa, sprr0, sprr1, 1U, false, &sh_l1, NULL)) {
        const shadow_page_meta_t *m = &sh->meta[sh_l1];
        if (m->initialized && m->tag_valid && m->tag_ep == ep_pre &&
            m->tag_nf == nf_pre && m->tag_rv == ra_pre && m->tag_sv == sa_pre) {
            uint64_t fast_ipa = sh->ipa_base + (uint64_t)sh_l1 * VPHONE_PAGE_SZ;
            if (out_ep) *out_ep = ep_pre;
            if (out_nf) *out_nf = nf_pre;
            if (out_rv) *out_rv = rd_pre;
            if (out_sv) *out_sv = sd_pre;
            if (out_tlbi) *out_tlbi = false;
            pthread_rwlock_unlock(&sh->rwlock);
            return fast_ipa;
        }
    }
    atomic_fetch_add_explicit(&sh->full_syncs, 1ULL, memory_order_relaxed);
    bool seen = false;
    for (uint32_t i = 0; i < sh->root_cnt; i++) if (sh->roots[i] == guest_l1_pa) { seen = true; break; }
    if (!seen && sh->root_cnt < SHADOW_MAX_ROOTS) sh->roots[sh->root_cnt++] = guest_l1_pa;
    sprr_lut_t lut;
    build_sprr_lut(&lut, sprr0, sprr1);
    bool tlbi = false, finished = false;
    for (int attempt = 0; attempt < 2; attempt++) {
        bool reset = false;
        if (!find_or_alloc(sh, guest_l1_pa, sprr0, sprr1, 1U, true, &sh_l1, &reset)) {
            if (reset) { tlbi = true; continue; }
            break;
        }
        sync_l1_tree(sh, guest_l1_pa, sh_l1, sprr0, sprr1, &lut, ++sh->sync_seq, &tlbi, &reset);
        if (!reset) { finished = true; break; }
        tlbi = true;
    }
    uint64_t ep_post = 0ULL, nf_post = 0ULL, ra_post = ~0ULL, sa_post = ~0ULL, rd_post = ~0ULL, sd_post = ~0ULL;
    bool q_post = shadow_sample_quiescent_tags(sh, guest_l1_pa, ep_ptr, nf_ptr, rd_ptr, rp_ptr, sd_ptr, sp_ptr,
                                               &ep_post, &nf_post, &ra_post, &sa_post, &rd_post, &sd_post);
    bool stable = q_pre && q_post &&
                  ep_pre == ep_post && nf_pre == nf_post &&
                  ra_pre == ra_post && sa_pre == sa_post &&
                  rd_pre == rd_post && sd_pre == sd_post;
    if (finished && stable) {
        shadow_page_meta_t *m = &sh->meta[sh_l1];
        m->tag_ep = ep_pre; m->tag_nf = nf_pre; m->tag_rv = ra_pre; m->tag_sv = sa_pre;
        m->tag_valid = 1U;
    } else if (finished) {
        sh->meta[sh_l1].tag_valid = 0U;
    }
    /* Return pre-walk epochs so any concurrent bump during sync_l1_tree forces re-check. */
    if (out_ep) *out_ep = ep_pre;
    if (out_nf) *out_nf = nf_pre;
    if (out_rv) *out_rv = stable ? rd_pre : ~0ULL;
    if (out_sv) *out_sv = stable ? sd_pre : ~0ULL;
    if (!finished || tlbi) note_change(sh, 0ULL, 0U);
    if (out_tlbi) *out_tlbi = finished ? tlbi : true;
    uint64_t root_ipa = finished ? (sh->ipa_base + (uint64_t)sh_l1 * VPHONE_PAGE_SZ) : 0ULL;
    __asm__ volatile("dsb ishst" ::: "memory");
    pthread_rwlock_unlock(&sh->rwlock);
    return root_ipa;
}

uint64_t vphone_shadow_sync_full(vphone_shadow_t *sh, uint64_t guest_l1_pa,
                                 uint64_t sprr0, uint64_t sprr1, bool *out_tlbi) {
    return vphone_shadow_sync_full_coherent(sh, guest_l1_pa, sprr0, sprr1, 0, 0, ~0ULL, ~0ULL, out_tlbi);
}

// MARK: - Targeted VA & Range Sync Across All Active SPRR Variants

static inline void sync_l3_span(vphone_shadow_t *sh, uint32_t sh_l3, const uint64_t *g3,
                                uint32_t i3, uint32_t span, bool *tlbi) {
    const shadow_page_meta_t *m3 = &sh->meta[sh_l3];
    uint64_t *s3 = page_u64(sh, sh_l3);
    uint32_t end = i3 + span;
    uint64_t pte_adds = 0ULL;
    if (span <= 4U) {
        for (uint32_t j = i3; j < end; j++) {
            uint64_t ge = g3[j];
            uint64_t ns = ((ge & 3ULL) == 3ULL) ? with_code_copy(sh, translate_sprr_pte(ge, m3->sprr0, m3->sprr1)) : 0ULL;
            if (s3[j] != ns) { if (s3[j] & 3ULL) *tlbi = true; s3[j] = ns; pte_adds++; }
        }
        if (pte_adds) atomic_fetch_add_explicit(&sh->ptes, pte_adds, memory_order_relaxed);
        return;
    }
    sprr_lut_t lut;
    build_sprr_lut(&lut, m3->sprr0, m3->sprr1);
    uint32_t j = i3;
    for (; (j & 7U) != 0U && j < end; j++) {
        uint64_t ns = shadow_leaf(sh, g3[j], &lut);
        if (s3[j] != ns) { if (s3[j] & 3ULL) *tlbi = true; s3[j] = ns; pte_adds++; }
    }
    for (; j + 8U <= end; j += 8U) {
        uint64x2_t g0 = vld1q_u64(g3 + j),      g1 = vld1q_u64(g3 + j + 2U);
        uint64x2_t g2 = vld1q_u64(g3 + j + 4U), g3v = vld1q_u64(g3 + j + 6U);
        uint64x2_t s0 = vld1q_u64(s3 + j),      s1 = vld1q_u64(s3 + j + 2U);
        uint64x2_t s2 = vld1q_u64(s3 + j + 4U), s3v = vld1q_u64(s3 + j + 6U);
        uint64x2_t lo = vorrq_u64(vorrq_u64(g0, g1), vorrq_u64(s0, s1));
        uint64x2_t hi = vorrq_u64(vorrq_u64(g2, g3v), vorrq_u64(s2, s3v));
        if (__builtin_expect(vmaxvq_u32(vreinterpretq_u32_u64(vorrq_u64(lo, hi))) == 0U, 1)) continue;
        if (vmaxvq_u32(vreinterpretq_u32_u64(lo)) != 0U) pte_adds += sync_l3_quad(sh, g3 + j, s3 + j, &lut, tlbi);
        if (vmaxvq_u32(vreinterpretq_u32_u64(hi)) != 0U) pte_adds += sync_l3_quad(sh, g3 + j + 4U, s3 + j + 4U, &lut, tlbi);
    }
    for (; j < end; j++) {
        uint64_t ns = shadow_leaf(sh, g3[j], &lut);
        if (s3[j] != ns) { if (s3[j] & 3ULL) *tlbi = true; s3[j] = ns; pte_adds++; }
    }
    if (pte_adds) atomic_fetch_add_explicit(&sh->ptes, pte_adds, memory_order_relaxed);
}

static void sync_l2_va_variant(vphone_shadow_t *sh, uint64_t g_l2, uint32_t sh_l2,
                               uint64_t e2, uint32_t i2, uint64_t seq, bool *tlbi, bool *reset) {
    shadow_page_meta_t *m2 = &sh->meta[sh_l2];
    sprr_lut_t lut;
    if (!m2->initialized) {
        build_sprr_lut(&lut, m2->sprr0, m2->sprr1);
        sync_l2_full(sh, g_l2, sh_l2, m2->sprr0, m2->sprr1, &lut, seq, tlbi, reset);
        return;
    }
    uint64_t *s2 = page_u64(sh, sh_l2);
    if ((e2 & 3ULL) == 1ULL) {
        build_sprr_lut(&lut, m2->sprr0, m2->sprr1);
        set_l2_block_slot(sh, s2, sh_l2, i2, e2, &lut, tlbi);
    } else if ((e2 & 3ULL) == 3ULL) {
        uint64_t cgpa = 0; uint32_t sh_l3 = 0;
        if (link_child(sh, sh_l2, i2, e2, m2->sprr0, m2->sprr1, 3U, &cgpa, &sh_l3, tlbi, reset) &&
            !sh->meta[sh_l3].initialized) {
            build_sprr_lut(&lut, m2->sprr0, m2->sprr1);
            sync_l3_full(sh, cgpa, sh_l3, &lut, seq, tlbi);
        }
    } else {
        clear_shadow_slot(sh, s2, sh_l2, i2, tlbi);
    }
}

static bool sync_range_variants_locked(vphone_shadow_t *sh, uint64_t guest_l1_pa,
                                       const uint32_t *l1_vars, uint32_t nl1,
                                       uint64_t start_va, uint32_t npages, bool *out_tlbi, bool *out_tables) {
    const uint64_t *g1 = guest_u64(sh, guest_l1_pa);
    uint64_t cur_va = start_va & ~(VPHONE_PAGE_SZ - 1ULL);
    uint32_t rem = npages ? npages : 1U;
    bool tlbi = false, tables = false, reset = false;

    while (rem > 0U && !reset) {
        uint32_t i1 = (uint32_t)((cur_va >> 36) & 0x7ffULL);
        uint32_t i2 = (uint32_t)((cur_va >> 25) & 0x7ffULL);
        uint32_t i3 = (uint32_t)((cur_va >> 14) & 0x7ffULL);
        uint32_t span = (2048U - i3 < rem) ? (2048U - i3) : rem;

        uint64_t e1 = g1[i1], g_l2 = 0;
        bool has_l2 = false;
        for (uint32_t v = 0; v < nl1 && !reset; v++) {
            uint32_t sh_l1 = l1_vars[v], sh_l2 = 0;
            uint64_t cgpa = 0;
            if (link_child(sh, sh_l1, i1, e1, sh->meta[sh_l1].sprr0, sh->meta[sh_l1].sprr1,
                           2U, &cgpa, &sh_l2, &tables, &reset)) {
                g_l2 = cgpa;
                has_l2 = true;
            }
        }
        if (reset) break;
        if (!has_l2) { cur_va += (uint64_t)span * VPHONE_PAGE_SZ; rem -= span; continue; }
        mark_l2_owner(g_l2, guest_l1_pa);

        uint32_t l2_vars[SHADOW_MAX_VARS];
        uint32_t nl2 = collect_gpa_variants(sh, g_l2, 2U, false, l2_vars, SHADOW_MAX_VARS);
        if (nl2 > SHADOW_MAX_VARS) { reset = true; break; }

        uint64_t e2 = guest_u64(sh, g_l2)[i2], seq = ++sh->sync_seq;
        for (uint32_t v = 0; v < nl2 && !reset; v++) {
            sync_l2_va_variant(sh, g_l2, l2_vars[v], e2, i2, seq, &tables, &reset);
        }
        if (reset) break;

        uint64_t g_l3 = e2 & PTE_PA_MASK;
        if ((e2 & 3ULL) == 3ULL && valid_pa(sh, g_l3)) {
            uint32_t l3_vars[SHADOW_MAX_VARS];
            uint32_t nl3 = collect_gpa_variants(sh, g_l3, 3U, true, l3_vars, SHADOW_MAX_VARS);
            if (nl3 > SHADOW_MAX_VARS) { reset = true; break; }
            const uint64_t *g3 = guest_u64(sh, g_l3);
            for (uint32_t v = 0; v < nl3; v++) {
                if (sh->meta[l3_vars[v]].last_sync_seq != seq)
                    sync_l3_span(sh, l3_vars[v], g3, i3, span, &tlbi);
            }
        }

        cur_va += (uint64_t)span * VPHONE_PAGE_SZ;
        rem -= span;
    }

    if (reset) { vphone_shadow_bump_l3_dirty_gen(); vphone_shadow_bump_shared_l2_gen(); if (out_tlbi) *out_tlbi = true; if (out_tables) *out_tables = true; note_change(sh, 0ULL, 0U); return false; }
    __asm__ volatile("dsb ishst" ::: "memory");
    atomic_fetch_add_explicit(&sh->va_syncs, 1ULL, memory_order_relaxed);
    note_range_change(sh, start_va, npages, tlbi, tables, out_tlbi, out_tables);
    return true;
}

/* Fast-path leaf sync under shared rwlock + per-L3 striped leaf_locks when all L1/L2/L3 shadow
 * tables along [start_va, start_va + npages * 16 KiB) are already allocated and linked.
 * Returns true if the entire range was handled without needing structural allocation. */
static bool try_sync_existing_l3_range_rdlocked(vphone_shadow_t *sh, uint64_t guest_l1_pa,
                                                const uint32_t *l1_vars, uint32_t nl1,
                                                uint64_t start_va, uint32_t npages,
                                                bool *out_tlbi) {
    const uint64_t *g1 = guest_u64(sh, guest_l1_pa);
    uint64_t cur_va = start_va & ~(VPHONE_PAGE_SZ - 1ULL);
    uint32_t rem = npages ? npages : 1U;
    bool tlbi = false;

    /* Pass 1: verify every span already has linked, initialized L2 & L3 shadow pages and snapshot
     * the validated guest PAs so Pass 2 never re-reads concurrently mutated guest page tables. */
    enum { SHADOW_RD_MAX_SPANS = 16U };
    struct { uint64_t g_l2, g_l3; uint32_t i3, span; } spans[SHADOW_RD_MAX_SPANS];
    uint32_t nspans = 0U;
    uint64_t probe_va = cur_va;
    uint32_t probe_rem = rem;
    while (probe_rem > 0U) {
        if (nspans >= SHADOW_RD_MAX_SPANS) return false;
        uint32_t i1 = (uint32_t)((probe_va >> 36) & 0x7ffULL);
        uint32_t i2 = (uint32_t)((probe_va >> 25) & 0x7ffULL);
        uint32_t i3 = (uint32_t)((probe_va >> 14) & 0x7ffULL);
        uint32_t span = (2048U - i3 < probe_rem) ? (2048U - i3) : probe_rem;

        uint64_t e1 = g1[i1], g_l2 = e1 & PTE_PA_MASK;
        if ((e1 & 3ULL) != 3ULL || !valid_pa(sh, g_l2)) return false;
        for (uint32_t v = 0; v < nl1; v++) {
            uint64_t se1 = page_u64(sh, l1_vars[v])[i1];
            if ((se1 & 3ULL) != 3ULL) return false;
            uint64_t ipa2 = se1 & PTE_PA_MASK;
            if (ipa2 < sh->ipa_base || ipa2 >= sh->ipa_base + VPHONE_SHADOW_ARENA_SZ) return false;
            const shadow_page_meta_t *m2 = &sh->meta[(ipa2 - sh->ipa_base) >> 14];
            if (!m2->in_use || !m2->initialized || m2->level != 2U || m2->guest_pa != g_l2 ||
                m2->bank != sh->active_bank)
                return false;
        }
        uint64_t e2 = guest_u64(sh, g_l2)[i2], g_l3 = e2 & PTE_PA_MASK;
        if ((e2 & 3ULL) != 3ULL || !valid_pa(sh, g_l3)) return false;
        uint32_t l2_vars[SHADOW_MAX_VARS];
        uint32_t nl2 = collect_gpa_variants(sh, g_l2, 2U, false, l2_vars, SHADOW_MAX_VARS);
        if (nl2 == 0U || nl2 > SHADOW_MAX_VARS) return false;
        for (uint32_t v = 0; v < nl2; v++) {
            const shadow_page_meta_t *m2 = &sh->meta[l2_vars[v]];
            if (!m2->initialized) return false;
            uint64_t se2 = page_u64(sh, l2_vars[v])[i2];
            if ((se2 & 3ULL) != 3ULL) return false;
            uint64_t ipa3 = se2 & PTE_PA_MASK;
            if (ipa3 < sh->ipa_base || ipa3 >= sh->ipa_base + VPHONE_SHADOW_ARENA_SZ) return false;
            const shadow_page_meta_t *m3 = &sh->meta[(ipa3 - sh->ipa_base) >> 14];
            if (!m3->in_use || !m3->initialized || m3->level != 3U || m3->guest_pa != g_l3 ||
                m3->bank != sh->active_bank)
                return false;
        }
        uint32_t l3_vars[SHADOW_MAX_VARS];
        uint32_t nl3 = collect_gpa_variants(sh, g_l3, 3U, true, l3_vars, SHADOW_MAX_VARS);
        if (nl3 == 0U || nl3 > SHADOW_MAX_VARS) return false;
        spans[nspans].g_l2 = g_l2;
        spans[nspans].g_l3 = g_l3;
        spans[nspans].i3 = i3;
        spans[nspans].span = span;
        nspans++;
        probe_va += (uint64_t)span * VPHONE_PAGE_SZ;
        probe_rem -= span;
    }

    /* Pass 2: update leaf PTEs per shadow L3 page under its striped leaf lock using Pass 1's validated PAs. */
    for (uint32_t s = 0; s < nspans; s++) {
        mark_l2_owner(spans[s].g_l2, guest_l1_pa);
        uint32_t l3_vars[SHADOW_MAX_VARS];
        uint32_t nl3 = collect_gpa_variants(sh, spans[s].g_l3, 3U, true, l3_vars, SHADOW_MAX_VARS);
        const uint64_t *g3 = guest_u64(sh, spans[s].g_l3);
        for (uint32_t v = 0; v < nl3 && v < SHADOW_MAX_VARS; v++) {
            uint32_t sh_l3 = l3_vars[v];
            os_unfair_lock *lk = &sh->leaf_locks[sh_l3 & (SHADOW_LEAF_LOCKS - 1U)].lock;
            os_unfair_lock_lock(lk);
            bool changed = false;
            sync_l3_span(sh, sh_l3, g3, spans[s].i3, spans[s].span, &changed);
            /* For every table, not only the first: another CPU may already have flushed what the last note stood for. */
            if (changed) note_change(sh, start_va, npages ? npages : 1U);
            tlbi |= changed;
            os_unfair_lock_unlock(lk);
        }
    }

    __asm__ volatile("dsb ishst" ::: "memory");
    atomic_fetch_add_explicit(&sh->va_syncs, 1ULL, memory_order_relaxed);
    if (out_tlbi) *out_tlbi = tlbi;
    return true;
}

static bool sync_range_locked(vphone_shadow_t *sh, uint64_t guest_l1_pa, uint64_t start_va,
                              uint32_t npages, uint64_t sprr0, uint64_t sprr1, bool *out_tlbi, bool *out_tables) {
    uint32_t caller_l1 = 0;
    if (!find_or_alloc(sh, guest_l1_pa, sprr0, sprr1, 1U, false, &caller_l1, NULL) ||
        !sh->meta[caller_l1].initialized)
        return false;

    uint32_t l1_vars[SHADOW_MAX_VARS];
    uint32_t nl1 = collect_gpa_variants(sh, guest_l1_pa, 1U, true, l1_vars, SHADOW_MAX_VARS);
    if (nl1 == 0U || nl1 > SHADOW_MAX_VARS) return false;
    for (uint32_t v = 0; v < nl1; v++) sh->meta[l1_vars[v]].tag_valid = 0U;
    return sync_range_variants_locked(sh, guest_l1_pa, l1_vars, nl1, start_va, npages, out_tlbi, out_tables);
}

bool vphone_shadow_apply_published_range(vphone_shadow_t *sh, uint64_t guest_l1_pa,
                                         uint64_t start_va, uint32_t npages,
                                         uint64_t prev_rv, uint64_t new_rv,
                                         bool *out_tlbi, bool *out_tables, uint64_t *out_agen) {
    if (!sh || !valid_pa(sh, guest_l1_pa)) return false;
    if (out_tables) *out_tables = false;

    /* Concurrent read-lock fast path: multiple vCPUs faulting on existing L3 tables proceed in parallel. */
    pthread_rwlock_rdlock(&sh->rwlock);
    uint32_t rd_l1_vars[SHADOW_MAX_VARS];
    uint32_t rd_nl1 = collect_gpa_variants(sh, guest_l1_pa, 1U, true, rd_l1_vars, SHADOW_MAX_VARS);
    if (rd_nl1 > 0U && rd_nl1 <= SHADOW_MAX_VARS &&
        try_sync_existing_l3_range_rdlocked(sh, guest_l1_pa, rd_l1_vars, rd_nl1, start_va, npages, out_tlbi)) {
        (void)prev_rv; (void)new_rv;
        uint32_t eidx = shadow_epoch_idx(guest_l1_pa);
        os_unfair_lock *tlk = &sh->root_tag_locks[eidx & (SHADOW_LEAF_LOCKS - 1U)].lock;
        os_unfair_lock_lock(tlk);
        uint64_t seq_prev = atomic_fetch_add_explicit(&sh->root_va_applied[eidx], 1ULL, memory_order_acq_rel);
        uint64_t seq_next = seq_prev + 1ULL;
        for (uint32_t v = 0; v < rd_nl1; v++) {
            os_unfair_lock *lk = &sh->leaf_locks[rd_l1_vars[v] & (SHADOW_LEAF_LOCKS - 1U)].lock;
            os_unfair_lock_lock(lk);
            shadow_page_meta_t *m = &sh->meta[rd_l1_vars[v]];
            if (m->tag_valid && m->tag_rv == seq_prev) m->tag_rv = seq_next;
            else m->tag_valid = 0U;
            os_unfair_lock_unlock(lk);
        }
        os_unfair_lock_unlock(tlk);
        if (out_agen) *out_agen = atomic_load_explicit(&sh->arena_gen, memory_order_relaxed);
        pthread_rwlock_unlock(&sh->rwlock);
        return true;
    }
    pthread_rwlock_unlock(&sh->rwlock);

    pthread_rwlock_wrlock(&sh->rwlock);
    uint32_t l1_vars[SHADOW_MAX_VARS];
    uint32_t nl1 = collect_gpa_variants(sh, guest_l1_pa, 1U, true, l1_vars, SHADOW_MAX_VARS);
    if (nl1 > SHADOW_MAX_VARS) {
        vphone_shadow_bump_l3_dirty_gen();
        vphone_shadow_bump_shared_l2_gen();
        if (out_tlbi) *out_tlbi = true;
        note_change(sh, 0ULL, 0U);
        pthread_rwlock_unlock(&sh->rwlock);
        return false;
    }
    if (nl1 == 0U) {
        const uint64_t *g1 = guest_u64(sh, guest_l1_pa);
        uint64_t cur_va = start_va & ~(VPHONE_PAGE_SZ - 1ULL);
        uint32_t rem = npages ? npages : 1U;
        bool tlbi = false, over = false, touched = false;
        while (rem > 0U && !over) {
            uint32_t i1 = (uint32_t)((cur_va >> 36) & 0x7ffULL);
            uint32_t i2 = (uint32_t)((cur_va >> 25) & 0x7ffULL);
            uint32_t i3 = (uint32_t)((cur_va >> 14) & 0x7ffULL);
            uint32_t span = (2048U - i3 < rem) ? (2048U - i3) : rem;
            uint64_t e1 = g1[i1], g_l2 = e1 & PTE_PA_MASK;
            if ((e1 & 3ULL) == 3ULL && valid_pa(sh, g_l2)) {
                uint64_t e2 = guest_u64(sh, g_l2)[i2], g_l3 = e2 & PTE_PA_MASK;
                if ((e2 & 3ULL) == 3ULL && valid_pa(sh, g_l3)) {
                    uint32_t l3_vars[SHADOW_MAX_VARS];
                    uint32_t nl3 = collect_gpa_variants(sh, g_l3, 3U, true, l3_vars, SHADOW_MAX_VARS);
                    if (nl3 > SHADOW_MAX_VARS) { over = true; break; }
                    if (nl3 > 0U) {
                        const uint64_t *g3 = guest_u64(sh, g_l3);
                        for (uint32_t v = 0; v < nl3; v++) sync_l3_span(sh, l3_vars[v], g3, i3, span, &tlbi);
                        touched = true;
                    }
                }
            }
            cur_va += (uint64_t)span * VPHONE_PAGE_SZ;
            rem -= span;
        }
        if (over) {
            vphone_shadow_bump_l3_dirty_gen();
            vphone_shadow_bump_shared_l2_gen();
            if (out_tlbi) *out_tlbi = true;
            note_change(sh, 0ULL, 0U);
            pthread_rwlock_unlock(&sh->rwlock);
            return false;
        }
        if (touched) __asm__ volatile("dsb ishst" ::: "memory");
        if (tlbi) note_change(sh, start_va, npages ? npages : 1U);
        if (out_tlbi) *out_tlbi = tlbi;
        if (out_agen) *out_agen = atomic_load_explicit(&sh->arena_gen, memory_order_relaxed);
        pthread_rwlock_unlock(&sh->rwlock);
        return true;
    }
    bool ok = sync_range_variants_locked(sh, guest_l1_pa, l1_vars, nl1, start_va, npages, out_tlbi, out_tables);
    if (ok) {
        uint32_t eidx = shadow_epoch_idx(guest_l1_pa);
        uint64_t seq_prev = atomic_fetch_add_explicit(&sh->root_va_applied[eidx], 1ULL, memory_order_acq_rel);
        uint64_t seq_next = seq_prev + 1ULL;
        for (uint32_t v = 0; v < nl1; v++) {
            shadow_page_meta_t *m = &sh->meta[l1_vars[v]];
            if (m->tag_valid && m->tag_rv == seq_prev) m->tag_rv = seq_next;
            else m->tag_valid = 0U;
        }
        if (out_agen) *out_agen = atomic_load_explicit(&sh->arena_gen, memory_order_relaxed);
    }
    pthread_rwlock_unlock(&sh->rwlock);
    return ok;
}

bool vphone_shadow_apply_shared_range(vphone_shadow_t *sh, uint64_t guest_l1_pa,
                                      uint64_t start_va, uint32_t npages,
                                      uint64_t prev_sv, uint64_t new_sv,
                                      bool *out_tlbi, bool *out_tables, uint64_t *out_agen) {
    if (!sh || !valid_pa(sh, guest_l1_pa)) return false;
    if (out_tables) *out_tables = false;
    pthread_rwlock_wrlock(&sh->rwlock);
    uint32_t l1_vars[SHADOW_MAX_VARS];
    uint32_t nl1 = collect_gpa_variants(sh, guest_l1_pa, 1U, true, l1_vars, SHADOW_MAX_VARS);
    if (nl1 > SHADOW_MAX_VARS) {
        vphone_shadow_bump_l3_dirty_gen();
        vphone_shadow_bump_shared_l2_gen();
        if (out_tlbi) *out_tlbi = true;
        note_change(sh, 0ULL, 0U);
        pthread_rwlock_unlock(&sh->rwlock);
        return false;
    }

    const uint64_t *g1 = guest_u64(sh, guest_l1_pa);
    uint64_t cur_va = start_va & ~(VPHONE_PAGE_SZ - 1ULL);
    uint32_t rem = npages ? npages : 1U, first_i1 = (uint32_t)((cur_va >> 36) & 0x7ffULL), last_i1 = first_i1;
    bool tlbi = false, tables = false, reset = false;

    while (rem > 0U && !reset) {
        uint32_t i1 = (uint32_t)((cur_va >> 36) & 0x7ffULL);
        uint32_t i2 = (uint32_t)((cur_va >> 25) & 0x7ffULL);
        uint32_t i3 = (uint32_t)((cur_va >> 14) & 0x7ffULL);
        uint32_t span = (2048U - i3 < rem) ? (2048U - i3) : rem;
        last_i1 = i1;

        uint64_t e1 = g1[i1];
        for (uint32_t v = 0; v < nl1 && !reset; v++) {
            uint32_t sh_l2 = 0; uint64_t cgpa = 0;
            (void)link_child(sh, l1_vars[v], i1, e1, sh->meta[l1_vars[v]].sprr0,
                             sh->meta[l1_vars[v]].sprr1, 2U, &cgpa, &sh_l2, &tables, &reset);
        }
        if (reset) break;
        uint64_t g_l2 = e1 & PTE_PA_MASK;
        if ((e1 & 3ULL) == 0ULL) {
            uint64_t next_l1_va = ((cur_va >> 36) + 1ULL) << 36;
            uint64_t skip_pgs = (next_l1_va > cur_va) ? ((next_l1_va - cur_va) / VPHONE_PAGE_SZ) : (uint64_t)rem;
            uint32_t step = (skip_pgs < (uint64_t)rem) ? (uint32_t)skip_pgs : rem;
            cur_va += (uint64_t)step * VPHONE_PAGE_SZ;
            rem -= step;
            continue;
        }
        if ((e1 & 3ULL) != 3ULL || !valid_pa(sh, g_l2)) { reset = true; break; }
        mark_l2_owner(g_l2, 1ULL);

        uint32_t l2_vars[SHADOW_MAX_VARS];
        uint32_t nl2 = collect_gpa_variants(sh, g_l2, 2U, false, l2_vars, SHADOW_MAX_VARS);
        if (nl2 > SHADOW_MAX_VARS) { reset = true; break; }

        uint64_t e2 = guest_u64(sh, g_l2)[i2], seq = ++sh->sync_seq;
        for (uint32_t v = 0; v < nl2 && !reset; v++) {
            sync_l2_va_variant(sh, g_l2, l2_vars[v], e2, i2, seq, &tables, &reset);
        }
        if (reset) break;

        uint64_t g_l3 = e2 & PTE_PA_MASK;
        if ((e2 & 3ULL) == 3ULL && valid_pa(sh, g_l3)) {
            uint32_t l3_vars[SHADOW_MAX_VARS];
            uint32_t nl3 = collect_gpa_variants(sh, g_l3, 3U, true, l3_vars, SHADOW_MAX_VARS);
            if (nl3 > SHADOW_MAX_VARS) { reset = true; break; }
            const uint64_t *g3 = guest_u64(sh, g_l3);
            for (uint32_t v = 0; v < nl3; v++) {
                if (sh->meta[l3_vars[v]].last_sync_seq != seq)
                    sync_l3_span(sh, l3_vars[v], g3, i3, span, &tlbi);
            }
        }
        cur_va += (uint64_t)span * VPHONE_PAGE_SZ;
        rem -= span;
    }

    if (reset) {
        vphone_shadow_bump_l3_dirty_gen();
        vphone_shadow_bump_shared_l2_gen();
        if (out_tlbi) *out_tlbi = true;
        note_change(sh, 0ULL, 0U);
        pthread_rwlock_unlock(&sh->rwlock);
        return false;
    }

    (void)prev_sv; (void)new_sv;
    uint64_t sv_prev = atomic_fetch_add_explicit(&sh->shared_va_applied, 1ULL, memory_order_acq_rel);
    uint64_t sv_next = sv_prev + 1ULL;
    for (uint32_t r = 0; r < sh->root_cnt; r++) {
        uint64_t rpa = sh->roots[r];
        uint32_t rvars[SHADOW_MAX_VARS];
        uint32_t nrv = collect_gpa_variants(sh, rpa, 1U, true, rvars, SHADOW_MAX_VARS);
        const uint64_t *rg1 = valid_pa(sh, rpa) ? guest_u64(sh, rpa) : NULL;
        for (uint32_t v = 0; v < nrv && v < SHADOW_MAX_VARS; v++) {
            shadow_page_meta_t *m = &sh->meta[rvars[v]];
            if (!m->tag_valid) continue;
            bool linked_ok = (m->tag_sv == sv_prev && rg1 != NULL);
            const uint64_t *s1_tbl = linked_ok ? page_u64(sh, rvars[v]) : NULL;
            for (uint32_t i1 = first_i1; linked_ok && i1 <= last_i1; i1++) {
                if ((rg1[i1] & 3ULL) != 3ULL) continue;
                uint64_t s1_e = s1_tbl[i1], spa = s1_e & PTE_PA_MASK;
                if ((s1_e & 3ULL) != 3ULL || spa < sh->ipa_base || (spa - sh->ipa_base) >= VPHONE_SHADOW_ARENA_SZ) {
                    linked_ok = false;
                } else {
                    const shadow_page_meta_t *cm = &sh->meta[(spa - sh->ipa_base) / VPHONE_PAGE_SZ];
                    if (!cm->in_use || cm->level != 2U || cm->guest_pa != (rg1[i1] & PTE_PA_MASK)) linked_ok = false;
                }
            }
            if (linked_ok) m->tag_sv = sv_next;
            else m->tag_valid = 0U;
        }
    }

    __asm__ volatile("dsb ishst" ::: "memory");
    atomic_fetch_add_explicit(&sh->va_syncs, 1ULL, memory_order_relaxed);
    note_range_change(sh, start_va, npages, tlbi, tables, out_tlbi, out_tables);
    if (out_agen) *out_agen = atomic_load_explicit(&sh->arena_gen, memory_order_relaxed);
    pthread_rwlock_unlock(&sh->rwlock);
    return true;
}

bool vphone_shadow_resync_root_variants_atomic(
    vphone_shadow_t *sh, uint64_t guest_l1_pa,
    const _Atomic uint_fast64_t *ep_ptr, const _Atomic uint_fast64_t *nf_ptr,
    const _Atomic uint_fast64_t *rd_ptr, const _Atomic uint_fast64_t *rp_ptr,
    const _Atomic uint_fast64_t *sd_ptr, const _Atomic uint_fast64_t *sp_ptr, bool *out_tlbi) {
    if (out_tlbi) *out_tlbi = false;
    if (!sh || !valid_pa(sh, guest_l1_pa)) return false;
    pthread_rwlock_wrlock(&sh->rwlock);
    uint32_t l1_vars[SHADOW_MAX_VARS];
    uint32_t nl1 = collect_gpa_variants(sh, guest_l1_pa, 1U, true, l1_vars, SHADOW_MAX_VARS);
    if (nl1 > SHADOW_MAX_VARS) {
        vphone_shadow_bump_l3_dirty_gen();
        vphone_shadow_bump_shared_l2_gen();
        note_change(sh, 0ULL, 0U);
        if (out_tlbi) *out_tlbi = true;
        pthread_rwlock_unlock(&sh->rwlock);
        return false;
    }
    if (nl1 == 0U) {
        pthread_rwlock_unlock(&sh->rwlock);
        return true;
    }
    uint64_t ep_pre = 0ULL, nf_pre = 0ULL, rv_pre = ~0ULL, sv_pre = ~0ULL, rd_pre = ~0ULL, sd_pre = ~0ULL;
    bool q_pre = shadow_sample_quiescent_tags(sh, guest_l1_pa, ep_ptr, nf_ptr, rd_ptr, rp_ptr, sd_ptr, sp_ptr,
                                              &ep_pre, &nf_pre, &rv_pre, &sv_pre, &rd_pre, &sd_pre);
    bool tlbi = false, reset = false;
    for (uint32_t v = 0; v < nl1 && !reset; v++) {
        shadow_page_meta_t *m = &sh->meta[l1_vars[v]];
        m->tag_valid = 0U;
        sprr_lut_t lut;
        build_sprr_lut(&lut, m->sprr0, m->sprr1);
        sync_l1_tree(sh, guest_l1_pa, l1_vars[v], m->sprr0, m->sprr1, &lut, ++sh->sync_seq, &tlbi, &reset);
    }
    if (reset) {
        vphone_shadow_bump_l3_dirty_gen();
        vphone_shadow_bump_shared_l2_gen();
        tlbi = true;
    } else {
        uint64_t ep_post = 0ULL, nf_post = 0ULL, rv_post = ~0ULL, sv_post = ~0ULL, rd_post = ~0ULL, sd_post = ~0ULL;
        bool q_post = shadow_sample_quiescent_tags(sh, guest_l1_pa, ep_ptr, nf_ptr, rd_ptr, rp_ptr, sd_ptr, sp_ptr,
                                                   &ep_post, &nf_post, &rv_post, &sv_post, &rd_post, &sd_post);
        bool stable = q_pre && q_post &&
                      ep_pre == ep_post && nf_pre == nf_post &&
                      rv_pre == rv_post && sv_pre == sv_post &&
                      rd_pre == rd_post && sd_pre == sd_post;
        for (uint32_t v = 0; v < nl1; v++) {
            shadow_page_meta_t *m = &sh->meta[l1_vars[v]];
            if (!m->initialized) continue;
            if (stable) {
                m->tag_ep = ep_pre; m->tag_nf = nf_pre; m->tag_rv = rv_pre; m->tag_sv = sv_pre;
                m->tag_valid = 1U;
            } else {
                m->tag_valid = 0U;
            }
        }
    }
    __asm__ volatile("dsb ishst" ::: "memory");
    if (tlbi) note_change(sh, 0ULL, 0U);
    if (out_tlbi) *out_tlbi = tlbi;
    pthread_rwlock_unlock(&sh->rwlock);
    return !reset;
}

bool vphone_shadow_resync_root_variants(vphone_shadow_t *sh, uint64_t guest_l1_pa, bool *out_tlbi) {
    return vphone_shadow_resync_root_variants_atomic(sh, guest_l1_pa, NULL, NULL, NULL, NULL, NULL, NULL, out_tlbi);
}

static bool sync_range_concurrent(vphone_shadow_t *sh, uint64_t guest_l1_pa, uint64_t start_va,
                                  uint32_t npages, uint64_t sprr0, uint64_t sprr1, bool *out_tlbi, bool *out_tables) {
    if (out_tables) *out_tables = false;
    pthread_rwlock_rdlock(&sh->rwlock);
    uint32_t caller_l1 = 0;
    if (find_or_alloc(sh, guest_l1_pa, sprr0, sprr1, 1U, false, &caller_l1, NULL) &&
        sh->meta[caller_l1].initialized) {
        uint32_t l1_vars[SHADOW_MAX_VARS];
        uint32_t nl1 = collect_gpa_variants(sh, guest_l1_pa, 1U, true, l1_vars, SHADOW_MAX_VARS);
        if (nl1 > 0U && nl1 <= SHADOW_MAX_VARS &&
            try_sync_existing_l3_range_rdlocked(sh, guest_l1_pa, l1_vars, nl1, start_va, npages, out_tlbi)) {
            for (uint32_t v = 0; v < nl1; v++) {
                os_unfair_lock *lk = &sh->leaf_locks[l1_vars[v] & (SHADOW_LEAF_LOCKS - 1U)].lock;
                os_unfair_lock_lock(lk);
                sh->meta[l1_vars[v]].tag_valid = 0U;
                os_unfair_lock_unlock(lk);
            }
            pthread_rwlock_unlock(&sh->rwlock);
            return true;
        }
    }
    pthread_rwlock_unlock(&sh->rwlock);

    pthread_rwlock_wrlock(&sh->rwlock);
    bool ok = sync_range_locked(sh, guest_l1_pa, start_va, npages, sprr0, sprr1, out_tlbi, out_tables);
    pthread_rwlock_unlock(&sh->rwlock);
    return ok;
}

bool vphone_shadow_sync_va(vphone_shadow_t *sh, uint64_t guest_l1_pa, uint64_t va,
                           uint64_t sprr0, uint64_t sprr1, bool *out_tlbi) {
    if (!sh || !valid_pa(sh, guest_l1_pa)) return false;
    return sync_range_concurrent(sh, guest_l1_pa, va, 1U, sprr0, sprr1, out_tlbi, NULL);
}

bool vphone_shadow_sync_range(vphone_shadow_t *sh, uint64_t guest_l1_pa, uint64_t start_va,
                              uint32_t npages, uint64_t sprr0, uint64_t sprr1,
                              bool *out_tlbi, bool *out_tables) {
    if (!sh || !valid_pa(sh, guest_l1_pa)) return false;
    return sync_range_concurrent(sh, guest_l1_pa, start_va, npages ? npages : 1U, sprr0, sprr1, out_tlbi, out_tables);
}

// MARK: - Making Code Copies

/* Without room for copies, EL0 goes on trapping. Stage-2 maps 4 MiB chunks on demand. */
static void map_code_copies(vphone_shadow_t *sh) {
    uint8_t *orig = mmap(NULL, CODE_COPY_SZ, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    uint8_t *copy = mmap(NULL, CODE_COPY_SZ, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    uint64_t *hashes = calloc(CODE_COPY_MAX, sizeof(*hashes));
    uint16_t *htab = calloc(CODE_COPY_HTAB_SZ, sizeof(*htab));
    _Atomic uint16_t *of_page = calloc((size_t)(sh->dram_size / VPHONE_PAGE_SZ), sizeof(*of_page));
    size_t chunk0_sz = (size_t)CODE_COPY_CHUNK_PGS * VPHONE_PAGE_SZ;
    if (orig != MAP_FAILED && copy != MAP_FAILED && hashes && htab && of_page &&
        hv_vm_map(copy, code_copy_ipa(sh), chunk0_sz, HV_MEMORY_READ | HV_MEMORY_EXEC) == HV_SUCCESS) {
        sh->code_orig = orig; sh->code_copy = copy; sh->code_hash = hashes; sh->code_htab = htab;
        sh->copy_of_page = of_page;
        sh->code_chunk_mapped_mask = 1ULL;
        return;
    }
    if (orig != MAP_FAILED) munmap(orig, CODE_COPY_SZ);
    if (copy != MAP_FAILED) munmap(copy, CODE_COPY_SZ);
    free(hashes);
    free(htab);
    free(of_page);
}

static bool ensure_code_copy_chunk(vphone_shadow_t *sh, uint32_t slot) {
    uint32_t chunk = slot / CODE_COPY_CHUNK_PGS;
    if (chunk >= CODE_COPY_NUM_CHUNKS) return false;
    if (sh->code_chunk_mapped_mask & (1ULL << chunk)) return true;
    size_t chunk_sz = (size_t)CODE_COPY_CHUNK_PGS * VPHONE_PAGE_SZ;
    size_t chunk_off = (size_t)chunk * chunk_sz;
    if (hv_vm_map(sh->code_copy + chunk_off, code_copy_ipa(sh) + chunk_off, chunk_sz,
                  HV_MEMORY_READ | HV_MEMORY_EXEC) != HV_SUCCESS)
        return false;
    sh->code_chunk_mapped_mask |= (1ULL << chunk);
    return true;
}

static inline uint32_t code_hash_bucket(uint64_t h) {
    return (uint32_t)((h ^ (h >> 32)) & (CODE_COPY_HTAB_SZ - 1U));
}

static uint16_t find_existing_code_copy(const vphone_shadow_t *sh, const void *page, uint64_t hash) {
    uint32_t mask = CODE_COPY_HTAB_SZ - 1U;
    uint32_t slot = code_hash_bucket(hash);
    for (uint32_t p = 0; p < CODE_COPY_HTAB_SZ; p++) {
        uint16_t no = sh->code_htab[(slot + p) & mask];
        if (!no) return 0U;
        uint32_t idx = (uint32_t)(no - 1U);
        if (sh->code_hash[idx] == hash && page_eq_16k_neon(page, sh->code_orig + (size_t)idx * VPHONE_PAGE_SZ))
            return no;
    }
    return 0U;
}

static void insert_code_copy_hash(vphone_shadow_t *sh, uint64_t hash, uint16_t no) {
    uint32_t mask = CODE_COPY_HTAB_SZ - 1U;
    uint32_t slot = code_hash_bucket(hash);
    for (uint32_t p = 0; p < CODE_COPY_HTAB_SZ; p++) {
        uint32_t idx = (slot + p) & mask;
        if (!sh->code_htab[idx]) {
            sh->code_htab[idx] = no;
            return;
        }
    }
}

/* The number of the copy of these contents plus one, or 0 if there is no room. A copy is complete before EL0 can
 * see it and never changes afterwards for SPRR-only copies. The same contents read in again at another address
 * get the same copy. */
static uint16_t find_or_make_code_copy(vphone_shadow_t *sh, const void *page) {
    uint64_t h = page_hash_16k_neon(page);
    uint16_t existing = find_existing_code_copy(sh, page, h);
    if (existing) {
        /* If an existing X1 copy did not rewrite SPRR reads yet, rewrite them now. */
        size_t off = (size_t)(existing - 1U) * VPHONE_PAGE_SZ;
        uint32_t *copy = (uint32_t *)(void *)(sh->code_copy + off);
        bool touched = false;
        for (uint32_t i = 0; i < VPHONE_PAGE_SZ / 4U; i++) {
            if ((copy[i] & ~0x1fU) == 0xd53ef1a0U) {
                copy[i] = 0xd53bd0e0U | (copy[i] & 0x1fU);
                touched = true;
            }
        }
        if (touched) sys_icache_invalidate(copy, VPHONE_PAGE_SZ);
        return existing;
    }
    if (sh->copy_cnt == CODE_COPY_MAX) return 0U;
    const uint32_t *words = (const uint32_t *)page;
    bool has_read = false;
    for (uint32_t i = 0; i < VPHONE_PAGE_SZ / 4U; i++) {
        if ((words[i] & ~0x1fU) == 0xd53ef1a0U) { has_read = true; break; }
    }
    if (!has_read) return 0U;
    if (!ensure_code_copy_chunk(sh, sh->copy_cnt)) return 0U;
    size_t off = (size_t)sh->copy_cnt * VPHONE_PAGE_SZ;
    uint32_t *copy = (uint32_t *)(void *)(sh->code_copy + off);
    memcpy(sh->code_orig + off, page, VPHONE_PAGE_SZ);
    memcpy(copy, sh->code_orig + off, VPHONE_PAGE_SZ);
    for (uint32_t i = 0; i < VPHONE_PAGE_SZ / 4U; i++)
        if ((copy[i] & ~0x1fU) == 0xd53ef1a0U) copy[i] = 0xd53bd0e0U | (copy[i] & 0x1fU); /* MRS SPRR_PERM_EL0 -> SCXTNUM_EL0 */
    sh->code_hash[sh->copy_cnt] = h;
    sys_icache_invalidate(copy, VPHONE_PAGE_SZ);
    uint16_t no = (uint16_t)++sh->copy_cnt;
    insert_code_copy_hash(sh, h, no);
    return no;
}

static uint16_t find_or_make_x1_code_copy(vphone_shadow_t *sh, const void *page,
                                          uint32_t fault_word_idx, bool also_sprr_scxtnum0) {
    const uint32_t *orig_page = (const uint32_t *)page;
    uint32_t rep = 0U;
    if (fault_word_idx >= VPHONE_PAGE_SZ / 4U || !vphone_xlat_lower_x1_insn(orig_page[fault_word_idx], &rep))
        return 0U;
    uint64_t h = page_hash_16k_neon(page);
    uint16_t existing = find_existing_code_copy(sh, page, h);
    if (existing) {
        size_t off = (size_t)(existing - 1U) * VPHONE_PAGE_SZ;
        const uint32_t *orig = (const uint32_t *)(const void *)(sh->code_orig + off);
        uint32_t *copy = (uint32_t *)(void *)(sh->code_copy + off);
        size_t rw = vphone_xlat_lower_x1_page(orig, copy, VPHONE_PAGE_SZ / 4U, fault_word_idx, also_sprr_scxtnum0);
        if (rw > 0U) {
            sys_icache_invalidate(copy, VPHONE_PAGE_SZ);
            __asm__ volatile("dsb ish" ::: "memory");
        }
        return existing;
    }
    if (sh->copy_cnt == CODE_COPY_MAX) return 0U;
    if (!ensure_code_copy_chunk(sh, sh->copy_cnt)) return 0U;
    size_t off = (size_t)sh->copy_cnt * VPHONE_PAGE_SZ;
    uint32_t *copy = (uint32_t *)(void *)(sh->code_copy + off);
    memcpy(sh->code_orig + off, page, VPHONE_PAGE_SZ);
    memcpy(copy, sh->code_orig + off, VPHONE_PAGE_SZ);
    if (vphone_xlat_lower_x1_page((const uint32_t *)(const void *)(sh->code_orig + off),
                                  copy, VPHONE_PAGE_SZ / 4U, fault_word_idx, also_sprr_scxtnum0) == 0U)
        return 0U;
    sh->code_hash[sh->copy_cnt] = h;
    sys_icache_invalidate(copy, VPHONE_PAGE_SZ);
    uint16_t no = (uint16_t)++sh->copy_cnt;
    insert_code_copy_hash(sh, h, no);
    return no;
}

static bool install_code_copy_for_va(vphone_shadow_t *sh, uint64_t guest_l1_pa, uint64_t va, uint64_t pa,
                                     bool x1_mode, uint32_t fault_word_idx, bool also_sprr_scxtnum0) {
    pa &= PTE_PA_MASK;
    if (!sh || !sh->copy_of_page || !valid_pa(sh, guest_l1_pa) || !valid_pa(sh, pa)) return false;
    bool ok = false;
    pthread_rwlock_wrlock(&sh->rwlock);
    uint64_t e1 = guest_u64(sh, guest_l1_pa)[(va >> 36) & 0x7ffULL], g_l2 = e1 & PTE_PA_MASK;
    uint64_t e2 = ((e1 & 3ULL) == 3ULL && valid_pa(sh, g_l2)) ? guest_u64(sh, g_l2)[(va >> 25) & 0x7ffULL] : 0ULL;
    uint64_t g_l3 = e2 & PTE_PA_MASK;
    uint32_t i3 = (uint32_t)((va >> 14) & 0x7ffULL);
    if ((e2 & 3ULL) == 3ULL && valid_pa(sh, g_l3)) {
        const uint64_t *g3 = guest_u64(sh, g_l3);
        uint16_t no = 0U;
        if ((g3[i3] & 3ULL) == 3ULL && (g3[i3] & PTE_PA_MASK) == pa) {
            const void *page = guest_u64(sh, pa);
            no = x1_mode ? find_or_make_x1_code_copy(sh, page, fault_word_idx, also_sprr_scxtnum0)
                         : find_or_make_code_copy(sh, page);
        }
        uint32_t vars[SHADOW_MAX_VARS], n = collect_gpa_variants(sh, g_l3, 3U, true, vars, SHADOW_MAX_VARS);
        if (no && n <= SHADOW_MAX_VARS) {
            bool tlbi = false;
            atomic_store_explicit(&sh->copy_of_page[(pa - sh->dram_base) / VPHONE_PAGE_SZ], no, memory_order_relaxed);
            for (uint32_t v = 0; v < n; v++) sync_l3_span(sh, vars[v], g3, i3, 1U, &tlbi);
            __asm__ volatile("dsb ishst" ::: "memory");
            if (tlbi) note_change(sh, va, 1U);
            ok = true;
        }
    }
    pthread_rwlock_unlock(&sh->rwlock);
    return ok;
}

/* EL0 read SPRR_PERM_EL0 at va, in the guest page at pa. Returns whether va now leads to a copy; the CPU may still
 * hold the old translation, and so may others: the caller flushes va on every CPU. */
bool vphone_shadow_copy_code(vphone_shadow_t *sh, uint64_t guest_l1_pa, uint64_t va, uint64_t pa) {
    return install_code_copy_for_va(sh, guest_l1_pa, va, pa, false, 0U, false);
}

/* EL0 faulted on an ARM64E_X1 instruction at va (pa, word index fault_word_idx). Translates the site and verified
 * PAuth_LR pairs into a VM-wide read-execute shadow code copy without modifying guest DRAM. */
bool vphone_shadow_copy_x1_code(vphone_shadow_t *sh, uint64_t guest_l1_pa, uint64_t va, uint64_t pa,
                                uint32_t fault_word_idx, bool also_sprr_scxtnum0) {
    return install_code_copy_for_va(sh, guest_l1_pa, va, pa, true, fault_word_idx, also_sprr_scxtnum0);
}

// MARK: - Guest PA Invalidation & Pool Lifecycle

static void unlink_all_children_of_table(vphone_shadow_t *sh, const uint64_t *s, uint32_t parent_idx) {
    for (uint32_t i = 0; i < 2048U; i += 4U) {
        uint64x2_t s0 = vld1q_u64(s + i), s1 = vld1q_u64(s + i + 2U);
        if (__builtin_expect(vmaxvq_u32(vreinterpretq_u32_u64(vorrq_u64(s0, s1))) == 0U, 1)) continue;
        for (uint32_t j = i; j < i + 4U; j++) {
            if ((s[j] & 3ULL) == 3ULL) unlink_child_slot(sh, s[j], parent_idx, j);
        }
    }
}

uint32_t vphone_shadow_invalidate_pa(vphone_shadow_t *sh, uint64_t guest_pa, uint64_t *out_owner_l1) {
    if (out_owner_l1) *out_owner_l1 = 0ULL;
    guest_pa &= PTE_PA_MASK;
    if (!sh || !valid_pa(sh, guest_pa)) return 0U;

    uint32_t gh = gpa_hash(guest_pa), flags = 0U;
    pthread_rwlock_rdlock(&sh->rwlock);
    bool hit_gpa = false;
    for (int32_t cur = sh->gpa_heads[gh]; cur >= 0; cur = sh->meta[cur].next_gpa) {
        if (sh->meta[cur].guest_pa == guest_pa) { hit_gpa = true; break; }
    }
    pthread_rwlock_unlock(&sh->rwlock);
    if (!hit_gpa) return 0U;

    pthread_rwlock_wrlock(&sh->rwlock);
    uint64_t single_owner = 0ULL;
    int32_t *gprev = &sh->gpa_heads[gh], cur = *gprev;

    while (cur >= 0) {
        uint32_t idx = (uint32_t)cur;
        shadow_page_meta_t *m = &sh->meta[idx];
        int32_t next_g = m->next_gpa;
        if (m->guest_pa != guest_pa) { gprev = &m->next_gpa; cur = next_g; continue; }

        if (m->level == 1U) flags |= VPHONE_SHADOW_INV_L1;
        else if (m->level == 2U) flags |= VPHONE_SHADOW_INV_L2;
        else if (m->level == 3U) flags |= VPHONE_SHADOW_INV_L3;
        if (m->refcnt > 1U || (m->level == 2U && (is_exact_shared_l2(guest_pa) || vphone_shadow_get_l2_owner(guest_pa) == 1ULL)))
            flags |= VPHONE_SHADOW_INV_SHARED;
        *gprev = next_g;
        m->next_gpa = -1;

        uint32_t kh = key_hash(m->guest_pa, m->eff_key, m->level);
        for (int32_t *kprev = &sh->key_heads[kh]; *kprev >= 0; kprev = &sh->meta[*kprev].next_hash) {
            if ((uint32_t)(*kprev) == idx) { *kprev = m->next_hash; break; }
        }
        m->next_hash = -1;
        m->in_use = m->initialized = 0U;
        if (sh->bank_live[m->bank] > 0U) sh->bank_live[m->bank]--;

        uint64_t *s = page_u64(sh, idx);
        if (m->level == 1U || m->level == 2U) unlink_all_children_of_table(sh, s, idx);
        memset(s, 0, VPHONE_PAGE_SZ);

        if (m->refcnt == 1U && m->parent_idx >= 0) {
            uint32_t pidx = (uint32_t)m->parent_idx;
            page_u64(sh, pidx)[m->parent_slot] = 0ULL;
            uint64_t cand_owner = 0ULL;
            if (sh->meta[pidx].level == 1U) {
                sh->meta[pidx].tag_valid = 0U;
                if (sh->meta[pidx].in_use) cand_owner = sh->meta[pidx].guest_pa;
            } else if (sh->meta[pidx].level == 2U) {
                sh->meta[pidx].shared_gen = 0ULL;
                if (sh->meta[pidx].in_use) {
                    if (sh->meta[pidx].refcnt == 1U && sh->meta[pidx].parent_idx >= 0) {
                        uint32_t gpidx = (uint32_t)sh->meta[pidx].parent_idx;
                        if (sh->meta[gpidx].level == 1U && sh->meta[gpidx].in_use) {
                            sh->meta[gpidx].tag_valid = 0U;
                            cand_owner = sh->meta[gpidx].guest_pa;
                        } else {
                            flags |= VPHONE_SHADOW_INV_SHARED;
                        }
                    } else if (sh->meta[pidx].refcnt > 0U) {
                        flags |= VPHONE_SHADOW_INV_SHARED;
                    }
                }
            }
            if (cand_owner != 0ULL) {
                if (single_owner == 0ULL) single_owner = cand_owner;
                else if (single_owner != cand_owner) flags |= VPHONE_SHADOW_INV_SHARED;
            }
            m->refcnt = 0U; m->parent_idx = -1;
        } else if ((m->level == 2U || m->level == 3U) && (m->refcnt > 1U || (m->refcnt >= 1U && m->parent_idx < 0))) {
            uint8_t plvl = (uint8_t)(m->level - 1U);
            uint32_t ab = sh->active_bank, pbase = ab * SHADOW_BANK_PAGES, pn = sh->bank_bump[ab];
            uint64_t spa = sh->ipa_base + (uint64_t)idx * VPHONE_PAGE_SZ;
            for (uint32_t k = 0; k < pn; k++) {
                shadow_page_meta_t *pm = &sh->meta[pbase + k];
                if (!pm->in_use || pm->level != plvl) continue;
                uint64_t *ptbl = page_u64(sh, pbase + k);
                bool cleared = false;
                for (uint32_t slot = 0; slot < 2048U; slot += 4U) {
                    uint64x2_t v0 = vld1q_u64(ptbl + slot), v1 = vld1q_u64(ptbl + slot + 2U);
                    if (__builtin_expect(vmaxvq_u32(vreinterpretq_u32_u64(vorrq_u64(v0, v1))) == 0U, 1)) continue;
                    for (uint32_t j = slot; j < slot + 4U; j++)
                        if ((ptbl[j] & 3ULL) == 3ULL && (ptbl[j] & PTE_PA_MASK) == spa) { ptbl[j] = 0ULL; cleared = true; }
                }
                if (cleared && plvl == 1U) pm->tag_valid = 0U;
                else if (cleared && plvl == 2U) pm->shared_gen = 0ULL;
            }
            m->refcnt = 0U; m->parent_idx = -1;
            flags |= VPHONE_SHADOW_INV_SHARED;
        }
        if (m->refcnt == 0U && m->bank == sh->active_bank) recycle_zeroed_page(sh, idx);
        cur = next_g;
    }

    if (flags & VPHONE_SHADOW_INV_L1) {
        for (uint32_t i = 0; i < sh->root_cnt; i++) {
            if (sh->roots[i] == guest_pa) { sh->roots[i] = sh->roots[--sh->root_cnt]; break; }
        }
    }
    if (out_owner_l1 && !(flags & VPHONE_SHADOW_INV_SHARED)) *out_owner_l1 = single_owner;
    if (flags & VPHONE_SHADOW_INV_SHARED) vphone_shadow_bump_shared_l2_gen();
    if (flags) note_change(sh, 0ULL, 0U);
    __asm__ volatile("dsb ishst" ::: "memory");
    pthread_rwlock_unlock(&sh->rwlock);
    return flags;
}

vphone_shadow_t *vphone_shadow_create(uint8_t *guest_ram, uint64_t dram_base,
                                      uint64_t dram_size, uint64_t ipa_base) {
    vphone_shadow_t *sh = calloc(1, sizeof(*sh));
    if (!sh) return NULL;
    if (pthread_rwlock_init(&sh->rwlock, NULL) != 0) { free(sh); return NULL; }
    for (uint32_t i = 0; i < SHADOW_LEAF_LOCKS; i++) {
        sh->leaf_locks[i].lock = OS_UNFAIR_LOCK_INIT;
        sh->root_tag_locks[i].lock = OS_UNFAIR_LOCK_INIT;
    }
    atomic_init(&sh->arena_gen, 0ULL);
    atomic_init(&sh->on_bank_switch, NULL);
    sh->guest_ram = guest_ram; sh->dram_base = dram_base; sh->dram_size = dram_size; sh->ipa_base = ipa_base;
    sh->arena = mmap(NULL, VPHONE_SHADOW_ARENA_SZ, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    sh->meta = calloc(VPHONE_SHADOW_PAGES, sizeof(shadow_page_meta_t));
    if (sh->arena == MAP_FAILED || !sh->meta) { vphone_shadow_destroy(sh); return NULL; }
    memset(sh->key_heads, 0xff, sizeof(sh->key_heads));
    memset(sh->gpa_heads, 0xff, sizeof(sh->gpa_heads));
    memset(sh->quarantine, 0xff, sizeof(sh->quarantine));
    for (uint32_t b = 0; b < SHADOW_BANKS; b++) sh->free_head[b] = -1;
    for (uint32_t i = 0; i < VPHONE_SHADOW_PAGES; i++)
        meta_init_empty(&sh->meta[i], i / SHADOW_BANK_PAGES);
    map_code_copies(sh);
    return sh;
}

void vphone_shadow_destroy(vphone_shadow_t *sh) {
    if (!sh) return;
    for (uint32_t c = 0; c < SHADOW_NUM_CHUNKS; c++) {
        if (sh->chunk_mapped_mask & (1ULL << c)) {
            size_t chunk_off = (size_t)c * SHADOW_CHUNK_PAGES * VPHONE_PAGE_SZ;
            size_t chunk_sz = (size_t)SHADOW_CHUNK_PAGES * VPHONE_PAGE_SZ;
            (void)hv_vm_unmap(sh->ipa_base + chunk_off, chunk_sz);
        }
    }
    if (sh->copy_of_page) {
        size_t chunk_sz = (size_t)CODE_COPY_CHUNK_PGS * VPHONE_PAGE_SZ;
        for (uint32_t c = 0; c < CODE_COPY_NUM_CHUNKS; c++) {
            if (sh->code_chunk_mapped_mask & (1ULL << c))
                (void)hv_vm_unmap(code_copy_ipa(sh) + (size_t)c * chunk_sz, chunk_sz);
        }
        munmap(sh->code_orig, CODE_COPY_SZ); munmap(sh->code_copy, CODE_COPY_SZ);
        free(sh->code_hash);
        free(sh->code_htab);
        free(sh->copy_of_page);
    }
    if (sh->arena && sh->arena != MAP_FAILED) munmap(sh->arena, VPHONE_SHADOW_ARENA_SZ);
    pthread_rwlock_destroy(&sh->rwlock);
    free(sh->meta); free(sh);
}

uint64_t vphone_shadow_arena_gen(const vphone_shadow_t *sh) {
    return sh ? atomic_load_explicit((const atomic_uint_fast64_t *)(uintptr_t)&sh->arena_gen, memory_order_acquire) : 0ULL;
}

uint16_t vphone_shadow_root_tag(const vphone_shadow_t *sh, uint64_t shadow_root_pa) {
    if (!shadow_root_pa) return 0xffffU;
    if (sh && shadow_root_pa >= sh->ipa_base && (shadow_root_pa - sh->ipa_base) < VPHONE_SHADOW_ARENA_SZ)
        return (uint16_t)(((shadow_root_pa - sh->ipa_base) >> 14) + 1U);
    return 0xffffU;
}

void vphone_shadow_reset_globals(void) {
    for (uint32_t i = 0; i < L2_OWNER_SZ; i++) {
        atomic_store_explicit(&g_l2_owner[i].l2_pa, 0ULL, memory_order_relaxed);
        atomic_store_explicit(&g_l2_owner[i].owner, 0ULL, memory_order_relaxed);
    }
    atomic_store_explicit(&g_l2_owner_overflow, 0, memory_order_relaxed);
    for (uint32_t i = 0; i < KNOWN_ROOT_SZ; i++) atomic_store_explicit(&g_known_roots[i], 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_known_roots_overflow, 0, memory_order_relaxed);
    for (uint32_t i = 0; i < MAX_SHARED_L2_PAS; i++) atomic_store_explicit(&g_shared_l2_pas[i], 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_shared_l2_gen, 1ULL, memory_order_release);
    atomic_store_explicit(&g_l3_dirty_gen, 1ULL, memory_order_release);
}

void vphone_shadow_get_stats(const vphone_shadow_t *sh, uint32_t *roots, uint64_t *pages,
                             uint64_t *full_syncs, uint64_t *va_syncs, uint64_t *ptes, uint64_t *tlbis,
                             uint32_t *code_copies) {
    if (!sh) return;
    pthread_rwlock_t *lk = (pthread_rwlock_t *)(uintptr_t)&sh->rwlock;
    pthread_rwlock_rdlock(lk);
    if (roots) *roots = sh->root_cnt;
    if (pages) *pages = sh->bank_live[sh->active_bank];
    if (full_syncs) *full_syncs = atomic_load_explicit(&sh->full_syncs, memory_order_relaxed);
    if (va_syncs) *va_syncs = atomic_load_explicit(&sh->va_syncs, memory_order_relaxed);
    if (ptes) *ptes = atomic_load_explicit(&sh->ptes, memory_order_relaxed);
    if (tlbis) *tlbis = atomic_load_explicit(&sh->tlbis, memory_order_relaxed);
    if (code_copies) *code_copies = sh->copy_cnt;
    pthread_rwlock_unlock(lk);
}

typedef struct {
    uint64_t l2_pa[L2_OWNER_SZ];
    uint64_t owner[L2_OWNER_SZ];
    uint64_t shared_l2_pas[MAX_SHARED_L2_PAS];
    uint64_t shared_l2_gen;
    int32_t  l2_owner_overflow;
    int32_t  _pad;
} vphone_shadow_l2_snap_t;

size_t vphone_shadow_save_shared_l2(void *buf, size_t cap) {
    if (!buf || cap < sizeof(vphone_shadow_l2_snap_t)) return sizeof(vphone_shadow_l2_snap_t);
    vphone_shadow_l2_snap_t *st = calloc(1, sizeof(*st));
    if (!st) return 0;
    for (uint32_t i = 0; i < L2_OWNER_SZ; i++) {
        st->l2_pa[i] = atomic_load_explicit(&g_l2_owner[i].l2_pa, memory_order_acquire);
        st->owner[i] = atomic_load_explicit(&g_l2_owner[i].owner, memory_order_acquire);
    }
    for (uint32_t i = 0; i < MAX_SHARED_L2_PAS; i++) {
        st->shared_l2_pas[i] = atomic_load_explicit(&g_shared_l2_pas[i], memory_order_acquire);
    }
    st->shared_l2_gen = atomic_load_explicit(&g_shared_l2_gen, memory_order_acquire);
    st->l2_owner_overflow = atomic_load_explicit(&g_l2_owner_overflow, memory_order_acquire);
    memcpy(buf, st, sizeof(*st));
    free(st);
    return sizeof(vphone_shadow_l2_snap_t);
}

int vphone_shadow_load_shared_l2(const void *buf, size_t len) {
    if (!buf || len != sizeof(vphone_shadow_l2_snap_t)) return -1;
    const vphone_shadow_l2_snap_t *st = (const vphone_shadow_l2_snap_t *)buf;
    for (uint32_t i = 0; i < L2_OWNER_SZ; i++) {
        atomic_store_explicit(&g_l2_owner[i].l2_pa, st->l2_pa[i], memory_order_release);
        atomic_store_explicit(&g_l2_owner[i].owner, st->owner[i], memory_order_release);
    }
    for (uint32_t i = 0; i < MAX_SHARED_L2_PAS; i++) {
        atomic_store_explicit(&g_shared_l2_pas[i], st->shared_l2_pas[i], memory_order_release);
    }
    atomic_store_explicit(&g_l2_owner_overflow, st->l2_owner_overflow, memory_order_release);
    atomic_store_explicit(&g_shared_l2_gen, st->shared_l2_gen + 1ULL, memory_order_release);
    return 0;
}

uint64_t vphone_shadow_lookup_pte(const vphone_shadow_t *sh, uint64_t shadow_root_ipa, uint64_t va) {
    if (!sh || shadow_root_ipa < sh->ipa_base) return 0ULL;
    uint64_t off1 = shadow_root_ipa - sh->ipa_base;
    if (off1 >= VPHONE_SHADOW_ARENA_SZ || (off1 & (VPHONE_PAGE_SZ - 1ULL)) != 0ULL) return 0ULL;
    uint32_t i1 = (uint32_t)((va >> 36) & 0x7ffULL);
    uint32_t i2 = (uint32_t)((va >> 25) & 0x7ffULL);
    uint32_t i3 = (uint32_t)((va >> 14) & 0x7ffULL);
    const uint64_t *s1 = (const uint64_t *)(sh->arena + off1);
    uint64_t e1 = s1[i1];
    if ((e1 & 3ULL) != 3ULL) return 0ULL;
    uint64_t l2_ipa = e1 & PTE_PA_MASK;
    if (l2_ipa < sh->ipa_base || (l2_ipa - sh->ipa_base) >= VPHONE_SHADOW_ARENA_SZ) return 0ULL;
    const uint64_t *s2 = (const uint64_t *)(sh->arena + (l2_ipa - sh->ipa_base));
    uint64_t e2 = s2[i2];
    if ((e2 & 3ULL) == 1ULL) return e2;
    if ((e2 & 3ULL) != 3ULL) return 0ULL;
    uint64_t l3_ipa = e2 & PTE_PA_MASK;
    if (l3_ipa < sh->ipa_base || (l3_ipa - sh->ipa_base) >= VPHONE_SHADOW_ARENA_SZ) return 0ULL;
    const uint64_t *s3 = (const uint64_t *)(sh->arena + (l3_ipa - sh->ipa_base));
    return s3[i3];
}

bool vphone_shadow_invalidate_code_copy_pa(vphone_shadow_t *sh, uint64_t guest_pa) {
    if (!sh || !sh->copy_of_page) return false;
    guest_pa &= PTE_PA_MASK;
    if (!valid_pa(sh, guest_pa)) return false;
    size_t idx = (size_t)((guest_pa - sh->dram_base) / VPHONE_PAGE_SZ);
    if (atomic_exchange_explicit(&sh->copy_of_page[idx], 0U, memory_order_acq_rel) == 0U) {
        return false;
    }
    return true;
}
