#define _DARWIN_C_SOURCE
#include "vphone_hv.h"
#include "vphone_hv_avp_accel.h"
#include "vphone_hv_embed.h"
#include "vphone_hv_gdb.h"
#include "vphone_hv_periph.h"
#include "vphone_hv_ui.h"
#include "vphone_hv_usb.h"

#include <CommonCrypto/CommonCryptor.h>
#include <errno.h>
#include <fcntl.h>
#include <libkern/OSCacheControl.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define ROOT_EPOCH_SZ  1024U
#define VA_RING_SZ     4096U
#define MAX_S3_DESCS   1024U
#define MAX_SW_BPS     64U

static const uint8_t k_default_bmh[48] = {
    0xFD,0xBD,0xB9,0xFA,0xD5,0x31,0x9F,0x7C,0xE7,0x29,0x2E,0x2C,0x35,0x61,0x94,0x34,0x0F,0x99,0x96,0x29,0x56,0x9C,0xCD,0xB6,
    0x1E,0x66,0xA6,0x7C,0x0E,0x0B,0x9A,0x5D,0x88,0x6E,0x20,0x65,0xB8,0x46,0x70,0x43,0x25,0xCA,0x5E,0x33,0x50,0xEF,0x46,0xFA };

static const char *g_fw_dir = "fw", *g_disk_path = "virtio_apfs_root.img", *g_cmdline = NULL, *g_png_path = NULL,
                  *g_vsock_sock = "/tmp/vphone_vsock.sock", *g_camera_sock = NULL, *g_usb_sock = NULL, *g_usbmuxd_sock = NULL,
                  *g_sep_storage_path = NULL, *g_opensep_path = NULL, *g_config_path = NULL,
                  *g_rom_path = NULL, *g_nvram_path = NULL;
static uint8_t g_mac[6] = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56};
static uint32_t g_smp_cpus = 2, g_width = 1488U, g_height = 2266U, g_ppi = 326U, g_scale = 2U;
static uint64_t g_dram_base = VPHONE_DRAM_BASE, g_dram_size = 2048ULL * 1024 * 1024,
                g_min_dram_size = 0ULL, g_ecid = 12984840477621954626ULL;
static int g_wd_sec = 14, g_net_fd = -1, g_gdb_port = -1;
static bool g_boot_disk, g_dfu_mode, g_use_pci = true, g_use_pg = true, g_sepos_preboot, g_verbose,
            g_disk_explicit, g_headless, g_enable_stdin_rx, g_close_net_fd, g_disable_balloon;
static bool g_has_csv2_2, g_has_dbg45, g_has_amair, g_has_afsr0, g_has_mdccint;
static atomic_int g_use_sep = 3, g_wd_fired, g_clean_exit, g_reboot_requested, g_sep_ie_pulsed, g_sptm_rewritten = 1;
static uint8_t g_bmh[48];
static uint8_t *g_ram, *g_rom, g_sv_buf[0x100000], g_bmeas_buf[0x4000];
typedef struct {
    int fd;
    bool read_only;
    bool virtual_zero;
    uint64_t size_bytes;
    uint32_t enable;
    uint32_t status;
    uint32_t qsel;
    uint8_t cfg[64];
    pthread_mutex_t lock;
} simple_blk_t;
static simple_blk_t g_sblk_root = { .fd = -1, .lock = PTHREAD_MUTEX_INITIALIZER };
static simple_blk_t g_sblk_util = { .fd = -1, .lock = PTHREAD_MUTEX_INITIALIZER };
static vphone_pci_bus_t *g_pci;
static vphone_pg_bridge_t *g_pg;
static vphone_sep_t *g_sep;
static vphone_smp_t *g_smp;
static vphone_pl011_t *g_pl011;
static vphone_pl061_t *g_pl061;
static vphone_gdb_t *g_gdb;
static vphone_usb_t *g_usb;
static vphone_pci_dev_t *g_usb_dev;
static hv_vcpu_t g_ap_vcpus[VPHONE_MAX_AP_CPUS];
static atomic_int g_ap_active[VPHONE_MAX_AP_CPUS];
static atomic_int g_ap_parked[VPHONE_MAX_AP_CPUS];
static atomic_int g_pause_requested;
static pthread_mutex_t g_pause_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_pause_cv = PTHREAD_COND_INITIALIZER;
static bool g_user_paused, g_gdb_halted, g_step_req;
static uint32_t g_step_cpu;
typedef struct { bool used; uint64_t pa; uint32_t orig_insn; } sw_bp_t;
static sw_bp_t g_sw_bps[MAX_SW_BPS];
static pthread_mutex_t g_bp_lock = PTHREAD_MUTEX_INITIALIZER;
static atomic_uint_fast64_t g_ap_active_l1[VPHONE_MAX_AP_CPUS];
typedef struct { atomic_uint_fast64_t tag, l1, va; atomic_uint_fast32_t npages; } va_ring_ent_t;
static va_ring_ent_t g_va_ring[VA_RING_SZ];
static atomic_uint_fast64_t g_root_epoch[ROOT_EPOCH_SZ], g_root_va_pending[ROOT_EPOCH_SZ], g_root_va_done[ROOT_EPOCH_SZ], g_shared_va_pending, g_shared_va_done, g_nested_full_seq, g_va_seq, g_psci_on_cnt, g_wfi_cnt, g_uart_w_cnt, g_tlbi_cnt;
static atomic_uint_fast8_t g_is_nested_pmap[ROOT_EPOCH_SZ];
static pthread_mutex_t g_mmio_lock = PTHREAD_MUTEX_INITIALIZER, g_pg_lock = PTHREAD_MUTEX_INITIALIZER,
    g_aes_lock = PTHREAD_MUTEX_INITIALIZER, g_sep_lock = PTHREAD_MUTEX_INITIALIZER,
    g_vbar_lock = PTHREAD_MUTEX_INITIALIZER, g_handoff_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_t g_sep_boot_th;
static bool g_sep_boot_th_on;
static struct {
    uint32_t ctrl, irq_st, irq_en, water, key_cmd, cmd_buf[8], cmd_idx, cmd_need, fval, hw_flag, spi_id;
    uint64_t flag_pa; uint8_t iv[16];
} g_aes;
static uint32_t g_s3_descs[MAX_S3_DESCS], g_s3_desc_cnt;
typedef struct { uint64_t va, pa0; uint32_t orig[16]; uint8_t patched[16]; } vbar_hook_t;
static vbar_hook_t g_vbar_hooks[8];
static int g_vbar_hook_cnt;

typedef struct {
    int guarded, in_gl0, virt_pan, want_el0_nopac, hw_pac_off;
    uint8_t deferred_tlbi;
    bool pending_tlbi_restore_x0;
    uint64_t sp_gl1, normal_vbar_el1, el1_saved[6], sprr_perm_el0, sprr_perm_el1, normal_sprr_perm_el0, normal_sprr_perm_el1, hw_sprr0, hw_sprr1,
             guest_ttbr0_el1, active_shadow_guest_l1, active_shadow_root_pa, deferred_tlbi_va, pending_tlbi_ret_pc, pending_tlbi_cpsr, pending_tlbi_x0, s3_shadow[8][16][8];
} gxf_state_t;
#define ROOT_CACHE_SETS 256U
#define ROOT_CACHE_WAYS 2U
typedef struct { uint64_t guest_l1, shadow_root, root_epoch, nested_full_seq, va_seq, root_va_seq, shared_va_seq, arena_gen, sprr_gen, sprr0, sprr1; } root_cache_ent_t;
typedef struct {
    uint32_t cpu_id; hv_vcpu_t vcpu; hv_vcpu_exit_t *ex; gxf_state_t gxf; vphone_shadow_t *shadow;
    root_cache_ent_t root_cache[ROOT_CACHE_SETS][ROOT_CACHE_WAYS];
    uint8_t root_cache_rr[ROOT_CACHE_SETS];
    uint32_t pending_op; uint64_t pending_x0, pending_x1, pending_x2, pending_x16;
    uint64_t last_root_epoch, last_nested_full_seq, last_va_seq, last_root_va_seq, last_shared_va_seq, last_sprr0, last_sprr1, sprr_gen, tlbi_stub_tt1, hvc_cnt, mmio_cnt, genter_cnt, gexit_cnt, eret_cnt, vbar_cnt, ttbr0_wr_cnt, ttbr0_rd_cnt;
    vphone_gdb_vcpu_regs_t gdb_regs;
    bool gdb_regs_dirty, stepping;
    uint64_t saved_mdscr;
} vphone_ap_cpu_t;
typedef struct {
    uint64_t top_of_k, va_base, sptm_ro_pa, sptm_rx_pa, kc_rx_va;
    uint64_t tlbi_stub_pa, tlbi_stub_va, nopac_vbar_pa, nopac_vbar_va;
    uint64_t el0_ec0_fallback_va, sep_stage_pa;
    vphone_dyn_hooks_t hooks;
} vmm_ctx_t;

struct vphone_hv_session {
    vmm_ctx_t         vctx;
    uint64_t          sptm_entry_pa;
    uint64_t          ba_pa;
    pthread_t         cpu0_th;
    bool              cpu0_started;
    bool              cpu0_joined;
    atomic_int        running;
    atomic_int        exit_notified;
    vphone_hv_exit_cb on_exit;
    void             *on_exit_ctx;
    int               exit_code;
    char              exit_reason[128];
    char             *fw_dir_owned;
    char             *disk_path_owned;
    char             *rom_path_owned;
    char             *nvram_path_owned;
    char             *sep_rom_owned;
    char             *sep_storage_owned;
    char             *vsock_sock_owned;
    char             *camera_sock_owned;
    char             *usb_sock_owned;
    char             *usbmuxd_sock_owned;
    char             *cmdline_owned;
};

static vphone_hv_session_t *g_active_session = NULL;
static pthread_mutex_t g_session_lock = PTHREAD_MUTEX_INITIALIZER;
static void vmm_kick_all_ap(void);

static vphone_ap_cpu_t g_cpu_ctxs[VPHONE_MAX_AP_CPUS];
static __thread vphone_ap_cpu_t *t_cpu;

static inline bool valid_dram(uint64_t pa, size_t len) {
    return g_ram != NULL && pa >= g_dram_base && len <= g_dram_size && (pa - g_dram_base) <= g_dram_size - len;
}
static inline uint8_t *vmm_gpa_to_host(uint64_t gpa, size_t len) {
    return valid_dram(gpa, len) ? g_ram + (gpa - g_dram_base) : NULL;
}
static inline const uint8_t *vmm_gpa_to_host_const(uint64_t gpa, size_t len) {
    uint8_t *rw = vmm_gpa_to_host(gpa, len);
    if (rw) return rw;
    if (g_rom && gpa >= VPHONE_ROM_BASE && len <= VPHONE_ROM_SIZE && (gpa - VPHONE_ROM_BASE) <= VPHONE_ROM_SIZE - len)
        return g_rom + (gpa - VPHONE_ROM_BASE);
    return NULL;
}
static inline uint32_t epoch_idx(uint64_t pa) { return (uint32_t)(((pa >> 14) * 11400714819323198485ULL) & (ROOT_EPOCH_SZ - 1U)); }
static inline uint64_t get_gpr(int r) { uint64_t v = 0; if (r != 31) hv_vcpu_get_reg(t_cpu->vcpu, (hv_reg_t)(HV_REG_X0 + r), &v); return v; }
static inline void set_gpr(int r, uint64_t v) { if (r != 31) hv_vcpu_set_reg(t_cpu->vcpu, (hv_reg_t)(HV_REG_X0 + r), v); }
static inline void set_spsr_gl1(hv_vcpu_t vcpu, gxf_state_t *gxf, uint64_t v) {
    gxf->s3_shadow[6][10][3] = v;
    if (g_has_dbg45) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBVR5_EL1, v);
    else if (g_has_csv2_2) {
        if (__builtin_available(macOS 15.2, *)) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCXTNUM_EL1, v);
    }
}
static inline uint64_t get_spsr_gl1(hv_vcpu_t vcpu, const gxf_state_t *gxf) {
    if (g_has_dbg45) { uint64_t v = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_DBGBVR5_EL1, &v); return v; }
    if (g_has_csv2_2) {
        if (__builtin_available(macOS 15.2, *)) {
            uint64_t v = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCXTNUM_EL1, &v); return v;
        }
    }
    return gxf->s3_shadow[6][10][3];
}
static inline void set_elr_gl1(hv_vcpu_t vcpu, gxf_state_t *gxf, uint64_t v) {
    gxf->s3_shadow[6][10][6] = v;
    if (g_has_dbg45) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBVR4_EL1, v);
}
static inline uint64_t get_elr_gl1(hv_vcpu_t vcpu, const gxf_state_t *gxf) {
    if (g_has_dbg45) { uint64_t v = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_DBGBVR4_EL1, &v); return v; }
    return gxf->s3_shadow[6][10][6];
}
static inline void set_esr_gl1(hv_vcpu_t vcpu, gxf_state_t *gxf, uint64_t v) {
    gxf->s3_shadow[6][10][5] = v;
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_CONTEXTIDR_EL1, v & 0xffffffffULL);
}
static inline void set_aspsr_gl1(hv_vcpu_t vcpu, gxf_state_t *gxf, uint64_t v) {
    gxf->s3_shadow[6][10][4] = v;
    if (g_has_afsr0) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AFSR0_EL1, v & 0xffffffffULL);
    else if (g_has_mdccint) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MDCCINT_EL1, v & 0xffffffffULL);
}
static inline uint64_t get_aspsr_gl1(hv_vcpu_t vcpu, const gxf_state_t *gxf) {
    if (g_has_afsr0) { uint64_t v = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_AFSR0_EL1, &v); return v; }
    if (g_has_mdccint) { uint64_t v = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_MDCCINT_EL1, &v); return v; }
    return gxf->s3_shadow[6][10][4];
}
static inline void sync_hw_sprr(hv_vcpu_t vcpu, gxf_state_t *gxf) {
    uint64_t s0 = gxf->guarded ? gxf->sprr_perm_el0 : gxf->normal_sprr_perm_el0;
    uint64_t s1 = gxf->guarded ? gxf->sprr_perm_el1 : gxf->normal_sprr_perm_el1;
    if (s0 != gxf->hw_sprr0) {
        if (g_has_csv2_2) {
            if (__builtin_available(macOS 15.2, *)) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCXTNUM_EL0, s0);
        }
        gxf->hw_sprr0 = s0;
    }
    if (s1 != gxf->hw_sprr1) {
        if (g_has_amair) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AMAIR_EL1, s1);
        gxf->hw_sprr1 = s1;
    }
}
enum { TLBI_NONE = 0, TLBI_VA = 1, TLBI_ASID = 2, TLBI_ALL = 3 };
static inline void update_dbgbvr0(hv_vcpu_t vcpu, const gxf_state_t *gxf) {
    /* DBGBVR0_EL1[1:0] are RES0 (4-byte aligned VA), so flags use bits 4, 3, 2. */
    uint64_t f = (gxf->deferred_tlbi != TLBI_NONE ? 16ULL : 0ULL) |
                 (gxf->guarded ? 8ULL : 0ULL) |
                 (gxf->want_el0_nopac ? 4ULL : 0ULL);
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBVR0_EL1, f);
}
static inline void tlbi_merge(uint8_t *kind, uint64_t *va, uint8_t add_kind, uint64_t add_va) {
    if (add_kind == TLBI_NONE) return;
    if (*kind == TLBI_NONE) { *kind = add_kind; *va = add_va; return; }
    if (*kind == TLBI_VA && add_kind == TLBI_VA && *va == add_va) return;
    if (*kind != TLBI_ALL && add_kind != TLBI_ALL) { *kind = TLBI_ASID; return; }
    *kind = TLBI_ALL;
}
static void on_sig(int sig) { (void)sig; atomic_store_explicit(&g_wd_fired, 1, memory_order_release); }

static void *watchdog(void *arg) {
    (void)arg;
    struct timespec end_ts = {0};
    bool wd_expired = false;
    if (g_wd_sec > 0) { clock_gettime(CLOCK_MONOTONIC, &end_ts); end_ts.tv_sec += g_wd_sec; }
    while (!atomic_load(&g_clean_exit) && !atomic_load(&g_wd_fired)) {
        if (g_wd_sec > 0) {
            struct timespec now; clock_gettime(CLOCK_MONOTONIC, &now);
            if (now.tv_sec > end_ts.tv_sec || (now.tv_sec == end_ts.tv_sec && now.tv_nsec >= end_ts.tv_nsec)) {
                wd_expired = true;
                break;
            }
        }
        usleep(50000);
    }
    int max_ticks = wd_expired ? 40 : 100;
    for (int i = 0; i < max_ticks && !atomic_load(&g_clean_exit); i++) {
        atomic_store(&g_wd_fired, 1); if (g_smp) vphone_smp_kick_all(g_smp);
        hv_vcpu_t list[VPHONE_MAX_AP_CPUS]; uint32_t n = 0;
        for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) if (atomic_load(&g_ap_active[c])) list[n++] = g_ap_vcpus[c];
        if (n) hv_vcpus_exit(list, n);
        usleep(50000);
    }
    if (!atomic_load(&g_clean_exit)) _exit(0);
    return NULL;
}

static uint64_t va_to_pa_l2(uint64_t ttbr, uint64_t va) {
    uint64_t l2 = ttbr & 0x0000ffffffffc000ULL;
    const uint8_t *p2 = vmm_gpa_to_host_const(l2, VPHONE_PAGE_SZ);
    if (!p2) return 0;
    uint64_t e2 = *(const uint64_t *)(p2 + ((va >> 25) & 0x7ffULL) * 8);
    if ((e2 & 3ULL) == 1ULL) return (e2 & 0x0000fffffe000000ULL) | (va & 0x1ffffffULL);
    if ((e2 & 3ULL) != 3ULL) return 0;
    const uint8_t *p3 = vmm_gpa_to_host_const(e2 & 0x0000ffffffffc000ULL, VPHONE_PAGE_SZ);
    if (!p3) return 0;
    uint64_t e3 = *(const uint64_t *)(p3 + ((va >> 14) & 0x7ffULL) * 8);
    return ((e3 & 3ULL) == 3ULL) ? ((e3 & 0x0000ffffffffc000ULL) | (va & 0x3fffULL)) : 0;
}

static uint64_t va_to_pa(uint64_t ttbr, uint64_t va) {
    uint64_t l1 = ttbr & 0x0000ffffffffc000ULL;
    const uint8_t *p1 = vmm_gpa_to_host_const(l1, VPHONE_PAGE_SZ);
    if (!p1) return 0;
    uint64_t e1 = *(const uint64_t *)(p1 + ((va >> 36) & 0x7ffULL) * 8);
    if ((e1 & 3ULL) != 3ULL) return 0;
    return va_to_pa_l2(e1, va);
}

static inline uint64_t rd_va64(uint64_t tt, uint64_t va) {
    uint64_t pa = va_to_pa(tt, va);
    return valid_dram(pa, 8) ? *(const uint64_t *)(g_ram + (pa - g_dram_base)) : 0;
}

static uint64_t guest_va_to_pa_raw(hv_vcpu_t vcpu, uint64_t guest_ttbr0, uint64_t va) {
    uint64_t sctlr = 0, ttbr = 0;
    hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &sctlr);
    if (!(sctlr & 1ULL)) return va;
    if ((va >> 55) & 1ULL) {
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR1_EL1, &ttbr);
        return va_to_pa(ttbr, va);
    }
    if (guest_ttbr0) ttbr = guest_ttbr0;
    else hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR0_EL1, &ttbr);
    uint64_t tcr = 0;
    hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TCR_EL1, &tcr);
    uint32_t t0sz = (uint32_t)(tcr & 0x3fULL);
    uint32_t tg0 = (uint32_t)((tcr >> 14) & 3ULL);
    if (tg0 == 2U && t0sz >= 28U && t0sz <= 38U) return va_to_pa_l2(ttbr, va);
    return va_to_pa(ttbr, va);
}

static inline uint64_t apply_sse_sf(uint64_t v, uint32_t sz, uint32_t sse, uint32_t sf) {
    if (sz < 8) v &= (1ULL << (sz * 8)) - 1ULL;
    if (sse && sz < 8 && (v & (1ULL << (sz * 8 - 1)))) v |= ~((1ULL << (sz * 8)) - 1ULL);
    return sf ? v : (v & 0xffffffffULL);
}

static void pci_msi_cb(uint64_t a, uint32_t d, uint32_t fb, void *ctx) {
    (void)ctx;
    if (a && hv_gic_send_msi(a, d) == HV_SUCCESS) return;
    if (fb >= 32U && fb < 1020U) hv_gic_set_spi(fb, true);
}
static void spi_cb(uint32_t spi, bool lvl, void *ctx) { (void)ctx; hv_gic_set_spi(spi, lvl); }

static void handle_aes_write(uint64_t off, uint64_t val) {
    pthread_mutex_lock(&g_aes_lock);
    if (off == 0x08) g_aes.ctrl = (uint32_t)val;
    else if (off == 0x18) {
        uint32_t st = __atomic_and_fetch(&g_aes.irq_st, ~(uint32_t)val, __ATOMIC_ACQ_REL);
        if (g_aes.spi_id && !(st & __atomic_load_n(&g_aes.irq_en, __ATOMIC_ACQUIRE))) hv_gic_set_spi(g_aes.spi_id, false);
    } else if (off == 0x1c) {
        __atomic_store_n(&g_aes.irq_en, (uint32_t)val, __ATOMIC_RELEASE);
        if (g_aes.spi_id) {
            uint32_t st = __atomic_load_n(&g_aes.irq_st, __ATOMIC_ACQUIRE);
            hv_gic_set_spi(g_aes.spi_id, (st & (uint32_t)val) != 0U);
        }
    } else if (off == 0x20) g_aes.water = (uint32_t)val;
    else if (off == 0x200) {
        uint32_t w = (uint32_t)val;
        if (!g_aes.cmd_need) { uint32_t op = (w >> 28) & 0xfU; g_aes.cmd_buf[0] = w; g_aes.cmd_idx = 1;
            g_aes.cmd_need = (op == 2) ? 5 : (op == 5) ? 4 : (op == 6) ? 2 : 1; }
        else g_aes.cmd_buf[g_aes.cmd_idx++] = w;
        if (g_aes.cmd_idx >= g_aes.cmd_need) {
            uint32_t c0 = g_aes.cmd_buf[0], op = (c0 >> 28) & 0xfU;
            if (op == 1) g_aes.key_cmd = c0;
            else if (op == 2) memcpy(g_aes.iv, &g_aes.cmd_buf[1], 16);
            else if (op == 5) {
                uint32_t len = c0 & 0xffffffU, hi = g_aes.cmd_buf[1];
                uint64_t spa = ((uint64_t)(hi & 0xfU) << 32) | g_aes.cmd_buf[2], dpa = ((uint64_t)((hi >> 16) & 0xfU) << 32) | g_aes.cmd_buf[3];
                uint8_t *sp = vmm_gpa_to_host(spa, len), *dp = vmm_gpa_to_host(dpa, len);
                if (sp && dp) {
                    uint8_t key[16] = {0x56,0x50,0x48,0x4f,0x4e,0x45,0x41,0x45,0x53,0x4b,0x45,0x59,0,0,0,0};
                    uint32_t kt = g_aes.key_cmd & ~0x00010000U; memcpy(key + 12, &kt, 4); size_t ol = 0;
                    CCCrypt((g_aes.key_cmd & 0x00010000U) ? kCCEncrypt : kCCDecrypt, kCCAlgorithmAES, 0,
                            key, 16, g_aes.iv, sp, len, dp, len, &ol);
                }
            } else if (op == 6) { g_aes.flag_pa = ((uint64_t)(c0 & 0xfU) << 32) | g_aes.cmd_buf[1]; g_aes.fval = c0 & 0x3ffU; }
            else if (op == 8 && (c0 & 0xff000000U) == 0x88000000U) {
                if (!g_aes.spi_id) {
                    uint64_t en1 = 0, en2 = 0; hv_gic_get_distributor_reg(HV_GIC_DISTRIBUTOR_REG_GICD_ISENABLER1, &en1);
                    hv_gic_get_distributor_reg(HV_GIC_DISTRIBUTOR_REG_GICD_ISENABLER2, &en2);
                    g_aes.spi_id = (en1 & (1ULL << 18)) ? VPHONE_SPI_AES : ((en2 & (1ULL << 18)) ? 82U : 0U);
                }
                /* Complete synchronously under g_aes_lock so DMA flag writes, hw_flag
                 * updates, and level-triggered SPI assertions are strictly ordered with
                 * guest IRQ ACKs (off=0x18) under SMP. */
                uint8_t *fp = vmm_gpa_to_host(g_aes.flag_pa, 4);
                if (fp) __atomic_store_n((uint32_t *)fp, g_aes.fval, __ATOMIC_RELEASE);
                __atomic_store_n(&g_aes.hw_flag, c0 & 0xffU, __ATOMIC_RELEASE);
                uint32_t st = __atomic_or_fetch(&g_aes.irq_st, (1U << 5), __ATOMIC_ACQ_REL);
                if ((__atomic_load_n(&g_aes.irq_en, __ATOMIC_ACQUIRE) & (1U << 5))
                    && g_aes.spi_id && (st & (1U << 5))) {
                    hv_gic_set_spi(g_aes.spi_id, true);
                }
            }
            g_aes.cmd_need = 0;
        }
    }
    pthread_mutex_unlock(&g_aes_lock);
}

static void *sepos_async_boot(void *arg) {
    vphone_sep_bootstrap_sepos(g_sep, (uint64_t)(uintptr_t)arg);
    return NULL;
}

static void ensure_sep_started(const vmm_ctx_t *vctx) {
    if (atomic_load(&g_use_sep) != 3 || !g_sep) return;
    pthread_mutex_lock(&g_sep_lock);
    if (atomic_load(&g_use_sep) == 3 && g_sep) {
        atomic_store(&g_use_sep, 1);
        if (g_sepos_preboot && !g_dfu_mode) {
            if (pthread_create(&g_sep_boot_th, NULL, sepos_async_boot, (void *)(uintptr_t)vctx->sep_stage_pa) == 0)
                g_sep_boot_th_on = true;
        } else {
            vphone_sep_start(g_sep);
        }
    }
    pthread_mutex_unlock(&g_sep_lock);
}

/* ---------- Synchronous SimpleVirtioBlock (0x30000000 root / 0x30010000 util) ---------- */

typedef struct __attribute__((packed)) {
    uint64_t addr;
    uint32_t len;
    uint16_t count;
    uint16_t flags;
} simple_blk_desc_t;

typedef struct __attribute__((packed)) {
    uint32_t type;
    uint32_t reserved;
    uint64_t sector;
} simple_blk_req_hdr_t;

static void simple_blk_destroy(simple_blk_t *b) {
    pthread_mutex_lock(&b->lock);
    if (b->fd >= 0) { close(b->fd); b->fd = -1; }
    b->read_only = false;
    b->virtual_zero = false;
    b->size_bytes = 0ULL;
    b->enable = 0U;
    b->status = 0U;
    b->qsel = 0U;
    memset(b->cfg, 0, sizeof(b->cfg));
    pthread_mutex_unlock(&b->lock);
}

static void simple_blk_init(simple_blk_t *b, const char *path, bool fallback_virtual_32m) {
    simple_blk_destroy(b);
    pthread_mutex_lock(&b->lock);
    uint64_t sz = 0ULL;
    const uint32_t blk_sz = 512U;
    if (path && path[0]) {
        int fd = open(path, O_RDWR);
        bool ro = false;
        if (fd < 0 && fallback_virtual_32m) {
            fd = open(path, O_RDWR | O_CREAT, 0666);
            if (fd >= 0) {
                (void)fchmod(fd, 0777);
                if (ftruncate(fd, (off_t)(32ULL * 1024ULL * 1024ULL)) != 0) {
                    close(fd);
                    fd = -1;
                }
            }
        }
        if (fd < 0) { fd = open(path, O_RDONLY); ro = true; }
        if (fd >= 0) {
            struct stat st;
            if (fstat(fd, &st) == 0 && st.st_size > 0) {
                b->fd = fd;
                b->read_only = ro;
                sz = (uint64_t)st.st_size;
            } else {
                close(fd);
            }
        }
    }
    if (b->fd < 0 && fallback_virtual_32m) {
        b->virtual_zero = true;
        sz = 32ULL * 1024ULL * 1024ULL;
    }
    b->size_bytes = sz;
    uint64_t sectors = sz / 512ULL;
    memcpy(b->cfg + 0x00, &sectors, 8);
    memcpy(b->cfg + 0x14, &blk_sz, 4);
    pthread_mutex_unlock(&b->lock);
}

