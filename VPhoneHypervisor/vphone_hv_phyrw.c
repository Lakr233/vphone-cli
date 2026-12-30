#define _DARWIN_C_SOURCE
#include "vphone_hv_main_internal.h"
#include "vphone_hv_snap.h"
#include "../VPhoneGuestComponents/libvmapplephyrw/include/vmapplephyrw/vmapplephyrw_host.h"

#include <errno.h>
#include <fcntl.h>
#include <libkern/OSCacheControl.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static inline uint32_t phyrw_rd32(const uint8_t *p) {
    uint32_t v = 0U;
    memcpy(&v, p, sizeof(v));
    return v;
}

static inline uint64_t phyrw_rd64(const uint8_t *p) {
    uint64_t v = 0ULL;
    memcpy(&v, p, sizeof(v));
    return v;
}

static inline uint64_t phyrw_ram_rd64(uint64_t pa) {
    const uint8_t *p = vphone_hv_gpa_to_host_const(pa, 8ULL);
    if (!p) return 0ULL;
    return phyrw_rd64(p);
}

static inline void phyrw_ram_wr64(uint64_t pa, uint64_t v) {
    uint8_t *p = vphone_hv_gpa_to_host(pa, 8ULL);
    if (p) memcpy(p, &v, sizeof(v));
}

bool vphone_hv_phyrw_is_fn(uint64_t fn) {
    return fn == VMAPPLEPHYRW_HOST_PHYS_READ ||
           fn == VMAPPLEPHYRW_HOST_PHYS_WRITE ||
           fn == VMAPPLEPHYRW_HOST_PHYS_INFO;
}

void vphone_hv_phyrw_observe_slide(uint64_t slide) {
    atomic_store_explicit(&vphone_hv_g_observed_kernel_slide, slide, memory_order_relaxed);
    atomic_store_explicit(&vphone_hv_g_has_observed_kernel_slide, true, memory_order_release);
}

/* ==================== Mach-O Kernel Metadata Extraction ==================== */

static bool scan_macho_header(const uint8_t *bytes, size_t size, size_t base_off,
                              uint64_t *out_text_va, uint64_t *out_text_fileoff, bool *out_has_text,
                              uint8_t out_uuid[16], bool *out_has_uuid,
                              uint64_t *out_kernel_va, uint64_t *out_kernel_fileoff, bool *out_has_kernel) {
    static const uint32_t kMachoMagic = 0xfeedfacfu;
    static const uint32_t kMachoArm64 = 0x0100000cu;
    static const size_t   kMachoHeader = 32U;
    static const uint32_t kMhFileset = 12U;
    static const uint32_t kLcSegment64 = 0x19U;
    static const uint32_t kLcUuid = 0x1bU;
    static const uint32_t kLcFilesetEntry = 0x80000035U;
    static const uint32_t kSegmentCmdSize = 72U;
    static const uint32_t kFilesetEntryCmdSize = 32U;
    static const char     kKernelBundleId[] = "com.apple.kernel";

    if (!bytes || base_off > size || size - base_off < kMachoHeader) return false;
    const uint8_t *hdr = bytes + base_off;
    if (phyrw_rd32(hdr) != kMachoMagic || phyrw_rd32(hdr + 4) != kMachoArm64) return false;
    uint32_t filetype = phyrw_rd32(hdr + 12);
    uint32_t ncmds = phyrw_rd32(hdr + 16);
    uint32_t left = phyrw_rd32(hdr + 20);
    if (left > size - base_off - kMachoHeader) return false;

    size_t at = base_off + kMachoHeader;
    for (uint32_t i = 0; i < ncmds && left >= 8U; i++) {
        const uint8_t *p = bytes + at;
        uint32_t cmd = phyrw_rd32(p);
        uint32_t len = phyrw_rd32(p + 4);
        if (len < 8U || (len & 3U) != 0U || len > left) break;

        if (cmd == kLcSegment64 && len >= kSegmentCmdSize) {
            if (out_has_text && !*out_has_text && memcmp(p + 8, "__TEXT\0", 7) == 0) {
                if (out_text_va) *out_text_va = phyrw_rd64(p + 24);
                if (out_text_fileoff) *out_text_fileoff = phyrw_rd64(p + 40);
                *out_has_text = true;
            }
        } else if (cmd == kLcUuid && len >= 24U) {
            if (out_has_uuid && !*out_has_uuid) {
                if (out_uuid) memcpy(out_uuid, p + 8, 16);
                *out_has_uuid = true;
            }
        } else if (cmd == kLcFilesetEntry && filetype == kMhFileset &&
                   len >= kFilesetEntryCmdSize && out_has_kernel && !*out_has_kernel) {
            uint32_t name_off = phyrw_rd32(p + 24);
            if (name_off < len) {
                const char *id = (const char *)(p + name_off);
                size_t avail = (size_t)(len - name_off);
                size_t id_len = strnlen(id, avail);
                if (id_len == sizeof(kKernelBundleId) - 1U &&
                    memcmp(id, kKernelBundleId, id_len) == 0) {
                    if (out_kernel_va) *out_kernel_va = phyrw_rd64(p + 8);
                    if (out_kernel_fileoff) *out_kernel_fileoff = phyrw_rd64(p + 16);
                    *out_has_kernel = true;
                }
            }
        }
        at += len;
        left -= len;
    }
    return true;
}

