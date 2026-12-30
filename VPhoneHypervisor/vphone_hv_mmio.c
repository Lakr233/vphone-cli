#define _DARWIN_C_SOURCE
#include "vphone_hv_mmio_internal.h"
#include "vphone_hv_snap.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

pthread_mutex_t vphone_hv_g_mmio_lock = PTHREAD_MUTEX_INITIALIZER;

static inline uint64_t apply_sse_sf(uint64_t v, uint32_t sz, uint32_t sse, uint32_t sf) {
    if (sz < 8) v &= (1ULL << (sz * 8)) - 1ULL;
    if (sse && sz < 8 && (v & (1ULL << (sz * 8 - 1)))) v |= ~((1ULL << (sz * 8)) - 1ULL);
    return sf ? v : (v & 0xffffffffULL);
}


static uint32_t pl_id_read(uint32_t id0, uint32_t id2, uint64_t off) {
    static const uint32_t tail[7] = {0x10U, 0x00U, 0x00U, 0x0dU, 0xf0U, 0x05U, 0xb1U};
    uint32_t idx = (uint32_t)((off - 0xfe0ULL) >> 2);
    return (idx == 0U) ? id0 : (idx == 2U) ? id2 : tail[idx - 1U];
}

static inline bool mmio_in_range(uint64_t ipa, uint32_t sz, uint64_t base, uint64_t len) {
    return sz > 0U && ipa >= base && (uint64_t)sz <= len && (ipa - base) <= len - (uint64_t)sz;
}

static inline bool sblk_mounted(const vphone_simple_blk_t *b) {
    return b != NULL && (b->size_bytes > 0ULL || b->virtual_zero);
}

