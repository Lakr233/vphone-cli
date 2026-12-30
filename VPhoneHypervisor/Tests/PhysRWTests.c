/* Unit tests for opt-in physical memory read/write & kernel info HVC #0 (vphone_hv_phyrw.c).
 * Uses fake vCPU / VM-map hooks so it runs without the hypervisor entitlement or a guest. */
#define _DARWIN_C_SOURCE
#include "../vphone_hv_main_internal.h"
#include "../vphone_hv_snap.h"
#include "../../VPhoneGuestComponents/libvmapplephyrw/include/vmapplephyrw/vmapplephyrw_host.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static const uint64_t k_dram_base = VPHONE_DRAM_BASE;
static const uint64_t k_dram_size = 4ULL * 1024ULL * 1024ULL;
static const uint64_t k_tt1 = VPHONE_DRAM_BASE + 0x4000ULL;
static const uint64_t k_state_pa0 = VPHONE_DRAM_BASE + 0x20000ULL;
static const uint64_t k_state_pa1 = VPHONE_DRAM_BASE + 0x28000ULL;
static const uint64_t k_code_pa = VPHONE_DRAM_BASE + 0x30000ULL;
static const uint64_t k_scratch_pa = VPHONE_DRAM_BASE + 0x40000ULL;
static const uint64_t k_kc_live_pa = VPHONE_DRAM_BASE + 0x50000ULL;
static const uint64_t k_kern_live_pa = VPHONE_DRAM_BASE + 0x54000ULL;
static const uint64_t k_page_va = 0xfffffe1000000000ULL;
/* Place st_va so x0/x1 (+0x08/+0x10) sit on page 0 and x2/x3 (+0x18/+0x20) + pc (+0x108) sit on page 1. */
static const uint64_t k_state_va = 0xfffffe1000003fe8ULL;
static const uint64_t k_slide = 0x12340000ULL;
static const uint64_t k_hook_va = 0xfffffe0008000000ULL;
static const uint64_t k_sign_va = 0xfffffe0008100000ULL;
static const uint64_t k_ret_va = 0xfffffe0008100040ULL;
static const uint64_t k_fallback_va = 0xfffffe0008200000ULL;
static const uint64_t k_unslid_kc_va = 0xfffffe0007004000ULL;
static const uint64_t k_unslid_kern_va = 0xfffffe0007008000ULL;
static const uint64_t k_tcr_16k = (1ULL << 30) | (17ULL << 16) | (2ULL << 14) | 17ULL;
static const uint64_t k_mair_val = 0x0044ff00ULL;

/* ==================== Fake Hypervisor Hooks ==================== */

static uint64_t g_regs[64], g_sys_regs[65536];

hv_return_t hv_vcpu_get_reg(hv_vcpu_t vcpu, hv_reg_t reg, uint64_t *value) {
    (void)vcpu;
    *value = g_regs[(uint32_t)reg & 63U];
    return HV_SUCCESS;
}

hv_return_t hv_vcpu_set_reg(hv_vcpu_t vcpu, hv_reg_t reg, uint64_t value) {
    (void)vcpu;
    g_regs[(uint32_t)reg & 63U] = value;
    return HV_SUCCESS;
}

hv_return_t hv_vcpu_get_sys_reg(hv_vcpu_t vcpu, hv_sys_reg_t reg, uint64_t *value) {
    (void)vcpu;
    *value = g_sys_regs[(uint16_t)reg];
    return HV_SUCCESS;
}

hv_return_t hv_vcpu_set_sys_reg(hv_vcpu_t vcpu, hv_sys_reg_t reg, uint64_t value) {
    (void)vcpu;
    g_sys_regs[(uint16_t)reg] = value;
    return HV_SUCCESS;
}

hv_return_t hv_vm_map(void *addr, hv_ipa_t ipa, size_t size, hv_memory_flags_t flags) {
    (void)addr; (void)ipa; (void)size; (void)flags;
    return HV_SUCCESS;
}

hv_return_t hv_vm_unmap(hv_ipa_t ipa, size_t size) {
    (void)ipa; (void)size;
    return HV_SUCCESS;
}

