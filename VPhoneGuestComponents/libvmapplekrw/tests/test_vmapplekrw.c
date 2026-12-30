/* SPDX-License-Identifier: MIT */
#include <assert.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <vmapplekrw/vmapplekrw_anchor.h>
#include <vmapplekrw/vmapplekrw_abi.h>
#include <vmapplekrw/vmapplekrw.h>
#include <IOKit/IOKitLib.h>
#include "cli_util.h"

/* Mock physical memory for page-table walker unit tests. */
typedef struct mock_phys_entry {
    uint64_t pa;
    uint64_t val;
} mock_phys_entry_t;

typedef struct mock_phys_mem {
    mock_phys_entry_t entries[32];
    size_t count;
} mock_phys_mem_t;

static void mock_phys_set(mock_phys_mem_t *mem, uint64_t pa, uint64_t val) {
    assert(mem->count < 32);
    mem->entries[mem->count].pa = pa;
    mem->entries[mem->count].val = val;
    mem->count++;
}

static int mock_phys_read_u64(void *ctx, uint64_t pa, uint64_t *out_val) {
    const mock_phys_mem_t *mem = (const mock_phys_mem_t *)ctx;
    for (size_t i = 0; i < mem->count; i++) {
        if (mem->entries[i].pa == pa) {
            *out_val = mem->entries[i].val;
            return 0;
        }
    }
    return -1;
}

static void test_abi_layouts(void) {
    assert(sizeof(vmapplekrw_link_anchor_t) == 56);
    assert(offsetof(vmapplekrw_link_anchor_t, magic) == 0x00);
    assert(offsetof(vmapplekrw_link_anchor_t, version) == 0x08);
    assert(offsetof(vmapplekrw_link_anchor_t, flags) == 0x0C);
    assert(offsetof(vmapplekrw_link_anchor_t, unslid_self_va) == 0x10);
    assert(offsetof(vmapplekrw_link_anchor_t, unslid_kernel_base) == 0x18);
    assert(offsetof(vmapplekrw_link_anchor_t, unslid_kc_base) == 0x20);
    assert(offsetof(vmapplekrw_link_anchor_t, kernel_uuid) == 0x28);

    assert(sizeof(vmapplekrw_info_t) == 288);
    assert(offsetof(vmapplekrw_info_t, linear) == 96);
    assert(VMAPPLEKRW_ANCHOR_MAGIC == 0x57524B4E45504F4FULL);
}

static void test_par_helpers(void) {
    /* Valid normal WB memory: attr = 0xFF, PA = 0x800123000, F = 0 */
    uint64_t par_norm = (0xFFULL << 56) | 0x0000000800123000ULL;
    assert(!vmapplekrw_par_is_fault(par_norm));
    assert(vmapplekrw_par_attr(par_norm) == 0xFFU);
    assert(!vmapplekrw_par_is_device(par_norm));
    assert(vmapplekrw_par_to_pa(par_norm, 0xFFFFFFF007004456ULL) == 0x0000000800123456ULL);

    /* Device-nGnRnE (attr = 0x00), Device-nGnRE (0x04), Device-GRE (0x0C) */
    uint64_t par_dev0 = (0x00ULL << 56) | 0x0000000235000000ULL;
    uint64_t par_dev4 = (0x04ULL << 56) | 0x0000000235000000ULL;
    uint64_t par_devc = (0x0CULL << 56) | 0x0000000235000000ULL;
    assert(vmapplekrw_par_is_device(par_dev0));
    assert(vmapplekrw_par_is_device(par_dev4));
    assert(vmapplekrw_par_is_device(par_devc));

    /* Fault PAR (bit 0 set) */
    uint64_t par_fault = 0x000000000000080BULL;
    assert(vmapplekrw_par_is_fault(par_fault));
}

