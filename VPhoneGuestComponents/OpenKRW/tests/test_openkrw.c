/* SPDX-License-Identifier: MIT */
#include <assert.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <openkrw/openkrw_anchor.h>
#include <openkrw/openkrw_abi.h>
#include <openkrw/openkrw.h>
#include "OpenKRWCore.h"
#include "openkrw_cli_util.h"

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
    assert(sizeof(openkrw_link_anchor_t) == 56);
    assert(offsetof(openkrw_link_anchor_t, magic) == 0x00);
    assert(offsetof(openkrw_link_anchor_t, version) == 0x08);
    assert(offsetof(openkrw_link_anchor_t, flags) == 0x0C);
    assert(offsetof(openkrw_link_anchor_t, unslid_self_va) == 0x10);
    assert(offsetof(openkrw_link_anchor_t, unslid_kernel_base) == 0x18);
    assert(offsetof(openkrw_link_anchor_t, unslid_kc_base) == 0x20);
    assert(offsetof(openkrw_link_anchor_t, kernel_uuid) == 0x28);

    assert(sizeof(openkrw_info_t) == 96);
    assert(sizeof(openkrw_ptwalk_t) == 112);
    assert(sizeof(openkrw_scan_req_t) == 112);
    assert(sizeof(openkrw_scan_hit_t) == 24);
    assert(sizeof(openkrw_walk_field_t) == 16);
    assert(sizeof(openkrw_walk_req_t) == 200);
    assert(sizeof(openkrw_walk_node_t) == 88);
    assert(sizeof(openkrw_kcall_args_t) == 96);
    assert(sizeof(openkrw_alloc_info_t) == 32);
    assert(sizeof(openkrw_batch_op_t) == 128);
    assert(kOpenKRWSelectorCount == 14);
    assert(OPENKRW_DEFAULT_ARENA_SIZE == 0x40000U);
    assert(OPENKRW_ANCHOR_MAGIC == 0x57524B4E45504F4FULL);
}

static void test_par_helpers(void) {
    /* Valid normal WB memory: attr = 0xFF, PA = 0x800123000, F = 0 */
    uint64_t par_norm = (0xFFULL << 56) | 0x0000000800123000ULL;
    assert(!openkrw_par_is_fault(par_norm));
    assert(openkrw_par_attr(par_norm) == 0xFFU);
    assert(!openkrw_par_is_device(par_norm));
    assert(openkrw_par_to_pa(par_norm, 0xFFFFFFF007004456ULL) == 0x0000000800123456ULL);

    /* Device-nGnRnE (attr = 0x00), Device-nGnRE (0x04), Device-GRE (0x0C) */
    uint64_t par_dev0 = (0x00ULL << 56) | 0x0000000235000000ULL;
    uint64_t par_dev4 = (0x04ULL << 56) | 0x0000000235000000ULL;
    uint64_t par_devc = (0x0CULL << 56) | 0x0000000235000000ULL;
    assert(openkrw_par_is_device(par_dev0));
    assert(openkrw_par_is_device(par_dev4));
    assert(openkrw_par_is_device(par_devc));

    /* Fault PAR (bit 0 set) */
    uint64_t par_fault = 0x000000000000080BULL;
    assert(openkrw_par_is_fault(par_fault));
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

    openkrw_ptwalk_t w;
    int rc = openkrw_ptwalk_core(va, tcr, 0ULL, ttbr1, mair, mock_phys_read_u64, &mem, &w);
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

    openkrw_ptwalk_t w;
    int rc = openkrw_ptwalk_core(va, tcr, 0ULL, ttbr1, mair, mock_phys_read_u64, &mem, &w);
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

    openkrw_ptwalk_t w;
    assert(openkrw_ptwalk_core(va, tcr, 0ULL, ttbr1, mair, mock_phys_read_u64, &mem, &w) == 0);
    assert(w.valid == 1 && w.leaf_level == 3 && w.granule_size == 4096U);
    assert(w.pa == (page_pa | 0xABCULL));
    assert(w.attr_index == 1 && w.mair_attr == 0x04U);

    /* Unmapped entry at L3 -> valid == 0, status == 5 */
    uint64_t va_bad = 0xFFFF000000000000ULL | (1ULL << 39) | (2ULL << 30) | (3ULL << 21) | (5ULL << 12);
    mock_phys_set(&mem, l3_pa + 5ULL * 8ULL, 0ULL);
    assert(openkrw_ptwalk_core(va_bad, tcr, 0ULL, ttbr1, mair, mock_phys_read_u64, &mem, &w) == 0);
    assert(w.valid == 0 && w.status == 5U);
}