bool vphone_hv_mmio_try_read(const vphone_hv_vmm_ctx_t *vctx, uint64_t ipa, uint32_t sz, uint64_t *out_val) {
    if (!out_val || sz == 0U || ipa > UINT64_MAX - (uint64_t)sz) return false;
    if (mmio_in_range(ipa, sz, VPHONE_SEP_MBOX_BASE, 0x1000ULL)) {
        if (!vphone_hv_g_sep) return false;
        vphone_sep_ensure_started(vctx);
        *out_val = vphone_sep_mmio_read(vphone_hv_g_sep, ipa, sz);
        return true;
    }
    if (vphone_hv_g_pci && vphone_pci_handles_ipa(vphone_hv_g_pci, ipa) &&
        vphone_pci_handles_ipa(vphone_hv_g_pci, ipa + (uint64_t)sz - 1ULL)) {
        *out_val = vphone_pci_mmio_read(vphone_hv_g_pci, ipa, sz);
        return true;
    }
    if (vphone_hv_g_pl011 && mmio_in_range(ipa, sz, VPHONE_UART0_BASE, 0x10000ULL)) {
        *out_val = vphone_pl011_read(vphone_hv_g_pl011, ipa - VPHONE_UART0_BASE);
        return true;
    }
    if (vphone_pg_handles_ipa(ipa) && vphone_pg_handles_ipa(ipa + (uint64_t)sz - 1ULL)) {
        vphone_hv_pg_rdlock();
        bool ok = (vphone_hv_g_pg != NULL);
        if (ok) *out_val = vphone_pg_mmio_read(vphone_hv_g_pg, ipa, sz);
        vphone_hv_pg_unlock();
        return ok;
    }
    if (vphone_hv_g_usb && mmio_in_range(ipa, sz, VPHONE_USB_SIMPLE_MMIO_BASE, VPHONE_USB_SIMPLE_MMIO_SIZE)) {
        *out_val = vphone_usb_mmio_read(vphone_hv_g_usb, ipa - VPHONE_USB_SIMPLE_MMIO_BASE, sz);
        return true;
    }
    if (sblk_mounted(&vphone_hv_g_sblk_root) &&
        mmio_in_range(ipa, sz, VPHONE_SIMPLE_BLK_ROOT_BASE, VPHONE_SIMPLE_BLK_SIZE)) {
        *out_val = vphone_simple_blk_read(&vphone_hv_g_sblk_root, ipa - VPHONE_SIMPLE_BLK_ROOT_BASE, sz);
        return true;
    }
    if (sblk_mounted(&vphone_hv_g_sblk_util) &&
        mmio_in_range(ipa, sz, VPHONE_SIMPLE_BLK_UTIL_BASE, VPHONE_SIMPLE_BLK_SIZE)) {
        *out_val = vphone_simple_blk_read(&vphone_hv_g_sblk_util, ipa - VPHONE_SIMPLE_BLK_UTIL_BASE, sz);
        return true;
    }
    if (mmio_in_range(ipa, sz, VPHONE_PL061_BASE, 0x10000ULL)) {
        uint64_t goff = ipa - VPHONE_PL061_BASE;
        *out_val = vphone_hv_g_pl061 ? vphone_pl061_read(vphone_hv_g_pl061, goff) :
                   ((goff >= 0xfe0ULL && goff < 0x1000ULL && !(goff & 3ULL)) ? pl_id_read(0x61U, 0x04U, goff) : 0ULL);
        return true;
    }
    if (mmio_in_range(ipa, sz, VPHONE_AES_BASE, 0x4000ULL)) {
        *out_val = vphone_aes_read(ipa - VPHONE_AES_BASE);
        return true;
    }
    bool claimed = true;
    uint64_t ret = 0ULL;
    pthread_mutex_lock(&vphone_hv_g_mmio_lock);
    if (ipa == 0x400038ULL || ipa == 0x40003cULL) {
        ret = ((uint64_t)arc4random() << 32) | (uint64_t)arc4random();
    } else if (mmio_in_range(ipa, sz, 0x400000ULL, 0x0ffff8ULL)) {
        memcpy(&ret, vphone_hv_g_sv_buf + (ipa - 0x400000ULL), sz <= 8 ? sz : 8);
    } else if (mmio_in_range(ipa, sz, 0x4ffff8ULL, 8ULL)) {
        ret = 0ULL;
    } else if (mmio_in_range(ipa, sz, 0x600000ULL, 0x4000ULL)) {
        memcpy(&ret, vphone_hv_g_bmeas_buf + (ipa - 0x600000ULL), sz <= 8 ? sz : 8);
    } else if (mmio_in_range(ipa, sz, VPHONE_UART0_BASE, 0x10000ULL)) {
        uint64_t uoff = ipa - VPHONE_UART0_BASE;
        ret = (uoff == 0x18ULL) ? 0x90ULL : (uoff == 0x30ULL) ? 0x301ULL :
              (uoff >= 0xfe0ULL && uoff < 0x1000ULL && !(uoff & 3ULL)) ? pl_id_read(0x11U, 0x14U, uoff) : 0ULL;
    } else if (mmio_in_range(ipa, sz, VPHONE_PL031_BASE, 0x10000ULL)) {
        ret = vphone_pl031_read_locked(ipa - VPHONE_PL031_BASE);
    } else if (mmio_in_range(ipa, sz, VPHONE_PVPANIC_BASE, 0x1000ULL)) {
        ret = vphone_pvpanic_read(ipa - VPHONE_PVPANIC_BASE);
    } else if (mmio_in_range(ipa, sz, VPHONE_AVP_RTC_BASE, 0x10000ULL)) {
        ret = vphone_avp_rtc_read_locked(ipa - VPHONE_AVP_RTC_BASE);
    } else if (mmio_in_range(ipa, sz, VPHONE_PMGR_AON_SEC_BASE, 0x4000ULL)) {
        uint64_t sec_off = ipa - VPHONE_PMGR_AON_SEC_BASE;
        ret = (sec_off == 0x00ULL) ? (uint64_t)vphone_sio_aes_disable_read_locked() : 0ULL;
    } else if (mmio_in_range(ipa, sz, VPHONE_AVP_CTRR_BASE, 0x10000ULL)) {
        ret = vphone_avp_ctrr_read_locked(ipa - VPHONE_AVP_CTRR_BASE);
    } else {
        claimed = false;
    }
    pthread_mutex_unlock(&vphone_hv_g_mmio_lock);
    if (claimed) *out_val = ret;
    return claimed;
}

