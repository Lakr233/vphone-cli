#pragma once

#include "vphone_hv.h"
#include "vphone_hv_avp_accel.h"
#include "vphone_hv_embed.h"
#include "vphone_hv_gdb.h"
#include "vphone_hv_host_link.h"
#include "vphone_hv_periph.h"
#include "vphone_hv_qos.h"
#include "vphone_hv_ui.h"
#include "vphone_hv_usb.h"

#include <mach/mach.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define ROOT_EPOCH_SZ   1024U
#define VA_RING_SZ      16384U
#define VPHONE_VA_RING_TABLE_OP 0x80000000U
#define MAX_S3_DESCS    1024U
#define MAX_SW_BPS      64U
#define ROOT_CACHE_SETS 256U
#define ROOT_CACHE_WAYS 4U

enum {
    TLBI_NONE    = 0,
    TLBI_VA      = 1, /* local:     TLBI VAE1, X0 (asid | va>>12) */
    TLBI_ASID    = 2, /* local:     TLBI ASIDE1, X0 (asid) */
    TLBI_ALL     = 3, /* local:     TLBI VMALLE1 */
    TLBI_VAA_IS  = 4, /* broadcast: TLBI VAAE1IS, X0 (va>>12, all ASIDs) */
    TLBI_ASID_IS = 5, /* broadcast: TLBI ASIDE1IS, X0 (asid) */
    TLBI_ALL_IS  = 6, /* broadcast: TLBI VMALLE1IS */
};
enum { RW_ERET = 1, RW_SVC = 2, RW_VBAR = 4, RW_S3 = 8, RW_EXC = 16, RW_PAN = 32, RW_TTBR0 = 64 };

typedef struct {
    int guarded, in_gl0, virt_pan, want_el0_nopac, hw_pac_off;
    uint8_t deferred_tlbi;
    uint32_t genter_imm;
    bool pending_tlbi_restore_x0;
    bool pending_tlbi_stub; /* The TLBI stub is running. Its return PC cannot tell: an app can be at PC 0. */
    uint64_t genter_ret_pc, sp_gl1, normal_vbar_el1, sctlr_tscxt, el1_saved[6], sprr_perm_el0, sprr_perm_el1, normal_sprr_perm_el0, normal_sprr_perm_el1, hw_sprr0, hw_sprr1,
             guest_ttbr0_el1, active_shadow_guest_l1, active_shadow_root_pa, deferred_tlbi_va, pending_tlbi_ret_pc, pending_tlbi_cpsr, pending_tlbi_x0, s3_shadow[8][16][8];
} vphone_hv_gxf_state_t;

typedef struct {
    uint64_t guest_l1, shadow_root, root_epoch, nested_full_seq, va_seq, root_va_seq, shared_va_seq, arena_gen, sprr_gen, sprr0, sprr1;
} vphone_hv_root_cache_ent_t;

/* What brought a CPU into GXF, and which exceptions it took there. Every CPU counts its own, so plain adds do.
 * An interrupt that the GIC gives to XNU outside GXF causes no exit, and nothing here can count it. */
#define VPHONE_SPTM_OP_STATS    128U
#define VPHONE_SPTM_GROUP_STATS 32U
typedef struct {
    uint64_t op[VPHONE_SPTM_OP_STATS];       /* GENTER #0, table 0 of domain 0: by X16[15:0] */
    uint64_t table[VPHONE_SPTM_GROUP_STATS]; /* GENTER #0, another table of domain 0: by X16[47:32] */
    uint64_t domain[VPHONE_SPTM_GROUP_STATS]; /* GENTER #0, another domain: by X16[55:48] */
    uint64_t entry[VPHONE_SPTM_GROUP_STATS]; /* GENTER #0 that is not a call (a resume or an acknowledgement): by X16[63:56] */
    uint64_t imm[32];                        /* GENTER #1 to #31 */
    uint64_t vector[16];                     /* exceptions taken inside GXF: by slot of VBAR_GL1 */
} vphone_hv_call_stats_t;

typedef struct {
    uint32_t cpu_id; hv_vcpu_t vcpu; hv_vcpu_exit_t *ex; vphone_hv_gxf_state_t gxf; vphone_shadow_t *shadow;
    vphone_hv_root_cache_ent_t root_cache[ROOT_CACHE_SETS][ROOT_CACHE_WAYS];
    uint8_t root_cache_rr[ROOT_CACHE_SETS];
    /* Per-16-bit-ASID local TLB root tracking: (asid_tlb_epoch << 16) | root_tag. */
    uint32_t asid_tlb_state[65536];
    uint16_t asid_tlb_epoch;
    uint64_t asid_arena_gen;
    uint32_t pending_op; uint64_t pending_x0, pending_x1, pending_x2, pending_x3, pending_x16;
    uint64_t hw_dbgwvr2;
    bool hw_dbgwvr2_valid;
    uint64_t tlbi_taken_seq[VPHONE_MAX_AP_CPUS];
    uint64_t last_root_epoch, last_nested_full_seq, last_va_seq, last_root_va_seq, last_shared_va_seq, last_sprr0, last_sprr1, sprr_gen, tlbi_stub_tt1, hvc_cnt, mmio_cnt, genter_cnt, gexit_cnt, eret_cnt, vbar_cnt, ttbr0_wr_cnt, ttbr0_rd_cnt;
    uint64_t sctlr_wr_cnt, sctlr_rd_cnt, exc_reg_cnt, pan_cnt, txm_svc_cnt, uart_putc_cnt, tlbi_stub_cnt, el0_ec0_cnt, nopac_cnt, s3_hvc_cnt, el0_x1_cnt, el0_gfni_cnt;
    uint64_t s3_desc_hits[MAX_S3_DESCS];
    vphone_hv_call_stats_t calls;
    vphone_gdb_vcpu_regs_t gdb_regs;
    bool gdb_regs_dirty, stepping;
    uint64_t saved_mdscr;
} vphone_hv_ap_cpu_t;