static uint64_t simple_blk_read(simple_blk_t *b, uint64_t off, uint32_t sz) {
    uint64_t ret = 0ULL;
    pthread_mutex_lock(&b->lock);
    if (off == 0x000ULL) ret = 1ULL;
    else if (off == 0x004ULL) ret = 2ULL;
    else if (off == 0x008ULL) ret = 0x420ULL;
    else if (off == 0x010ULL) ret = 1ULL;
    else if (off == 0x014ULL) ret = 1ULL;
    else if (off == 0x400ULL) ret = b->enable;
    else if (off == 0x404ULL) ret = b->status;
    else if (off == 0x410ULL) ret = b->qsel;
    else if (off >= 0x420ULL && sz <= 8U && off - 0x420ULL + sz <= sizeof(b->cfg)) {
        memcpy(&ret, b->cfg + (off - 0x420ULL), sz);
    }
    pthread_mutex_unlock(&b->lock);
    return ret;
}

static void simple_blk_submit_locked(simple_blk_t *b, uint64_t desc_gpa) {
    simple_blk_desc_t chain[8];
    uint32_t n = 0U;
    simple_blk_desc_t *first_desc = NULL;
    uint64_t cur_gpa = desc_gpa;

    for (uint32_t i = 0; i < 8U; i++) {
        simple_blk_desc_t *d = (simple_blk_desc_t *)vmm_gpa_to_host(cur_gpa, sizeof(*d));
        if (!d) return;
        if (i == 0U) first_desc = d;
        memcpy(&chain[n], d, sizeof(*d));
        bool has_next = (chain[n].flags & 0x0001U) != 0U;
        n++;
        if (!has_next) break;
        cur_gpa += sizeof(*d);
    }
    if (!first_desc || n < 2U || chain[0].len < sizeof(simple_blk_req_hdr_t)) return;

    const simple_blk_req_hdr_t *hdr = (const simple_blk_req_hdr_t *)vmm_gpa_to_host(chain[0].addr, sizeof(*hdr));
    uint8_t *status_ptr = (uint8_t *)vmm_gpa_to_host(chain[n - 1U].addr, 1);
    uint8_t status = 1U; /* VIRTIO_BLK_S_IOERR */

    if (hdr) {
        simple_blk_req_hdr_t req;
        memcpy(&req, hdr, sizeof(req));
        if (req.type == 0U) { /* READ */
            uint64_t off = req.sector * 512ULL;
            status = 0U;
            for (uint32_t i = 1U; i + 1U < n; i++) {
                uint32_t dlen = chain[i].len;
                if (dlen == 0U) continue;
                uint8_t *dst = vmm_gpa_to_host(chain[i].addr, dlen);
                if (!dst || off > b->size_bytes || dlen > b->size_bytes - off) {
                    status = 1U;
                    break;
                }
                if (b->fd >= 0) {
                    size_t done = 0;
                    while (done < dlen) {
                        ssize_t r = pread(b->fd, dst + done, dlen - done, (off_t)(off + done));
                        if (r < 0) { if (errno == EINTR) continue; status = 1U; break; }
                        if (r == 0) { memset(dst + done, 0, dlen - done); done = dlen; break; }
                        done += (size_t)r;
                    }
                    if (status != 0U) break;
                } else if (b->virtual_zero) {
                    memset(dst, 0, dlen);
                } else {
                    status = 1U;
                    break;
                }
                off += dlen;
            }
        } else if (req.type == 1U) { /* WRITE */
            uint64_t off = req.sector * 512ULL;
            status = b->read_only ? 1U : 0U;
            for (uint32_t i = 1U; status == 0U && i + 1U < n; i++) {
                uint32_t dlen = chain[i].len;
                if (dlen == 0U) continue;
                const uint8_t *src = vmm_gpa_to_host(chain[i].addr, dlen);
                if (!src || off > b->size_bytes || dlen > b->size_bytes - off) {
                    status = 1U;
                    break;
                }
                if (b->fd >= 0) {
                    size_t done = 0;
                    while (done < dlen) {
                        ssize_t w = pwrite(b->fd, src + done, dlen - done, (off_t)(off + done));
                        if (w < 0) { if (errno == EINTR) continue; status = 1U; break; }
                        done += (size_t)w;
                    }
                } else if (!b->virtual_zero) {
                    status = 1U;
                }
                off += dlen;
            }
        } else if (req.type == 4U) { /* FLUSH */
            if (b->fd >= 0 && !b->read_only) (void)fsync(b->fd);
            status = 0U;
        } else {
            status = 2U; /* VIRTIO_BLK_S_UNSUPP */
        }
    }

    if (status_ptr) *status_ptr = status;
    atomic_thread_fence(memory_order_release);
    first_desc->flags = 0x8000U;
}

static void simple_blk_write(simple_blk_t *b, uint64_t off, uint64_t val) {
    pthread_mutex_lock(&b->lock);
    if (off == 0x400ULL) b->enable = (uint32_t)val;
    else if (off == 0x404ULL) b->status = (uint32_t)val;
    else if (off == 0x410ULL) b->qsel = (uint32_t)val;
    else if (off == 0x408ULL) simple_blk_submit_locked(b, val);
    pthread_mutex_unlock(&b->lock);
}

static uint32_t pl_id_read(uint32_t id0, uint64_t off) {
    static const uint32_t tail[7] = {0x10, 0x14, 0x00, 0x0d, 0xf0, 0x05, 0xb1};
    uint32_t idx = (uint32_t)((off - 0xfe0U) >> 2); return idx == 0 ? id0 : tail[idx - 1];
}

static uint64_t mmio_read(const vmm_ctx_t *vctx, uint64_t ipa, uint32_t sz) {
    if (ipa >= VPHONE_SEP_MBOX_BASE && ipa < VPHONE_SEP_MBOX_BASE + 0x10000ULL) {
        if (g_sep) { ensure_sep_started(vctx); return vphone_sep_mmio_read(g_sep, ipa, sz); }
        return 0;
    }
    if (ipa >= VPHONE_PCIE_ECAM_BASE && ipa < VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE)
        return (g_pci && vphone_pci_handles_ipa(g_pci, ipa)) ? vphone_pci_mmio_read(g_pci, ipa, sz) : (sz >= 8 ? ~0ULL : (1ULL << (sz * 8)) - 1ULL);
    if (g_pl011 && ipa >= VPHONE_UART0_BASE && ipa < VPHONE_UART0_BASE + 0x1000ULL) {
        return vphone_pl011_read(g_pl011, ipa & 0xfffULL);
    }
    if (g_pg && vphone_pg_handles_ipa(ipa)) {
        pthread_mutex_lock(&g_pg_lock);
        uint64_t r = vphone_pg_mmio_read(g_pg, ipa, sz);
        pthread_mutex_unlock(&g_pg_lock);
        return r;
    }
    if (g_usb && ipa >= VPHONE_USB_SIMPLE_MMIO_BASE && ipa < VPHONE_USB_SIMPLE_MMIO_BASE + VPHONE_USB_SIMPLE_MMIO_SIZE) {
        return vphone_usb_mmio_read(g_usb, ipa - VPHONE_USB_SIMPLE_MMIO_BASE, sz);
    }
    if (ipa >= VPHONE_SIMPLE_BLK_ROOT_BASE && ipa < VPHONE_SIMPLE_BLK_ROOT_BASE + VPHONE_SIMPLE_BLK_SIZE) {
        return simple_blk_read(&g_sblk_root, ipa - VPHONE_SIMPLE_BLK_ROOT_BASE, sz);
    }
    if (ipa >= VPHONE_SIMPLE_BLK_UTIL_BASE && ipa < VPHONE_SIMPLE_BLK_UTIL_BASE + VPHONE_SIMPLE_BLK_SIZE) {
        return simple_blk_read(&g_sblk_util, ipa - VPHONE_SIMPLE_BLK_UTIL_BASE, sz);
    }
    pthread_mutex_lock(&g_mmio_lock);
    uint64_t ret = 0, off = ipa & 0xfffULL;
    if (ipa == 0x400038ULL) {
        ret = ((uint64_t)arc4random() << 32) | (uint64_t)arc4random();
    } else if (ipa >= 0x400000ULL && ipa + sz <= 0x500000ULL) {
        memcpy(&ret, g_sv_buf + (ipa - 0x400000ULL), sz <= 8 ? sz : 8);
    } else if (ipa >= 0x600000ULL && ipa + sz <= 0x604000ULL) {
        memcpy(&ret, g_bmeas_buf + (ipa - 0x600000ULL), sz <= 8 ? sz : 8);
    }
    else if (ipa >= VPHONE_UART0_BASE && ipa < VPHONE_UART0_BASE + 0x1000ULL)
        ret = (off == 0x18) ? 0x90 : (off == 0x30) ? 0x301 : (off >= 0xfe0 && off <= 0xffc) ? pl_id_read(0x11, off) : 0;
    else if (ipa >= VPHONE_PL031_BASE && ipa < VPHONE_PL031_BASE + 0x1000ULL)
        ret = (off == 0x00) ? (uint32_t)time(NULL) : (off == 0x0c) ? 1 : (off >= 0xfe0 && off <= 0xffc) ? pl_id_read(0x31, off) : 0;
    else if (ipa >= VPHONE_PL061_BASE && ipa < VPHONE_PL061_BASE + 0x1000ULL)
        ret = g_pl061 ? vphone_pl061_read(g_pl061, off) : ((off >= 0xfe0 && off <= 0xffc) ? pl_id_read(0x61, off) : 0);
    else if (ipa >= VPHONE_PVPANIC_BASE && ipa < VPHONE_PVPANIC_BASE + 0x1000ULL)
        ret = vphone_pvpanic_read(off);
    else if (ipa >= VPHONE_AVP_RTC_BASE && ipa < VPHONE_AVP_RTC_BASE + 0x1000ULL) ret = (off == 0 || off == 8) ? (uint64_t)time(NULL) : 0;
    else if (ipa >= VPHONE_AES_BASE && ipa < VPHONE_AES_BASE + 0x10000ULL) {
        pthread_mutex_lock(&g_aes_lock);
        ret = (off == 0x08) ? g_aes.ctrl : (off == 0x0c) ? 0x3f80ULL : (off == 0x18) ? __atomic_load_n(&g_aes.irq_st, __ATOMIC_ACQUIRE) :
              (off == 0x1c) ? __atomic_load_n(&g_aes.irq_en, __ATOMIC_ACQUIRE) : (off == 0x20) ? g_aes.water :
              (off == 0x24) ? 2ULL : (off == 0x30) ? __atomic_load_n(&g_aes.hw_flag, __ATOMIC_ACQUIRE) : 0;
        pthread_mutex_unlock(&g_aes_lock);
    } else if (g_verbose && g_dfu_mode) {
        uint64_t cpc = 0; if (t_cpu) hv_vcpu_get_reg(t_cpu->vcpu, HV_REG_PC, &cpc);
        fprintf(stderr, "[DFU UNHANDLED R] ipa=0x%llx sz=%u pc=0x%llx\n", ipa, sz, cpc);
    }
    pthread_mutex_unlock(&g_mmio_lock);
    return ret;
}

static void mmio_write(const vmm_ctx_t *vctx, uint64_t ipa, uint32_t sz, uint64_t val, uint64_t pc, uint32_t cpu_id) {
    if (ipa >= VPHONE_SEP_MBOX_BASE && ipa < VPHONE_SEP_MBOX_BASE + 0x10000ULL) {
        if (g_sep) { ensure_sep_started(vctx); vphone_sep_mmio_write(g_sep, ipa, sz, val);
            if ((ipa & 0xfffULL) == 0x18 && (val & 0x10U)) vphone_sep_repulse_irq(g_sep); }
        return;
    }
    if (g_pci && vphone_pci_handles_ipa(g_pci, ipa)) { vphone_pci_mmio_write(g_pci, ipa, sz, val); return; }
    if (g_pl011 && ipa >= VPHONE_UART0_BASE && ipa < VPHONE_UART0_BASE + 0x1000ULL) {
        bool tx = false;
        vphone_pl011_write(g_pl011, ipa & 0xfffULL, val, &tx);
        if (tx) atomic_fetch_add(&g_uart_w_cnt, 1);
        return;
    }
    if (g_pg && vphone_pg_handles_ipa(ipa)) {
        pthread_mutex_lock(&g_pg_lock);
        vphone_pg_mmio_write(g_pg, ipa, sz, val);
        pthread_mutex_unlock(&g_pg_lock);
        return;
    }
    if (g_usb && ipa >= VPHONE_USB_SIMPLE_MMIO_BASE && ipa < VPHONE_USB_SIMPLE_MMIO_BASE + VPHONE_USB_SIMPLE_MMIO_SIZE) {
        vphone_usb_mmio_write(g_usb, ipa - VPHONE_USB_SIMPLE_MMIO_BASE, sz, val);
        return;
    }
    if (ipa >= VPHONE_SIMPLE_BLK_ROOT_BASE && ipa < VPHONE_SIMPLE_BLK_ROOT_BASE + VPHONE_SIMPLE_BLK_SIZE) {
        simple_blk_write(&g_sblk_root, ipa - VPHONE_SIMPLE_BLK_ROOT_BASE, val);
        return;
    }
    if (ipa >= VPHONE_SIMPLE_BLK_UTIL_BASE && ipa < VPHONE_SIMPLE_BLK_UTIL_BASE + VPHONE_SIMPLE_BLK_SIZE) {
        simple_blk_write(&g_sblk_util, ipa - VPHONE_SIMPLE_BLK_UTIL_BASE, val);
        return;
    }
    pthread_mutex_lock(&g_mmio_lock);
    if (ipa >= 0x400000ULL && ipa + sz <= 0x500000ULL) {
        memcpy(g_sv_buf + (ipa - 0x400000ULL), &val, sz <= 8 ? sz : 8);
    } else if (ipa >= 0x600000ULL && ipa + sz <= 0x604000ULL) {
        memcpy(g_bmeas_buf + (ipa - 0x600000ULL), &val, sz <= 8 ? sz : 8);
    }
    else if (ipa >= VPHONE_UART0_BASE && ipa < VPHONE_UART0_BASE + 0x1000ULL) {
        if ((ipa & 0xfffULL) == 0x00) { atomic_fetch_add(&g_uart_w_cnt, 1); putchar((int)(val & 0xff)); }
    } else if (ipa >= VPHONE_PL061_BASE && ipa < VPHONE_PL061_BASE + 0x1000ULL) {
        if (g_pl061) vphone_pl061_write(g_pl061, ipa & 0xfffULL, val);
    } else if (ipa >= VPHONE_PVPANIC_BASE && ipa < VPHONE_PVPANIC_BASE + 0x1000ULL) {
        vphone_pvpanic_write(ipa & 0xfffULL, val);
        fprintf(stderr, "[CPU%u PVPANIC] ipa=0x%llx val=0x%llx PC=0x%llx\n", cpu_id, ipa, val, pc);
    } else if (ipa >= VPHONE_AES_BASE && ipa < VPHONE_AES_BASE + 0x10000ULL) handle_aes_write(ipa & 0xfffULL, val);
    else if (g_verbose && g_dfu_mode) {
        fprintf(stderr, "[DFU UNHANDLED W] ipa=0x%llx sz=%u val=0x%llx pc=0x%llx\n", ipa, sz, val, pc);
    }
    pthread_mutex_unlock(&g_mmio_lock);
}

static void install_vbar_gl1_hooks_va(hv_vcpu_t vcpu, uint64_t vbar_va) {
    if (!vbar_va) return;
    pthread_mutex_lock(&g_vbar_lock);
    for (int i = 0; i < g_vbar_hook_cnt; i++) if (g_vbar_hooks[i].va == vbar_va) { pthread_mutex_unlock(&g_vbar_lock); return; }
    uint64_t pa0 = guest_va_to_pa_raw(vcpu, 0, vbar_va);
    if (!valid_dram(pa0, 4) || g_vbar_hook_cnt >= 8) { pthread_mutex_unlock(&g_vbar_lock); return; }
    for (int i = 0; i < g_vbar_hook_cnt; i++) if (g_vbar_hooks[i].pa0 == pa0) {
        g_vbar_hooks[g_vbar_hook_cnt] = g_vbar_hooks[i]; g_vbar_hooks[g_vbar_hook_cnt++].va = vbar_va;
        pthread_mutex_unlock(&g_vbar_lock); return;
    }
    vbar_hook_t *h = &g_vbar_hooks[g_vbar_hook_cnt++]; memset(h, 0, sizeof(*h)); h->va = vbar_va; h->pa0 = pa0;
    for (uint32_t slot = 0; slot < 16U; slot++) {
        uint64_t spa = guest_va_to_pa_raw(vcpu, 0, vbar_va + (uint64_t)slot * 0x80ULL);
        uint32_t orig_w = 0, hvc = 0xd4000002U | ((0x47e0U + slot) << 5);
        if (!valid_dram(spa, 4)) continue;
        memcpy(&orig_w, g_ram + (spa - g_dram_base), 4);
        if (!orig_w || orig_w == hvc) continue;
        h->orig[slot] = orig_w; h->patched[slot] = 1;
        memcpy(g_ram + (spa - g_dram_base), &hvc, 4);
        sys_icache_invalidate(g_ram + (spa - g_dram_base), 4);
    }
    __asm__ volatile("dsb ish" ::: "memory");
    if (g_verbose) printf("[VMM] Runtime VBAR_GL1 hooked VA=0x%llx PA0=0x%llx\n", vbar_va, pa0);
    pthread_mutex_unlock(&g_vbar_lock);
}

static uint64_t *s3_reg_slot(gxf_state_t *gxf, uint32_t op1, uint32_t crm, uint32_t op2) {
    if (op1 == 6 && crm == 1 && op2 == 5) return gxf->guarded ? &gxf->sprr_perm_el0 : &gxf->normal_sprr_perm_el0;
    if (op1 == 6 && crm == 1 && op2 == 6) return gxf->guarded ? &gxf->sprr_perm_el1 : &gxf->normal_sprr_perm_el1;
    return &gxf->s3_shadow[op1][crm][op2];
}

static void handle_s3_access(gxf_state_t *gxf, uint32_t is_r, uint32_t rt,
                             uint32_t op0, uint32_t op1, uint32_t crn, uint32_t crm, uint32_t op2, uint64_t pc) {
    if (op0 != 3 || crn != 15) {
        if (is_r) set_gpr(rt, 0);
        if (g_verbose) printf("[CPU%u S3 UNHANDLED] %c S%u_%u_c%u_c%u_%u PC=0x%llx\n", t_cpu->cpu_id, is_r?'R':'W', op0, op1, crn, crm, op2, pc);
        return;
    }
    if (is_r) {
        uint64_t v = (op1 == 6 && crm == 8 && op2 == 0) ? (gxf->guarded ? 1ULL : 0ULL) :
                     (op1 == 6 && crm == 12 && op2 == 4) ? 0xdeadbeef0001ULL : *s3_reg_slot(gxf, op1, crm, op2);
        set_gpr(rt, v);
    } else {
        uint64_t v = get_gpr(rt);
        if (op1 == 6 && crm == 1 && op2 == 5) { gxf->sprr_perm_el0 = v; if (!gxf->guarded && v != 0x8004000c8080ULL) gxf->normal_sprr_perm_el0 = v; sync_hw_sprr(t_cpu->vcpu, gxf); }
        else if (op1 == 6 && crm == 1 && op2 == 6) { gxf->sprr_perm_el1 = v; if (!gxf->guarded) gxf->normal_sprr_perm_el1 = v; sync_hw_sprr(t_cpu->vcpu, gxf); }
        else {
            *s3_reg_slot(gxf, op1, crm, op2) = v;
            if (op1 == 6 && crm == 10 && op2 == 2) {
                if (gxf->guarded) hv_vcpu_set_sys_reg(t_cpu->vcpu, HV_SYS_REG_VBAR_EL1, v);
                install_vbar_gl1_hooks_va(t_cpu->vcpu, v);
            }
        }
    }
}

static bool emulate_vbar_slot(gxf_state_t *gxf, uint32_t slot) {
    vbar_hook_t *h = NULL; uint64_t vbar_gl1 = gxf->s3_shadow[6][10][2];
    pthread_mutex_lock(&g_vbar_lock);
    for (int i = 0; i < g_vbar_hook_cnt; i++) if (g_vbar_hooks[i].va == vbar_gl1) { h = &g_vbar_hooks[i]; break; }
    pthread_mutex_unlock(&g_vbar_lock);
    if (!h || slot >= 16 || !h->patched[slot]) return false;
    uint32_t w = h->orig[slot]; uint64_t sva = vbar_gl1 + (uint64_t)slot * 0x80ULL;
    if ((w & 0xfc000000U) == 0x14000000U) hv_vcpu_set_reg(t_cpu->vcpu, HV_REG_PC, sva + (uint64_t)((int64_t)((int32_t)(w << 6) >> 6) * 4));
    else if ((w & 0x9f000000U) == 0x90000000U) {
        int64_t imm21 = ((int64_t)((w >> 5) & 0x7ffffU) << 2) | ((w >> 29) & 0x3U); if (imm21 & (1LL << 20)) imm21 -= (1LL << 21);
        set_gpr(w & 0x1fU, (sva & ~0xfffULL) + (uint64_t)(imm21 << 12)); hv_vcpu_set_reg(t_cpu->vcpu, HV_REG_PC, sva + 4);
    } else if ((w & 0x7f800000U) == 0x52800000U) {
        uint64_t val = ((uint64_t)((w >> 5) & 0xffffU)) << (((w >> 21) & 3U) * 16U);
        set_gpr(w & 0x1fU, ((w >> 31) & 1U) ? val : (val & 0xffffffffULL)); hv_vcpu_set_reg(t_cpu->vcpu, HV_REG_PC, sva + 4);
    } else if ((w & 0xffe0001fU) == 0xd4000002U) {
        uint32_t himm = (w >> 5) & 0xffffU;
        if (himm >= 0x8000U) {
            uint32_t ow = g_s3_descs[(himm - 0x8000U) >> 5];
            handle_s3_access(gxf, (ow >> 21) & 1U, himm & 0x1fU, 3, (ow >> 16) & 7U, (ow >> 12) & 0xfU, (ow >> 8) & 0xfU, (ow >> 5) & 7U, sva);
        }
        hv_vcpu_set_reg(t_cpu->vcpu, HV_REG_PC, sva + 4);
    } else if ((w & 0xffd00000U) == 0xd5100000U) {
        uint32_t key = w & ~0x1fU, rt = w & 0x1fU, is_r = (w >> 21) & 1U;
        hv_sys_reg_t sr = 0;
        if      (key == 0xd5300180U || key == 0xd5100180U) sr = HV_SYS_REG_DBGBVR1_EL1;
        else if (g_has_dbg45 && (key == 0xd5300480U || key == 0xd5100480U)) sr = HV_SYS_REG_DBGBVR4_EL1;
        else if (g_has_dbg45 && (key == 0xd5300580U || key == 0xd5100580U)) sr = HV_SYS_REG_DBGBVR5_EL1;
        else if (g_has_amair && (key == 0xd538a300U || key == 0xd518a300U)) sr = HV_SYS_REG_AMAIR_EL1;
        else if (g_has_afsr0 && (key == 0xd5385100U || key == 0xd5185100U)) sr = HV_SYS_REG_AFSR0_EL1;
        else if (!g_has_afsr0 && g_has_mdccint && (key == 0xd5300200U || key == 0xd5100200U)) sr = HV_SYS_REG_MDCCINT_EL1;
        else if (key == 0xd5385120U || key == 0xd5185120U) sr = HV_SYS_REG_AFSR1_EL1;
        else if (key == 0xd538d020U || key == 0xd518d020U) sr = HV_SYS_REG_CONTEXTIDR_EL1;
        else if (g_has_csv2_2 && (key == 0xd53bd0e0U || key == 0xd51bd0e0U)) {
            if (__builtin_available(macOS 15.2, *)) sr = HV_SYS_REG_SCXTNUM_EL0;
            else return false;
        } else if (!g_has_dbg45 && g_has_csv2_2 && (key == 0xd538d0e0U || key == 0xd518d0e0U)) {
            if (__builtin_available(macOS 15.2, *)) sr = HV_SYS_REG_SCXTNUM_EL1;
            else return false;
        } else return false;
        if (is_r) { uint64_t v = 0; hv_vcpu_get_sys_reg(t_cpu->vcpu, sr, &v); set_gpr((int)rt, v); }
        else hv_vcpu_set_sys_reg(t_cpu->vcpu, sr, get_gpr((int)rt));
        hv_vcpu_set_reg(t_cpu->vcpu, HV_REG_PC, sva + 4);
    } else if (w == 0xd503201fU) hv_vcpu_set_reg(t_cpu->vcpu, HV_REG_PC, sva + 4);
    else return false;
    return true;
}

static void swap_el1_ctx(hv_vcpu_t vcpu, gxf_state_t *gxf, bool save) {
    static const hv_sys_reg_t regs[6] = {HV_SYS_REG_SP_EL1, HV_SYS_REG_VBAR_EL1, HV_SYS_REG_ELR_EL1, HV_SYS_REG_SPSR_EL1, HV_SYS_REG_ESR_EL1, HV_SYS_REG_FAR_EL1};
    if (save) {
        for (int i = 0; i < 6; i++) hv_vcpu_get_sys_reg(vcpu, regs[i], &gxf->el1_saved[i]);
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SP_EL1, gxf->sp_gl1);
        if (gxf->s3_shadow[6][10][2]) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_VBAR_EL1, gxf->s3_shadow[6][10][2]);
    } else {
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SP_EL1, &gxf->sp_gl1);
        for (int i = 0; i < 6; i++) hv_vcpu_set_sys_reg(vcpu, regs[i], gxf->el1_saved[i]);
    }
}

static inline void kick_peer_cpus_for_l1(uint32_t self_id, uint64_t target_l1, bool broadcast) {
    if (g_smp_cpus <= 1U) return;
    atomic_thread_fence(memory_order_seq_cst);
    hv_vcpu_t list[VPHONE_MAX_AP_CPUS]; uint32_t n = 0;
    for (uint32_t c = 0; c < g_smp_cpus; c++) {
        if (c == self_id || !atomic_load_explicit(&g_ap_active[c], memory_order_acquire)) continue;
        uint64_t pl1 = atomic_load_explicit(&g_ap_active_l1[c], memory_order_seq_cst);
        if (pl1 && (broadcast || pl1 == target_l1)) list[n++] = g_ap_vcpus[c];
    }
    if (n) hv_vcpus_exit(list, n);
}

static inline void publish_va_ring(uint64_t target_l1, uint64_t va, uint32_t npages) {
    /* Paired pre-publish (pending) and post-publish (done) counters prevent torn reader snapshots. */
    uint32_t eidx = 0;
    if (target_l1 == 1ULL) {
        vphone_shadow_bump_shared_l2_gen();
        atomic_fetch_add_explicit(&g_shared_va_pending, 1ULL, memory_order_seq_cst);
    } else {
        eidx = epoch_idx(target_l1);
        atomic_fetch_add_explicit(&g_root_va_pending[eidx], 1ULL, memory_order_seq_cst);
    }
    uint64_t s = atomic_fetch_add_explicit(&g_va_seq, 1ULL, memory_order_acq_rel);
    va_ring_ent_t *e = &g_va_ring[s & (VA_RING_SZ - 1U)];
    atomic_store_explicit(&e->tag, 0, memory_order_relaxed);
    atomic_store_explicit(&e->l1, target_l1, memory_order_relaxed);
    atomic_store_explicit(&e->va, va, memory_order_relaxed);
    atomic_store_explicit(&e->npages, npages ? npages : 1U, memory_order_relaxed);
    atomic_store_explicit(&e->tag, s + 1ULL, memory_order_release);
    if (target_l1 == 1ULL) {
        atomic_fetch_add_explicit(&g_shared_va_done, 1ULL, memory_order_release);
    } else {
        atomic_fetch_add_explicit(&g_root_va_done[eidx], 1ULL, memory_order_release);
    }
}

static inline uint64_t guest_l1_to_l2(uint64_t l1_pa, uint64_t va) {
    if (!valid_dram(l1_pa, VPHONE_PAGE_SZ)) return 0;
    uint32_t i1 = (uint32_t)((va >> 36) & 0x7ffULL);
    uint64_t e1 = ((const uint64_t *)(g_ram + (l1_pa - g_dram_base)))[i1];
    return ((e1 & 3ULL) == 3ULL) ? (e1 & 0x0000ffffffffc000ULL) : 0;
}