static uint64_t layout_pa_for_fileoff(const vphone_macho_layout_t *km,
                                      uint64_t kc_ro, uint64_t kc_rx, uint64_t kc_bx,
                                      uint64_t kc_rs, uint64_t kc_rw, uint64_t kc_le,
                                      uint64_t fileoff) {
    if (!km) return 0ULL;
    const struct { uint64_t pa, off, sz; } segs[] = {
        { kc_ro, km->ro_off, km->ro_sz },
        { kc_rs, km->rs_off, km->rs_sz },
        { kc_rx, km->rx_off, km->rx_sz },
        { kc_bx, km->bx_off, km->bx_sz },
        { kc_rw, km->rw_off, km->rw_sz },
        { kc_le, km->le_off, km->le_sz },
    };
    for (size_t i = 0; i < sizeof(segs) / sizeof(segs[0]); i++) {
        if (segs[i].pa != 0ULL && segs[i].sz != 0ULL &&
            fileoff >= segs[i].off && (fileoff - segs[i].off) < segs[i].sz) {
            return segs[i].pa + (fileoff - segs[i].off);
        }
    }
    return 0ULL;
}

void vphone_hv_phyrw_extract_kernel_info(const uint8_t *kc_raw, size_t kc_sz,
                                         const vphone_macho_layout_t *km,
                                         uint64_t kc_ro, uint64_t kc_rx, uint64_t kc_bx,
                                         uint64_t kc_rs, uint64_t kc_rw, uint64_t kc_le,
                                         vphone_hv_kernel_info_t *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if (!kc_raw || kc_sz < 32U) return;

    uint64_t kc_va = 0ULL, kc_fileoff = 0ULL;
    uint64_t entry_va = 0ULL, entry_fileoff = 0ULL;
    uint8_t outer_uuid[16] = {0};
    bool has_kc_text = false, has_outer_uuid = false, has_kernel_entry = false;

    (void)scan_macho_header(kc_raw, kc_sz, 0U, &kc_va, &kc_fileoff, &has_kc_text,
                            outer_uuid, &has_outer_uuid,
                            &entry_va, &entry_fileoff, &has_kernel_entry);

    out->unslid_kc_base = has_kc_text ? kc_va : (km ? km->virt_base : 0ULL);
    uint64_t outer_off = has_kc_text ? kc_fileoff : 0ULL;
    uint64_t kernel_off = outer_off;

    if (has_kernel_entry) {
        uint64_t inner_va = 0ULL, inner_fileoff = 0ULL;
        uint8_t inner_uuid[16] = {0};
        bool has_inner_text = false, has_inner_uuid = false;
        if (entry_fileoff <= kc_sz) {
            (void)scan_macho_header(kc_raw, kc_sz, (size_t)entry_fileoff,
                                    &inner_va, &inner_fileoff, &has_inner_text,
                                    inner_uuid, &has_inner_uuid,
                                    NULL, NULL, NULL);
        }
        out->unslid_kernel_base = has_inner_text ? inner_va : entry_va;
        kernel_off = entry_fileoff;
        if (has_inner_uuid) {
            memcpy(out->kernel_uuid, inner_uuid, sizeof(out->kernel_uuid));
            out->has_uuid = true;
        } else if (has_outer_uuid) {
            memcpy(out->kernel_uuid, outer_uuid, sizeof(out->kernel_uuid));
            out->has_uuid = true;
        }
    } else {
        out->unslid_kernel_base = out->unslid_kc_base;
        if (has_outer_uuid) {
            memcpy(out->kernel_uuid, outer_uuid, sizeof(out->kernel_uuid));
            out->has_uuid = true;
        }
    }

    out->boot_kc_pa = layout_pa_for_fileoff(km, kc_ro, kc_rx, kc_bx, kc_rs, kc_rw, kc_le, outer_off);
    out->boot_kernel_pa = layout_pa_for_fileoff(km, kc_ro, kc_rx, kc_bx, kc_rs, kc_rw, kc_le, kernel_off);
}

