#define _DARWIN_C_SOURCE
#include "vphone_hv_main_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <libkern/OSCacheControl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static void rewrite_gxf_insns(uint8_t *buf, size_t len, uint32_t flags) {
    static const struct { uint32_t flag, mask, match, hvc_base; } tbl[] = {
        {RW_TTBR0,0xffffffe0U,0xd5382000U,0x4500U},{RW_TTBR0,0xffffffe0U,0xd5182000U,0x4520U},{RW_TTBR0,0xffffffe0U,0xd5181000U,0x4540U},{RW_EXC,0xffffffe0U,0xd5381000U,0x4560U},
        {RW_VBAR, 0xffffffe0U,0xd538c000U,0x47a0U},{RW_VBAR, 0xffffffe0U,0xd518c000U,0x47c0U},{RW_EXC,  0xffffffe0U,0xd5384000U,0x4600U},
        {RW_EXC,  0xffffffe0U,0xd5184000U,0x4620U},{RW_EXC,  0xffffffe0U,0xd5384020U,0x4640U},{RW_EXC,  0xffffffe0U,0xd5184020U,0x4660U},
        {RW_EXC,  0xffffffe0U,0xd5385200U,0x4680U},{RW_EXC,  0xffffffe0U,0xd5185200U,0x46a0U},{RW_EXC,  0xffffffe0U,0xd5386000U,0x46c0U},
        {RW_EXC,  0xffffffe0U,0xd5186000U,0x46e0U},
    };
    for (size_t p = 0; p + 4 <= len; p += 4) {
        uint32_t w = 0, nw = 0; memcpy(&w, buf + p, 4);
        if ((w & 0xffffffe0U) == 0x00201420U) nw = 0xd4000002U | ((0x4740U + (w & 0x1fU)) << 5);
        else if (w == 0x00201400U) nw = 0xd4000002U | (0x4760U << 5);
        else if ((flags & RW_ERET) && w == 0xd69f03e0U) nw = 0xd4000002U | (0x4761U << 5);
        else if ((flags & RW_SVC) && (w & 0xffe0001fU) == 0xd4000001U) nw = 0xd4000002U | ((0x4800U + ((w >> 5) & 0xffffU)) << 5);
        else if ((flags & RW_PAN) && (w & 0xffffffe0U) == 0xd5384260U) nw = 0xd2a00800U | (w & 0x1fU); /* MRS Xt, PAN -> MOVZ Xt, #0x40, LSL #16 */
        else if ((flags & RW_PAN) && (w == 0xd500409fU || w == 0xd500419fU)) nw = 0xd503201fU; /* MSR PAN, #0/#1 -> NOP */
        else if ((flags & RW_S3) && ((w & 0xffffffe0U) == 0xd5100080U || (w & 0xffffffe0U) == 0xd5100180U ||
                 (vphone_hv_g_has_afsr0 && (w & 0xffffffe0U) == 0xd5185100U) ||
                 (!vphone_hv_g_has_afsr0 && vphone_hv_g_has_mdccint && (w & 0xffffffe0U) == 0xd5100200U) ||
                 (vphone_hv_g_has_amair && (w & 0xffffffe0U) == 0xd518a300U) ||
                 (w & 0xffffffe0U) == 0xd518d020U ||
                 (vphone_hv_g_has_csv2_2 && ((w & 0xffffffe0U) == 0xd51bd0e0U || (!vphone_hv_g_has_dbg45 && (w & 0xffffffe0U) == 0xd518d0e0U))) ||
                 (vphone_hv_g_has_dbg45 && ((w & 0xffffffe0U) == 0xd5100480U || (w & 0xffffffe0U) == 0xd5100580U)))) nw = 0xd503201fU;
        else if ((flags & RW_S3) && (w & 0xffd00000U) == 0xd5100000U && ((w >> 12) & 0xfU) == 15U) {
            uint32_t key = w & ~0x1fU, rt = w & 0x1fU;
            if      (key == 0xd53efa20U) nw = 0xd5300180U | rt; /* MRS TPIDR_GL1  -> DBGBVR1_EL1 */
            else if (key == 0xd51efa20U) nw = 0xd5100180U | rt; /* MSR TPIDR_GL1  -> DBGBVR1_EL1 */
            else if (vphone_hv_g_has_afsr0 && key == 0xd53efa80U) nw = 0xd5385100U | rt; /* MRS ASPSR_GL1  -> AFSR0_EL1 */
            else if (vphone_hv_g_has_afsr0 && key == 0xd51efa80U) nw = 0xd5185100U | rt; /* MSR ASPSR_GL1  -> AFSR0_EL1 */
            else if (vphone_hv_g_has_mdccint && key == 0xd53efa80U) nw = 0xd5300200U | rt; /* MRS ASPSR_GL1 -> MDCCINT_EL1 */
            else if (vphone_hv_g_has_mdccint && key == 0xd51efa80U) nw = 0xd5100200U | rt; /* MSR ASPSR_GL1 -> MDCCINT_EL1 */
            else if (vphone_hv_g_has_csv2_2 && key == 0xd53ef1a0U) nw = 0xd53bd0e0U | rt; /* MRS SPRR_PERM_EL0 -> SCXTNUM_EL0 */
            else if (vphone_hv_g_has_amair && key == 0xd53ef1c0U) nw = 0xd538a300U | rt; /* MRS SPRR_PERM_EL1 -> AMAIR_EL1 */
            else if (key == 0xd53cf080U) nw = 0xd2800220U | rt; /* MRS S3_4_c15_c0_4 -> MOVZ Xt, #0x11 */
            else if (key == 0xd51cf080U) nw = 0xd503201fU;      /* MSR S3_4_c15_c0_4 -> NOP */
            else if (vphone_hv_g_has_dbg45 && key == 0xd53efa60U) nw = 0xd5300580U | rt; /* MRS SPSR_GL1 -> DBGBVR5_EL1 */
            else if (vphone_hv_g_has_dbg45 && key == 0xd51efa60U) nw = 0xd5100580U | rt; /* MSR SPSR_GL1 -> DBGBVR5_EL1 */
            else if (vphone_hv_g_has_dbg45 && key == 0xd53efac0U) nw = 0xd5300480U | rt; /* MRS ELR_GL1  -> DBGBVR4_EL1 */
            else if (vphone_hv_g_has_dbg45 && key == 0xd51efac0U) nw = 0xd5100480U | rt; /* MSR ELR_GL1  -> DBGBVR4_EL1 */
            else if (key == 0xd53ef300U) nw = 0xd2800000U | rt; /* MRS S3_6_c15_c3_0 (SPRR_UMASK0_EL1) -> MOVZ Xt, #0 */
            else if (key == 0xd51ef300U) nw = 0xd503201fU;      /* MSR S3_6_c15_c3_0 -> NOP */
            else if (key == 0xd53ef800U) nw = 0xd5385120U | rt; /* MRS GXF_STATUS -> AFSR1_EL1 */
            else if (vphone_hv_g_has_csv2_2 && key == 0xd53efa60U) nw = 0xd538d0e0U | rt; /* MRS SPSR_GL1   -> SCXTNUM_EL1 */
            else if (vphone_hv_g_has_csv2_2 && key == 0xd51efa60U) nw = 0xd518d0e0U | rt; /* MSR SPSR_GL1   -> SCXTNUM_EL1 */
            else if (key == 0xd53efaa0U) nw = 0xd538d020U | rt; /* MRS ESR_GL1    -> CONTEXTIDR_EL1 */
            else if (key == 0xd51efaa0U) nw = 0xd518d020U | rt; /* MSR ESR_GL1    -> CONTEXTIDR_EL1 */
            else {
                uint32_t idx = vphone_hv_g_s3_desc_cnt;
                for (uint32_t i = 0; i < vphone_hv_g_s3_desc_cnt; i++) if (vphone_hv_g_s3_descs[i] == key) { idx = i; break; }
                if (idx == vphone_hv_g_s3_desc_cnt && vphone_hv_g_s3_desc_cnt < MAX_S3_DESCS) vphone_hv_g_s3_descs[vphone_hv_g_s3_desc_cnt++] = key;
                nw = 0xd4000002U | ((0x8000U | (idx << 5) | rt) << 5);
            }
        } else for (size_t i = 0; i < sizeof(tbl) / sizeof(tbl[0]); i++) {
            if ((flags & tbl[i].flag) && (w & tbl[i].mask) == tbl[i].match) { nw = 0xd4000002U | ((tbl[i].hvc_base + (w & 0x1fU)) << 5); break; }
        }
        if (nw) memcpy(buf + p, &nw, 4);
    }
}

