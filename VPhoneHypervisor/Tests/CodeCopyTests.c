/* The copies of shared cache pages that EL0 runs in place of the guest's own. Built together with
 * vphone_hv_shadow.c; the two Hypervisor calls it makes are replaced, so no VM is needed. */
#define _DARWIN_C_SOURCE
#include "../vphone_hv.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define DRAM      0x80000000ULL
#define PAGES     1024U
#define PA(n)     (DRAM + (uint64_t)(n) * VPHONE_PAGE_SZ)
#define PA_MASK   0x0000ffffffffc000ULL
#define VA        0x180400000ULL
#define SPRR0     0x1ULL /* index 0: EL0 may read and execute */
#define SPRR0_RO  0x2ULL /* index 0: EL0 may only read */
#define READ_SPRR 0xd53ef1a3U /* mrs x3, SPRR_PERM_EL0 */
#define READ_COPY 0xd53bd0e3U /* mrs x3, SCXTNUM_EL0 */

enum { L1 = 1, L2, L3, CODE, OTHER };

static uint8_t *ram, *copies, *arena;
static uint64_t copies_ipa;
static vphone_shadow_t *sh;
static int failed;

#define CHECK(x) do { if (!(x)) { printf("not ok line %d: %s\n", __LINE__, #x); failed = 1; } } while (0)

hv_return_t fake_vm_map(void *addr, uint64_t ipa, size_t size, hv_memory_flags_t flags);
hv_return_t fake_vm_unmap(uint64_t ipa, size_t size);
hv_return_t fake_vm_map(void *addr, uint64_t ipa, size_t size, hv_memory_flags_t flags) {
    (void)size;
    if (flags & HV_MEMORY_EXEC) { CHECK(!(flags & HV_MEMORY_WRITE)); copies = addr; copies_ipa = ipa; }
    else if (!arena) arena = addr;
    return HV_SUCCESS;
}
hv_return_t fake_vm_unmap(uint64_t ipa, size_t size) { (void)ipa; (void)size; return HV_SUCCESS; }

static uint64_t *page(uint64_t pa) { return (uint64_t *)(void *)(ram + (pa - DRAM)); }
static uint32_t *insns(uint64_t pa) { return (uint32_t *)(void *)page(pa); }
static void map_at(uint64_t va, uint64_t pa) { page(PA(L3))[(va >> 14) & 0x7ffU] = pa ? (pa | 3ULL) : 0ULL; }

/* What EL0 reaches at va through the shadow tables. */
static uint64_t shadow_at(uint64_t sprr0, uint64_t va) {
    bool tlbi = false;
    uint64_t t = vphone_shadow_sync_full(sh, PA(L1), sprr0, 0ULL, &tlbi), base = DRAM + (uint64_t)PAGES * VPHONE_PAGE_SZ;
    for (int shift = 36; shift >= 14; shift -= 11) t = ((uint64_t *)(void *)(arena + ((t & PA_MASK) - base)))[(va >> shift) & 0x7ffU];
    return t & PA_MASK;
}
static uint32_t insn_at(uint64_t pa, uint32_t i) {
    return pa >= copies_ipa ? ((uint32_t *)(void *)(copies + (pa - copies_ipa)))[i] : insns(pa)[i];
}
static void fill_code(uint64_t pa, uint32_t seed) {
    for (uint32_t i = 0; i < VPHONE_PAGE_SZ / 4U; i++) insns(pa)[i] = 0x91000000U + seed + i;
    insns(pa)[5] = insns(pa)[700] = READ_SPRR;
}

static void setup(void) {
    memset(ram, 0, (size_t)PAGES * VPHONE_PAGE_SZ);
    copies = arena = NULL; copies_ipa = 0ULL;
    vphone_shadow_reset_globals();
    sh = vphone_shadow_create(ram, DRAM, (uint64_t)PAGES * VPHONE_PAGE_SZ, DRAM + (uint64_t)PAGES * VPHONE_PAGE_SZ);
    page(PA(L1))[(VA >> 36) & 0x7ffU] = PA(L2) | 3ULL;
    page(PA(L2))[(VA >> 25) & 0x7ffU] = PA(L3) | 3ULL;
    fill_code(PA(CODE), 0U);
    map_at(VA, PA(CODE));
    CHECK(shadow_at(SPRR0, VA) == PA(CODE));
}
static void changed(uint64_t va) { bool tlbi = false; CHECK(vphone_shadow_sync_va(sh, PA(L1), va, SPRR0, 0ULL, &tlbi)); }
static uint32_t copy_count(void) {
    uint32_t n = 0;
    vphone_shadow_get_stats(sh, NULL, NULL, NULL, NULL, NULL, NULL, &n);
    return n;
}