/* ==================== Physical Memory Read / Write ==================== */

static void notify_shadow_ram_write(uint32_t cpu_id, uint64_t ipa,
                                    uint8_t *out_tlbi_k, uint64_t *out_tlbi_va) {
    vphone_hv_ap_cpu_t *cpu = vphone_hv_t_cpu;
    if (!cpu || !cpu->shadow) return;
    vphone_shadow_t *sh = cpu->shadow;
    uint64_t page_pa = ipa & ~(VPHONE_PAGE_SZ - 1ULL);
    uint64_t owner_l1 = 0ULL;
    uint32_t inv_flags = vphone_shadow_invalidate_pa(sh, page_pa, &owner_l1);
    bool inv_code = vphone_shadow_invalidate_code_copy_pa(sh, page_pa);
    if (inv_flags == 0U && !inv_code) return;

    uint8_t tlbi_k = TLBI_NONE;
    uint64_t tlbi_va = 0ULL;
    bool global_resync = inv_code ||
                         ((inv_flags & VPHONE_SHADOW_INV_SHARED) != 0U) ||
                         (((inv_flags & VPHONE_SHADOW_INV_L1) == 0U) && owner_l1 == 0ULL);
    if (global_resync) {
        vphone_shadow_bump_shared_l2_gen();
        vphone_shadow_bump_l3_dirty_gen();
        atomic_fetch_add_explicit(&vphone_hv_g_nested_full_seq, 1ULL, memory_order_release);
        vphone_hv_resync_active_roots_for_shootdown(sh, 0ULL, true, &tlbi_k, &tlbi_va);
        vphone_hv_kick_peer_cpus_for_l1(cpu_id, 0ULL, true);
    } else {
        uint64_t target_l1 = (inv_flags & VPHONE_SHADOW_INV_L1) ? page_pa : owner_l1;
        atomic_fetch_add_explicit(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(target_l1)], 1ULL, memory_order_release);
        vphone_hv_resync_active_roots_for_shootdown(sh, target_l1, false, &tlbi_k, &tlbi_va);
        vphone_hv_kick_peer_cpus_for_l1(cpu_id, target_l1, false);
    }
    uint8_t need_tlbi = (vphone_hv_g_smp_cpus > 1U) ? TLBI_ALL_IS : TLBI_ALL;
    vphone_hv_tlbi_merge(&tlbi_k, &tlbi_va, need_tlbi, 0ULL);
    if (out_tlbi_k && out_tlbi_va) {
        vphone_hv_tlbi_merge(out_tlbi_k, out_tlbi_va, tlbi_k, tlbi_va);
    }
}