bool vphone_hv_mmio_try_write(const vphone_hv_vmm_ctx_t *vctx, uint64_t ipa, uint32_t sz, uint64_t val, uint64_t pc, uint32_t cpu_id) {
    if (sz == 0U || ipa > UINT64_MAX - (uint64_t)sz) return false;
    if (mmio_in_range(ipa, sz, VPHONE_SEP_MBOX_BASE, 0x1000ULL)) {
        if (!vphone_hv_g_sep) return false;
        vphone_sep_ensure_started(vctx);
        vphone_sep_mmio_write(vphone_hv_g_sep, ipa, sz, val);
        if ((ipa - VPHONE_SEP_MBOX_BASE) == 0x18ULL && (val & 0x10U)) vphone_sep_repulse_irq(vphone_hv_g_sep);
        return true;
    }
    if (vphone_hv_g_pci && vphone_pci_handles_ipa(vphone_hv_g_pci, ipa) &&
        vphone_pci_handles_ipa(vphone_hv_g_pci, ipa + (uint64_t)sz - 1ULL)) {
        vphone_pci_mmio_write(vphone_hv_g_pci, ipa, sz, val);
        return true;
    }
    if (vphone_hv_g_pl011 && mmio_in_range(ipa, sz, VPHONE_UART0_BASE, 0x10000ULL)) {
        bool tx = false;
        vphone_pl011_write(vphone_hv_g_pl011, ipa - VPHONE_UART0_BASE, val, &tx);
        if (tx) {
            atomic_fetch_add(&vphone_hv_g_uart_w_cnt, 1);
            vphone_hv_uart_observe_char((char)(val & 0xffU));
        }
        return true;
    }
    if (vphone_pg_handles_ipa(ipa) && vphone_pg_handles_ipa(ipa + (uint64_t)sz - 1ULL)) {
        vphone_hv_pg_rdlock();
        bool ok = (vphone_hv_g_pg != NULL);
        if (ok) vphone_pg_mmio_write(vphone_hv_g_pg, ipa, sz, val);
        vphone_hv_pg_unlock();
        return ok;
    }
    if (vphone_hv_g_usb && mmio_in_range(ipa, sz, VPHONE_USB_SIMPLE_MMIO_BASE, VPHONE_USB_SIMPLE_MMIO_SIZE)) {
        vphone_usb_mmio_write(vphone_hv_g_usb, ipa - VPHONE_USB_SIMPLE_MMIO_BASE, sz, val);
        return true;
    }
    if (sblk_mounted(&vphone_hv_g_sblk_root) &&
        mmio_in_range(ipa, sz, VPHONE_SIMPLE_BLK_ROOT_BASE, VPHONE_SIMPLE_BLK_SIZE)) {
        vphone_simple_blk_write(&vphone_hv_g_sblk_root, ipa - VPHONE_SIMPLE_BLK_ROOT_BASE, val);
        return true;
    }
    if (sblk_mounted(&vphone_hv_g_sblk_util) &&
        mmio_in_range(ipa, sz, VPHONE_SIMPLE_BLK_UTIL_BASE, VPHONE_SIMPLE_BLK_SIZE)) {
        vphone_simple_blk_write(&vphone_hv_g_sblk_util, ipa - VPHONE_SIMPLE_BLK_UTIL_BASE, val);
        return true;
    }
    if (mmio_in_range(ipa, sz, VPHONE_PL061_BASE, 0x10000ULL)) {
        if (vphone_hv_g_pl061) vphone_pl061_write(vphone_hv_g_pl061, ipa - VPHONE_PL061_BASE, val);
        return true;
    }
    if (mmio_in_range(ipa, sz, VPHONE_AES_BASE, 0x4000ULL)) {
        vphone_aes_write(ipa - VPHONE_AES_BASE, val);
        return true;
    }
    bool claimed = true;
    bool trigger_pvpanic = false;
    pthread_mutex_lock(&vphone_hv_g_mmio_lock);
    if (ipa == 0x4ffff8ULL && sz == 8U) {
        vphone_avp_cfg_dma_write_locked(val);
    } else if (mmio_in_range(ipa, sz, 0x400000ULL, 0x100000ULL)) {
        uint64_t cfg_off = ipa - 0x400000ULL;
        uint32_t wlen = (sz <= 8U) ? sz : 8U;
        if (cfg_off == 0x028ULL && wlen == 4U) {
            uint32_t b34 = 0U;
            memcpy(&b34, vphone_hv_g_sv_buf + 0x034ULL, 4);
            b34 = (b34 & ~1U) | (((uint32_t)val != 0U) ? 1U : 0U);
            uint32_t b28 = b34 & 1U;
            memcpy(vphone_hv_g_sv_buf + 0x034ULL, &b34, 4);
            memcpy(vphone_hv_g_sv_buf + 0x028ULL, &b28, 4);
        } else if (cfg_off == 0x034ULL && wlen == 4U) {
            uint32_t b34 = (uint32_t)val;
            uint32_t b28 = b34 & 1U;
            memcpy(vphone_hv_g_sv_buf + 0x034ULL, &b34, 4);
            memcpy(vphone_hv_g_sv_buf + 0x028ULL, &b28, 4);
        } else if (cfg_off + wlen <= 0x0ffff8ULL) {
            uint8_t raw[8];
            memcpy(raw, &val, 8);
            for (uint32_t b = 0U; b < wlen; b++) {
                if (vphone_avp_cfg_byte_writable(cfg_off + b)) {
                    vphone_hv_g_sv_buf[cfg_off + b] = raw[b];
                }
            }
        }
    } else if (mmio_in_range(ipa, sz, 0x600000ULL, 0x4000ULL)) {
        memcpy(vphone_hv_g_bmeas_buf + (ipa - 0x600000ULL), &val, sz <= 8 ? sz : 8);
    } else if (mmio_in_range(ipa, sz, VPHONE_UART0_BASE, 0x10000ULL)) {
        if ((ipa - VPHONE_UART0_BASE) == 0x00ULL) { atomic_fetch_add(&vphone_hv_g_uart_w_cnt, 1); putchar((int)(val & 0xff)); }
    } else if (mmio_in_range(ipa, sz, VPHONE_PL031_BASE, 0x10000ULL)) {
        vphone_pl031_write_locked(ipa - VPHONE_PL031_BASE, val);
    } else if (mmio_in_range(ipa, sz, VPHONE_PVPANIC_BASE, 0x1000ULL)) {
        uint64_t poff = ipa - VPHONE_PVPANIC_BASE;
        if (poff == 0ULL && (val & 1ULL) != 0ULL) {
            fprintf(stderr, "[CPU%u PVPANIC] ipa=0x%llx val=0x%llx PC=0x%llx\n", cpu_id, ipa, val, pc);
            fflush(stderr);
            trigger_pvpanic = true;
        }
    } else if (mmio_in_range(ipa, sz, VPHONE_AVP_RTC_BASE, 0x10000ULL)) {
        vphone_avp_rtc_write_locked(ipa - VPHONE_AVP_RTC_BASE, val);
    } else if (mmio_in_range(ipa, sz, VPHONE_PMGR_AON_SEC_BASE, 0x4000ULL)) {
        if ((ipa - VPHONE_PMGR_AON_SEC_BASE) == 0x00ULL) {
            vphone_sio_aes_disable_write_locked(val);
        }
    } else if (mmio_in_range(ipa, sz, VPHONE_AVP_CTRR_BASE, 0x10000ULL)) {
        vphone_avp_ctrr_write_locked(ipa - VPHONE_AVP_CTRR_BASE, val);
    } else {
        claimed = false;
    }
    pthread_mutex_unlock(&vphone_hv_g_mmio_lock);
    if (trigger_pvpanic) {
        atomic_store_explicit(&vphone_hv_g_wd_fired, 1, memory_order_release);
        vphone_hv_vcpu_wake_waiters();
    }
    return claimed;
}