/* ==================== Helpers ==================== */

static uint8_t *g_ram;
static uint8_t *g_rom;
static vphone_hv_vmm_ctx_t g_vctx;

static uint8_t *at(uint64_t pa) { return g_ram + (pa - k_dram_base); }
static uint64_t load64(uint64_t pa) { uint64_t v = 0; memcpy(&v, at(pa), 8); return v; }
static void store64(uint64_t pa, uint64_t v) { memcpy(at(pa), &v, 8); }
static void store32(uint64_t pa, uint32_t v) { memcpy(at(pa), &v, 4); }

static uint64_t state_pa(uint64_t off) {
    uint64_t va = k_state_va + off;
    if (va < k_page_va + VPHONE_PAGE_SZ) {
        return k_state_pa0 + (va - k_page_va);
    }
    return k_state_pa1 + (va - (k_page_va + VPHONE_PAGE_SZ));
}

static void map_tt1_page(uint64_t va, uint64_t pa) {
    uint64_t l1 = k_tt1;
    uint32_t i1 = (uint32_t)((va >> 36) & 0x7ffULL);
    uint64_t e1 = load64(l1 + (uint64_t)i1 * 8ULL);
    uint64_t l2 = 0ULL;
    static uint64_t next_pt_pa = VPHONE_DRAM_BASE + 0x8000ULL;
    if ((e1 & 3ULL) != 3ULL) {
        l2 = next_pt_pa;
        next_pt_pa += VPHONE_PAGE_SZ;
        store64(l1 + (uint64_t)i1 * 8ULL, l2 | 3ULL);
    } else {
        l2 = e1 & 0x0000ffffffffc000ULL;
    }
    uint32_t i2 = (uint32_t)((va >> 25) & 0x7ffULL);
    uint64_t e2 = load64(l2 + (uint64_t)i2 * 8ULL);
    uint64_t l3 = 0ULL;
    if ((e2 & 3ULL) != 3ULL) {
        l3 = next_pt_pa;
        next_pt_pa += VPHONE_PAGE_SZ;
        store64(l2 + (uint64_t)i2 * 8ULL, l3 | 3ULL);
    } else {
        l3 = e2 & 0x0000ffffffffc000ULL;
    }
    uint32_t i3 = (uint32_t)((va >> 14) & 0x7ffULL);
    store64(l3 + (uint64_t)i3 * 8ULL, (pa & 0x0000ffffffffc000ULL) | 3ULL);
}

static void el0_trap(uint32_t insn, uint64_t x0, uint64_t x1, uint64_t x2, uint64_t x3) {
    store32(k_code_pa, insn);
    store64(state_pa(0x08ULL), x0);
    store64(state_pa(0x10ULL), x1);
    store64(state_pa(0x18ULL), x2);
    store64(state_pa(0x20ULL), x3);
    store64(state_pa(0x108ULL), k_code_pa);
    g_regs[HV_REG_X0 + 19] = k_state_va;
    g_regs[HV_REG_PC] = 0ULL;
    /* Guest EL0 instruction fetch uses physical address when SCTLR_EL1.M == 0;
     * toggle SCTLR temporarily only for EL0 code fetch when needed, or map k_code_pa via TTBR0. */
    assert(vphone_hv_handle_hvc(&g_vctx, vphone_hv_t_cpu->vcpu, 0x5058U, k_hook_va + k_slide + 4ULL));
}

static void el1_hvc0(uint64_t x0, uint64_t x1, uint64_t x2, uint64_t x3) {
    g_regs[HV_REG_X0 + 0] = x0;
    g_regs[HV_REG_X0 + 1] = x1;
    g_regs[HV_REG_X0 + 2] = x2;
    g_regs[HV_REG_X0 + 3] = x3;
    g_regs[HV_REG_PC] = 0xfffffe0010000004ULL;
    assert(vphone_hv_handle_hvc(&g_vctx, vphone_hv_t_cpu->vcpu, 0U, 0xfffffe0010000004ULL));
}

/* ==================== Synthetic Mach-O Builder ==================== */