int32_t vphone_hv_phyrw_access(const vphone_hv_vmm_ctx_t *vctx, uint32_t cpu_id, bool is_write,
                               uint64_t ipa, uint64_t size, uint64_t *value, uint64_t pc,
                               uint8_t *out_tlbi_k, uint64_t *out_tlbi_va) {
    if (!value) return VMAPPLEPHYRW_HOST_BAD_ACCESS;
    if ((size != 1ULL && size != 2ULL && size != 4ULL && size != 8ULL) ||
        (ipa & (size - 1ULL)) != 0ULL) {
        return VMAPPLEPHYRW_HOST_BAD_ACCESS;
    }
    uint32_t width = (uint32_t)size;

    /* 1. Guest DRAM: single fixed-width atomic load/store matching the ABI guarantee. */
    if (vphone_hv_valid_dram(ipa, width)) {
        uint8_t *host = vphone_hv_g_ram + (ipa - vphone_hv_g_dram_base);
        if (!is_write) {
            uint64_t v = 0ULL;
            switch (width) {
            case 1U: v = (uint64_t)__atomic_load_n((const uint8_t *)host, __ATOMIC_RELAXED); break;
            case 2U: v = (uint64_t)__atomic_load_n((const uint16_t *)(const void *)host, __ATOMIC_RELAXED); break;
            case 4U: v = (uint64_t)__atomic_load_n((const uint32_t *)(const void *)host, __ATOMIC_RELAXED); break;
            case 8U: v = __atomic_load_n((const uint64_t *)(const void *)host, __ATOMIC_RELAXED); break;
            default: return VMAPPLEPHYRW_HOST_BAD_ACCESS;
            }
            *value = v;
            return VMAPPLEPHYRW_HOST_DONE;
        }
        if (!vphone_hv_boot_ensure_ram_writable(ipa, width)) {
            return VMAPPLEPHYRW_HOST_NOTHING;
        }
        uint64_t v = *value;
        switch (width) {
        case 1U: __atomic_store_n((uint8_t *)host, (uint8_t)v, __ATOMIC_RELAXED); break;
        case 2U: __atomic_store_n((uint16_t *)(void *)host, (uint16_t)v, __ATOMIC_RELAXED); break;
        case 4U: __atomic_store_n((uint32_t *)(void *)host, (uint32_t)v, __ATOMIC_RELAXED); break;
        case 8U: __atomic_store_n((uint64_t *)(void *)host, v, __ATOMIC_RELAXED); break;
        default: return VMAPPLEPHYRW_HOST_BAD_ACCESS;
        }
        __asm__ volatile("dsb ish" ::: "memory");
        sys_icache_invalidate(host, width);
        notify_shadow_ram_write(cpu_id, ipa, out_tlbi_k, out_tlbi_va);
        return VMAPPLEPHYRW_HOST_DONE;
    }

    /* 2. Boot ROM (read-only) */
    if (vphone_hv_g_rom != NULL && ipa >= VPHONE_ROM_BASE &&
        width <= VPHONE_ROM_SIZE && (ipa - VPHONE_ROM_BASE) <= VPHONE_ROM_SIZE - width) {
        if (is_write) return VMAPPLEPHYRW_HOST_NOTHING;
        uint64_t v = 0ULL;
        memcpy(&v, vphone_hv_g_rom + (ipa - VPHONE_ROM_BASE), width);
        *value = v;
        return VMAPPLEPHYRW_HOST_DONE;
    }

    /* 3. Mounted MMIO device registers */
    if (is_write) {
        if (!vphone_hv_mmio_try_write(vctx, ipa, width, *value, pc, cpu_id)) {
            return VMAPPLEPHYRW_HOST_NOTHING;
        }
        return VMAPPLEPHYRW_HOST_DONE;
    }
    uint64_t v = 0ULL;
    if (!vphone_hv_mmio_try_read(vctx, ipa, width, &v)) {
        return VMAPPLEPHYRW_HOST_NOTHING;
    }
    if (width < 8U) {
        v &= (1ULL << (width * 8U)) - 1ULL;
    }
    *value = v;
    return VMAPPLEPHYRW_HOST_DONE;
}

/* ==================== Kernel Info Query ==================== */

static uint64_t page_size_from_tcr_tg1(uint64_t tcr_el1) {
    switch ((tcr_el1 >> 30) & 3ULL) {
    case 1ULL: return 16384ULL;
    case 2ULL: return 4096ULL;
    case 3ULL: return 65536ULL;
    default:   return VPHONE_PAGE_SZ;
    }
}

static bool translate_kernel_va_live(hv_vcpu_t vcpu, uint64_t va, uint64_t *out_pa) {
    uint64_t sctlr = 0ULL;
    if (hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &sctlr) != HV_SUCCESS || (sctlr & 1ULL) == 0ULL) {
        return false;
    }
    uint64_t tt1 = 0ULL, tcr = 0ULL;
    if (hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR1_EL1, &tt1) != HV_SUCCESS ||
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TCR_EL1, &tcr) != HV_SUCCESS) {
        return false;
    }
    uint64_t pa = vphone_hv_va_to_pa_tcr(tt1, tcr, va);
    if (pa == 0ULL) return false;
    *out_pa = pa;
    return true;
}

