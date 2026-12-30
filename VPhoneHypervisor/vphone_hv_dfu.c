#define _DARWIN_C_SOURCE
#include "vphone_hv_main_internal.h"

#include <pthread.h>
#include <stdio.h>
#include <string.h>

static pthread_mutex_t g_handoff_lock = PTHREAD_MUTEX_INITIALIZER;

typedef struct {
    bool found;
    uint64_t sptm_ro;
    uint64_t sptm_rx, sptm_rx_sz;
    uint64_t txm_rx,  txm_rx_sz;
    uint64_t txm_bx,  txm_bx_sz;
    uint64_t kc_ro,   kc_ro_sz;
    uint64_t kc_rx,   kc_rx_sz;
    uint64_t kc_bx,   kc_bx_sz;
    uint64_t kc_virt;
    uint64_t slide;
} adt_mmap_t;

static bool adt_walk_rec(const uint8_t *buf, size_t len, size_t *off, unsigned depth, bool in_chosen, adt_mmap_t *out) {
    if (depth > 64U || *off + 8 > len) return false;
    uint32_t np = 0, nc = 0;
    memcpy(&np, buf + *off, 4);
    memcpy(&nc, buf + *off + 4, 4);
    *off += 8;

    size_t props_start = *off;
    bool is_chosen = false, is_mmap = false;
    for (uint32_t i = 0; i < np; i++) {
        if (*off + 36 > len) return false;
        char pname[33];
        memcpy(pname, buf + *off, 32);
        pname[32] = '\0';
        uint32_t raw_len = 0;
        memcpy(&raw_len, buf + *off + 32, 4);
        *off += 36;
        uint32_t rl = raw_len & 0x7fffffffU;
        size_t pad = (size_t)VPHONE_ALIGN4(rl);
        if (pad > len - *off) return false;
        if (strcmp(pname, "name") == 0 && rl > 0) {
            if (!in_chosen && depth == 1U && rl >= 6 && strncmp((const char *)(buf + *off), "chosen", rl) == 0)
                is_chosen = true;
            else if (in_chosen && rl >= 10 && strncmp((const char *)(buf + *off), "memory-map", rl) == 0)
                is_mmap = true;
        }
        *off += pad;
    }

    if (is_mmap) {
        size_t p = props_start;
        for (uint32_t i = 0; i < np; i++) {
            char pname[33];
            memcpy(pname, buf + p, 32);
            pname[32] = '\0';
            uint32_t raw_len = 0;
            memcpy(&raw_len, buf + p + 32, 4);
            p += 36;
            uint32_t rl = raw_len & 0x7fffffffU;
            size_t pad = (size_t)VPHONE_ALIGN4(rl);
            uint64_t a = 0, b = 0;
            if (rl >= 8) memcpy(&a, buf + p, 8);
            if (rl >= 16) memcpy(&b, buf + p + 8, 8);
            if      (strcmp(pname, "SPTM-ro") == 0 && rl >= 16)     { out->sptm_ro = a; }
            else if (strcmp(pname, "SPTM-rx") == 0 && rl >= 16)     { out->sptm_rx = a; out->sptm_rx_sz = b; }
            else if (strcmp(pname, "TXM-rx") == 0 && rl >= 16)      { out->txm_rx  = a; out->txm_rx_sz  = b; }
            else if (strcmp(pname, "TXM-bx") == 0 && rl >= 16)      { out->txm_bx  = a; out->txm_bx_sz  = b; }
            else if (strcmp(pname, "BootKC-ro") == 0 && rl >= 16)   { out->kc_ro   = a; out->kc_ro_sz   = b; }
            else if (strcmp(pname, "BootKC-rx") == 0 && rl >= 16)   { out->kc_rx   = a; out->kc_rx_sz   = b; }
            else if (strcmp(pname, "BootKC-bx") == 0 && rl >= 16)   { out->kc_bx   = a; out->kc_bx_sz   = b; }
            else if (strcmp(pname, "BootKC-virt") == 0 && rl >= 8)  { out->kc_virt = a; }
            else if (strcmp(pname, "slide") == 0 && rl >= 8)        { out->slide   = a; }
            p += pad;
        }
        out->found = true;
        return true;
    }

    for (uint32_t i = 0; i < nc; i++) {
        if (!adt_walk_rec(buf, len, off, depth + 1U, is_chosen, out)) return false;
        if (out->found) return true;
    }
    return true;
}