static void wr32_buf(uint8_t *b, size_t off, uint32_t v) { memcpy(b + off, &v, 4); }
static void wr64_buf(uint8_t *b, size_t off, uint64_t v) { memcpy(b + off, &v, 8); }

static void build_test_fileset_kc(uint8_t *buf, size_t sz, const uint8_t outer_uuid[16], const uint8_t inner_uuid[16]) {
    memset(buf, 0, sz);
    /* Outer MH_FILESET at offset 0: LC_SEGMENT_64(__TEXT), LC_UUID, LC_FILESET_ENTRY(com.apple.kernel) */
    wr32_buf(buf, 0, 0xfeedfacfu);
    wr32_buf(buf, 4, 0x0100000cu); /* ARM64 */
    wr32_buf(buf, 12, 12U);        /* MH_FILESET */
    wr32_buf(buf, 16, 3U);         /* ncmds */
    uint32_t seg_sz = 72U, uuid_sz = 24U, fse_sz = 56U;
    wr32_buf(buf, 20, seg_sz + uuid_sz + fse_sz);

    size_t o = 32U;
    /* LC_SEGMENT_64 __TEXT */
    wr32_buf(buf, o + 0, 0x19U);
    wr32_buf(buf, o + 4, seg_sz);
    memcpy(buf + o + 8, "__TEXT", 7);
    wr64_buf(buf, o + 24, k_unslid_kc_va);
    wr64_buf(buf, o + 40, 0ULL);
    o += seg_sz;

    /* LC_UUID (outer) */
    wr32_buf(buf, o + 0, 0x1bU);
    wr32_buf(buf, o + 4, uuid_sz);
    memcpy(buf + o + 8, outer_uuid, 16);
    o += uuid_sz;

    /* LC_FILESET_ENTRY com.apple.kernel -> fileoff 0x4000 */
    wr32_buf(buf, o + 0, 0x80000035U);
    wr32_buf(buf, o + 4, fse_sz);
    wr64_buf(buf, o + 8, k_unslid_kern_va);
    wr64_buf(buf, o + 16, 0x4000ULL);
    wr32_buf(buf, o + 24, 32U);
    memcpy(buf + o + 32, "com.apple.kernel", 17);

    /* Inner MH_EXECUTE at fileoff 0x4000 */
    size_t in = 0x4000U;
    wr32_buf(buf, in + 0, 0xfeedfacfu);
    wr32_buf(buf, in + 4, 0x0100000cu);
    wr32_buf(buf, in + 12, 2U); /* MH_EXECUTE */
    wr32_buf(buf, in + 16, 2U);
    wr32_buf(buf, in + 20, seg_sz + uuid_sz);
    size_t io = in + 32U;
    wr32_buf(buf, io + 0, 0x19U);
    wr32_buf(buf, io + 4, seg_sz);
    memcpy(buf + io + 8, "__TEXT", 7);
    wr64_buf(buf, io + 24, k_unslid_kern_va);
    wr64_buf(buf, io + 40, 0x4000ULL);
    io += seg_sz;
    wr32_buf(buf, io + 0, 0x1bU);
    wr32_buf(buf, io + 4, uuid_sz);
    memcpy(buf + io + 8, inner_uuid, 16);
}

/* ==================== Test Suites ==================== */

static void test_disabled_behavior(void) {
    vphone_hv_g_phys_rw = false;

    /* EL0 HVC #0 with phyrw fn must fall back to kernel triage (SIGILL) when disabled. */
    el0_trap(0xd4000002U, VMAPPLEPHYRW_HOST_PHYS_READ, 0ULL, 0ULL, 0ULL);
    assert(g_regs[HV_REG_PC] == k_fallback_va + k_slide);
    assert(load64(state_pa(0x108ULL)) == k_code_pa);

    el0_trap(0xd4000002U, VMAPPLEPHYRW_HOST_PHYS_INFO, VMAPPLEPHYRW_HOST_INFO_ABI_VERSION, 0ULL, 0ULL);
    assert(g_regs[HV_REG_PC] == k_fallback_va + k_slide);
    assert(load64(state_pa(0x108ULL)) == k_code_pa);

    /* EL1 HVC #0 with phyrw fn returns VMAPPLEPHYRW_HOST_UNSUPPORTED (-1). */
    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_READ, 0ULL, 0ULL, 0ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_UNSUPPORTED);

    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_WRITE, k_scratch_pa, 8ULL, 0x1122ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_UNSUPPORTED);

    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_INFO, VMAPPLEPHYRW_HOST_INFO_ABI_VERSION, 0ULL, 0ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_UNSUPPORTED);
}