int32_t vphone_hv_phyrw_query_info(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu,
                                   bool have_slide, uint64_t live_slide,
                                   uint64_t key, uint64_t *out_val) {
    (void)vctx;
    if (!out_val) return VMAPPLEPHYRW_HOST_BAD_ACCESS;

    bool has_slide = false;
    uint64_t slide = 0ULL;
    if (have_slide) {
        vphone_hv_phyrw_observe_slide(live_slide);
        has_slide = true;
        slide = live_slide;
    } else if (atomic_load_explicit(&vphone_hv_g_has_observed_kernel_slide, memory_order_acquire)) {
        has_slide = true;
        slide = atomic_load_explicit(&vphone_hv_g_observed_kernel_slide, memory_order_relaxed);
    }

    const vphone_hv_kernel_info_t *ki = &vphone_hv_g_kernel_info;

    switch (key) {
    case VMAPPLEPHYRW_HOST_INFO_ABI_VERSION:
        *out_val = (uint64_t)VMAPPLEPHYRW_INFO_ABI_VERSION;
        return VMAPPLEPHYRW_HOST_DONE;

    case VMAPPLEPHYRW_HOST_INFO_PAGE_SIZE: {
        uint64_t tcr = 0ULL;
        if (hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TCR_EL1, &tcr) == HV_SUCCESS && tcr != 0ULL) {
            *out_val = page_size_from_tcr_tg1(tcr);
        } else {
            *out_val = VPHONE_PAGE_SZ;
        }
        return VMAPPLEPHYRW_HOST_DONE;
    }

    case VMAPPLEPHYRW_HOST_INFO_KERNEL_SLIDE:
        if (!has_slide) return VMAPPLEPHYRW_HOST_NOTHING;
        *out_val = slide;
        return VMAPPLEPHYRW_HOST_DONE;

    case VMAPPLEPHYRW_HOST_INFO_KERNEL_BASE:
        if (!has_slide || ki->unslid_kernel_base == 0ULL) return VMAPPLEPHYRW_HOST_NOTHING;
        *out_val = ki->unslid_kernel_base + slide;
        return VMAPPLEPHYRW_HOST_DONE;

    case VMAPPLEPHYRW_HOST_INFO_KC_BASE:
        if (!has_slide || ki->unslid_kc_base == 0ULL) return VMAPPLEPHYRW_HOST_NOTHING;
        *out_val = ki->unslid_kc_base + slide;
        return VMAPPLEPHYRW_HOST_DONE;

    case VMAPPLEPHYRW_HOST_INFO_KERNEL_PA: {
        uint64_t pa = 0ULL;
        if (has_slide && ki->unslid_kernel_base != 0ULL &&
            translate_kernel_va_live(vcpu, ki->unslid_kernel_base + slide, &pa)) {
            *out_val = pa;
            return VMAPPLEPHYRW_HOST_DONE;
        }
        if (ki->boot_kernel_pa != 0ULL) {
            *out_val = ki->boot_kernel_pa;
            return VMAPPLEPHYRW_HOST_DONE;
        }
        return VMAPPLEPHYRW_HOST_NOTHING;
    }

    case VMAPPLEPHYRW_HOST_INFO_KC_PA: {
        uint64_t pa = 0ULL;
        if (has_slide && ki->unslid_kc_base != 0ULL &&
            translate_kernel_va_live(vcpu, ki->unslid_kc_base + slide, &pa)) {
            *out_val = pa;
            return VMAPPLEPHYRW_HOST_DONE;
        }
        if (ki->boot_kc_pa != 0ULL) {
            *out_val = ki->boot_kc_pa;
            return VMAPPLEPHYRW_HOST_DONE;
        }
        return VMAPPLEPHYRW_HOST_NOTHING;
    }

    case VMAPPLEPHYRW_HOST_INFO_TTBR1_EL1: {
        uint64_t tt1 = 0ULL;
        if (hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR1_EL1, &tt1) != HV_SUCCESS) {
            return VMAPPLEPHYRW_HOST_NOTHING;
        }
        *out_val = tt1;
        return VMAPPLEPHYRW_HOST_DONE;
    }

    case VMAPPLEPHYRW_HOST_INFO_TCR_EL1: {
        uint64_t tcr = 0ULL;
        if (hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TCR_EL1, &tcr) != HV_SUCCESS) {
            return VMAPPLEPHYRW_HOST_NOTHING;
        }
        *out_val = tcr;
        return VMAPPLEPHYRW_HOST_DONE;
    }

    case VMAPPLEPHYRW_HOST_INFO_MAIR_EL1: {
        uint64_t mair = 0ULL;
        if (hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_MAIR_EL1, &mair) != HV_SUCCESS) {
            return VMAPPLEPHYRW_HOST_NOTHING;
        }
        *out_val = mair;
        return VMAPPLEPHYRW_HOST_DONE;
    }

    case VMAPPLEPHYRW_HOST_INFO_KERNEL_UUID_LO: {
        if (!ki->has_uuid) return VMAPPLEPHYRW_HOST_NOTHING;
        uint64_t lo = 0ULL;
        memcpy(&lo, ki->kernel_uuid, sizeof(lo));
        *out_val = lo;
        return VMAPPLEPHYRW_HOST_DONE;
    }

    case VMAPPLEPHYRW_HOST_INFO_KERNEL_UUID_HI: {
        if (!ki->has_uuid) return VMAPPLEPHYRW_HOST_NOTHING;
        uint64_t hi = 0ULL;
        memcpy(&hi, ki->kernel_uuid + 8U, sizeof(hi));
        *out_val = hi;
        return VMAPPLEPHYRW_HOST_DONE;
    }

    case VMAPPLEPHYRW_HOST_INFO_DRAM_BASE:
        if (vphone_hv_g_dram_size == 0ULL) return VMAPPLEPHYRW_HOST_NOTHING;
        *out_val = vphone_hv_g_dram_base;
        return VMAPPLEPHYRW_HOST_DONE;

    case VMAPPLEPHYRW_HOST_INFO_DRAM_SIZE:
        if (vphone_hv_g_dram_size == 0ULL) return VMAPPLEPHYRW_HOST_NOTHING;
        *out_val = vphone_hv_g_dram_size;
        return VMAPPLEPHYRW_HOST_DONE;

    default:
        return VMAPPLEPHYRW_HOST_BAD_ACCESS;
    }
}