static uint64_t mmio_read(const vphone_hv_vmm_ctx_t *vctx, uint64_t ipa, uint32_t sz) {
    uint64_t ret = 0ULL;
    if (vphone_hv_mmio_try_read(vctx, ipa, sz, &ret)) return ret;
    if (ipa >= VPHONE_PCIE_ECAM_BASE && ipa < VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE) {
        return sz >= 8 ? ~0ULL : (1ULL << (sz * 8)) - 1ULL;
    }
    if (vphone_hv_g_verbose && vphone_hv_g_dfu_mode) {
        uint64_t cpc = 0; if (vphone_hv_t_cpu) hv_vcpu_get_reg(vphone_hv_t_cpu->vcpu, HV_REG_PC, &cpc);
        fprintf(stderr, "[DFU UNHANDLED R] ipa=0x%llx sz=%u pc=0x%llx\n", ipa, sz, cpc);
    }
    return 0ULL;
}

static void mmio_write(const vphone_hv_vmm_ctx_t *vctx, uint64_t ipa, uint32_t sz, uint64_t val, uint64_t pc, uint32_t cpu_id) {
    if (vphone_hv_mmio_try_write(vctx, ipa, sz, val, pc, cpu_id)) return;
    if (vphone_hv_g_verbose && vphone_hv_g_dfu_mode) {
        fprintf(stderr, "[DFU UNHANDLED W] ipa=0x%llx sz=%u val=0x%llx pc=0x%llx\n", ipa, sz, val, pc);
    }
}