static void test_el0_non_phyrw_passes_to_triage(void) {
    vphone_hv_g_phys_rw = true;
    /* HVC #0 with unknown X0 must not be intercepted -> SIGILL fallback. */
    el0_trap(0xd4000002U, 0x12345678ULL, k_scratch_pa, 8ULL, 0ULL);
    assert(g_regs[HV_REG_PC] == k_fallback_va + k_slide);
    assert(load64(state_pa(0x108ULL)) == k_code_pa);
}

static void test_probe_and_validation(void) {
    vphone_hv_g_phys_rw = true;

    /* Probe convention: pa=0, size=0 -> BAD_ACCESS (-3) */
    el0_trap(0xd4000002U, VMAPPLEPHYRW_HOST_PHYS_READ, 0ULL, 0ULL, 0ULL);
    assert(g_regs[HV_REG_PC] == k_sign_va + k_slide);
    assert(load64(state_pa(0x108ULL)) == k_code_pa + 4ULL);
    assert((int64_t)load64(state_pa(0x08ULL)) == VMAPPLEPHYRW_HOST_BAD_ACCESS);

    /* Invalid widths */
    const uint64_t bad_sizes[] = {0ULL, 3ULL, 5ULL, 6ULL, 7ULL, 16ULL};
    for (size_t i = 0; i < sizeof(bad_sizes) / sizeof(bad_sizes[0]); i++) {
        el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_READ, k_scratch_pa, bad_sizes[i], 0ULL);
        assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_BAD_ACCESS);
    }

    /* Unaligned addresses */
    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_READ, k_scratch_pa + 1ULL, 2ULL, 0ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_BAD_ACCESS);
    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_READ, k_scratch_pa + 2ULL, 4ULL, 0ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_BAD_ACCESS);
    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_WRITE, k_scratch_pa + 4ULL, 8ULL, 0xaaULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_BAD_ACCESS);
}

