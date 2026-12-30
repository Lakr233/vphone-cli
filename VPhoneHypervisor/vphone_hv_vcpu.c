#define _DARWIN_C_SOURCE
#include "vphone_hv_main_internal.h"
#include "vphone_hv_snap.h"
#include "vphone_hv_blkio.h"
#include "vphone_hv_ui.h"
#include <errno.h>
#include <fcntl.h>
#include <os/object.h>
#include <sys/stat.h>
#include <sys/sysctl.h>

#include <libkern/OSCacheControl.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

static atomic_int g_ap_parked[VPHONE_MAX_AP_CPUS];
static atomic_int g_ap_in_remap_trap[VPHONE_MAX_AP_CPUS];
static atomic_int g_pause_requested;
static pthread_mutex_t g_pause_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_pause_cv = PTHREAD_COND_INITIALIZER;
static bool g_user_paused, g_gdb_halted, g_step_req;
static uint32_t g_step_cpu, g_remap_pause_depth;

static atomic_uint_fast64_t g_irq_gen = 0;
static atomic_int g_wfi_waiters = 0;
static uint32_t g_wfi_active_cpus = 0;
static uint32_t g_wfi_deep_waiters = 0;
static pthread_mutex_t g_wfi_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_wfi_cv = PTHREAD_COND_INITIALIZER;
static mach_timebase_info_data_t g_tb_info;
static pthread_once_t g_tb_once = PTHREAD_ONCE_INIT;

typedef struct { bool used; uint64_t pa; uint32_t orig_insn; } sw_bp_t;
static sw_bp_t g_sw_bps[MAX_SW_BPS];
static pthread_mutex_t g_bp_lock = PTHREAD_MUTEX_INITIALIZER;

static void init_timebase_once(void) {
    if (mach_timebase_info(&g_tb_info) != KERN_SUCCESS || g_tb_info.denom == 0U) {
        g_tb_info.numer = 125U;
        g_tb_info.denom = 3U;
    }
}

static inline uint64_t ticks_to_ns_capped(uint64_t ticks, uint64_t cap_ns) {
    pthread_once(&g_tb_once, init_timebase_once);
    if (ticks > 0x0000ffffffffffffULL) return cap_ns;
    uint64_t ns = (ticks * (uint64_t)g_tb_info.numer) / (uint64_t)g_tb_info.denom;
    return (ns < cap_ns) ? ns : cap_ns;
}

void vphone_hv_vcpu_notify_irq(void) {
    atomic_fetch_add_explicit(&g_irq_gen, 1ULL, memory_order_seq_cst);
    if (atomic_load_explicit(&g_wfi_waiters, memory_order_seq_cst) <= 0) return;
    pthread_mutex_lock(&g_wfi_lock);
    pthread_cond_broadcast(&g_wfi_cv);
    pthread_mutex_unlock(&g_wfi_lock);
}

static bool vphone_hv_vcpu_has_pending_irq(hv_vcpu_t vcpu) {
    uint64_t cntv_ctl = 0ULL, cntp_ctl = 0ULL, pend = 0ULL, en = 0ULL;
    if (hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_CNTV_CTL_EL0, &cntv_ctl) == HV_SUCCESS &&
        (cntv_ctl & 7ULL) == 5ULL)
        return true;
    if (hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_CNTP_CTL_EL0, &cntp_ctl) == HV_SUCCESS &&
        (cntp_ctl & 7ULL) == 5ULL)
        return true;
    if (hv_gic_get_redistributor_reg(vcpu, HV_GIC_REDISTRIBUTOR_REG_GICR_ISPENDR0, &pend) == HV_SUCCESS &&
        pend != 0ULL &&
        hv_gic_get_redistributor_reg(vcpu, HV_GIC_REDISTRIBUTOR_REG_GICR_ISENABLER0, &en) == HV_SUCCESS &&
        (pend & en) != 0ULL)
        return true;
    for (uint32_t i = 1U; i <= 3U; i++) {
        hv_gic_distributor_reg_t preg = (hv_gic_distributor_reg_t)(HV_GIC_DISTRIBUTOR_REG_GICD_ISPENDR0 + i * 4U);
        hv_gic_distributor_reg_t ereg = (hv_gic_distributor_reg_t)(HV_GIC_DISTRIBUTOR_REG_GICD_ISENABLER0 + i * 4U);
        pend = 0ULL; en = 0ULL;
        if (hv_gic_get_distributor_reg(preg, &pend) == HV_SUCCESS && pend != 0ULL &&
            hv_gic_get_distributor_reg(ereg, &en) == HV_SUCCESS && (pend & en) != 0ULL)
            return true;
    }
    return false;
}

static uint64_t vcpu_compute_wfi_deadline_ns(hv_vcpu_t vcpu, uint64_t vtimer_off, uint64_t syn) {
    const uint64_t k_max_idle_ns = 50000000ULL; /* 50 ms safety ceiling */
    uint64_t wait_ns = k_max_idle_ns;
    uint64_t host_mat = mach_absolute_time();
    uint64_t now_cnt = (host_mat >= vtimer_off) ? (host_mat - vtimer_off) : 0ULL;

    uint64_t cntv_ctl = 0ULL;
    if (hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_CNTV_CTL_EL0, &cntv_ctl) == HV_SUCCESS &&
        (cntv_ctl & 3ULL) == 1ULL) {
        if ((cntv_ctl & 4ULL) != 0ULL) return 0ULL;
        uint64_t cntv_cval = 0ULL;
        if (hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_CNTV_CVAL_EL0, &cntv_cval) == HV_SUCCESS) {
            if (cntv_cval <= now_cnt) return 0ULL;
            wait_ns = ticks_to_ns_capped(cntv_cval - now_cnt, wait_ns);
        }
    }

    uint64_t cntp_ctl = 0ULL;
    if (hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_CNTP_CTL_EL0, &cntp_ctl) == HV_SUCCESS &&
        (cntp_ctl & 3ULL) == 1ULL) {
        if ((cntp_ctl & 4ULL) != 0ULL) return 0ULL;
        uint64_t cntp_cval = 0ULL;
        if (hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_CNTP_CVAL_EL0, &cntp_cval) == HV_SUCCESS) {
            if (cntp_cval <= now_cnt) return 0ULL;
            wait_ns = ticks_to_ns_capped(cntp_cval - now_cnt, wait_ns);
        }
    }

    if ((syn & 3ULL) == 2ULL) {
        uint32_t rt = (uint32_t)((syn >> 5) & 0x1fULL);
        uint64_t wfit_cval = vphone_hv_get_gpr((int)rt);
        if (wfit_cval <= now_cnt) return 0ULL;
        wait_ns = ticks_to_ns_capped(wfit_cval - now_cnt, wait_ns);
    }

    return wait_ns;
}

static void vphone_hv_vcpu_wait_for_irq(hv_vcpu_t vcpu, uint64_t pre_irq_gen,
                                        uint64_t total_budget_ns, uint32_t *wfi_streak) {
    static const uint64_t k_peer_backoff_ns[4] = {
        50000ULL, 200000ULL, 500000ULL, 1500000ULL
    };
    if (vphone_hv_vcpu_has_pending_irq(vcpu)) {
        *wfi_streak = 0U;
        return;
    }
    uint64_t start_host_cnt = mach_absolute_time();

    pthread_mutex_lock(&g_wfi_lock);
    atomic_fetch_add_explicit(&g_wfi_waiters, 1, memory_order_seq_cst);
    atomic_thread_fence(memory_order_seq_cst);

    bool woke_for_event = false;
    for (;;) {
        if (atomic_load_explicit(&g_pause_requested, memory_order_acquire) ||
            atomic_load_explicit(&vphone_hv_g_wd_fired, memory_order_acquire) ||
            atomic_load_explicit(&vphone_hv_g_clean_exit, memory_order_acquire) ||
            atomic_load_explicit(&g_irq_gen, memory_order_seq_cst) != pre_irq_gen) {
            woke_for_event = true;
            break;
        }

        uint64_t elapsed_ns = ticks_to_ns_capped(
            mach_absolute_time() - start_host_cnt,
            total_budget_ns
        );
        if (elapsed_ns >= total_budget_ns) break;
        uint64_t rem_ns = total_budget_ns - elapsed_ns;

        int cur_waiters = atomic_load_explicit(&g_wfi_waiters, memory_order_relaxed);
        bool all_parked = (g_wfi_active_cpus > 0U && (uint32_t)cur_waiters >= g_wfi_active_cpus);
        uint64_t step_ns = rem_ns;
        if (!all_parked) {
            uint64_t cap_ns = k_peer_backoff_ns[*wfi_streak < 3U ? *wfi_streak : 3U];
            if (step_ns > cap_ns) step_ns = cap_ns;
        }

        bool is_deep = (step_ns > k_peer_backoff_ns[3]);
        if (is_deep) g_wfi_deep_waiters++;

        struct timespec rel = {
            .tv_sec = (time_t)(step_ns / 1000000000ULL),
            .tv_nsec = (long)(step_ns % 1000000000ULL),
        };
        int rc = pthread_cond_timedwait_relative_np(&g_wfi_cv, &g_wfi_lock, &rel);
        if (is_deep && g_wfi_deep_waiters > 0U) g_wfi_deep_waiters--;

        if (rc == 0) {
            *wfi_streak = 0U;
            if (atomic_load_explicit(&g_irq_gen, memory_order_seq_cst) != pre_irq_gen ||
                atomic_load_explicit(&g_pause_requested, memory_order_acquire) ||
                atomic_load_explicit(&vphone_hv_g_wd_fired, memory_order_acquire) ||
                atomic_load_explicit(&vphone_hv_g_clean_exit, memory_order_acquire)) {
                woke_for_event = true;
                break;
            }
            /* Check GIC pending state without holding g_wfi_lock so waking vCPUs do not serialize. */
            pthread_mutex_unlock(&g_wfi_lock);
            bool has_irq = vphone_hv_vcpu_has_pending_irq(vcpu);
            pthread_mutex_lock(&g_wfi_lock);
            if (has_irq) {
                woke_for_event = true;
                break;
            }
            continue;
        }

        int post_waiters = atomic_load_explicit(&g_wfi_waiters, memory_order_relaxed);
        bool post_all_parked = (g_wfi_active_cpus > 0U && (uint32_t)post_waiters >= g_wfi_active_cpus);
        if (!post_all_parked) {
            if (*wfi_streak < 3U) (*wfi_streak)++;
            break;
        }
        pthread_mutex_unlock(&g_wfi_lock);
        bool has_irq = vphone_hv_vcpu_has_pending_irq(vcpu);
        pthread_mutex_lock(&g_wfi_lock);
        if (has_irq) {
            woke_for_event = true;
            break;
        }
    }

    atomic_fetch_sub_explicit(&g_wfi_waiters, 1, memory_order_seq_cst);
    if (g_wfi_deep_waiters > 0U &&
        !atomic_load_explicit(&vphone_hv_g_wd_fired, memory_order_relaxed) &&
        !atomic_load_explicit(&vphone_hv_g_clean_exit, memory_order_relaxed)) {
        /* Wake deep-sleeping peers so they downgrade to SGI-responsive backoff
         * while this vCPU executes guest instructions. */
        pthread_cond_broadcast(&g_wfi_cv);
    }
    pthread_mutex_unlock(&g_wfi_lock);

    if (woke_for_event || atomic_load_explicit(&g_irq_gen, memory_order_acquire) != pre_irq_gen) {
        *wfi_streak = 0U;
    }
}

void vphone_hv_kick_all_ap(void) {
    vphone_hv_vcpu_notify_irq();
    if (vphone_hv_g_smp) vphone_smp_kick_all(vphone_hv_g_smp);
    hv_vcpu_t list[VPHONE_MAX_AP_CPUS];
    uint32_t n = 0;
    for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) {
        if (atomic_load_explicit(&vphone_hv_g_ap_active[c], memory_order_acquire)) list[n++] = vphone_hv_g_ap_vcpus[c];
    }
    if (n) hv_vcpus_exit(list, n);
}

static void vcpu_capture_regs(vphone_hv_ap_cpu_t *cpu) {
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
    uint64_t elr = 0, esr = 0, far = 0, tcr = 0, spsr = 0;
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_TTBR0_EL1, &ttbr0);
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_TTBR1_EL1, &ttbr1);
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_VBAR_EL1, &vbar);
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_TPIDR_EL1, &tpidr);
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_SCTLR_EL1, &sctlr);
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_ELR_EL1, &elr);
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_ESR_EL1, &esr);
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_FAR_EL1, &far);
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_TCR_EL1, &tcr);
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_SPSR_EL1, &spsr);
    r.ttbr0_el1 = cpu->gxf.guest_ttbr0_el1 ? cpu->gxf.guest_ttbr0_el1 : ttbr0;
    r.hw_ttbr0_el1 = ttbr0;
    r.ttbr1_el1 = ttbr1;
    uint64_t nvbar = cpu->gxf.normal_vbar_el1 ? cpu->gxf.normal_vbar_el1
        : atomic_load_explicit(&vphone_hv_g_fast_nopac_normal_vbar, memory_order_acquire);
    bool on_nopac_vbar = vphone_hv_g_active_vctx && vphone_hv_g_active_vctx->nopac_vbar_pa &&
        (vbar == vphone_hv_g_active_vctx->nopac_vbar_va ||
         ((sctlr & 1ULL) && vbar != nvbar &&
          vphone_hv_va_to_pa(ttbr1, vbar) == vphone_hv_g_active_vctx->nopac_vbar_pa));
    if (cpu->gxf.guarded && cpu->gxf.el1_saved[1]) r.vbar_el1 = cpu->gxf.el1_saved[1];
    else if ((cpu->gxf.hw_pac_off || on_nopac_vbar) && nvbar) r.vbar_el1 = nvbar;
    else r.vbar_el1 = vbar;
    r.tpidr_el1 = tpidr;
    r.sctlr_el1 = sctlr;
    r.elr_el1 = cpu->gxf.guarded ? cpu->gxf.el1_saved[2] : elr;
    r.esr_el1 = cpu->gxf.guarded ? cpu->gxf.el1_saved[4] : esr;
    r.far_el1 = cpu->gxf.guarded ? cpu->gxf.el1_saved[5] : far;
    r.tcr_el1 = tcr;
    r.spsr_el1 = cpu->gxf.guarded ? cpu->gxf.el1_saved[3] : spsr;
    r.valid = true;

    pthread_mutex_lock(&g_pause_lock);
    cpu->gdb_regs = r;
    pthread_mutex_unlock(&g_pause_lock);
}