static inline void publish_user_range(uint64_t root_pa, uint64_t va, uint32_t npages, uint64_t al1, uint64_t *kick_l1, bool *kick_bcast) {
    uint64_t l2_pa = guest_l1_to_l2(root_pa, va);
    uint64_t owner = l2_pa ? vphone_shadow_get_l2_owner(l2_pa) : 0;
    bool is_nested = atomic_load_explicit(&g_is_nested_pmap[epoch_idx(root_pa)], memory_order_acquire) != 0 ||
                     (owner != 0 && owner != root_pa) ||
                     (al1 && root_pa != al1 && l2_pa && guest_l1_to_l2(al1, va) == l2_pa);
    if (!is_nested && npages > 1U) {
        uint64_t end_va = va + (uint64_t)(npages - 1U) * VPHONE_PAGE_SZ;
        if ((va >> 36) != (end_va >> 36)) {
            uint64_t l2_end = guest_l1_to_l2(root_pa, end_va);
            uint64_t o_end = l2_end ? vphone_shadow_get_l2_owner(l2_end) : 0;
            if ((o_end != 0 && o_end != root_pa) || (al1 && root_pa != al1 && l2_end && guest_l1_to_l2(al1, end_va) == l2_end))
                is_nested = true;
        }
    }
    if (is_nested) {
        atomic_store_explicit(&g_is_nested_pmap[epoch_idx(root_pa)], 1, memory_order_release);
        publish_va_ring(1ULL, va, npages);
        *kick_bcast = true;
    } else if (owner == root_pa || root_pa == al1) {
        publish_va_ring(root_pa, va, npages);
        if (!*kick_l1 || *kick_l1 == root_pa) *kick_l1 = root_pa;
        else *kick_bcast = true;
    } else {
        atomic_fetch_add_explicit(&g_root_epoch[epoch_idx(root_pa)], 1, memory_order_release);
        if (!*kick_l1 || *kick_l1 == root_pa) *kick_l1 = root_pa;
        else *kick_bcast = true;
    }
}

static inline root_cache_ent_t *root_cache_lookup(vphone_ap_cpu_t *cpu, uint64_t root_pa) {
    uint32_t set = (uint32_t)((root_pa >> 14) & (ROOT_CACHE_SETS - 1U));
    for (uint32_t w = 0; w < ROOT_CACHE_WAYS; w++)
        if (cpu->root_cache[set][w].guest_l1 == root_pa) return &cpu->root_cache[set][w];
    return NULL;
}

static inline root_cache_ent_t *root_cache_slot_for_insert(vphone_ap_cpu_t *cpu, uint64_t root_pa) {
    uint32_t set = (uint32_t)((root_pa >> 14) & (ROOT_CACHE_SETS - 1U));
    for (uint32_t w = 0; w < ROOT_CACHE_WAYS; w++)
        if (cpu->root_cache[set][w].guest_l1 == root_pa || cpu->root_cache[set][w].guest_l1 == 0)
            return &cpu->root_cache[set][w];
    uint32_t victim = (cpu->root_cache_rr[set]++) & (ROOT_CACHE_WAYS - 1U);
    return &cpu->root_cache[set][victim];
}

static uint64_t sync_cpu_shadow_full(vphone_ap_cpu_t *cpu, uint64_t root_pa, bool *out_tlbi) {
    if (cpu->last_sprr0 != cpu->gxf.normal_sprr_perm_el0 || cpu->last_sprr1 != cpu->gxf.normal_sprr_perm_el1)
        cpu->sprr_gen++;
    /* Publish active L1 before sampling epochs/ring so concurrent writers cannot miss kicking us. */
    atomic_store_explicit(&g_ap_active_l1[cpu->cpu_id], root_pa, memory_order_seq_cst);
    uint32_t eidx = epoch_idx(root_pa);
    uint64_t ep = atomic_load_explicit(&g_root_epoch[eidx], memory_order_acquire),
             nfseq = atomic_load_explicit(&g_nested_full_seq, memory_order_acquire),
             r_done = atomic_load_explicit(&g_root_va_done[eidx], memory_order_acquire),
             s_done = atomic_load_explicit(&g_shared_va_done, memory_order_acquire),
             vseq = atomic_load_explicit(&g_va_seq, memory_order_acquire),
             r_pending = atomic_load_explicit(&g_root_va_pending[eidx], memory_order_acquire),
             s_pending = atomic_load_explicit(&g_shared_va_pending, memory_order_acquire);
    uint64_t sr = vphone_shadow_sync_full(cpu->shadow, root_pa, cpu->gxf.normal_sprr_perm_el0, cpu->gxf.normal_sprr_perm_el1, out_tlbi);
    cpu->gxf.active_shadow_guest_l1 = sr ? root_pa : 0; cpu->gxf.active_shadow_root_pa = sr;
    if (!sr) atomic_store_explicit(&g_ap_active_l1[cpu->cpu_id], 0, memory_order_seq_cst);
    if (sr) {
        uint64_t rv = (r_done == r_pending) ? r_done : ~0ULL;
        uint64_t sv = (s_done == s_pending) ? s_done : ~0ULL;
        cpu->last_root_epoch = ep; cpu->last_nested_full_seq = nfseq;
        cpu->last_va_seq = vseq; cpu->last_root_va_seq = rv; cpu->last_shared_va_seq = sv;
        cpu->last_sprr0 = cpu->gxf.normal_sprr_perm_el0; cpu->last_sprr1 = cpu->gxf.normal_sprr_perm_el1;
        root_cache_ent_t *rc = root_cache_slot_for_insert(cpu, root_pa);
        *rc = (root_cache_ent_t){
            root_pa, sr, ep, nfseq, vseq, rv, sv, vphone_shadow_arena_gen(cpu->shadow), cpu->sprr_gen, cpu->last_sprr0, cpu->last_sprr1
        };
    }
    return sr;
}

static bool drain_va_ring_for_root(vphone_ap_cpu_t *cpu, uint64_t root_pa, uint64_t from_seq, uint64_t to_seq, uint8_t *out_tlbi, uint64_t *out_va) {
    if (to_seq - from_seq >= VA_RING_SZ) return false;
    for (uint64_t s = from_seq; s < to_seq; s++) {
        va_ring_ent_t *e = &g_va_ring[s & (VA_RING_SZ - 1U)];
        if (atomic_load_explicit(&e->tag, memory_order_acquire) != s + 1ULL) return false;
        uint64_t el1 = atomic_load_explicit(&e->l1, memory_order_relaxed);
        uint64_t eva = atomic_load_explicit(&e->va, memory_order_relaxed);
        uint32_t enp = atomic_load_explicit(&e->npages, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&e->tag, memory_order_relaxed) != s + 1ULL) return false;
        if (el1 != root_pa && el1 != 1ULL) continue;
        bool vt = false;
        if (!vphone_shadow_sync_range(cpu->shadow, root_pa, eva, enp,
                                      cpu->gxf.normal_sprr_perm_el0,
                                      cpu->gxf.normal_sprr_perm_el1, &vt)) {
            if (vt) tlbi_merge(out_tlbi, out_va, TLBI_ALL, 0);
            return false;
        }
        if (vt) {
            uint8_t k = (el1 == 1ULL) ? TLBI_ALL : ((enp <= 1U) ? TLBI_VA : TLBI_ASID);
            tlbi_merge(out_tlbi, out_va, k, eva);
        }
    }
    return true;
}

static void sync_cpu_shadow_full_and_reload(vphone_ap_cpu_t *cpu, uint64_t root_pa,
                                            uint8_t *out_tlbi, uint64_t *out_va) {
    uint64_t prev_sr = cpu->gxf.active_shadow_root_pa;
    bool ft = false;
    uint64_t sr = sync_cpu_shadow_full(cpu, root_pa, &ft);
    if (sr != prev_sr) {
        uint64_t asid = cpu->gxf.guest_ttbr0_el1 & 0xffff000000000000ULL;
        hv_vcpu_set_sys_reg(cpu->vcpu, HV_SYS_REG_TTBR0_EL1,
                            sr ? (asid | sr) : cpu->gxf.guest_ttbr0_el1);
        ft = true;
    }
    if (ft) tlbi_merge(out_tlbi, out_va, TLBI_ALL, 0);
}

static void sync_cpu_shadow_incremental(vphone_ap_cpu_t *cpu, uint64_t al1, uint8_t *out_tlbi, uint64_t *out_va) {
    uint32_t eidx = epoch_idx(al1);
    uint64_t ep = atomic_load_explicit(&g_root_epoch[eidx], memory_order_acquire),
             nfseq = atomic_load_explicit(&g_nested_full_seq, memory_order_acquire);
    if (ep == cpu->last_root_epoch && nfseq == cpu->last_nested_full_seq) {
        uint64_t r_done = atomic_load_explicit(&g_root_va_done[eidx], memory_order_acquire),
                 s_done = atomic_load_explicit(&g_shared_va_done, memory_order_acquire),
                 vseq = atomic_load_explicit(&g_va_seq, memory_order_acquire),
                 r_pending = atomic_load_explicit(&g_root_va_pending[eidx], memory_order_acquire),
                 s_pending = atomic_load_explicit(&g_shared_va_pending, memory_order_acquire);
        if (vseq == cpu->last_va_seq) return;
        if (r_done == r_pending && r_done == cpu->last_root_va_seq &&
            s_done == s_pending && s_done == cpu->last_shared_va_seq) {
            cpu->last_va_seq = vseq;
            root_cache_ent_t *rc = root_cache_lookup(cpu, al1);
            if (rc) rc->va_seq = vseq;
            return;
        }
        if (drain_va_ring_for_root(cpu, al1, cpu->last_va_seq, vseq, out_tlbi, out_va)) {
            cpu->last_va_seq = vseq;
            if (r_done == r_pending) cpu->last_root_va_seq = r_done;
            if (s_done == s_pending) cpu->last_shared_va_seq = s_done;
            root_cache_ent_t *rc = root_cache_lookup(cpu, al1);
            if (rc) {
                rc->va_seq = vseq;
                if (r_done == r_pending) rc->root_va_seq = r_done;
                if (s_done == s_pending) rc->shared_va_seq = s_done;
            }
            return;
        }
    }
    sync_cpu_shadow_full_and_reload(cpu, al1, out_tlbi, out_va);
}

static void arm_tlbi_or_jump(const vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint8_t tlbi_kind, uint64_t tlbi_va, uint64_t ret_pc) {
    if (tlbi_kind != TLBI_NONE) {
        if (t_cpu->gxf.guarded) {
            tlbi_merge(&t_cpu->gxf.deferred_tlbi, &t_cpu->gxf.deferred_tlbi_va, tlbi_kind, tlbi_va);
            update_dbgbvr0(vcpu, &t_cpu->gxf);
            return;
        }
        uint64_t sct1 = 0, tt1 = 0, ret_cpsr = 0;
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &sct1); hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR1_EL1, &tt1);
        hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &ret_cpsr);
        bool stub_ok = (sct1 & 1ULL) && (ret_cpsr & 0xfULL) && vctx->tlbi_stub_pa && !t_cpu->gxf.pending_tlbi_ret_pc;
        if (stub_ok && t_cpu->tlbi_stub_tt1 != tt1) {
            if (va_to_pa(tt1, vctx->tlbi_stub_va) == vctx->tlbi_stub_pa) t_cpu->tlbi_stub_tt1 = tt1;
            else stub_ok = false;
        }
        if (stub_ok) {
            t_cpu->gxf.pending_tlbi_ret_pc = ret_pc; t_cpu->gxf.pending_tlbi_cpsr = ret_cpsr;
            hv_vcpu_set_reg(vcpu, HV_REG_CPSR, ret_cpsr | 0xc0ULL);
            uint64_t asid = t_cpu->gxf.guest_ttbr0_el1 & 0xffff000000000000ULL;
            if (tlbi_kind == TLBI_VA && asid != 0) {
                t_cpu->gxf.pending_tlbi_x0 = get_gpr(0); t_cpu->gxf.pending_tlbi_restore_x0 = true;
                hv_vcpu_set_reg(vcpu, HV_REG_X0, asid | ((tlbi_va >> 12) & 0xfffffffffffULL));
                hv_vcpu_set_reg(vcpu, HV_REG_PC, vctx->tlbi_stub_va + 20ULL);
            } else if (tlbi_kind == TLBI_ASID && asid != 0) {
                t_cpu->gxf.pending_tlbi_x0 = get_gpr(0); t_cpu->gxf.pending_tlbi_restore_x0 = true;
                hv_vcpu_set_reg(vcpu, HV_REG_X0, asid);
                hv_vcpu_set_reg(vcpu, HV_REG_PC, vctx->tlbi_stub_va + 40ULL);
            } else {
                t_cpu->gxf.pending_tlbi_restore_x0 = false;
                hv_vcpu_set_reg(vcpu, HV_REG_PC, vctx->tlbi_stub_va);
            }
            return;
        }
        tlbi_merge(&t_cpu->gxf.deferred_tlbi, &t_cpu->gxf.deferred_tlbi_va, tlbi_kind, tlbi_va);
        update_dbgbvr0(vcpu, &t_cpu->gxf);
    }
    hv_vcpu_set_reg(vcpu, HV_REG_PC, ret_pc);
}

static void sync_cpu_shadow_sprr(vphone_ap_cpu_t *cpu, uint64_t root_pa, uint8_t *out_tlbi, uint64_t *out_va) {
    uint32_t eidx = epoch_idx(root_pa);
    uint64_t ep = atomic_load_explicit(&g_root_epoch[eidx], memory_order_acquire),
             nfseq = atomic_load_explicit(&g_nested_full_seq, memory_order_acquire);
    if (ep == cpu->last_root_epoch && nfseq == cpu->last_nested_full_seq) {
        uint64_t r_done = atomic_load_explicit(&g_root_va_done[eidx], memory_order_acquire),
                 s_done = atomic_load_explicit(&g_shared_va_done, memory_order_acquire),
                 vseq = atomic_load_explicit(&g_va_seq, memory_order_acquire),
                 r_pending = atomic_load_explicit(&g_root_va_pending[eidx], memory_order_acquire),
                 s_pending = atomic_load_explicit(&g_shared_va_pending, memory_order_acquire);
        bool drained = (vseq == cpu->last_va_seq);
        if (!drained && r_done == r_pending && r_done == cpu->last_root_va_seq &&
            s_done == s_pending && s_done == cpu->last_shared_va_seq) {
            cpu->last_va_seq = vseq;
            root_cache_ent_t *rc = root_cache_lookup(cpu, root_pa);
            if (rc) rc->va_seq = vseq;
            drained = true;
        } else if (!drained && drain_va_ring_for_root(cpu, root_pa, cpu->last_va_seq, vseq, out_tlbi, out_va)) {
            cpu->last_va_seq = vseq;
            if (r_done == r_pending) cpu->last_root_va_seq = r_done;
            if (s_done == s_pending) cpu->last_shared_va_seq = s_done;
            root_cache_ent_t *rc = root_cache_lookup(cpu, root_pa);
            if (rc) {
                rc->va_seq = vseq;
                if (r_done == r_pending) rc->root_va_seq = r_done;
                if (s_done == s_pending) rc->shared_va_seq = s_done;
            }
            drained = true;
        }
        bool st = false;
        if (drained && vphone_shadow_sync_sprr(cpu->shadow, root_pa, cpu->gxf.normal_sprr_perm_el0, cpu->gxf.normal_sprr_perm_el1, &st)) {
            if (st) tlbi_merge(out_tlbi, out_va, TLBI_ALL, 0);
            if (cpu->last_sprr0 != cpu->gxf.normal_sprr_perm_el0 || cpu->last_sprr1 != cpu->gxf.normal_sprr_perm_el1)
                cpu->sprr_gen++;
            cpu->last_sprr0 = cpu->gxf.normal_sprr_perm_el0; cpu->last_sprr1 = cpu->gxf.normal_sprr_perm_el1;
            root_cache_ent_t *rc = root_cache_lookup(cpu, root_pa);
            if (rc) {
                rc->sprr_gen = cpu->sprr_gen;
                rc->sprr0 = cpu->last_sprr0;
                rc->sprr1 = cpu->last_sprr1;
            }
            return;
        }
    }
    sync_cpu_shadow_full_and_reload(cpu, root_pa, out_tlbi, out_va);
}