typedef struct {
    uint64_t cur_sprr0;     /* +0x00: guarded ? sprr_perm_el0 : normal_sprr_perm_el0 */
    uint64_t normal_sprr0;  /* +0x08: normal_sprr_perm_el0 */
    uint64_t guest_ttbr0;   /* +0x10: guest_ttbr0_el1 */
    uint64_t s3_c15_c3_0;   /* +0x18: s3_shadow[6][3][0] */
    uint64_t cur_sprr1;     /* +0x20: guarded ? sprr_perm_el1 : normal_sprr_perm_el1 */
    uint64_t sctlr_bic;     /* +0x28: synthetic SCTLR_EL1 bits hidden from guest MRS */
    uint64_t sctlr_orr;     /* +0x30: virtualized SCTLR_EL1 bits (e.g. guest TSCXT) */
    uint64_t pad;           /* +0x38..0x3f: 64B cacheline stride (lsl #6) */
} vphone_hv_fast_vcpu_t;

#define VPHONE_FAST_STATE_SZ ((size_t)VPHONE_MAX_AP_CPUS * sizeof(vphone_hv_fast_vcpu_t))

typedef struct {
    uint64_t top_of_k, va_base, sptm_ro_pa, sptm_rx_pa, kc_rx_va;
    uint64_t tlbi_stub_pa, tlbi_stub_va, nopac_vbar_pa, nopac_vbar_va;
    uint64_t el0_ec0_fallback_va, el0_ec0_hvc_va, sep_stage_pa;
    uint64_t kc_fast_state_pa, sptm_fast_state_pa;
    vphone_dyn_hooks_t hooks;
} vphone_hv_vmm_ctx_t;

#define VPHONE_TLBI_STUB_SZ 120U

/* For a state that comes from a snapshot. Its pending_tlbi_stub does not count: snapshots saved before the flag
 * was there have 0 in its place, and a damaged one can have any byte. The PC tells, because nothing but
 * vphone_hv_arm_tlbi_or_jump sends a CPU into the stub, and the CPU leaves it only with HVC #0x5057. */
static inline void vphone_hv_gxf_after_load(vphone_hv_gxf_state_t *gxf, const vphone_hv_vmm_ctx_t *vctx, uint64_t pc) {
    gxf->pending_tlbi_stub = vctx->tlbi_stub_pa != 0ULL && pc - vctx->tlbi_stub_va < VPHONE_TLBI_STUB_SZ;
}

/* ---------- Shared Engine Globals (defined in vphone_hv_main.c) ---------- */
extern const char *vphone_hv_g_fw_dir, *vphone_hv_g_disk_path, *vphone_hv_g_cmdline, *vphone_hv_g_png_path,
                  *vphone_hv_g_bench_json_path,
                  *vphone_hv_g_vsock_sock, *vphone_hv_g_camera_sock, *vphone_hv_g_usb_sock, *vphone_hv_g_usbmuxd_sock,
                  *vphone_hv_g_sep_storage_path, *vphone_hv_g_opensep_path, *vphone_hv_g_config_path,
                  *vphone_hv_g_rom_path, *vphone_hv_g_nvram_path,
                  *vphone_hv_g_virtio_fs_tag, *vphone_hv_g_virtio_fs_path, *vphone_hv_g_snapshot_load_dir,
                  *vphone_hv_g_shader_cache_path;
extern _Atomic int vphone_hv_g_fast_nopac_armed;
extern atomic_uint_fast64_t vphone_hv_g_fast_nopac_normal_vbar;
extern _Atomic uint32_t vphone_hv_g_saved_q0_off; /* 0: not looked for yet, UINT32_MAX: not found */
extern mach_port_t vphone_hv_g_ram_entry; /* guest DRAM: a ledger-tagged memory entry */
extern uint8_t *vphone_hv_g_external_ram;
extern uint64_t vphone_hv_g_external_ram_size;
extern mach_port_t vphone_hv_g_external_ram_entry;
extern bool vphone_hv_g_external_ram_prepopulated;
extern bool vphone_hv_g_external_disk_snapshot;
bool vphone_hv_snapshot_has_external_ram_flag(const char *snap_dir);
/* Maps [off, off + len) of guest DRAM: over `addr`, or anywhere when `addr` is NULL. MAP_FAILED
 * when it fails. */