static void test_masked_pattern_match(void) {
    const uint8_t hay[8] = { 0xDE, 0xAD, 0x12, 0x34, 0xBE, 0xEF, 0x00, 0xFF };
    const uint8_t pat[4] = { 0xDE, 0xAD, 0x00, 0x34 };
    const uint8_t msk[4] = { 0xFF, 0xFF, 0x00, 0xFF };
    assert(openkrw_match_masked_bytes(hay, pat, msk, 4) == 1);

    const uint8_t bad_pat[4] = { 0xDE, 0xAD, 0x00, 0x35 };
    assert(openkrw_match_masked_bytes(hay, bad_pat, msk, 4) == 0);
}

static void test_cli_parsers_and_tables(void) {
    uint64_t v = 0;
    assert(openkrw_parse_u64("0xfffffff007004000", &v) == 0 && v == 0xfffffff007004000ULL);
    assert(openkrw_parse_u64("4096", &v) == 0 && v == 4096ULL);
    assert(openkrw_parse_u64("-1", &v) != 0);

    int32_t s = 0;
    assert(openkrw_parse_i32("-0x10", &s) == 0 && s == -16);
    assert(openkrw_parse_i32("0x28", &s) == 0 && s == 40);

    uint8_t bytes[16];
    int n = openkrw_parse_hex("0xdead beef 01:02", bytes, sizeof(bytes));
    assert(n == 6);
    assert(bytes[0] == 0xDE && bytes[1] == 0xAD && bytes[2] == 0xBE && bytes[3] == 0xEF && bytes[4] == 0x01 && bytes[5] == 0x02);

    /* JSONL flat parser tests */
    const char *line = "{\"op\":\"kcall\",\"fn\":\"0xfffffff007123450\",\"args\":[\"0x1\", 2, \"0xdeadbeef\"],\"pac\":\"blraa\",\"context\":\"0x42\",\"mmio\":true}";
    char op[32], pac[16];
    uint64_t fn = 0, ctx = 0, args[8] = { 0 };
    size_t nargs = 0;
    int mmio = 0;
    assert(openkrw_json_get_string(line, "op", op, sizeof(op)) == 0 && strcmp(op, "kcall") == 0);
    assert(openkrw_json_get_string(line, "pac", pac, sizeof(pac)) == 0 && strcmp(pac, "blraa") == 0);
    assert(openkrw_json_get_u64(line, "fn", &fn) == 0 && fn == 0xfffffff007123450ULL);
    assert(openkrw_json_get_u64(line, "context", &ctx) == 0 && ctx == 0x42ULL);
    assert(openkrw_json_get_bool(line, "mmio", &mmio) == 0 && mmio == 1);
    assert(openkrw_json_get_u64_array(line, "args", args, 8, &nargs) == 0 && nargs == 3);
    assert(args[0] == 1ULL && args[1] == 2ULL && args[2] == 0xdeadbeefULL);

    /* __PRELINK_INFO XML parser test */
    const char *xml =
        "<plist><dict><key>_PrelinkInfoDictionary</key><array>"
        "<dict><key>CFBundleIdentifier</key><string>dev.owngoal.openkrw</string>"
        "<key>_PrelinkExecutableLoadAddr</key><integer size=\"64\">0xfffffff008000000</integer>"
        "<key>_PrelinkExecutableSize</key><integer size=\"64\">0x8000</integer></dict>"
        "</array></dict></plist>";
    openkrw_kext_entry_t kexts[4];
    size_t nk = openkrw_parse_prelink_xml(xml, strlen(xml), 0x10000000ULL, kexts, 4);
    assert(nk == 1);
    assert(strcmp(kexts[0].bundle_id, "dev.owngoal.openkrw") == 0);
    assert(kexts[0].vmaddr == 0xfffffff008000000ULL);
    assert(kexts[0].slid_va == 0xfffffff018000000ULL);
    assert(kexts[0].size == 0x8000ULL);

    /* Sysreg & PAC lookup tables */
    for (uint32_t i = 0; i < OPENKRW_SYSREG_COUNT; i++) {
        const char *name = openkrw_sysreg_name((openkrw_sysreg_id_t)i);
        assert(name != NULL);
        openkrw_sysreg_id_t roundtrip = OPENKRW_SYSREG_COUNT;
        assert(openkrw_sysreg_from_name(name, &roundtrip) == 0 && roundtrip == (openkrw_sysreg_id_t)i);
    }
    for (uint32_t i = 0; i <= OPENKRW_PAC_VERIFY_DB; i++) {
        const char *name = openkrw_pac_op_name((openkrw_pac_op_t)i);
        assert(name != NULL);
        openkrw_pac_op_t roundtrip = OPENKRW_PAC_STRIP_IA;
        assert(openkrw_pac_op_from_name(name, &roundtrip) == 0 && roundtrip == (openkrw_pac_op_t)i);
    }
}

int main(void) {
    test_abi_layouts();
    test_par_helpers();
    test_ptwalk_16k_3level();
    test_ptwalk_block_and_hierarchical_pxn();
    test_ptwalk_4k_4level_and_fault();
    test_masked_pattern_match();
    test_cli_parsers_and_tables();
    printf("OpenKRW C unit tests: ALL PASSED (7/7 suites)\n");
    return 0;
}