static void vcpu_apply_regs_locked(vphone_hv_ap_cpu_t *cpu) {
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

/* ---------- AP Snapshot State ---------- */
typedef struct {
    uint64_t magic;
    uint32_t version;
    uint32_t hdr_size;
    uint32_t vctx_size;
    uint32_t vcpu_size;
    char     host_os_build[32];
    uint32_t host_hw_regs;
    uint32_t num_cpus;
    uint32_t use_sep;
    uint32_t ac_power_only;
    uint32_t gic_size;
    uint32_t pl011_size;
    uint32_t pl061_size;
    uint64_t dram_size;
    uint32_t width, height, ppi, scale;
    vphone_hv_vmm_ctx_t vctx;
    uint32_t s3_desc_cnt;
    uint32_t s3_descs[MAX_S3_DESCS];
    vphone_hv_gxf_state_t gxf[VPHONE_MAX_AP_CPUS];
    uint32_t pending_op[VPHONE_MAX_AP_CPUS];
    uint64_t pending_x0[VPHONE_MAX_AP_CPUS];
    uint64_t pending_x1[VPHONE_MAX_AP_CPUS];
    uint64_t pending_x2[VPHONE_MAX_AP_CPUS];
    uint64_t pending_x16[VPHONE_MAX_AP_CPUS];
    uint8_t is_nested_pmap[ROOT_EPOCH_SZ];
    int32_t sep_ie_pulsed;
    int32_t vbar_hook_cnt;
    uint32_t vbar_bytes;
    uint8_t vbar_buf[1024];
    uint32_t aes_bytes;
    uint8_t aes_buf[256];
    vphone_hv_vcpu_arch_snap_t vcpus[VPHONE_MAX_AP_CPUS];
    uint32_t trap_ext_size;
    uint32_t shadow_l2_size;
    uint32_t mmio_ext_size;
    uint32_t power_size;
    uint32_t sv_buf_size;
    uint32_t bmeas_buf_size;
    uint64_t disk_size;
    uint64_t nvram_size;
    uint64_t sep_storage_size;
    uint64_t pg_size;
    uint64_t iosfc_size;
    uint64_t pci_size;
    uint64_t sep_size;
    uint32_t snap_flags;       /* bit 0: external RAM (no ram.base); bit 1: external disk (no disk.img) */
    uint32_t snap_reserved[3]; /* explicit zero tail padding (16-byte aligned struct, no implicit padding) */
} ap_snap_hdr_t;
_Static_assert(offsetof(ap_snap_hdr_t, snap_reserved) + sizeof(((ap_snap_hdr_t *)0)->snap_reserved) == sizeof(ap_snap_hdr_t),
               "ap_snap_hdr_t must have no implicit tail padding");

#define VPHONE_SNAP_FLAG_EXTERNAL_RAM  (1U << 0)
#define VPHONE_SNAP_FLAG_EXTERNAL_DISK (1U << 1)

static ap_snap_hdr_t *g_snap_loaded = NULL;
static void *g_snap_gic_buf = NULL;
static size_t g_snap_gic_size = 0;
static pthread_mutex_t g_snap_bar_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_snap_bar_cv = PTHREAD_COND_INITIALIZER;
static uint32_t g_snap_bar_arrived = 0;
static uint32_t g_snap_vcpus_ready = 0;
static bool g_snap_gic_ready = false;
static bool g_snap_go = false;
static uint64_t g_snap_vtimer_off = 0;
static atomic_int g_snap_cap_req[VPHONE_MAX_AP_CPUS];
static atomic_int g_snap_cap_done[VPHONE_MAX_AP_CPUS];
static vphone_hv_vcpu_arch_snap_t g_snap_cap_buf[VPHONE_MAX_AP_CPUS];

void vphone_hv_snap_capture_vcpu_arch(hv_vcpu_t v, vphone_hv_vcpu_arch_snap_t *out) {
    memset(out, 0, sizeof(*out));
    out->active = 1U;
    for (uint32_t r = 0; r < 31U; r++)
        (void)hv_vcpu_get_reg(v, (hv_reg_t)(HV_REG_X0 + r), &out->gprs[r]);
    (void)hv_vcpu_get_reg(v, HV_REG_PC, &out->pc);
    (void)hv_vcpu_get_reg(v, HV_REG_CPSR, &out->cpsr);
    (void)hv_vcpu_get_reg(v, HV_REG_FPCR, &out->fpcr);
    (void)hv_vcpu_get_reg(v, HV_REG_FPSR, &out->fpsr);
    for (uint32_t q = 0; q < 32U; q++)
        (void)hv_vcpu_get_simd_fp_reg(v, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + q), &out->simd[q]);
    for (uint32_t i = 0; i < VPHONE_SNAP_SYSREG_COUNT; i++) {
        if (hv_vcpu_get_sys_reg(v, k_vphone_snap_sysregs[i], &out->sysregs[i]) == HV_SUCCESS)
            out->sysreg_valid[i] = 1U;
    }
    for (uint32_t i = 0; i < VPHONE_SNAP_ICCREG_COUNT; i++) {
        if (hv_gic_get_icc_reg(v, k_vphone_snap_iccregs[i], &out->icc_regs[i]) == HV_SUCCESS)
            out->icc_valid[i] = 1U;
    }
    if (__builtin_available(macOS 15.2, *)) {
        if ((vphone_hv_g_has_csv2_2 || vphone_hv_g_has_scxtnum0) &&
            hv_vcpu_get_sys_reg(v, HV_SYS_REG_SCXTNUM_EL0, &out->scxtnum_el0) == HV_SUCCESS)
            out->scxtnum_el0_valid = 1U;
        if ((vphone_hv_g_has_csv2_2 || vphone_hv_g_has_scxtnum1) &&
            hv_vcpu_get_sys_reg(v, HV_SYS_REG_SCXTNUM_EL1, &out->scxtnum_el1) == HV_SUCCESS)
            out->scxtnum_el1_valid = 1U;
    }
    if (__builtin_available(macOS 15.2, *)) {
        /* The valid flags stay 0 where these reads fail, as on a host without SME. */
        if (hv_vcpu_get_sys_reg(v, HV_SYS_REG_TPIDR2_EL0, &out->tpidr2_el0) == HV_SUCCESS)
            out->tpidr2_valid = 1U;
        if (hv_vcpu_get_sys_reg(v, HV_SYS_REG_SMCR_EL1, &out->smcr_el1) == HV_SUCCESS)
            out->smcr_valid = 1U;
        hv_vcpu_sme_state_t sme = {0};
        if (hv_vcpu_get_sme_state(v, &sme) == HV_SUCCESS) {
            out->sme_valid = 1U;
            out->sme_streaming_svcr = sme.streaming_sve_mode_enabled ? 1U : 0U;
            out->sme_za_enabled = sme.za_storage_enabled ? 1U : 0U;
            size_t svl = 0;
            if (hv_sme_config_get_max_svl_bytes(&svl) == HV_SUCCESS && svl > 0 && svl <= 64U) {
                out->sme_svl = (uint32_t)svl;
                if (sme.streaming_sve_mode_enabled) {
                    for (uint32_t z = 0; z < 32U; z++)
                        (void)hv_vcpu_get_sme_z_reg(v, (hv_sme_z_reg_t)(HV_SME_Z_REG_0 + z), out->sme_z[z], svl);
                    for (uint32_t pr = 0; pr < 16U; pr++)
                        (void)hv_vcpu_get_sme_p_reg(v, (hv_sme_p_reg_t)(HV_SME_P_REG_0 + pr), out->sme_p[pr], svl / 8U);
                }
                if (sme.za_storage_enabled && svl * svl <= sizeof(out->sme_za)) {
                    (void)hv_vcpu_get_sme_za_reg(v, out->sme_za, svl * svl);
                    hv_sme_zt0_uchar64_t zt0;
                    if (hv_vcpu_get_sme_zt0_reg(v, &zt0) == HV_SUCCESS) {
                        memcpy(out->sme_zt0, &zt0, sizeof(out->sme_zt0));
                        out->sme_zt0_valid = 1U;
                    }
                }
            }
        }
    }
    uint64_t voff = 0;
    (void)hv_vcpu_get_vtimer_offset(v, &voff);
    out->saved_cntvct = mach_absolute_time() - voff;
    bool vmask = false;
    (void)hv_vcpu_get_vtimer_mask(v, &vmask);
    out->vtimer_masked = vmask ? 1U : 0U;
}

void vphone_hv_snap_restore_vcpu_arch(hv_vcpu_t v, const vphone_hv_vcpu_arch_snap_t *in) {
    for (uint32_t r = 0; r < 31U; r++)
        (void)hv_vcpu_set_reg(v, (hv_reg_t)(HV_REG_X0 + r), in->gprs[r]);
    (void)hv_vcpu_set_reg(v, HV_REG_PC, in->pc);
    (void)hv_vcpu_set_reg(v, HV_REG_CPSR, in->cpsr);
    /* SMCR_EL1 holds the vector length and the ZT0 enable, and resets to 0. Without EZT0 the
     * guest kernel panics on its next ZT0 access. Set it before any SME register contents. */
    if (in->smcr_valid) {
        if (__builtin_available(macOS 15.2, *))
            (void)hv_vcpu_set_sys_reg(v, HV_SYS_REG_SMCR_EL1, in->smcr_el1);
    }
    /* Apply SME state BEFORE Z/P/ZA/ZT0 or Q0..Q31 & FPSR/FPCR (toggling streaming SVE zeroes vectors) */
    if (in->sme_valid) {
        if (__builtin_available(macOS 15.2, *)) {
            hv_vcpu_sme_state_t sme = {
                .streaming_sve_mode_enabled = (in->sme_streaming_svcr != 0U),
                .za_storage_enabled = (in->sme_za_enabled != 0U),
            };
            (void)hv_vcpu_set_sme_state(v, &sme);
            size_t svl = in->sme_svl;
            if (svl > 0 && svl <= 64U) {
                if (in->sme_streaming_svcr) {
                    for (uint32_t z = 0; z < 32U; z++)
                        (void)hv_vcpu_set_sme_z_reg(v, (hv_sme_z_reg_t)(HV_SME_Z_REG_0 + z), in->sme_z[z], svl);
                    for (uint32_t pr = 0; pr < 16U; pr++)
                        (void)hv_vcpu_set_sme_p_reg(v, (hv_sme_p_reg_t)(HV_SME_P_REG_0 + pr), in->sme_p[pr], svl / 8U);
                }
                if (in->sme_za_enabled && svl * svl <= sizeof(in->sme_za)) {
                    (void)hv_vcpu_set_sme_za_reg(v, in->sme_za, svl * svl);
                    if (in->sme_zt0_valid) {
                        hv_sme_zt0_uchar64_t zt0;
                        memcpy(&zt0, in->sme_zt0, sizeof(in->sme_zt0));
                        (void)hv_vcpu_set_sme_zt0_reg(v, &zt0);
                    }
                }
            }
        }
    }
    if (!in->sme_valid || !in->sme_streaming_svcr) {
        for (uint32_t q = 0; q < 32U; q++)
            (void)hv_vcpu_set_simd_fp_reg(v, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + q), in->simd[q]);
    }
    (void)hv_vcpu_set_reg(v, HV_REG_FPCR, in->fpcr);
    (void)hv_vcpu_set_reg(v, HV_REG_FPSR, in->fpsr);
    (void)hv_vcpu_set_vtimer_offset(v, g_snap_vtimer_off);
    (void)hv_vcpu_set_vtimer_mask(v, in->vtimer_masked != 0U);
    for (uint32_t i = 0; i < VPHONE_SNAP_SYSREG_COUNT; i++) {
        if (in->sysreg_valid[i])
            (void)hv_vcpu_set_sys_reg(v, k_vphone_snap_sysregs[i], in->sysregs[i]);
    }
    for (uint32_t i = 0; i < VPHONE_SNAP_ICCREG_COUNT; i++) {
        if (in->icc_valid[i])
            (void)hv_gic_set_icc_reg(v, k_vphone_snap_iccregs[i], in->icc_regs[i]);
    }
    if (__builtin_available(macOS 15.2, *)) {
        if ((vphone_hv_g_has_csv2_2 || vphone_hv_g_has_scxtnum0) && in->scxtnum_el0_valid)
            (void)hv_vcpu_set_sys_reg(v, HV_SYS_REG_SCXTNUM_EL0, in->scxtnum_el0);
        if ((vphone_hv_g_has_csv2_2 || vphone_hv_g_has_scxtnum1) && in->scxtnum_el1_valid)
            (void)hv_vcpu_set_sys_reg(v, HV_SYS_REG_SCXTNUM_EL1, in->scxtnum_el1);
        if (in->tpidr2_valid)
            (void)hv_vcpu_set_sys_reg(v, HV_SYS_REG_TPIDR2_EL0, in->tpidr2_el0);
    }
}

static bool g_snap_gic_failed = false;
_Atomic bool vphone_hv_g_snap_input_blocked = false;

bool vphone_hv_snapshot_gic_failed(void) {
    return g_snap_gic_failed;
}

static void snap_resolve_sep_storage_path(char *out, size_t cap) {
    out[0] = '\0';
    if (vphone_hv_g_sep_storage_path && vphone_hv_g_sep_storage_path[0])
        snprintf(out, cap, "%s", vphone_hv_g_sep_storage_path);
    else if (vphone_hv_g_fw_dir && vphone_hv_g_fw_dir[0])
        snprintf(out, cap, "%s/sep_storage.bin", vphone_hv_g_fw_dir);
}

uint32_t vphone_hv_snap_current_hw_regs_mask(void) {
    uint32_t mask = 0U;
    if (vphone_hv_g_has_dbg45)    mask |= VPHONE_SNAP_HW_DBG45;
    if (vphone_hv_g_has_csv2_2)   mask |= VPHONE_SNAP_HW_CSV2_2;
    if (vphone_hv_g_has_scxtnum0) mask |= VPHONE_SNAP_HW_SCXTNUM0;
    if (vphone_hv_g_has_amair)    mask |= VPHONE_SNAP_HW_AMAIR;
    if (vphone_hv_g_has_afsr0)    mask |= VPHONE_SNAP_HW_AFSR0;
    if (vphone_hv_g_has_mdccint)  mask |= VPHONE_SNAP_HW_MDCCINT;
    if (vphone_hv_g_has_scxtnum1) mask |= VPHONE_SNAP_HW_SCXTNUM1;
    if (vphone_hv_g_has_afsr1)    mask |= VPHONE_SNAP_HW_AFSR1;
    return mask;
}

static bool snap_validate_ap_hdr(const ap_snap_hdr_t *hdr, bool check_hw_regs, char *err_buf, size_t err_cap) {
    char cur_os_build[32] = {0};
    size_t osb_len = sizeof(cur_os_build) - 1;
    (void)sysctlbyname("kern.osversion", cur_os_build, &osb_len, NULL, 0);
    if (!(hdr->magic == VPHONE_SNAP_MAGIC &&
          hdr->version == VPHONE_SNAP_VERSION &&
          hdr->hdr_size == (uint32_t)sizeof(*hdr) &&
          hdr->vctx_size == (uint32_t)sizeof(vphone_hv_vmm_ctx_t) &&
          hdr->vcpu_size == (uint32_t)sizeof(vphone_hv_vcpu_arch_snap_t) &&
          hdr->num_cpus == vphone_hv_g_smp_cpus &&
          hdr->dram_size == vphone_hv_g_dram_size &&
          (hdr->use_sep != 0U) == (atomic_load(&vphone_hv_g_use_sep) != 0) &&
          (hdr->ac_power_only != 0U) == vphone_hv_g_ac_power_only &&
          hdr->width == vphone_hv_g_width &&
          hdr->height == vphone_hv_g_height &&
          hdr->ppi == vphone_hv_g_ppi &&
          hdr->scale == vphone_hv_g_scale &&
          hdr->gic_size > 0U &&
          strncmp(hdr->host_os_build, cur_os_build, sizeof(hdr->host_os_build)) == 0)) {
        return false;
    }
    if (check_hw_regs) {
        uint32_t cur_hw = vphone_hv_snap_current_hw_regs_mask();
        if (hdr->host_hw_regs != cur_hw) {
            char msg[256];
            snprintf(msg, sizeof(msg),
                     "snapshot host CPU hardware capability mismatch: snapshot=0x%x host=0x%x "
                     "(dbg45=%u/%u csv2_2=%u/%u scxtnum0=%u/%u amair=%u/%u afsr0=%u/%u mdccint=%u/%u scxtnum1=%u/%u)",
                     hdr->host_hw_regs, cur_hw,
                     (hdr->host_hw_regs & VPHONE_SNAP_HW_DBG45) ? 1U : 0U, (cur_hw & VPHONE_SNAP_HW_DBG45) ? 1U : 0U,
                     (hdr->host_hw_regs & VPHONE_SNAP_HW_CSV2_2) ? 1U : 0U, (cur_hw & VPHONE_SNAP_HW_CSV2_2) ? 1U : 0U,
                     (hdr->host_hw_regs & VPHONE_SNAP_HW_SCXTNUM0) ? 1U : 0U, (cur_hw & VPHONE_SNAP_HW_SCXTNUM0) ? 1U : 0U,
                     (hdr->host_hw_regs & VPHONE_SNAP_HW_AMAIR) ? 1U : 0U, (cur_hw & VPHONE_SNAP_HW_AMAIR) ? 1U : 0U,
                     (hdr->host_hw_regs & VPHONE_SNAP_HW_AFSR0) ? 1U : 0U, (cur_hw & VPHONE_SNAP_HW_AFSR0) ? 1U : 0U,
                     (hdr->host_hw_regs & VPHONE_SNAP_HW_MDCCINT) ? 1U : 0U, (cur_hw & VPHONE_SNAP_HW_MDCCINT) ? 1U : 0U,
                     (hdr->host_hw_regs & VPHONE_SNAP_HW_SCXTNUM1) ? 1U : 0U, (cur_hw & VPHONE_SNAP_HW_SCXTNUM1) ? 1U : 0U);
            fprintf(stderr, "[VMM] %s\n", msg);
            vphone_hv_set_err(err_buf, err_cap, msg);
            return false;
        }
    }
    return true;
}