void *vphone_hv_ram_map(void *addr, size_t len, uint64_t off);
/* Allocates guest DRAM and, on a snapshot load, reads ram.base into it. NULL with the reason in err_buf. */
uint8_t *vphone_hv_alloc_ram(uint64_t size, char *err_buf, size_t err_cap);
extern uint8_t vphone_hv_g_mac[6];
extern vphone_host_link_config_t vphone_hv_g_host_link;
extern uint32_t vphone_hv_g_smp_cpus, vphone_hv_g_width, vphone_hv_g_height, vphone_hv_g_ppi, vphone_hv_g_scale, vphone_hv_g_refresh_hz;
extern uint64_t vphone_hv_g_dram_base, vphone_hv_g_dram_size, vphone_hv_g_min_dram_size, vphone_hv_g_ecid, vphone_hv_g_boot_cntvct;
extern int vphone_hv_g_wd_sec, vphone_hv_g_net_fd, vphone_hv_g_gdb_port;
typedef struct {
    uint64_t unslid_kernel_base;
    uint64_t unslid_kc_base;
    uint64_t boot_kernel_pa;
    uint64_t boot_kc_pa;
    uint8_t  kernel_uuid[16];
    bool     has_uuid;
} vphone_hv_kernel_info_t;

extern bool vphone_hv_g_boot_disk, vphone_hv_g_dfu_mode, vphone_hv_g_use_pci, vphone_hv_g_use_pg, vphone_hv_g_sepos_preboot, vphone_hv_g_verbose,
            vphone_hv_g_disk_explicit, vphone_hv_g_headless, vphone_hv_g_enable_stdin_rx, vphone_hv_g_close_net_fd, vphone_hv_g_disable_balloon,
            vphone_hv_g_disable_keyboard, vphone_hv_g_ac_power_only, vphone_hv_g_snap_restoring, vphone_hv_g_no_aot_cache, vphone_hv_g_phys_rw;
extern vphone_hv_kernel_info_t vphone_hv_g_kernel_info;
extern atomic_uint_fast64_t vphone_hv_g_observed_kernel_slide;
extern atomic_bool vphone_hv_g_has_observed_kernel_slide;
extern bool vphone_hv_g_aot_cache_hit;
extern bool vphone_hv_g_nvram_saved; /* the kernel was given the banks in nvram.bin */
extern uint64_t vphone_hv_g_t_boot_start, vphone_hv_g_t_fw_loaded;
extern atomic_uint_fast64_t vphone_hv_g_t_first_uart, vphone_hv_g_t_mount_root, vphone_hv_g_t_launchd;
extern const vphone_hv_vmm_ctx_t *vphone_hv_g_active_vctx;
extern bool vphone_hv_g_has_csv2_2, vphone_hv_g_has_dbg45, vphone_hv_g_has_amair, vphone_hv_g_has_afsr0, vphone_hv_g_has_afsr1, vphone_hv_g_has_mdccint;
extern bool vphone_hv_g_has_scxtnum0;
extern bool vphone_hv_g_has_scxtnum1;
extern bool vphone_hv_g_has_host_tlbi;
extern bool vphone_hv_g_host_tlbi_all;
extern bool vphone_hv_g_hw_regs_probed;

static inline bool vphone_hv_afsr1_backs_aspsr(void) {
    return !vphone_hv_g_has_afsr0 && !vphone_hv_g_has_mdccint && vphone_hv_g_has_afsr1;
}

static inline bool vphone_hv_amair_backs_aspsr(void) {
    return !vphone_hv_g_has_afsr0 && !vphone_hv_g_has_mdccint &&
           !vphone_hv_g_has_afsr1 && vphone_hv_g_has_amair;
}

static inline bool vphone_hv_amair_backs_sprr1(void) {
    return vphone_hv_g_has_amair && !vphone_hv_amair_backs_aspsr();
}

static inline bool vphone_hv_scxt1_backs_sprr1(void) {
    return vphone_hv_g_has_dbg45 && vphone_hv_g_has_scxtnum1 && !vphone_hv_amair_backs_sprr1();
}

static inline bool vphone_hv_scxt1_backs_ttbr0(void) {
    return vphone_hv_g_has_dbg45 && vphone_hv_g_has_scxtnum1 && vphone_hv_amair_backs_sprr1();
}
uint32_t vphone_hv_snap_current_hw_regs_mask(void);
extern atomic_int vphone_hv_g_use_sep, vphone_hv_g_wd_fired, vphone_hv_g_clean_exit, vphone_hv_g_reboot_requested, vphone_hv_g_sep_ie_pulsed, vphone_hv_g_sptm_rewritten;
extern vphone_blkio_options_t vphone_hv_g_disk_io;
extern uint8_t vphone_hv_g_bmh[48];
extern uint8_t *vphone_hv_g_ram, *vphone_hv_g_rom, vphone_hv_g_sv_buf[0x100000], vphone_hv_g_bmeas_buf[0x4000];