static void simd_mmio_load(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint32_t rt, uint64_t ipa, uint32_t esize) {
    hv_simd_fp_uchar16_t qv = {0};
    if (esize == 16U) {
        uint64_t lo = mmio_read(vctx, ipa, 8U);
        uint64_t hi = mmio_read(vctx, ipa + 8ULL, 8U);
        memcpy(&qv, &lo, 8);
        memcpy(((uint8_t *)&qv) + 8, &hi, 8);
    } else if (esize <= 8U) {
        uint64_t v = mmio_read(vctx, ipa, esize);
        memcpy(&qv, &v, esize);
    }
    hv_vcpu_set_simd_fp_reg(vcpu, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + rt), qv);
}

static void simd_mmio_store(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint32_t rt, uint64_t ipa, uint32_t esize, uint64_t pc) {
    hv_simd_fp_uchar16_t qv = {0};
    hv_vcpu_get_simd_fp_reg(vcpu, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + rt), &qv);
    if (esize == 16U) {
        uint64_t lo = 0ULL, hi = 0ULL;
        memcpy(&lo, &qv, 8);
        memcpy(&hi, ((const uint8_t *)&qv) + 8, 8);
        mmio_write(vctx, ipa, 8U, lo, pc, vphone_hv_t_cpu->cpu_id);
        mmio_write(vctx, ipa + 8ULL, 8U, hi, pc, vphone_hv_t_cpu->cpu_id);
    } else if (esize <= 8U) {
        uint64_t v = 0ULL;
        memcpy(&v, &qv, esize);
        mmio_write(vctx, ipa, esize, v, pc, vphone_hv_t_cpu->cpu_id);
    }
}

bool vphone_hv_boot_handle_ro_write_fault(uint64_t ipa);