static void test_ptwalk_16k_3level(void) {
    /*
     * Apple Silicon style 16 KiB granule, T1SZ = 25 (39-bit VA -> L1 -> L2 -> L3).
     * TG1 = 1 (bits [31:30] = 0b01 -> 16 KiB).
     */
    uint64_t tcr = (1ULL << 30) | (25ULL << 16);
    uint64_t ttbr1 = 0x0000000800000000ULL; /* L1 table PA */
    uint64_t mair = 0x00000000000044FFULL;  /* idx 0 = 0xFF (Normal WB), idx 1 = 0x44 (NC) */

    /* Choose VA with L1=3, L2=5, L3=7, page_off=0x1234 */
    uint64_t va = 0xFFFFFF8000000000ULL | (3ULL << 36) | (5ULL << 25) | (7ULL << 14) | 0x1234ULL;

    mock_phys_mem_t mem;
    memset(&mem, 0, sizeof(mem));

    uint64_t l2_pa = 0x0000000800010000ULL;
    uint64_t l3_pa = 0x0000000800020000ULL;
    uint64_t leaf_page_pa = 0x0000000812344000ULL;

    /* L1 -> L2 table descriptor */
    mock_phys_set(&mem, ttbr1 + 3ULL * 8ULL, l2_pa | 3ULL);
    /* L2 -> L3 table descriptor */
    mock_phys_set(&mem, l2_pa + 5ULL * 8ULL, l3_pa | 3ULL);
    /* L3 -> leaf page descriptor: executable at EL1 (PXN=0, UXN=1), AP=0b10 (RO EL1), SH=3, AttrIdx=0 */
    uint64_t l3_tte = leaf_page_pa | (1ULL << 54) | (3ULL << 8) | (2ULL << 6) | (0ULL << 2) | 3ULL;
    mock_phys_set(&mem, l3_pa + 7ULL * 8ULL, l3_tte);

    vmapplekrw_ptwalk_t w;
    int rc = vmapplekrw_ptwalk_core(va, tcr, 0ULL, ttbr1, mair, mock_phys_read_u64, &mem, &w);
    assert(rc == 0);
    assert(w.valid == 1);
    assert(w.status == 0);
    assert(w.granule_size == 16384U);
    assert(w.leaf_level == 3U);
    assert(w.is_block == 0U);
    assert(w.pa == (leaf_page_pa | 0x1234ULL));
    assert(w.pxn == 0U);
    assert(w.uxn == 1U);
    assert(w.ap == 2U);
    assert(w.sh == 3U);
    assert(w.mair_attr == 0xFFU);
    assert(w.tte_pa[1] == ttbr1 + 24ULL);
    assert(w.tte_pa[2] == l2_pa + 40ULL);
    assert(w.tte_pa[3] == l3_pa + 56ULL);
}

static void test_ptwalk_block_and_hierarchical_pxn(void) {
    /* 16 KiB granule, T1SZ = 17 (47-bit VA -> starts at L1), L2 block descriptor (32 MiB) with PXNTable at L1 */
    uint64_t tcr = (1ULL << 30) | (17ULL << 16);
    uint64_t ttbr1 = 0x0000000900000000ULL;
    uint64_t mair = 0x00000000000000FFULL;

    uint64_t va = 0xFFFF800000000000ULL | (2ULL << 36) | (4ULL << 25) | 0x00123456ULL;
    mock_phys_mem_t mem;
    memset(&mem, 0, sizeof(mem));

    uint64_t l2_pa = 0x0000000900040000ULL;
    uint64_t block_pa = 0x0000000A02000000ULL; /* 32 MiB aligned */

    /* L1 sets PXNTable (bit 59) and APTable[1] (bit 62 -> RO) */
    mock_phys_set(&mem, ttbr1 + 2ULL * 8ULL, l2_pa | (1ULL << 59) | (1ULL << 62) | 3ULL);
    /* L2 block descriptor (type = 1), leaf PXN=0, AP=0 */
    mock_phys_set(&mem, l2_pa + 4ULL * 8ULL, block_pa | (3ULL << 8) | 1ULL);

    vmapplekrw_ptwalk_t w;
    int rc = vmapplekrw_ptwalk_core(va, tcr, 0ULL, ttbr1, mair, mock_phys_read_u64, &mem, &w);
    assert(rc == 0);
    assert(w.valid == 1);
    assert(w.leaf_level == 2U);
    assert(w.is_block == 1U);
    assert(w.pa == (block_pa | 0x00123456ULL));
    assert(w.pxn == 1U); /* inherited from L1 PXNTable */
    assert((w.ap & 2U) == 2U); /* inherited RO from APTable */
}