/* ==================== EL0 and EL1 HVC #0 Dispatch ==================== */

bool vphone_hv_phyrw_handle_el0(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu,
                                uint64_t tt1, uint64_t st_va, uint64_t st_pc_pa,
                                uint64_t upc, uint64_t slide, uint32_t iw,
                                uint8_t *out_tlbi_k, uint64_t *out_tlbi_va) {
    if (!vphone_hv_g_phys_rw || iw != 0xd4000002U || !vphone_hv_valid_dram(st_pc_pa, 8ULL)) {
        return false;
    }

    /* Translate each saved register separately so saved states straddling a 16 KiB page work. */
    uint64_t x0_pa = vphone_hv_va_to_pa(tt1, st_va + 0x08ULL + 0ULL * 8ULL);
    uint64_t x1_pa = vphone_hv_va_to_pa(tt1, st_va + 0x08ULL + 1ULL * 8ULL);
    uint64_t x2_pa = vphone_hv_va_to_pa(tt1, st_va + 0x08ULL + 2ULL * 8ULL);
    uint64_t x3_pa = vphone_hv_va_to_pa(tt1, st_va + 0x08ULL + 3ULL * 8ULL);
    if (!vphone_hv_valid_dram(x0_pa, 8ULL) || !vphone_hv_valid_dram(x1_pa, 8ULL) ||
        !vphone_hv_valid_dram(x2_pa, 8ULL) || !vphone_hv_valid_dram(x3_pa, 8ULL)) {
        return false;
    }

    uint64_t fn = phyrw_ram_rd64(x0_pa);
    if (!vphone_hv_phyrw_is_fn(fn)) {
        return false;
    }

    uint64_t arg1 = phyrw_ram_rd64(x1_pa);
    uint64_t arg2 = phyrw_ram_rd64(x2_pa);
    uint64_t arg3 = phyrw_ram_rd64(x3_pa);
    uint32_t cpu_id = vphone_hv_t_cpu ? vphone_hv_t_cpu->cpu_id : 0U;

    int32_t rc = VMAPPLEPHYRW_HOST_UNSUPPORTED;
    uint64_t out_val = 0ULL;
    bool write_x1 = false;

    if (fn == VMAPPLEPHYRW_HOST_PHYS_INFO) {
        rc = vphone_hv_phyrw_query_info(vctx, vcpu, true, slide, arg1, &out_val);
        write_x1 = (rc == VMAPPLEPHYRW_HOST_DONE);
    } else {
        bool is_write = (fn == VMAPPLEPHYRW_HOST_PHYS_WRITE);
        out_val = is_write ? arg3 : 0ULL;
        rc = vphone_hv_phyrw_access(vctx, cpu_id, is_write, arg1, arg2, &out_val, upc,
                                    out_tlbi_k, out_tlbi_va);
        write_x1 = (!is_write && rc == VMAPPLEPHYRW_HOST_DONE);
    }

    phyrw_ram_wr64(x0_pa, (uint64_t)(int64_t)rc);
    if (write_x1) {
        phyrw_ram_wr64(x1_pa, out_val);
    }
    phyrw_ram_wr64(st_pc_pa, upc + 4ULL);
    return true;
}