static bool handle_hvc(const vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint32_t imm, uint64_t pc) {
    gxf_state_t *gxf = &t_cpu->gxf;
    t_cpu->hvc_cnt++;
    if (imm >= 0x4500U && imm < 0x4520U) { t_cpu->ttbr0_rd_cnt++; set_gpr(imm & 0x1fU, gxf->guest_ttbr0_el1); }
    else if (imm >= 0x4520U && imm < 0x4540U) {
        t_cpu->ttbr0_wr_cnt++;
        uint64_t v = get_gpr(imm & 0x1fU), prev = gxf->active_shadow_guest_l1, root = v & 0x0000ffffffffc000ULL, asid = v & 0xffff000000000000ULL, sct = 0;
        gxf->guest_ttbr0_el1 = v; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &sct);
        uint8_t tlbi_k = TLBI_NONE; uint64_t tlbi_va = 0;
        if ((sct & 1ULL) && t_cpu->genter_cnt > 0 && valid_dram(root, VPHONE_PAGE_SZ) && !(asid == 0 && root < vctx->top_of_k)) {
            atomic_store_explicit(&g_ap_active_l1[t_cpu->cpu_id], root, memory_order_seq_cst);
            uint32_t eidx = epoch_idx(root);
            uint64_t ep = atomic_load_explicit(&g_root_epoch[eidx], memory_order_acquire),
                     nfseq = atomic_load_explicit(&g_nested_full_seq, memory_order_acquire),
                     r_done = atomic_load_explicit(&g_root_va_done[eidx], memory_order_acquire),
                     s_done = atomic_load_explicit(&g_shared_va_done, memory_order_acquire),
                     vseq = atomic_load_explicit(&g_va_seq, memory_order_acquire),
                     r_pending = atomic_load_explicit(&g_root_va_pending[eidx], memory_order_acquire),
                     s_pending = atomic_load_explicit(&g_shared_va_pending, memory_order_acquire),
                     sr = gxf->active_shadow_root_pa;
            if (root == prev && ep == t_cpu->last_root_epoch && nfseq == t_cpu->last_nested_full_seq &&
                t_cpu->last_sprr0 == gxf->normal_sprr_perm_el0 && t_cpu->last_sprr1 == gxf->normal_sprr_perm_el1) {
                if (vseq != t_cpu->last_va_seq) {
                    if (r_done == r_pending && r_done == t_cpu->last_root_va_seq &&
                        s_done == s_pending && s_done == t_cpu->last_shared_va_seq) {
                        t_cpu->last_va_seq = vseq;
                        root_cache_ent_t *rc = root_cache_lookup(t_cpu, root);
                        if (rc) rc->va_seq = vseq;
                    } else if (drain_va_ring_for_root(t_cpu, root, t_cpu->last_va_seq, vseq, &tlbi_k, &tlbi_va)) {
                        t_cpu->last_va_seq = vseq;
                        if (r_done == r_pending) t_cpu->last_root_va_seq = r_done;
                        if (s_done == s_pending) t_cpu->last_shared_va_seq = s_done;
                        root_cache_ent_t *rc = root_cache_lookup(t_cpu, root);
                        if (rc) {
                            rc->va_seq = vseq;
                            if (r_done == r_pending) rc->root_va_seq = r_done;
                            if (s_done == s_pending) rc->shared_va_seq = s_done;
                        }
                    } else {
                        uint64_t prev_sr = sr;
                        bool ft = false; sr = sync_cpu_shadow_full(t_cpu, root, &ft);
                        if (ft || sr != prev_sr) tlbi_merge(&tlbi_k, &tlbi_va, TLBI_ALL, 0);
                    }
                }
            } else {
                root_cache_ent_t *rc = root_cache_lookup(t_cpu, root);
                bool hit = false;
                if (rc && rc->shadow_root &&
                    rc->arena_gen == vphone_shadow_arena_gen(t_cpu->shadow) &&
                    rc->root_epoch == ep && rc->nested_full_seq == nfseq &&
                    rc->sprr_gen == t_cpu->sprr_gen &&
                    rc->sprr0 == gxf->normal_sprr_perm_el0 && rc->sprr1 == gxf->normal_sprr_perm_el1 &&
                    t_cpu->last_sprr0 == gxf->normal_sprr_perm_el0 && t_cpu->last_sprr1 == gxf->normal_sprr_perm_el1) {
                    if (rc->va_seq == vseq ||
                        (r_done == r_pending && r_done == rc->root_va_seq &&
                         s_done == s_pending && s_done == rc->shared_va_seq)) {
                        rc->va_seq = vseq;
                        hit = true;
                    } else if (drain_va_ring_for_root(t_cpu, root, rc->va_seq, vseq, &tlbi_k, &tlbi_va)) {
                        rc->va_seq = vseq;
                        if (r_done == r_pending) rc->root_va_seq = r_done;
                        if (s_done == s_pending) rc->shared_va_seq = s_done;
                        hit = true;
                    }
                }
                if (hit) {
                    sr = rc->shadow_root;
                    gxf->active_shadow_guest_l1 = root; gxf->active_shadow_root_pa = sr;
                    t_cpu->last_root_epoch = ep; t_cpu->last_nested_full_seq = nfseq;
                    t_cpu->last_va_seq = vseq; t_cpu->last_root_va_seq = rc->root_va_seq; t_cpu->last_shared_va_seq = rc->shared_va_seq;
                } else {
                    bool ft = false; sr = sync_cpu_shadow_full(t_cpu, root, &ft);
                    if (ft) tlbi_merge(&tlbi_k, &tlbi_va, TLBI_ALL, 0);
                }
            }
            if (!sr) atomic_store_explicit(&g_ap_active_l1[t_cpu->cpu_id], 0, memory_order_seq_cst);
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_TTBR0_EL1, sr ? (asid | sr) : v);
            update_dbgbvr0(vcpu, gxf);
            if (asid == 0 && sr && !prev) tlbi_merge(&tlbi_k, &tlbi_va, TLBI_ALL, 0);
        } else { gxf->active_shadow_guest_l1 = 0; gxf->active_shadow_root_pa = 0; atomic_store_explicit(&g_ap_active_l1[t_cpu->cpu_id], 0, memory_order_seq_cst); hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_TTBR0_EL1, v); update_dbgbvr0(vcpu, gxf); if (asid == 0 && prev) tlbi_merge(&tlbi_k, &tlbi_va, TLBI_ALL, 0); }
        if (tlbi_k != TLBI_NONE) arm_tlbi_or_jump(vctx, vcpu, tlbi_k, tlbi_va, pc);
    } else if (imm >= 0x4540U && imm < 0x4560U) {
        uint64_t raw = get_gpr(imm & 0x1fU), nv = raw | (1ULL << 23), cv = 0;
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &cv);
        if (((cv & 0xc8002000ULL) == 0xc8002000ULL || gxf->hw_pac_off) && (nv & 1ULL)) {
            int np = ((raw & 0xc8002000ULL) == 0);
            if (np != gxf->want_el0_nopac) {
                gxf->want_el0_nopac = np;
                update_dbgbvr0(vcpu, gxf);
            }
            nv |= 0xc8002000ULL; gxf->hw_pac_off = 0;
        }
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, nv);
        uint64_t cp = 0; hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &cp); if (cp & (1ULL << 22)) hv_vcpu_set_reg(vcpu, HV_REG_CPSR, cp & ~(1ULL << 22));
    } else if (imm >= 0x4560U && imm < 0x4580U) {
        uint64_t cv = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &cv);
        if (gxf->want_el0_nopac) cv &= ~0xc8002000ULL;
        set_gpr(imm & 0x1fU, cv);
    } else if (imm == 0x5057U) {
        atomic_fetch_add(&g_tlbi_cnt, 1);
        if (gxf->pending_tlbi_restore_x0) { hv_vcpu_set_reg(vcpu, HV_REG_X0, gxf->pending_tlbi_x0); gxf->pending_tlbi_restore_x0 = false; }
        hv_vcpu_set_reg(vcpu, HV_REG_CPSR, gxf->pending_tlbi_cpsr);
        hv_vcpu_set_reg(vcpu, HV_REG_PC, gxf->pending_tlbi_ret_pc); gxf->pending_tlbi_ret_pc = 0;
    } else if (imm >= 0x4740U && imm < 0x4760U) {
        t_cpu->genter_cnt++; uint32_t gimm = imm - 0x4740U;
        if (!gimm) {
            t_cpu->pending_op = 0;
            uint64_t x16 = get_gpr(16); uint32_t op = (uint32_t)(x16 & 0xffffU);
            if ((x16 >> 16) == 0ULL && op >= 1U && op <= 15U) {
                t_cpu->pending_op = op; t_cpu->pending_x16 = x16;
                t_cpu->pending_x0 = get_gpr(0); t_cpu->pending_x1 = get_gpr(1); t_cpu->pending_x2 = get_gpr(2);
            }
        } else if (gimm == 1U) {
            /* SPTM re-entry after yield/preemption: conservatively force full resync on gexit. */
            t_cpu->pending_op = 0xffU;
        } else {
            t_cpu->pending_op = 0;
        }
        uint64_t cp = 0; hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &cp);
        uint64_t aspsr = get_aspsr_gl1(vcpu, gxf);
        set_elr_gl1(vcpu, gxf, pc);
        set_spsr_gl1(vcpu, gxf, cp);
        set_aspsr_gl1(vcpu, gxf, (aspsr | 1ULL) & 0xffffffffULL);
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AFSR1_EL1, 1ULL);
        set_esr_gl1(vcpu, gxf, (0x16ULL << 26) | gimm);
        hv_vcpu_set_reg(vcpu, HV_REG_CPSR, 0x3c5); swap_el1_ctx(vcpu, gxf, true);
        gxf->guarded = 1; gxf->in_gl0 = 0; sync_hw_sprr(vcpu, gxf);
        update_dbgbvr0(vcpu, gxf); hv_vcpu_set_reg(vcpu, HV_REG_PC, gxf->s3_shadow[6][8][1]);
    } else if (imm == 0x4760U) {
        t_cpu->gexit_cnt++; swap_el1_ctx(vcpu, gxf, false); gxf->guarded = 0; gxf->in_gl0 = 0;
        update_dbgbvr0(vcpu, gxf);
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AFSR1_EL1, 0ULL);
        gxf->sprr_perm_el0 = gxf->normal_sprr_perm_el0; gxf->sprr_perm_el1 = gxf->normal_sprr_perm_el1;
        sync_hw_sprr(vcpu, gxf);
        uint64_t spsr_gl1 = get_spsr_gl1(vcpu, gxf), sct = 0, al1 = gxf->active_shadow_guest_l1;
        uint64_t rcp = spsr_gl1 & 0xffffffffULL & ~(1ULL << 22);
        hv_vcpu_set_reg(vcpu, HV_REG_CPSR, rcp); hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &sct);
        if (sct & (1ULL << 57)) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, sct & ~(1ULL << 57));
        uint8_t tlbi_k = TLBI_NONE; uint64_t tlbi_va = 0;
        uint64_t kick_l1 = 0; bool kick_bcast = false;
        uint32_t pop = t_cpu->pending_op; t_cpu->pending_op = 0;
        if (pop == 2U && t_cpu->pending_x16 == 2ULL) {
            uint64_t x0 = t_cpu->pending_x0, x1 = t_cpu->pending_x1;
            if (x1 && x1 < 0x0001000000000000ULL && valid_dram(x0, VPHONE_PAGE_SZ))
                publish_user_range(x0, x1, 1U, al1, &kick_l1, &kick_bcast);
        } else if ((pop == 5U || pop == 7U) && t_cpu->pending_x16 == pop) {
            uint64_t x0 = t_cpu->pending_x0, x1 = t_cpu->pending_x1, x2 = t_cpu->pending_x2;
            if (x1 < 0x0001000000000000ULL && valid_dram(x0, VPHONE_PAGE_SZ)) {
                if (x2 >= 1ULL && x2 <= 2048ULL) {
                    publish_user_range(x0, x1, (uint32_t)x2, al1, &kick_l1, &kick_bcast);
                } else {
                    bool is_nested = atomic_load_explicit(&g_is_nested_pmap[epoch_idx(x0)], memory_order_acquire) != 0;
                    if (!is_nested) {
                        uint64_t l2_pa = guest_l1_to_l2(x0, x1);
                        uint64_t owner = l2_pa ? vphone_shadow_get_l2_owner(l2_pa) : 0;
                        if ((owner != 0 && owner != x0) || (al1 && x0 != al1 && l2_pa && guest_l1_to_l2(al1, x1) == l2_pa))
                            is_nested = true;
                    }
                    if (is_nested) {
                        atomic_store_explicit(&g_is_nested_pmap[epoch_idx(x0)], 1, memory_order_release);
                        vphone_shadow_bump_shared_l2_gen();
                        atomic_fetch_add_explicit(&g_nested_full_seq, 1, memory_order_release);
                        kick_bcast = true;
                    } else {
                        atomic_fetch_add_explicit(&g_root_epoch[epoch_idx(x0)], 1, memory_order_release);
                        kick_l1 = x0;
                    }
                }
            }
        } else if ((pop == 6U || pop == 8U) && t_cpu->pending_x16 == pop) {
            uint64_t x1 = t_cpu->pending_x1, x2 = t_cpu->pending_x2;
            if (x2 == 1ULL && valid_dram(x1, 16)) {
                const uint64_t *desc = (const uint64_t *)(g_ram + (x1 - g_dram_base));
                uint64_t r = desc[0], va = desc[1];
                if (va && va < 0x0001000000000000ULL && valid_dram(r, VPHONE_PAGE_SZ))
                    publish_user_range(r, va, 1U, al1, &kick_l1, &kick_bcast);
            } else if (x2 > 1ULL) {
                vphone_shadow_bump_shared_l2_gen();
                atomic_fetch_add_explicit(&g_nested_full_seq, 1, memory_order_release);
                kick_bcast = true;
            } else if (al1) {
                atomic_fetch_add_explicit(&g_root_epoch[epoch_idx(al1)], 1, memory_order_release);
                kick_l1 = al1;
            }
        } else if (pop == 9U && t_cpu->pending_x16 == 9ULL) {
            uint64_t x0 = t_cpu->pending_x0, x1 = t_cpu->pending_x1;
            if (valid_dram(x0, VPHONE_PAGE_SZ)) {
                atomic_store_explicit(&g_is_nested_pmap[epoch_idx(x0)], 1, memory_order_release);
                uint64_t sl2 = guest_l1_to_l2(x0, x1);
                if (sl2) vphone_shadow_mark_shared_l2(sl2);
                vphone_shadow_bump_shared_l2_gen();
                atomic_fetch_add_explicit(&g_nested_full_seq, 1, memory_order_release);
                kick_bcast = true;
            }
        } else if (pop == 10U && t_cpu->pending_x16 == 10ULL) {
            uint64_t x0 = t_cpu->pending_x0, x1 = t_cpu->pending_x1, x2 = t_cpu->pending_x2;
            if (valid_dram(x1, VPHONE_PAGE_SZ)) {
                atomic_store_explicit(&g_is_nested_pmap[epoch_idx(x1)], 1, memory_order_release);
                uint64_t sl2 = guest_l1_to_l2(x1, x2);
                if (sl2) vphone_shadow_mark_shared_l2(sl2);
                vphone_shadow_bump_shared_l2_gen();
            }
            if (valid_dram(x0, VPHONE_PAGE_SZ)) {
                atomic_fetch_add_explicit(&g_root_epoch[epoch_idx(x0)], 1, memory_order_release);
                kick_l1 = x0;
            }
        } else if (pop == 1U && t_cpu->pending_x16 == 1ULL) {
            /* SPTM_FUNCTIONID_RETYPE: invalidate cached shadow root if a 16 KiB page-table page is retyped. */
            uint64_t x0 = t_cpu->pending_x0;
            if ((x0 & (VPHONE_PAGE_SZ - 1ULL)) == 0ULL && valid_dram(x0, VPHONE_PAGE_SZ)) {
                atomic_fetch_add_explicit(&g_root_epoch[epoch_idx(x0)], 1, memory_order_release);
                kick_l1 = x0;
            }
        } else if (pop == 12U && t_cpu->pending_x16 == 12ULL) {
            uint64_t x0 = t_cpu->pending_x0;
            if (valid_dram(x0, VPHONE_PAGE_SZ)) {
                atomic_fetch_add_explicit(&g_root_epoch[epoch_idx(x0)], 1, memory_order_release);
                kick_l1 = x0;
            }
        } else if (pop == 13U && t_cpu->pending_x16 == 13ULL) {
            uint64_t x0 = t_cpu->pending_x0;
            if ((x0 & (VPHONE_PAGE_SZ - 1ULL)) == 0ULL && valid_dram(x0, VPHONE_PAGE_SZ)) {
                atomic_fetch_add_explicit(&g_root_epoch[epoch_idx(x0)], 1, memory_order_release);
                kick_l1 = x0;
            } else if (al1) {
                atomic_fetch_add_explicit(&g_root_epoch[epoch_idx(al1)], 1, memory_order_release);
                kick_l1 = al1;
            }
        } else if (pop == 0xffU) {
            atomic_fetch_add_explicit(&g_nested_full_seq, 1ULL, memory_order_release);
            kick_bcast = true;
            tlbi_merge(&gxf->deferred_tlbi, &gxf->deferred_tlbi_va, TLBI_ALL, 0);
        } else if ((pop == 3U || pop == 4U || pop == 11U || pop == 14U || pop == 15U) && t_cpu->pending_x16 == pop) {
            uint64_t x0 = t_cpu->pending_x0, x1 = t_cpu->pending_x1;
            if (!(pop <= 4U && x1 >= 0x0001000000000000ULL) && valid_dram(x0, VPHONE_PAGE_SZ)) {
                bool is_nested = atomic_load_explicit(&g_is_nested_pmap[epoch_idx(x0)], memory_order_acquire) != 0;
                if (!is_nested && pop <= 4U && x1 < 0x0001000000000000ULL) {
                    uint64_t l2_pa = guest_l1_to_l2(x0, x1);
                    uint64_t owner = l2_pa ? vphone_shadow_get_l2_owner(l2_pa) : 0;
                    if ((owner != 0 && owner != x0) || (al1 && x0 != al1 && l2_pa && guest_l1_to_l2(al1, x1) == l2_pa))
                        is_nested = true;
                }
                if (is_nested) {
                    atomic_store_explicit(&g_is_nested_pmap[epoch_idx(x0)], 1, memory_order_release);
                    vphone_shadow_bump_shared_l2_gen();
                    atomic_fetch_add_explicit(&g_nested_full_seq, 1, memory_order_release);
                    kick_bcast = true;
                } else {
                    atomic_fetch_add_explicit(&g_root_epoch[epoch_idx(x0)], 1, memory_order_release);
                    kick_l1 = x0;
                }
            }
        }
        if (al1) sync_cpu_shadow_incremental(t_cpu, al1, &tlbi_k, &tlbi_va);
        if (kick_l1 || kick_bcast) kick_peer_cpus_for_l1(t_cpu->cpu_id, kick_l1, kick_bcast);
        tlbi_merge(&tlbi_k, &tlbi_va, gxf->deferred_tlbi, gxf->deferred_tlbi_va);
        if (rcp & 0xfULL) {
            gxf->deferred_tlbi = TLBI_NONE; gxf->deferred_tlbi_va = 0;
            update_dbgbvr0(vcpu, gxf);
            arm_tlbi_or_jump(vctx, vcpu, tlbi_k, tlbi_va, get_elr_gl1(vcpu, gxf));
        } else {
            gxf->deferred_tlbi = tlbi_k; gxf->deferred_tlbi_va = tlbi_va;
            update_dbgbvr0(vcpu, gxf);
            hv_vcpu_set_reg(vcpu, HV_REG_PC, get_elr_gl1(vcpu, gxf));
        }
    } else if (imm == 0x4761U) {
        t_cpu->eret_cnt++;
        if (gxf->guarded) {
            uint64_t sg = get_spsr_gl1(vcpu, gxf);
            if ((sg & 0xcULL) == 0) { hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SP_EL1, &gxf->sp_gl1); gxf->in_gl0 = 1;
                hv_vcpu_set_reg(vcpu, HV_REG_CPSR, (sg & ~0xfULL & ~(1ULL << 22)) | 0x4ULL); }
            else { gxf->in_gl0 = 0; hv_vcpu_set_reg(vcpu, HV_REG_CPSR, sg & 0xffffffffULL & ~(1ULL << 22)); }
            hv_vcpu_set_reg(vcpu, HV_REG_PC, get_elr_gl1(vcpu, gxf));
        } else {
            if (gxf->deferred_tlbi != TLBI_NONE) {
                uint8_t dk = gxf->deferred_tlbi; uint64_t dva = gxf->deferred_tlbi_va;
                gxf->deferred_tlbi = TLBI_NONE; gxf->deferred_tlbi_va = 0;
                update_dbgbvr0(vcpu, gxf);
                arm_tlbi_or_jump(vctx, vcpu, dk, dva, pc - 4ULL);
                if (gxf->deferred_tlbi == TLBI_NONE) return true;
            }
            uint64_t e1 = 0, s1 = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_ELR_EL1, &e1); hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SPSR_EL1, &s1);
            if ((s1 & 0xfULL) == 0 && gxf->want_el0_nopac && vctx->nopac_vbar_va) {
                uint64_t sct = 0, vb = 0, tt1 = 0;
                hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &sct);
                hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_VBAR_EL1, &vb);
                hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR1_EL1, &tt1);
                if ((sct & 1ULL) && va_to_pa(tt1, vctx->nopac_vbar_va) == vctx->nopac_vbar_pa) {
                    if (vb != vctx->nopac_vbar_va) gxf->normal_vbar_el1 = vb;
                    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_VBAR_EL1, vctx->nopac_vbar_va);
                    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, sct & ~0xc8002000ULL);
                    gxf->hw_pac_off = 1;
                }
            }
            hv_vcpu_set_reg(vcpu, HV_REG_CPSR, s1); hv_vcpu_set_reg(vcpu, HV_REG_PC, e1);
        }
    } else if (imm >= 0x5060U && imm < 0x5070U) {
        uint32_t slot = imm - 0x5060U;
        uint64_t sct = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &sct);
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, sct | 0xc8002000ULL);
        if (gxf->normal_vbar_el1) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_VBAR_EL1, gxf->normal_vbar_el1);
        gxf->hw_pac_off = 0;
        hv_vcpu_set_reg(vcpu, HV_REG_PC, gxf->normal_vbar_el1 + (uint64_t)slot * 0x80ULL);
    } else if (imm >= 0x8000U) {
        uint32_t ow = g_s3_descs[(imm - 0x8000U) >> 5], is_r = (ow >> 21) & 1U, op1 = (ow >> 16) & 7U, crm = (ow >> 8) & 0xfU, op2 = (ow >> 5) & 7U;
        handle_s3_access(gxf, is_r, imm & 0x1fU, 3, op1, (ow >> 12) & 0xfU, crm, op2, pc - 4);
        if (!is_r && op1 == 6 && ((ow >> 12) & 0xfU) == 15U && crm == 1 && (op2 == 5 || op2 == 6) &&
            !gxf->guarded && gxf->active_shadow_guest_l1 && (t_cpu->last_sprr0 != gxf->normal_sprr_perm_el0 || t_cpu->last_sprr1 != gxf->normal_sprr_perm_el1)) {
            uint8_t tlbi_k = TLBI_NONE; uint64_t tlbi_va = 0;
            sync_cpu_shadow_sprr(t_cpu, gxf->active_shadow_guest_l1, &tlbi_k, &tlbi_va);
            if (tlbi_k != TLBI_NONE) arm_tlbi_or_jump(vctx, vcpu, tlbi_k, tlbi_va, pc);
        }
    } else if ((imm >= 0x4600U && imm < 0x4700U) || (imm >= 0x47a0U && imm < 0x47e0U)) {
        static const hv_sys_reg_t er[5] = {HV_SYS_REG_SPSR_EL1, HV_SYS_REG_ELR_EL1, HV_SYS_REG_ESR_EL1, HV_SYS_REG_FAR_EL1, HV_SYS_REG_VBAR_EL1};
        static const uint8_t idx_map[5] = {3, 2, 4, 5, 1};
        uint32_t sub = (imm >= 0x47a0U) ? (8U + ((imm - 0x47a0U) >> 5)) : ((imm - 0x4600U) >> 5), ri = sub >> 1, rt = imm & 0x1fU;
        if (sub & 1U) { uint64_t v = get_gpr(rt); if (gxf->guarded) gxf->el1_saved[idx_map[ri]] = v; else hv_vcpu_set_sys_reg(vcpu, er[ri], v); }
        else { uint64_t v = gxf->el1_saved[idx_map[ri]]; if (!gxf->guarded) hv_vcpu_get_sys_reg(vcpu, er[ri], &v); set_gpr(rt, v); }
    } else if (imm >= 0x4700U && imm < 0x4720U) { set_gpr(imm & 0x1fU, 1ULL << 22); }
    else if (imm == 0x4720U || imm == 0x4721U) {
        gxf->virt_pan = (imm == 0x4721U);
        if (imm == 0x4720U) { uint64_t cp = 0; hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &cp); if (cp & (1ULL << 22)) hv_vcpu_set_reg(vcpu, HV_REG_CPSR, cp & ~(1ULL << 22)); }
    } else if (imm >= 0x47e0U && imm < 0x47f0U) {
        uint32_t slot = imm - 0x47e0U; if (!gxf->guarded) return false;
        static const hv_sys_reg_t cr[4] = {HV_SYS_REG_ELR_EL1, HV_SYS_REG_SPSR_EL1, HV_SYS_REG_ESR_EL1, HV_SYS_REG_FAR_EL1};
        static const uint8_t si[4] = {2, 3, 4, 5}, gi[4] = {6, 3, 5, 7};
        uint64_t cv[4] = {0};
        for (int i = 0; i < 4; i++) {
            hv_vcpu_get_sys_reg(vcpu, cr[i], &cv[i]); hv_vcpu_set_sys_reg(vcpu, cr[i], gxf->el1_saved[si[i]]);
            gxf->s3_shadow[6][10][gi[i]] = cv[i];
        }
        if (gxf->in_gl0 && slot < 4) {
            slot += 8; cv[1] &= ~0xfULL; gxf->s3_shadow[6][10][3] = cv[1]; gxf->in_gl0 = 0;
            hv_vcpu_set_reg(vcpu, HV_REG_CPSR, 0x3c5); hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SP_EL1, gxf->sp_gl1);
        }
        set_elr_gl1(vcpu, gxf, cv[0]);
        set_spsr_gl1(vcpu, gxf, cv[1]);
        set_esr_gl1(vcpu, gxf, cv[2]);
        t_cpu->vbar_cnt++; return emulate_vbar_slot(gxf, slot);
    } else if (imm == 0x5058U) {
        uint64_t slide = (pc - 4) - vctx->hooks.el0_ec0_hook_va, st_va = get_gpr(19), tt1 = 0;
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR1_EL1, &tt1);
        uint64_t st_pc_pa = va_to_pa(tt1, st_va + 0x108);
        uint64_t upc = valid_dram(st_pc_pa, 8) ? *(uint64_t *)(g_ram + (st_pc_pa - g_dram_base)) : 0;
        uint64_t upa = upc ? va_to_pa(gxf->guest_ttbr0_el1, upc) : 0;
        uint32_t iw = valid_dram(upa, 4) ? *(uint32_t *)(g_ram + (upa - g_dram_base)) : 0;
        if ((iw & 0xffd00000U) == 0xd5100000U && ((iw >> 12) & 0xfU) == 15U) {
            uint32_t is_r = (iw >> 21) & 1U, op1 = (iw >> 16) & 7U, crm = (iw >> 8) & 0xfU, op2 = (iw >> 5) & 7U, rt = iw & 0x1fU;
            uint64_t *sp = s3_reg_slot(gxf, op1, crm, op2), rpa = (rt < 31) ? va_to_pa(tt1, st_va + 0x08 + rt * 8) : 0;
            if (is_r) { if (valid_dram(rpa, 8)) *(uint64_t *)(g_ram + (rpa - g_dram_base)) = *sp; }
            else {
                uint64_t v = valid_dram(rpa, 8) ? *(uint64_t *)(g_ram + (rpa - g_dram_base)) : 0;
                if (op1 == 6 && crm == 1 && op2 == 5) { gxf->normal_sprr_perm_el0 = v; gxf->sprr_perm_el0 = v; sync_hw_sprr(vcpu, gxf); } else *sp = v;
            }
            uint8_t el0_tlbi_k = TLBI_NONE; uint64_t el0_tlbi_va = 0;
            if (!is_r && op1 == 6 && crm == 1 && op2 == 5 && gxf->active_shadow_guest_l1 && t_cpu->last_sprr0 != gxf->normal_sprr_perm_el0)
                sync_cpu_shadow_sprr(t_cpu, gxf->active_shadow_guest_l1, &el0_tlbi_k, &el0_tlbi_va);
            *(uint64_t *)(g_ram + (st_pc_pa - g_dram_base)) = upc + 4;
            hv_vcpu_set_reg(vcpu, HV_REG_X0, st_va); hv_vcpu_set_reg(vcpu, HV_REG_X1, upc + 4);
            hv_vcpu_set_reg(vcpu, HV_REG_X2, rd_va64(tt1, st_va + 0x110) & 0xffffffffULL); hv_vcpu_set_reg(vcpu, HV_REG_X3, rd_va64(tt1, st_va + 0xf8));
            hv_vcpu_set_reg(vcpu, HV_REG_X4, rd_va64(tt1, st_va + 0x88)); hv_vcpu_set_reg(vcpu, HV_REG_X5, rd_va64(tt1, st_va + 0x90));
            hv_vcpu_set_reg(vcpu, HV_REG_LR, vctx->hooks.el0_ec0_ret_va + slide);
            arm_tlbi_or_jump(vctx, vcpu, el0_tlbi_k, el0_tlbi_va, vctx->hooks.ml_sign_state_va + slide);
        } else { hv_vcpu_set_reg(vcpu, HV_REG_LR, pc); hv_vcpu_set_reg(vcpu, HV_REG_PC, vctx->el0_ec0_fallback_va + slide); }
    } else if (imm == 0x5055U) { putchar((int)(get_gpr(0) & 0xff)); }
    else if (imm == 0x5056U) {
        uint64_t cp = 0, sp = 0, tt1 = 0; hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &cp);
        hv_vcpu_get_sys_reg(vcpu, (cp & 1) ? HV_SYS_REG_SP_EL1 : HV_SYS_REG_SP_EL0, &sp);
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR1_EL1, &tt1);
        uint64_t spa = va_to_pa(tt1, sp + 0x10);
        if (valid_dram(spa, 0x400)) {
            const char *m = (const char *)(g_ram + (spa - g_dram_base));
            size_t n = strnlen(m, 0x400);
            printf("[CPU%u SPTM] ", t_cpu->cpu_id);
            if (n) fwrite(m, 1, n, stdout);
            if (!n || m[n - 1] != '\n') putchar('\n');
        }
        uint64_t vb = vctx->va_base ? vctx->va_base : 0xfffffe0000000000ULL;
        set_gpr(8, vb + ((vctx->sptm_rx_pa + vctx->hooks.sptm_printf_adrp_val) - g_dram_base));
    } else if (imm >= 0x4800U && imm < 0x5000U) {
        uint64_t cp = 0; hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &cp);
        gxf->in_gl0 = 0; set_elr_gl1(vcpu, gxf, pc);
        set_spsr_gl1(vcpu, gxf, cp & ~0xfULL);
        set_esr_gl1(vcpu, gxf, (0x15ULL << 26) | (1ULL << 25) | (imm - 0x4800U));
        hv_vcpu_set_reg(vcpu, HV_REG_CPSR, 0x3c5); hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SP_EL1, gxf->sp_gl1);
        return emulate_vbar_slot(gxf, 8);
    } else if (imm == 0U) {
        uint64_t x0 = get_gpr(0), x1 = get_gpr(1), x2 = get_gpr(2), x3 = get_gpr(3); bool sd = false;
        set_gpr(0, vphone_smp_handle_psci(g_smp, t_cpu->cpu_id, x0, x1, x2, x3, &sd));
        if (x0 == 0xc4000003ULL || x0 == 0x84000003ULL) atomic_fetch_add(&g_psci_on_cnt, 1);
        if (x0 == 0x84000002ULL) return false;
        if (sd) {
            if (x0 == 0x84000009ULL) {
                atomic_store_explicit(&g_reboot_requested, 1, memory_order_release);
            }
            atomic_store_explicit(&g_clean_exit, 1, memory_order_release);
            atomic_store_explicit(&g_wd_fired, 1, memory_order_release);
            vmm_kick_all_ap();
            return false;
        }
    }
    return true;
}

static void handle_mmio_trap(const vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint64_t syn, uint64_t ipa, uint64_t pc) {
    t_cpu->mmio_cnt++;
    if ((syn >> 24) & 1U) {
        uint32_t sz = 1U << ((syn >> 22) & 3U), srt = (uint32_t)((syn >> 16) & 0x1fU);
        if ((syn >> 6) & 1U) mmio_write(vctx, ipa, sz, get_gpr(srt), pc, t_cpu->cpu_id);
        else set_gpr(srt, apply_sse_sf(mmio_read(vctx, ipa, sz), sz, (uint32_t)((syn >> 21) & 1U), (uint32_t)((syn >> 15) & 1U)));
    } else {
        uint64_t ipc = guest_va_to_pa_raw(vcpu, t_cpu->gxf.guest_ttbr0_el1, pc);
        const uint8_t *ip = vmm_gpa_to_host_const(ipc, 4);
        uint32_t insn = 0;
        if (ip) memcpy(&insn, ip, 4);
        if (g_sep && ipa >= VPHONE_SEP_MBOX_BASE && ipa < VPHONE_SEP_MBOX_BASE + 0x10000ULL) {
            ensure_sep_started(vctx);
            if (vphone_sep_handle_isv0(g_sep, vcpu, ipa, insn)) { hv_vcpu_set_reg(vcpu, HV_REG_PC, pc + 4); return; }
        }
        if ((insn & 0x3b200000U) == 0x38000000U) {
            uint32_t size = (insn >> 30) & 3U, opc = (insn >> 22) & 3U, rt = insn & 0x1fU, sz = 1U << size;
            if (!opc) mmio_write(vctx, ipa, sz, get_gpr(rt), pc, t_cpu->cpu_id);
            else set_gpr(rt, apply_sse_sf(mmio_read(vctx, ipa, sz), sz, opc >= 2, size == 3 || opc == 2));
            if ((insn & 0x3b200400U) == 0x38000400U) {
                uint32_t m = (insn >> 10) & 3U, rn = (insn >> 5) & 0x1fU;
                if ((m == 1 || m == 3) && rn != 31) set_gpr(rn, get_gpr(rn) + (int64_t)(((int32_t)((insn >> 12) & 0x1ffU) << 23) >> 23));
            }
        } else if ((insn & 0x3a000000U) == 0x28000000U && !(insn & (1U << 26))) {
            uint32_t opc = (insn >> 30) & 3U, l = (insn >> 22) & 1U, rt = insn & 0x1fU, rt2 = (insn >> 10) & 0x1fU, sz = (opc & 2) ? 8U : 4U;
            if (!l) { mmio_write(vctx, ipa, sz, get_gpr(rt), pc, t_cpu->cpu_id); mmio_write(vctx, ipa + sz, sz, get_gpr(rt2), pc, t_cpu->cpu_id); }
            else { set_gpr(rt, apply_sse_sf(mmio_read(vctx, ipa, sz), sz, opc == 1, opc != 0)); set_gpr(rt2, apply_sse_sf(mmio_read(vctx, ipa + sz, sz), sz, opc == 1, opc != 0)); }
            uint32_t m = (insn >> 23) & 3U, rn = (insn >> 5) & 0x1fU;
            if ((m == 1 || m == 3) && rn != 31) set_gpr(rn, get_gpr(rn) + (int64_t)(((int32_t)((insn >> 15) & 0x7fU) << 25) >> 25) * (int64_t)sz);
        }
    }
    hv_vcpu_set_reg(vcpu, HV_REG_PC, pc + 4);
}

static void vmm_kick_all_ap(void) {
    if (g_smp) vphone_smp_kick_all(g_smp);
    hv_vcpu_t list[VPHONE_MAX_AP_CPUS];
    uint32_t n = 0;
    for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) {
        if (atomic_load_explicit(&g_ap_active[c], memory_order_acquire)) list[n++] = g_ap_vcpus[c];
    }
    if (n) hv_vcpus_exit(list, n);
}

static void vcpu_capture_regs(vphone_ap_cpu_t *cpu) {
    vphone_gdb_vcpu_regs_t r;
    memset(&r, 0, sizeof(r));
    hv_vcpu_t v = cpu->vcpu;
    for (int i = 0; i < 31; i++) hv_vcpu_get_reg(v, (hv_reg_t)(HV_REG_X0 + i), &r.x[i]);
    hv_vcpu_get_reg(v, HV_REG_PC, &r.pc);
    uint64_t cpsr = 0, sp = 0, fpsr = 0, fpcr = 0;
    hv_vcpu_get_reg(v, HV_REG_CPSR, &cpsr);
    r.cpsr = (uint32_t)cpsr;
    hv_vcpu_get_sys_reg(v, ((cpsr & 0xfULL) == 5ULL) ? HV_SYS_REG_SP_EL1 : HV_SYS_REG_SP_EL0, &sp);
    r.sp = sp;
    for (int i = 0; i < 32; i++) {
        hv_simd_fp_uchar16_t q = {0};
        if (hv_vcpu_get_simd_fp_reg(v, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + i), &q) == HV_SUCCESS) {
            memcpy(r.v[i], &q, 16);
        }
    }
    hv_vcpu_get_reg(v, HV_REG_FPSR, &fpsr);
    hv_vcpu_get_reg(v, HV_REG_FPCR, &fpcr);
    r.fpsr = (uint32_t)fpsr;
    r.fpcr = (uint32_t)fpcr;

    uint64_t ttbr0 = 0, ttbr1 = 0, vbar = 0, tpidr = 0, sctlr = 0;
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_TTBR0_EL1, &ttbr0);
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_TTBR1_EL1, &ttbr1);
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_VBAR_EL1, &vbar);
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_TPIDR_EL1, &tpidr);
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_SCTLR_EL1, &sctlr);
    r.ttbr0_el1 = cpu->gxf.guest_ttbr0_el1 ? cpu->gxf.guest_ttbr0_el1 : ttbr0;
    r.ttbr1_el1 = ttbr1;
    if (cpu->gxf.guarded && cpu->gxf.el1_saved[1]) r.vbar_el1 = cpu->gxf.el1_saved[1];
    else if (cpu->gxf.hw_pac_off && cpu->gxf.normal_vbar_el1) r.vbar_el1 = cpu->gxf.normal_vbar_el1;
    else r.vbar_el1 = vbar;
    r.tpidr_el1 = tpidr;
    r.sctlr_el1 = sctlr;
    r.valid = true;

    pthread_mutex_lock(&g_pause_lock);
    cpu->gdb_regs = r;
    pthread_mutex_unlock(&g_pause_lock);
}

static void vcpu_apply_regs_locked(vphone_ap_cpu_t *cpu) {
    const vphone_gdb_vcpu_regs_t *r = &cpu->gdb_regs;
    hv_vcpu_t v = cpu->vcpu;
    for (int i = 0; i < 31; i++) hv_vcpu_set_reg(v, (hv_reg_t)(HV_REG_X0 + i), r->x[i]);
    hv_vcpu_set_reg(v, HV_REG_PC, r->pc);
    hv_vcpu_set_reg(v, HV_REG_CPSR, (uint64_t)r->cpsr);
    hv_vcpu_set_sys_reg(v, ((r->cpsr & 0xfU) == 5U) ? HV_SYS_REG_SP_EL1 : HV_SYS_REG_SP_EL0, r->sp);
    for (int i = 0; i < 32; i++) {
        hv_simd_fp_uchar16_t q;
        memcpy(&q, r->v[i], 16);
        hv_vcpu_set_simd_fp_reg(v, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + i), q);
    }
    hv_vcpu_set_reg(v, HV_REG_FPSR, (uint64_t)r->fpsr);
    hv_vcpu_set_reg(v, HV_REG_FPCR, (uint64_t)r->fpcr);
    cpu->gdb_regs_dirty = false;
}

static void vcpu_park_if_paused(vphone_ap_cpu_t *cpu) {
    if (!atomic_load_explicit(&g_pause_requested, memory_order_acquire)) return;
    vcpu_capture_regs(cpu);
    pthread_mutex_lock(&g_pause_lock);
    atomic_store_explicit(&g_ap_parked[cpu->cpu_id], 1, memory_order_release);
    pthread_cond_broadcast(&g_pause_cv);
    while (!atomic_load_explicit(&g_wd_fired, memory_order_acquire) &&
           !atomic_load_explicit(&g_clean_exit, memory_order_acquire) &&
           (g_user_paused || g_gdb_halted)) {
        if (!g_user_paused && g_step_req && g_step_cpu == cpu->cpu_id) break;
        pthread_cond_wait(&g_pause_cv, &g_pause_lock);
    }
    atomic_store_explicit(&g_ap_parked[cpu->cpu_id], 0, memory_order_release);
    if (cpu->gdb_regs_dirty) vcpu_apply_regs_locked(cpu);
    bool do_step = (!g_user_paused && g_step_req && g_step_cpu == cpu->cpu_id &&
                    !atomic_load_explicit(&g_wd_fired, memory_order_acquire) &&
                    !atomic_load_explicit(&g_clean_exit, memory_order_acquire));
    if (do_step) {
        g_step_req = false;
        uint64_t mdscr = 0, cpsr = 0;
        hv_vcpu_get_sys_reg(cpu->vcpu, HV_SYS_REG_MDSCR_EL1, &mdscr);
        hv_vcpu_get_reg(cpu->vcpu, HV_REG_CPSR, &cpsr);
        cpu->saved_mdscr = mdscr;
        hv_vcpu_set_sys_reg(cpu->vcpu, HV_SYS_REG_MDSCR_EL1, mdscr | (1ULL << 0) | (1ULL << 15));
        hv_vcpu_set_reg(cpu->vcpu, HV_REG_CPSR, cpsr | (1ULL << 21));
        cpu->stepping = true;
    }
    pthread_mutex_unlock(&g_pause_lock);
}