int vphone_hv_snapshot_preflight(const char *snap_dir, char *err_buf, size_t err_cap) {
    if (!snap_dir || !snap_dir[0]) {
        vphone_hv_set_err(err_buf, err_cap, "empty snapshot dir");
        return -1;
    }
    if (vphone_hv_g_disk_path && vphone_blkio_is_url(vphone_hv_g_disk_path) && !vphone_hv_g_external_disk_snapshot) {
        vphone_hv_set_err(err_buf, err_cap, "warm snapshots are not supported for remote URL disks (nbd://)");
        return -1;
    }
    if (vphone_hv_g_virtio_fs_path && vphone_hv_g_virtio_fs_path[0]) {
        vphone_hv_set_err(err_buf, err_cap, "warm snapshots are not supported with --virtio-fs shared directories");
        return -1;
    }
    char ap_path[1280];
    snprintf(ap_path, sizeof(ap_path), "%s/ap.bin", snap_dir);
    struct stat ap_st;
    if (lstat(ap_path, &ap_st) != 0 || !S_ISREG(ap_st.st_mode) ||
        (size_t)ap_st.st_size < sizeof(ap_snap_hdr_t)) {
        vphone_hv_set_err(err_buf, err_cap, "snapshot preflight failed: missing or invalid ap.bin");
        return -1;
    }
    FILE *f = fopen(ap_path, "rb");
    if (!f) {
        vphone_hv_set_err(err_buf, err_cap, "snapshot preflight failed: cannot open ap.bin");
        return -1;
    }
    ap_snap_hdr_t *hdr = calloc(1, sizeof(*hdr));
    if (!hdr) { fclose(f); return -1; }
    char hdr_err[256] = {0};
    bool ok = (fread(hdr, 1, sizeof(*hdr), f) == sizeof(*hdr)) &&
              snap_validate_ap_hdr(hdr, vphone_hv_g_hw_regs_probed, hdr_err, sizeof(hdr_err));
    fclose(f);
    if (ok) {
        uint64_t expected_ap_sz = (uint64_t)sizeof(*hdr) + hdr->gic_size + hdr->pl011_size + hdr->pl061_size +
                                  hdr->trap_ext_size + hdr->shadow_l2_size + hdr->mmio_ext_size +
                                  hdr->power_size + hdr->sv_buf_size + hdr->bmeas_buf_size;
        if ((uint64_t)ap_st.st_size < expected_ap_sz || hdr->pl011_size > 128U || hdr->pl061_size > 128U) {
            ok = false;
        }
    }
    uint32_t snap_use_sep = hdr->use_sep;
    uint32_t snap_flags = hdr->snap_flags;
    uint64_t exp_disk = hdr->disk_size, exp_nvram = hdr->nvram_size, exp_sep_stor = hdr->sep_storage_size;
    uint64_t exp_pg = hdr->pg_size, exp_iosfc = hdr->iosfc_size, exp_pci = hdr->pci_size, exp_sep = hdr->sep_size;
    free(hdr);
    if (!ok) {
        vphone_hv_set_err(err_buf, err_cap,
                          hdr_err[0] ? hdr_err : "snapshot preflight failed: ap.bin header or VM config mismatch");
        return -1;
    }
    char fpath[1280];
    struct stat rst;
    bool has_ext_ram = (vphone_hv_g_external_ram != NULL || vphone_hv_g_external_ram_entry != MACH_PORT_NULL);
    if ((snap_flags & VPHONE_SNAP_FLAG_EXTERNAL_RAM) != 0U) {
        if (!has_ext_ram) {
            vphone_hv_set_err(err_buf, err_cap,
                              "snapshot preflight failed: snapshot omits ram.base and requires external_ram_ptr or external_ram_entry");
            return -1;
        }
    } else if (!vphone_hv_g_external_ram_prepopulated) {
        snprintf(fpath, sizeof(fpath), "%s/ram.base", snap_dir);
        if (lstat(fpath, &rst) != 0 || !S_ISREG(rst.st_mode) ||
            (uint64_t)rst.st_size != vphone_hv_g_dram_size) {
            vphone_hv_set_err(err_buf, err_cap, "snapshot preflight failed: invalid or truncated ram.base");
            return -1;
        }
    }
    snprintf(fpath, sizeof(fpath), "%s/pci.bin", snap_dir);
    if (lstat(fpath, &rst) != 0 || !S_ISREG(rst.st_mode) || (uint64_t)rst.st_size != exp_pci ||
        vphone_pci_validate_state_file(fpath) != 0) {
        vphone_hv_set_err(err_buf, err_cap, "snapshot preflight failed: invalid or truncated pci.bin");
        return -1;
    }
    snprintf(fpath, sizeof(fpath), "%s/pg.bin", snap_dir);
    if (exp_pg == 0ULL || lstat(fpath, &rst) != 0 || !S_ISREG(rst.st_mode) || (uint64_t)rst.st_size != exp_pg) {
        vphone_hv_set_err(err_buf, err_cap, "snapshot preflight failed: invalid or truncated pg.bin");
        return -1;
    }
    snprintf(fpath, sizeof(fpath), "%s/iosfc.bin", snap_dir);
    if (exp_iosfc == 0ULL || lstat(fpath, &rst) != 0 || !S_ISREG(rst.st_mode) || (uint64_t)rst.st_size != exp_iosfc) {
        vphone_hv_set_err(err_buf, err_cap, "snapshot preflight failed: invalid or truncated iosfc.bin");
        return -1;
    }
    if ((snap_flags & VPHONE_SNAP_FLAG_EXTERNAL_DISK) != 0U) {
        if (!vphone_hv_g_external_disk_snapshot) {
            vphone_hv_set_err(err_buf, err_cap,
                              "snapshot preflight failed: snapshot omits disk.img and requires external_disk_snapshot");
            return -1;
        }
    } else if (vphone_hv_g_external_disk_snapshot) {
        vphone_hv_set_err(err_buf, err_cap,
                          "snapshot preflight failed: snapshot contains local disk.img with external_disk_snapshot enabled");
        return -1;
    } else if (vphone_hv_g_disk_path && vphone_hv_g_disk_path[0]) {
        snprintf(fpath, sizeof(fpath), "%s/disk.img", snap_dir);
        if (exp_disk == 0ULL || lstat(fpath, &rst) != 0 || !S_ISREG(rst.st_mode) || (uint64_t)rst.st_size != exp_disk) {
            vphone_hv_set_err(err_buf, err_cap, "snapshot preflight failed: invalid or truncated disk.img");
            return -1;
        }
        struct stat tst;
        if (lstat(vphone_hv_g_disk_path, &tst) == 0 && S_ISREG(tst.st_mode) && (uint64_t)tst.st_size != exp_disk) {
            vphone_hv_set_err(err_buf, err_cap, "snapshot preflight failed: disk.img size mismatches target VM disk");
            return -1;
        }
    }
    if (vphone_hv_g_nvram_path && vphone_hv_g_nvram_path[0]) {
        snprintf(fpath, sizeof(fpath), "%s/nvram.base", snap_dir);
        if (exp_nvram == 0ULL || lstat(fpath, &rst) != 0 || !S_ISREG(rst.st_mode) || (uint64_t)rst.st_size != exp_nvram) {
            vphone_hv_set_err(err_buf, err_cap, "snapshot preflight failed: invalid or truncated nvram.base");
            return -1;
        }
    }
    if (snap_use_sep != 0U) {
        snprintf(fpath, sizeof(fpath), "%s/sep.bin", snap_dir);
        if (exp_sep == 0ULL || lstat(fpath, &rst) != 0 || !S_ISREG(rst.st_mode) || (uint64_t)rst.st_size != exp_sep ||
            vphone_sep_validate_snapshot_file(fpath) != 0) {
            vphone_hv_set_err(err_buf, err_cap, "snapshot preflight failed: invalid or truncated sep.bin");
            return -1;
        }
        char sstor_eff[1024];
        snap_resolve_sep_storage_path(sstor_eff, sizeof(sstor_eff));
        if (sstor_eff[0]) {
            snprintf(fpath, sizeof(fpath), "%s/sep_storage.base", snap_dir);
            if (exp_sep_stor != 524288ULL || lstat(fpath, &rst) != 0 || !S_ISREG(rst.st_mode) ||
                (uint64_t)rst.st_size != exp_sep_stor) {
                vphone_hv_set_err(err_buf, err_cap, "snapshot preflight failed: invalid or truncated sep_storage.base");
                return -1;
            }
        }
    }
    return 0;
}

bool vphone_hv_snapshot_has_external_ram_flag(const char *snap_dir) {
    if (!snap_dir || !snap_dir[0]) return false;
    char ap_path[1280];
    snprintf(ap_path, sizeof(ap_path), "%s/ap.bin", snap_dir);
    FILE *f = fopen(ap_path, "rb");
    if (!f) return false;
    ap_snap_hdr_t *hdr = calloc(1, sizeof(*hdr));
    if (!hdr) { fclose(f); return false; }
    bool ok = (fread(hdr, 1, sizeof(*hdr), f) == sizeof(*hdr)) &&
              hdr->magic == VPHONE_SNAP_MAGIC &&
              hdr->version == VPHONE_SNAP_VERSION &&
              hdr->hdr_size == (uint32_t)sizeof(*hdr) &&
              ((hdr->snap_flags & VPHONE_SNAP_FLAG_EXTERNAL_RAM) != 0U);
    fclose(f);
    free(hdr);
    return ok;
}

int vphone_hv_snapshot_validate_blk_size(const char *snap_dir, uint64_t blk_bytes, char *err_buf, size_t err_cap) {
    if (!snap_dir || !snap_dir[0]) return -1;
    char ap_path[1280];
    snprintf(ap_path, sizeof(ap_path), "%s/ap.bin", snap_dir);
    FILE *f = fopen(ap_path, "rb");
    if (!f) {
        vphone_hv_set_err(err_buf, err_cap, "snapshot blk size check failed: missing ap.bin");
        return -1;
    }
    ap_snap_hdr_t *hdr = calloc(1, sizeof(*hdr));
    if (!hdr) { fclose(f); return -1; }
    bool ok = (fread(hdr, 1, sizeof(*hdr), f) == sizeof(*hdr));
    fclose(f);
    uint64_t exp_disk = ok ? hdr->disk_size : 0ULL;
    free(hdr);
    if (!ok) {
        vphone_hv_set_err(err_buf, err_cap, "snapshot blk size check failed: truncated ap.bin");
        return -1;
    }
    if (exp_disk != 0ULL && blk_bytes != exp_disk) {
        vphone_hv_set_err(err_buf, err_cap, "snapshot preflight failed: external blkio export size mismatches snapshot disk_size");
        return -1;
    }
    return 0;
}

int vphone_hv_snapshot_load_ap_meta(const char *snap_dir, vphone_hv_vmm_ctx_t *vctx) {
    if (!snap_dir || !vctx) return -1;
    char ap_path[1024];
    snprintf(ap_path, sizeof(ap_path), "%s/ap.bin", snap_dir);
    FILE *f = fopen(ap_path, "rb");
    if (!f) return -1;
    ap_snap_hdr_t *hdr = calloc(1, sizeof(*hdr));
    if (!hdr) { fclose(f); return -1; }
    bool ok = (fread(hdr, 1, sizeof(*hdr), f) == sizeof(*hdr)) &&
              snap_validate_ap_hdr(hdr, true, NULL, 0);
    void *gic_buf = NULL;
    uint8_t pl011_buf[128], pl061_buf[128];
    if (ok && hdr->gic_size > 0) {
        gic_buf = malloc(hdr->gic_size);
        if (!gic_buf || fread(gic_buf, 1, hdr->gic_size, f) != hdr->gic_size) ok = false;
    }
    if (ok && hdr->pl011_size > 0) {
        if (hdr->pl011_size > sizeof(pl011_buf) || fread(pl011_buf, 1, hdr->pl011_size, f) != hdr->pl011_size) ok = false;
    }
    if (ok && hdr->pl061_size > 0) {
        if (hdr->pl061_size > sizeof(pl061_buf) || fread(pl061_buf, 1, hdr->pl061_size, f) != hdr->pl061_size) ok = false;
    }
    void *trap_ext_buf = NULL, *shadow_l2_buf = NULL, *mmio_ext_buf = NULL;
    uint8_t power_buf[64];
    if (ok && hdr->trap_ext_size > 0) {
        trap_ext_buf = malloc(hdr->trap_ext_size);
        if (!trap_ext_buf || fread(trap_ext_buf, 1, hdr->trap_ext_size, f) != hdr->trap_ext_size) ok = false;
    }
    if (ok && hdr->shadow_l2_size > 0) {
        shadow_l2_buf = malloc(hdr->shadow_l2_size);
        if (!shadow_l2_buf || fread(shadow_l2_buf, 1, hdr->shadow_l2_size, f) != hdr->shadow_l2_size) ok = false;
    }
    if (ok && hdr->mmio_ext_size > 0) {
        mmio_ext_buf = malloc(hdr->mmio_ext_size);
        if (!mmio_ext_buf || fread(mmio_ext_buf, 1, hdr->mmio_ext_size, f) != hdr->mmio_ext_size) ok = false;
    }
    if (ok && hdr->power_size > 0) {
        if (hdr->power_size > sizeof(power_buf) || fread(power_buf, 1, hdr->power_size, f) != hdr->power_size) ok = false;
    }
    if (ok && hdr->sv_buf_size > 0) {
        if (hdr->sv_buf_size != sizeof(vphone_hv_g_sv_buf) ||
            fread(vphone_hv_g_sv_buf, 1, hdr->sv_buf_size, f) != hdr->sv_buf_size) ok = false;
    }
    if (ok && hdr->bmeas_buf_size > 0) {
        if (hdr->bmeas_buf_size != sizeof(vphone_hv_g_bmeas_buf) ||
            fread(vphone_hv_g_bmeas_buf, 1, hdr->bmeas_buf_size, f) != hdr->bmeas_buf_size) ok = false;
    }
    fclose(f);
    if (!ok ||
        (trap_ext_buf && vphone_hv_trap_load_ext(trap_ext_buf, hdr->trap_ext_size) != 0) ||
        (shadow_l2_buf && vphone_shadow_load_shared_l2(shadow_l2_buf, hdr->shadow_l2_size) != 0) ||
        (mmio_ext_buf && vphone_hv_mmio_load_ext(mmio_ext_buf, hdr->mmio_ext_size) != 0) ||
        (vphone_hv_g_power && hdr->power_size > 0 && vphone_pci_power_load_state(vphone_hv_g_power, power_buf, hdr->power_size) != 0)) {
        free(trap_ext_buf); free(shadow_l2_buf); free(mmio_ext_buf);
        free(gic_buf); free(hdr); return -1;
    }
    free(trap_ext_buf); free(shadow_l2_buf); free(mmio_ext_buf);
    if (vphone_hv_g_pl011 && hdr->pl011_size > 0 &&
        vphone_pl011_load_state(vphone_hv_g_pl011, pl011_buf, hdr->pl011_size) != 0) {
        free(gic_buf); free(hdr); return -1;
    }
    if (vphone_hv_g_pl061 && hdr->pl061_size > 0 &&
        vphone_pl061_load_state(vphone_hv_g_pl061, pl061_buf, hdr->pl061_size) != 0) {
        free(gic_buf); free(hdr); return -1;
    }
    *vctx = hdr->vctx;
    vphone_hv_g_s3_desc_cnt = hdr->s3_desc_cnt <= MAX_S3_DESCS ? hdr->s3_desc_cnt : MAX_S3_DESCS;
    memcpy(vphone_hv_g_s3_descs, hdr->s3_descs, vphone_hv_g_s3_desc_cnt * sizeof(uint32_t));
    atomic_store(&vphone_hv_g_use_sep, (int)hdr->use_sep);
    atomic_store(&vphone_hv_g_sep_ie_pulsed, (int)hdr->sep_ie_pulsed);
    if (hdr->vbar_bytes > 0 && hdr->vbar_bytes <= sizeof(hdr->vbar_buf))
        vphone_hv_trap_load_vbar(hdr->vbar_buf, hdr->vbar_bytes, hdr->vbar_hook_cnt);
    if (hdr->aes_bytes > 0 && hdr->aes_bytes <= sizeof(hdr->aes_buf))
        vphone_hv_mmio_load_aes(hdr->aes_buf, hdr->aes_bytes);
    if (vphone_hv_phyrw_load_snapshot(snap_dir) != 0) {
        free(gic_buf); free(hdr); return -1;
    }
    free(g_snap_gic_buf);
    g_snap_gic_buf = gic_buf;
    g_snap_gic_size = hdr->gic_size;
    for (uint32_t i = 0; i < ROOT_EPOCH_SZ; i++)
        atomic_store_explicit(&vphone_hv_g_is_nested_pmap[i], hdr->is_nested_pmap[i], memory_order_release);
    g_snap_bar_arrived = 0;
    g_snap_vcpus_ready = 0;
    g_snap_gic_ready = false;
    g_snap_gic_failed = false;
    g_snap_go = false;
    free(g_snap_loaded);
    g_snap_loaded = hdr;
    return 0;
}

int vphone_hv_snapshot_restore_vcpu(vphone_hv_ap_cpu_t *cpu, uint32_t cpu_id) {
    if (!g_snap_loaded || cpu_id >= VPHONE_MAX_AP_CPUS) return -1;
    if (!g_snap_loaded->vcpus[cpu_id].active) return -1;
    cpu->gxf = g_snap_loaded->gxf[cpu_id];
    vphone_hv_gxf_after_load(&cpu->gxf, &g_snap_loaded->vctx, g_snap_loaded->vcpus[cpu_id].pc);
    cpu->genter_cnt = 1ULL;
    cpu->pending_op = g_snap_loaded->pending_op[cpu_id];
    cpu->pending_x0 = g_snap_loaded->pending_x0[cpu_id];
    cpu->pending_x1 = g_snap_loaded->pending_x1[cpu_id];
    cpu->pending_x2 = g_snap_loaded->pending_x2[cpu_id];
    cpu->pending_x3 = 0ULL; /* Not in a snapshot: an UNNEST_REGION in flight gets the whole pmap. */
    cpu->pending_x16 = g_snap_loaded->pending_x16[cpu_id];
    /* Clear shadow root PA so shadow MMU rebuilds fresh from guest_ttbr0_el1 */
    cpu->gxf.active_shadow_guest_l1 = 0ULL;
    cpu->gxf.active_shadow_root_pa = 0ULL;
    memset(cpu->root_cache, 0, sizeof(cpu->root_cache));
    memset(cpu->root_cache_rr, 0, sizeof(cpu->root_cache_rr));
    vphone_hv_snap_restore_vcpu_arch(cpu->vcpu, &g_snap_loaded->vcpus[cpu_id]);
    uint64_t sctlr = 0ULL;
    (void)hv_vcpu_get_sys_reg(cpu->vcpu, HV_SYS_REG_SCTLR_EL1, &sctlr);
    if ((sctlr & 1ULL) != 0ULL && cpu->gxf.guest_ttbr0_el1 != 0ULL && cpu->shadow) {
        uint64_t l1 = cpu->gxf.guest_ttbr0_el1 & 0x0000ffffffffc000ULL;
        uint64_t asid = cpu->gxf.guest_ttbr0_el1 & 0xffff000000000000ULL;
        uint64_t sr = 0ULL;
        if (l1 && vphone_hv_valid_dram(l1, VPHONE_PAGE_SZ) &&
            !(asid == 0ULL && vphone_hv_g_active_vctx && l1 < vphone_hv_g_active_vctx->top_of_k)) {
            bool tlbi = false;
            sr = vphone_hv_sync_cpu_shadow_full(cpu, l1, &tlbi);
        }
        if (sr) {
            cpu->gxf.active_shadow_guest_l1 = l1;
            cpu->gxf.active_shadow_root_pa = sr;
            (void)hv_vcpu_set_sys_reg(cpu->vcpu, HV_SYS_REG_TTBR0_EL1, asid | sr);
        } else {
            (void)hv_vcpu_set_sys_reg(cpu->vcpu, HV_SYS_REG_TTBR0_EL1, cpu->gxf.guest_ttbr0_el1);
        }
        uint8_t tlbi_k = 0U; uint64_t tlbi_va = 0ULL;
        vphone_hv_check_asid_tlb_on_load(cpu, cpu->gxf.guest_ttbr0_el1, sr, &tlbi_k, &tlbi_va);
    }
    vphone_hv_tlbi_settle(cpu_id); /* No CPU has run yet, so no TLB holds anything. */
    /* Keep reserved GXF scratch slots disarmed across snapshot restore. */
    (void)hv_vcpu_set_sys_reg(cpu->vcpu, HV_SYS_REG_DBGWCR2_EL1, 0ULL);
    (void)hv_vcpu_set_sys_reg(cpu->vcpu, HV_SYS_REG_DBGWCR3_EL1, 0ULL);
    if (vphone_hv_g_has_dbg45) {
        (void)hv_vcpu_set_sys_reg(cpu->vcpu, HV_SYS_REG_DBGBCR4_EL1, 0ULL);
        (void)hv_vcpu_set_sys_reg(cpu->vcpu, HV_SYS_REG_DBGBCR5_EL1, 0ULL);
    }
    if (vphone_hv_g_active_vctx && vphone_hv_g_active_vctx->nopac_vbar_pa &&
        vphone_hv_valid_dram(vphone_hv_g_active_vctx->nopac_vbar_pa, 0x800U)) {
        const char *fn_env = getenv("VPHONE_FAST_NOPAC");
        bool want_fn = (!fn_env || strcmp(fn_env, "0") != 0);
        uint8_t *vbar_base = vphone_hv_g_ram + (vphone_hv_g_active_vctx->nopac_vbar_pa - vphone_hv_g_dram_base);
        pthread_mutex_lock(&g_snap_bar_lock);
        uint32_t slot9[11] = {0}; /* slot 8 may begin with a branch to the CSSC code */
        memcpy(slot9, vbar_base + 9U * 0x80U, sizeof(slot9));
        if (slot9[0] == 0xf81f03f0U) {
            if ((slot9[7] & 0xffe0001fU) == 0xd2800010U &&
                (slot9[8] & 0xffe0001fU) == 0xf2a00010U &&
                (slot9[9] & 0xffe0001fU) == 0xf2c00010U &&
                (slot9[10] & 0xffe0001fU) == 0xf2e00010U) {
                uint64_t nv = (((uint64_t)((slot9[7]  >> 5) & 0xffffU)) <<  0) |
                              (((uint64_t)((slot9[8]  >> 5) & 0xffffU)) << 16) |
                              (((uint64_t)((slot9[9]  >> 5) & 0xffffU)) << 32) |
                              (((uint64_t)((slot9[10] >> 5) & 0xffffU)) << 48);
                if (nv) atomic_store_explicit(&vphone_hv_g_fast_nopac_normal_vbar, nv, memory_order_release);
            }
            if (want_fn) {
                atomic_store_explicit(&vphone_hv_g_fast_nopac_armed, 1, memory_order_release);
            } else {
                /* VPHONE_FAST_NOPAC=0 on a snapshot saved with fast_nopac armed: restore HVC slots 8..11. */
                for (uint32_t s = 8U; s <= 11U; s++) {
                    uint32_t hvc = 0xd4000002U | ((0x5060U + s) << 5);
                    memcpy(vbar_base + (size_t)s * 0x80U, &hvc, sizeof(hvc));
                }
                __asm__ volatile("dsb ish" ::: "memory");
                sys_icache_invalidate(vbar_base, 0x800U);
            }
        }
        pthread_mutex_unlock(&g_snap_bar_lock);
    }
    cpu->hw_dbgwvr2_valid = false;
    vphone_hv_update_dbgbvr0(cpu->vcpu, &cpu->gxf);
    vphone_hv_sync_fast_vcpu_state(cpu_id, &cpu->gxf);
    return 0;
}