bool vphone_hv_phyrw_handle_el1(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint64_t pc) {
    uint64_t fn = vphone_hv_get_gpr(0);
    if (!vphone_hv_phyrw_is_fn(fn)) {
        return false;
    }
    if (!vphone_hv_g_phys_rw) {
        vphone_hv_set_gpr(0, (uint64_t)(int64_t)VMAPPLEPHYRW_HOST_UNSUPPORTED);
        return true;
    }

    uint64_t arg1 = vphone_hv_get_gpr(1);
    uint64_t arg2 = vphone_hv_get_gpr(2);
    uint64_t arg3 = vphone_hv_get_gpr(3);
    uint32_t cpu_id = vphone_hv_t_cpu ? vphone_hv_t_cpu->cpu_id : 0U;

    int32_t rc = VMAPPLEPHYRW_HOST_UNSUPPORTED;
    uint64_t out_val = 0ULL;
    bool write_x1 = false;
    uint8_t tlbi_k = TLBI_NONE;
    uint64_t tlbi_va = 0ULL;

    if (fn == VMAPPLEPHYRW_HOST_PHYS_INFO) {
        rc = vphone_hv_phyrw_query_info(vctx, vcpu, false, 0ULL, arg1, &out_val);
        write_x1 = (rc == VMAPPLEPHYRW_HOST_DONE);
    } else {
        bool is_write = (fn == VMAPPLEPHYRW_HOST_PHYS_WRITE);
        out_val = is_write ? arg3 : 0ULL;
        rc = vphone_hv_phyrw_access(vctx, cpu_id, is_write, arg1, arg2, &out_val, pc,
                                    &tlbi_k, &tlbi_va);
        write_x1 = (!is_write && rc == VMAPPLEPHYRW_HOST_DONE);
    }

    vphone_hv_set_gpr(0, (uint64_t)(int64_t)rc);
    if (write_x1) {
        vphone_hv_set_gpr(1, out_val);
    }
    if (tlbi_k != TLBI_NONE) {
        vphone_hv_arm_tlbi_or_jump(vctx, vcpu, tlbi_k, tlbi_va, pc);
    }
    return true;
}

/* ==================== Warm Snapshot Persistence ==================== */

#define VPHONE_KINFO_SNAP_MAGIC   0x313030494b5056ULL /* "VPKI001\0" */
#define VPHONE_KINFO_SNAP_VERSION 1U

typedef struct {
    uint64_t magic;
    uint32_t version;
    uint32_t flags; /* bit 0: has_uuid, bit 1: has_observed_slide */
    uint64_t unslid_kernel_base;
    uint64_t unslid_kc_base;
    uint64_t boot_kernel_pa;
    uint64_t boot_kc_pa;
    uint64_t observed_slide;
    uint8_t  kernel_uuid[16];
} vphone_hv_kinfo_snap_t;