static void vmm_update_pause_flag_locked(void) {
    int want = (g_user_paused || g_gdb_halted) ? 1 : 0;
    atomic_store_explicit(&g_pause_requested, want, memory_order_release);
    pthread_cond_broadcast(&g_pause_cv);
}

static void vmm_wait_all_active_parked(void) {
    atomic_store_explicit(&g_pause_requested, 1, memory_order_release);
    vmm_kick_all_ap();
    pthread_mutex_lock(&g_pause_lock);
    for (int iter = 0; iter < 400; iter++) {
        if (atomic_load_explicit(&g_wd_fired, memory_order_acquire) ||
            atomic_load_explicit(&g_clean_exit, memory_order_acquire)) break;
        bool all_parked = true;
        for (uint32_t c = 0; c < g_smp_cpus; c++) {
            if (atomic_load_explicit(&g_ap_active[c], memory_order_acquire) &&
                !atomic_load_explicit(&g_ap_parked[c], memory_order_acquire)) {
                all_parked = false;
                break;
            }
        }
        if (all_parked) break;
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        ts.tv_nsec += 5000000L;
        if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
        pthread_cond_timedwait(&g_pause_cv, &g_pause_lock, &ts);
        pthread_mutex_unlock(&g_pause_lock);
        vmm_kick_all_ap();
        pthread_mutex_lock(&g_pause_lock);
    }
    pthread_mutex_unlock(&g_pause_lock);
}

static bool sw_bp_find_pa(uint64_t pa) {
    bool found = false;
    pthread_mutex_lock(&g_bp_lock);
    for (uint32_t i = 0; i < MAX_SW_BPS; i++) {
        if (g_sw_bps[i].used && g_sw_bps[i].pa == pa) { found = true; break; }
    }
    pthread_mutex_unlock(&g_bp_lock);
    return found;
}

static uint64_t gdb_resolve_addr_pa(uint32_t cpu_id, uint64_t addr) {
    if (cpu_id >= g_smp_cpus) return 0;
    pthread_mutex_lock(&g_pause_lock);
    vphone_gdb_vcpu_regs_t r = g_cpu_ctxs[cpu_id].gdb_regs;
    pthread_mutex_unlock(&g_pause_lock);
    if (r.valid && (r.sctlr_el1 & 1ULL)) {
        uint64_t ttbr = ((addr >> 55) & 1ULL) ? r.ttbr1_el1 : r.ttbr0_el1;
        return va_to_pa(ttbr, addr);
    }
    if (valid_dram(addr, 1)) return addr;
    return 0;
}

static void gdb_op_halt(void *ctx) {
    (void)ctx;
    pthread_mutex_lock(&g_pause_lock);
    g_gdb_halted = true;
    g_step_req = false;
    vmm_update_pause_flag_locked();
    pthread_mutex_unlock(&g_pause_lock);
    vmm_wait_all_active_parked();
}

static void gdb_op_release(void *ctx, bool single_step, uint32_t step_cpu) {
    (void)ctx;
    pthread_mutex_lock(&g_pause_lock);
    if (single_step && !g_user_paused) {
        g_gdb_halted = true;
        g_step_req = true;
        g_step_cpu = step_cpu;
    } else {
        g_gdb_halted = false;
        g_step_req = false;
    }
    vmm_update_pause_flag_locked();
    pthread_mutex_unlock(&g_pause_lock);
}

static uint32_t gdb_op_list_cpus(uint32_t *out_cpu_ids, uint32_t max_cpus, void *ctx) {
    (void)ctx;
    uint32_t n = 0;
    for (uint32_t c = 0; c < g_smp_cpus && n < max_cpus; c++) {
        if (atomic_load_explicit(&g_ap_active[c], memory_order_acquire)) out_cpu_ids[n++] = c;
    }
    return n;
}

static bool gdb_op_read_regs(uint32_t cpu_id, vphone_gdb_vcpu_regs_t *out, void *ctx) {
    (void)ctx;
    if (!out || cpu_id >= g_smp_cpus) return false;
    pthread_mutex_lock(&g_pause_lock);
    bool ok = g_cpu_ctxs[cpu_id].gdb_regs.valid;
    if (ok) *out = g_cpu_ctxs[cpu_id].gdb_regs;
    pthread_mutex_unlock(&g_pause_lock);
    return ok;
}

static bool gdb_op_write_regs(uint32_t cpu_id, const vphone_gdb_vcpu_regs_t *in, void *ctx) {
    (void)ctx;
    if (!in || cpu_id >= g_smp_cpus) return false;
    pthread_mutex_lock(&g_pause_lock);
    if (!g_cpu_ctxs[cpu_id].gdb_regs.valid) { pthread_mutex_unlock(&g_pause_lock); return false; }
    g_cpu_ctxs[cpu_id].gdb_regs = *in;
    g_cpu_ctxs[cpu_id].gdb_regs.valid = true;
    g_cpu_ctxs[cpu_id].gdb_regs_dirty = true;
    pthread_mutex_unlock(&g_pause_lock);
    return true;
}

static bool gdb_op_read_mem(uint32_t cpu_id, uint64_t addr, uint8_t *buf, size_t len, void *ctx) {
    (void)ctx;
    if (!g_ram || !buf) return false;
    size_t done = 0;
    while (done < len) {
        uint64_t cur = addr + done;
        size_t pgoff = (size_t)(cur & (VPHONE_PAGE_SZ - 1ULL));
        size_t chunk = VPHONE_PAGE_SZ - pgoff;
        if (chunk > len - done) chunk = len - done;
        uint64_t pa = gdb_resolve_addr_pa(cpu_id, cur);
        if (!valid_dram(pa, chunk)) return false;
        memcpy(buf + done, g_ram + (pa - g_dram_base), chunk);
        done += chunk;
    }
    return true;
}

static bool gdb_op_write_mem(uint32_t cpu_id, uint64_t addr, const uint8_t *buf, size_t len, void *ctx) {
    (void)ctx;
    if (!g_ram || !buf) return false;
    size_t done = 0;
    while (done < len) {
        uint64_t cur = addr + done;
        size_t pgoff = (size_t)(cur & (VPHONE_PAGE_SZ - 1ULL));
        size_t chunk = VPHONE_PAGE_SZ - pgoff;
        if (chunk > len - done) chunk = len - done;
        uint64_t pa = gdb_resolve_addr_pa(cpu_id, cur);
        if (!valid_dram(pa, chunk)) return false;
        uint8_t *dst = g_ram + (pa - g_dram_base);
        memcpy(dst, buf + done, chunk);
        sys_icache_invalidate(dst, chunk);
        done += chunk;
    }
    return true;
}

static bool gdb_op_set_sw_bp(uint32_t cpu_id, uint64_t addr, void *ctx) {
    (void)ctx;
    if (!g_ram || (addr & 3ULL)) return false;
    uint64_t pa = gdb_resolve_addr_pa(cpu_id, addr);
    if (!valid_dram(pa, 4)) return false;
    pthread_mutex_lock(&g_bp_lock);
    int free_idx = -1;
    for (uint32_t i = 0; i < MAX_SW_BPS; i++) {
        if (g_sw_bps[i].used && g_sw_bps[i].pa == pa) { pthread_mutex_unlock(&g_bp_lock); return true; }
        if (!g_sw_bps[i].used && free_idx < 0) free_idx = (int)i;
    }
    if (free_idx < 0) { pthread_mutex_unlock(&g_bp_lock); return false; }
    uint8_t *p = g_ram + (pa - g_dram_base);
    uint32_t orig = 0, brk = 0xd42fe000U; /* brk #0x7f00 */
    memcpy(&orig, p, 4);
    memcpy(p, &brk, 4);
    sys_icache_invalidate(p, 4);
    __asm__ volatile("dsb ish" ::: "memory");
    g_sw_bps[free_idx] = (sw_bp_t){ .used = true, .pa = pa, .orig_insn = orig };
    pthread_mutex_unlock(&g_bp_lock);
    return true;
}

static bool gdb_op_clr_sw_bp(uint32_t cpu_id, uint64_t addr, void *ctx) {
    (void)ctx;
    if (!g_ram || (addr & 3ULL)) return false;
    uint64_t pa = gdb_resolve_addr_pa(cpu_id, addr);
    pthread_mutex_lock(&g_bp_lock);
    for (uint32_t i = 0; i < MAX_SW_BPS; i++) {
        if (g_sw_bps[i].used && g_sw_bps[i].pa == pa) {
            if (valid_dram(pa, 4)) {
                uint8_t *p = g_ram + (pa - g_dram_base);
                memcpy(p, &g_sw_bps[i].orig_insn, 4);
                sys_icache_invalidate(p, 4);
                __asm__ volatile("dsb ish" ::: "memory");
            }
            g_sw_bps[i].used = false;
            pthread_mutex_unlock(&g_bp_lock);
            return true;
        }
    }
    pthread_mutex_unlock(&g_bp_lock);
    return false;
}

static void gdb_op_clear_all_sw_bps(void *ctx) {
    (void)ctx;
    if (!g_ram) return;
    pthread_mutex_lock(&g_bp_lock);
    for (uint32_t i = 0; i < MAX_SW_BPS; i++) {
        if (g_sw_bps[i].used && valid_dram(g_sw_bps[i].pa, 4)) {
            uint8_t *p = g_ram + (g_sw_bps[i].pa - g_dram_base);
            memcpy(p, &g_sw_bps[i].orig_insn, 4);
            sys_icache_invalidate(p, 4);
        }
        g_sw_bps[i].used = false;
    }
    __asm__ volatile("dsb ish" ::: "memory");
    pthread_mutex_unlock(&g_bp_lock);
}

static void gdb_op_kill_vm(void *ctx) {
    (void)ctx;
    atomic_store_explicit(&g_wd_fired, 1, memory_order_release);
    pthread_mutex_lock(&g_pause_lock);
    pthread_cond_broadcast(&g_pause_cv);
    pthread_mutex_unlock(&g_pause_lock);
    vmm_kick_all_ap();
}

static bool vmm_intercept_ibec_sptm_handoff(vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint64_t pc);

static bool vmm_try_handoff_and_rewrite_pc(vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint64_t pc) {
    uint64_t pc_pa = guest_va_to_pa_raw(vcpu, t_cpu->gxf.guest_ttbr0_el1, pc);
    const uint8_t *ip = vmm_gpa_to_host_const(pc_pa, 4);
    uint32_t orig_insn = 0, new_insn = 0;
    if (ip) memcpy(&orig_insn, ip, 4);
    if (!vmm_intercept_ibec_sptm_handoff(vctx, vcpu, pc)) return false;
    ip = vmm_gpa_to_host_const(pc_pa, 4);
    if (ip) memcpy(&new_insn, ip, 4);
    return new_insn != orig_insn;
}

static void ap_vcpu_run(uint32_t cpu_id, hv_vcpu_t vcpu, hv_vcpu_exit_t *ex, uint64_t entry_pa, uint64_t ctx_id, void *user_ctx) {
    vmm_ctx_t *vctx = (vmm_ctx_t *)user_ctx;
    t_cpu = &g_cpu_ctxs[cpu_id]; t_cpu->cpu_id = cpu_id; t_cpu->vcpu = vcpu; t_cpu->ex = ex;
    memset(&t_cpu->gxf, 0, sizeof(t_cpu->gxf));
    memset(&t_cpu->gdb_regs, 0, sizeof(t_cpu->gdb_regs));
    t_cpu->gdb_regs_dirty = false;
    t_cpu->stepping = false;
    t_cpu->gxf.virt_pan = 1; t_cpu->gxf.normal_sprr_perm_el0 = 0x2010002030100000ULL; t_cpu->gxf.normal_sprr_perm_el1 = 0x2020a52a302abaf5ULL;
    t_cpu->gxf.sprr_perm_el0 = t_cpu->gxf.normal_sprr_perm_el0; t_cpu->gxf.sprr_perm_el1 = t_cpu->gxf.normal_sprr_perm_el1;
    t_cpu->gxf.hw_sprr0 = t_cpu->gxf.normal_sprr_perm_el0; t_cpu->gxf.hw_sprr1 = t_cpu->gxf.normal_sprr_perm_el1;
    t_cpu->pending_op = 0;
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_CPACR_EL1, 0x300000ULL);
    if (g_has_afsr0) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AFSR0_EL1, 0ULL);
    else if (g_has_mdccint) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MDCCINT_EL1, 0ULL);
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AFSR1_EL1, 0ULL);
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_CONTEXTIDR_EL1, 0ULL);
    if (g_has_amair) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AMAIR_EL1, t_cpu->gxf.normal_sprr_perm_el1);
    if (g_has_dbg45) {
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBVR4_EL1, 0ULL);
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBVR5_EL1, 0ULL);
    }
    if (g_has_csv2_2) {
        if (__builtin_available(macOS 15.2, *)) {
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCXTNUM_EL1, 0ULL);
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCXTNUM_EL0, t_cpu->gxf.normal_sprr_perm_el0);
        }
    }
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBVR0_EL1, 0ULL);
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBVR1_EL1, 0ULL);
    if (cpu_id > 0 && entry_pa) { hv_vcpu_set_reg(vcpu, HV_REG_PC, entry_pa); hv_vcpu_set_reg(vcpu, HV_REG_X0, ctx_id); hv_vcpu_set_reg(vcpu, HV_REG_CPSR, 0x3c5); }
    g_ap_vcpus[cpu_id] = vcpu;
    atomic_store_explicit(&g_ap_parked[cpu_id], 0, memory_order_release);
    atomic_store_explicit(&g_ap_active[cpu_id], 1, memory_order_release);

    for (uint64_t step = 0; !atomic_load(&g_wd_fired) && !atomic_load(&g_clean_exit); step++) {
        vcpu_park_if_paused(t_cpu);
        if (atomic_load(&g_wd_fired) || atomic_load(&g_clean_exit)) break;
        if (cpu_id == 0 && g_sep && !atomic_load(&g_sep_ie_pulsed) && (step & 0x3ffULL) == 0) {
            uint64_t ie1 = 0; hv_gic_get_distributor_reg(HV_GIC_DISTRIBUTOR_REG_GICD_ISENABLER1, &ie1);
            if ((ie1 & (1ULL << 20)) && atomic_exchange(&g_sep_ie_pulsed, 1) == 0) vphone_sep_repulse_irq(g_sep);
        }
        if (hv_vcpu_run(vcpu) != HV_SUCCESS) break;
        if (ex->reason == HV_EXIT_REASON_CANCELED) {
            if (atomic_load(&g_wd_fired) || atomic_load(&g_clean_exit)) break;
            if (atomic_load_explicit(&g_pause_requested, memory_order_acquire)) continue;
            gxf_state_t *gxf = &t_cpu->gxf;
            uint64_t al1 = gxf->active_shadow_guest_l1;
            if (!gxf->guarded && al1) {
                uint8_t tlbi_k = TLBI_NONE; uint64_t tlbi_va = 0;
                sync_cpu_shadow_incremental(t_cpu, al1, &tlbi_k, &tlbi_va);
                if (tlbi_k != TLBI_NONE) {
                    uint64_t cpsr = 0, cpc = 0;
                    hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &cpsr);
                    if (cpsr & 0xfULL) {
                        hv_vcpu_get_reg(vcpu, HV_REG_PC, &cpc);
                        arm_tlbi_or_jump(vctx, vcpu, tlbi_k, tlbi_va, cpc);
                    } else {
                        tlbi_merge(&gxf->deferred_tlbi, &gxf->deferred_tlbi_va, tlbi_k, tlbi_va);
                        update_dbgbvr0(vcpu, gxf);
                    }
                }
            }
            continue;
        }
        if (ex->reason == HV_EXIT_REASON_VTIMER_ACTIVATED) { hv_vcpu_set_vtimer_mask(vcpu, true); continue; }
        if (ex->reason != HV_EXIT_REASON_EXCEPTION) break;
        uint64_t syn = ex->exception.syndrome, pc = 0; uint32_t ec = (uint32_t)((syn >> 26) & 0x3fU);
        hv_vcpu_get_reg(vcpu, HV_REG_PC, &pc);
        if (ec == 0x01U) {
            atomic_fetch_add(&g_wfi_cnt, 1);
            hv_vcpu_set_reg(vcpu, HV_REG_PC, pc + 4);
            if (!atomic_load_explicit(&g_pause_requested, memory_order_acquire)) usleep(100);
        } else if (ec == 0x20U && !atomic_load_explicit(&g_sptm_rewritten, memory_order_acquire) &&
                   ex->exception.physical_address >= g_dram_base + 0x00a00000ULL &&
                   ex->exception.physical_address < g_dram_base + g_dram_size) {
            if (vmm_intercept_ibec_sptm_handoff(vctx, vcpu, pc)) {
                hv_vm_protect(
                    g_dram_base + 0x00a00000ULL,
                    g_dram_size - 0x00a00000ULL,
                    HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC
                );
                continue;
            }
            /* Not SPTM yet (e.g. iBSS->iBEC trampoline page in DRAM): allow exec on this single page only. */
            if (g_verbose) {
                fprintf(
                    stderr,
                    "[VMM] NX page pc=0x%llx ipa=0x%llx\n",
                    (unsigned long long)pc,
                    (unsigned long long)ex->exception.physical_address
                );
            }
            uint64_t pg = ex->exception.physical_address & ~(VPHONE_PAGE_SZ - 1ULL);
            hv_vm_protect(pg, VPHONE_PAGE_SZ, HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC);
            continue;
        } else if (ec == 0x00U && !atomic_load_explicit(&g_sptm_rewritten, memory_order_acquire) &&
                   pc >= g_dram_base) {
            if (vmm_try_handoff_and_rewrite_pc(vctx, vcpu, pc)) continue;
            fprintf(stderr, "\n[CPU%u TRAP ec=0x%x syn=0x%llx] pc=0x%llx\n", cpu_id, ec, syn, pc);
            break;
        } else if (ec == 0x32U && t_cpu->stepping) {
            t_cpu->stepping = false;
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MDSCR_EL1, t_cpu->saved_mdscr & ~1ULL);
            pthread_mutex_lock(&g_pause_lock);
            g_gdb_halted = true; g_step_req = false;
            vmm_update_pause_flag_locked();
            pthread_mutex_unlock(&g_pause_lock);
            vmm_kick_all_ap();
            if (g_gdb) vphone_gdb_notify_stop(g_gdb, cpu_id, 5);
        } else if (ec == 0x3cU && (syn & 0xffffU) == 0x7f00U) {
            uint64_t pc_pa = guest_va_to_pa_raw(vcpu, t_cpu->gxf.guest_ttbr0_el1, pc);
            if (sw_bp_find_pa(pc_pa)) {
                pthread_mutex_lock(&g_pause_lock);
                g_gdb_halted = true; g_step_req = false;
                vmm_update_pause_flag_locked();
                pthread_mutex_unlock(&g_pause_lock);
                vmm_kick_all_ap();
                if (g_gdb) vphone_gdb_notify_stop(g_gdb, cpu_id, 5);
            } else {
                fprintf(stderr, "\n[CPU%u TRAP ec=0x%x syn=0x%llx] pc=0x%llx\n", cpu_id, ec, syn, pc);
                break;
            }
        } else if (ec == 0x16U) { if (!handle_hvc(vctx, vcpu, (uint32_t)(syn & 0xffffU), pc)) break; }
        else if (ec == 0x18U) {
            uint32_t op0 = (uint32_t)((syn >> 20) & 3U);
            uint32_t crn = (uint32_t)((syn >> 10) & 0xfU);
            if (!atomic_load_explicit(&g_sptm_rewritten, memory_order_acquire) &&
                pc >= g_dram_base && op0 == 3U && crn == 15U &&
                vmm_try_handoff_and_rewrite_pc(vctx, vcpu, pc)) {
                continue;
            }
            handle_s3_access(
                &t_cpu->gxf,
                syn & 1U,
                (syn >> 5) & 0x1fU,
                op0,
                (syn >> 14) & 7U,
                crn,
                (syn >> 1) & 0xfU,
                (syn >> 17) & 7U,
                pc
            );
            hv_vcpu_set_reg(vcpu, HV_REG_PC, pc + 4);
        } else if (ec == 0x24U) handle_mmio_trap(vctx, vcpu, syn, ex->exception.physical_address, pc);
        else { fprintf(stderr, "\n[CPU%u TRAP ec=0x%x syn=0x%llx] pc=0x%llx\n", cpu_id, ec, syn, pc); break; }
    }
    if (g_verbose) {
        uint64_t epc = 0, elr = 0, cpsr = 0, esr = 0, far = 0, vctl = 0, lr = 0;
        hv_vcpu_get_reg(vcpu, HV_REG_PC, &epc); hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &cpsr);
        hv_vcpu_get_reg(vcpu, HV_REG_LR, &lr);
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_ELR_EL1, &elr); hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_ESR_EL1, &esr);
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_FAR_EL1, &far); hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_CNTV_CTL_EL0, &vctl);
        fprintf(stderr, "[CPU%u EXIT] pc=0x%llx lr=0x%llx elr=0x%llx cpsr=0x%llx esr=0x%llx far=0x%llx vctl=0x%llx hvc=%llu\n", cpu_id, epc, lr, elr, cpsr, esr, far, vctl, t_cpu->hvc_cnt);
        if (cpu_id == 0 && g_ram && g_ram[0x02000000]) {
            fprintf(stderr, "[ELOG] ");
            for (int i = 0; i < 512; i++) { unsigned char c = g_ram[0x02000000 + i]; if (c >= 0x20 && c < 0x7f) fputc(c, stderr); else if (c == '\n') fputc(' ', stderr); }
            fputc('\n', stderr);
        }
    }
    atomic_store_explicit(&g_ap_active_l1[cpu_id], 0, memory_order_release);
    atomic_store_explicit(&g_ap_active[cpu_id], 0, memory_order_release);
    atomic_store_explicit(&g_ap_parked[cpu_id], 0, memory_order_release);
    pthread_mutex_lock(&g_pause_lock);
    pthread_cond_broadcast(&g_pause_cv);
    pthread_mutex_unlock(&g_pause_lock);
}

enum { RW_ERET = 1, RW_SVC = 2, RW_VBAR = 4, RW_S3 = 8, RW_EXC = 16, RW_PAN = 32, RW_TTBR0 = 64 };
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
                 (g_has_afsr0 && (w & 0xffffffe0U) == 0xd5185100U) ||
                 (!g_has_afsr0 && g_has_mdccint && (w & 0xffffffe0U) == 0xd5100200U) ||
                 (g_has_amair && (w & 0xffffffe0U) == 0xd518a300U) ||
                 (w & 0xffffffe0U) == 0xd518d020U ||
                 (g_has_csv2_2 && ((w & 0xffffffe0U) == 0xd51bd0e0U || (!g_has_dbg45 && (w & 0xffffffe0U) == 0xd518d0e0U))) ||
                 (g_has_dbg45 && ((w & 0xffffffe0U) == 0xd5100480U || (w & 0xffffffe0U) == 0xd5100580U)))) nw = 0xd503201fU;
        else if ((flags & RW_S3) && (w & 0xffd00000U) == 0xd5100000U && ((w >> 12) & 0xfU) == 15U) {
            uint32_t key = w & ~0x1fU, rt = w & 0x1fU;
            if      (key == 0xd53efa20U) nw = 0xd5300180U | rt; /* MRS TPIDR_GL1  -> DBGBVR1_EL1 */
            else if (key == 0xd51efa20U) nw = 0xd5100180U | rt; /* MSR TPIDR_GL1  -> DBGBVR1_EL1 */
            else if (g_has_afsr0 && key == 0xd53efa80U) nw = 0xd5385100U | rt; /* MRS ASPSR_GL1  -> AFSR0_EL1 */
            else if (g_has_afsr0 && key == 0xd51efa80U) nw = 0xd5185100U | rt; /* MSR ASPSR_GL1  -> AFSR0_EL1 */
            else if (g_has_mdccint && key == 0xd53efa80U) nw = 0xd5300200U | rt; /* MRS ASPSR_GL1 -> MDCCINT_EL1 */
            else if (g_has_mdccint && key == 0xd51efa80U) nw = 0xd5100200U | rt; /* MSR ASPSR_GL1 -> MDCCINT_EL1 */
            else if (g_has_csv2_2 && key == 0xd53ef1a0U) nw = 0xd53bd0e0U | rt; /* MRS SPRR_PERM_EL0 -> SCXTNUM_EL0 */
            else if (g_has_amair && key == 0xd53ef1c0U) nw = 0xd538a300U | rt; /* MRS SPRR_PERM_EL1 -> AMAIR_EL1 */
            else if (key == 0xd53cf080U) nw = 0xd2800220U | rt; /* MRS S3_4_c15_c0_4 -> MOVZ Xt, #0x11 */
            else if (key == 0xd51cf080U) nw = 0xd503201fU;      /* MSR S3_4_c15_c0_4 -> NOP */
            else if (g_has_dbg45 && key == 0xd53efa60U) nw = 0xd5300580U | rt; /* MRS SPSR_GL1 -> DBGBVR5_EL1 */
            else if (g_has_dbg45 && key == 0xd51efa60U) nw = 0xd5100580U | rt; /* MSR SPSR_GL1 -> DBGBVR5_EL1 */
            else if (g_has_dbg45 && key == 0xd53efac0U) nw = 0xd5300480U | rt; /* MRS ELR_GL1  -> DBGBVR4_EL1 */
            else if (g_has_dbg45 && key == 0xd51efac0U) nw = 0xd5100480U | rt; /* MSR ELR_GL1  -> DBGBVR4_EL1 */
            else if (key == 0xd53ef300U) nw = 0xd2800000U | rt; /* MRS S3_6_c15_c3_0 (SPRR_UMASK0_EL1) -> MOVZ Xt, #0 */
            else if (key == 0xd51ef300U) nw = 0xd503201fU;      /* MSR S3_6_c15_c3_0 -> NOP */
            else if (key == 0xd53ef800U) nw = 0xd5385120U | rt; /* MRS GXF_STATUS -> AFSR1_EL1 */
            else if (g_has_csv2_2 && key == 0xd53efa60U) nw = 0xd538d0e0U | rt; /* MRS SPSR_GL1   -> SCXTNUM_EL1 */
            else if (g_has_csv2_2 && key == 0xd51efa60U) nw = 0xd518d0e0U | rt; /* MSR SPSR_GL1   -> SCXTNUM_EL1 */
            else if (key == 0xd53efaa0U) nw = 0xd538d020U | rt; /* MRS ESR_GL1    -> CONTEXTIDR_EL1 */
            else if (key == 0xd51efaa0U) nw = 0xd518d020U | rt; /* MSR ESR_GL1    -> CONTEXTIDR_EL1 */
            else {
                uint32_t idx = g_s3_desc_cnt;
                for (uint32_t i = 0; i < g_s3_desc_cnt; i++) if (g_s3_descs[i] == key) { idx = i; break; }
                if (idx == g_s3_desc_cnt && g_s3_desc_cnt < MAX_S3_DESCS) g_s3_descs[g_s3_desc_cnt++] = key;
                nw = 0xd4000002U | ((0x8000U | (idx << 5) | rt) << 5);
            }
        } else for (size_t i = 0; i < sizeof(tbl) / sizeof(tbl[0]); i++) {
            if ((flags & tbl[i].flag) && (w & tbl[i].mask) == tbl[i].match) { nw = 0xd4000002U | ((tbl[i].hvc_base + (w & 0x1fU)) << 5); break; }
        }
        if (nw) memcpy(buf + p, &nw, 4);
    }
}