static void test_ram_rom_mmio_access(void) {
    vphone_hv_g_phys_rw = true;

    /* EL0 write 8B across split saved-state pages, then read back 1/2/4/8B. */
    const uint64_t pattern = 0x1122334455667788ULL;
    el0_trap(0xd4000002U, VMAPPLEPHYRW_HOST_PHYS_WRITE, k_scratch_pa, 8ULL, pattern);
    assert(g_regs[HV_REG_PC] == k_sign_va + k_slide);
    assert((int64_t)load64(state_pa(0x08ULL)) == VMAPPLEPHYRW_HOST_DONE);
    assert(load64(k_scratch_pa) == pattern);

    /* Read 8B, 4B, 2B, 1B via EL0 with pre-polluted X1 to verify zero-extension. */
    el0_trap(0xd4000002U, VMAPPLEPHYRW_HOST_PHYS_READ, k_scratch_pa, 8ULL, 0ULL);
    assert((int64_t)load64(state_pa(0x08ULL)) == VMAPPLEPHYRW_HOST_DONE);
    assert(load64(state_pa(0x10ULL)) == pattern);

    el0_trap(0xd4000002U, VMAPPLEPHYRW_HOST_PHYS_READ, k_scratch_pa, 4ULL, 0ULL);
    assert((int64_t)load64(state_pa(0x08ULL)) == VMAPPLEPHYRW_HOST_DONE);
    assert(load64(state_pa(0x10ULL)) == 0x55667788ULL);

    el0_trap(0xd4000002U, VMAPPLEPHYRW_HOST_PHYS_READ, k_scratch_pa + 2ULL, 2ULL, 0ULL);
    assert((int64_t)load64(state_pa(0x08ULL)) == VMAPPLEPHYRW_HOST_DONE);
    assert(load64(state_pa(0x10ULL)) == 0x5566ULL);

    el0_trap(0xd4000002U, VMAPPLEPHYRW_HOST_PHYS_READ, k_scratch_pa + 7ULL, 1ULL, 0ULL);
    assert((int64_t)load64(state_pa(0x08ULL)) == VMAPPLEPHYRW_HOST_DONE);
    assert(load64(state_pa(0x10ULL)) == 0x11ULL);

    /* EL1 sub-word write preserves neighboring bytes. */
    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_WRITE, k_scratch_pa + 2ULL, 2ULL, 0xdeadbeefcafeULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_DONE);
    assert(load64(k_scratch_pa) == 0x11223344cafe7788ULL);

    /* ROM: read succeeds, write returns NOTHING (-4) without modifying ROM. */
    uint32_t rom_magic = 0xfeedfaceU;
    memcpy(g_rom + 0x100U, &rom_magic, 4);
    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_READ, VPHONE_ROM_BASE + 0x100ULL, 4ULL, 0ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_DONE);
    assert(g_regs[HV_REG_X0 + 1] == 0xfeedfaceULL);

    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_WRITE, VPHONE_ROM_BASE + 0x100ULL, 4ULL, 0x12345678ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_NOTHING);
    uint32_t rom_after = 0;
    memcpy(&rom_after, g_rom + 0x100U, 4);
    assert(rom_after == rom_magic);

    /* MMIO: mounted PL011 UART0 ID register reads 0x11. */
    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_READ, VPHONE_UART0_BASE + 0xfe0ULL, 4ULL, 0ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_DONE);
    assert(g_regs[HV_REG_X0 + 1] == 0x11ULL);

    /* MMIO: bmeas_buf (0x600000) write + read round-trip. */
    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_WRITE, 0x600008ULL, 8ULL, 0xaabbccddeeff0011ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_DONE);
    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_READ, 0x600008ULL, 8ULL, 0ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_DONE);
    assert(g_regs[HV_REG_X0 + 1] == 0xaabbccddeeff0011ULL);

    /* Unmapped physical addresses return NOTHING (-4), never 0. */
    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_READ, 0x1000ULL, 8ULL, 0ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_NOTHING);
    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_WRITE, 0x1000ULL, 8ULL, 0ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_NOTHING);
    /* Unmounted SEP mailbox returns NOTHING (-4). */
    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_READ, VPHONE_SEP_MBOX_BASE, 4ULL, 0ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_NOTHING);
}

