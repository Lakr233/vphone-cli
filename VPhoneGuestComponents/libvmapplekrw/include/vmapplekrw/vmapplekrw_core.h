/* SPDX-License-Identifier: MIT */
#ifndef VMAPPLEKRW_CORE_H
#define VMAPPLEKRW_CORE_H

#include <stddef.h>
#include <stdint.h>
#include <vmapplekrw/vmapplekrw_abi.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * ARM64 helpers without dependencies, for the kernel extension, its clients and
 * the unit tests.
 */

static inline int vmapplekrw_par_is_fault(uint64_t par) {
    return (par & 1ULL) != 0ULL;
}

static inline uint8_t vmapplekrw_par_attr(uint64_t par) {
    return (uint8_t)((par >> 56) & 0xFFU);
}

/*
 * ARMv8 MAIR attribute encoding:
 *   bits [7:4] == 0x0 -> Device memory (nGnRnE=0x00, nGnRE=0x04, nGRE=0x08, GRE=0x0C)
 *   bits [7:4] != 0x0 -> Normal memory
 */
static inline int vmapplekrw_par_is_device(uint64_t par) {
    return (vmapplekrw_par_attr(par) & 0xF0U) == 0U;
}

static inline uint64_t vmapplekrw_par_to_pa(uint64_t par, uint64_t va) {
    return (par & 0x0000FFFFFFFFF000ULL) | (va & 0xFFFULL);
}

static inline uint32_t vmapplekrw_tcr_tg1_page_shift(uint64_t tcr_el1) {
    uint32_t tg1 = (uint32_t)((tcr_el1 >> 30) & 0x3U);
    switch (tg1) {
        case 1U: return 14U; /* 16 KiB */
        case 2U: return 12U; /* 4 KiB */
        case 3U: return 16U; /* 64 KiB */
        default: return 14U;
    }
}

static inline uint32_t vmapplekrw_tcr_tg0_page_shift(uint64_t tcr_el1) {
    uint32_t tg0 = (uint32_t)((tcr_el1 >> 14) & 0x3U);
    switch (tg0) {
        case 0U: return 12U; /* 4 KiB */
        case 1U: return 16U; /* 64 KiB */
        case 2U: return 14U; /* 16 KiB */
        default: return 14U;
    }
}

/* What the page tables say about an address. */
typedef struct vmapplekrw_ptwalk {
    uint64_t va;
    uint64_t pa;
    uint64_t ttbr;
    uint64_t tte[4];
    uint64_t tte_pa[4];
    uint32_t leaf_level;
    uint32_t page_shift;
    uint32_t granule_size;
    uint32_t status;
    uint8_t  ap;
    uint8_t  sh;
    uint8_t  attr_index;
    uint8_t  mair_attr;
    uint8_t  pxn;
    uint8_t  uxn;
    uint8_t  valid;
    uint8_t  is_block;
} vmapplekrw_ptwalk_t;

typedef int (*vmapplekrw_phys_u64_reader_t)(void *ctx, uint64_t pa, uint64_t *out_val);

static inline void vmapplekrw_core_memzero(void *dst, size_t len) {
    volatile uint8_t *p = (volatile uint8_t *)dst;
    for (size_t i = 0; i < len; i++) {
        p[i] = 0;
    }
}

/*
 * Pure ARMv8 stage-1 page table walker supporting 4 KiB, 16 KiB, and 64 KiB
 * granules, L0..L3 table/block/page descriptors, and hierarchical PXN/UXN/AP.
 */