static bool adt_read_memory_map(const uint8_t *buf, size_t len, adt_mmap_t *out) {
    memset(out, 0, sizeof(*out));
    if (!buf || len < 8) return false;
    size_t off = 0;
    return adt_walk_rec(buf, len, &off, 0U, false, out) && out->found;
}

static bool probe_boot_args_candidate(
    uint64_t pa,
    adt_mmap_t *out_mm,
    uint64_t *out_va_base,
    uint64_t *out_phys_base,
    uint64_t *out_tok,
    uint64_t *out_dt_pa,
    uint32_t *out_dt_len
) {
    if ((pa & 7ULL) != 0ULL) return false;
    const uint8_t *ba = vphone_hv_gpa_to_host_const(pa, 0x490);
    if (!ba) return false;
    uint32_t ver_rev = 0, dt_len = 0;
    uint64_t va_base = 0, phys_base = 0, mem_sz = 0, tok = 0, dt_va = 0;
    memcpy(&ver_rev,   ba + 0x00, 4);
    if ((ver_rev >> 16) != 2U || (ver_rev & 0xffffU) < 2U || (ver_rev & 0xffffU) > 4U) return false;
    memcpy(&va_base,   ba + 0x08, 8);
    memcpy(&phys_base, ba + 0x10, 8);
    memcpy(&mem_sz,    ba + 0x18, 8);
    memcpy(&tok,       ba + 0x20, 8);
    memcpy(&dt_va,     ba + 0x60, 8);
    memcpy(&dt_len,    ba + 0x68, 4);
    if (phys_base < VPHONE_SRAM_BASE || phys_base >= vphone_hv_g_dram_base + vphone_hv_g_dram_size) return false;
    if (mem_sz == 0ULL || mem_sz > vphone_hv_g_dram_size + VPHONE_SRAM_SIZE) return false;
    if (va_base == 0ULL || dt_va < va_base || dt_len < 64U || dt_len > 16U * 1024U * 1024U) return false;
    uint64_t dt_pa = phys_base + (dt_va - va_base);
    const uint8_t *dt_ptr = vphone_hv_gpa_to_host_const(dt_pa, dt_len);
    if (!dt_ptr) return false;
    if (tok < phys_base || tok > vphone_hv_g_dram_base + vphone_hv_g_dram_size) return false;
    adt_mmap_t mm;
    if (!adt_read_memory_map(dt_ptr, dt_len, &mm)) return false;
    if (mm.sptm_rx == 0ULL || mm.sptm_rx_sz == 0ULL || !vphone_hv_valid_dram(mm.sptm_rx, (size_t)mm.sptm_rx_sz)) return false;
    if (mm.kc_rx == 0ULL || mm.kc_rx_sz == 0ULL || !vphone_hv_valid_dram(mm.kc_rx, (size_t)mm.kc_rx_sz)) return false;
    *out_mm = mm;
    *out_va_base = va_base;
    *out_phys_base = phys_base;
    *out_tok = tok;
    *out_dt_pa = dt_pa;
    *out_dt_len = dt_len;
    return true;
}

