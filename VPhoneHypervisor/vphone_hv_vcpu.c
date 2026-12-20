#define _DARWIN_C_SOURCE
#include "vphone_hv_main_internal.h"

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
    uint64_t start_host_cnt = mach_absolute_time();

    pthread_mutex_lock(&g_wfi_lock);
    atomic_fetch_add_explicit(&g_wfi_waiters, 1, memory_order_seq_cst);
    atomic_thread_fence(memory_order_seq_cst);

    bool woke_for_event = false;
    for (;;) {
        if (atomic_load_explicit(&g_pause_requested, memory_order_acquire) ||
            atomic_load_explicit(&vphone_hv_g_wd_fired, memory_order_acquire) ||
            atomic_load_explicit(&vphone_hv_g_clean_exit, memory_order_acquire) ||
            atomic_load_explicit(&g_irq_gen, memory_order_seq_cst) != pre_irq_gen ||
            vphone_hv_vcpu_has_pending_irq(vcpu)) {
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
            continue;
        }

        int post_waiters = atomic_load_explicit(&g_wfi_waiters, memory_order_relaxed);
        bool post_all_parked = (g_wfi_active_cpus > 0U && (uint32_t)post_waiters >= g_wfi_active_cpus);
        if (!post_all_parked) {
            if (*wfi_streak < 3U) (*wfi_streak)++;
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
    if (cpu->gxf.guarded && cpu->gxf.el1_saved[1]) r.vbar_el1 = cpu->gxf.el1_saved[1];
    else if (cpu->gxf.hw_pac_off && cpu->gxf.normal_vbar_el1) r.vbar_el1 = cpu->gxf.normal_vbar_el1;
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

static void apply_vcpu_qos(void) {
    const char *env = getenv("VPHONE_HV_VCPU_QOS");
    if (!env || !env[0]) return;
    qos_class_t qc = QOS_CLASS_UNSPECIFIED;
    if (!strcmp(env, "background")) qc = QOS_CLASS_BACKGROUND;
    else if (!strcmp(env, "utility")) qc = QOS_CLASS_UTILITY;
    else if (!strcmp(env, "default")) qc = QOS_CLASS_DEFAULT;
    else if (!strcmp(env, "user_initiated")) qc = QOS_CLASS_USER_INITIATED;
    if (qc != QOS_CLASS_UNSPECIFIED) (void)pthread_set_qos_class_self_np(qc, 0);
}

void vphone_hv_ap_vcpu_run(uint32_t cpu_id, hv_vcpu_t vcpu, hv_vcpu_exit_t *ex, uint64_t entry_pa, uint64_t ctx_id, void *user_ctx) {
    apply_vcpu_qos();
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
    if (++vphone_hv_t_cpu->asid_tlb_epoch == 0U) {
        memset(vphone_hv_t_cpu->asid_tlb_state, 0, sizeof(vphone_hv_t_cpu->asid_tlb_state));
        vphone_hv_t_cpu->asid_tlb_epoch = 1U;
    }
    vphone_hv_t_cpu->asid_arena_gen = vphone_hv_t_cpu->shadow ? vphone_shadow_arena_gen(vphone_hv_t_cpu->shadow) : 0ULL;
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_CPACR_EL1, 0x300000ULL);
    if (vphone_hv_g_has_afsr0) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AFSR0_EL1, 0ULL);
    else if (vphone_hv_g_has_mdccint) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MDCCINT_EL1, 0ULL);
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AFSR1_EL1, 0ULL);
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_CONTEXTIDR_EL1, 0ULL);
    if (vphone_hv_g_has_amair) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AMAIR_EL1, vphone_hv_t_cpu->gxf.normal_sprr_perm_el1);
    if (vphone_hv_g_has_dbg45) {
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBVR4_EL1, 0ULL);
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBVR5_EL1, 0ULL);
    }
    if (vphone_hv_g_has_csv2_2) {
        if (__builtin_available(macOS 15.2, *)) {
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCXTNUM_EL1, 0ULL);
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCXTNUM_EL0, vphone_hv_t_cpu->gxf.normal_sprr_perm_el0);
        }
    }
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBVR0_EL1, 0ULL);
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBVR1_EL1, 0ULL);
    if (cpu_id > 0 && entry_pa) { hv_vcpu_set_reg(vcpu, HV_REG_PC, entry_pa); hv_vcpu_set_reg(vcpu, HV_REG_X0, ctx_id); hv_vcpu_set_reg(vcpu, HV_REG_CPSR, 0x3c5); }
    if (vphone_hv_g_boot_cntvct != 0ULL) {
        (void)hv_vcpu_set_vtimer_offset(vcpu, vphone_hv_g_boot_cntvct);
    }
    uint64_t vtimer_off = 0ULL;
    (void)hv_vcpu_get_vtimer_offset(vcpu, &vtimer_off);
    uint32_t wfi_streak = 0U;
    vphone_hv_g_ap_vcpus[cpu_id] = vcpu;
    atomic_store_explicit(&g_ap_parked[cpu_id], 0, memory_order_release);
    atomic_store_explicit(&vphone_hv_g_ap_in_gxf[cpu_id], 0, memory_order_release);
    pthread_mutex_lock(&g_wfi_lock);
    atomic_store_explicit(&vphone_hv_g_ap_active[cpu_id], 1, memory_order_seq_cst);
    g_wfi_active_cpus++;
    if (g_wfi_deep_waiters > 0U) pthread_cond_broadcast(&g_wfi_cv);
    pthread_mutex_unlock(&g_wfi_lock);

    for (uint64_t step = 0; !atomic_load(&vphone_hv_g_wd_fired) && !atomic_load(&vphone_hv_g_clean_exit); step++) {
        vcpu_park_if_paused(vphone_hv_t_cpu);
        if (atomic_load(&vphone_hv_g_wd_fired) || atomic_load(&vphone_hv_g_clean_exit)) break;
        if (cpu_id == 0 && vphone_hv_g_sep && !atomic_load(&vphone_hv_g_sep_ie_pulsed) && (step & 0x3ffULL) == 0) {
            uint64_t ie1 = 0; hv_gic_get_distributor_reg(HV_GIC_DISTRIBUTOR_REG_GICD_ISENABLER1, &ie1);
            if ((ie1 & (1ULL << 20)) && atomic_exchange(&vphone_hv_g_sep_ie_pulsed, 1) == 0) vphone_sep_repulse_irq(vphone_hv_g_sep);
        }
        uint64_t pre_irq_gen = atomic_load_explicit(&g_irq_gen, memory_order_acquire);
        if (hv_vcpu_run(vcpu) != HV_SUCCESS) break;
        if (ex->reason == HV_EXIT_REASON_CANCELED) {
            wfi_streak = 0U;
            if (atomic_load(&vphone_hv_g_wd_fired) || atomic_load(&vphone_hv_g_clean_exit)) break;
            if (atomic_load_explicit(&g_pause_requested, memory_order_acquire)) continue;
            vphone_hv_gxf_state_t *gxf = &vphone_hv_t_cpu->gxf;
            uint64_t al1 = gxf->active_shadow_guest_l1;
            if (!gxf->guarded && al1) {
                uint8_t tlbi_k = TLBI_NONE; uint64_t tlbi_va = 0;
                vphone_hv_sync_cpu_shadow_incremental(vphone_hv_t_cpu, al1, &tlbi_k, &tlbi_va);
                if (tlbi_k != TLBI_NONE) {
                    uint64_t cpsr = 0, cpc = 0;
                    hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &cpsr);
                    if (cpsr & 0xfULL) {
                        hv_vcpu_get_reg(vcpu, HV_REG_PC, &cpc);
                        vphone_hv_arm_tlbi_or_jump(vctx, vcpu, tlbi_k, tlbi_va, cpc);
                    } else {
                        vphone_hv_tlbi_merge(&gxf->deferred_tlbi, &gxf->deferred_tlbi_va, tlbi_k, tlbi_va);
                        vphone_hv_update_dbgbvr0(vcpu, gxf);
                    }
                }
            }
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
                vphone_hv_sync_cpu_shadow_sprr(vphone_hv_t_cpu, gxf->active_shadow_guest_l1, &s3_tlbi_k, &s3_tlbi_va);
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
}