static inline int vmapplekrw_ptwalk_core(
    uint64_t va,
    uint64_t tcr_el1,
    uint64_t ttbr0_el1,
    uint64_t ttbr1_el1,
    uint64_t mair_el1,
    vmapplekrw_phys_u64_reader_t read_u64,
    void *reader_ctx,
    vmapplekrw_ptwalk_t *out)
{
    vmapplekrw_core_memzero(out, sizeof(*out));
    out->va = va;
    out->leaf_level = 0xFFFFFFFFU;
    out->status = 1U;

    int is_upper = ((va >> 55) & 1ULL) != 0ULL;
    uint32_t txsz = is_upper ? (uint32_t)((tcr_el1 >> 16) & 0x3FU)
                             : (uint32_t)(tcr_el1 & 0x3FU);
    uint32_t pg_shift = is_upper ? vmapplekrw_tcr_tg1_page_shift(tcr_el1)
                                 : vmapplekrw_tcr_tg0_page_shift(tcr_el1);
    uint32_t granule = 1U << pg_shift;
    uint32_t stride = pg_shift - 3U; /* bits resolved per level: 9 (4K), 11 (16K), 13 (64K) */

    out->page_shift = pg_shift;
    out->granule_size = granule;

    if (txsz < 16U || txsz > 48U) {
        out->status = 2U;
        return -1;
    }

    uint32_t va_bits = 64U - txsz;
    uint64_t ttbr = is_upper ? ttbr1_el1 : ttbr0_el1;
    out->ttbr = ttbr;

    /* Determine starting translation level (0..3). */
    uint32_t start_level = 3U;
    for (uint32_t lvl = 0U; lvl < 4U; lvl++) {
        uint32_t level_shift = pg_shift + (3U - lvl) * stride;
        if (va_bits > level_shift) {
            start_level = lvl;
            break;
        }
    }

    uint64_t pg_mask = ~((uint64_t)granule - 1ULL);
    uint64_t oa_mask = 0x0000FFFFFFFFFFFFULL & pg_mask;
    uint64_t table_pa = ttbr & oa_mask;
    if (table_pa == 0ULL) {
        out->status = 3U;
        return -1;
    }

    uint8_t hier_pxn = 0U;
    uint8_t hier_uxn = 0U;
    uint8_t hier_ap_ro = 0U;

    for (uint32_t lvl = start_level; lvl < 4U; lvl++) {
        uint32_t shift = pg_shift + (3U - lvl) * stride;
        uint32_t idx_bits = stride;
        if (lvl == start_level && va_bits > shift && (va_bits - shift) < stride) {
            idx_bits = va_bits - shift;
        }
        uint64_t idx_mask = (1ULL << idx_bits) - 1ULL;
        uint64_t idx = (va >> shift) & idx_mask;
        uint64_t tte_pa = table_pa + idx * 8ULL;

        uint64_t tte = 0ULL;
        if (read_u64(reader_ctx, tte_pa, &tte) != 0) {
            out->tte_pa[lvl] = tte_pa;
            out->status = 4U;
            return -1;
        }

        out->tte[lvl] = tte;
        out->tte_pa[lvl] = tte_pa;

        if ((tte & 1ULL) == 0ULL) {
            out->status = 5U; /* invalid descriptor */
            return 0;
        }

        uint64_t desc_type = tte & 3ULL;
        if (lvl < 3U && desc_type == 3ULL) {
            /* Table descriptor */
            if ((tte >> 59) & 1ULL) {
                hier_pxn = 1U;
            }
            if ((tte >> 60) & 1ULL) {
                hier_uxn = 1U;
            }
            if ((tte >> 62) & 1ULL) {
                hier_ap_ro = 1U;
            }
            table_pa = tte & oa_mask;
            continue;
        }

        /* Leaf descriptor: block (desc_type == 1 at lvl < 3) or page (desc_type == 3 at lvl == 3) */
        if ((lvl == 3U && desc_type != 3ULL) || (lvl < 3U && desc_type != 1ULL)) {
            out->status = 6U;
            return 0;
        }

        uint64_t block_offset_mask = (1ULL << shift) - 1ULL;
        uint64_t block_oa_mask = 0x0000FFFFFFFFFFFFULL & ~block_offset_mask;
        out->pa = (tte & block_oa_mask) | (va & block_offset_mask);
        out->leaf_level = lvl;
        out->is_block = (lvl < 3U) ? 1U : 0U;
        out->ap = (uint8_t)(((tte >> 6) & 3ULL) | (hier_ap_ro ? 2U : 0U));
        out->sh = (uint8_t)((tte >> 8) & 3ULL);
        out->attr_index = (uint8_t)((tte >> 2) & 7ULL);
        out->mair_attr = (uint8_t)((mair_el1 >> (out->attr_index * 8U)) & 0xFFULL);
        out->pxn = (uint8_t)(((tte >> 53) & 1ULL) | hier_pxn);
        out->uxn = (uint8_t)(((tte >> 54) & 1ULL) | hier_uxn);
        out->valid = 1U;
        out->status = 0U;
        return 0;
    }

    out->status = 7U;
    return 0;
}

/*
 * The kernel's linear mappings of physical memory: the kernelcache, which is always
 * the first, and those that the kernel made of all its memory at boot. They are found
 * with address translations alone, page by page, in the kernel's half of the address
 * space. With an SPTM there are several, and some are short. One mapping may have
 * holes: pages that the kernel is not given.
 */

/*
 * Returns 0 and the physical address if `va` is mapped as Normal memory. Otherwise the
 * size, as a power of two, of the aligned block around it in which nothing is.
 */
typedef uint32_t (*vmapplekrw_translate_t)(void *ctx, uint64_t va, uint64_t *out_pa);

/* That size for the PAR_EL1 of a translation that failed. */
static inline uint32_t vmapplekrw_par_hole_shift(uint64_t par, uint32_t page_bits) {
    uint32_t status = (uint32_t)(par >> 1) & 0x3FU;
    if (vmapplekrw_par_is_fault(par) && (par & (1ULL << 9)) == 0ULL && (status >> 2) == 1U) {
        return page_bits + (3U - (status & 3U)) * (page_bits - 3U);
    }
    return page_bits;
}

typedef struct {
    uint64_t root_pa; /* the kernel's root table */
    uint64_t near_va; /* from here on, mappings are the kernel's own and not a zone's */
} vmapplekrw_linear_wish_t;