int vphone_hv_snapshot_save_impl(const char *snap_dir, bool overwrite, bool keep_paused_for_exit, char *err_buf, size_t err_cap) {
    return vphone_hv_snapshot_save_impl_ex(snap_dir, overwrite, keep_paused_for_exit, false, err_buf, err_cap);
}

int vphone_hv_snapshot_save_impl_ex(const char *snap_dir, bool overwrite, bool keep_paused_for_exit, bool skip_ram_dump, char *err_buf, size_t err_cap) {
    return vphone_hv_snapshot_save_impl_with_ram_cb(snap_dir, overwrite, keep_paused_for_exit, skip_ram_dump, NULL, NULL, err_buf, err_cap);
}

int vphone_hv_snapshot_save_impl_with_ram_cb(const char *snap_dir, bool overwrite, bool keep_paused_for_exit, bool skip_ram_dump, vphone_hv_snap_ram_cb_t ram_cb, void *ram_cb_ctx, char *err_buf, size_t err_cap) {
    char norm_dir[1024];
    if (vphone_snap_normalize_dir(snap_dir, norm_dir, sizeof(norm_dir)) != 0) {
        vphone_hv_set_err(err_buf, err_cap, "invalid snapshot dir");
        return -1;
    }
    if (vphone_hv_g_disk_path && vphone_blkio_is_url(vphone_hv_g_disk_path) && !vphone_hv_g_external_disk_snapshot) {
        vphone_hv_set_err(err_buf, err_cap, "warm snapshots are not supported for remote URL disks (nbd://)");
        return -1;
    }
    if (vphone_hv_g_virtio_fs_path && vphone_hv_g_virtio_fs_path[0]) {
        vphone_hv_set_err(err_buf, err_cap, "warm snapshots are not supported with --virtio-fs shared directories");
        return -1;
    }
    /* Guard against saving into or overlapping the running VM's own bundle directory */
    if (vphone_hv_g_disk_path && vphone_hv_g_disk_path[0] && !vphone_blkio_is_url(vphone_hv_g_disk_path)) {
        char vm_dir[1024], vm_real[PATH_MAX], snap_real[PATH_MAX];
        snprintf(vm_dir, sizeof(vm_dir), "%s", vphone_hv_g_disk_path);
        char *sl = strrchr(vm_dir, '/');
        if (sl) { if (sl == vm_dir) sl[1] = '\0'; else *sl = '\0'; }
        if (realpath(vm_dir, vm_real) != NULL) {
            const char *cmp_snap = realpath(norm_dir, snap_real);
            char parent_buf[1024], parent_real[PATH_MAX], full_snap[PATH_MAX + 256];
            if (!cmp_snap) {
                snprintf(parent_buf, sizeof(parent_buf), "%s", norm_dir);
                char *psl = strrchr(parent_buf, '/');
                if (psl && psl != parent_buf) {
                    const char *base = psl + 1;
                    *psl = '\0';
                    if (realpath(parent_buf, parent_real) != NULL) {
                        snprintf(full_snap, sizeof(full_snap), "%s/%s", parent_real, base);
                        cmp_snap = full_snap;
                    }
                }
            }
            if (cmp_snap) {
                size_t vl = strlen(vm_real), slen = strlen(cmp_snap);
                bool overlap = (strcmp(vm_real, cmp_snap) == 0) ||
                               (slen > vl && strncmp(cmp_snap, vm_real, vl) == 0 && cmp_snap[vl] == '/') ||
                               (vl > slen && strncmp(vm_real, cmp_snap, slen) == 0 && vm_real[slen] == '/');
                if (overlap) {
                    vphone_hv_set_err(err_buf, err_cap, "refusing to save snapshot overlapping running VM bundle directory");
                    return -1;
                }
            }
        }
    }
    struct stat exist_st;
    if (lstat(norm_dir, &exist_st) == 0) {
        if (!overwrite) {
            vphone_hv_set_err(err_buf, err_cap, "snapshot directory already exists (pass overwrite:true to replace)");
            return -1;
        }
        if (!vphone_snap_is_snapshot_dir(norm_dir)) {
            vphone_hv_set_err(err_buf, err_cap, "refusing to overwrite non-snapshot directory");
            return -1;
        }
    }
    char tmp_dir[1152];
    snprintf(tmp_dir, sizeof(tmp_dir), "%s.tmp.%d", norm_dir, (int)getpid());
    (void)vphone_snap_remove_tree(tmp_dir);
    if (mkdir(tmp_dir, 0700) != 0) {
        vphone_hv_set_err(err_buf, err_cap, "failed to create snapshot staging dir");
        return -1;
    }

    bool was_paused = vphone_hv_vcpu_is_user_paused();
    if (!was_paused) {
        vphone_hv_vcpu_pause_user();
        if (vphone_hv_g_sep && vphone_sep_pause(vphone_hv_g_sep) != 0) {
            vphone_sep_resume(vphone_hv_g_sep);
            vphone_hv_vcpu_resume_user();
            (void)vphone_snap_remove_tree(tmp_dir);
            vphone_hv_set_err(err_buf, err_cap, "SEP pause timed out during snapshot save");
            return -1;
        }
    }
    atomic_store_explicit(&vphone_hv_g_snap_input_blocked, true, memory_order_release);
    bool pci_quiesced = false, usb_quiesced = false;
    if (vphone_hv_g_pci) {
        if (vphone_pci_quiesce_workers(vphone_hv_g_pci) != 0) {
            atomic_store_explicit(&vphone_hv_g_snap_input_blocked, false, memory_order_release);
            if (!was_paused) {
                if (vphone_hv_g_sep) vphone_sep_resume(vphone_hv_g_sep);
                vphone_hv_vcpu_resume_user();
            }
            (void)vphone_snap_remove_tree(tmp_dir);
            vphone_hv_set_err(err_buf, err_cap, "VirtIO background workers failed to quiesce during snapshot save");
            return -1;
        }
        pci_quiesced = true;
    }
    if (vphone_hv_g_usb) { vphone_usb_quiesce(vphone_hv_g_usb); usb_quiesced = true; }

    /* Request each active AP vCPU to capture its architectural state on its own thread */
    for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) {
        atomic_store(&g_snap_cap_done[c], 0);
        if (atomic_load(&vphone_hv_g_ap_active[c])) {
            atomic_store(&g_snap_cap_req[c], 1);
        } else {
            atomic_store(&g_snap_cap_req[c], 0);
            memset(&g_snap_cap_buf[c], 0, sizeof(g_snap_cap_buf[c]));
        }
    }
    pthread_mutex_lock(&g_pause_lock);
    pthread_cond_broadcast(&g_pause_cv);
    pthread_mutex_unlock(&g_pause_lock);

    int rc = 0;
    const char *fail_reason = "snapshot save failed";
    uint64_t deadline_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 1000000000ULL;
    for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) {
        if (!atomic_load(&vphone_hv_g_ap_active[c])) continue;
        while (!atomic_load(&g_snap_cap_done[c]) && clock_gettime_nsec_np(CLOCK_MONOTONIC) < deadline_ns) {
            usleep(500);
        }
        if (!atomic_load(&g_snap_cap_done[c])) {
            for (uint32_t k = 0; k < VPHONE_MAX_AP_CPUS; k++) atomic_store(&g_snap_cap_req[k], 0);
            fail_reason = "active vCPU timed out capturing snapshot state";
            rc = -1;
            break;
        }
    }

    /* 1. Flush blk & clone disk.img, nvram.bin, and SEPStorage (propagating errors) */
    if (rc == 0 && vphone_hv_g_pci) {
        if (vphone_pci_flush_blk(vphone_hv_g_pci) != 0) {
            fail_reason = "virtio-blk flush failed";
            rc = -1;
        }
        if (rc == 0 && !vphone_hv_g_external_disk_snapshot && vphone_hv_g_disk_path && vphone_hv_g_disk_path[0]) {
            char rdisk[1280];
            snprintf(rdisk, sizeof(rdisk), "%s/disk.img", tmp_dir);
            if (vphone_snap_clone_or_copy_file(vphone_hv_g_disk_path, rdisk) != 0) {
                fail_reason = "disk.img clone failed";
                rc = -1;
            }
        }
        if (rc == 0 && vphone_hv_g_nvram_path && vphone_hv_g_nvram_path[0] && access(vphone_hv_g_nvram_path, R_OK) == 0) {
            char rnv[1280];
            snprintf(rnv, sizeof(rnv), "%s/nvram.base", tmp_dir);
            if (vphone_snap_clone_or_copy_file(vphone_hv_g_nvram_path, rnv) != 0) {
                fail_reason = "nvram.bin clone failed";
                rc = -1;
            }
        }
        char sstor_eff[1024];
        snap_resolve_sep_storage_path(sstor_eff, sizeof(sstor_eff));
        if (rc == 0 && sstor_eff[0] && access(sstor_eff, R_OK) == 0) {
            char sbase[1280];
            snprintf(sbase, sizeof(sbase), "%s/sep_storage.base", tmp_dir);
            if (vphone_snap_clone_or_copy_file(sstor_eff, sbase) != 0) {
                fail_reason = "SEPStorage clone failed";
                rc = -1;
            }
        }
        if (rc == 0) {
            char pcip[1280];
            snprintf(pcip, sizeof(pcip), "%s/pci.bin", tmp_dir);
            if (vphone_pci_save_state(vphone_hv_g_pci, pcip) != 0) {
                fail_reason = "PCI state save failed";
                rc = -1;
            }
        }
    }

    /* 2. Save PG + IOSFC (finishSuspend consumes PGDevice; rebuilt fresh before resuming) */
    bool pg_suspended = false;
    char saved_pgp[1280] = {0}, saved_iop[1280] = {0};
    if (rc == 0) {
        vphone_hv_pg_wrlock();
        if (vphone_hv_g_pg) {
            snprintf(saved_pgp, sizeof(saved_pgp), "%s/pg.bin", tmp_dir);
            snprintf(saved_iop, sizeof(saved_iop), "%s/iosfc.bin", tmp_dir);
            pg_suspended = true;
            if (vphone_pg_save_state(vphone_hv_g_pg, saved_pgp, saved_iop) != 0) {
                fail_reason = "PG/IOSFC state save failed";
                rc = -1;
            }
        }
        vphone_hv_pg_unlock();
    }

    /* 3. Save SEP */
    if (rc == 0 && vphone_hv_g_sep && atomic_load(&vphone_hv_g_use_sep) != 0) {
        if (vphone_sep_save_snapshot(vphone_hv_g_sep, tmp_dir) != 0) {
            fail_reason = "SEP snapshot save failed";
            rc = -1;
        }
    }

    /* 4. Save RAM sparsely (O_CREAT|O_EXCL|O_NOFOLLOW, 0600), or invoke caller's quiesced RAM callback */
    if (rc == 0 && ram_cb && vphone_hv_g_ram && vphone_hv_g_dram_size > 0) {
        if (ram_cb(vphone_hv_g_ram, vphone_hv_g_dram_size, tmp_dir, ram_cb_ctx) != 0) {
            fail_reason = "external RAM snapshot callback failed";
            rc = -1;
        }
    } else if (rc == 0 && !skip_ram_dump && vphone_hv_g_ram && vphone_hv_g_dram_size > 0) {
        char ramp[1280];
        snprintf(ramp, sizeof(ramp), "%s/ram.base", tmp_dir);
        int fd = open(ramp, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0600);
        if (fd < 0) { fail_reason = "open ram.base failed"; rc = -1; }
        else if (ftruncate(fd, (off_t)vphone_hv_g_dram_size) != 0) { fail_reason = "ftruncate ram.base failed"; rc = -1; close(fd); }
        else {
            const size_t pg_sz = VPHONE_PAGE_SZ;
            for (uint64_t off = 0; off < vphone_hv_g_dram_size; off += pg_sz) {
                const uint64_t *qw = (const uint64_t *)(vphone_hv_g_ram + off);
                uint64_t acc = 0ULL;
                for (size_t i = 0; i < pg_sz / 8U; i += 4U) {
                    acc |= qw[i] | qw[i + 1U] | qw[i + 2U] | qw[i + 3U];
                    if (acc != 0ULL) break;
                }
                if (acc != 0ULL) {
                    if (pwrite(fd, vphone_hv_g_ram + off, pg_sz, (off_t)off) != (ssize_t)pg_sz) {
                        fail_reason = "pwrite ram.base failed";
                        rc = -1;
                        break;
                    }
                }
            }
            if (rc == 0 && fsync(fd) != 0) { fail_reason = "fsync ram.base failed"; rc = -1; }
            close(fd);
        }
    }

    /* 5. Save AP header + GIC + PL011 + PL061 (O_CREAT|O_EXCL|O_NOFOLLOW, 0600 + fsync) */
    if (rc == 0) {
        ap_snap_hdr_t *hdr = calloc(1, sizeof(*hdr));
        if (!hdr) { fail_reason = "OOM allocating ap_snap_hdr_t"; rc = -1; }
        else {
            hdr->magic = VPHONE_SNAP_MAGIC;
            hdr->version = VPHONE_SNAP_VERSION;
            hdr->hdr_size = (uint32_t)sizeof(*hdr);
            hdr->vctx_size = (uint32_t)sizeof(vphone_hv_vmm_ctx_t);
            hdr->vcpu_size = (uint32_t)sizeof(vphone_hv_vcpu_arch_snap_t);
            size_t osb_len = sizeof(hdr->host_os_build) - 1;
            (void)sysctlbyname("kern.osversion", hdr->host_os_build, &osb_len, NULL, 0);
            hdr->host_hw_regs = vphone_hv_snap_current_hw_regs_mask();
            hdr->num_cpus = vphone_hv_g_smp_cpus;
            hdr->use_sep = (uint32_t)atomic_load(&vphone_hv_g_use_sep);
            hdr->ac_power_only = vphone_hv_g_ac_power_only ? 1U : 0U;
            hdr->dram_size = vphone_hv_g_dram_size;
            hdr->width = vphone_hv_g_width;
            hdr->height = vphone_hv_g_height;
            hdr->ppi = vphone_hv_g_ppi;
            hdr->scale = vphone_hv_g_scale;
            if (vphone_hv_g_active_vctx) hdr->vctx = *vphone_hv_g_active_vctx;
            hdr->s3_desc_cnt = vphone_hv_g_s3_desc_cnt;
            memcpy(hdr->s3_descs, vphone_hv_g_s3_descs, sizeof(hdr->s3_descs));
            hdr->sep_ie_pulsed = atomic_load(&vphone_hv_g_sep_ie_pulsed);
            {
                int vcnt = 0;
                size_t vn = vphone_hv_trap_save_vbar(hdr->vbar_buf, sizeof(hdr->vbar_buf), &vcnt);
                hdr->vbar_hook_cnt = vcnt;
                hdr->vbar_bytes = (vn <= sizeof(hdr->vbar_buf)) ? (uint32_t)vn : 0U;
                size_t an = vphone_hv_mmio_save_aes(hdr->aes_buf, sizeof(hdr->aes_buf));
                hdr->aes_bytes = (an <= sizeof(hdr->aes_buf)) ? (uint32_t)an : 0U;
            }
            for (uint32_t i = 0; i < ROOT_EPOCH_SZ; i++)
                hdr->is_nested_pmap[i] = atomic_load_explicit(&vphone_hv_g_is_nested_pmap[i], memory_order_acquire);
            for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) {
                hdr->gxf[c] = vphone_hv_g_cpu_ctxs[c].gxf;
                hdr->pending_op[c] = vphone_hv_g_cpu_ctxs[c].pending_op;
                hdr->pending_x0[c] = vphone_hv_g_cpu_ctxs[c].pending_x0;
                hdr->pending_x1[c] = vphone_hv_g_cpu_ctxs[c].pending_x1;
                hdr->pending_x2[c] = vphone_hv_g_cpu_ctxs[c].pending_x2;
                hdr->pending_x16[c] = vphone_hv_g_cpu_ctxs[c].pending_x16;
                hdr->vcpus[c] = g_snap_cap_buf[c];
            }
            void *gic_buf = NULL; size_t gic_sz = 0;
            hv_gic_state_t gs = hv_gic_state_create();
            if (!gs) {
                fail_reason = "hv_gic_state_create failed";
                rc = -1;
            } else {
                if (hv_gic_state_get_size(gs, &gic_sz) != HV_SUCCESS || gic_sz == 0) {
                    fail_reason = "hv_gic_state_get_size failed";
                    rc = -1;
                } else {
                    gic_buf = malloc(gic_sz);
                    if (!gic_buf || hv_gic_state_get_data(gs, gic_buf) != HV_SUCCESS) {
                        fail_reason = "hv_gic_state_get_data failed";
                        rc = -1;
                    }
                }
                os_release(gs);
            }
            hdr->gic_size = (uint32_t)gic_sz;
            if (rc != 0) { free(gic_buf); free(hdr); hdr = NULL; }
            if (hdr) {
            uint8_t pl011_buf[128], pl061_buf[128];
            size_t pl011_sz = sizeof(pl011_buf), pl061_sz = sizeof(pl061_buf);
            if (!vphone_hv_g_pl011 || vphone_pl011_save_state(vphone_hv_g_pl011, pl011_buf, &pl011_sz) != 0) pl011_sz = 0;
            if (!vphone_hv_g_pl061 || vphone_pl061_save_state(vphone_hv_g_pl061, pl061_buf, &pl061_sz) != 0) pl061_sz = 0;
            hdr->pl011_size = (uint32_t)pl011_sz;
            hdr->pl061_size = (uint32_t)pl061_sz;

            size_t trap_ext_sz = vphone_hv_trap_save_ext(NULL, 0);
            void *trap_ext_buf = trap_ext_sz ? malloc(trap_ext_sz) : NULL;
            if (trap_ext_buf) trap_ext_sz = vphone_hv_trap_save_ext(trap_ext_buf, trap_ext_sz);
            size_t shadow_l2_sz = vphone_shadow_save_shared_l2(NULL, 0);
            void *shadow_l2_buf = shadow_l2_sz ? malloc(shadow_l2_sz) : NULL;
            if (shadow_l2_buf) shadow_l2_sz = vphone_shadow_save_shared_l2(shadow_l2_buf, shadow_l2_sz);
            size_t mmio_ext_sz = vphone_hv_mmio_save_ext(NULL, 0);
            void *mmio_ext_buf = mmio_ext_sz ? malloc(mmio_ext_sz) : NULL;
            if (mmio_ext_buf) mmio_ext_sz = vphone_hv_mmio_save_ext(mmio_ext_buf, mmio_ext_sz);
            uint8_t power_buf[64];
            size_t power_sz = sizeof(power_buf);
            if (!vphone_hv_g_power || vphone_pci_power_save_state(vphone_hv_g_power, power_buf, &power_sz) != 0) power_sz = 0;

            hdr->trap_ext_size = (uint32_t)trap_ext_sz;
            hdr->shadow_l2_size = (uint32_t)shadow_l2_sz;
            hdr->mmio_ext_size = (uint32_t)mmio_ext_sz;
            hdr->power_size = (uint32_t)power_sz;
            hdr->sv_buf_size = (uint32_t)sizeof(vphone_hv_g_sv_buf);
            hdr->bmeas_buf_size = (uint32_t)sizeof(vphone_hv_g_bmeas_buf);
            {
                char sp[1280]; struct stat st;
                if (skip_ram_dump) hdr->snap_flags |= VPHONE_SNAP_FLAG_EXTERNAL_RAM;
                if (vphone_hv_g_external_disk_snapshot) {
                    hdr->snap_flags |= VPHONE_SNAP_FLAG_EXTERNAL_DISK;
                    hdr->disk_size = vphone_pci_get_blk_size(vphone_hv_g_pci);
                } else {
                    snprintf(sp, sizeof(sp), "%s/disk.img", tmp_dir);
                    if (lstat(sp, &st) == 0) hdr->disk_size = (uint64_t)st.st_size;
                }
                snprintf(sp, sizeof(sp), "%s/nvram.base", tmp_dir);
                if (lstat(sp, &st) == 0) hdr->nvram_size = (uint64_t)st.st_size;
                snprintf(sp, sizeof(sp), "%s/sep_storage.base", tmp_dir);
                if (lstat(sp, &st) == 0) hdr->sep_storage_size = (uint64_t)st.st_size;
                snprintf(sp, sizeof(sp), "%s/pg.bin", tmp_dir);
                if (lstat(sp, &st) == 0) hdr->pg_size = (uint64_t)st.st_size;
                snprintf(sp, sizeof(sp), "%s/iosfc.bin", tmp_dir);
                if (lstat(sp, &st) == 0) hdr->iosfc_size = (uint64_t)st.st_size;
                snprintf(sp, sizeof(sp), "%s/pci.bin", tmp_dir);
                if (lstat(sp, &st) == 0) hdr->pci_size = (uint64_t)st.st_size;
                snprintf(sp, sizeof(sp), "%s/sep.bin", tmp_dir);
                if (lstat(sp, &st) == 0) hdr->sep_size = (uint64_t)st.st_size;
            }

            char ap_path[1280];
            snprintf(ap_path, sizeof(ap_path), "%s/ap.bin", tmp_dir);
            int ap_fd = open(ap_path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0600);
            FILE *f = (ap_fd >= 0) ? fdopen(ap_fd, "wb") : NULL;
            if (!f) {
                if (ap_fd >= 0) close(ap_fd);
                fail_reason = "open ap.bin failed";
                rc = -1;
            } else {
                bool ok = (fwrite(hdr, 1, sizeof(*hdr), f) == sizeof(*hdr)) &&
                          (gic_sz == 0 || fwrite(gic_buf, 1, gic_sz, f) == gic_sz) &&
                          (pl011_sz == 0 || fwrite(pl011_buf, 1, pl011_sz, f) == pl011_sz) &&
                          (pl061_sz == 0 || fwrite(pl061_buf, 1, pl061_sz, f) == pl061_sz) &&
                          (trap_ext_sz == 0 || fwrite(trap_ext_buf, 1, trap_ext_sz, f) == trap_ext_sz) &&
                          (shadow_l2_sz == 0 || fwrite(shadow_l2_buf, 1, shadow_l2_sz, f) == shadow_l2_sz) &&
                          (mmio_ext_sz == 0 || fwrite(mmio_ext_buf, 1, mmio_ext_sz, f) == mmio_ext_sz) &&
                          (power_sz == 0 || fwrite(power_buf, 1, power_sz, f) == power_sz) &&
                          (fwrite(vphone_hv_g_sv_buf, 1, sizeof(vphone_hv_g_sv_buf), f) == sizeof(vphone_hv_g_sv_buf)) &&
                          (fwrite(vphone_hv_g_bmeas_buf, 1, sizeof(vphone_hv_g_bmeas_buf), f) == sizeof(vphone_hv_g_bmeas_buf)) &&
                          (fflush(f) == 0) &&
                          (fsync(fileno(f)) == 0);
                if (fclose(f) != 0) ok = false;
                if (!ok) { fail_reason = "write/fsync ap.bin failed"; rc = -1; }
            }
            if (rc == 0 && vphone_hv_phyrw_save_snapshot(tmp_dir) != 0) {
                fail_reason = "write kernel_info.bin failed";
                rc = -1;
            }
            free(trap_ext_buf); free(shadow_l2_buf); free(mmio_ext_buf);
            free(gic_buf);
            free(hdr);
            }
        }
    }

    /* 6. Atomically publish tmp_dir -> norm_dir (preserving existing snapshot on failure) */
    if (rc == 0) {
        if (vphone_snap_publish_dir(tmp_dir, norm_dir, overwrite) != 0) {
            fail_reason = "atomic publish of snapshot dir failed";
            rc = -1;
        } else {
            snprintf(saved_pgp, sizeof(saved_pgp), "%s/pg.bin", norm_dir);
            snprintf(saved_iop, sizeof(saved_iop), "%s/iosfc.bin", norm_dir);
        }
    }

    bool stay_paused = (keep_paused_for_exit && rc == 0);
    /* 7. Rebuild fresh PGDevice under g_pg_lock (unless staying paused for clean exit) */
    if (pg_suspended && !stay_paused) {
        vphone_hv_pg_wrlock();
        void *saved_ml = NULL, *saved_cb = NULL, *saved_fcb = NULL, *saved_fcb_ctx = NULL;
        bool saved_vis = false;
        if (vphone_hv_g_pg) {
            vphone_pg_extract_ui_state(vphone_hv_g_pg, &saved_ml, &saved_cb, &saved_vis, &saved_fcb, &saved_fcb_ctx);
            vphone_pg_destroy(vphone_hv_g_pg);
            vphone_hv_g_pg = NULL;
        }
        if (saved_pgp[0] && access(saved_pgp, R_OK) == 0 &&
            saved_iop[0] && access(saved_iop, R_OK) == 0) {
            vphone_hv_g_pg = vphone_pg_create_restore(
                vphone_hv_g_ram, vphone_hv_g_dram_base, vphone_hv_g_dram_size,
                vphone_hv_g_width, vphone_hv_g_height, vphone_hv_g_ppi, vphone_hv_g_scale, vphone_hv_g_refresh_hz,
                vphone_hv_g_shader_cache_path,
                vphone_hv_spi_cb, NULL, saved_pgp, saved_iop);
            if (vphone_hv_g_pg) {
                vphone_pg_apply_ui_state(vphone_hv_g_pg, saved_ml, saved_cb, saved_vis, saved_fcb, saved_fcb_ctx);
                vphone_ui_rebind_pg(vphone_hv_g_pg);
                saved_ml = saved_cb = NULL;
            } else {
                fail_reason = "failed to rebuild ParavirtualizedGraphics device after snapshot save";
                rc = -1;
            }
        }
        if (saved_ml || saved_cb) vphone_pg_apply_ui_state(NULL, saved_ml, saved_cb, false, NULL, NULL);
        vphone_hv_pg_unlock();
    }

    if (rc != 0) {
        (void)vphone_snap_remove_tree(tmp_dir);
    }

    if (!stay_paused) {
        if (usb_quiesced && vphone_hv_g_usb) vphone_usb_resume(vphone_hv_g_usb);
        if (pci_quiesced && vphone_hv_g_pci) vphone_pci_resume_workers(vphone_hv_g_pci);
        if (vphone_hv_g_power) vphone_pci_power_flush_pending(vphone_hv_g_power);
        atomic_store_explicit(&vphone_hv_g_snap_input_blocked, false, memory_order_release);
        if (!was_paused) {
            if (vphone_hv_g_sep) vphone_sep_resume(vphone_hv_g_sep);
            vphone_hv_vcpu_resume_user();
        }
    } else {
        /* Release host mutexes for clean shutdown teardown while vCPUs/SEP stay paused */
        if (usb_quiesced && vphone_hv_g_usb) vphone_usb_resume(vphone_hv_g_usb);
        if (pci_quiesced && vphone_hv_g_pci) vphone_pci_resume_workers(vphone_hv_g_pci);
    }
    if (rc != 0) vphone_hv_set_err(err_buf, err_cap, fail_reason);
    return rc;
}