extern vphone_pci_bus_t *vphone_hv_g_pci;
extern vphone_pg_bridge_t *vphone_hv_g_pg;
extern vphone_sep_t *vphone_hv_g_sep;
extern vphone_smp_t *vphone_hv_g_smp;
extern vphone_pl011_t *vphone_hv_g_pl011;
extern vphone_pl061_t *vphone_hv_g_pl061;
extern vphone_gdb_t *vphone_hv_g_gdb;
extern vphone_usb_t *vphone_hv_g_usb;
extern vphone_pci_dev_t *vphone_hv_g_usb_dev;
extern vphone_pci_power_t *vphone_hv_g_power;

extern hv_vcpu_t vphone_hv_g_ap_vcpus[VPHONE_MAX_AP_CPUS];
extern atomic_int vphone_hv_g_ap_active[VPHONE_MAX_AP_CPUS];
extern atomic_uint_fast64_t vphone_hv_g_ap_active_l1[VPHONE_MAX_AP_CPUS];
extern atomic_uint_fast64_t vphone_hv_g_psci_on_cnt, vphone_hv_g_wfi_cnt, vphone_hv_g_uart_w_cnt, vphone_hv_g_tlbi_cnt, vphone_hv_g_irq_raised_cnt;
extern uint32_t vphone_hv_g_s3_descs[MAX_S3_DESCS], vphone_hv_g_s3_desc_cnt;
extern vphone_hv_ap_cpu_t vphone_hv_g_cpu_ctxs[VPHONE_MAX_AP_CPUS];
extern __thread vphone_hv_ap_cpu_t *vphone_hv_t_cpu;

/* ---------- Shared MMU Epoch / Ring State (defined in vphone_hv_mmu.c) ---------- */
extern atomic_uint_fast64_t vphone_hv_g_root_epoch[ROOT_EPOCH_SZ];
extern atomic_uint_fast64_t vphone_hv_g_root_va_pending[ROOT_EPOCH_SZ];
extern atomic_uint_fast64_t vphone_hv_g_root_va_done[ROOT_EPOCH_SZ];
extern atomic_uint_fast64_t vphone_hv_g_shared_va_pending;
extern atomic_uint_fast64_t vphone_hv_g_shared_va_done;
extern atomic_uint_fast64_t vphone_hv_g_nested_full_seq;
extern atomic_uint_fast64_t vphone_hv_g_va_seq;
extern atomic_uint_fast8_t vphone_hv_g_is_nested_pmap[ROOT_EPOCH_SZ];
extern atomic_int vphone_hv_g_ap_in_gxf[VPHONE_MAX_AP_CPUS];

/* ---------- Shared Inline Helpers ---------- */
static inline bool vphone_hv_valid_dram(uint64_t pa, size_t len) {
    return vphone_hv_g_ram != NULL && pa >= vphone_hv_g_dram_base && len <= vphone_hv_g_dram_size &&
           (pa - vphone_hv_g_dram_base) <= vphone_hv_g_dram_size - len;
}

static inline uint8_t *vphone_hv_gpa_to_host(uint64_t gpa, size_t len) {
    return vphone_hv_valid_dram(gpa, len) ? vphone_hv_g_ram + (gpa - vphone_hv_g_dram_base) : NULL;
}

static inline const uint8_t *vphone_hv_gpa_to_host_const(uint64_t gpa, size_t len) {
    uint8_t *rw = vphone_hv_gpa_to_host(gpa, len);
    if (rw) return rw;
    if (vphone_hv_g_rom && gpa >= VPHONE_ROM_BASE && len <= VPHONE_ROM_SIZE &&
        (gpa - VPHONE_ROM_BASE) <= VPHONE_ROM_SIZE - len)
        return vphone_hv_g_rom + (gpa - VPHONE_ROM_BASE);
    return NULL;
}

static inline uint32_t vphone_hv_epoch_idx(uint64_t pa) {
    return (uint32_t)(((pa >> 14) * 11400714819323198485ULL) & (ROOT_EPOCH_SZ - 1U));
}

static inline uint64_t vphone_hv_get_gpr(int r) {
    uint64_t v = 0;
    if (r != 31) hv_vcpu_get_reg(vphone_hv_t_cpu->vcpu, (hv_reg_t)(HV_REG_X0 + r), &v);
    return v;
}

static inline void vphone_hv_set_gpr(int r, uint64_t v) {
    if (r != 31) hv_vcpu_set_reg(vphone_hv_t_cpu->vcpu, (hv_reg_t)(HV_REG_X0 + r), v);
}