static inline uint32_t vmapplekrw_linear_rank(const vmapplekrw_linear_t *run, const vmapplekrw_linear_wish_t *wish) {
    return wish->root_pa - run->pa < run->size ? 2U : run->va >= wish->near_va ? 1U : 0U;
}

static inline void vmapplekrw_linear_keep(
    vmapplekrw_linear_t *runs,
    uint32_t *count,
    const vmapplekrw_linear_t *run,
    const vmapplekrw_linear_wish_t *wish)
{
    if (run->size == 0ULL || run->va - run->pa == runs[0].va - runs[0].pa) {
        return;
    }
    for (uint32_t i = 1U; i < *count; i++) {
        if (run->va - run->pa == runs[i].va - runs[i].pa) {
            runs[i].size = run->va + run->size - runs[i].va; /* behind a hole */
            return;
        }
    }
    if (*count < VMAPPLEKRW_LINEAR_RUNS) {
        runs[(*count)++] = *run;
        return;
    }
    uint32_t least = 1U;
    for (uint32_t i = 2U; i < *count; i++) {
        uint32_t a = vmapplekrw_linear_rank(&runs[i], wish), b = vmapplekrw_linear_rank(&runs[least], wish);
        if (a < b || (a == b && runs[i].size < runs[least].size)) {
            least = i;
        }
    }
    uint32_t a = vmapplekrw_linear_rank(run, wish), b = vmapplekrw_linear_rank(&runs[least], wish);
    if (a > b || (a == b && run->size > runs[least].size)) {
        runs[least] = *run;
    }
}

/* Fills `runs` and returns their number. `kernel_va` is any address in the kernelcache. */
static inline uint32_t vmapplekrw_linear_build(
    vmapplekrw_linear_t runs[VMAPPLEKRW_LINEAR_RUNS],
    uint64_t tcr_el1,
    uint64_t ttbr1_el1,
    uint64_t kernel_va,
    vmapplekrw_translate_t translate,
    void *ctx)
{
    uint32_t page_bits = vmapplekrw_tcr_tg1_page_shift(tcr_el1);
    uint64_t page = 1ULL << page_bits;
    uint64_t pa = 0ULL;
    uint32_t count = 1U;
    vmapplekrw_core_memzero(runs, sizeof(runs[0]) * VMAPPLEKRW_LINEAR_RUNS);
    kernel_va &= ~(page - 1ULL);
    if (translate(ctx, kernel_va, &pa) != 0U) {
        return 0U;
    }
    runs[0].va = kernel_va;
    runs[0].pa = pa;
    runs[0].size = page;
    while (translate(ctx, runs[0].va - page, &pa) == 0U && pa == runs[0].pa - page) {
        runs[0].va -= page;
        runs[0].pa -= page;
        runs[0].size += page;
    }
    while (translate(ctx, runs[0].va + runs[0].size, &pa) == 0U && pa == runs[0].pa + runs[0].size) {
        runs[0].size += page;
    }

    uint32_t txsz = (uint32_t)((tcr_el1 >> 16) & 0x3FU);
    if (txsz < 16U || txsz > 38U) {
        return count;
    }
    /* A root entry's worth of addresses, the one with the kernelcache in it, and all above. */
    uint32_t root_shift = page_bits + 2U * (page_bits - 3U);
    vmapplekrw_linear_wish_t wish = {ttbr1_el1 & 0x0000FFFFFFFFFFC0ULL, kernel_va & ~((1ULL << root_shift) - 1ULL)};
    vmapplekrw_linear_t run;
    vmapplekrw_core_memzero(&run, sizeof(run));
    uint64_t va = ~0ULL << (64U - txsz);
    while (va != 0ULL) { /* the last block ends where addresses do */
        uint32_t hole = translate(ctx, va, &pa);
        if (hole == 0U && run.size != 0ULL && va == run.va + run.size && pa == run.pa + run.size) {
            run.size += page;
        } else {
            vmapplekrw_linear_keep(runs, &count, &run, &wish);
            run.va = va;
            run.pa = pa;
            run.size = hole == 0U ? page : 0ULL;
        }
        uint32_t shift = hole > page_bits && hole < 64U ? hole : page_bits;
        va = (va | ((1ULL << shift) - 1ULL)) + 1ULL;
    }
    vmapplekrw_linear_keep(runs, &count, &run, &wish);
    return count;
}

/* Where the kernel has `pa` mapped, or 0. */
static inline uint64_t vmapplekrw_phystokv(const vmapplekrw_linear_t *runs, uint32_t count, uint64_t pa) {
    for (uint32_t i = 0U; i < count; i++) {
        if (pa - runs[i].pa < runs[i].size) {
            return pa - runs[i].pa + runs[i].va;
        }
    }
    return 0ULL;
}

#ifdef __cplusplus
}
#endif

#endif /* VMAPPLEKRW_CORE_H */