static void vcpu_park_if_paused(vphone_hv_ap_cpu_t *cpu) {
    if (!atomic_load_explicit(&g_pause_requested, memory_order_acquire)) return;
    vcpu_capture_regs(cpu);
    pthread_mutex_lock(&g_pause_lock);
    atomic_store_explicit(&g_ap_parked[cpu->cpu_id], 1, memory_order_release);
    pthread_cond_broadcast(&g_pause_cv);
    while (!atomic_load_explicit(&vphone_hv_g_wd_fired, memory_order_acquire) &&
           !atomic_load_explicit(&vphone_hv_g_clean_exit, memory_order_acquire) &&
           (g_user_paused || g_gdb_halted || g_remap_pause_depth > 0U)) {
        if (!g_user_paused && g_remap_pause_depth == 0U && g_step_req && g_step_cpu == cpu->cpu_id) break;
        if (atomic_exchange_explicit(&g_snap_cap_req[cpu->cpu_id], 0, memory_order_acq_rel) != 0) {
            vphone_hv_snap_capture_vcpu_arch(cpu->vcpu, &g_snap_cap_buf[cpu->cpu_id]);
            atomic_store_explicit(&g_snap_cap_done[cpu->cpu_id], 1, memory_order_release);
            continue;
        }
        pthread_cond_wait(&g_pause_cv, &g_pause_lock);
    }
    atomic_store_explicit(&g_ap_parked[cpu->cpu_id], 0, memory_order_release);
    if (cpu->gdb_regs_dirty) vcpu_apply_regs_locked(cpu);
    bool do_step = (!g_user_paused && g_remap_pause_depth == 0U && g_step_req && g_step_cpu == cpu->cpu_id &&
                    !atomic_load_explicit(&vphone_hv_g_wd_fired, memory_order_acquire) &&
                    !atomic_load_explicit(&vphone_hv_g_clean_exit, memory_order_acquire));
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
    int want = (g_user_paused || g_gdb_halted || g_remap_pause_depth > 0U) ? 1 : 0;
    atomic_store_explicit(&g_pause_requested, want, memory_order_release);
    pthread_cond_broadcast(&g_pause_cv);
}

void vphone_hv_vcpu_enter_remap_trap(void) {
    if (vphone_hv_t_cpu && vphone_hv_t_cpu->cpu_id < VPHONE_MAX_AP_CPUS) {
        atomic_store_explicit(&g_ap_in_remap_trap[vphone_hv_t_cpu->cpu_id], 1, memory_order_seq_cst);
        pthread_mutex_lock(&g_pause_lock);
        pthread_cond_broadcast(&g_pause_cv);
        pthread_mutex_unlock(&g_pause_lock);
    }
}

void vphone_hv_vcpu_leave_remap_trap(void) {
    if (vphone_hv_t_cpu && vphone_hv_t_cpu->cpu_id < VPHONE_MAX_AP_CPUS)
        atomic_store_explicit(&g_ap_in_remap_trap[vphone_hv_t_cpu->cpu_id], 0, memory_order_release);
}

void vphone_hv_vcpu_pause_peers_for_remap(void) {
    uint32_t self_id = vphone_hv_t_cpu ? vphone_hv_t_cpu->cpu_id : UINT32_MAX;
    pthread_mutex_lock(&g_pause_lock);
    g_remap_pause_depth++;
    vmm_update_pause_flag_locked();
    pthread_mutex_unlock(&g_pause_lock);
    vphone_hv_kick_all_ap();
    pthread_mutex_lock(&g_pause_lock);
    for (int iter = 0; iter < 400; iter++) {
        if (atomic_load_explicit(&vphone_hv_g_wd_fired, memory_order_acquire) ||
            atomic_load_explicit(&vphone_hv_g_clean_exit, memory_order_acquire)) break;
        bool all_quiescent = true;
        for (uint32_t c = 0; c < vphone_hv_g_smp_cpus; c++) {
            if (c == self_id || !atomic_load_explicit(&vphone_hv_g_ap_active[c], memory_order_acquire)) continue;
            if (!atomic_load_explicit(&g_ap_parked[c], memory_order_acquire) &&
                !atomic_load_explicit(&g_ap_in_remap_trap[c], memory_order_acquire)) {
                all_quiescent = false;
                break;
            }
        }
        if (all_quiescent) break;
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        ts.tv_nsec += 2000000L;
        if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
        pthread_cond_timedwait(&g_pause_cv, &g_pause_lock, &ts);
        pthread_mutex_unlock(&g_pause_lock);
        vphone_hv_kick_all_ap();
        pthread_mutex_lock(&g_pause_lock);
    }
    pthread_mutex_unlock(&g_pause_lock);
}

void vphone_hv_vcpu_resume_peers_after_remap(void) {
    pthread_mutex_lock(&g_pause_lock);
    if (g_remap_pause_depth > 0U) g_remap_pause_depth--;
    vmm_update_pause_flag_locked();
    pthread_mutex_unlock(&g_pause_lock);
}