static inline void vphone_hv_sync_fast_vcpu_state(uint32_t cpu_id, const vphone_hv_gxf_state_t *gxf) {
    if (!gxf || cpu_id >= VPHONE_MAX_AP_CPUS || !vphone_hv_g_active_vctx || !vphone_hv_g_ram) return;
    vphone_hv_fast_vcpu_t slot = {
        .cur_sprr0    = gxf->guarded ? gxf->sprr_perm_el0 : gxf->normal_sprr_perm_el0,
        .normal_sprr0 = gxf->normal_sprr_perm_el0,
        .guest_ttbr0  = gxf->guest_ttbr0_el1,
        .s3_c15_c3_0  = gxf->s3_shadow[6][3][0],
        .cur_sprr1    = gxf->guarded ? gxf->sprr_perm_el1 : gxf->normal_sprr_perm_el1,
        .sctlr_bic    = (gxf->want_el0_nopac ? 0xc8002000ULL : 0ULL) |
                        (vphone_hv_g_has_scxtnum0 ? (1ULL << 20) : 0ULL),
        .sctlr_orr    = vphone_hv_g_has_scxtnum0 ? (gxf->sctlr_tscxt & (1ULL << 20)) : 0ULL,
    };
    uint64_t off = (uint64_t)cpu_id * sizeof(vphone_hv_fast_vcpu_t);
    uint64_t kpa = vphone_hv_g_active_vctx->kc_fast_state_pa;
    if (kpa && vphone_hv_valid_dram(kpa + off, sizeof(slot))) {
        memcpy(vphone_hv_g_ram + ((kpa + off) - vphone_hv_g_dram_base), &slot, sizeof(slot));
    }
    uint64_t spa = vphone_hv_g_active_vctx->sptm_fast_state_pa;
    if (spa && vphone_hv_valid_dram(spa + off, sizeof(slot))) {
        memcpy(vphone_hv_g_ram + ((spa + off) - vphone_hv_g_dram_base), &slot, sizeof(slot));
    }
}

static inline void vphone_hv_update_dbgbvr0(hv_vcpu_t vcpu, const vphone_hv_gxf_state_t *gxf) {
    /* GXF ERET-trampoline flags live in DBGWVR2_EL1 (top watchpoint slot; bits [1:0] are RES0,
     * so flags use bits 4, 3, 2). Function name retained to minimize churn. */
    uint64_t np_flag = gxf->want_el0_nopac
        ? (atomic_load_explicit(&vphone_hv_g_fast_nopac_armed, memory_order_acquire) ? 4ULL : 36ULL)
        : 0ULL;
    uint64_t f = (gxf->deferred_tlbi != TLBI_NONE ? 16ULL : 0ULL) |
                 (gxf->guarded ? 8ULL : 0ULL) |
                 np_flag;
    if (vphone_hv_t_cpu && vphone_hv_t_cpu->vcpu == vcpu &&
        vphone_hv_t_cpu->hw_dbgwvr2_valid && vphone_hv_t_cpu->hw_dbgwvr2 == f) {
        return;
    }
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGWVR2_EL1, f);
    if (vphone_hv_t_cpu && vphone_hv_t_cpu->vcpu == vcpu) {
        vphone_hv_t_cpu->hw_dbgwvr2 = f;
        vphone_hv_t_cpu->hw_dbgwvr2_valid = true;
    }
}

static inline void vphone_hv_tlbi_merge(uint8_t *kind, uint64_t *va, uint8_t add_kind, uint64_t add_va) {
    if (add_kind == TLBI_NONE) return;
    if (*kind == TLBI_NONE) { *kind = add_kind; *va = add_va; return; }
    if (*kind == TLBI_ALL_IS || add_kind == TLBI_ALL_IS) { *kind = TLBI_ALL_IS; return; }
    if (*kind <= TLBI_ALL && add_kind <= TLBI_ALL) {
        if (*kind == TLBI_VA && add_kind == TLBI_VA && *va == add_va) return;
        if (*kind == TLBI_ALL || add_kind == TLBI_ALL) { *kind = TLBI_ALL; return; }
        *kind = TLBI_ASID;
        return;
    }
    if (*kind == TLBI_ALL || add_kind == TLBI_ALL) { *kind = TLBI_ALL_IS; return; }
    if (((*kind == TLBI_VAA_IS && (add_kind == TLBI_VAA_IS || add_kind == TLBI_VA)) ||
         (add_kind == TLBI_VAA_IS && *kind == TLBI_VA)) && *va == add_va) {
        *kind = TLBI_VAA_IS;
        return;
    }
    if ((*kind == TLBI_ASID_IS && (add_kind == TLBI_ASID_IS || add_kind == TLBI_ASID || add_kind == TLBI_VA)) ||
        (add_kind == TLBI_ASID_IS && (*kind == TLBI_ASID || *kind == TLBI_VA))) {
        *kind = TLBI_ASID_IS;
        return;
    }
    *kind = TLBI_ALL_IS;
}

static inline bool vphone_hv_is_pt_modifying_sptm_op(uint32_t op) {
    /* Op 13 is sptm_switch_root (TTBR0_EL1 write only); op 16 is sptm_sign_user_pointer. */
    return (op >= 1U && op <= 15U && op != 13U) ||
           op == 21U || op == 39U || op == 42U || op == 43U || op == 44U;
}