void vphone_hv_handle_mmio_trap(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint64_t syn, uint64_t ipa, uint64_t pc) {
    uint32_t dfsc = (uint32_t)(syn & 0x3fU);
    if ((syn & (1ULL << 6)) != 0ULL &&
        ((dfsc & 0x3cU) == 0x04U || (dfsc & 0x3cU) == 0x0cU) &&
        vphone_hv_valid_dram(ipa, 1)) {
        if (vphone_hv_boot_handle_ro_write_fault(ipa)) return;
    }
    vphone_hv_t_cpu->mmio_cnt++;
    if ((syn >> 24) & 1U) {
        uint32_t sz = 1U << ((syn >> 22) & 3U), srt = (uint32_t)((syn >> 16) & 0x1fU);
        if ((syn >> 6) & 1U) mmio_write(vctx, ipa, sz, vphone_hv_get_gpr(srt), pc, vphone_hv_t_cpu->cpu_id);
        else vphone_hv_set_gpr(srt, apply_sse_sf(mmio_read(vctx, ipa, sz), sz, (uint32_t)((syn >> 21) & 1U), (uint32_t)((syn >> 15) & 1U)));
    } else {
        uint64_t ipc = vphone_hv_guest_va_to_pa_raw(vcpu, vphone_hv_t_cpu->gxf.guest_ttbr0_el1, pc);
        const uint8_t *ip = vphone_hv_gpa_to_host_const(ipc, 4);
        uint32_t insn = 0;
        if (ip) memcpy(&insn, ip, 4);
        if (vphone_hv_g_sep && ipa >= VPHONE_SEP_MBOX_BASE && ipa < VPHONE_SEP_MBOX_BASE + 0x1000ULL) {
            vphone_sep_ensure_started(vctx);
            if (vphone_sep_handle_isv0(vphone_hv_g_sep, vcpu, ipa, insn)) { hv_vcpu_set_reg(vcpu, HV_REG_PC, pc + 4); return; }
        }
        bool is_simd = (insn & (1U << 26)) != 0U;
        if (!is_simd && ((insn & 0x3f200000U) == 0x38000000U ||
                         (insn & 0x3f000000U) == 0x39000000U ||
                         (insn & 0x3f200c00U) == 0x38200800U)) {
            /* GP single-register load/store (unscaled/pre/post, unsigned scaled immediate, register offset) */
            uint32_t size = (insn >> 30) & 3U, opc = (insn >> 22) & 3U, rt = insn & 0x1fU, rn = (insn >> 5) & 0x1fU;
            bool is_unscaled_wb = ((insn & 0x3f200000U) == 0x38000000U) && ((((insn >> 10) & 3U) == 1U) || (((insn >> 10) & 3U) == 3U));
            if (!((size == 3U && opc >= 2U) || (size == 2U && opc == 3U))) {
                /* Skip PRFM / PRFUM (size==3, opc==2) and unallocated encodings without clobbering GPR[rt]. */
                uint32_t sz = 1U << size;
                uint64_t rn_base = (is_unscaled_wb && rn != 31U) ? vphone_hv_get_gpr((int)rn) : 0ULL;
                if (opc == 0U) {
                    mmio_write(vctx, ipa, sz, vphone_hv_get_gpr((int)rt), pc, vphone_hv_t_cpu->cpu_id);
                } else {
                    uint32_t sse = (opc >= 2U) ? 1U : 0U;
                    uint32_t sf = (opc == 2U || (opc == 1U && size == 3U)) ? 1U : 0U;
                    vphone_hv_set_gpr((int)rt, apply_sse_sf(mmio_read(vctx, ipa, sz), sz, sse, sf));
                }
                if (is_unscaled_wb && rn != 31U) {
                    int64_t wb = (int64_t)(((int32_t)(((insn >> 12) & 0x1ffU) << 23)) >> 23);
                    vphone_hv_set_gpr((int)rn, (uint64_t)((int64_t)rn_base + wb));
                }
            }
        } else if (!is_simd && (insn & 0x3f000000U) == 0x08000000U) {
            /* Exclusive / Load-Acquire / Store-Release (LDAR/STLR/LDXR/STXR/LDXP/STXP) */
            uint32_t size = (insn >> 30) & 3U, o2 = (insn >> 23) & 1U, l = (insn >> 22) & 1U, o1 = (insn >> 21) & 1U;
            uint32_t rs = (insn >> 16) & 0x1fU, rt2 = (insn >> 10) & 0x1fU, rt = insn & 0x1fU;
            if (o1 == 0U) {
                uint32_t sz = 1U << size;
                if (!l) {
                    mmio_write(vctx, ipa, sz, vphone_hv_get_gpr((int)rt), pc, vphone_hv_t_cpu->cpu_id);
                    if (o2 == 0U) vphone_hv_set_gpr((int)rs, 0ULL);
                } else {
                    vphone_hv_set_gpr((int)rt, apply_sse_sf(mmio_read(vctx, ipa, sz), sz, 0U, (size == 3U) ? 1U : 0U));
                }
            } else if ((size & 2U) != 0U && o2 == 0U) {
                uint32_t sz = (size & 1U) ? 8U : 4U;
                uint32_t sf = (sz == 8U) ? 1U : 0U;
                if (!l) {
                    mmio_write(vctx, ipa, sz, vphone_hv_get_gpr((int)rt), pc, vphone_hv_t_cpu->cpu_id);
                    mmio_write(vctx, ipa + sz, sz, vphone_hv_get_gpr((int)rt2), pc, vphone_hv_t_cpu->cpu_id);
                    vphone_hv_set_gpr((int)rs, 0ULL);
                } else {
                    vphone_hv_set_gpr((int)rt, apply_sse_sf(mmio_read(vctx, ipa, sz), sz, 0U, sf));
                    vphone_hv_set_gpr((int)rt2, apply_sse_sf(mmio_read(vctx, ipa + sz, sz), sz, 0U, sf));
                }
            }
        } else if (!is_simd && (insn & 0x3a000000U) == 0x28000000U) {
            /* GP load/store pair (LDP/STP/LDPSW/LDNP/STNP) */
            uint32_t opc = (insn >> 30) & 3U, m = (insn >> 23) & 3U, l = (insn >> 22) & 1U;
            uint32_t rt = insn & 0x1fU, rn = (insn >> 5) & 0x1fU, rt2 = (insn >> 10) & 0x1fU;
            if (opc != 3U && !(opc == 1U && (!l || m == 0U))) {
                uint32_t sz = (opc & 2U) ? 8U : 4U;
                bool do_wb = (m == 1U || m == 3U) && rn != 31U;
                uint64_t rn_base = do_wb ? vphone_hv_get_gpr((int)rn) : 0ULL;
                if (!l) {
                    mmio_write(vctx, ipa, sz, vphone_hv_get_gpr((int)rt), pc, vphone_hv_t_cpu->cpu_id);
                    mmio_write(vctx, ipa + sz, sz, vphone_hv_get_gpr((int)rt2), pc, vphone_hv_t_cpu->cpu_id);
                } else {
                    uint32_t sse = (opc == 1U) ? 1U : 0U;
                    uint32_t sf = (opc != 0U) ? 1U : 0U;
                    vphone_hv_set_gpr((int)rt, apply_sse_sf(mmio_read(vctx, ipa, sz), sz, sse, sf));
                    vphone_hv_set_gpr((int)rt2, apply_sse_sf(mmio_read(vctx, ipa + sz, sz), sz, sse, sf));
                }
                if (do_wb) {
                    int64_t wb = (int64_t)(((int32_t)(((insn >> 15) & 0x7fU) << 25)) >> 25) * (int64_t)sz;
                    vphone_hv_set_gpr((int)rn, (uint64_t)((int64_t)rn_base + wb));
                }
            }
        } else if (is_simd && ((insn & 0x3f200000U) == 0x3c000000U ||
                               (insn & 0x3f000000U) == 0x3d000000U ||
                               (insn & 0x3f200c00U) == 0x3c200800U)) {
            /* SIMD/FP single-register load/store (Bt/Ht/St/Dt/Qt: unscaled/pre/post, scaled immediate, register offset) */
            uint32_t size = (insn >> 30) & 3U, opc = (insn >> 22) & 3U, rt = insn & 0x1fU, rn = (insn >> 5) & 0x1fU;
            uint32_t esize = (opc < 2U) ? (1U << size) : ((size == 0U) ? 16U : 0U);
            bool is_unscaled = ((insn & 0x3f200000U) == 0x3c000000U);
            uint32_t m = (insn >> 10) & 3U;
            if (esize > 0U && (!is_unscaled || m != 2U)) {
                bool do_wb = is_unscaled && (m == 1U || m == 3U) && rn != 31U;
                uint64_t rn_base = do_wb ? vphone_hv_get_gpr((int)rn) : 0ULL;
                if ((opc & 1U) == 0U) simd_mmio_store(vctx, vcpu, rt, ipa, esize, pc);
                else simd_mmio_load(vctx, vcpu, rt, ipa, esize);
                if (do_wb) {
                    int64_t wb = (int64_t)(((int32_t)(((insn >> 12) & 0x1ffU) << 23)) >> 23);
                    vphone_hv_set_gpr((int)rn, (uint64_t)((int64_t)rn_base + wb));
                }
            }
        } else if (is_simd && (insn & 0x3e000000U) == 0x2c000000U) {
            /* SIMD/FP load/store pair (LDP/STP/LDNP/STNP St/Dt/Qt) */
            uint32_t opc = (insn >> 30) & 3U, m = (insn >> 23) & 3U, l = (insn >> 22) & 1U;
            uint32_t rt = insn & 0x1fU, rn = (insn >> 5) & 0x1fU, rt2 = (insn >> 10) & 0x1fU;
            if (opc <= 2U) {
                uint32_t esize = 4U << opc; /* 4, 8, or 16 */
                bool do_wb = (m == 1U || m == 3U) && rn != 31U;
                uint64_t rn_base = do_wb ? vphone_hv_get_gpr((int)rn) : 0ULL;
                if (!l) {
                    simd_mmio_store(vctx, vcpu, rt, ipa, esize, pc);
                    simd_mmio_store(vctx, vcpu, rt2, ipa + esize, esize, pc);
                } else {
                    simd_mmio_load(vctx, vcpu, rt, ipa, esize);
                    simd_mmio_load(vctx, vcpu, rt2, ipa + esize, esize);
                }
                if (do_wb) {
                    int64_t wb = (int64_t)(((int32_t)(((insn >> 15) & 0x7fU) << 25)) >> 25) * (int64_t)esize;
                    vphone_hv_set_gpr((int)rn, (uint64_t)((int64_t)rn_base + wb));
                }
            }
        }
    }
    hv_vcpu_set_reg(vcpu, HV_REG_PC, pc + 4);
}

void vphone_hv_mmio_init_dfu_blks(void) {
    vphone_simple_blk_init(
        &vphone_hv_g_sblk_root,
        (vphone_hv_g_disk_explicit || (vphone_hv_g_disk_path && access(vphone_hv_g_disk_path, R_OK) == 0)) ? vphone_hv_g_disk_path : NULL,
        false
    );
    vphone_simple_blk_init(&vphone_hv_g_sblk_util, vphone_hv_g_nvram_path, true);
}

void vphone_hv_mmio_reset(void) {
    vphone_hv_mmio_join_sep_boot();
    vphone_simple_blk_destroy(&vphone_hv_g_sblk_root);
    vphone_simple_blk_destroy(&vphone_hv_g_sblk_util);
    vphone_avp_periph_reset();
}


void vphone_hv_mmio_destroy_blks(void) {
    vphone_simple_blk_destroy(&vphone_hv_g_sblk_root);
    vphone_simple_blk_destroy(&vphone_hv_g_sblk_util);
}