static void vmm_wait_all_active_parked(void) {
    atomic_store_explicit(&g_pause_requested, 1, memory_order_release);
    vphone_hv_kick_all_ap();
    pthread_mutex_lock(&g_pause_lock);
    for (int iter = 0; iter < 400; iter++) {
        if (atomic_load_explicit(&vphone_hv_g_wd_fired, memory_order_acquire) ||
            atomic_load_explicit(&vphone_hv_g_clean_exit, memory_order_acquire)) break;
        bool all_parked = true;
        for (uint32_t c = 0; c < vphone_hv_g_smp_cpus; c++) {
            if (atomic_load_explicit(&vphone_hv_g_ap_active[c], memory_order_acquire) &&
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
        vphone_hv_kick_all_ap();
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
    if ((addr >> 60) == 0x4ULL) {
        uint64_t raw_pa = addr & 0x0fffffffffffffffULL;
        return vphone_hv_valid_dram(raw_pa, 1) ? raw_pa : 0;
    }
    if (cpu_id >= vphone_hv_g_smp_cpus) return 0;
    pthread_mutex_lock(&g_pause_lock);
    vphone_gdb_vcpu_regs_t r = vphone_hv_g_cpu_ctxs[cpu_id].gdb_regs;
    pthread_mutex_unlock(&g_pause_lock);
    if (r.valid && (r.sctlr_el1 & 1ULL)) {
        return vphone_hv_va_to_pa_tcr(((addr >> 55) & 1ULL) ? r.ttbr1_el1 : r.ttbr0_el1, r.tcr_el1, addr);
    }
    if (vphone_hv_valid_dram(addr, 1)) return addr;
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
    for (uint32_t c = 0; c < vphone_hv_g_smp_cpus && n < max_cpus; c++) {
        if (atomic_load_explicit(&vphone_hv_g_ap_active[c], memory_order_acquire)) out_cpu_ids[n++] = c;
    }
    return n;
}

static bool gdb_op_read_regs(uint32_t cpu_id, vphone_gdb_vcpu_regs_t *out, void *ctx) {
    (void)ctx;
    if (!out || cpu_id >= vphone_hv_g_smp_cpus) return false;
    pthread_mutex_lock(&g_pause_lock);
    bool ok = vphone_hv_g_cpu_ctxs[cpu_id].gdb_regs.valid;
    if (ok) *out = vphone_hv_g_cpu_ctxs[cpu_id].gdb_regs;
    pthread_mutex_unlock(&g_pause_lock);
    return ok;
}

static bool gdb_op_write_regs(uint32_t cpu_id, const vphone_gdb_vcpu_regs_t *in, void *ctx) {
    (void)ctx;
    if (!in || cpu_id >= vphone_hv_g_smp_cpus) return false;
    pthread_mutex_lock(&g_pause_lock);
    if (!vphone_hv_g_cpu_ctxs[cpu_id].gdb_regs.valid) { pthread_mutex_unlock(&g_pause_lock); return false; }
    vphone_hv_g_cpu_ctxs[cpu_id].gdb_regs = *in;
    vphone_hv_g_cpu_ctxs[cpu_id].gdb_regs.valid = true;
    vphone_hv_g_cpu_ctxs[cpu_id].gdb_regs_dirty = true;
    pthread_mutex_unlock(&g_pause_lock);
    return true;
}

static bool gdb_op_read_mem(uint32_t cpu_id, uint64_t addr, uint8_t *buf, size_t len, void *ctx) {
    (void)ctx;
    if (!vphone_hv_g_ram || !buf) return false;
    size_t done = 0;
    while (done < len) {
        uint64_t cur = addr + done;
        size_t pgoff = (size_t)(cur & (VPHONE_PAGE_SZ - 1ULL));
        size_t chunk = VPHONE_PAGE_SZ - pgoff;
        if (chunk > len - done) chunk = len - done;
        uint64_t pa = gdb_resolve_addr_pa(cpu_id, cur);
        if (!vphone_hv_valid_dram(pa, chunk)) return false;
        memcpy(buf + done, vphone_hv_g_ram + (pa - vphone_hv_g_dram_base), chunk);
        done += chunk;
    }
    return true;
}

static bool gdb_op_write_mem(uint32_t cpu_id, uint64_t addr, const uint8_t *buf, size_t len, void *ctx) {
    (void)ctx;
    if (!vphone_hv_g_ram || !buf) return false;
    size_t done = 0;
    while (done < len) {
        uint64_t cur = addr + done;
        size_t pgoff = (size_t)(cur & (VPHONE_PAGE_SZ - 1ULL));
        size_t chunk = VPHONE_PAGE_SZ - pgoff;
        if (chunk > len - done) chunk = len - done;
        uint64_t pa = gdb_resolve_addr_pa(cpu_id, cur);
        if (!vphone_hv_valid_dram(pa, chunk) || !vphone_hv_boot_ensure_ram_writable(pa, chunk)) return false;
        uint8_t *dst = vphone_hv_g_ram + (pa - vphone_hv_g_dram_base);
        memcpy(dst, buf + done, chunk);
        sys_icache_invalidate(dst, chunk);
        done += chunk;
    }
    return true;
}

static bool gdb_op_set_sw_bp(uint32_t cpu_id, uint64_t addr, void *ctx) {
    (void)ctx;
    if (!vphone_hv_g_ram || (addr & 3ULL)) return false;
    uint64_t pa = gdb_resolve_addr_pa(cpu_id, addr);
    if (!vphone_hv_valid_dram(pa, 4)) return false;
    pthread_mutex_lock(&g_bp_lock);
    int free_idx = -1;
    for (uint32_t i = 0; i < MAX_SW_BPS; i++) {
        if (g_sw_bps[i].used && g_sw_bps[i].pa == pa) { pthread_mutex_unlock(&g_bp_lock); return true; }
        if (!g_sw_bps[i].used && free_idx < 0) free_idx = (int)i;
    }
    if (free_idx < 0 || !vphone_hv_boot_ensure_ram_writable(pa, 4)) {
        pthread_mutex_unlock(&g_bp_lock);
        return false;
    }
    uint8_t *p = vphone_hv_g_ram + (pa - vphone_hv_g_dram_base);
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
    if (!vphone_hv_g_ram || (addr & 3ULL)) return false;
    uint64_t pa = gdb_resolve_addr_pa(cpu_id, addr);
    pthread_mutex_lock(&g_bp_lock);
    for (uint32_t i = 0; i < MAX_SW_BPS; i++) {
        if (g_sw_bps[i].used && g_sw_bps[i].pa == pa) {
            if (vphone_hv_valid_dram(pa, 4) && vphone_hv_boot_ensure_ram_writable(pa, 4)) {
                uint8_t *p = vphone_hv_g_ram + (pa - vphone_hv_g_dram_base);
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
    if (!vphone_hv_g_ram) return;
    pthread_mutex_lock(&g_bp_lock);
    for (uint32_t i = 0; i < MAX_SW_BPS; i++) {
        if (g_sw_bps[i].used && vphone_hv_valid_dram(g_sw_bps[i].pa, 4) &&
            vphone_hv_boot_ensure_ram_writable(g_sw_bps[i].pa, 4)) {
            uint8_t *p = vphone_hv_g_ram + (g_sw_bps[i].pa - vphone_hv_g_dram_base);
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
    atomic_store_explicit(&vphone_hv_g_wd_fired, 1, memory_order_release);
    pthread_mutex_lock(&g_pause_lock);
    pthread_cond_broadcast(&g_pause_cv);
    pthread_mutex_unlock(&g_pause_lock);
    vphone_hv_kick_all_ap();
}

const vphone_gdb_ops_t *vphone_hv_vcpu_get_gdb_ops(void) {
    static const vphone_gdb_ops_t gops = {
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
    return &gops;
}

/* A peer changed a page table that this CPU may run with. A CPU inside GXF does this when it leaves. */
static void vcpu_sync_after_kick(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu) {
    const vphone_hv_gxf_state_t *gxf = &vphone_hv_t_cpu->gxf;
    if (gxf->guarded || !gxf->active_shadow_guest_l1) return;
    uint8_t tlbi_k = TLBI_NONE; uint64_t tlbi_va = 0;
    vphone_hv_sync_cpu_shadow_incremental(vphone_hv_t_cpu, gxf->active_shadow_guest_l1, &tlbi_k, &tlbi_va);
    if (tlbi_k == TLBI_NONE) return;
    uint64_t pc = 0;
    hv_vcpu_get_reg(vcpu, HV_REG_PC, &pc);
    vphone_hv_arm_tlbi_or_jump(vctx, vcpu, tlbi_k, tlbi_va, pc);
}

void vphone_hv_ap_vcpu_run(uint32_t cpu_id, hv_vcpu_t vcpu, hv_vcpu_exit_t *ex, uint64_t entry_pa, uint64_t ctx_id, void *user_ctx) {
    vphone_hv_qos_apply_vcpu(cpu_id);
    const bool track_requests = vphone_hv_qos_tracks_vphoned();
    vphone_hv_qos_activity_t activity = {0};
    vphone_hv_vmm_ctx_t *vctx = (vphone_hv_vmm_ctx_t *)user_ctx;
    vphone_hv_t_cpu = &vphone_hv_g_cpu_ctxs[cpu_id]; vphone_hv_t_cpu->cpu_id = cpu_id; vphone_hv_t_cpu->vcpu = vcpu; vphone_hv_t_cpu->ex = ex;
    memset(&vphone_hv_t_cpu->gxf, 0, sizeof(vphone_hv_t_cpu->gxf));
    memset(&vphone_hv_t_cpu->gdb_regs, 0, sizeof(vphone_hv_t_cpu->gdb_regs));
    vphone_hv_t_cpu->gdb_regs_dirty = false;
    vphone_hv_t_cpu->stepping = false;
    vphone_hv_t_cpu->gxf.virt_pan = 1; vphone_hv_t_cpu->gxf.normal_sprr_perm_el0 = 0x2010002030100000ULL; vphone_hv_t_cpu->gxf.normal_sprr_perm_el1 = 0x2020a52a302abaf5ULL;
    vphone_hv_t_cpu->gxf.sprr_perm_el0 = vphone_hv_t_cpu->gxf.normal_sprr_perm_el0; vphone_hv_t_cpu->gxf.sprr_perm_el1 = vphone_hv_t_cpu->gxf.normal_sprr_perm_el1;
    vphone_hv_t_cpu->gxf.hw_sprr0 = vphone_hv_t_cpu->gxf.normal_sprr_perm_el0; vphone_hv_t_cpu->gxf.hw_sprr1 = vphone_hv_t_cpu->gxf.normal_sprr_perm_el1;
    vphone_hv_t_cpu->pending_op = 0;
    vphone_hv_t_cpu->hw_dbgwvr2_valid = false;
    vphone_hv_t_cpu->hw_dbgwvr2 = 0ULL;
    if (++vphone_hv_t_cpu->asid_tlb_epoch == 0U) {
        memset(vphone_hv_t_cpu->asid_tlb_state, 0, sizeof(vphone_hv_t_cpu->asid_tlb_state));
        vphone_hv_t_cpu->asid_tlb_epoch = 1U;
    }
    vphone_hv_t_cpu->asid_arena_gen = vphone_hv_t_cpu->shadow ? vphone_shadow_arena_gen(vphone_hv_t_cpu->shadow) : 0ULL;
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_CPACR_EL1, 0x300000ULL);
    if (vphone_hv_g_has_afsr0) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AFSR0_EL1, 0ULL);
    else if (vphone_hv_g_has_mdccint) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MDCCINT_EL1, 0ULL);
    else if (vphone_hv_amair_backs_aspsr()) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AMAIR_EL1, 0ULL);
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AFSR1_EL1, 0ULL);
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_CONTEXTIDR_EL1, 0ULL);
    if (vphone_hv_amair_backs_sprr1()) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AMAIR_EL1, vphone_hv_t_cpu->gxf.normal_sprr_perm_el1);
    if (vphone_hv_g_has_dbg45) {
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBVR4_EL1, 0ULL);
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBVR5_EL1, 0ULL);
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBCR4_EL1, 0ULL);
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBCR5_EL1, 0ULL);
    }
    if (__builtin_available(macOS 15.2, *)) {
        if (vphone_hv_scxt1_backs_sprr1())
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCXTNUM_EL1, vphone_hv_t_cpu->gxf.normal_sprr_perm_el1);
        else if (vphone_hv_g_has_csv2_2 || vphone_hv_g_has_scxtnum1)
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCXTNUM_EL1, 0ULL);
        if (vphone_hv_g_has_csv2_2 || vphone_hv_g_has_scxtnum0)
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCXTNUM_EL0, vphone_hv_t_cpu->gxf.normal_sprr_perm_el0);
    }
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGWVR2_EL1, 0ULL);
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGWVR3_EL1, 0ULL);
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGWCR2_EL1, 0ULL);
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGWCR3_EL1, 0ULL);
    vphone_hv_sync_fast_vcpu_state(cpu_id, &vphone_hv_t_cpu->gxf);
    if (cpu_id > 0 && entry_pa) { hv_vcpu_set_reg(vcpu, HV_REG_PC, entry_pa); hv_vcpu_set_reg(vcpu, HV_REG_X0, ctx_id); hv_vcpu_set_reg(vcpu, HV_REG_CPSR, 0x3c5); }
    if (vphone_hv_g_boot_cntvct != 0ULL) {
        (void)hv_vcpu_set_vtimer_offset(vcpu, vphone_hv_g_boot_cntvct);
    }
    uint64_t vtimer_off = 0ULL;
    (void)hv_vcpu_get_vtimer_offset(vcpu, &vtimer_off);
    uint32_t wfi_streak = 0U;
    bool sync_owed = false; /* A pause came with the last kick. */
    const bool restored = vphone_hv_g_snap_restoring && g_snap_loaded;
    if (restored) {
        uint32_t expected_cpus = 1U;
        for (uint32_t sc = 1U; sc < vphone_hv_g_smp_cpus && sc < VPHONE_MAX_AP_CPUS; sc++) {
            if (g_snap_loaded->vcpus[sc].active) expected_cpus++;
        }
        if (cpu_id == 0U && vphone_hv_g_smp) {
            for (uint32_t sc = 1U; sc < vphone_hv_g_smp_cpus && sc < VPHONE_MAX_AP_CPUS; sc++) {
                if (g_snap_loaded->vcpus[sc].active) {
                    (void)vphone_smp_handle_psci(vphone_hv_g_smp, 0U, 0xc4000003ULL, sc, g_snap_loaded->vcpus[sc].pc, 0ULL, NULL);
                }
            }
        }
        pthread_mutex_lock(&g_snap_bar_lock);
        g_snap_bar_arrived++;
        if (cpu_id == 0U) {
            while (g_snap_bar_arrived < expected_cpus && !atomic_load(&vphone_hv_g_wd_fired) && !atomic_load(&vphone_hv_g_clean_exit)) {
                struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts);
                ts.tv_nsec += 50000000L;
                if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
                pthread_cond_timedwait(&g_snap_bar_cv, &g_snap_bar_lock, &ts);
            }
            uint64_t max_cntvct = 0;
            for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) {
                if (g_snap_loaded->vcpus[c].active && g_snap_loaded->vcpus[c].saved_cntvct > max_cntvct)
                    max_cntvct = g_snap_loaded->vcpus[c].saved_cntvct;
            }
            g_snap_vtimer_off = mach_absolute_time() - max_cntvct;
            if (g_snap_gic_buf && g_snap_gic_size > 0) {
                hv_return_t gr = hv_gic_set_state(g_snap_gic_buf, g_snap_gic_size);
                if (gr != HV_SUCCESS) {
                    fprintf(stderr, "[VMM] ERROR: hv_gic_set_state failed: 0x%x\n", (unsigned)gr);
                    g_snap_gic_failed = true;
                    vphone_hv_snap_restore_abort();
                    atomic_store(&vphone_hv_g_wd_fired, 1);
                } else {
                    vphone_snap_tx_commit(&vphone_hv_g_snap_tx);
                }
            } else {
                vphone_snap_tx_commit(&vphone_hv_g_snap_tx);
            }
            g_snap_gic_ready = true;
            pthread_cond_broadcast(&g_snap_bar_cv);
        } else {
            pthread_cond_broadcast(&g_snap_bar_cv);
            while (!g_snap_gic_ready && !atomic_load(&vphone_hv_g_wd_fired) && !atomic_load(&vphone_hv_g_clean_exit)) {
                pthread_cond_wait(&g_snap_bar_cv, &g_snap_bar_lock);
            }
        }
        bool gic_err = g_snap_gic_failed;
        pthread_mutex_unlock(&g_snap_bar_lock);
        if (gic_err) {
            return;
        }
        (void)vphone_hv_snapshot_restore_vcpu(vphone_hv_t_cpu, cpu_id);
        (void)hv_vcpu_get_vtimer_offset(vcpu, &vtimer_off);
        pthread_mutex_lock(&g_snap_bar_lock);
        g_snap_vcpus_ready++;
        pthread_cond_broadcast(&g_snap_bar_cv);
        while (g_snap_vcpus_ready < expected_cpus && !atomic_load(&vphone_hv_g_wd_fired) && !atomic_load(&vphone_hv_g_clean_exit)) {
            pthread_cond_wait(&g_snap_bar_cv, &g_snap_bar_lock);
        }
        if (cpu_id == 0U) {
            if (vphone_hv_g_sep && atomic_load(&vphone_hv_g_use_sep) != 0) {
                vphone_sep_resume(vphone_hv_g_sep);
            }
            if (vphone_hv_g_pci) {
                vphone_pci_resume_workers(vphone_hv_g_pci);
                vphone_pci_notify_restored(vphone_hv_g_pci);
            }
            if (vphone_hv_g_power) vphone_pci_power_flush_pending(vphone_hv_g_power);
            g_snap_go = true;
            pthread_cond_broadcast(&g_snap_bar_cv);
        } else {
            while (!g_snap_go && !atomic_load(&vphone_hv_g_wd_fired) && !atomic_load(&vphone_hv_g_clean_exit)) {
                pthread_cond_wait(&g_snap_bar_cv, &g_snap_bar_lock);
            }
        }
        pthread_mutex_unlock(&g_snap_bar_lock);
    }
    vphone_hv_idle_budget_t idle;
    const bool pace_idle = restored && track_requests && vphone_hv_g_smp_cpus == 1U &&
        vphone_hv_qos_init_idle(&idle);
    if (track_requests) {
        activity.dense = pace_idle && idle.permille < 60;
        vphone_hv_qos_register_vcpu(&activity);
    }
    vphone_hv_g_ap_vcpus[cpu_id] = vcpu;
    atomic_store_explicit(&g_ap_parked[cpu_id], 0, memory_order_release);
    atomic_store_explicit(&vphone_hv_g_ap_in_gxf[cpu_id], vphone_hv_t_cpu->gxf.guarded ? 1 : 0, memory_order_release);
    pthread_mutex_lock(&g_wfi_lock);
    atomic_store_explicit(&vphone_hv_g_ap_active[cpu_id], 1, memory_order_seq_cst);
    g_wfi_active_cpus++;
    if (g_wfi_deep_waiters > 0U) pthread_cond_broadcast(&g_wfi_cv);
    pthread_mutex_unlock(&g_wfi_lock);

    /* At low budgets a burst of 32 exits can overshoot an entire period. */
    const unsigned sample_mask = activity.dense ? 7U : 31U;
    for (uint64_t step = 0; !atomic_load(&vphone_hv_g_wd_fired) && !atomic_load(&vphone_hv_g_clean_exit); step++) {
        if (pace_idle && (step & sample_mask) == 0 && !vphone_hv_t_cpu->stepping && !atomic_load(&g_pause_requested)) {
            vphone_hv_qos_pace_idle(&idle,
                vphone_hv_g_pg ? vphone_pg_frame_count(vphone_hv_g_pg) : 0);
        }
        vcpu_park_if_paused(vphone_hv_t_cpu);
        if (atomic_load(&vphone_hv_g_wd_fired) || atomic_load(&vphone_hv_g_clean_exit)) break;
        if (sync_owed && !vphone_hv_t_cpu->stepping) {
            sync_owed = false;
            vcpu_sync_after_kick(vctx, vcpu);
        }
        if (cpu_id == 0 && vphone_hv_g_sep && !atomic_load(&vphone_hv_g_sep_ie_pulsed) && (step & 0x3ffULL) == 0) {
            uint64_t ie1 = 0; hv_gic_get_distributor_reg(HV_GIC_DISTRIBUTOR_REG_GICD_ISENABLER1, &ie1);
            if ((ie1 & (1ULL << 20)) && atomic_exchange(&vphone_hv_g_sep_ie_pulsed, 1) == 0) vphone_sep_repulse_irq(vphone_hv_g_sep);
        }
        uint64_t pre_irq_gen = atomic_load_explicit(&g_irq_gen, memory_order_acquire);
        if (hv_vcpu_run(vcpu) != HV_SUCCESS) break;
        if (ex->reason == HV_EXIT_REASON_CANCELED) {
            wfi_streak = 0U;
            if (atomic_load(&vphone_hv_g_wd_fired) || atomic_load(&vphone_hv_g_clean_exit)) break;
            /* This exit may also stand for the kick of a peer that changed a page table. */
            if (atomic_load_explicit(&g_pause_requested, memory_order_acquire)) sync_owed = true;
            else vcpu_sync_after_kick(vctx, vcpu);
            continue;
        }
        if (ex->reason == HV_EXIT_REASON_VTIMER_ACTIVATED) { wfi_streak = 0U; hv_vcpu_set_vtimer_mask(vcpu, true); continue; }
        if (ex->reason != HV_EXIT_REASON_EXCEPTION) break;
        uint64_t syn = ex->exception.syndrome, pc = 0; uint32_t ec = (uint32_t)((syn >> 26) & 0x3fU);
        if (ec != 0x01U) wfi_streak = 0U;
        hv_vcpu_get_reg(vcpu, HV_REG_PC, &pc);
        if (ec == 0x01U) {
            hv_vcpu_set_reg(vcpu, HV_REG_PC, pc + 4);
            if ((syn & 1ULL) != 0ULL) {
                wfi_streak = 0U;
                if (!atomic_load_explicit(&g_pause_requested, memory_order_acquire)) sched_yield();
            } else {
                atomic_fetch_add_explicit(&vphone_hv_g_wfi_cnt, 1ULL, memory_order_relaxed);
                vphone_hv_uart_flush();
                if (!atomic_load_explicit(&g_pause_requested, memory_order_acquire) &&
                    atomic_load_explicit(&g_irq_gen, memory_order_acquire) == pre_irq_gen) {
                    uint64_t deadline_ns = vcpu_compute_wfi_deadline_ns(vcpu, vtimer_off, syn);
                    if (deadline_ns > 0ULL) vphone_hv_vcpu_wait_for_irq(vcpu, pre_irq_gen, deadline_ns, &wfi_streak);
                    else wfi_streak = 0U;
                } else {
                    wfi_streak = 0U;
                }
            }
        } else if (ec == 0x20U && !atomic_load_explicit(&vphone_hv_g_sptm_rewritten, memory_order_acquire) &&
                   ex->exception.physical_address >= vphone_hv_g_dram_base + 0x00a00000ULL &&
                   ex->exception.physical_address < vphone_hv_g_dram_base + vphone_hv_g_dram_size) {
            if (vphone_hv_intercept_ibec_sptm_handoff(vctx, vcpu, pc)) {
                hv_vm_protect(
                    vphone_hv_g_dram_base + 0x00a00000ULL,
                    vphone_hv_g_dram_size - 0x00a00000ULL,
                    HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC
                );
                continue;
            }
            /* Not SPTM yet (e.g. iBSS->iBEC trampoline page in DRAM): allow exec on this single page only. */
            if (vphone_hv_g_verbose) {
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
        } else if (ec == 0x00U && !atomic_load_explicit(&vphone_hv_g_sptm_rewritten, memory_order_acquire) &&
                   pc >= vphone_hv_g_dram_base) {
            if (vphone_hv_try_handoff_and_rewrite_pc(vctx, vcpu, pc)) continue;
            fprintf(stderr, "\n[CPU%u TRAP ec=0x%x syn=0x%llx] pc=0x%llx\n", cpu_id, ec, syn, pc);
            break;
        } else if (ec == 0x32U && vphone_hv_t_cpu->stepping) {
            vphone_hv_t_cpu->stepping = false;
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MDSCR_EL1, vphone_hv_t_cpu->saved_mdscr & ~1ULL);
            pthread_mutex_lock(&g_pause_lock);
            g_gdb_halted = true; g_step_req = false;
            vmm_update_pause_flag_locked();
            pthread_mutex_unlock(&g_pause_lock);
            vphone_hv_kick_all_ap();
            if (vphone_hv_g_gdb) vphone_gdb_notify_stop(vphone_hv_g_gdb, cpu_id, 5);
        } else if (ec == 0x3cU && (syn & 0xffffU) == 0x7f00U) {
            uint64_t pc_pa = vphone_hv_guest_va_to_pa_raw(vcpu, vphone_hv_t_cpu->gxf.guest_ttbr0_el1, pc);
            if (sw_bp_find_pa(pc_pa)) {
                pthread_mutex_lock(&g_pause_lock);
                g_gdb_halted = true; g_step_req = false;
                vmm_update_pause_flag_locked();
                pthread_mutex_unlock(&g_pause_lock);
                vphone_hv_kick_all_ap();
                if (vphone_hv_g_gdb) vphone_gdb_notify_stop(vphone_hv_g_gdb, cpu_id, 5);
            } else {
                fprintf(stderr, "\n[CPU%u TRAP ec=0x%x syn=0x%llx] pc=0x%llx\n", cpu_id, ec, syn, pc);
                break;
            }
        } else if (ec == 0x16U) { if (!vphone_hv_handle_hvc(vctx, vcpu, (uint32_t)(syn & 0xffffU), pc)) break; }
        else if (ec == 0x18U) {
            uint32_t op0 = (uint32_t)((syn >> 20) & 3U);
            uint32_t crn = (uint32_t)((syn >> 10) & 0xfU);
            if (!atomic_load_explicit(&vphone_hv_g_sptm_rewritten, memory_order_acquire) &&
                pc >= vphone_hv_g_dram_base && op0 == 3U && crn == 15U &&
                vphone_hv_try_handoff_and_rewrite_pc(vctx, vcpu, pc)) {
                continue;
            }
            uint32_t is_r = (uint32_t)(syn & 1U);
            vphone_hv_gxf_state_t *gxf = &vphone_hv_t_cpu->gxf;
            vphone_hv_handle_s3_access(
                gxf,
                is_r,
                (uint32_t)((syn >> 5) & 0x1fU),
                op0,
                (uint32_t)((syn >> 14) & 7U),
                crn,
                (uint32_t)((syn >> 1) & 0xfU),
                (uint32_t)((syn >> 17) & 7U),
                pc
            );
            uint8_t s3_tlbi_k = TLBI_NONE; uint64_t s3_tlbi_va = 0;
            if (!is_r && !gxf->guarded && gxf->active_shadow_guest_l1 &&
                (vphone_hv_t_cpu->last_sprr0 != gxf->normal_sprr_perm_el0 ||
                 vphone_hv_t_cpu->last_sprr1 != gxf->normal_sprr_perm_el1)) {
                if (vphone_shadow_eff_perm_key(vphone_hv_t_cpu->last_sprr0, vphone_hv_t_cpu->last_sprr1) ==
                    vphone_shadow_eff_perm_key(gxf->normal_sprr_perm_el0, gxf->normal_sprr_perm_el1)) {
                    vphone_hv_t_cpu->last_sprr0 = gxf->normal_sprr_perm_el0;
                    vphone_hv_t_cpu->last_sprr1 = gxf->normal_sprr_perm_el1;
                } else {
                    vphone_hv_sync_cpu_shadow_sprr(vphone_hv_t_cpu, gxf->active_shadow_guest_l1, &s3_tlbi_k, &s3_tlbi_va);
                }
            }
            vphone_hv_arm_tlbi_or_jump(vctx, vcpu, s3_tlbi_k, s3_tlbi_va, pc + 4);
        } else if (ec == 0x24U) vphone_hv_handle_mmio_trap(vctx, vcpu, syn, ex->exception.physical_address, pc);
        else { fprintf(stderr, "\n[CPU%u TRAP ec=0x%x syn=0x%llx] pc=0x%llx\n", cpu_id, ec, syn, pc); break; }
    }
    if (vphone_hv_g_verbose) {
        uint64_t epc = 0, elr = 0, cpsr = 0, esr = 0, far = 0, vctl = 0, lr = 0;
        hv_vcpu_get_reg(vcpu, HV_REG_PC, &epc); hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &cpsr);
        hv_vcpu_get_reg(vcpu, HV_REG_LR, &lr);
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_ELR_EL1, &elr); hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_ESR_EL1, &esr);
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_FAR_EL1, &far); hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_CNTV_CTL_EL0, &vctl);
        fprintf(stderr, "[CPU%u EXIT] pc=0x%llx lr=0x%llx elr=0x%llx cpsr=0x%llx esr=0x%llx far=0x%llx vctl=0x%llx hvc=%llu\n", cpu_id, epc, lr, elr, cpsr, esr, far, vctl, vphone_hv_t_cpu->hvc_cnt);
        if (cpu_id == 0 && vphone_hv_g_ram && vphone_hv_g_ram[0x02000000]) {
            fprintf(stderr, "[ELOG] ");
            for (int i = 0; i < 512; i++) { unsigned char c = vphone_hv_g_ram[0x02000000 + i]; if (c >= 0x20 && c < 0x7f) fputc(c, stderr); else if (c == '\n') fputc(' ', stderr); }
            fputc('\n', stderr);
        }
    }
    atomic_store_explicit(&vphone_hv_g_ap_active_l1[cpu_id], 0, memory_order_release);
    atomic_store_explicit(&vphone_hv_g_ap_in_gxf[cpu_id], 0, memory_order_release);
    pthread_mutex_lock(&g_wfi_lock);
    atomic_store_explicit(&vphone_hv_g_ap_active[cpu_id], 0, memory_order_seq_cst);
    if (g_wfi_active_cpus > 0U) g_wfi_active_cpus--;
    pthread_cond_broadcast(&g_wfi_cv);
    pthread_mutex_unlock(&g_wfi_lock);
    atomic_store_explicit(&g_ap_parked[cpu_id], 0, memory_order_release);
    pthread_mutex_lock(&g_pause_lock);
    pthread_cond_broadcast(&g_pause_cv);
    pthread_mutex_unlock(&g_pause_lock);
    if (track_requests) vphone_hv_qos_unregister_vcpu(&activity);
}