static inline uint32_t vphone_hv_stat_slot(uint64_t v, uint32_t slots) {
    return v < slots ? (uint32_t)v : slots - 1U; /* The last slot takes everything above it. */
}

static inline void vphone_hv_count_genter(vphone_hv_call_stats_t *s, uint32_t gimm, uint64_t x16) {
    if (gimm != 0U) s->imm[gimm & 31U]++;
    else if ((x16 >> 16) == 0ULL) s->op[vphone_hv_stat_slot(x16, VPHONE_SPTM_OP_STATS)]++;
    else if ((x16 >> 56) != 0ULL) s->entry[vphone_hv_stat_slot(x16 >> 56, VPHONE_SPTM_GROUP_STATS)]++;
    else if ((x16 >> 48) != 0ULL) s->domain[vphone_hv_stat_slot(x16 >> 48, VPHONE_SPTM_GROUP_STATS)]++;
    else s->table[vphone_hv_stat_slot(x16 >> 32, VPHONE_SPTM_GROUP_STATS)]++;
}

static inline bool vphone_hv_is_range_sptm_op(uint32_t op) {
    /* Only register-argument range ops may replay their saved registers directly on resume.
     * Disjoint-buffer ops (6 = UPDATE_DISJOINT, 8 = UNMAP_DISJOINT, 21 = UPDATE_DISJOINT_MULTIPAGE)
     * pass a guest PA pointer to XNU's mutable per-CPU scratch buffer (per_cpu_data->sptm_disjoint_ops);
     * preempted_pt_mark snapshots up to PREEMPTED_DISJOINT_CAP (root_pa, va) pairs at first preemption
     * (replayed via pop == 0xfeU), falling back to pop == 0xffU full resync when larger or nested. */
    return (op >= 2U && op <= 5U) || op == 7U || op == 43U || op == 44U;
}

static inline uint64_t vphone_hv_guest_l1_to_l2(uint64_t l1_pa, uint64_t va) {
    if (!vphone_hv_valid_dram(l1_pa, VPHONE_PAGE_SZ)) return 0;
    uint32_t i1 = (uint32_t)((va >> 36) & 0x7ffULL);
    uint64_t e1 = 0ULL;
    memcpy(&e1, vphone_hv_g_ram + (l1_pa - vphone_hv_g_dram_base) + (size_t)i1 * 8U, sizeof(e1));
    return ((e1 & 3ULL) == 3ULL) ? (e1 & 0x0000ffffffffc000ULL) : 0;
}

static inline vphone_hv_root_cache_ent_t *vphone_hv_root_cache_lookup(vphone_hv_ap_cpu_t *cpu, uint64_t root_pa) {
    uint32_t set = (uint32_t)((root_pa >> 14) & (ROOT_CACHE_SETS - 1U));
    for (uint32_t w = 0; w < ROOT_CACHE_WAYS; w++)
        if (cpu->root_cache[set][w].guest_l1 == root_pa) return &cpu->root_cache[set][w];
    return NULL;
}

/* ---------- Cross-TU Internal Functions ---------- */

/* vphone_hv_main.c */
void vphone_hv_set_err(char *buf, size_t cap, const char *msg);
bool vphone_hv_parse_mac(const char *s, uint8_t out[6]);
void vphone_hv_reset_globals(void);
void vphone_hv_teardown_engine(bool print_stats);
void vphone_hv_teardown_engine_ex(bool print_stats, bool for_process_exit);
/* Writes the "sptm_calls", "gxf_exceptions" and "interrupts" members of the --bench-json object, each with a comma behind it. */
void vphone_hv_write_call_stats(FILE *f, const vphone_hv_ap_cpu_t *cpus, uint32_t cpu_cnt);
void vphone_hv_snap_restore_abort(void);
int  vphone_hv_init_engine(vphone_hv_vmm_ctx_t *vctx, uint64_t *out_entry_pa, uint64_t *out_ba_pa,
                           char *err_buf, size_t err_cap);

/* vphone_hv_mmio.c */
void vphone_hv_pci_msi_cb(uint64_t a, uint32_t d, uint32_t fb, void *ctx);
void vphone_hv_spi_cb(uint32_t spi, bool lvl, void *ctx);
bool vphone_hv_mmio_try_read(const vphone_hv_vmm_ctx_t *vctx, uint64_t ipa, uint32_t sz, uint64_t *out_val);
bool vphone_hv_mmio_try_write(const vphone_hv_vmm_ctx_t *vctx, uint64_t ipa, uint32_t sz, uint64_t val, uint64_t pc, uint32_t cpu_id);
void vphone_hv_handle_mmio_trap(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint64_t syn, uint64_t ipa, uint64_t pc);
void vphone_hv_mmio_init_dfu_blks(void);
void vphone_hv_mmio_reset(void);
void vphone_hv_mmio_join_sep_boot(void);
void vphone_hv_mmio_destroy_blks(void);