static void test_ptwalk_4k_4level_and_fault(void) {
    /* 4 KiB granule (TG1=2), T1SZ = 16 (48-bit VA -> L0..L3) */
    uint64_t tcr = (2ULL << 30) | (16ULL << 16);
    uint64_t ttbr1 = 0x0000000100000000ULL;
    uint64_t mair = 0x00000000000004FFULL;

    uint64_t va = 0xFFFF000000000000ULL | (1ULL << 39) | (2ULL << 30) | (3ULL << 21) | (4ULL << 12) | 0xABCULL;
    mock_phys_mem_t mem;
    memset(&mem, 0, sizeof(mem));

    uint64_t l1_pa = 0x0000000100001000ULL;
    uint64_t l2_pa = 0x0000000100002000ULL;
    uint64_t l3_pa = 0x0000000100003000ULL;
    uint64_t page_pa = 0x0000000100009000ULL;

    mock_phys_set(&mem, ttbr1 + 1ULL * 8ULL, l1_pa | 3ULL);
    mock_phys_set(&mem, l1_pa + 2ULL * 8ULL, l2_pa | 3ULL);
    mock_phys_set(&mem, l2_pa + 3ULL * 8ULL, l3_pa | 3ULL);
    mock_phys_set(&mem, l3_pa + 4ULL * 8ULL, page_pa | (1ULL << 2) | 3ULL);

    vmapplekrw_ptwalk_t w;
    assert(vmapplekrw_ptwalk_core(va, tcr, 0ULL, ttbr1, mair, mock_phys_read_u64, &mem, &w) == 0);
    assert(w.valid == 1 && w.leaf_level == 3 && w.granule_size == 4096U);
    assert(w.pa == (page_pa | 0xABCULL));
    assert(w.attr_index == 1 && w.mair_attr == 0x04U);

    /* Unmapped entry at L3 -> valid == 0, status == 5 */
    uint64_t va_bad = 0xFFFF000000000000ULL | (1ULL << 39) | (2ULL << 30) | (3ULL << 21) | (5ULL << 12);
    mock_phys_set(&mem, l3_pa + 5ULL * 8ULL, 0ULL);
    assert(vmapplekrw_ptwalk_core(va_bad, tcr, 0ULL, ttbr1, mair, mock_phys_read_u64, &mem, &w) == 0);
    assert(w.valid == 0 && w.status == 5U);
}

/*
 * A kernel's address space as an iPhone 13 mini with an SPTM has it: the kernelcache, a
 * short mapping with the root table in it, a long one with a hole, and more of a zone's
 * mappings, longer than the short one, than there are places.
 */
static const vmapplekrw_linear_t mock_runs[] = {
    {0xFFFFFFF04BF3C000ULL, 0x000000080701C000ULL, 0x0000000000EDC000ULL},
    {0xFFFFFFF04FFC4000ULL, 0x0000000807EF8000ULL, 0x000000000003C000ULL},
    {0xFFFFFFF050000000ULL, 0x00000008085C8000ULL, 0x0000000040000000ULL},
    {0xFFFFFFF090004000ULL, 0x00000008485CC000ULL, 0x00000000A91BC000ULL},
};
#define MOCK_ROOT_PA 0x0000000807F20000ULL
#define MOCK_ZONES 12ULL
#define MOCK_ZONE_SIZE 0x100000ULL

static uint32_t mock_translate(void *ctx, uint64_t va, uint64_t *out_pa) {
    uint32_t hole = 36U; /* what a whole entry of the root covers */
    (*(unsigned *)ctx)++;
    for (uint64_t i = 0; i < sizeof(mock_runs) / sizeof(mock_runs[0]) + MOCK_ZONES; i++) {
        uint64_t n = i - sizeof(mock_runs) / sizeof(mock_runs[0]);
        vmapplekrw_linear_t zone = {0xFFFFFFE12A000000ULL + n * 0x4000000ULL, 0x8F0000000ULL - n * 0x2000000ULL, MOCK_ZONE_SIZE};
        const vmapplekrw_linear_t *run = n < MOCK_ZONES ? &zone : &mock_runs[i];
        if (va - run->va < run->size) {
            *out_pa = va - run->va + run->pa;
            return 0U;
        }
        for (uint32_t shift = 25U; shift <= 36U; shift += 11U) {
            if (run->va >> shift <= va >> shift && va >> shift <= (run->va + run->size - 1ULL) >> shift && hole >= shift) {
                hole = shift - 11U;
            }
        }
    }
    return hole;
}