/* Whether EL1 and EL0 can read in SCXTNUM_EL0 what was put there from outside. Some Macs can although the ID
 * register does not say so, so only trying tells. */
static bool probe_scxtnum0(void) {
    const uint64_t ipa = 0x40000ULL, sentinel = 0x2010002030100000ULL;
    bool ok = false;
    uint32_t *code = mmap(NULL, VPHONE_PAGE_SZ, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (code == MAP_FAILED) return false;
    code[0] = 0xd53bd0e1U; /* mrs x1, SCXTNUM_EL0, at EL0 */
    code[1] = 0xd4000001U; /* svc #0 */
    for (uint32_t off = 0x800U; off < 0x1000U; off += 0x80U) {
        if (off == 0xc00U) {
            /* Lower-EL AArch64 Sync (VBAR_EL1 + 0x400): probe EL1 read then exit to EL2. */
            code[off / 4U] = 0xd53bd0e2U;      /* mrs x2, SCXTNUM_EL0, at EL1 */
            code[off / 4U + 1U] = 0xd4000002U; /* hvc #0 */
        } else {
            /* Any secondary trap (e.g. EL1h UNDEF at VBAR_EL1 + 0x200) must exit immediately
             * instead of re-executing mrs SCXTNUM_EL0 in an infinite hardware trap loop. */
            code[off / 4U] = 0xd4000002U;      /* hvc #0 */
        }
    }
    sys_icache_invalidate(code, VPHONE_PAGE_SZ);
    if (hv_vm_map(code, ipa, VPHONE_PAGE_SZ, HV_MEMORY_READ | HV_MEMORY_EXEC) == HV_SUCCESS) {
        hv_vcpu_t v = 0; hv_vcpu_exit_t *ex = NULL;
        if (hv_vcpu_create(&v, &ex, NULL) == HV_SUCCESS) {
            if (__builtin_available(macOS 15.2, *)) {
                uint64_t sctlr = 0;
                hv_vcpu_get_sys_reg(v, HV_SYS_REG_SCTLR_EL1, &sctlr);
                bool set = hv_vcpu_set_sys_reg(v, HV_SYS_REG_SCXTNUM_EL0, sentinel) == HV_SUCCESS;
                hv_vcpu_set_sys_reg(v, HV_SYS_REG_SCTLR_EL1, sctlr & ~(1ULL | (1ULL << 20)));
                hv_vcpu_set_sys_reg(v, HV_SYS_REG_VBAR_EL1, ipa + 0x800ULL);
                hv_vcpu_set_reg(v, HV_REG_PC, ipa);
                hv_vcpu_set_reg(v, HV_REG_CPSR, 0x3c0ULL);
                hv_vcpu_set_reg(v, HV_REG_X1, 0ULL);
                hv_vcpu_set_reg(v, HV_REG_X2, 0ULL);
                for (int i = 0; set && i < 8; i++) {
                    if (hv_vcpu_run(v) != HV_SUCCESS) break;
                    if (ex->reason == HV_EXIT_REASON_CANCELED) continue;
                    uint64_t esr = 0, x1 = 0, x2 = 0, back = 0, pc = 0;
                    hv_vcpu_get_sys_reg(v, HV_SYS_REG_ESR_EL1, &esr);
                    hv_vcpu_get_sys_reg(v, HV_SYS_REG_SCXTNUM_EL0, &back);
                    hv_vcpu_get_reg(v, HV_REG_PC, &pc);
                    hv_vcpu_get_reg(v, HV_REG_X1, &x1);
                    hv_vcpu_get_reg(v, HV_REG_X2, &x2);
                    ok = ex->reason == HV_EXIT_REASON_EXCEPTION && ((ex->exception.syndrome >> 26) & 0x3fU) == 0x16U &&
                         pc == ipa + 0xc08ULL && ((esr >> 26) & 0x3fU) == 0x15U &&
                         x1 == sentinel && x2 == sentinel && back == sentinel;
                    break;
                }
            }
            hv_vcpu_destroy(v);
        }
        hv_vm_unmap(ipa, VPHONE_PAGE_SZ);
    }
    munmap(code, VPHONE_PAGE_SZ);
    return ok;
}

/* Whether EL1 can read/write 64-bit SCXTNUM_EL1 and retain its value across VM exits. */
static bool probe_scxtnum1(void) {
    const uint64_t ipa = 0x40000ULL, sentinel = 0x2020a52a302abaf5ULL;
    bool ok = false;
    uint32_t *code = mmap(NULL, VPHONE_PAGE_SZ, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (code == MAP_FAILED) return false;
    code[0] = 0xd518d0e0U; /* msr SCXTNUM_EL1, x0 */
    code[1] = 0xd538d0e1U; /* mrs x1, SCXTNUM_EL1 */
    code[2] = 0xd4000002U; /* hvc #0 (exit 1) */
    code[3] = 0xd538d0e2U; /* mrs x2, SCXTNUM_EL1 (post-exit persistence) */
    code[4] = 0xd4000002U; /* hvc #0 (exit 2) */
    for (uint32_t off = 0x800U; off < 0x1000U; off += 0x80U) {
        code[off / 4U] = 0xd4000002U; /* hvc #0 on any unexpected trap */
    }
    sys_icache_invalidate(code, VPHONE_PAGE_SZ);
    if (hv_vm_map(code, ipa, VPHONE_PAGE_SZ, HV_MEMORY_READ | HV_MEMORY_EXEC) == HV_SUCCESS) {
        hv_vcpu_t v = 0; hv_vcpu_exit_t *ex = NULL;
        if (hv_vcpu_create(&v, &ex, NULL) == HV_SUCCESS) {
            if (__builtin_available(macOS 15.2, *)) {
                bool set = (hv_vcpu_set_sys_reg(v, HV_SYS_REG_SCXTNUM_EL1, 0ULL) == HV_SUCCESS);
                hv_vcpu_set_sys_reg(v, HV_SYS_REG_VBAR_EL1, ipa + 0x800ULL);
                hv_vcpu_set_reg(v, HV_REG_PC, ipa);
                hv_vcpu_set_reg(v, HV_REG_CPSR, 0x3c5ULL);
                hv_vcpu_set_reg(v, HV_REG_X0, sentinel);
                hv_vcpu_set_reg(v, HV_REG_X1, 0ULL);
                hv_vcpu_set_reg(v, HV_REG_X2, 0ULL);
                int exits = 0;
                for (int i = 0; set && i < 8 && exits < 2; i++) {
                    if (hv_vcpu_run(v) != HV_SUCCESS) break;
                    if (ex->reason == HV_EXIT_REASON_CANCELED) continue;
                    if (ex->reason == HV_EXIT_REASON_EXCEPTION && ((ex->exception.syndrome >> 26) & 0x3fU) == 0x16U) {
                        uint64_t pc = 0;
                        hv_vcpu_get_reg(v, HV_REG_PC, &pc);
                        if (pc != ipa + 12ULL && pc != ipa + 20ULL) break;
                        exits++;
                        continue;
                    }
                    break;
                }
                if (exits == 2) {
                    uint64_t x1 = 0, x2 = 0, back = 0, pc = 0;
                    hv_vcpu_get_reg(v, HV_REG_X1, &x1);
                    hv_vcpu_get_reg(v, HV_REG_X2, &x2);
                    hv_vcpu_get_reg(v, HV_REG_PC, &pc);
                    hv_vcpu_get_sys_reg(v, HV_SYS_REG_SCXTNUM_EL1, &back);
                    ok = (pc == ipa + 20ULL && x1 == sentinel && x2 == sentinel && back == sentinel);
                }
            }
            hv_vcpu_destroy(v);
        }
        hv_vm_unmap(ipa, VPHONE_PAGE_SZ);
    }
    munmap(code, VPHONE_PAGE_SZ);
    return ok;
}

static struct {
    bool valid;
    bool dbg45, amair, afsr0, afsr1, mdccint, scxtnum0, scxtnum1, host_tlbi;
} g_hw_probe_cache;

/* Runs the probe page until it has reached `want` HVCs. Returns how many it reached. */
static int run_probe_page(hv_vcpu_t v, const hv_vcpu_exit_t *ex, int want) {
    int exits = 0;
    for (int i = 0; i < 32 && exits < want; i++) {
        if (hv_vcpu_run(v) != HV_SUCCESS) break;
        if (ex->reason == HV_EXIT_REASON_CANCELED) continue;
        if (ex->reason == HV_EXIT_REASON_EXCEPTION && ((ex->exception.syndrome >> 26) & 0x3fU) == 0x16U) {
            exits++;
            continue;
        }
        if (ex->reason == HV_EXIT_REASON_EXCEPTION && ((ex->exception.syndrome >> 26) & 0x3fU) == 0x18U) {
            /* A register that traps cannot hold guest state without an exit. Step over the
             * access and leave its destination zero, so that register alone fails its check. */
            uint64_t pc = 0;
            hv_vcpu_get_reg(v, HV_REG_PC, &pc);
            hv_vcpu_set_reg(v, HV_REG_PC, pc + 4U);
            continue;
        }
        break;
    }
    return exits;
}

void vphone_hv_probe_hw_scratch_regs(void) {
    if (g_hw_probe_cache.valid) {
        vphone_hv_g_has_dbg45     = vphone_hv_g_has_dbg45 && g_hw_probe_cache.dbg45;
        vphone_hv_g_has_amair     = g_hw_probe_cache.amair;
        vphone_hv_g_has_afsr0     = g_hw_probe_cache.afsr0;
        vphone_hv_g_has_afsr1     = g_hw_probe_cache.afsr1;
        vphone_hv_g_has_mdccint   = g_hw_probe_cache.mdccint;
        vphone_hv_g_has_scxtnum0  = g_hw_probe_cache.scxtnum0;
        vphone_hv_g_has_scxtnum1  = g_hw_probe_cache.scxtnum1;
        vphone_hv_g_has_host_tlbi = g_hw_probe_cache.host_tlbi;
        vphone_hv_g_host_tlbi_all = vphone_hv_g_has_host_tlbi && (vphone_hv_qos_get_topology().total_cpus <= 20U);
        vphone_hv_g_hw_regs_probed = true;
        return;
    }
    const uint64_t probe_ipa = 0x40000ULL;
    const uint64_t sentinel = 0x2020a52a302abaf5ULL;
    const uint64_t wvr2_sentinel = 0x1cULL;
    const uint64_t wvr3_sentinel = 0xfffffe00302abaf8ULL;
    vphone_hv_g_has_amair = false;
    vphone_hv_g_has_afsr0 = false;
    vphone_hv_g_has_afsr1 = false;
    vphone_hv_g_has_mdccint = false;
    vphone_hv_g_has_scxtnum0 = false;
    vphone_hv_g_has_scxtnum1 = false;
    vphone_hv_g_has_host_tlbi = false;
    vphone_hv_g_host_tlbi_all = false;
    uint32_t *code = mmap(NULL, VPHONE_PAGE_SZ, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (code == MAP_FAILED) { vphone_hv_g_has_dbg45 = false; return; }
    uint32_t n = 0;
    code[n++] = 0xd538a301U; /* mrs x1, AMAIR_EL1 */
    code[n++] = 0xd5185100U; /* msr AFSR0_EL1, x0 */
    code[n++] = 0xd5385102U; /* mrs x2, AFSR0_EL1 */
    code[n++] = 0xd5185120U; /* msr AFSR1_EL1, x0 */
    code[n++] = 0xd538512bU; /* mrs x11, AFSR1_EL1 */
    code[n++] = 0xd5100200U; /* msr MDCCINT_EL1, x0 */
    code[n++] = 0xd5300205U; /* mrs x5, MDCCINT_EL1 */
    code[n++] = 0xd53002ccU; /* mrs x12, DBGWVR2_EL1 */
    code[n++] = 0xd51003ceU; /* msr DBGWVR3_EL1, x14 */
    code[n++] = 0xd53003cfU; /* mrs x15, DBGWVR3_EL1 */
    if (vphone_hv_g_has_dbg45) {
        code[n++] = 0xd5100480U; /* msr DBGBVR4_EL1, x0 */
        code[n++] = 0xd5300483U; /* mrs x3, DBGBVR4_EL1 */
        code[n++] = 0xd5100580U; /* msr DBGBVR5_EL1, x0 */
        code[n++] = 0xd5300584U; /* mrs x4, DBGBVR5_EL1 */
    }
    code[n++] = 0xd4000002U; /* hvc #0 (exit 1) */
    code[n++] = 0xd538a306U; /* mrs x6, AMAIR_EL1 (post-exit persistence) */
    code[n++] = 0xd5385107U; /* mrs x7, AFSR0_EL1 */
    code[n++] = 0xd5385131U; /* mrs x17, AFSR1_EL1 */
    code[n++] = 0xd5300208U; /* mrs x8, MDCCINT_EL1 */
    code[n++] = 0xd53002cdU; /* mrs x13, DBGWVR2_EL1 */
    code[n++] = 0xd53003d0U; /* mrs x16, DBGWVR3_EL1 */
    if (vphone_hv_g_has_dbg45) {
        code[n++] = 0xd5300489U; /* mrs x9, DBGBVR4_EL1 */
        code[n++] = 0xd530058aU; /* mrs x10, DBGBVR5_EL1 */
    }
    code[n++] = 0xd4000002U; /* hvc #0 (exit 2) */
    const uint64_t afsr1_pc = probe_ipa + (uint64_t)n * 4U; /* A second run, for AFSR1_EL1 alone. */
    code[n++] = 0xd5185120U; /* msr AFSR1_EL1, x0 */
    code[n++] = 0xd5385121U; /* mrs x1, AFSR1_EL1 */
    code[n++] = 0xd4000002U; /* hvc #0 (exit 1) */
    code[n++] = 0xd5385122U; /* mrs x2, AFSR1_EL1 */
    code[n++] = 0xd4000002U; /* hvc #0 (exit 2) */
    sys_icache_invalidate(code, (size_t)n * 4U);

    if (hv_vm_map(code, probe_ipa, VPHONE_PAGE_SZ, HV_MEMORY_READ | HV_MEMORY_EXEC) != HV_SUCCESS) {
        munmap(code, VPHONE_PAGE_SZ);
        vphone_hv_g_has_dbg45 = false;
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
        for (int r = 1; r <= 17; r++) hv_vcpu_set_reg(v, (hv_reg_t)(HV_REG_X0 + r), 0ULL);
        hv_vcpu_set_reg(v, HV_REG_X14, wvr3_sentinel);
        hv_vcpu_set_sys_reg(v, HV_SYS_REG_AMAIR_EL1, sentinel);
        hv_vcpu_set_sys_reg(v, HV_SYS_REG_AFSR0_EL1, 0ULL);
        hv_vcpu_set_sys_reg(v, HV_SYS_REG_AFSR1_EL1, 0ULL);
        hv_vcpu_set_sys_reg(v, HV_SYS_REG_MDCCINT_EL1, 0ULL);
        hv_vcpu_set_sys_reg(v, HV_SYS_REG_DBGWVR2_EL1, wvr2_sentinel);
        hv_vcpu_set_sys_reg(v, HV_SYS_REG_DBGWVR3_EL1, 0ULL);
        hv_vcpu_set_sys_reg(v, HV_SYS_REG_DBGWCR2_EL1, 0ULL);
        hv_vcpu_set_sys_reg(v, HV_SYS_REG_DBGWCR3_EL1, 0ULL);
        if (vphone_hv_g_has_dbg45) {
            hv_vcpu_set_sys_reg(v, HV_SYS_REG_DBGBVR4_EL1, 0ULL);
            hv_vcpu_set_sys_reg(v, HV_SYS_REG_DBGBVR5_EL1, 0ULL);
            hv_vcpu_set_sys_reg(v, HV_SYS_REG_DBGBCR4_EL1, 0ULL);
            hv_vcpu_set_sys_reg(v, HV_SYS_REG_DBGBCR5_EL1, 0ULL);
        }
        int exits = run_probe_page(v, ex, 2);
        if (exits == 2) {
            uint64_t x1 = 0, x2 = 0, x3 = 0, x4 = 0, x5 = 0, x6 = 0, x7 = 0, x8 = 0, x9 = 0, x10 = 0;
            uint64_t x11 = 0, x12 = 0, x13 = 0, x15 = 0, x16 = 0, x17 = 0;
            uint64_t host_amair = 0, host_afsr0 = 0, host_afsr1 = 0, host_mdccint = 0, host_dbg4 = 0, host_dbg5 = 0;
            uint64_t host_wvr2 = 0, host_wvr3 = 0;
            hv_vcpu_get_reg(v, HV_REG_X1, &x1);
            hv_vcpu_get_reg(v, HV_REG_X2, &x2);
            hv_vcpu_get_reg(v, HV_REG_X5, &x5);
            hv_vcpu_get_reg(v, HV_REG_X6, &x6);
            hv_vcpu_get_reg(v, HV_REG_X7, &x7);
            hv_vcpu_get_reg(v, HV_REG_X8, &x8);
            hv_vcpu_get_reg(v, HV_REG_X11, &x11);
            hv_vcpu_get_reg(v, HV_REG_X12, &x12);
            hv_vcpu_get_reg(v, HV_REG_X13, &x13);
            hv_vcpu_get_reg(v, HV_REG_X15, &x15);
            hv_vcpu_get_reg(v, HV_REG_X16, &x16);
            hv_vcpu_get_reg(v, HV_REG_X17, &x17);
            hv_vcpu_get_sys_reg(v, HV_SYS_REG_AMAIR_EL1, &host_amair);
            hv_vcpu_get_sys_reg(v, HV_SYS_REG_AFSR0_EL1, &host_afsr0);
            hv_vcpu_get_sys_reg(v, HV_SYS_REG_AFSR1_EL1, &host_afsr1);
            hv_vcpu_get_sys_reg(v, HV_SYS_REG_MDCCINT_EL1, &host_mdccint);
            hv_vcpu_get_sys_reg(v, HV_SYS_REG_DBGWVR2_EL1, &host_wvr2);
            hv_vcpu_get_sys_reg(v, HV_SYS_REG_DBGWVR3_EL1, &host_wvr3);
            vphone_hv_g_has_amair = (x1 == sentinel) && (x6 == sentinel) && (host_amair == sentinel);
            vphone_hv_g_has_afsr0 = ((x2 & 0xffffffffULL) == (sentinel & 0xffffffffULL)) &&
                                    ((x7 & 0xffffffffULL) == (sentinel & 0xffffffffULL)) &&
                                    ((host_afsr0 & 0xffffffffULL) == (sentinel & 0xffffffffULL));
            vphone_hv_g_has_afsr1 = ((x11 & 0x01ffffffULL) == (sentinel & 0x01ffffffULL)) &&
                                    ((x17 & 0x01ffffffULL) == (sentinel & 0x01ffffffULL)) &&
                                    ((host_afsr1 & 0x01ffffffULL) == (sentinel & 0x01ffffffULL));
            vphone_hv_g_has_mdccint = ((x5 & 0xffffffffULL) == (sentinel & 0xffffffffULL)) &&
                                      ((x8 & 0xffffffffULL) == (sentinel & 0xffffffffULL)) &&
                                      ((host_mdccint & 0xffffffffULL) == (sentinel & 0xffffffffULL));
            if (!(x12 == wvr2_sentinel && x13 == wvr2_sentinel && host_wvr2 == wvr2_sentinel &&
                  x15 == wvr3_sentinel && x16 == wvr3_sentinel && host_wvr3 == wvr3_sentinel)) {
                fprintf(stderr,
                        "[VMM] WARNING: DBGWVR2/3_EL1 scratch probe failed "
                        "(wvr2=0x%llx/0x%llx/0x%llx want 0x%llx, "
                        "wvr3=0x%llx/0x%llx/0x%llx want 0x%llx)\n",
                        (unsigned long long)x12, (unsigned long long)x13, (unsigned long long)host_wvr2,
                        (unsigned long long)wvr2_sentinel,
                        (unsigned long long)x15, (unsigned long long)x16, (unsigned long long)host_wvr3,
                        (unsigned long long)wvr3_sentinel);
            }
            if (vphone_hv_g_has_dbg45) {
                hv_vcpu_get_reg(v, HV_REG_X3, &x3);
                hv_vcpu_get_reg(v, HV_REG_X4, &x4);
                hv_vcpu_get_reg(v, HV_REG_X9, &x9);
                hv_vcpu_get_reg(v, HV_REG_X10, &x10);
                hv_vcpu_get_sys_reg(v, HV_SYS_REG_DBGBVR4_EL1, &host_dbg4);
                hv_vcpu_get_sys_reg(v, HV_SYS_REG_DBGBVR5_EL1, &host_dbg5);
                if (!(x3 == sentinel && x4 == sentinel && x9 == sentinel && x10 == sentinel &&
                      host_dbg4 == sentinel && host_dbg5 == sentinel))
                    vphone_hv_g_has_dbg45 = false;
            }
            if (vphone_hv_g_has_afsr1) {
                /* Bit 1 carries bit 0 of ASPSR_GL1, and the sentinel has it clear: every bit must hold 1 and 0. */
                hv_vcpu_set_reg(v, HV_REG_PC, afsr1_pc);
                hv_vcpu_set_reg(v, HV_REG_CPSR, 0x3c5ULL);
                hv_vcpu_set_reg(v, HV_REG_X0, ~sentinel);
                x1 = x2 = host_afsr1 = sentinel;
                if (run_probe_page(v, ex, 2) == 2) {
                    hv_vcpu_get_reg(v, HV_REG_X1, &x1);
                    hv_vcpu_get_reg(v, HV_REG_X2, &x2);
                    hv_vcpu_get_sys_reg(v, HV_SYS_REG_AFSR1_EL1, &host_afsr1);
                }
                vphone_hv_g_has_afsr1 = ((x1 & 0x01ffffffULL) == (~sentinel & 0x01ffffffULL)) &&
                                        ((x2 & 0x01ffffffULL) == (~sentinel & 0x01ffffffULL)) &&
                                        ((host_afsr1 & 0x01ffffffULL) == (~sentinel & 0x01ffffffULL));
            }
        } else {
            vphone_hv_g_has_dbg45 = false;
            fprintf(stderr,
                    "[VMM] WARNING: hardware scratch probe exited early (%d/2 exits); DBGWVR2/3_EL1 unverified\n",
                    exits);
        }
        if (__builtin_available(macOS 27.0, *)) {
            vphone_hv_g_has_host_tlbi = (hv_vcpu_invalidate_tlb(v, HV_TLBI_OP_VMALLE1IS, 0ULL) == HV_SUCCESS);
        }
        hv_vcpu_destroy(v);
    } else {
        vphone_hv_g_has_dbg45 = false;
    }
    hv_vm_unmap(probe_ipa, VPHONE_PAGE_SZ);
    munmap(code, VPHONE_PAGE_SZ);
    vphone_hv_g_has_scxtnum0 = probe_scxtnum0();
    vphone_hv_g_has_scxtnum1 = probe_scxtnum1();
    vphone_hv_g_hw_regs_probed = true;
    g_hw_probe_cache.dbg45     = vphone_hv_g_has_dbg45;
    g_hw_probe_cache.amair     = vphone_hv_g_has_amair;
    g_hw_probe_cache.afsr0     = vphone_hv_g_has_afsr0;
    g_hw_probe_cache.afsr1     = vphone_hv_g_has_afsr1;
    g_hw_probe_cache.mdccint   = vphone_hv_g_has_mdccint;
    g_hw_probe_cache.scxtnum0  = vphone_hv_g_has_scxtnum0;
    g_hw_probe_cache.scxtnum1  = vphone_hv_g_has_scxtnum1;
    g_hw_probe_cache.host_tlbi = vphone_hv_g_has_host_tlbi;
    vphone_hv_g_host_tlbi_all  = vphone_hv_g_has_host_tlbi && (vphone_hv_qos_get_topology().total_cpus <= 20U);
    g_hw_probe_cache.valid     = true;
}

void vphone_hv_vcpu_reset(void) {
    atomic_store(&g_pause_requested, 0);
    free(g_snap_loaded); g_snap_loaded = NULL;
    free(g_snap_gic_buf); g_snap_gic_buf = NULL; g_snap_gic_size = 0;
    g_snap_bar_arrived = 0; g_snap_vcpus_ready = 0; g_snap_gic_ready = false; g_snap_go = false;
    for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) {
        atomic_store(&g_snap_cap_req[c], 0); atomic_store(&g_snap_cap_done[c], 0);
    }
    atomic_store(&g_irq_gen, 0ULL);
    atomic_store(&g_wfi_waiters, 0);
    pthread_mutex_lock(&g_wfi_lock);
    g_wfi_active_cpus = 0U;
    g_wfi_deep_waiters = 0U;
    pthread_mutex_unlock(&g_wfi_lock);
    pthread_mutex_lock(&g_pause_lock);
    g_user_paused = false;
    g_gdb_halted = false;
    g_step_req = false;
    g_step_cpu = 0U;
    g_remap_pause_depth = 0U;
    pthread_mutex_unlock(&g_pause_lock);
    pthread_mutex_lock(&g_bp_lock);
    memset(g_sw_bps, 0, sizeof(g_sw_bps));
    pthread_mutex_unlock(&g_bp_lock);
    for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) {
        atomic_store(&g_ap_parked[c], 0);
        atomic_store(&g_ap_in_remap_trap[c], 0);
    }
}

void vphone_hv_vcpu_pause_user(void) {
    pthread_mutex_lock(&g_pause_lock);
    g_user_paused = true;
    vmm_update_pause_flag_locked();
    pthread_mutex_unlock(&g_pause_lock);
    vmm_wait_all_active_parked();
}

void vphone_hv_vcpu_resume_user(void) {
    pthread_mutex_lock(&g_pause_lock);
    g_user_paused = false;
    vmm_update_pause_flag_locked();
    pthread_mutex_unlock(&g_pause_lock);
}

bool vphone_hv_vcpu_is_user_paused(void) {
    pthread_mutex_lock(&g_pause_lock);
    bool p = g_user_paused;
    pthread_mutex_unlock(&g_pause_lock);
    return p;
}

void vphone_hv_vcpu_clear_pause_and_wake(void) {
    pthread_mutex_lock(&g_pause_lock);
    g_user_paused = false;
    g_gdb_halted = false;
    g_step_req = false;
    g_remap_pause_depth = 0U;
    vmm_update_pause_flag_locked();
    pthread_mutex_unlock(&g_pause_lock);
    vphone_hv_kick_all_ap();
}

void vphone_hv_vcpu_wake_waiters(void) {
    pthread_mutex_lock(&g_pause_lock);
    pthread_cond_broadcast(&g_pause_cv);
    pthread_mutex_unlock(&g_pause_lock);
    vphone_hv_kick_all_ap();
}