/* vphone_hv_phyrw.c */
bool    vphone_hv_phyrw_is_fn(uint64_t fn);
void    vphone_hv_phyrw_observe_slide(uint64_t slide);
void    vphone_hv_phyrw_extract_kernel_info(const uint8_t *kc_raw, size_t kc_sz,
                                            const vphone_macho_layout_t *km,
                                            uint64_t kc_ro, uint64_t kc_rx, uint64_t kc_bx,
                                            uint64_t kc_rs, uint64_t kc_rw, uint64_t kc_le,
                                            vphone_hv_kernel_info_t *out);
int32_t vphone_hv_phyrw_access(const vphone_hv_vmm_ctx_t *vctx, uint32_t cpu_id, bool is_write,
                               uint64_t ipa, uint64_t size, uint64_t *value, uint64_t pc,
                               uint8_t *out_tlbi_k, uint64_t *out_tlbi_va);
int32_t vphone_hv_phyrw_query_info(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu,
                                   bool have_slide, uint64_t live_slide,
                                   uint64_t key, uint64_t *out_val);
bool    vphone_hv_phyrw_handle_el0(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu,
                                   uint64_t tt1, uint64_t st_va, uint64_t st_pc_pa,
                                   uint64_t upc, uint64_t slide, uint32_t iw,
                                   uint8_t *out_tlbi_k, uint64_t *out_tlbi_va);
bool    vphone_hv_phyrw_handle_el1(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint64_t pc);
int     vphone_hv_phyrw_save_snapshot(const char *dir);
int     vphone_hv_phyrw_load_snapshot(const char *dir);

/* vphone_hv_mmu.c */
uint64_t vphone_hv_va_to_pa(uint64_t ttbr, uint64_t va);
uint64_t vphone_hv_va_to_pa_tcr(uint64_t ttbr, uint64_t tcr, uint64_t va);
uint64_t vphone_hv_guest_va_to_pa_raw(hv_vcpu_t vcpu, uint64_t guest_ttbr0, uint64_t va);
void     vphone_hv_kick_peer_cpus_for_l1(uint32_t self_id, uint64_t target_l1, bool broadcast);
void     vphone_hv_kick_peer_cpus_for_l1s(uint32_t self_id, const uint64_t *targets, uint32_t ntargets, bool broadcast);
void     vphone_hv_publish_user_range(uint64_t root_pa, uint64_t va, uint32_t npages, uint64_t al1,
                                      uint64_t *kick_l1, bool *kick_bcast, uint8_t *out_tlbi, uint64_t *out_tlbi_va);
void     vphone_hv_resync_active_roots_for_shootdown(vphone_shadow_t *sh, uint64_t extra_root,
                                                     bool all_active, uint8_t *out_tlbi, uint64_t *out_tlbi_va);
void     vphone_hv_check_asid_tlb_on_load(vphone_hv_ap_cpu_t *cpu, uint64_t guest_ttbr0,
                                          uint64_t shadow_root_pa, uint8_t *out_tlbi, uint64_t *out_va);
uint64_t vphone_hv_sync_cpu_shadow_full(vphone_hv_ap_cpu_t *cpu, uint64_t root_pa, bool *out_tlbi);
bool     vphone_hv_drain_va_ring_for_root(vphone_hv_ap_cpu_t *cpu, uint64_t root_pa, uint64_t from_seq, uint64_t to_seq, uint8_t *out_tlbi, uint64_t *out_va);
void     vphone_hv_sync_cpu_shadow_incremental(vphone_hv_ap_cpu_t *cpu, uint64_t al1, uint8_t *out_tlbi, uint64_t *out_va);
void     vphone_hv_tlbi_merge_owed_by_peers(uint32_t self_id, uint8_t *kind, uint64_t *va);
void     vphone_hv_tlbi_settle(uint32_t cpu_id);
void     vphone_hv_arm_tlbi_or_jump(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint8_t tlbi_kind, uint64_t tlbi_va, uint64_t ret_pc);
void     vphone_hv_sync_cpu_shadow_sprr(vphone_hv_ap_cpu_t *cpu, uint64_t root_pa, uint8_t *out_tlbi, uint64_t *out_va);
void     vphone_hv_mmu_reset(void);

/* vphone_hv_trap.c */
void     vphone_hv_handle_s3_access(vphone_hv_gxf_state_t *gxf, uint32_t is_r, uint32_t rt,
                                    uint32_t op0, uint32_t op1, uint32_t crn, uint32_t crm, uint32_t op2, uint64_t pc);
void     vphone_hv_sptm_on_genter(vphone_hv_ap_cpu_t *cpu, uint32_t gimm, uint64_t pc,
                                  uint64_t tid, uint64_t x16, uint64_t x0, uint64_t x1, uint64_t x2);