int vphone_hv_phyrw_save_snapshot(const char *dir) {
    if (!dir || !dir[0]) return -1;
    const vphone_hv_kernel_info_t *ki = &vphone_hv_g_kernel_info;
    bool has_slide = atomic_load_explicit(&vphone_hv_g_has_observed_kernel_slide, memory_order_acquire);
    if (ki->unslid_kernel_base == 0ULL && ki->unslid_kc_base == 0ULL &&
        ki->boot_kernel_pa == 0ULL && ki->boot_kc_pa == 0ULL && !ki->has_uuid && !has_slide) {
        return 0;
    }
    vphone_hv_kinfo_snap_t snap = {
        .magic = VPHONE_KINFO_SNAP_MAGIC,
        .version = VPHONE_KINFO_SNAP_VERSION,
        .flags = (ki->has_uuid ? 1U : 0U) | (has_slide ? 2U : 0U),
        .unslid_kernel_base = ki->unslid_kernel_base,
        .unslid_kc_base = ki->unslid_kc_base,
        .boot_kernel_pa = ki->boot_kernel_pa,
        .boot_kc_pa = ki->boot_kc_pa,
        .observed_slide = has_slide
            ? atomic_load_explicit(&vphone_hv_g_observed_kernel_slide, memory_order_relaxed)
            : 0ULL,
    };
    if (ki->has_uuid) {
        memcpy(snap.kernel_uuid, ki->kernel_uuid, sizeof(snap.kernel_uuid));
    }
    char path[1280];
    int n = snprintf(path, sizeof(path), "%s/kernel_info.bin", dir);
    if (n <= 0 || (size_t)n >= sizeof(path)) return -1;
    return vphone_snap_write_file_0600(path, &snap, sizeof(snap));
}

int vphone_hv_phyrw_load_snapshot(const char *dir) {
    if (!dir || !dir[0]) return -1;
    char path[1280];
    int n = snprintf(path, sizeof(path), "%s/kernel_info.bin", dir);
    if (n <= 0 || (size_t)n >= sizeof(path)) return -1;

    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        /* Older snapshots predate kernel_info.bin: stay backward-compatible. */
        return (errno == ENOENT) ? 0 : -1;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || (uint64_t)st.st_size != sizeof(vphone_hv_kinfo_snap_t)) {
        close(fd);
        return -1;
    }
    vphone_hv_kinfo_snap_t snap;
    uint8_t *dst = (uint8_t *)&snap;
    size_t got = 0U;
    while (got < sizeof(snap)) {
        ssize_t r = read(fd, dst + got, sizeof(snap) - got);
        if (r < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        if (r == 0) {
            close(fd);
            return -1;
        }
        got += (size_t)r;
    }
    close(fd);

    if (snap.magic != VPHONE_KINFO_SNAP_MAGIC || snap.version != VPHONE_KINFO_SNAP_VERSION) {
        return -1;
    }
    memset(&vphone_hv_g_kernel_info, 0, sizeof(vphone_hv_g_kernel_info));
    vphone_hv_g_kernel_info.unslid_kernel_base = snap.unslid_kernel_base;
    vphone_hv_g_kernel_info.unslid_kc_base = snap.unslid_kc_base;
    vphone_hv_g_kernel_info.boot_kernel_pa = snap.boot_kernel_pa;
    vphone_hv_g_kernel_info.boot_kc_pa = snap.boot_kc_pa;
    vphone_hv_g_kernel_info.has_uuid = (snap.flags & 1U) != 0U;
    if (vphone_hv_g_kernel_info.has_uuid) {
        memcpy(vphone_hv_g_kernel_info.kernel_uuid, snap.kernel_uuid, sizeof(snap.kernel_uuid));
    }
    if ((snap.flags & 2U) != 0U) {
        vphone_hv_phyrw_observe_slide(snap.observed_slide);
    } else {
        atomic_store_explicit(&vphone_hv_g_observed_kernel_slide, 0ULL, memory_order_relaxed);
        atomic_store_explicit(&vphone_hv_g_has_observed_kernel_slide, false, memory_order_release);
    }
    return 0;
}