bool vphone_hv_intercept_ibec_sptm_handoff(vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint64_t pc) {
    pthread_mutex_lock(&g_handoff_lock);
    if (atomic_load_explicit(&vphone_hv_g_sptm_rewritten, memory_order_acquire)) {
        pthread_mutex_unlock(&g_handoff_lock);
        return true;
    }

    uint64_t ba_pa = 0, va_base = 0, phys_base = 0, top_of_k = 0, dt_pa = 0;
    uint32_t dt_len = 0;
    adt_mmap_t mm;
    memset(&mm, 0, sizeof(mm));

    static const int cand_regs[] = { 0, 1, 2, 3, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28 };
    for (size_t i = 0; i < sizeof(cand_regs) / sizeof(cand_regs[0]) && !ba_pa; i++) {
        uint64_t rv = 0;
        hv_vcpu_get_reg(vcpu, (hv_reg_t)(HV_REG_X0 + cand_regs[i]), &rv);
        uint64_t pa = rv;
        if (rv >= 0xfffffe0000000000ULL) pa = vphone_hv_guest_va_to_pa_raw(vcpu, 0, rv);
        if (probe_boot_args_candidate(pa, &mm, &va_base, &phys_base, &top_of_k, &dt_pa, &dt_len)) {
            ba_pa = pa;
        }
    }
    if (!ba_pa && vphone_hv_g_ram) {
        for (uint64_t off = 0; off + 0x490 <= vphone_hv_g_dram_size; off += VPHONE_PAGE_SZ) {
            uint32_t hdr = 0;
            memcpy(&hdr, vphone_hv_g_ram + off, 4);
            if ((hdr >> 16) != 2U || (hdr & 0xffffU) < 2U || (hdr & 0xffffU) > 4U) continue;
            uint64_t cand = vphone_hv_g_dram_base + off;
            if (probe_boot_args_candidate(cand, &mm, &va_base, &phys_base, &top_of_k, &dt_pa, &dt_len)) {
                ba_pa = cand;
                break;
            }
        }
    }
    if (!ba_pa) {
        pthread_mutex_unlock(&g_handoff_lock);
        return false;
    }

    /* Append serial=3 to BootArgs.CommandLine if not already present. */
    uint8_t *ba = vphone_hv_gpa_to_host(ba_pa, 0x490);
    char *cmdline = (char *)(ba + 0x06c);
    size_t clen = strnlen(cmdline, 0x3ff);
    cmdline[clen] = '\0';
    if (!strstr(cmdline, "serial=")) {
        const char *add = (clen > 0) ? " serial=3" : "serial=3";
        size_t alen = strlen(add);
        if (clen + alen <= 0x3ff) { memcpy(cmdline + clen, add, alen + 1); clen += alen; }
    }

    /* Derive BootKC-rx VA from Mach-O header in BootKC-ro when available. */
    uint64_t kc_rx_va = (mm.kc_virt ? mm.kc_virt : 0xfffffe0007004000ULL) + mm.slide;
    if (mm.kc_ro && mm.kc_ro_sz && vphone_hv_valid_dram(mm.kc_ro, (size_t)mm.kc_ro_sz)) {
        vphone_macho_layout_t km;
        const uint8_t *kc_ro_ptr = vphone_hv_g_ram + (mm.kc_ro - vphone_hv_g_dram_base);
        if (vphone_fw_parse_macho(kc_ro_ptr, (size_t)mm.kc_ro_sz, &km)) {
            uint64_t base_va = mm.kc_virt ? mm.kc_virt : km.virt_base;
            kc_rx_va = base_va + km.rx_off;
            if (mm.kc_virt == km.virt_base) kc_rx_va += mm.slide;
            vphone_hv_phyrw_extract_kernel_info(
                kc_ro_ptr, (size_t)mm.kc_ro_sz, &km,
                mm.kc_ro, mm.kc_rx, mm.kc_bx, 0ULL, 0ULL, 0ULL,
                &vphone_hv_g_kernel_info
            );
            vphone_hv_g_kernel_info.boot_slide = mm.slide;
            vphone_hv_g_kernel_info.has_boot_slide = true;
        }
    }

    vphone_hv_patch_loaded_images(
        vctx,
        top_of_k,
        va_base - (phys_base - vphone_hv_g_dram_base),
        mm.sptm_ro,
        mm.sptm_rx,
        mm.sptm_rx_sz,
        mm.txm_rx,
        mm.txm_rx_sz,
        mm.txm_bx,
        mm.txm_bx_sz,
        mm.kc_rx,
        mm.kc_rx_sz,
        mm.kc_bx,
        mm.kc_bx_sz,
        kc_rx_va
    );
    if (vphone_hv_g_dfu_mode && vphone_hv_g_dram_size > 0x00a00000ULL) {
        (void)hv_vm_protect(
            vphone_hv_g_dram_base + 0x00a00000ULL,
            vphone_hv_g_dram_size - 0x00a00000ULL,
            HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC
        );
    }
    atomic_store_explicit(&vphone_hv_g_sptm_rewritten, 1, memory_order_release);
    fprintf(
        stderr,
        "[VMM] iBEC -> SPTM handoff intercepted at PC=0x%llx: ba=0x%llx phys=0x%llx va=0x%llx dt=0x%llx(%uB) "
        "SPTM-rx=0x%llx(%lluK) TXM-rx=0x%llx(%lluK) BootKC-rx=0x%llx(%lluK) slide=0x%llx cmdline=\"%s\"\n",
        (unsigned long long)pc,
        (unsigned long long)ba_pa,
        (unsigned long long)phys_base,
        (unsigned long long)va_base,
        (unsigned long long)dt_pa,
        dt_len,
        (unsigned long long)mm.sptm_rx,
        (unsigned long long)(mm.sptm_rx_sz >> 10),
        (unsigned long long)mm.txm_rx,
        (unsigned long long)(mm.txm_rx_sz >> 10),
        (unsigned long long)mm.kc_rx,
        (unsigned long long)(mm.kc_rx_sz >> 10),
        (unsigned long long)mm.slide,
        cmdline
    );
    pthread_mutex_unlock(&g_handoff_lock);
    return true;
}