static void vmm_patch_loaded_images(
    vmm_ctx_t *vctx,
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

    bool has_sptm_rx = (sptm_rx != ~0ULL && sptm_rx_sz > 0ULL && valid_dram(sptm_rx, (size_t)sptm_rx_sz));
    bool has_kc_rx = (kc_rx != ~0ULL && kc_rx_sz > 0ULL && valid_dram(kc_rx, (size_t)kc_rx_sz));

    vphone_fw_find_hooks(
        has_kc_rx ? g_ram + (kc_rx - g_dram_base) : NULL,
        has_kc_rx ? (size_t)kc_rx_sz : 0,
        vctx->kc_rx_va,
        has_sptm_rx ? g_ram + (sptm_rx - g_dram_base) : NULL,
        has_sptm_rx ? (size_t)sptm_rx_sz : 0,
        sptm_ro,
        g_dram_base,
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
        uint8_t *srx = g_ram + (sptm_rx - g_dram_base);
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
        if (rwt[i].pa != ~0ULL && rwt[i].sz > 0ULL && valid_dram(rwt[i].pa, (size_t)rwt[i].sz)) {
            rewrite_gxf_insns(g_ram + (rwt[i].pa - g_dram_base), (size_t)rwt[i].sz, rwt[i].fl);
        }
    }

    if (has_sptm_rx && sptm_rx_sz >= 0x80ULL) {
        uint8_t *srx = g_ram + (sptm_rx - g_dram_base);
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
        uint8_t *krx = g_ram + (kc_rx - g_dram_base);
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
        memcpy(g_ram + (kc_rx - g_dram_base) + vctx->hooks.serial_putc_off, sh, 8);
    }
    if (has_sptm_rx && vctx->hooks.sptm_printf_off && vctx->hooks.sptm_printf_off + 4ULL <= sptm_rx_sz) {
        uint32_t w = 0xd40a0ac2U;
        memcpy(g_ram + (sptm_rx - g_dram_base) + vctx->hooks.sptm_printf_off, &w, 4);
    }
    if (has_kc_rx && vctx->hooks.el0_ec0_hook_va >= vctx->kc_rx_va) {
        size_t hoff = (size_t)(vctx->hooks.el0_ec0_hook_va - vctx->kc_rx_va);
        if (hoff + 4 <= (size_t)kc_rx_sz) {
            uint32_t obl = 0, h = 0xd4000002U | (0x5058U << 5);
            memcpy(&obl, g_ram + (kc_rx - g_dram_base) + hoff, 4);
            memcpy(g_ram + (kc_rx - g_dram_base) + hoff, &h, 4);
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
            if (memcmp(g_ram + (sptm_rx - g_dram_base) + o, z, sizeof(z))) continue;
            memcpy(g_ram + (sptm_rx - g_dram_base) + o, stub, sizeof(stub));
            vctx->tlbi_stub_pa = sptm_rx + o;
            vctx->tlbi_stub_va = vb + (vctx->tlbi_stub_pa - g_dram_base);
            break;
        }
    }
    if (!vctx->tlbi_stub_pa) fprintf(stderr, "[VMM] WARN: no free space in SPTM-rx for TLBI stub\n");
    if (has_sptm_rx && sptm_rx_sz >= 0x800ULL) {
        for (size_t o = (((size_t)sptm_rx_sz - 0x800) & ~0x7ffULL); o >= (size_t)sptm_rx_sz / 2; o -= 0x800) {
            uint8_t *p = g_ram + (sptm_rx - g_dram_base) + o;
            bool ok = true; for (size_t k = 0; k < 0x800; k++) if (p[k]) { ok = false; break; }
            if (!ok) continue;
            for (uint32_t s = 0; s < 16U; s++) {
                uint32_t w = 0xd4000002U | ((0x5060U + s) << 5);
                memcpy(p + s * 0x80U, &w, 4);
            }
            vctx->nopac_vbar_pa = sptm_rx + o;
            vctx->nopac_vbar_va = vb + (vctx->nopac_vbar_pa - g_dram_base);
            break;
        }
    }
    if (!vctx->nopac_vbar_va) fprintf(stderr, "[VMM] WARN: no free 2 KiB-aligned slot in SPTM-rx for No-PAC VBAR\n");

    for (size_t i = 0; i < 5; i++) {
        if (rwt[i].pa != ~0ULL && rwt[i].sz > 0ULL && valid_dram(rwt[i].pa, (size_t)rwt[i].sz)) {
            sys_icache_invalidate(g_ram + (rwt[i].pa - g_dram_base), (size_t)rwt[i].sz);
        }
    }
    __asm__ volatile("dsb ish" ::: "memory");
}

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
    const uint8_t *ba = vmm_gpa_to_host_const(pa, 0x490);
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
    if (phys_base < VPHONE_SRAM_BASE || phys_base >= g_dram_base + g_dram_size) return false;
    if (mem_sz == 0ULL || mem_sz > g_dram_size + VPHONE_SRAM_SIZE) return false;
    if (va_base == 0ULL || dt_va < va_base || dt_len < 64U || dt_len > 16U * 1024U * 1024U) return false;
    uint64_t dt_pa = phys_base + (dt_va - va_base);
    const uint8_t *dt_ptr = vmm_gpa_to_host_const(dt_pa, dt_len);
    if (!dt_ptr) return false;
    if (tok < phys_base || tok > g_dram_base + g_dram_size) return false;
    adt_mmap_t mm;
    if (!adt_read_memory_map(dt_ptr, dt_len, &mm)) return false;
    if (mm.sptm_rx == 0ULL || mm.sptm_rx_sz == 0ULL || !valid_dram(mm.sptm_rx, (size_t)mm.sptm_rx_sz)) return false;
    if (mm.kc_rx == 0ULL || mm.kc_rx_sz == 0ULL || !valid_dram(mm.kc_rx, (size_t)mm.kc_rx_sz)) return false;
    *out_mm = mm;
    *out_va_base = va_base;
    *out_phys_base = phys_base;
    *out_tok = tok;
    *out_dt_pa = dt_pa;
    *out_dt_len = dt_len;
    return true;
}