static void test_linear(void) {
    unsigned calls = 0;
    vmapplekrw_linear_t runs[VMAPPLEKRW_LINEAR_RUNS];
    uint64_t tcr = (1ULL << 30) | (25ULL << 16);
    uint64_t ttbr1 = MOCK_ROOT_PA | 1ULL; /* CnP is no part of the address */
    uint32_t count = vmapplekrw_linear_build(runs, tcr, ttbr1, mock_runs[0].va + 0x7B0660ULL, mock_translate, &calls);
    assert(count == VMAPPLEKRW_LINEAR_RUNS);
    assert(memcmp(&runs[0], &mock_runs[0], sizeof(runs[0])) == 0);
    /* Not a page is left out, the holes are not walked. */
    assert(calls > 0x3A47U * 16U && calls < 400000U);

    uint64_t last = mock_runs[3].pa + mock_runs[3].size;
    assert(vmapplekrw_phystokv(runs, count, mock_runs[0].pa + 0x4018ULL) == mock_runs[0].va + 0x4018ULL);
    assert(vmapplekrw_phystokv(runs, count, MOCK_ROOT_PA + 0x38ULL) == mock_runs[1].va + 0x28038ULL);
    assert(vmapplekrw_phystokv(runs, count, mock_runs[2].pa) == mock_runs[2].va);
    assert(vmapplekrw_phystokv(runs, count, last - 8ULL) == mock_runs[3].va + mock_runs[3].size - 8ULL);
    assert(vmapplekrw_phystokv(runs, count, last) == 0ULL);
    assert(vmapplekrw_phystokv(runs, count, 0x23B100000ULL) == 0ULL);
    assert(vmapplekrw_linear_build(runs, tcr, ttbr1, 0xFFFFFFF000000000ULL, mock_translate, &calls) == 0U);
}

static void test_hole_shift(void) {
    /* Translation faults of the three levels, a permission fault, and one of stage 2. */
    assert(vmapplekrw_par_hole_shift(0x80BULL, 14U) == 36U);
    assert(vmapplekrw_par_hole_shift(0x80DULL, 14U) == 25U);
    assert(vmapplekrw_par_hole_shift(0x80FULL, 14U) == 14U);
    assert(vmapplekrw_par_hole_shift(0x81FULL, 14U) == 14U);
    assert(vmapplekrw_par_hole_shift(0xA0BULL, 14U) == 14U);
    assert(vmapplekrw_par_hole_shift(0x80BULL, 12U) == 30U);
}

static void test_header_slide(void) {
    struct segment_command_64 seg[2];
    memset(seg, 0, sizeof(seg));
    seg[0].cmd = seg[1].cmd = LC_SEGMENT_64;
    seg[0].cmdsize = seg[1].cmdsize = sizeof(seg[0]);
    memcpy(seg[0].segname, "__PRELINK_TEXT", 14);
    memcpy(seg[1].segname, "__TEXT", 6);
    seg[1].vmaddr = 0xFFFFFFF007004000ULL;
    const uint64_t slide = 0x21AD4000ULL, header = seg[1].vmaddr + slide;
    /* As in the file, as a running kernel leaves it, and without a __TEXT. */
    assert(vmapplekrw_header_slide((const uint8_t *)seg, 2, sizeof(seg), header, slide) == slide);
    seg[1].vmaddr = header;
    assert(vmapplekrw_header_slide((const uint8_t *)seg, 2, sizeof(seg), header, slide) == 0ULL);
    assert(vmapplekrw_header_slide((const uint8_t *)seg, 1, sizeof(seg[0]), header, slide) == slide);
}