uint32_t vphone_hv_sptm_on_gexit(vphone_hv_ap_cpu_t *cpu, uint64_t tid, uint64_t elr_gl1);
uint32_t vphone_hv_sptm_take_replay(vphone_hv_ap_cpu_t *cpu, uint32_t pop);
bool vphone_hv_unnest_is_ranged(const vphone_hv_ap_cpu_t *cpu);
void vphone_hv_sptm_publish_unnest(const vphone_hv_ap_cpu_t *cpu, uint64_t al1, uint64_t *kick_l1s, uint32_t *kick_l1_cnt,
                                   bool *kick_bcast, uint8_t *tlbi_k, uint64_t *tlbi_va);
void     vphone_hv_sptm_handle_shared_or_nest_op(uint32_t pop, uint64_t x0, uint64_t x1, uint64_t x2,
                                                 uint64_t *kick_l1s, uint32_t *kick_l1_cnt, bool *kick_bcast,
                                                 uint8_t *tlbi_k, uint64_t *tlbi_va);
bool     vphone_hv_handle_hvc(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint32_t imm, uint64_t pc);
void     vphone_hv_trap_reset(void);
void     vphone_hv_uart_flush(void);
void     vphone_hv_uart_observe_char(char ch);

/* vphone_hv_vcpu.c */
void vphone_hv_kick_all_ap(void);
void vphone_hv_ap_vcpu_run(uint32_t cpu_id, hv_vcpu_t vcpu, hv_vcpu_exit_t *ex, uint64_t entry_pa, uint64_t ctx_id, void *user_ctx);
void vphone_hv_probe_hw_scratch_regs(void);
void vphone_hv_vcpu_reset(void);
void vphone_hv_vcpu_pause_user(void);
void vphone_hv_vcpu_resume_user(void);
bool vphone_hv_vcpu_is_user_paused(void);
void vphone_hv_vcpu_clear_pause_and_wake(void);
void vphone_hv_vcpu_wake_waiters(void);
void vphone_hv_vcpu_notify_irq(void);
void vphone_hv_vcpu_enter_remap_trap(void);
void vphone_hv_vcpu_leave_remap_trap(void);
void vphone_hv_vcpu_pause_peers_for_remap(void);
void vphone_hv_vcpu_resume_peers_after_remap(void);
const vphone_gdb_ops_t *vphone_hv_vcpu_get_gdb_ops(void);
void vphone_hv_try_arm_fast_nopac(const vphone_hv_vmm_ctx_t *vctx, uint64_t ttbr1_el1, uint64_t normal_vbar_el1,
                                  uint64_t nopac_vbar_va, uint64_t pac_bits);

/* vphone_hv_boot.c */
bool vphone_hv_boot_ensure_ram_writable(uint64_t gpa, size_t len);
void vphone_hv_boot_reset_ro_cache(void);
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
);
bool vphone_hv_boot_load_dfu_rom(vphone_hv_vmm_ctx_t *vctx, uint64_t *out_entry_pa, uint64_t *out_ba_pa,
                                 char *err_buf, size_t err_cap);
bool vphone_hv_boot_load_direct_fw(vphone_hv_vmm_ctx_t *vctx, uint64_t *out_entry_pa, uint64_t *out_ba_pa,
                                   uint64_t *out_sep_stage, char *err_buf, size_t err_cap);

/* vphone_hv_dfu.c */
bool vphone_hv_intercept_ibec_sptm_handoff(vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint64_t pc);
bool vphone_hv_try_handoff_and_rewrite_pc(vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint64_t pc);
void vphone_hv_populate_platform_cfg(void);

int  vphone_hv_snapshot_save_impl(const char *snap_dir, bool overwrite, bool keep_paused_for_exit, char *err_buf, size_t err_cap);
typedef int (*vphone_hv_snap_ram_cb_t)(const void *ram_ptr, uint64_t ram_size, const char *staging_dir, void *ctx);
int  vphone_hv_snapshot_save_impl_ex(const char *snap_dir, bool overwrite, bool keep_paused_for_exit, bool skip_ram_dump, char *err_buf, size_t err_cap);
int  vphone_hv_snapshot_save_impl_with_ram_cb(const char *snap_dir, bool overwrite, bool keep_paused_for_exit, bool skip_ram_dump, vphone_hv_snap_ram_cb_t ram_cb, void *ram_cb_ctx, char *err_buf, size_t err_cap);
int  vphone_hv_snapshot_validate_blk_size(const char *snap_dir, uint64_t blk_bytes, char *err_buf, size_t err_cap);
int  vphone_hv_snapshot_load_ap_meta(const char *snap_dir, vphone_hv_vmm_ctx_t *vctx);
int  vphone_hv_snapshot_restore_vcpu(vphone_hv_ap_cpu_t *cpu, uint32_t cpu_id);
size_t vphone_hv_trap_save_vbar(void *dst, size_t cap, int *out_cnt);
void vphone_hv_trap_load_vbar(const void *src, size_t len, int cnt);
size_t vphone_hv_mmio_save_aes(void *dst, size_t cap);
void vphone_hv_mmio_load_aes(const void *src, size_t len);
void vphone_hv_set_process_activity(bool active);