static bool vmm_intercept_ibec_sptm_handoff(vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint64_t pc) {
    pthread_mutex_lock(&g_handoff_lock);
    if (atomic_load_explicit(&g_sptm_rewritten, memory_order_acquire)) {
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
        if (rv >= 0xfffffe0000000000ULL) pa = guest_va_to_pa_raw(vcpu, 0, rv);
        if (probe_boot_args_candidate(pa, &mm, &va_base, &phys_base, &top_of_k, &dt_pa, &dt_len)) {
            ba_pa = pa;
        }
    }
    if (!ba_pa && g_ram) {
        for (uint64_t off = 0; off + 0x490 <= g_dram_size; off += VPHONE_PAGE_SZ) {
            uint32_t hdr = 0;
            memcpy(&hdr, g_ram + off, 4);
            if ((hdr >> 16) != 2U || (hdr & 0xffffU) < 2U || (hdr & 0xffffU) > 4U) continue;
            uint64_t cand = g_dram_base + off;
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

    /* Append aprr_jit=0 and serial=3 to BootArgs.CommandLine if not already present. */
    uint8_t *ba = vmm_gpa_to_host(ba_pa, 0x490);
    char *cmdline = (char *)(ba + 0x06c);
    size_t clen = strnlen(cmdline, 0x3ff);
    cmdline[clen] = '\0';
    if (!strstr(cmdline, "aprr_jit=")) {
        const char *add = (clen > 0) ? " aprr_jit=0" : "aprr_jit=0";
        size_t alen = strlen(add);
        if (clen + alen <= 0x3ff) { memcpy(cmdline + clen, add, alen + 1); clen += alen; }
    }
    if (!strstr(cmdline, "serial=")) {
        const char *add = (clen > 0) ? " serial=3" : "serial=3";
        size_t alen = strlen(add);
        if (clen + alen <= 0x3ff) { memcpy(cmdline + clen, add, alen + 1); clen += alen; }
    }

    /* Derive BootKC-rx VA from Mach-O header in BootKC-ro when available. */
    uint64_t kc_rx_va = (mm.kc_virt ? mm.kc_virt : 0xfffffe0007004000ULL) + mm.slide;
    if (mm.kc_ro && mm.kc_ro_sz && valid_dram(mm.kc_ro, (size_t)mm.kc_ro_sz)) {
        vphone_macho_layout_t km;
        if (vphone_fw_parse_macho(g_ram + (mm.kc_ro - g_dram_base), (size_t)mm.kc_ro_sz, &km)) {
            uint64_t base_va = mm.kc_virt ? mm.kc_virt : km.virt_base;
            kc_rx_va = base_va + km.rx_off;
            if (mm.kc_virt == km.virt_base) kc_rx_va += mm.slide;
        }
    }

    vmm_patch_loaded_images(
        vctx,
        top_of_k,
        va_base - (phys_base - g_dram_base),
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
    atomic_store_explicit(&g_sptm_rewritten, 1, memory_order_release);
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

static void vmm_populate_platform_cfg(void) {
    memset(g_sv_buf, 0, sizeof(g_sv_buf));
    memset(g_bmeas_buf, 0, sizeof(g_bmeas_buf));
    uint32_t ver = 2U;
    uint32_t prod = 1U;
    uint32_t sec = 1U;
    uint32_t board_id = 0x90U;
    uint32_t ecid_lo = (uint32_t)(g_ecid & 0xffffffffULL);
    uint32_t ecid_hi = (uint32_t)(g_ecid >> 32);
    uint32_t sec_dom = 1U;
    uint32_t boot_cfg = 1U;
    uint32_t force_dfu = g_dfu_mode ? 1U : 0U;
    memcpy(g_sv_buf + 0x00, &ver, 4);
    memcpy(g_sv_buf + 0x04, &g_smp_cpus, 4);
    memcpy(g_sv_buf + 0x08, &prod, 4);
    memcpy(g_sv_buf + 0x0c, &sec, 4);
    memcpy(g_sv_buf + 0x10, &board_id, 4);
    memcpy(g_sv_buf + 0x18, &ecid_lo, 4);
    memcpy(g_sv_buf + 0x1c, &ecid_hi, 4);
    memcpy(g_sv_buf + 0x20, &g_dram_size, 8);
    memcpy(g_sv_buf + 0x2c, &sec_dom, 4);
    memcpy(g_sv_buf + 0x30, &boot_cfg, 4);
    memcpy(g_sv_buf + 0x34, &force_dfu, 4);
    for (uint32_t c = 0; c < g_smp_cpus && c < 32U; c++) {
        memcpy(g_sv_buf + 0x100 + c * 4U, &c, 4);
    }
    snprintf((char *)(g_sv_buf + 0x500), 32, "F2LVPHONE001");
    snprintf((char *)(g_sv_buf + 0x520), 32, "LL/A");
    snprintf((char *)(g_sv_buf + 0x540), 32, "VPHONE01");
    snprintf((char *)(g_sv_buf + 0x5c8), 64, "vresearch101ap");
}

static void probe_hw_scratch_regs(void) {
    const uint64_t probe_ipa = 0x40000ULL;
    const uint64_t sentinel = 0x2020a52a302abaf5ULL;
    g_has_amair = false;
    g_has_afsr0 = false;
    g_has_mdccint = false;
    uint32_t *code = mmap(NULL, VPHONE_PAGE_SZ, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (code == MAP_FAILED) { g_has_dbg45 = false; return; }
    uint32_t n = 0;
    code[n++] = 0xd538a301U; /* mrs x1, AMAIR_EL1 */
    code[n++] = 0xd5185100U; /* msr AFSR0_EL1, x0 */
    code[n++] = 0xd5385102U; /* mrs x2, AFSR0_EL1 */
    code[n++] = 0xd5100200U; /* msr MDCCINT_EL1, x0 */
    code[n++] = 0xd5300205U; /* mrs x5, MDCCINT_EL1 */
    if (g_has_dbg45) {
        code[n++] = 0xd5100480U; /* msr DBGBVR4_EL1, x0 */
        code[n++] = 0xd5300483U; /* mrs x3, DBGBVR4_EL1 */
        code[n++] = 0xd5100580U; /* msr DBGBVR5_EL1, x0 */
        code[n++] = 0xd5300584U; /* mrs x4, DBGBVR5_EL1 */
    }
    code[n++] = 0xd4000002U; /* hvc #0 (exit 1) */
    code[n++] = 0xd538a306U; /* mrs x6, AMAIR_EL1 (post-exit persistence) */
    code[n++] = 0xd5385107U; /* mrs x7, AFSR0_EL1 */
    code[n++] = 0xd5300208U; /* mrs x8, MDCCINT_EL1 */
    if (g_has_dbg45) {
        code[n++] = 0xd5300489U; /* mrs x9, DBGBVR4_EL1 */
        code[n++] = 0xd530058aU; /* mrs x10, DBGBVR5_EL1 */
    }
    code[n++] = 0xd4000002U; /* hvc #0 (exit 2) */
    sys_icache_invalidate(code, (size_t)n * 4U);

    if (hv_vm_map(code, probe_ipa, VPHONE_PAGE_SZ, HV_MEMORY_READ | HV_MEMORY_EXEC) != HV_SUCCESS) {
        munmap(code, VPHONE_PAGE_SZ);
        g_has_dbg45 = false;
        return;
    }
    hv_vcpu_config_t vcfg = hv_vcpu_config_create();
    hv_vcpu_t v = 0; hv_vcpu_exit_t *ex = NULL;
    hv_return_t rc = hv_vcpu_create(&v, &ex, vcfg);
    if (vcfg) os_release(vcfg);
    if (rc == HV_SUCCESS) {
        hv_vcpu_set_reg(v, HV_REG_PC, probe_ipa);
        hv_vcpu_set_reg(v, HV_REG_CPSR, 0x3c5ULL);
        hv_vcpu_set_reg(v, HV_REG_X0, sentinel);
        for (int r = 1; r <= 10; r++) hv_vcpu_set_reg(v, (hv_reg_t)(HV_REG_X0 + r), 0ULL);
        hv_vcpu_set_sys_reg(v, HV_SYS_REG_AMAIR_EL1, sentinel);
        hv_vcpu_set_sys_reg(v, HV_SYS_REG_AFSR0_EL1, 0ULL);
        hv_vcpu_set_sys_reg(v, HV_SYS_REG_MDCCINT_EL1, 0ULL);
        if (g_has_dbg45) {
            hv_vcpu_set_sys_reg(v, HV_SYS_REG_DBGBVR4_EL1, 0ULL);
            hv_vcpu_set_sys_reg(v, HV_SYS_REG_DBGBVR5_EL1, 0ULL);
        }
        int exits = 0;
        for (int i = 0; i < 8 && exits < 2; i++) {
            if (hv_vcpu_run(v) != HV_SUCCESS) break;
            if (ex->reason == HV_EXIT_REASON_CANCELED) continue;
            if (ex->reason == HV_EXIT_REASON_EXCEPTION && ((ex->exception.syndrome >> 26) & 0x3fU) == 0x16U) {
                exits++;
                continue;
            }
            break;
        }
        if (exits == 2) {
            uint64_t x1 = 0, x2 = 0, x3 = 0, x4 = 0, x5 = 0, x6 = 0, x7 = 0, x8 = 0, x9 = 0, x10 = 0;
            uint64_t host_amair = 0, host_afsr0 = 0, host_mdccint = 0, host_dbg4 = 0, host_dbg5 = 0;
            hv_vcpu_get_reg(v, HV_REG_X1, &x1);
            hv_vcpu_get_reg(v, HV_REG_X2, &x2);
            hv_vcpu_get_reg(v, HV_REG_X5, &x5);
            hv_vcpu_get_reg(v, HV_REG_X6, &x6);
            hv_vcpu_get_reg(v, HV_REG_X7, &x7);
            hv_vcpu_get_reg(v, HV_REG_X8, &x8);
            hv_vcpu_get_sys_reg(v, HV_SYS_REG_AMAIR_EL1, &host_amair);
            hv_vcpu_get_sys_reg(v, HV_SYS_REG_AFSR0_EL1, &host_afsr0);
            hv_vcpu_get_sys_reg(v, HV_SYS_REG_MDCCINT_EL1, &host_mdccint);
            g_has_amair = (x1 == sentinel) && (x6 == sentinel) && (host_amair == sentinel);
            g_has_afsr0 = ((x2 & 0xffffffffULL) == (sentinel & 0xffffffffULL)) &&
                          ((x7 & 0xffffffffULL) == (sentinel & 0xffffffffULL)) &&
                          ((host_afsr0 & 0xffffffffULL) == (sentinel & 0xffffffffULL));
            g_has_mdccint = ((x5 & 0xffffffffULL) == (sentinel & 0xffffffffULL)) &&
                            ((x8 & 0xffffffffULL) == (sentinel & 0xffffffffULL)) &&
                            ((host_mdccint & 0xffffffffULL) == (sentinel & 0xffffffffULL));
            if (g_has_dbg45) {
                hv_vcpu_get_reg(v, HV_REG_X3, &x3);
                hv_vcpu_get_reg(v, HV_REG_X4, &x4);
                hv_vcpu_get_reg(v, HV_REG_X9, &x9);
                hv_vcpu_get_reg(v, HV_REG_X10, &x10);
                hv_vcpu_get_sys_reg(v, HV_SYS_REG_DBGBVR4_EL1, &host_dbg4);
                hv_vcpu_get_sys_reg(v, HV_SYS_REG_DBGBVR5_EL1, &host_dbg5);
                if (!(x3 == sentinel && x4 == sentinel && x9 == sentinel && x10 == sentinel &&
                      host_dbg4 == sentinel && host_dbg5 == sentinel))
                    g_has_dbg45 = false;
            }
        } else {
            g_has_dbg45 = false;
        }
        hv_vcpu_destroy(v);
    } else {
        g_has_dbg45 = false;
    }
    hv_vm_unmap(probe_ipa, VPHONE_PAGE_SZ);
    munmap(code, VPHONE_PAGE_SZ);
}

static bool g_hv_vm_created = false;

static void set_err(char *buf, size_t cap, const char *msg) {
    if (buf && cap > 0) snprintf(buf, cap, "%s", msg ? msg : "unknown error");
}

static uint8_t *load_fw_candidates(const char *const *names, size_t *sz) {
    for (size_t i = 0; names[i] != NULL; i++) {
        char p[1024];
        snprintf(p, sizeof(p), "%s/%s", g_fw_dir, names[i]);
        if (access(p, R_OK) == 0) return vphone_fw_load_raw_or_im4p(p, sz);
    }
    fprintf(stderr, "[VMM] Missing firmware in %s: %s\n", g_fw_dir, names[0] ? names[0] : "-");
    return NULL;
}

static bool place_seg(uint64_t *cur, const uint8_t *raw, size_t rlen, uint64_t off, uint64_t sz, uint64_t *out_pa) {
    uint64_t pa = *cur;
    if (!valid_dram(pa, (size_t)sz)) {
        fprintf(stderr, "[VMM] Firmware segment exceeds DRAM: pa=0x%llx sz=0x%llx dram=0x%llx\n",
                (unsigned long long)pa, (unsigned long long)sz, (unsigned long long)g_dram_size);
        return false;
    }
    if (sz && off < rlen) {
        size_t copy_len = (off + sz <= rlen) ? (size_t)sz : (rlen - (size_t)off);
        memcpy(g_ram + (pa - g_dram_base), raw + off, copy_len);
    }
    *cur += sz;
    *out_pa = pa;
    return true;
}

static bool parse_mac(const char *s, uint8_t out[6]) {
    unsigned b[6];
    if (sscanf(s, "%2x:%2x:%2x:%2x:%2x:%2x", &b[0], &b[1], &b[2], &b[3], &b[4], &b[5]) != 6) return false;
    for (int i = 0; i < 6; i++) { if (b[i] > 0xffU) return false; out[i] = (uint8_t)b[i]; }
    return true;
}

static void ui_touch_cb(uint16_t abs_x, uint16_t abs_y, bool down, void *ctx) {
    (void)ctx; if (g_pci) vphone_pci_input_touch(g_pci, abs_x, abs_y, down);
}
static void ui_key_cb(uint16_t keycode, bool down, void *ctx) {
    (void)ctx; if (g_pci) vphone_pci_input_key(g_pci, keycode, down);
}
static void ui_btn_cb(uint8_t pin, bool down, void *ctx) {
    (void)ctx; if (g_pl061) vphone_pl061_set_pin(g_pl061, pin, down);
}
static void ui_close_cb(void *ctx) {
    (void)ctx;
    atomic_store_explicit(&g_wd_fired, 1, memory_order_release);
    pthread_mutex_lock(&g_pause_lock);
    pthread_cond_broadcast(&g_pause_cv);
    pthread_mutex_unlock(&g_pause_lock);
    vmm_kick_all_ap();
}

static uint8_t *vmm_alloc_shared_ram(uint64_t size, int *out_fd) {
    static atomic_uint g_ram_seq = 0;
    if (out_fd) *out_fd = -1;
    for (int attempt = 0; attempt < 16; attempt++) {
        char name[32];
        unsigned seq = atomic_fetch_add_explicit(&g_ram_seq, 1U, memory_order_relaxed);
        snprintf(name, sizeof(name), "/vpr_%u_%u_%u", (unsigned)getpid() & 0xffffU, seq & 0xffU, arc4random() & 0xfffU);
        int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
        if (fd < 0) {
            if (errno == EEXIST) continue;
            return NULL;
        }
        (void)shm_unlink(name);
        (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
        if (ftruncate(fd, (off_t)size) != 0) {
            close(fd);
            return NULL;
        }
        void *p = mmap(NULL, (size_t)size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (p == MAP_FAILED) {
            close(fd);
            return NULL;
        }
        if (out_fd) *out_fd = fd;
        else close(fd);
        return (uint8_t *)p;
    }
    return NULL;
}

static void vmm_reset_globals(void) {
    g_fw_dir = "fw";
    g_disk_path = "virtio_apfs_root.img";
    g_cmdline = NULL;
    g_png_path = NULL;
    g_vsock_sock = "/tmp/vphone_vsock.sock";
    g_camera_sock = NULL;
    g_usb_sock = NULL;
    g_usbmuxd_sock = NULL;
    g_sep_storage_path = NULL;
    g_opensep_path = NULL;
    g_config_path = NULL;
    g_rom_path = NULL;
    g_nvram_path = NULL;
    static const uint8_t def_mac[6] = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56};
    memcpy(g_mac, def_mac, 6);
    memcpy(g_bmh, k_default_bmh, sizeof(g_bmh));
    g_smp_cpus = 2;
    g_width = 1488U;
    g_height = 2266U;
    g_ppi = 326U;
    g_scale = 2U;
    g_dram_size = 2048ULL * 1024 * 1024;
    g_min_dram_size = 0ULL;
    g_ecid = 12984840477621954626ULL;
    g_wd_sec = 14;
    g_net_fd = -1;
    g_gdb_port = -1;
    g_boot_disk = false;
    g_dfu_mode = false;
    g_use_pci = true;
    g_use_pg = true;
    g_sepos_preboot = false;
    g_verbose = false;
    g_disk_explicit = false;
    g_headless = false;
    g_enable_stdin_rx = false;
    g_close_net_fd = false;
    g_disable_balloon = false;
    vphone_avp_accel_reset_stats();
    g_has_csv2_2 = g_has_dbg45 = g_has_amair = g_has_afsr0 = g_has_mdccint = false;
    g_hv_vm_created = false;
    atomic_store(&g_use_sep, 3);
    atomic_store(&g_wd_fired, 0);
    atomic_store(&g_clean_exit, 0);
    atomic_store(&g_reboot_requested, 0);
    atomic_store(&g_sep_ie_pulsed, 0);
    atomic_store(&g_sptm_rewritten, 1);
    atomic_store(&g_pause_requested, 0);
    pthread_mutex_lock(&g_pause_lock);
    g_user_paused = false;
    g_gdb_halted = false;
    g_step_req = false;
    g_step_cpu = 0U;
    pthread_mutex_unlock(&g_pause_lock);
    pthread_mutex_lock(&g_bp_lock);
    memset(g_sw_bps, 0, sizeof(g_sw_bps));
    pthread_mutex_unlock(&g_bp_lock);
    g_ram = NULL;
    g_rom = NULL;
    g_dram_base = VPHONE_DRAM_BASE;
    simple_blk_destroy(&g_sblk_root);
    simple_blk_destroy(&g_sblk_util);
    memset(g_sv_buf, 0, sizeof(g_sv_buf));
    memset(g_bmeas_buf, 0, sizeof(g_bmeas_buf));
    g_pci = NULL; g_pg = NULL; g_sep = NULL; g_smp = NULL;
    g_pl011 = NULL; g_pl061 = NULL; g_gdb = NULL; g_usb = NULL; g_usb_dev = NULL;
    memset(g_ap_vcpus, 0, sizeof(g_ap_vcpus));
    for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) {
        atomic_store(&g_ap_active[c], 0);
        atomic_store(&g_ap_parked[c], 0);
        atomic_store(&g_ap_active_l1[c], 0ULL);
    }
    memset(g_va_ring, 0, sizeof(g_va_ring));
    for (uint32_t i = 0; i < ROOT_EPOCH_SZ; i++) {
        atomic_store(&g_root_epoch[i], 0ULL);
        atomic_store(&g_root_va_pending[i], 0ULL);
        atomic_store(&g_root_va_done[i], 0ULL);
        atomic_store(&g_is_nested_pmap[i], 0U);
    }
    atomic_store(&g_shared_va_pending, 0ULL);
    atomic_store(&g_shared_va_done, 0ULL);
    atomic_store(&g_nested_full_seq, 0ULL);
    atomic_store(&g_va_seq, 0ULL);
    atomic_store(&g_psci_on_cnt, 0ULL);
    atomic_store(&g_wfi_cnt, 0ULL);
    atomic_store(&g_uart_w_cnt, 0ULL);
    atomic_store(&g_tlbi_cnt, 0ULL);
    g_sep_boot_th_on = false;
    memset(&g_aes, 0, sizeof(g_aes));
    memset(g_s3_descs, 0, sizeof(g_s3_descs));
    g_s3_desc_cnt = 0U;
    memset(g_vbar_hooks, 0, sizeof(g_vbar_hooks));
    g_vbar_hook_cnt = 0;
    memset(g_cpu_ctxs, 0, sizeof(g_cpu_ctxs));
    vphone_shadow_reset_globals();
}

static void vmm_teardown_engine(bool print_stats) {
    atomic_store_explicit(&g_wd_fired, 1, memory_order_release);
    atomic_store_explicit(&g_clean_exit, 1, memory_order_release);
    pthread_mutex_lock(&g_pause_lock);
    g_user_paused = false;
    g_gdb_halted = false;
    g_step_req = false;
    vmm_update_pause_flag_locked();
    pthread_mutex_unlock(&g_pause_lock);
    vmm_kick_all_ap();

    if (g_gdb) { vphone_gdb_destroy(g_gdb); g_gdb = NULL; }
    if (g_smp) { vphone_smp_destroy(g_smp); g_smp = NULL; }

    if (print_stats) {
        uint64_t hvc=0, ge=0, gx=0, er=0, vb=0, mm=0, t0w=0, pgs=0, full=0, va=0, ptes=0, tlbis=0;
        uint32_t roots = 0;
        for (uint32_t c = 0; c < g_smp_cpus; c++) {
            vphone_ap_cpu_t *cc = &g_cpu_ctxs[c]; uint32_t r=0; uint64_t p=0, f=0, v=0, pt=0, tl=0;
            hvc+=cc->hvc_cnt; ge+=cc->genter_cnt; gx+=cc->gexit_cnt; er+=cc->eret_cnt; vb+=cc->vbar_cnt; mm+=cc->mmio_cnt; t0w+=cc->ttbr0_wr_cnt;
            if (cc->shadow) { vphone_shadow_get_stats(cc->shadow,&r,&p,&f,&v,&pt,&tl); roots+=r; pgs+=p; full+=f; va+=v; ptes+=pt; tlbis+=tl; }
        }
        printf("[STATS] smp=%u psci_on=%llu wfi=%llu uart=%llu hvc=%llu (ge=%llu gx=%llu er=%llu vbar=%llu) mmio=%llu ttbr0_w=%llu\n",
               g_smp_cpus,(unsigned long long)atomic_load(&g_psci_on_cnt),(unsigned long long)atomic_load(&g_wfi_cnt),(unsigned long long)atomic_load(&g_uart_w_cnt),hvc,ge,gx,er,vb,mm,t0w);
        printf("[SHADOW] roots=%u pages=%llu full=%llu va=%llu ptes=%llu tlbis=%llu stub_tlbi=%llu\n", roots, pgs, full, va, ptes, tlbis, (unsigned long long)atomic_load(&g_tlbi_cnt));
    }
    uint64_t a=0, b=0, d=0, e=0, f0=0, f1=0; bool tz0 = false;
    if (g_pg && print_stats) {
        uint64_t fr = vphone_pg_frame_count(g_pg);
        int prc = g_png_path ? vphone_pg_save_png(g_pg, g_png_path) : -1;
        vphone_pg_get_stats(g_pg,&a,&b,&d,&e,&f0,&f1);
        printf("[PG] gfx=(%llu/%llu) iosfc=(%llu/%llu) spi48=%llu spi49=%llu frames=%llu png_rc=%d\n",a,b,d,e,f0,f1,fr,prc);
    }
    if (g_usb) {
        if (print_stats) {
            vphone_usb_stats_t us = {0};
            vphone_usb_get_stats(g_usb, &us);
            printf("[USB] conn=%d vid=0x%04x pid=0x%04x ctrl=%llu bulk=%llu rst=%llu vq0=%llu vq1=%llu mux=%llu\n",
                   us.connected ? 1 : 0, us.vid, us.pid, us.ctrl_transfers, us.bulk_transfers,
                   us.resets, us.vq0_events, us.vq1_responses, us.usbmux_requests);
        }
        vphone_usb_destroy(g_usb);
        g_usb = NULL;
    }
    g_usb_dev = NULL;
    if (g_pci) {
        if (print_stats) {
            vphone_pci_get_stats(g_pci,&a,&b,&d,&e);
            printf("[PCI] mmio=(%llu/%llu) msi=%llu fb=%llu\n",a,b,d,e);
            vphone_avp_accel_stats_t as = {0};
            vphone_avp_accel_get_stats(&as);
            printf("[AVP] vt=(req=%llu notif=%llu subs=%llu err=%llu) scaler=(op1=%llu op2=%llu err=%llu)\n",
                   as.vt_reqs, as.vt_notifs, as.vt_subs, as.vt_errs,
                   as.scaler_op1, as.scaler_op2, as.scaler_errs);
        }
        vphone_pci_destroy(g_pci); g_pci = NULL;
    }
    if (g_pg) {
        vphone_pg_destroy(g_pg); g_pg = NULL;
    }
    if (g_sep) {
        if (print_stats) {
            vphone_sep_get_stats(g_sep,&a,&b,&d,&e,&tz0,&f0);
            printf("[SEP] mmio=(%llu/%llu isv0=%llu) msgs=%llu tz0=%d pc=0x%llx\n",a,b,d,e,tz0?1:0,f0);
        }
        vphone_sep_stop(g_sep);
        pthread_mutex_lock(&g_sep_lock);
        bool join_sep = g_sep_boot_th_on;
        g_sep_boot_th_on = false;
        pthread_mutex_unlock(&g_sep_lock);
        if (join_sep) pthread_join(g_sep_boot_th, NULL);
        vphone_sep_destroy(g_sep); g_sep = NULL;
    }
    if (g_pl011) { vphone_pl011_destroy(g_pl011); g_pl011 = NULL; }
    if (g_pl061) { vphone_pl061_destroy(g_pl061); g_pl061 = NULL; }
    simple_blk_destroy(&g_sblk_root);
    simple_blk_destroy(&g_sblk_util);
    for (uint32_t c = 0; c < g_smp_cpus; c++) {
        if (g_cpu_ctxs[c].shadow) { vphone_shadow_destroy(g_cpu_ctxs[c].shadow); g_cpu_ctxs[c].shadow = NULL; }
    }
    if (g_hv_vm_created) { hv_vm_destroy(); g_hv_vm_created = false; }
    if (g_rom)  { munmap(g_rom, VPHONE_ROM_SIZE); g_rom = NULL; }
    if (g_ram)  { munmap(g_ram, (size_t)g_dram_size); g_ram = NULL; }
}

static bool usb_vq_pop_cb(void *ctx, uint16_t qidx, uint16_t *out_head,
                          vphone_usb_iov_t *r, uint32_t *nr,
                          vphone_usb_iov_t *w, uint32_t *nw) {
    vphone_pci_dev_t *dev = (vphone_pci_dev_t *)ctx;
    if (!dev || !out_head || !nr || !nw) return false;
    vphone_vq_chain_t chain;
    if (!vphone_vq_pop(dev, qidx, out_head, &chain)) return false;
    uint32_t r_cnt = chain.nr < VPHONE_USB_MAX_IOV ? chain.nr : VPHONE_USB_MAX_IOV;
    uint32_t w_cnt = chain.nw < VPHONE_USB_MAX_IOV ? chain.nw : VPHONE_USB_MAX_IOV;
    for (uint32_t i = 0; i < r_cnt; i++) { r[i].base = chain.r[i].base; r[i].len = chain.r[i].len; }
    for (uint32_t i = 0; i < w_cnt; i++) { w[i].base = chain.w[i].base; w[i].len = chain.w[i].len; }
    *nr = r_cnt;
    *nw = w_cnt;
    return true;
}

static void usb_vq_push_cb(void *ctx, uint16_t qidx, uint16_t head, uint32_t used_len) {
    vphone_pci_dev_t *dev = (vphone_pci_dev_t *)ctx;
    if (dev) vphone_vq_complete(dev, qidx, head, used_len);
}

static void usb_vq_irq_cfg_cb(void *ctx) {
    vphone_pci_dev_t *dev = (vphone_pci_dev_t *)ctx;
    if (dev) vphone_pci_dev_notify_config(dev);
}

static void usb_pci_on_queue_notify(vphone_pci_dev_t *dev, uint16_t qid, void *ctx) {
    (void)dev; (void)ctx;
    if (g_usb) vphone_usb_vq_notify(g_usb, qid);
}

static void usb_pci_on_reset(vphone_pci_dev_t *dev, void *ctx) {
    (void)dev; (void)ctx;
    if (g_usb) vphone_usb_reset(g_usb);
}

static void usb_pci_on_status_change(vphone_pci_dev_t *dev, uint8_t status, void *ctx) {
    (void)dev; (void)ctx;
    if (g_usb) vphone_usb_pci_status_change(g_usb, status);
}

static uint64_t usb_pci_cfg_read(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, void *ctx) {
    (void)dev; (void)ctx;
    return g_usb ? (uint64_t)vphone_usb_pci_cfg_read(g_usb, off, sz) : 0ULL;
}

static void usb_pci_cfg_write(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, uint64_t val, void *ctx) {
    (void)dev; (void)ctx;
    if (g_usb) vphone_usb_pci_cfg_write(g_usb, off, sz, (uint32_t)val);
}

static int vmm_init_engine(vmm_ctx_t *vctx, uint64_t *out_entry_pa, uint64_t *out_ba_pa,
                           char *err_buf, size_t err_cap) {
    int ram_fd = -1;
    g_dram_base = g_dfu_mode ? VPHONE_SRAM_BASE : VPHONE_DRAM_BASE;
    g_ram = vmm_alloc_shared_ram(g_dram_size, &ram_fd);
    if (!g_ram) { set_err(err_buf, err_cap, "failed to allocate shared guest DRAM"); goto fail; }
    if (atomic_load(&g_use_sep)) {
        char osep[1024], sfw[1024], sstor[1024];
        osep[0] = sfw[0] = sstor[0] = '\0';
        if (g_opensep_path && g_opensep_path[0]) snprintf(osep, sizeof(osep), "%s", g_opensep_path);
        else if (g_fw_dir && g_fw_dir[0]) snprintf(osep, sizeof(osep), "%s/OpenSEP.bin", g_fw_dir);
        if (g_sep_storage_path && g_sep_storage_path[0]) snprintf(sstor, sizeof(sstor), "%s", g_sep_storage_path);
        else if (g_fw_dir && g_fw_dir[0]) snprintf(sstor, sizeof(sstor), "%s/sep_storage.bin", g_fw_dir);
        if (!g_dfu_mode && g_fw_dir && g_fw_dir[0]) {
            snprintf(sfw, sizeof(sfw), "%s/sep-firmware.img4", g_fw_dir);
            if (access(sfw, R_OK) != 0) snprintf(sfw, sizeof(sfw), "%s/sep-firmware.im4p", g_fw_dir);
        }
        if (osep[0] && access(osep, R_OK) == 0) {
            g_sep = vphone_sep_create_ex(
                g_ram,
                ram_fd,
                g_dram_base,
                g_dram_size,
                osep,
                (sfw[0] && access(sfw, R_OK) == 0) ? sfw : NULL,
                sstor[0] ? sstor : NULL,
                spi_cb,
                NULL
            );
            if (g_sep) vphone_sep_set_ecid(g_sep, g_ecid);
        }
    }
    if (ram_fd >= 0) { close(ram_fd); ram_fd = -1; }

    if (hv_vm_create(NULL) != HV_SUCCESS) { set_err(err_buf, err_cap, "hv_vm_create failed"); goto fail; }
    g_hv_vm_created = true;
    if (__builtin_available(macOS 15.2, *)) {
        hv_vcpu_config_t vcfg = hv_vcpu_config_create();
        uint64_t pfr0 = 0, dfr0 = 0;
        if (vcfg) {
            if (hv_vcpu_config_get_feature_reg(vcfg, HV_FEATURE_REG_ID_AA64PFR0_EL1, &pfr0) == HV_SUCCESS)
                g_has_csv2_2 = (((pfr0 >> 56) & 0xfU) >= 2U);
            if (hv_vcpu_config_get_feature_reg(vcfg, HV_FEATURE_REG_ID_AA64DFR0_EL1, &dfr0) == HV_SUCCESS)
                g_has_dbg45 = ((((dfr0 >> 12) & 0xfU) + 1U) >= 6U && (((dfr0 >> 28) & 0xfU) + 1U) >= 2U);
            os_release(vcfg);
        }
    }
    probe_hw_scratch_regs();
    hv_gic_config_t gcfg = hv_gic_config_create();
    hv_gic_config_set_distributor_base(gcfg, VPHONE_GICD_BASE); hv_gic_config_set_redistributor_base(gcfg, VPHONE_GICR_BASE);
    hv_gic_config_set_msi_region_base(gcfg, VPHONE_GICM_BASE); hv_gic_config_set_msi_interrupt_range(gcfg, VPHONE_GICM_SPI_BASE, VPHONE_GICM_SPI_COUNT);
    if (hv_gic_create(gcfg) != HV_SUCCESS) { set_err(err_buf, err_cap, "hv_gic_create failed"); goto fail; }
    for (uint32_t c = 0; c < g_smp_cpus; c++) {
        uint64_t shadow_ipa = g_dram_base + g_dram_size + (uint64_t)c * VPHONE_SHADOW_ARENA_SZ;
        g_cpu_ctxs[c].shadow = vphone_shadow_create(g_ram, g_dram_base, g_dram_size, shadow_ipa);
        if (!g_cpu_ctxs[c].shadow) {
            set_err(err_buf, err_cap, "vphone_shadow_create failed");
            goto fail;
        }
    }

    uint64_t entry_pa = 0, ba_pa = 0, sep_stage = 0;

    if (g_dfu_mode) {
        if (!g_rom_path || !g_rom_path[0]) {
            set_err(err_buf, err_cap, "dfu_mode requires rom_path");
            goto fail;
        }
        int rom_fd = open(g_rom_path, O_RDONLY);
        if (rom_fd < 0) {
            set_err(err_buf, err_cap, "failed to open boot ROM image");
            goto fail;
        }
        struct stat st;
        if (fstat(rom_fd, &st) != 0 || st.st_size <= 0 || (uint64_t)st.st_size > VPHONE_ROM_SIZE) {
            close(rom_fd);
            set_err(err_buf, err_cap, "invalid boot ROM image size");
            goto fail;
        }
        g_rom = mmap(NULL, VPHONE_ROM_SIZE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        if (g_rom == MAP_FAILED) {
            g_rom = NULL;
            close(rom_fd);
            set_err(err_buf, err_cap, "failed to allocate ROM aperture");
            goto fail;
        }
        size_t want = (size_t)st.st_size, got = 0;
        while (got < want) {
            ssize_t r = read(rom_fd, g_rom + got, want - got);
            if (r <= 0) {
                if (r < 0 && errno == EINTR) continue;
                close(rom_fd);
                set_err(err_buf, err_cap, "failed to read boot ROM image");
                goto fail;
            }
            got += (size_t)r;
        }
        close(rom_fd);
        sys_icache_invalidate(g_rom, VPHONE_ROM_SIZE);

        if (hv_vm_map(g_rom, VPHONE_ROM_BASE, VPHONE_ROM_SIZE, HV_MEMORY_READ | HV_MEMORY_EXEC) != HV_SUCCESS) {
            set_err(err_buf, err_cap, "hv_vm_map(ROM) failed");
            goto fail;
        }

        vmm_populate_platform_cfg();
        simple_blk_init(
            &g_sblk_root,
            (g_disk_explicit || (g_disk_path && access(g_disk_path, R_OK) == 0)) ? g_disk_path : NULL,
            false
        );
        simple_blk_init(&g_sblk_util, g_nvram_path, true);
        memset(vctx, 0, sizeof(*vctx));
        atomic_store_explicit(&g_sptm_rewritten, 0, memory_order_release);
        entry_pa = VPHONE_ROM_BASE;
        ba_pa = 0ULL;
    } else {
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
                *rd_raw   = g_boot_disk ? NULL : load_fw_candidates(k_rd_names, &rd_sz_raw);
        vphone_macho_layout_t sm, tm, km;
        if (!sptm_raw || !txm_raw || !kc_raw || !dt_raw || !tc_raw || (!g_boot_disk && !rd_raw)) {
            free(sptm_raw); free(txm_raw); free(kc_raw); free(dt_raw); free(tc_raw); free(rd_raw);
            set_err(err_buf, err_cap, "missing required firmware images in fw_dir");
            goto fail;
        }
        if (!vphone_fw_parse_macho(sptm_raw, sptm_sz, &sm) || !vphone_fw_parse_macho(txm_raw, txm_sz, &tm) || !vphone_fw_parse_macho(kc_raw, kc_sz, &km)) {
            fprintf(stderr, "[VMM] Mach-O parse failed (sptm=%zu txm=%zu kc=%zu)\n", sptm_sz, txm_sz, kc_sz);
            free(sptm_raw); free(txm_raw); free(kc_raw); free(dt_raw); free(tc_raw); free(rd_raw);
            set_err(err_buf, err_cap, "Mach-O parse failed for sptm/txm/kernelcache");
            goto fail;
        }

        uint64_t cur = g_dram_base + 0x04000000ULL, dt_slot = VPHONE_ALIGN16K((uint64_t)dt_sz + 0x40000ULL);
        uint64_t txm_ro = 0, txm_rx = 0, txm_bx = 0, kc_rx = 0, kc_bx = 0, kc_ro = 0, kc_rs = 0;
        uint64_t sptm_ro = 0, sptm_rx = 0, sptm_rw = 0, sptm_le = 0, txm_rw = 0, txm_le = 0, kc_rw = 0, kc_le = 0, rd_pa = 0;
        bool seg_ok = place_seg(&cur, txm_raw, txm_sz, tm.ro_off, tm.ro_sz, &txm_ro) &&
                      place_seg(&cur, txm_raw, txm_sz, tm.rx_off, tm.rx_sz, &txm_rx) &&
                      place_seg(&cur, txm_raw, txm_sz, tm.bx_off, tm.bx_sz, &txm_bx);
        uint64_t tc_pa = cur, tc_sz = VPHONE_ALIGN16K(8ULL + (uint64_t)tc_sz_raw);
        if (seg_ok && (!valid_dram(tc_pa, (size_t)tc_sz) || tc_sz < 8ULL + (uint64_t)tc_sz_raw)) seg_ok = false;
        if (seg_ok) {
            ((uint32_t *)(g_ram + (tc_pa - g_dram_base)))[0] = 1U;
            ((uint32_t *)(g_ram + (tc_pa - g_dram_base)))[1] = 8U;
            memcpy(g_ram + (tc_pa - g_dram_base) + 8, tc_raw, tc_sz_raw);
            cur += tc_sz;
            seg_ok = place_seg(&cur, kc_raw, kc_sz, km.rx_off, km.rx_sz, &kc_rx) &&
                     place_seg(&cur, kc_raw, kc_sz, km.bx_off, km.bx_sz, &kc_bx) &&
                     place_seg(&cur, kc_raw, kc_sz, km.ro_off, km.ro_sz, &kc_ro) &&
                     place_seg(&cur, kc_raw, kc_sz, km.rs_off, km.rs_sz, &kc_rs);
        }
        uint64_t dt_pa = cur;
        if (seg_ok && !valid_dram(dt_pa, (size_t)dt_slot)) seg_ok = false;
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
        if (seg_ok && !g_boot_disk && rd_raw) {
            uint64_t rd_slot = VPHONE_ALIGN16K((uint64_t)rd_sz_raw);
            rd_pa = cur;
            if (!valid_dram(rd_pa, (size_t)rd_slot)) seg_ok = false;
            else { memcpy(g_ram + (rd_pa - g_dram_base), rd_raw, rd_sz_raw); cur += rd_slot; }
        }
        ba_pa = cur;
        sep_stage = cur + 0x4000ULL;
        uint64_t top_of_k = sep_stage + 0x400000ULL, elog_pa = g_dram_base + 0x02000000ULL;
        if (!seg_ok || !valid_dram(ba_pa, 0x4000ULL) || !valid_dram(sep_stage, 0x400000ULL)) {
            free(sptm_raw); free(txm_raw); free(kc_raw); free(dt_raw); free(tc_raw); free(rd_raw);
            set_err(err_buf, err_cap, "firmware layout exceeds guest DRAM");
            goto fail;
        }

        vmm_patch_loaded_images(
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
        atomic_store_explicit(&g_sptm_rewritten, 1, memory_order_release);

        vphone_dt_node_t *root = vphone_dt_parse(dt_raw, dt_sz);
        if (!root) {
            free(sptm_raw); free(txm_raw); free(kc_raw); free(dt_raw); free(tc_raw); free(rd_raw);
            set_err(err_buf, err_cap, "DeviceTree parse failed");
            goto fail;
        }
        vphone_dt_sanitize_templates(root); vphone_dt_trim_cpus(root, g_smp_cpus); vphone_dt_remove_child(root, "vram");
        vphone_dt_node_t *chosen = vphone_dt_find(root, "chosen"), *mmap_n = vphone_dt_find(chosen, "memory-map"), *defs = vphone_dt_find(root, "defaults"), *mem_n = vphone_dt_find(root, "memory");
        uint64_t db = g_dram_base, ecid = g_ecid; uint32_t z32 = 0, dscl = g_scale, cid = 0xfe01U, bid = 0x90U, sflag = atomic_load(&g_use_sep) ? 1U : 0U;
        uint8_t rseed[256], cl4[192]; for (int i = 0; i < 256; i++) { rseed[i] = (uint8_t)(i ^ 0xa5); if (i < 192) cl4[i] = (uint8_t)(i ^ 0x5a); }
        uint32_t rseed_len = vphone_dt_prop_len(chosen, "random-seed");
        if (rseed_len < 64 || rseed_len > 256) rseed_len = 256;
        uint32_t cl4_len = vphone_dt_prop_len(chosen, "cl4-entropy");
        if (cl4_len < 64 || cl4_len > 192) cl4_len = 192;
        const struct { const char *k; const void *v; uint32_t s; } cp[] = {
            {"dram-base",&db,8},{"dram-size",&g_dram_size,8},{"display-scale",&dscl,4},{"boot-manifest-hash",g_bmh,48},{"kernel-ctrr-to-be-enabled",&z32,4},
            {"chip-id",&cid,4},{"board-id",&bid,4},{"unique-chip-id",&ecid,8},{"sepfw-load-at-boot",&sflag,4},{"protected-data-access",&sflag,4},{"random-seed",rseed,rseed_len},{"cl4-entropy",cl4,cl4_len}};
        for (size_t i = 0; i < sizeof(cp)/sizeof(cp[0]); i++) vphone_dt_set_prop(chosen, cp[i].k, cp[i].v, cp[i].s);
        if (mem_n) vphone_dt_set_range(mem_n, "reg", g_dram_base, g_dram_size);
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
        if (!g_boot_disk) vphone_dt_set_range(mmap_n, "RAMDisk", rd_pa, rd_sz_raw); else vphone_dt_remove_prop(mmap_n, "RAMDisk");
        size_t dt_need = vphone_dt_serialize(root, NULL);
        if (dt_need > dt_slot || !valid_dram(dt_pa, dt_need)) {
            vphone_dt_free(root);
            free(sptm_raw); free(txm_raw); free(kc_raw); free(dt_raw); free(tc_raw); free(rd_raw);
            set_err(err_buf, err_cap, "DeviceTree serialized size exceeds reserved slot");
            goto fail;
        }
        size_t dt_out_len = vphone_dt_serialize(root, g_ram + (dt_pa - g_dram_base)); vphone_dt_free(root);
        uint8_t *ba = g_ram + (ba_pa - g_dram_base);
        struct __attribute__((packed)) { uint64_t ver, va, pa, sz, tok; } bah = {0x00020002ULL, 0xfffffe0000000000ULL, g_dram_base, g_dram_size, top_of_k};
        uint64_t dt_va = bah.va + (dt_pa - g_dram_base); uint32_t dt_l32 = (uint32_t)dt_out_len;
        memcpy(ba, &bah, sizeof(bah)); memcpy(ba + 0x060, &dt_va, 8); memcpy(ba + 0x068, &dt_l32, 4);
        memcpy(ba + 0x478, &g_dram_size, 8); memcpy(ba + 0x480, &elog_pa, 8);
        strncpy((char *)(ba + 0x06c), g_cmdline ? g_cmdline : (g_boot_disk ? "rd=disk0s1 serial=3 debug=0x14e -v keepsyms=1 aprr_jit=0" : "rd=md0 serial=3 debug=0x14e -v keepsyms=1 aprr_jit=0"), 0x3ff);
        ((char *)(ba + 0x06c))[0x3ff] = '\0';
        free(sptm_raw); free(txm_raw); free(kc_raw); free(dt_raw); free(tc_raw); free(rd_raw);
        entry_pa = sptm_ro + (sm.entry_va - sm.virt_base);
    }

    if (g_dfu_mode) {
        const uint64_t dfu_exec_win = 0x00a00000ULL;
        hv_return_t rc_exec = hv_vm_map(
            g_ram,
            g_dram_base,
            dfu_exec_win,
            HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC
        );
        hv_return_t rc_rest = (rc_exec == HV_SUCCESS)
            ? hv_vm_map(
                g_ram + dfu_exec_win,
                g_dram_base + dfu_exec_win,
                g_dram_size - dfu_exec_win,
                HV_MEMORY_READ | HV_MEMORY_WRITE
            )
            : rc_exec;
        if (rc_rest != HV_SUCCESS) {
            set_err(err_buf, err_cap, "hv_vm_map(DRAM) failed");
            goto fail;
        }
    } else if (
        hv_vm_map(
            g_ram,
            g_dram_base,
            g_dram_size,
            HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC
        ) != HV_SUCCESS
    ) {
        set_err(err_buf, err_cap, "hv_vm_map(DRAM) failed");
        goto fail;
    }
    if (!(g_smp = vphone_smp_create(g_smp_cpus, ap_vcpu_run, vctx))) {
        set_err(err_buf, err_cap, "vphone_smp_create failed");
        goto fail;
    }
    g_pl011 = vphone_pl011_create(VPHONE_SPI_UART0, spi_cb, NULL, g_enable_stdin_rx);
    g_pl061 = vphone_pl061_create(spi_cb, NULL);
    if (g_use_pci) {
        if (g_vsock_sock && g_vsock_sock[0]) unlink(g_vsock_sock);
        if (!(g_pci = vphone_pci_create(g_ram, g_dram_base, g_dram_size, pci_msi_cb, NULL))) {
            set_err(err_buf, err_cap, "vphone_pci_create failed");
            goto fail;
        }
        bool attach_root = g_boot_disk || g_disk_explicit || (g_disk_path && access(g_disk_path, R_OK) == 0);
        if (g_dfu_mode) {
            if (attach_root &&
                vphone_pci_attach_blk_ex(g_pci, VPHONE_PCI_SLOT_BLK, g_disk_path, false, 1U) != 0) {
                set_err(err_buf, err_cap, "vphone_pci_attach_blk(root) failed");
                goto fail;
            }
            if (g_nvram_path && g_nvram_path[0] && access(g_nvram_path, R_OK) == 0) {
                (void)vphone_pci_attach_blk_ex(g_pci, VPHONE_PCI_SLOT_UTIL_BLK, g_nvram_path, false, 2U);
            }
        } else if (attach_root && vphone_pci_attach_blk(g_pci, g_disk_path, false) != 0) {
            set_err(err_buf, err_cap, "vphone_pci_attach_blk failed");
            goto fail;
        }
        vphone_pci_attach_vsock(g_pci, 3ULL, (g_vsock_sock && g_vsock_sock[0]) ? g_vsock_sock : NULL);
        if (g_camera_sock && g_camera_sock[0]) vphone_pci_vsock_add_port(g_pci, 1338U, g_camera_sock);
        if (g_net_fd >= 0) {
            if (vphone_pci_attach_net_fd(g_pci, g_mac, g_net_fd) == 0 && g_close_net_fd) {
                close(g_net_fd);
                g_net_fd = -1;
            }
        } else {
            vphone_pci_attach_net(g_pci, g_mac);
        }
        vphone_pci_attach_rng(g_pci);
        vphone_pci_attach_input_touch(g_pci);
        vphone_pci_attach_input_kbd(g_pci);
        vphone_pci_attach_snd_ex(g_pci, g_headless);
        if (!g_disable_balloon) {
            vphone_pci_attach_balloon(g_pci, g_min_dram_size);
        }
    }
    if (g_use_pg && (!g_dfu_mode || !g_headless)) {
        g_pg = vphone_pg_create_ex(g_ram, g_dram_base, g_dram_size, g_width, g_height, g_ppi, g_scale, spi_cb, NULL);
        if (g_pg && g_pci) {
            (void)vphone_pci_attach_avp_videotoolbox(g_pci, g_pg);
            (void)vphone_pci_attach_avp_scaler(g_pci, g_pg);
        }
    }
    if (g_pci) {
        static const vphone_pci_custom_virtio_ops_t k_usb_pci_ops = {
            .on_queue_notify = usb_pci_on_queue_notify,
            .on_reset = usb_pci_on_reset,
            .on_status_change = usb_pci_on_status_change,
            .cfg_read = usb_pci_cfg_read,
            .cfg_write = usb_pci_cfg_write,
        };
        static const vphone_usb_vq_ops_t k_usb_vq_ops = {
            .pop_vq = usb_vq_pop_cb,
            .push_vq = usb_vq_push_cb,
            .irq_config = usb_vq_irq_cfg_cb,
        };
        static const uint32_t k_usb_cfg_init = 0U;
        vphone_pci_custom_virtio_desc_t usb_desc = {
            .slot = VPHONE_PCI_SLOT_USB,
            .vendor_id = VPHONE_USB_PCI_VENDOR_ID,
            .device_id = VPHONE_USB_PCI_DEVICE_ID,
            .subsystem_vendor_id = VPHONE_USB_PCI_VENDOR_ID,
            .subsystem_id = VPHONE_USB_PCI_SUBSYSTEM_ID,
            .class_code = VPHONE_USB_PCI_CLASS_CODE,
            .revision_id = 1U,
            .num_queues = VPHONE_USB_NUM_QUEUES,
            .device_features = 0ULL,
            .dev_cfg = &k_usb_cfg_init,
            .dev_cfg_len = (uint32_t)sizeof(k_usb_cfg_init),
        };
        g_usb_dev = vphone_pci_attach_custom(g_pci, &usb_desc, &k_usb_pci_ops, NULL);
        if (g_usb_dev) {
            g_usb = vphone_usb_create(g_usb_sock, g_usbmuxd_sock, g_ecid, &k_usb_vq_ops, g_usb_dev);
        }
    } else if (g_dfu_mode) {
        g_usb = vphone_usb_create(g_usb_sock, g_usbmuxd_sock, g_ecid, NULL, NULL);
    }
    if (g_usb) {
        vphone_usb_set_guest_ram(g_usb, g_ram, g_dram_base, g_dram_size);
    }
    if (g_gdb_port >= 0) {
        vphone_gdb_ops_t gops = {
            .halt = gdb_op_halt,
            .release = gdb_op_release,
            .list_cpus = gdb_op_list_cpus,
            .read_regs = gdb_op_read_regs,
            .write_regs = gdb_op_write_regs,
            .read_mem = gdb_op_read_mem,
            .write_mem = gdb_op_write_mem,
            .set_sw_bp = gdb_op_set_sw_bp,
            .clr_sw_bp = gdb_op_clr_sw_bp,
            .clear_all_sw_bps = gdb_op_clear_all_sw_bps,
            .kill_vm = gdb_op_kill_vm,
        };
        g_gdb = vphone_gdb_create(g_gdb_port, &gops, NULL);
        if (!g_gdb) fprintf(stderr, "[VMM] WARN: failed to bind GDB stub on port %d\n", g_gdb_port);
    }
    if (g_sep && (g_dfu_mode || atomic_load(&g_use_sep) == 1)) {
        atomic_store(&g_use_sep, 1);
        if (g_sepos_preboot && !g_dfu_mode) vphone_sep_bootstrap_sepos(g_sep, sep_stage);
        else vphone_sep_start(g_sep);
    }
    *out_entry_pa = entry_pa;
    *out_ba_pa = ba_pa;
    return 0;

fail:
    if (ram_fd >= 0) close(ram_fd);
    vmm_teardown_engine(false);
    return -1;
}

typedef struct {
    vmm_ctx_t *vctx;
    uint64_t entry_pa;
    uint64_t ba_pa;
    bool stop_ui;
    int rc;
} cpu0_worker_arg_t;

static void *cpu0_worker(void *arg) {
    cpu0_worker_arg_t *c0 = (cpu0_worker_arg_t *)arg;
    hv_vcpu_t cpu0 = 0; hv_vcpu_exit_t *cpu0_ex = NULL;
    if (hv_vcpu_create(&cpu0, &cpu0_ex, NULL) != HV_SUCCESS) {
        c0->rc = 1;
        if (c0->stop_ui) vphone_ui_stop();
        return NULL;
    }
    hv_vcpu_set_sys_reg(cpu0, HV_SYS_REG_MPIDR_EL1, 0x80000000ULL);
    hv_ipa_t rbase = 0; hv_gic_get_redistributor_base(cpu0, &rbase);
    vphone_smp_register_cpu0(g_smp, cpu0, rbase);
    hv_vcpu_set_reg(cpu0, HV_REG_PC, c0->entry_pa);
    hv_vcpu_set_reg(cpu0, HV_REG_CPSR, 0x3c5);
    hv_vcpu_set_reg(cpu0, HV_REG_X0, c0->ba_pa);
    ap_vcpu_run(0, cpu0, cpu0_ex, c0->entry_pa, c0->ba_pa, (void *)c0->vctx);
    hv_vcpu_destroy(cpu0);
    c0->rc = 0;
    if (c0->stop_ui) vphone_ui_stop();
    return NULL;
}

/* ==================== Embeddable Session API (vphone_hv_embed.h) ==================== */

static void *session_cpu0_worker(void *arg) {
    vphone_hv_session_t *s = (vphone_hv_session_t *)arg;
    hv_vcpu_t cpu0 = 0; hv_vcpu_exit_t *cpu0_ex = NULL;
    int rc = 0;
    const char *reason = "guest_exit";
    if (hv_vcpu_create(&cpu0, &cpu0_ex, NULL) != HV_SUCCESS) {
        rc = 1;
        reason = "hv_vcpu_create_failed";
    } else {
        hv_vcpu_set_sys_reg(cpu0, HV_SYS_REG_MPIDR_EL1, 0x80000000ULL);
        hv_ipa_t rbase = 0; hv_gic_get_redistributor_base(cpu0, &rbase);
        vphone_smp_register_cpu0(g_smp, cpu0, rbase);
        hv_vcpu_set_reg(cpu0, HV_REG_PC, s->sptm_entry_pa);
        hv_vcpu_set_reg(cpu0, HV_REG_CPSR, 0x3c5);
        hv_vcpu_set_reg(cpu0, HV_REG_X0, s->ba_pa);
        ap_vcpu_run(0, cpu0, cpu0_ex, s->sptm_entry_pa, s->ba_pa, &s->vctx);
        hv_vcpu_destroy(cpu0);
        if (atomic_load_explicit(&g_reboot_requested, memory_order_acquire)) reason = "reboot";
        else if (atomic_load_explicit(&g_clean_exit, memory_order_acquire)) reason = "stopped";
    }
    atomic_store_explicit(&g_wd_fired, 1, memory_order_release);
    vmm_kick_all_ap();
    s->exit_code = rc;
    snprintf(s->exit_reason, sizeof(s->exit_reason), "%s", reason);
    atomic_store_explicit(&s->running, 0, memory_order_release);
    if (s->on_exit && atomic_exchange_explicit(&s->exit_notified, 1, memory_order_acq_rel) == 0) {
        s->on_exit(s->exit_code, s->exit_reason, s->on_exit_ctx);
    }
    return NULL;
}

static void session_load_optional_bmh(const char *fw_dir) {
    char p[1024];
    static const char *const k_hex_files[] = { "boot-manifest-hash.txt", "boot-manifest-hash.hex", NULL };
    for (int fi = 0; k_hex_files[fi] != NULL; fi++) {
        snprintf(p, sizeof(p), "%s/%s", fw_dir, k_hex_files[fi]);
        FILE *f = fopen(p, "rb");
        if (!f) continue;
        char raw[256] = {0};
        size_t n = fread(raw, 1, sizeof(raw) - 1, f);
        fclose(f);
        const char *s = raw;
        while (n > 0 && (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n')) { s++; n--; }
        if (n >= 96) {
            uint8_t tmp[48];
            bool ok = true;
            for (int k = 0; k < 48; k++) {
                unsigned b = 0;
                if (sscanf(s + k * 2, "%2x", &b) != 1) { ok = false; break; }
                tmp[k] = (uint8_t)b;
            }
            if (ok) { memcpy(g_bmh, tmp, 48); return; }
        }
    }
    snprintf(p, sizeof(p), "%s/boot-manifest-hash.bin", fw_dir);
    FILE *f = fopen(p, "rb");
    if (f) {
        uint8_t tmp[48];
        if (fread(tmp, 1, 48, f) == 48) memcpy(g_bmh, tmp, 48);
        fclose(f);
    }
}

static void session_free_owned_strings(vphone_hv_session_t *s) {
    free(s->fw_dir_owned);      s->fw_dir_owned = NULL;
    free(s->disk_path_owned);   s->disk_path_owned = NULL;
    free(s->rom_path_owned);    s->rom_path_owned = NULL;
    free(s->nvram_path_owned);  s->nvram_path_owned = NULL;
    free(s->sep_rom_owned);     s->sep_rom_owned = NULL;
    free(s->sep_storage_owned); s->sep_storage_owned = NULL;
    free(s->vsock_sock_owned);  s->vsock_sock_owned = NULL;
    free(s->camera_sock_owned); s->camera_sock_owned = NULL;
    free(s->usb_sock_owned);    s->usb_sock_owned = NULL;
    free(s->usbmuxd_sock_owned); s->usbmuxd_sock_owned = NULL;
    free(s->cmdline_owned);     s->cmdline_owned = NULL;
}

vphone_hv_session_t *vphone_hv_session_create(const vphone_hv_config_t *cfg, char *err_buf, size_t err_cap) {
    if (!cfg) {
        set_err(err_buf, err_cap, "vphone_hv_config_t is required");
        return NULL;
    }
    if (cfg->dfu_mode) {
        if (!cfg->rom_path || !cfg->rom_path[0]) {
            set_err(err_buf, err_cap, "vphone_hv_config_t.rom_path is required when dfu_mode is true");
            return NULL;
        }
    } else if (!cfg->fw_dir || !cfg->fw_dir[0]) {
        set_err(err_buf, err_cap, "vphone_hv_config_t.fw_dir is required");
        return NULL;
    }
    pthread_mutex_lock(&g_session_lock);
    if (g_active_session != NULL) {
        pthread_mutex_unlock(&g_session_lock);
        set_err(err_buf, err_cap, "a Hypervisor VM session is already active in this process");
        return NULL;
    }
    vphone_hv_session_t *s = calloc(1, sizeof(*s));
    if (!s) {
        pthread_mutex_unlock(&g_session_lock);
        set_err(err_buf, err_cap, "out of memory");
        return NULL;
    }
    g_active_session = s;
    pthread_mutex_unlock(&g_session_lock);

    vmm_reset_globals();
    s->on_exit = cfg->on_exit;
    s->on_exit_ctx = cfg->on_exit_ctx;

    g_dfu_mode = cfg->dfu_mode;
    if (cfg->fw_dir && cfg->fw_dir[0]) {
        s->fw_dir_owned = strdup(cfg->fw_dir);
        g_fw_dir = s->fw_dir_owned;
    } else {
        g_fw_dir = NULL;
    }
    if (cfg->rom_path && cfg->rom_path[0]) {
        s->rom_path_owned = strdup(cfg->rom_path);
        g_rom_path = s->rom_path_owned;
    }
    if (cfg->nvram_path && cfg->nvram_path[0]) {
        s->nvram_path_owned = strdup(cfg->nvram_path);
        g_nvram_path = s->nvram_path_owned;
    }
    if (cfg->disk_path && cfg->disk_path[0]) {
        s->disk_path_owned = strdup(cfg->disk_path);
        g_disk_path = s->disk_path_owned;
        g_disk_explicit = true;
        g_boot_disk = (!cfg->boot_args || !strstr(cfg->boot_args, "rd=md0"));
    } else {
        g_disk_path = NULL;
        g_disk_explicit = false;
        g_boot_disk = false;
    }
    if (cfg->sep_rom_path && cfg->sep_rom_path[0]) {
        s->sep_rom_owned = strdup(cfg->sep_rom_path);
        g_opensep_path = s->sep_rom_owned;
    }
    if (cfg->sep_storage_path && cfg->sep_storage_path[0]) {
        s->sep_storage_owned = strdup(cfg->sep_storage_path);
        g_sep_storage_path = s->sep_storage_owned;
    }
    if (cfg->vsock_control_sock && cfg->vsock_control_sock[0]) {
        s->vsock_sock_owned = strdup(cfg->vsock_control_sock);
        g_vsock_sock = s->vsock_sock_owned;
    } else {
        g_vsock_sock = NULL;
    }
    if (cfg->vsock_camera_sock && cfg->vsock_camera_sock[0]) {
        s->camera_sock_owned = strdup(cfg->vsock_camera_sock);
        g_camera_sock = s->camera_sock_owned;
    }
    if (cfg->usb_sock && cfg->usb_sock[0]) {
        s->usb_sock_owned = strdup(cfg->usb_sock);
        g_usb_sock = s->usb_sock_owned;
    }
    if (cfg->usbmuxd_sock && cfg->usbmuxd_sock[0]) {
        s->usbmuxd_sock_owned = strdup(cfg->usbmuxd_sock);
        g_usbmuxd_sock = s->usbmuxd_sock_owned;
    }
    if (cfg->mac_address && cfg->mac_address[0]) {
        if (!parse_mac(cfg->mac_address, g_mac)) {
            set_err(err_buf, err_cap, "invalid mac_address format");
            goto fail;
        }
    }
    if (cfg->boot_args && cfg->boot_args[0]) {
        char buf[1024];
        const char *base = g_boot_disk
            ? "rd=disk0s1 serial=3 debug=0x14e -v keepsyms=1 aprr_jit=0"
            : "rd=md0 serial=3 debug=0x14e -v keepsyms=1 aprr_jit=0";
        if (strstr(cfg->boot_args, "rd=")) {
            if (strstr(cfg->boot_args, "aprr_jit=")) {
                snprintf(buf, sizeof(buf), "%s", cfg->boot_args);
            } else {
                snprintf(buf, sizeof(buf), "%s aprr_jit=0", cfg->boot_args);
            }
        } else {
            snprintf(buf, sizeof(buf), "%s %s", base, cfg->boot_args);
        }
        s->cmdline_owned = strdup(buf);
        g_cmdline = s->cmdline_owned;
    }
    if (cfg->ecid) g_ecid = cfg->ecid;
    uint32_t cpus = cfg->cpu_count ? cfg->cpu_count : 2U;
    if (cpus > VPHONE_MAX_AP_CPUS) cpus = VPHONE_MAX_AP_CPUS;
    g_smp_cpus = cpus;
    uint64_t mem = cfg->memory_bytes;
    if (mem < (512ULL << 20)) mem = 2048ULL << 20;
    g_dram_size = VPHONE_ALIGN16K(mem);
    g_min_dram_size = (cfg->min_memory_bytes <= g_dram_size) ? cfg->min_memory_bytes : g_dram_size;
    g_width = cfg->screen_width ? cfg->screen_width : 1488U;
    g_height = cfg->screen_height ? cfg->screen_height : 2266U;
    g_ppi = cfg->screen_ppi ? cfg->screen_ppi : 326U;
    g_scale = (cfg->screen_scale >= 1U && cfg->screen_scale <= 4U) ? cfg->screen_scale : 2U;
    g_net_fd = cfg->net_fd;
    g_close_net_fd = false; /* Caller retains ownership of cfg->net_fd */
    g_gdb_port = cfg->gdb_port;
    g_headless = cfg->headless;
    g_enable_stdin_rx = cfg->enable_stdin_rx;
    g_disable_balloon = cfg->disable_balloon;
    g_wd_sec = 0;
    if (g_fw_dir && g_fw_dir[0]) session_load_optional_bmh(g_fw_dir);

    if (vmm_init_engine(&s->vctx, &s->sptm_entry_pa, &s->ba_pa, err_buf, err_cap) != 0) {
        goto fail;
    }
    return s;

fail:
    session_free_owned_strings(s);
    pthread_mutex_lock(&g_session_lock);
    if (g_active_session == s) g_active_session = NULL;
    pthread_mutex_unlock(&g_session_lock);
    free(s);
    return NULL;
}

int vphone_hv_session_start(vphone_hv_session_t *s) {
    if (!s || s->cpu0_started) return -1;
    atomic_store_explicit(&s->running, 1, memory_order_release);
    if (pthread_create(&s->cpu0_th, NULL, session_cpu0_worker, s) != 0) {
        atomic_store_explicit(&s->running, 0, memory_order_release);
        return -1;
    }
    s->cpu0_started = true;
    return 0;
}

void vphone_hv_session_stop(vphone_hv_session_t *s) {
    if (!s) return;
    atomic_store_explicit(&g_clean_exit, 1, memory_order_release);
    atomic_store_explicit(&g_wd_fired, 1, memory_order_release);
    pthread_mutex_lock(&g_pause_lock);
    g_user_paused = false;
    g_gdb_halted = false;
    g_step_req = false;
    vmm_update_pause_flag_locked();
    pthread_mutex_unlock(&g_pause_lock);
    vmm_kick_all_ap();
    if (g_sep) vphone_sep_stop(g_sep);
    if (s->cpu0_started && !s->cpu0_joined) {
        pthread_join(s->cpu0_th, NULL);
        s->cpu0_joined = true;
    }
    atomic_store_explicit(&s->running, 0, memory_order_release);
}

void vphone_hv_session_destroy(vphone_hv_session_t *s) {
    if (!s) return;
    vphone_hv_session_stop(s);
    vmm_teardown_engine(false);
    session_free_owned_strings(s);
    pthread_mutex_lock(&g_session_lock);
    if (g_active_session == s) g_active_session = NULL;
    pthread_mutex_unlock(&g_session_lock);
    free(s);
}

bool vphone_hv_session_is_running(vphone_hv_session_t *s) {
    return s && atomic_load_explicit(&s->running, memory_order_acquire) != 0;
}

int vphone_hv_session_pause(vphone_hv_session_t *s) {
    if (!s) return -1;
    pthread_mutex_lock(&g_pause_lock);
    g_user_paused = true;
    vmm_update_pause_flag_locked();
    pthread_mutex_unlock(&g_pause_lock);
    vmm_wait_all_active_parked();
    if (g_sep) (void)vphone_sep_pause(g_sep);
    return 0;
}

int vphone_hv_session_resume(vphone_hv_session_t *s) {
    if (!s) return -1;
    if (g_sep) (void)vphone_sep_resume(g_sep);
    pthread_mutex_lock(&g_pause_lock);
    g_user_paused = false;
    vmm_update_pause_flag_locked();
    pthread_mutex_unlock(&g_pause_lock);
    return 0;
}

bool vphone_hv_session_is_paused(vphone_hv_session_t *s) {
    if (!s) return false;
    pthread_mutex_lock(&g_pause_lock);
    bool p = g_user_paused;
    pthread_mutex_unlock(&g_pause_lock);
    return p;
}

int vphone_hv_session_set_net_link(vphone_hv_session_t *s, bool up) {
    return (s && g_pci) ? vphone_pci_net_set_link(g_pci, up) : -1;
}

bool vphone_hv_session_get_net_link(vphone_hv_session_t *s) {
    return (s && g_pci) ? vphone_pci_net_get_link(g_pci) : false;
}

void vphone_hv_session_balloon_query(vphone_hv_session_t *s, uint64_t *out_current_mb,
                                     uint64_t *out_target_mb, uint64_t *out_min_mb,
                                     uint64_t *out_inflated_pages, uint64_t *out_reclaimed_16k,
                                     bool *out_auto) {
    if (s && g_pci) {
        vphone_pci_balloon_query(g_pci, out_current_mb, out_target_mb, out_min_mb,
                                 out_inflated_pages, out_reclaimed_16k, out_auto);
    } else {
        if (out_current_mb)     *out_current_mb     = 0ULL;
        if (out_target_mb)      *out_target_mb      = 0ULL;
        if (out_min_mb)         *out_min_mb         = 0ULL;
        if (out_inflated_pages) *out_inflated_pages = 0ULL;
        if (out_reclaimed_16k)  *out_reclaimed_16k  = 0ULL;
        if (out_auto)           *out_auto           = false;
    }
}

int vphone_hv_session_balloon_configure(vphone_hv_session_t *s, int64_t target_mb,
                                        int64_t min_mb, int auto_mode) {
    return (s && g_pci) ? vphone_pci_balloon_configure(g_pci, target_mb, min_mb, auto_mode) : -1;
}

int vphone_hv_session_get_gdb_port(vphone_hv_session_t *s) {
    return (s && g_gdb) ? vphone_gdb_get_port(g_gdb) : -1;
}

bool vphone_hv_session_get_ram_view(vphone_hv_session_t *s, uint64_t *out_dram_base,
                                    const void **out_ram_ptr, uint64_t *out_ram_size) {
    if (!s || !g_ram || g_dram_size == 0ULL) return false;
    if (out_dram_base) *out_dram_base = g_dram_base;
    if (out_ram_ptr)   *out_ram_ptr   = g_ram;
    if (out_ram_size)  *out_ram_size  = g_dram_size;
    return true;
}

void vphone_hv_session_set_metal_layer(vphone_hv_session_t *s, void *ca_metal_layer_or_null) {
    if (s && g_pg) vphone_pg_set_metal_layer(g_pg, ca_metal_layer_or_null);
}

void vphone_hv_session_set_ui_visible(vphone_hv_session_t *s, bool visible) {
    if (s && g_pg) vphone_pg_set_ui_visible(g_pg, visible);
}

void vphone_hv_session_present_existing_frame(vphone_hv_session_t *s) {
    if (s && g_pg) vphone_pg_present_existing_frame(g_pg);
}

CGImageRef vphone_hv_session_copy_cgimage(vphone_hv_session_t *s) {
    return (s && g_pg) ? vphone_pg_copy_cgimage(g_pg) : NULL;
}

void vphone_hv_session_get_display_size(vphone_hv_session_t *s, uint32_t *out_w, uint32_t *out_h) {
    if (s && g_pg) {
        vphone_pg_get_display_size(g_pg, out_w, out_h);
    } else {
        if (out_w) *out_w = g_width;
        if (out_h) *out_h = g_height;
    }
}

uint64_t vphone_hv_session_get_frame_count(vphone_hv_session_t *s) {
    return (s && g_pg) ? vphone_pg_frame_count(g_pg) : 0ULL;
}

void vphone_hv_session_send_touch(vphone_hv_session_t *s, uint16_t abs_x, uint16_t abs_y, bool down) {
    if (s && g_pci) vphone_pci_input_touch(g_pci, abs_x, abs_y, down);
}

void vphone_hv_session_send_key(vphone_hv_session_t *s, uint16_t evdev_code, bool down) {
    if (s && g_pci) vphone_pci_input_key(g_pci, evdev_code, down);
}

/* ==================== Standalone CLI Entry (vphone_hv_cli_main) ==================== */

static void print_usage(const char *prog) {
    printf("Usage: %s [options]\n"
           "  --fw-dir <dir>              Firmware directory (default: fw)\n"
           "  --dfu                       Boot OpenAVB ROM in DFU mode with dynamic iBEC -> SPTM handoff\n"
           "  --rom <path>                OpenAVB boot ROM image path (required with --dfu)\n"
           "  --nvram <path>              Optional NVRAM storage path (SimpleVirtioBlock 0x30010000)\n"
           "  --smp <1..%u>                Number of AP vCPUs (default: 2)\n"
           "  --dram-mb <MB>              Guest DRAM in MiB, >=512 (default: 2048)\n"
           "  --min-dram-mb <MB>          VirtIO balloon elastic floor in MiB (default: 0=off)\n"
           "  --boot-disk                 Boot directly from VirtIO-blk (rd=disk0s1)\n"
           "  --disk <path>               VirtIO-blk image (default: virtio_apfs_root.img)\n"
           "  --cmdline <str>             Override Darwin boot-args\n"
           "  --boot-manifest-hash <hex>  96-hex-char /chosen/boot-manifest-hash\n"
           "  --sepos-preboot             Boot real Apple SEPOS in TZ0 (relocates AP GIC)\n"
           "  --no-sep | --sep-early | --sep-lazy   OpenSEP startup mode (default: lazy)\n"
           "  --no-pci | --no-pg          Disable VirtIO-PCI or ParavirtualizedGraphics\n"
           "  --no-balloon                Disable VirtIO memory balloon device\n"
           "  --headless                  Run without an interactive GUI window\n"
           "  --stdin-rx                  Enable PL011 UART stdin reader\n"
           "  --gdb-port <port>           Enable loopback GDB RSP stub (0=ephemeral, >0=fixed)\n"
           "  --width <W> --height <H>    PGDisplay dimensions (default: 1488x2266)\n"
           "  --png <path>                Export rendered PGDisplay frame to PNG on exit\n"
           "  --vsock-sock <path>         Host Unix socket bridged to guest CID 3:1339 (default: /tmp/vphone_vsock.sock)\n"
           "  --camera-sock <path>        Optional host Unix socket bridged to guest CID 3:1338\n"
           "  --usb-sock <path>           Optional AF_UNIX socket for VirtualUSB DFU/Recovery RPC\n"
           "  --usbmuxd-sock <path>       Optional AF_UNIX socket for user-space usbmuxd\n"
           "  --mac <xx:xx:xx:xx:xx:xx>   VirtIO-net MAC address (default: 52:54:00:12:34:56)\n"
           "  --net-fd <fd>               Inherited SOCK_DGRAM fd for VirtIO-net userspace bridge\n"
           "  --ecid <uint64>             Override /chosen/unique-chip-id\n"
           "  --sep-storage <path>        Override SEPStorage path (default: <fw-dir>/sep_storage.bin)\n"
           "  --opensep, --sep-rom <path> Override OpenSEP.bin path (default: <fw-dir>/OpenSEP.bin)\n"
           "  --config <path>             Machine config.plist path tag (for vphone-cli process tracking)\n"
           "  --wd <sec>                  Bounded watchdog seconds, 0 disables (default: 14)\n"
           "  -v, --verbose               Verbose VMM exit diagnostics\n"
           "  -h, --help                  Show this help\n", prog, VPHONE_MAX_AP_CPUS);
}

int vphone_hv_cli_main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
    signal(SIGINT, on_sig); signal(SIGTERM, on_sig); signal(SIGPIPE, SIG_IGN);
    vmm_reset_globals();
    g_close_net_fd = true;

    for (int i = 1; i < argc; i++) {
        const char *a = argv[i], *v = (i + 1 < argc) ? argv[i + 1] : NULL;
        if (!strcmp(a, "-h") || !strcmp(a, "--help")) { print_usage(argv[0]); return 0; }
        else if (!strcmp(a, "--dfu")) g_dfu_mode = true;
        else if (!strcmp(a, "--boot-disk")) g_boot_disk = true;
        else if (!strcmp(a, "--sepos-preboot")) { g_sepos_preboot = true; if (atomic_load(&g_use_sep) == 3) atomic_store(&g_use_sep, 1); }
        else if (!strcmp(a, "--no-sep")) atomic_store(&g_use_sep, 0);
        else if (!strcmp(a, "--sep-early")) atomic_store(&g_use_sep, 1);
        else if (!strcmp(a, "--sep-lazy")) atomic_store(&g_use_sep, 3);
        else if (!strcmp(a, "--no-pci")) g_use_pci = false;
        else if (!strcmp(a, "--no-pg")) g_use_pg = false;
        else if (!strcmp(a, "--no-balloon")) g_disable_balloon = true;
        else if (!strcmp(a, "--headless")) g_headless = true;
        else if (!strcmp(a, "--stdin-rx")) g_enable_stdin_rx = true;
        else if (!strcmp(a, "-v") || !strcmp(a, "--verbose")) g_verbose = true;
        else if (!v) continue;
        else if (!strcmp(a, "--fw-dir")) g_fw_dir = argv[++i];
        else if (!strcmp(a, "--rom")) g_rom_path = argv[++i];
        else if (!strcmp(a, "--nvram")) g_nvram_path = argv[++i];
        else if (!strcmp(a, "--cmdline")) g_cmdline = argv[++i];
        else if (!strcmp(a, "--png")) g_png_path = argv[++i];
        else if (!strcmp(a, "--disk")) { g_disk_path = argv[++i]; g_disk_explicit = true; }
        else if (!strcmp(a, "--vsock-sock")) g_vsock_sock = argv[++i];
        else if (!strcmp(a, "--camera-sock")) g_camera_sock = argv[++i];
        else if (!strcmp(a, "--usb-sock")) g_usb_sock = argv[++i];
        else if (!strcmp(a, "--usbmuxd-sock")) g_usbmuxd_sock = argv[++i];
        else if (!strcmp(a, "--mac")) { if (!parse_mac(argv[++i], g_mac)) return 1; }
        else if (!strcmp(a, "--net-fd")) g_net_fd = atoi(argv[++i]);
        else if (!strcmp(a, "--gdb-port")) g_gdb_port = atoi(argv[++i]);
        else if (!strcmp(a, "--ecid")) g_ecid = strtoull(argv[++i], NULL, 0);
        else if (!strcmp(a, "--sep-storage")) g_sep_storage_path = argv[++i];
        else if (!strcmp(a, "--opensep") || !strcmp(a, "--sep-rom")) g_opensep_path = argv[++i];
        else if (!strcmp(a, "--config")) { g_config_path = argv[++i]; (void)g_config_path; }
        else if (!strcmp(a, "--wd")) g_wd_sec = atoi(argv[++i]);
        else if (!strcmp(a, "--width")) g_width = (uint32_t)atoi(argv[++i]);
        else if (!strcmp(a, "--height")) g_height = (uint32_t)atoi(argv[++i]);
        else if (!strcmp(a, "--scale")) { int sc = atoi(argv[++i]); if (sc >= 1 && sc <= 4) g_scale = (uint32_t)sc; }
        else if (!strcmp(a, "--dram-mb")) { uint64_t mb = strtoull(argv[++i], NULL, 0); if (mb >= 512) g_dram_size = mb << 20; }
        else if (!strcmp(a, "--min-dram-mb")) { uint64_t mb = strtoull(argv[++i], NULL, 0); g_min_dram_size = mb << 20; }
        else if (!strcmp(a, "--smp")) { int n = atoi(argv[++i]); g_smp_cpus = (uint32_t)(n < 1 ? 1 : n > (int)VPHONE_MAX_AP_CPUS ? (int)VPHONE_MAX_AP_CPUS : n); }
        else if (!strcmp(a, "--boot-manifest-hash") && strlen(v) == 96) {
            for (int k = 0; k < 48; k++) { unsigned b = 0; if (sscanf(v + k * 2, "%2x", &b) != 1) return 1; g_bmh[k] = (uint8_t)b; }
            i++;
        } else if (!strcmp(a, "--boot-manifest-hash")) return 1;
    }

    int orig_net_fd = g_net_fd;
    vmm_ctx_t vctx;
    uint64_t sptm_entry_pa = 0, ba_pa = 0;
    char err_buf[256] = {0};
    if (vmm_init_engine(&vctx, &sptm_entry_pa, &ba_pa, err_buf, sizeof(err_buf)) != 0) {
        if (err_buf[0]) fprintf(stderr, "[VMM] Init failed: %s\n", err_buf);
        return 1;
    }

    bool run_gui = !g_headless && g_use_pg && g_pg != NULL && g_wd_sec == 0 && g_png_path == NULL;
    printf("[VMM] smp=%u dram=%lluMB entry=0x%llx ec0=0x%llx sign=0x%llx ret=0x%llx wd=%ds gui=%d net_fd=%d gdb_port=%d hw_regs=dbg45:%d,csv2_2:%d,amair:%d,afsr0:%d,mdccint:%d\n",
           g_smp_cpus, g_dram_size >> 20, sptm_entry_pa, vctx.hooks.el0_ec0_hook_va, vctx.hooks.ml_sign_state_va, vctx.hooks.el0_ec0_ret_va, g_wd_sec, run_gui ? 1 : 0, orig_net_fd,
           g_gdb ? vphone_gdb_get_port(g_gdb) : -1,
           g_has_dbg45 ? 1 : 0, g_has_csv2_2 ? 1 : 0, g_has_amair ? 1 : 0, g_has_afsr0 ? 1 : 0, g_has_mdccint ? 1 : 0);

    pthread_t wd_th; pthread_create(&wd_th, NULL, watchdog, NULL);
    cpu0_worker_arg_t c0 = { .vctx = &vctx, .entry_pa = sptm_entry_pa, .ba_pa = ba_pa, .stop_ui = run_gui, .rc = 0 };
    if (run_gui) {
        pthread_t c0_th;
        if (pthread_create(&c0_th, NULL, cpu0_worker, &c0) != 0) {
            atomic_store(&g_clean_exit, 1); atomic_store(&g_wd_fired, 1);
            pthread_join(wd_th, NULL);
            vmm_teardown_engine(false);
            return 1;
        }
        vphone_ui_run_window(g_pg, "vphone-hv", ui_touch_cb, ui_key_cb, ui_btn_cb, ui_close_cb, NULL);
        atomic_store(&g_clean_exit, 1); atomic_store(&g_wd_fired, 1);
        pthread_mutex_lock(&g_pause_lock); pthread_cond_broadcast(&g_pause_cv); pthread_mutex_unlock(&g_pause_lock);
        vmm_kick_all_ap();
        pthread_join(c0_th, NULL);
    } else {
        cpu0_worker(&c0);
        atomic_store(&g_clean_exit, 1); atomic_store(&g_wd_fired, 1);
        pthread_mutex_lock(&g_pause_lock); pthread_cond_broadcast(&g_pause_cv); pthread_mutex_unlock(&g_pause_lock);
        vmm_kick_all_ap();
    }
    pthread_join(wd_th, NULL);
    vmm_teardown_engine(true);
    return c0.rc;
}