void vphone_hv_patch_loaded_images(
    vphone_hv_vmm_ctx_t *vctx,
    uint64_t top_of_k,
    uint64_t va_base,
    uint64_t sptm_ro,
    uint64_t sptm_rx,
    uint64_t sptm_rx_sz,
    uint64_t txm_rx,
    uint64_t txm_rx_sz,
    uint64_t txm_bx,
    uint64_t txm_bx_sz,
    uint64_t kc_rx,
    uint64_t kc_rx_sz,
    uint64_t kc_bx,
    uint64_t kc_bx_sz,
    uint64_t kc_rx_va
) {
    memset(vctx, 0, sizeof(*vctx));
    uint64_t vb = va_base ? va_base : 0xfffffe0000000000ULL;
    vctx->top_of_k = top_of_k;
    vctx->va_base = vb;
    vctx->sptm_ro_pa = sptm_ro;
    vctx->sptm_rx_pa = sptm_rx;
    vctx->kc_rx_va = kc_rx_va;
    vctx->sep_stage_pa = 0x09800000ULL;

    bool has_sptm_rx = (sptm_rx != ~0ULL && sptm_rx_sz > 0ULL && vphone_hv_valid_dram(sptm_rx, (size_t)sptm_rx_sz));
    bool has_kc_rx = (kc_rx != ~0ULL && kc_rx_sz > 0ULL && vphone_hv_valid_dram(kc_rx, (size_t)kc_rx_sz));

    vphone_fw_find_hooks(
        has_kc_rx ? vphone_hv_g_ram + (kc_rx - vphone_hv_g_dram_base) : NULL,
        has_kc_rx ? (size_t)kc_rx_sz : 0,
        vctx->kc_rx_va,
        has_sptm_rx ? vphone_hv_g_ram + (sptm_rx - vphone_hv_g_dram_base) : NULL,
        has_sptm_rx ? (size_t)sptm_rx_sz : 0,
        sptm_ro,
        vphone_hv_g_dram_base,
        &vctx->hooks
    );

    const struct { uint64_t pa, sz; uint32_t fl; } rwt[5] = {
        {txm_rx,  txm_rx_sz,  RW_SVC},
        {txm_bx,  txm_bx_sz,  RW_SVC},
        {kc_rx,   kc_rx_sz,   RW_S3 | RW_PAN | RW_TTBR0},
        {kc_bx,   kc_bx_sz,   RW_S3 | RW_PAN | RW_TTBR0},
        {sptm_rx, sptm_rx_sz, RW_ERET | RW_VBAR | RW_S3 | RW_EXC | RW_TTBR0},
    };

    if (has_sptm_rx && sptm_rx_sz >= 0x80ULL) {
        uint8_t *srx = vphone_hv_g_ram + (sptm_rx - vphone_hv_g_dram_base);
        size_t stramp = 0;
        for (size_t o = (size_t)sptm_rx_sz - 0x80; o >= (size_t)sptm_rx_sz / 2; o -= 16) {
            static const uint8_t z[24] = {0};
            if (!memcmp(srx + o, z, 24)) { stramp = o; break; }
        }
        for (size_t p = 4; p + 4 <= (size_t)sptm_rx_sz && stramp; p += 4) {
            if (p >= stramp && p < stramp + 24) continue;
            uint32_t w = 0, pw = 0; memcpy(&w, srx + p, 4); memcpy(&pw, srx + p - 4, 4);
            if (w == 0xd69f03e0U && pw == 0xa9400400U) {
                int64_t rel = ((int64_t)stramp - (int64_t)(p - 4)) / 4;
                if (rel >= -(1LL << 25) && rel < (1LL << 25)) {
                    static const uint32_t tramp[6] = {
                        0xd5300081U, 0xb5000061U, 0xa9400400U,
                        0xd69f03e0U, 0xa9400400U, 0xd408ec22U,
                    };
                    uint32_t br = 0x14000000U | ((uint32_t)rel & 0x03ffffffU), nop = 0xd503201fU;
                    memcpy(srx + stramp, tramp, sizeof(tramp));
                    memcpy(srx + p - 4, &br, 4);
                    memcpy(srx + p, &nop, 4);
                }
            }
        }
    }

    for (size_t i = 0; i < 5; i++) {
        if (rwt[i].pa != ~0ULL && rwt[i].sz > 0ULL && vphone_hv_valid_dram(rwt[i].pa, (size_t)rwt[i].sz)) {
            rewrite_gxf_insns(vphone_hv_g_ram + (rwt[i].pa - vphone_hv_g_dram_base), (size_t)rwt[i].sz, rwt[i].fl);
        }
    }

    if (has_sptm_rx && sptm_rx_sz >= 0x80ULL) {
        uint8_t *srx = vphone_hv_g_ram + (sptm_rx - vphone_hv_g_dram_base);
        for (size_t o = (size_t)sptm_rx_sz - 0x80; o >= (size_t)sptm_rx_sz / 2; o -= 16) {
            uint32_t w0 = 0, w1 = 0, w2 = 0, w3 = 0;
            memcpy(&w0, srx + o, 4);
            memcpy(&w1, srx + o + 4, 4);
            memcpy(&w2, srx + o + 8, 4);
            memcpy(&w3, srx + o + 12, 4);
            if (w0 == 0xd5300081U && w1 == 0xb5000061U && w2 == 0xa9400400U && w3 == 0xd408ec22U) {
                uint32_t er = 0xd69f03e0U; memcpy(srx + o + 12, &er, 4); break;
            }
        }
    }

    if (has_kc_rx && kc_rx_sz >= 0x40ULL) {
        uint8_t *krx = vphone_hv_g_ram + (kc_rx - vphone_hv_g_dram_base);
        size_t tramp_off = 0, tramp_eret_skip = 0;
        for (size_t o = (size_t)kc_rx_sz - 0x40; o >= (size_t)kc_rx_sz / 2; o -= 16) {
            static const uint8_t z[24] = {0};
            if (!memcmp(krx + o, z, 24)) { tramp_off = o; break; }
        }
        for (size_t p = 4; p + 4 <= (size_t)kc_rx_sz; p += 4) {
            if (tramp_off && p >= tramp_off && p < tramp_off + 24) continue;
            uint32_t w = 0, pw = 0; memcpy(&w, krx + p, 4); memcpy(&pw, krx + p - 4, 4);
            if (w != 0xd69f03e0U || (tramp_eret_skip && p == tramp_eret_skip)) continue;
            if (pw == 0xa9408400U && tramp_off) {
                int64_t rel = ((int64_t)tramp_off - (int64_t)(p - 4)) / 4;
                if (rel >= -(1LL << 25) && rel < (1LL << 25)) {
                    static const uint32_t tramp[6] = {
                        0xd5300081U, 0xb5000061U, 0xa9408400U,
                        0xd69f03e0U, 0xa9408400U, 0xd408ec22U,
                    };
                    uint32_t br = 0x14000000U | ((uint32_t)rel & 0x03ffffffU);
                    if (!tramp_eret_skip) {
                        memcpy(krx + tramp_off, tramp, sizeof(tramp));
                        tramp_eret_skip = tramp_off + 12;
                    }
                    memcpy(krx + p - 4, &br, 4);
                }
            }
            uint32_t h = 0xd408ec22U; memcpy(krx + p, &h, 4);
        }
    }

    if (has_kc_rx && vctx->hooks.serial_putc_off && vctx->hooks.serial_putc_off + 8ULL <= kc_rx_sz) {
        uint32_t sh[2] = {0xd40a0aa2U, 0xd65f03c0U};
        memcpy(vphone_hv_g_ram + (kc_rx - vphone_hv_g_dram_base) + vctx->hooks.serial_putc_off, sh, 8);
    }
    if (has_sptm_rx && vctx->hooks.sptm_printf_off && vctx->hooks.sptm_printf_off + 4ULL <= sptm_rx_sz) {
        uint32_t w = 0xd40a0ac2U;
        memcpy(vphone_hv_g_ram + (sptm_rx - vphone_hv_g_dram_base) + vctx->hooks.sptm_printf_off, &w, 4);
    }
    if (has_kc_rx && vctx->hooks.el0_ec0_hook_va >= vctx->kc_rx_va) {
        size_t hoff = (size_t)(vctx->hooks.el0_ec0_hook_va - vctx->kc_rx_va);
        if (hoff + 4 <= (size_t)kc_rx_sz) {
            uint32_t obl = 0, h = 0xd4000002U | (0x5058U << 5);
            memcpy(&obl, vphone_hv_g_ram + (kc_rx - vphone_hv_g_dram_base) + hoff, 4);
            memcpy(vphone_hv_g_ram + (kc_rx - vphone_hv_g_dram_base) + hoff, &h, 4);
            int64_t bl_off = (int64_t)((int32_t)(obl << 6) >> 6) * 4;
            vctx->el0_ec0_fallback_va = (uint64_t)((int64_t)vctx->hooks.el0_ec0_hook_va + bl_off);
        }
    }
    if (has_sptm_rx && sptm_rx_sz >= 0x60ULL) {
        for (size_t o = (size_t)sptm_rx_sz - 0x60; o >= (size_t)sptm_rx_sz / 2; o -= 16) {
            static const uint8_t z[60] = {0};
            static const uint32_t stub[15] = {
                /* +0:  TLBI VMALLE1   */ 0xd5033a9fU, 0xd508871fU, 0xd503379fU, 0xd5033fdfU, 0xd40a0ae2U,
                /* +20: TLBI VAE1, X0  */ 0xd5033a9fU, 0xd5088720U, 0xd503379fU, 0xd5033fdfU, 0xd40a0ae2U,
                /* +40: TLBI ASIDE1,X0 */ 0xd5033a9fU, 0xd5088740U, 0xd503379fU, 0xd5033fdfU, 0xd40a0ae2U,
            };
            if (memcmp(vphone_hv_g_ram + (sptm_rx - vphone_hv_g_dram_base) + o, z, sizeof(z))) continue;
            memcpy(vphone_hv_g_ram + (sptm_rx - vphone_hv_g_dram_base) + o, stub, sizeof(stub));
            vctx->tlbi_stub_pa = sptm_rx + o;
            vctx->tlbi_stub_va = vb + (vctx->tlbi_stub_pa - vphone_hv_g_dram_base);
            break;
        }
    }
    if (!vctx->tlbi_stub_pa) fprintf(stderr, "[VMM] WARN: no free space in SPTM-rx for TLBI stub\n");
    if (has_sptm_rx && sptm_rx_sz >= 0x800ULL) {
        for (size_t o = (((size_t)sptm_rx_sz - 0x800) & ~0x7ffULL); o >= (size_t)sptm_rx_sz / 2; o -= 0x800) {
            uint8_t *p = vphone_hv_g_ram + (sptm_rx - vphone_hv_g_dram_base) + o;
            bool ok = true; for (size_t k = 0; k < 0x800; k++) if (p[k]) { ok = false; break; }
            if (!ok) continue;
            for (uint32_t s = 0; s < 16U; s++) {
                uint32_t w = 0xd4000002U | ((0x5060U + s) << 5);
                memcpy(p + s * 0x80U, &w, 4);
            }
            vctx->nopac_vbar_pa = sptm_rx + o;
            vctx->nopac_vbar_va = vb + (vctx->nopac_vbar_pa - vphone_hv_g_dram_base);
            break;
        }
    }
    if (!vctx->nopac_vbar_va) fprintf(stderr, "[VMM] WARN: no free 2 KiB-aligned slot in SPTM-rx for No-PAC VBAR\n");

    for (size_t i = 0; i < 5; i++) {
        if (rwt[i].pa != ~0ULL && rwt[i].sz > 0ULL && vphone_hv_valid_dram(rwt[i].pa, (size_t)rwt[i].sz)) {
            sys_icache_invalidate(vphone_hv_g_ram + (rwt[i].pa - vphone_hv_g_dram_base), (size_t)rwt[i].sz);
        }
    }
    __asm__ volatile("dsb ish" ::: "memory");
}