static void test_kext_list(void) {
    struct {
        struct uuid_command uuid;
        struct { struct fileset_entry_command c; char name[24]; } entry[2];
    } cmds;
    memset(&cmds, 0, sizeof(cmds));
    cmds.uuid.cmd = LC_UUID;
    cmds.uuid.cmdsize = sizeof(cmds.uuid);
    for (int i = 0; i < 2; i++) {
        cmds.entry[i].c.cmd = LC_FILESET_ENTRY;
        cmds.entry[i].c.cmdsize = sizeof(cmds.entry[i]);
        cmds.entry[i].c.entry_id.offset = sizeof(struct fileset_entry_command);
        cmds.entry[i].c.vmaddr = 0xFFFFFFF007004000ULL + (uint64_t)i * 0x10000ULL;
    }
    memcpy(cmds.entry[0].name, "com.apple.kernel", 17);
    memset(cmds.entry[1].name, 'x', sizeof(cmds.entry[1].name)); /* no zero at the end */

    uint32_t off = 0;
    vmapplekrw_kext_entry_t kext;
    assert(vmapplekrw_next_kext((const uint8_t *)&cmds, sizeof(cmds), &off, &kext) == 1);
    assert(strcmp(kext.bundle_id, "com.apple.kernel") == 0 && kext.vmaddr == 0xFFFFFFF007004000ULL);
    assert(vmapplekrw_next_kext((const uint8_t *)&cmds, sizeof(cmds), &off, &kext) == 1);
    assert(strlen(kext.bundle_id) == sizeof(cmds.entry[1].name) && kext.vmaddr == 0xFFFFFFF007014000ULL);
    assert(vmapplekrw_next_kext((const uint8_t *)&cmds, sizeof(cmds), &off, &kext) == 0);
}

static void test_numbers(void) {
    uint64_t v = 0;
    assert(vmapplekrw_parse_u64("0xfffffff007004000", &v) == 0 && v == 0xfffffff007004000ULL);
    assert(vmapplekrw_parse_u64("4096", &v) == 0 && v == 4096ULL);
    assert(vmapplekrw_parse_u64("-1", &v) != 0);
    assert(vmapplekrw_parse_u64("0x12 34", &v) != 0);
}

/* The client with a kernel of three words, instead of the one behind IOKit. */
static uint64_t g_words[3];
static unsigned g_stores;

kern_return_t IOConnectCallScalarMethod(mach_port_t conn, uint32_t selector, const uint64_t *in, uint32_t in_count, uint64_t *out, uint32_t *out_count) {
    (void)conn;
    assert(in[0] >= 0x1000ULL && in[0] < 0x1018ULL && (in[0] & 7ULL) == 0ULL);
    if (selector == kVMAppleKRWSelectorKR64) {
        assert(in_count == 1U && *out_count == 1U);
        *out = g_words[(in[0] - 0x1000ULL) / 8ULL];
    } else {
        assert(selector == kVMAppleKRWSelectorKW64 && in_count == 2U);
        g_words[(in[0] - 0x1000ULL) / 8ULL] = in[1];
        g_stores++;
    }
    return KERN_SUCCESS;
}

static void test_any_length(void) {
    vmapplekrw_client_t *client = (vmapplekrw_client_t *)(void *)&(uint32_t){ 0 };
    uint8_t bytes[24], got[24];
    for (unsigned i = 0; i < 24; i++) bytes[i] = (uint8_t)(i + 1);
    assert(vmapplekrw_kwrite(client, 0x1000ULL, bytes, 24) == 0 && g_stores == 3U);
    assert(memcmp(g_words, bytes, 24) == 0);
    /* From the middle of a word into the third one; nothing else changes. */
    assert(vmapplekrw_kwrite(client, 0x1005ULL, "ABCDEFGHIJKLM", 13) == 0 && g_stores == 6U);
    memcpy(bytes + 5, "ABCDEFGHIJKLM", 13);
    assert(memcmp(g_words, bytes, 24) == 0);
    assert(vmapplekrw_kread(client, 0x1003ULL, got, 18) == 0 && memcmp(got, bytes + 3, 18) == 0);
    assert(kr64(NULL, 0x1000ULL, &g_words[0]) == EINVAL && kw64(NULL, 0x1000ULL, 0ULL) == EINVAL);
}

int main(void) {
    test_abi_layouts();
    test_par_helpers();
    test_ptwalk_16k_3level();
    test_ptwalk_block_and_hierarchical_pxn();
    test_ptwalk_4k_4level_and_fault();
    test_linear();
    test_hole_shift();
    test_header_slide();
    test_kext_list();
    test_numbers();
    test_any_length();
    printf("libvmapplekrw C unit tests: ALL PASSED\n");
    return 0;
}