static void test_macho_extract_and_all_info_keys(void) {
    vphone_hv_g_phys_rw = true;
    const uint8_t outer_uuid[16] = {0x01,0x02,0x03,0x04,0x05,0x06,0x07,0x08,0x09,0x0a,0x0b,0x0c,0x0d,0x0e,0x0f,0x10};
    const uint8_t inner_uuid[16] = {0xa1,0xb2,0xc3,0xd4,0xe5,0xf6,0x11,0x22,0x33,0x44,0x55,0x66,0x77,0x88,0x99,0xaa};

    uint8_t *kc = calloc(1U, 0x8000U);
    assert(kc != NULL);
    build_test_fileset_kc(kc, 0x8000U, outer_uuid, inner_uuid);

    vphone_macho_layout_t km = {0};
    km.ro_off = 0ULL;
    km.ro_sz = 0x8000ULL;
    km.virt_base = k_unslid_kc_va;
    const uint64_t boot_kc_ro = VPHONE_DRAM_BASE + 0x100000ULL;
    vphone_hv_phyrw_extract_kernel_info(kc, 0x8000U, &km, boot_kc_ro, 0, 0, 0, 0, 0, &vphone_hv_g_kernel_info);
    free(kc);

    assert(vphone_hv_g_kernel_info.unslid_kc_base == k_unslid_kc_va);
    assert(vphone_hv_g_kernel_info.unslid_kernel_base == k_unslid_kern_va);
    assert(vphone_hv_g_kernel_info.boot_kc_pa == boot_kc_ro);
    assert(vphone_hv_g_kernel_info.boot_kernel_pa == boot_kc_ro + 0x4000ULL);
    assert(vphone_hv_g_kernel_info.has_uuid);
    assert(memcmp(vphone_hv_g_kernel_info.kernel_uuid, inner_uuid, 16) == 0);

    /* Map slid kc_base & kernel_base in TTBR1 so live translation wins over boot PA fallback. */
    map_tt1_page(k_unslid_kc_va + k_slide, k_kc_live_pa);
    map_tt1_page(k_unslid_kern_va + k_slide, k_kern_live_pa);

    /* Test all 14 keys via EL0 (MMU enabled for TTBR1 live walk; map k_code_pa in TTBR0 too). */
    g_sys_regs[(uint16_t)HV_SYS_REG_SCTLR_EL1] = 1ULL;
    g_sys_regs[(uint16_t)HV_SYS_REG_TCR_EL1] = k_tcr_16k;
    g_sys_regs[(uint16_t)HV_SYS_REG_MAIR_EL1] = k_mair_val;
    /* Set up identity-like TTBR0 for k_code_pa so el0_ec0 can fetch the HVC #0 word with MMU=1. */
    const uint64_t tt0 = VPHONE_DRAM_BASE + 0x60000ULL;
    store64(tt0 + ((k_code_pa >> 36) & 0x7ffULL) * 8ULL, (tt0 + 0x4000ULL) | 3ULL);
    store64(tt0 + 0x4000ULL + ((k_code_pa >> 25) & 0x7ffULL) * 8ULL, (tt0 + 0x8000ULL) | 3ULL);
    store64(tt0 + 0x8000ULL + ((k_code_pa >> 14) & 0x7ffULL) * 8ULL, k_code_pa | 3ULL);
    vphone_hv_t_cpu->gxf.guest_ttbr0_el1 = tt0;

    uint64_t uuid_lo = 0, uuid_hi = 0;
    memcpy(&uuid_lo, inner_uuid, 8);
    memcpy(&uuid_hi, inner_uuid + 8, 8);

    const uint64_t expect[14] = {
        VMAPPLEPHYRW_INFO_ABI_VERSION,
        16384ULL,
        k_slide,
        k_unslid_kern_va + k_slide,
        k_unslid_kc_va + k_slide,
        k_kern_live_pa,
        k_kc_live_pa,
        k_tt1,
        k_tcr_16k,
        k_mair_val,
        uuid_lo,
        uuid_hi,
        k_dram_base,
        k_dram_size,
    };

    for (uint64_t k = 0; k < 14ULL; k++) {
        el0_trap(0xd4000002U, VMAPPLEPHYRW_HOST_PHYS_INFO, k, 0ULL, 0ULL);
        assert(g_regs[HV_REG_PC] == k_sign_va + k_slide);
        assert((int64_t)load64(state_pa(0x08ULL)) == VMAPPLEPHYRW_HOST_DONE);
        assert(load64(state_pa(0x10ULL)) == expect[k]);
    }

    /* Unknown info keys return BAD_ACCESS (-3). */
    el0_trap(0xd4000002U, VMAPPLEPHYRW_HOST_PHYS_INFO, 14ULL, 0ULL, 0ULL);
    assert((int64_t)load64(state_pa(0x08ULL)) == VMAPPLEPHYRW_HOST_BAD_ACCESS);
    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_INFO, 0xdeadbeefULL, 0ULL, 0ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_BAD_ACCESS);

    /* EL1 sees cached slide from earlier EL0 trap, and falls back to boot PA when MMU is off. */
    g_sys_regs[(uint16_t)HV_SYS_REG_SCTLR_EL1] = 0ULL;
    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_INFO, VMAPPLEPHYRW_HOST_INFO_KERNEL_SLIDE, 0ULL, 0ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_DONE);
    assert(g_regs[HV_REG_X0 + 1] == k_slide);

    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_INFO, VMAPPLEPHYRW_HOST_INFO_KERNEL_PA, 0ULL, 0ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_DONE);
    assert(g_regs[HV_REG_X0 + 1] == boot_kc_ro + 0x4000ULL);

    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_INFO, VMAPPLEPHYRW_HOST_INFO_KC_PA, 0ULL, 0ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_DONE);
    assert(g_regs[HV_REG_X0 + 1] == boot_kc_ro);
}