static uint8_t *load_fw_candidates(const char *const *names, size_t *sz) {
    for (size_t i = 0; names[i] != NULL; i++) {
        char p[1024];
        snprintf(p, sizeof(p), "%s/%s", vphone_hv_g_fw_dir, names[i]);
        if (access(p, R_OK) == 0) return vphone_fw_load_raw_or_im4p(p, sz);
    }
    fprintf(stderr, "[VMM] Missing firmware in %s: %s\n", vphone_hv_g_fw_dir, names[0] ? names[0] : "-");
    return NULL;
}

static bool place_seg(uint64_t *cur, const uint8_t *raw, size_t rlen, uint64_t off, uint64_t sz, uint64_t *out_pa) {
    uint64_t pa = *cur;
    if (!vphone_hv_valid_dram(pa, (size_t)sz)) {
        fprintf(stderr, "[VMM] Firmware segment exceeds DRAM: pa=0x%llx sz=0x%llx dram=0x%llx\n",
                (unsigned long long)pa, (unsigned long long)sz, (unsigned long long)vphone_hv_g_dram_size);
        return false;
    }
    if (sz && off < rlen) {
        size_t copy_len = (off + sz <= rlen) ? (size_t)sz : (rlen - (size_t)off);
        memcpy(vphone_hv_g_ram + (pa - vphone_hv_g_dram_base), raw + off, copy_len);
    }
    *cur += sz;
    *out_pa = pa;
    return true;
}