static void guest_page_stays_as_it_is(void) {
    uint8_t before[VPHONE_PAGE_SZ];
    memcpy(before, page(PA(CODE)), sizeof(before));
    CHECK(vphone_shadow_copy_code(sh, PA(L1), VA + 20U, PA(CODE) + 20U));
    CHECK(memcmp(before, page(PA(CODE)), sizeof(before)) == 0);
    uint64_t at = shadow_at(SPRR0, VA);
    CHECK(at >= copies_ipa);
    CHECK(insn_at(at, 5) == READ_COPY && insn_at(at, 700) == READ_COPY);
    for (uint32_t i = 0; i < VPHONE_PAGE_SZ / 4U; i++) if (i != 5U && i != 700U) CHECK(insn_at(at, i) == insns(PA(CODE))[i]);
    CHECK(page(PA(L3))[(VA >> 14) & 0x7ffU] == (PA(CODE) | 3ULL));
}

static void only_what_el0_may_run_leads_to_the_copy(void) {
    CHECK(vphone_shadow_copy_code(sh, PA(L1), VA, PA(CODE)));
    CHECK(shadow_at(SPRR0_RO, VA) == PA(CODE));
    CHECK(shadow_at(SPRR0, VA) >= copies_ipa);
}

static void page_used_for_something_else_loses_its_copy(void) {
    CHECK(vphone_shadow_copy_code(sh, PA(L1), VA, PA(CODE)));
    map_at(VA, 0ULL); changed(VA);
    CHECK(shadow_at(SPRR0, VA) == 0ULL);
    insns(PA(CODE))[9] ^= 1U;
    map_at(VA, PA(CODE)); changed(VA);
    CHECK(shadow_at(SPRR0, VA) == PA(CODE));
    /* It gets one of its own when EL0 reads the register there. */
    CHECK(vphone_shadow_copy_code(sh, PA(L1), VA, PA(CODE)));
    CHECK(insn_at(shadow_at(SPRR0, VA), 9) == insns(PA(CODE))[9] && copy_count() == 2U);
}

static void same_contents_share_a_copy(void) {
    CHECK(vphone_shadow_copy_code(sh, PA(L1), VA, PA(CODE)));
    uint64_t first = shadow_at(SPRR0, VA);
    memcpy(page(PA(OTHER)), page(PA(CODE)), VPHONE_PAGE_SZ);
    map_at(VA, PA(OTHER)); changed(VA);
    CHECK(shadow_at(SPRR0, VA) == PA(OTHER));
    CHECK(vphone_shadow_copy_code(sh, PA(L1), VA, PA(OTHER)));
    CHECK(shadow_at(SPRR0, VA) == first && copy_count() == 1U);
}

static void refuses_an_address_that_moved(void) {
    CHECK(!vphone_shadow_copy_code(sh, PA(L1), VA, PA(OTHER)));
    CHECK(!vphone_shadow_copy_code(sh, PA(L1), VA + VPHONE_PAGE_SZ, PA(CODE)));
    CHECK(!vphone_shadow_copy_code(sh, PA(L1), VA, 0x1000ULL));
    CHECK(shadow_at(SPRR0, VA) == PA(CODE) && copy_count() == 0U);
}

static void ignores_page_without_sprr_read(void) {
    for (uint32_t i = 0; i < VPHONE_PAGE_SZ / 4U; i++) insns(PA(OTHER))[i] = 0x91000000U + i;
    map_at(VA, PA(OTHER)); changed(VA);
    CHECK(!vphone_shadow_copy_code(sh, PA(L1), VA, PA(OTHER)));
    CHECK(shadow_at(SPRR0, VA) == PA(OTHER) && copy_count() == 0U);
}

static void code_still_runs_when_there_is_no_room(void) {
    uint32_t made = 0;
    for (uint32_t i = 0; i < 300U; i++) {
        uint64_t va = VA + (uint64_t)i * VPHONE_PAGE_SZ, pa = PA(16U + i);
        fill_code(pa, 4096U * (i + 1U));
        map_at(va, pa); changed(va);
        bool ok = vphone_shadow_copy_code(sh, PA(L1), va, pa);
        made += ok;
        CHECK(ok ? shadow_at(SPRR0, va) >= copies_ipa : shadow_at(SPRR0, va) == pa);
    }
    CHECK(made == copy_count() && made > 0U && made < 300U);
}

int main(void) {
    ram = aligned_alloc(VPHONE_PAGE_SZ, (size_t)PAGES * VPHONE_PAGE_SZ);
    if (!ram) return 1;
    void (*tests[])(void) = {
        guest_page_stays_as_it_is, only_what_el0_may_run_leads_to_the_copy, page_used_for_something_else_loses_its_copy,
        same_contents_share_a_copy, refuses_an_address_that_moved, ignores_page_without_sprr_read,
        code_still_runs_when_there_is_no_room,
    };
    for (size_t i = 0; i < sizeof(tests) / sizeof(tests[0]); i++) { setup(); tests[i](); vphone_shadow_destroy(sh); }
    free(ram);
    if (!failed) printf("code copy tests ok\n");
    return failed;
}