static void test_shadow_invalidation_on_pt_write(void) {
    vphone_hv_g_phys_rw = true;
    vphone_shadow_reset_globals();
    vphone_hv_mmu_reset();

    vphone_shadow_t *sh = vphone_shadow_create(g_ram, k_dram_base, k_dram_size, k_dram_base + 0x100000000ULL);
    assert(sh != NULL);
    vphone_hv_t_cpu->shadow = sh;

    /* Build a guest L1 -> L2 -> L3 user page table in DRAM and sync it into shadow. */
    const uint64_t gl1 = VPHONE_DRAM_BASE + 0x180000ULL;
    const uint64_t gl2 = VPHONE_DRAM_BASE + 0x184000ULL;
    const uint64_t gl3 = VPHONE_DRAM_BASE + 0x188000ULL;
    const uint64_t target_page = VPHONE_DRAM_BASE + 0x18c000ULL;
    store64(gl1 + 0ULL, gl2 | 3ULL);
    store64(gl2 + 0ULL, gl3 | 3ULL);
    store64(gl3 + 0ULL, target_page | 0x403ULL);

    bool tlbi = false;
    uint64_t sroot = vphone_shadow_sync_full(sh, gl1, 0ULL, 0ULL, &tlbi);
    assert(sroot != 0ULL);
    vphone_hv_t_cpu->gxf.active_shadow_guest_l1 = gl1;
    vphone_hv_t_cpu->gxf.active_shadow_root_pa = sroot;

    uint64_t ep_before = atomic_load(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(gl1)]);
    uint64_t val = (target_page + VPHONE_PAGE_SZ) | 0x403ULL;
    uint8_t tlbi_k = TLBI_NONE;
    uint64_t tlbi_va = 0ULL;
    int32_t rc = vphone_hv_phyrw_access(&g_vctx, 0U, true, gl3, 8ULL, &val, 0ULL, &tlbi_k, &tlbi_va);
    assert(rc == VMAPPLEPHYRW_HOST_DONE);
    assert(load64(gl3) == val);
    assert(tlbi_k != TLBI_NONE);
    assert(atomic_load(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(gl1)]) > ep_before);

    vphone_hv_t_cpu->shadow = NULL;
    vphone_shadow_destroy(sh);
}