void vphone_hv_probe_hw_scratch_regs(void) {
    const uint64_t probe_ipa = 0x40000ULL;
    const uint64_t sentinel = 0x2020a52a302abaf5ULL;
    vphone_hv_g_has_amair = false;
    vphone_hv_g_has_afsr0 = false;
    vphone_hv_g_has_mdccint = false;
    uint32_t *code = mmap(NULL, VPHONE_PAGE_SZ, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (code == MAP_FAILED) { vphone_hv_g_has_dbg45 = false; return; }
    uint32_t n = 0;
    code[n++] = 0xd538a301U; /* mrs x1, AMAIR_EL1 */
    code[n++] = 0xd5185100U; /* msr AFSR0_EL1, x0 */
    code[n++] = 0xd5385102U; /* mrs x2, AFSR0_EL1 */
    code[n++] = 0xd5100200U; /* msr MDCCINT_EL1, x0 */
    code[n++] = 0xd5300205U; /* mrs x5, MDCCINT_EL1 */
    if (vphone_hv_g_has_dbg45) {
        code[n++] = 0xd5100480U; /* msr DBGBVR4_EL1, x0 */
        code[n++] = 0xd5300483U; /* mrs x3, DBGBVR4_EL1 */
        code[n++] = 0xd5100580U; /* msr DBGBVR5_EL1, x0 */
        code[n++] = 0xd5300584U; /* mrs x4, DBGBVR5_EL1 */
    }
    code[n++] = 0xd4000002U; /* hvc #0 (exit 1) */
    code[n++] = 0xd538a306U; /* mrs x6, AMAIR_EL1 (post-exit persistence) */
    code[n++] = 0xd5385107U; /* mrs x7, AFSR0_EL1 */
    code[n++] = 0xd5300208U; /* mrs x8, MDCCINT_EL1 */
    if (vphone_hv_g_has_dbg45) {
        code[n++] = 0xd5300489U; /* mrs x9, DBGBVR4_EL1 */
        code[n++] = 0xd530058aU; /* mrs x10, DBGBVR5_EL1 */
    }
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
        for (int r = 1; r <= 10; r++) hv_vcpu_set_reg(v, (hv_reg_t)(HV_REG_X0 + r), 0ULL);
        hv_vcpu_set_sys_reg(v, HV_SYS_REG_AMAIR_EL1, sentinel);
        hv_vcpu_set_sys_reg(v, HV_SYS_REG_AFSR0_EL1, 0ULL);
        hv_vcpu_set_sys_reg(v, HV_SYS_REG_MDCCINT_EL1, 0ULL);
        if (vphone_hv_g_has_dbg45) {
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
            vphone_hv_g_has_amair = (x1 == sentinel) && (x6 == sentinel) && (host_amair == sentinel);
            vphone_hv_g_has_afsr0 = ((x2 & 0xffffffffULL) == (sentinel & 0xffffffffULL)) &&
                                    ((x7 & 0xffffffffULL) == (sentinel & 0xffffffffULL)) &&
                                    ((host_afsr0 & 0xffffffffULL) == (sentinel & 0xffffffffULL));
            vphone_hv_g_has_mdccint = ((x5 & 0xffffffffULL) == (sentinel & 0xffffffffULL)) &&
                                      ((x8 & 0xffffffffULL) == (sentinel & 0xffffffffULL)) &&
                                      ((host_mdccint & 0xffffffffULL) == (sentinel & 0xffffffffULL));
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
        } else {
            vphone_hv_g_has_dbg45 = false;
        }
        hv_vcpu_destroy(v);
    } else {
        vphone_hv_g_has_dbg45 = false;
    }
    hv_vm_unmap(probe_ipa, VPHONE_PAGE_SZ);
    munmap(code, VPHONE_PAGE_SZ);
}

void vphone_hv_vcpu_reset(void) {
    atomic_store(&g_pause_requested, 0);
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