bool vphone_hv_boot_load_dfu_rom(vphone_hv_vmm_ctx_t *vctx, uint64_t *out_entry_pa, uint64_t *out_ba_pa,
                                 char *err_buf, size_t err_cap) {
    if (!vphone_hv_g_rom_path || !vphone_hv_g_rom_path[0]) {
        vphone_hv_set_err(err_buf, err_cap, "dfu_mode requires rom_path");
        return false;
    }
    int rom_fd = open(vphone_hv_g_rom_path, O_RDONLY);
    if (rom_fd < 0) {
        vphone_hv_set_err(err_buf, err_cap, "failed to open boot ROM image");
        return false;
    }
    struct stat st;
    if (fstat(rom_fd, &st) != 0 || st.st_size <= 0 || (uint64_t)st.st_size > VPHONE_ROM_SIZE) {
        close(rom_fd);
        vphone_hv_set_err(err_buf, err_cap, "invalid boot ROM image size");
        return false;
    }
    vphone_hv_g_rom = mmap(NULL, VPHONE_ROM_SIZE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (vphone_hv_g_rom == MAP_FAILED) {
        vphone_hv_g_rom = NULL;
        close(rom_fd);
        vphone_hv_set_err(err_buf, err_cap, "failed to allocate ROM aperture");
        return false;
    }
    size_t want = (size_t)st.st_size, got = 0;
    while (got < want) {
        ssize_t r = read(rom_fd, vphone_hv_g_rom + got, want - got);
        if (r <= 0) {
            if (r < 0 && errno == EINTR) continue;
            close(rom_fd);
            vphone_hv_set_err(err_buf, err_cap, "failed to read boot ROM image");
            return false;
        }
        got += (size_t)r;
    }
    close(rom_fd);
    sys_icache_invalidate(vphone_hv_g_rom, VPHONE_ROM_SIZE);

    if (hv_vm_map(vphone_hv_g_rom, VPHONE_ROM_BASE, VPHONE_ROM_SIZE, HV_MEMORY_READ | HV_MEMORY_EXEC) != HV_SUCCESS) {
        vphone_hv_set_err(err_buf, err_cap, "hv_vm_map(ROM) failed");
        return false;
    }

    vphone_hv_populate_platform_cfg();
    vphone_hv_mmio_init_dfu_blks();
    memset(vctx, 0, sizeof(*vctx));
    atomic_store_explicit(&vphone_hv_g_sptm_rewritten, 0, memory_order_release);
    *out_entry_pa = VPHONE_ROM_BASE;
    *out_ba_pa = 0ULL;
    return true;
}

bool vphone_hv_boot_load_direct_fw(vphone_hv_vmm_ctx_t *vctx, uint64_t *out_entry_pa, uint64_t *out_ba_pa,
                                   uint64_t *out_sep_stage, char *err_buf, size_t err_cap) {
    static const char *const k_sptm_names[] = { "sptm.raw", "sptm.im4p", "sptm.img4", NULL };
    static const char *const k_txm_names[]  = { "txm.raw", "txm.im4p", "txm.img4", NULL };
    static const char *const k_kc_names[]   = { "kc.raw", "kc.im4p", "kernelcache.img4", "kernelcache.im4p", "kernelcache", NULL };
    static const char *const k_dt_names[]   = { "dt.raw", "dt.im4p", "devicetree.img4", "DeviceTree.im4p", "DeviceTree.img4", NULL };
    static const char *const k_tc_names[]   = { "trustcache.raw", "trustcache.im4p", "trustcache.img4", "StaticTrustCache.im4p", "StaticTrustCache.img4", NULL };
    static const char *const k_rd_names[]   = { "ramdisk.raw", "ramdisk.im4p", "ramdisk.img4", NULL };

    size_t sptm_sz = 0, txm_sz = 0, kc_sz = 0, dt_sz = 0, tc_sz_raw = 0, rd_sz_raw = 0;
    uint8_t *sptm_raw = load_fw_candidates(k_sptm_names, &sptm_sz),
            *txm_raw  = load_fw_candidates(k_txm_names, &txm_sz),
            *kc_raw   = load_fw_candidates(k_kc_names, &kc_sz),
            *dt_raw   = load_fw_candidates(k_dt_names, &dt_sz),
            *tc_raw   = load_fw_candidates(k_tc_names, &tc_sz_raw),
            *rd_raw   = vphone_hv_g_boot_disk ? NULL : load_fw_candidates(k_rd_names, &rd_sz_raw);
    vphone_macho_layout_t sm, tm, km;
    if (!sptm_raw || !txm_raw || !kc_raw || !dt_raw || !tc_raw || (!vphone_hv_g_boot_disk && !rd_raw)) {
        free(sptm_raw); free(txm_raw); free(kc_raw); free(dt_raw); free(tc_raw); free(rd_raw);
        vphone_hv_set_err(err_buf, err_cap, "missing required firmware images in fw_dir");
        return false;
    }
    if (!vphone_fw_parse_macho(sptm_raw, sptm_sz, &sm) || !vphone_fw_parse_macho(txm_raw, txm_sz, &tm) || !vphone_fw_parse_macho(kc_raw, kc_sz, &km)) {
        fprintf(stderr, "[VMM] Mach-O parse failed (sptm=%zu txm=%zu kc=%zu)\n", sptm_sz, txm_sz, kc_sz);
        free(sptm_raw); free(txm_raw); free(kc_raw); free(dt_raw); free(tc_raw); free(rd_raw);
        vphone_hv_set_err(err_buf, err_cap, "Mach-O parse failed for sptm/txm/kernelcache");
        return false;
    }

    uint64_t cur = vphone_hv_g_dram_base + 0x04000000ULL, dt_slot = VPHONE_ALIGN16K((uint64_t)dt_sz + 0x40000ULL);
    uint64_t txm_ro = 0, txm_rx = 0, txm_bx = 0, kc_rx = 0, kc_bx = 0, kc_ro = 0, kc_rs = 0;
    uint64_t sptm_ro = 0, sptm_rx = 0, sptm_rw = 0, sptm_le = 0, txm_rw = 0, txm_le = 0, kc_rw = 0, kc_le = 0, rd_pa = 0;
    bool seg_ok = place_seg(&cur, txm_raw, txm_sz, tm.ro_off, tm.ro_sz, &txm_ro) &&
                  place_seg(&cur, txm_raw, txm_sz, tm.rx_off, tm.rx_sz, &txm_rx) &&
                  place_seg(&cur, txm_raw, txm_sz, tm.bx_off, tm.bx_sz, &txm_bx);
    uint64_t tc_pa = cur, tc_sz = VPHONE_ALIGN16K(8ULL + (uint64_t)tc_sz_raw);
    if (seg_ok && (!vphone_hv_valid_dram(tc_pa, (size_t)tc_sz) || tc_sz < 8ULL + (uint64_t)tc_sz_raw)) seg_ok = false;
    if (seg_ok) {
        ((uint32_t *)(vphone_hv_g_ram + (tc_pa - vphone_hv_g_dram_base)))[0] = 1U;
        ((uint32_t *)(vphone_hv_g_ram + (tc_pa - vphone_hv_g_dram_base)))[1] = 8U;
        memcpy(vphone_hv_g_ram + (tc_pa - vphone_hv_g_dram_base) + 8, tc_raw, tc_sz_raw);
        cur += tc_sz;
        seg_ok = place_seg(&cur, kc_raw, kc_sz, km.rx_off, km.rx_sz, &kc_rx) &&
                 place_seg(&cur, kc_raw, kc_sz, km.bx_off, km.bx_sz, &kc_bx) &&
                 place_seg(&cur, kc_raw, kc_sz, km.ro_off, km.ro_sz, &kc_ro) &&
                 place_seg(&cur, kc_raw, kc_sz, km.rs_off, km.rs_sz, &kc_rs);
    }
    uint64_t dt_pa = cur;
    if (seg_ok && !vphone_hv_valid_dram(dt_pa, (size_t)dt_slot)) seg_ok = false;
    if (seg_ok) {
        cur += dt_slot;
        seg_ok = place_seg(&cur, sptm_raw, sptm_sz, sm.ro_off, sm.ro_sz, &sptm_ro) &&
                 place_seg(&cur, sptm_raw, sptm_sz, sm.rx_off, sm.rx_sz, &sptm_rx) &&
                 place_seg(&cur, sptm_raw, sptm_sz, sm.rw_off, sm.rw_sz, &sptm_rw) &&
                 place_seg(&cur, sptm_raw, sptm_sz, sm.le_off, sm.le_sz, &sptm_le) &&
                 place_seg(&cur, txm_raw, txm_sz, tm.rw_off, tm.rw_sz, &txm_rw) &&
                 place_seg(&cur, txm_raw, txm_sz, tm.le_off, tm.le_sz, &txm_le) &&
                 place_seg(&cur, kc_raw, kc_sz, km.rw_off, km.rw_sz, &kc_rw) &&
                 place_seg(&cur, kc_raw, kc_sz, km.le_off, km.le_sz, &kc_le);
    }
    if (seg_ok && !vphone_hv_g_boot_disk && rd_raw) {
        uint64_t rd_slot = VPHONE_ALIGN16K((uint64_t)rd_sz_raw);
        rd_pa = cur;
        if (!vphone_hv_valid_dram(rd_pa, (size_t)rd_slot)) seg_ok = false;
        else { memcpy(vphone_hv_g_ram + (rd_pa - vphone_hv_g_dram_base), rd_raw, rd_sz_raw); cur += rd_slot; }
    }
    uint64_t ba_pa = cur;
    uint64_t sep_stage = cur + 0x4000ULL;
    uint64_t top_of_k = sep_stage + 0x400000ULL, elog_pa = vphone_hv_g_dram_base + 0x02000000ULL;
    if (!seg_ok || !vphone_hv_valid_dram(ba_pa, 0x4000ULL) || !vphone_hv_valid_dram(sep_stage, 0x400000ULL)) {
        free(sptm_raw); free(txm_raw); free(kc_raw); free(dt_raw); free(tc_raw); free(rd_raw);
        vphone_hv_set_err(err_buf, err_cap, "firmware layout exceeds guest DRAM");
        return false;
    }

    vphone_hv_patch_loaded_images(
        vctx,
        top_of_k,
        0xfffffe0000000000ULL,
        sptm_ro,
        sptm_rx,
        sm.rx_sz,
        txm_rx,
        tm.rx_sz,
        txm_bx,
        tm.bx_sz,
        kc_rx,
        km.rx_sz,
        kc_bx,
        km.bx_sz,
        km.virt_base + km.rx_off
    );
    atomic_store_explicit(&vphone_hv_g_sptm_rewritten, 1, memory_order_release);

    vphone_dt_node_t *root = vphone_dt_parse(dt_raw, dt_sz);
    if (!root) {
        free(sptm_raw); free(txm_raw); free(kc_raw); free(dt_raw); free(tc_raw); free(rd_raw);
        vphone_hv_set_err(err_buf, err_cap, "DeviceTree parse failed");
        return false;
    }
    vphone_dt_sanitize_templates(root); vphone_dt_trim_cpus(root, vphone_hv_g_smp_cpus); vphone_dt_remove_child(root, "vram");
    vphone_dt_node_t *chosen = vphone_dt_find(root, "chosen"), *mmap_n = vphone_dt_find(chosen, "memory-map"), *defs = vphone_dt_find(root, "defaults"), *mem_n = vphone_dt_find(root, "memory");
    uint64_t db = vphone_hv_g_dram_base, ecid = vphone_hv_g_ecid; uint32_t z32 = 0, dscl = vphone_hv_g_scale, cid = 0xfe01U, bid = 0x90U, sflag = atomic_load(&vphone_hv_g_use_sep) ? 1U : 0U;
    uint8_t rseed[256], cl4[192]; for (int i = 0; i < 256; i++) { rseed[i] = (uint8_t)(i ^ 0xa5); if (i < 192) cl4[i] = (uint8_t)(i ^ 0x5a); }
    uint32_t rseed_len = vphone_dt_prop_len(chosen, "random-seed");
    if (rseed_len < 64 || rseed_len > 256) rseed_len = 256;
    uint32_t cl4_len = vphone_dt_prop_len(chosen, "cl4-entropy");
    if (cl4_len < 64 || cl4_len > 192) cl4_len = 192;
    const struct { const char *k; const void *v; uint32_t s; } cp[] = {
        {"dram-base",&db,8},{"dram-size",&vphone_hv_g_dram_size,8},{"display-scale",&dscl,4},{"boot-manifest-hash",vphone_hv_g_bmh,48},{"kernel-ctrr-to-be-enabled",&z32,4},
        {"chip-id",&cid,4},{"board-id",&bid,4},{"unique-chip-id",&ecid,8},{"sepfw-load-at-boot",&sflag,4},{"protected-data-access",&sflag,4},{"random-seed",rseed,rseed_len},{"cl4-entropy",cl4,cl4_len}};
    for (size_t i = 0; i < sizeof(cp)/sizeof(cp[0]); i++) vphone_dt_set_prop(chosen, cp[i].k, cp[i].v, cp[i].s);
    if (mem_n) vphone_dt_set_range(mem_n, "reg", vphone_hv_g_dram_base, vphone_hv_g_dram_size);
    vphone_dt_populate_nvram(chosen);
    static const struct __attribute__((packed)) { uint64_t a, l; uint32_t w, s; } io[] = {
        {0x10000000ULL,0x10000000ULL,0x20000002U,0},{0x20000000ULL,0x10000000ULL,0x20000002U,0},{0x30000000ULL,0x10000000ULL,0x20000002U,0},{0x40000000ULL,0x40000000ULL,0xa0000002U,0}};
    if (defs) vphone_dt_set_prop(defs, "pmap-io-ranges", io, sizeof(io));
    const struct { const char *n; uint64_t a, b; } mr[] = {
        {"TXM-ro",txm_ro,tm.ro_sz},{"TXM-rx",txm_rx,tm.rx_sz},{"TXM-bx",txm_bx,tm.bx_sz},{"TrustCache",tc_pa,tc_sz},{"BootKC-rx",kc_rx,km.rx_sz},{"BootKC-bx",kc_bx,km.bx_sz},
        {"BootKC-ro",kc_ro,km.ro_sz},{"DeviceTree",dt_pa,dt_slot},{"SPTM-ro",sptm_ro,sm.ro_sz},{"SPTM-rx",sptm_rx,sm.rx_sz},{"SPTM-rw",sptm_rw,sm.rw_sz},{"SPTM-le",sptm_le,sm.le_sz},
        {"TXM-rw",txm_rw,tm.rw_sz},{"TXM-le",txm_le,tm.le_sz},{"BootKC-rw",kc_rw,km.rw_sz},{"BootKC-le",kc_le,km.le_sz},{"BootArgs",ba_pa,0x4000ULL},{"SEPFW",sep_stage,0x400000ULL},
        {"TXM-entry",tm.entry_va,0},{"TXM-virt",tm.virt_base,0},{"BootKC-entry",km.entry_va,0},{"BootKC-virt",km.virt_base,0},{"slide",0,0},
        {"CL4-rx",~0ULL,0},{"CL4-ro",~0ULL,0},{"CL4-rw",~0ULL,0},{"CL4-le",~0ULL,0},{"CL4-dummypage",~0ULL,0},{"CL4-entry",~0ULL,0},{"CL4-virt",~0ULL,0},
        {"AuxKC-ro",~0ULL,0},{"AuxKC-rx",~0ULL,0},{"AuxKC-rw",~0ULL,0},{"AuxKC-le",~0ULL,0}};
    for (size_t i = 0; i < sizeof(mr)/sizeof(mr[0]); i++) vphone_dt_set_range(mmap_n, mr[i].n, mr[i].a, mr[i].b);
    if (km.rs_sz) vphone_dt_set_range(mmap_n, "BootKC-rs", kc_rs, km.rs_sz);
    if (!vphone_hv_g_boot_disk) vphone_dt_set_range(mmap_n, "RAMDisk", rd_pa, rd_sz_raw); else vphone_dt_remove_prop(mmap_n, "RAMDisk");
    size_t dt_need = vphone_dt_serialize(root, NULL);
    if (dt_need > dt_slot || !vphone_hv_valid_dram(dt_pa, dt_need)) {
        vphone_dt_free(root);
        free(sptm_raw); free(txm_raw); free(kc_raw); free(dt_raw); free(tc_raw); free(rd_raw);
        vphone_hv_set_err(err_buf, err_cap, "DeviceTree serialized size exceeds reserved slot");
        return false;
    }
    size_t dt_out_len = vphone_dt_serialize(root, vphone_hv_g_ram + (dt_pa - vphone_hv_g_dram_base)); vphone_dt_free(root);
    uint8_t *ba = vphone_hv_g_ram + (ba_pa - vphone_hv_g_dram_base);
    struct __attribute__((packed)) { uint64_t ver, va, pa, sz, tok; } bah = {0x00020002ULL, 0xfffffe0000000000ULL, vphone_hv_g_dram_base, vphone_hv_g_dram_size, top_of_k};
    uint64_t dt_va = bah.va + (dt_pa - vphone_hv_g_dram_base); uint32_t dt_l32 = (uint32_t)dt_out_len;
    memcpy(ba, &bah, sizeof(bah)); memcpy(ba + 0x060, &dt_va, 8); memcpy(ba + 0x068, &dt_l32, 4);
    memcpy(ba + 0x478, &vphone_hv_g_dram_size, 8); memcpy(ba + 0x480, &elog_pa, 8);
    strncpy((char *)(ba + 0x06c), vphone_hv_g_cmdline ? vphone_hv_g_cmdline : (vphone_hv_g_boot_disk ? "rd=disk0s1 serial=3 debug=0x14e -v keepsyms=1 aprr_jit=0" : "rd=md0 serial=3 debug=0x14e -v keepsyms=1 aprr_jit=0"), 0x3ff);
    ((char *)(ba + 0x06c))[0x3ff] = '\0';
    free(sptm_raw); free(txm_raw); free(kc_raw); free(dt_raw); free(tc_raw); free(rd_raw);
    *out_entry_pa = sptm_ro + (sm.entry_va - sm.virt_base);
    *out_ba_pa = ba_pa;
    *out_sep_stage = sep_stage;
    return true;
}