static void test_snapshot_kernel_info_roundtrip(void) {
    char tmpl[] = "/tmp/vphone-phyrw-snap.XXXXXX";
    char *dir = mkdtemp(tmpl);
    assert(dir != NULL);

    /* Backward compatibility: missing kernel_info.bin succeeds with 0. */
    assert(vphone_hv_phyrw_load_snapshot(dir) == 0);

    /* Populate metadata + slide, save, wipe globals, reload, and verify all fields. */
    const uint8_t uuid[16] = {0xde,0xad,0xbe,0xef,0x01,0x23,0x45,0x67,0x89,0xab,0xcd,0xef,0x10,0x20,0x30,0x40};
    memset(&vphone_hv_g_kernel_info, 0, sizeof(vphone_hv_g_kernel_info));
    vphone_hv_g_kernel_info.unslid_kernel_base = k_unslid_kern_va;
    vphone_hv_g_kernel_info.unslid_kc_base = k_unslid_kc_va;
    vphone_hv_g_kernel_info.boot_kernel_pa = k_kern_live_pa;
    vphone_hv_g_kernel_info.boot_kc_pa = k_kc_live_pa;
    memcpy(vphone_hv_g_kernel_info.kernel_uuid, uuid, 16);
    vphone_hv_g_kernel_info.has_uuid = true;
    vphone_hv_phyrw_observe_slide(k_slide);

    assert(vphone_hv_phyrw_save_snapshot(dir) == 0);

    /* Verify snapshot directory validator accepts ap.bin + kernel_info.bin. */
    char ap_path[256];
    snprintf(ap_path, sizeof(ap_path), "%s/ap.bin", dir);
    uint64_t magic = VPHONE_SNAP_MAGIC;
    assert(vphone_snap_write_file_0600(ap_path, &magic, sizeof(magic)) == 0);
    assert(vphone_snap_is_snapshot_dir(dir) == 1);

    memset(&vphone_hv_g_kernel_info, 0, sizeof(vphone_hv_g_kernel_info));
    atomic_store(&vphone_hv_g_observed_kernel_slide, 0ULL);
    atomic_store(&vphone_hv_g_has_observed_kernel_slide, false);

    assert(vphone_hv_phyrw_load_snapshot(dir) == 0);
    assert(vphone_hv_g_kernel_info.unslid_kernel_base == k_unslid_kern_va);
    assert(vphone_hv_g_kernel_info.unslid_kc_base == k_unslid_kc_va);
    assert(vphone_hv_g_kernel_info.boot_kernel_pa == k_kern_live_pa);
    assert(vphone_hv_g_kernel_info.boot_kc_pa == k_kc_live_pa);
    assert(vphone_hv_g_kernel_info.has_uuid);
    assert(memcmp(vphone_hv_g_kernel_info.kernel_uuid, uuid, 16) == 0);
    assert(atomic_load(&vphone_hv_g_has_observed_kernel_slide));
    assert(atomic_load(&vphone_hv_g_observed_kernel_slide) == k_slide);

    /* Verify EL1 PHYS_INFO works immediately after snapshot restore. */
    vphone_hv_g_phys_rw = true;
    el1_hvc0(VMAPPLEPHYRW_HOST_PHYS_INFO, VMAPPLEPHYRW_HOST_INFO_KERNEL_BASE, 0ULL, 0ULL);
    assert((int64_t)g_regs[HV_REG_X0 + 0] == VMAPPLEPHYRW_HOST_DONE);
    assert(g_regs[HV_REG_X0 + 1] == k_unslid_kern_va + k_slide);

    assert(vphone_snap_remove_tree(dir) == 0);
}

int main(void) {
    vphone_hv_reset_globals();
    g_ram = calloc(1U, (size_t)k_dram_size);
    g_rom = calloc(1U, (size_t)VPHONE_ROM_SIZE);
    assert(g_ram != NULL && g_rom != NULL);
    vphone_hv_g_ram = g_ram;
    vphone_hv_g_rom = g_rom;
    vphone_hv_g_dram_base = k_dram_base;
    vphone_hv_g_dram_size = k_dram_size;
    vphone_hv_g_smp_cpus = 1U;

    g_sys_regs[(uint16_t)HV_SYS_REG_TTBR1_EL1] = k_tt1;
    g_sys_regs[(uint16_t)HV_SYS_REG_SCTLR_EL1] = 0ULL;
    map_tt1_page(k_page_va, k_state_pa0);
    map_tt1_page(k_page_va + VPHONE_PAGE_SZ, k_state_pa1);

    g_vctx.hooks.el0_ec0_hook_va = k_hook_va;
    g_vctx.hooks.ml_sign_state_va = k_sign_va;
    g_vctx.hooks.el0_ec0_ret_va = k_ret_va;
    g_vctx.el0_ec0_fallback_va = k_fallback_va;
    vphone_hv_t_cpu = &vphone_hv_g_cpu_ctxs[0];
    vphone_hv_t_cpu->cpu_id = 0U;
    vphone_hv_t_cpu->vcpu = 1U;

    test_disabled_behavior();
    test_el0_non_phyrw_passes_to_triage();
    test_probe_and_validation();
    test_ram_rom_mmio_access();
    test_macho_extract_and_all_info_keys();
    test_shadow_invalidation_on_pt_write();
    test_snapshot_kernel_info_roundtrip();

    vphone_hv_t_cpu = NULL;
    vphone_hv_g_ram = NULL;
    vphone_hv_g_rom = NULL;
    free(g_ram);
    free(g_rom);
    printf("PhysRWTests: all tests passed\n");
    return 0;
}