bool vphone_hv_try_handoff_and_rewrite_pc(vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint64_t pc) {
    uint64_t pc_pa = vphone_hv_guest_va_to_pa_raw(vcpu, vphone_hv_t_cpu->gxf.guest_ttbr0_el1, pc);
    const uint8_t *ip = vphone_hv_gpa_to_host_const(pc_pa, 4);
    uint32_t orig_insn = 0, new_insn = 0;
    if (ip) memcpy(&orig_insn, ip, 4);
    if (!vphone_hv_intercept_ibec_sptm_handoff(vctx, vcpu, pc)) return false;
    ip = vphone_hv_gpa_to_host_const(pc_pa, 4);
    if (ip) memcpy(&new_insn, ip, 4);
    return new_insn != orig_insn;
}

void vphone_hv_populate_platform_cfg(void) {
    memset(vphone_hv_g_sv_buf, 0, sizeof(vphone_hv_g_sv_buf));
    memset(vphone_hv_g_bmeas_buf, 0, sizeof(vphone_hv_g_bmeas_buf));
    uint32_t ver = 2U;
    uint32_t prod = 1U;
    uint32_t sec = 1U;
    uint32_t board_id = 0x90U;
    uint32_t ecid_lo = (uint32_t)(vphone_hv_g_ecid & 0xffffffffULL);
    uint32_t ecid_hi = (uint32_t)(vphone_hv_g_ecid >> 32);
    uint32_t sec_dom = 1U;
    uint32_t boot_cfg = 1U;
    uint32_t force_dfu = vphone_hv_g_dfu_mode ? 1U : 0U;
    memcpy(vphone_hv_g_sv_buf + 0x00, &ver, 4);
    memcpy(vphone_hv_g_sv_buf + 0x04, &vphone_hv_g_smp_cpus, 4);
    memcpy(vphone_hv_g_sv_buf + 0x08, &prod, 4);
    memcpy(vphone_hv_g_sv_buf + 0x0c, &sec, 4);
    memcpy(vphone_hv_g_sv_buf + 0x10, &board_id, 4);
    memcpy(vphone_hv_g_sv_buf + 0x18, &ecid_lo, 4);
    memcpy(vphone_hv_g_sv_buf + 0x1c, &ecid_hi, 4);
    memcpy(vphone_hv_g_sv_buf + 0x20, &vphone_hv_g_dram_size, 8);
    memcpy(vphone_hv_g_sv_buf + 0x28, &force_dfu, 4);
    memcpy(vphone_hv_g_sv_buf + 0x2c, &sec_dom, 4);
    memcpy(vphone_hv_g_sv_buf + 0x30, &boot_cfg, 4);
    memcpy(vphone_hv_g_sv_buf + 0x34, &force_dfu, 4);
    for (uint32_t c = 0; c < vphone_hv_g_smp_cpus && c < 32U; c++) {
        memcpy(vphone_hv_g_sv_buf + 0x100 + c * 4U, &c, 4);
    }
    snprintf((char *)(vphone_hv_g_sv_buf + 0x500), 32, "F2LVPHONE001");
    snprintf((char *)(vphone_hv_g_sv_buf + 0x520), 32, "LL/A");
    snprintf((char *)(vphone_hv_g_sv_buf + 0x540), 32, "VPHONE01");
    snprintf((char *)(vphone_hv_g_sv_buf + 0x5c8), 64, "vresearch101ap");
}
