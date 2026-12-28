#define _DARWIN_C_SOURCE
#include "vphone_hv_main_internal.h"
#include "vphone_hv_cssc.h"
#include "vphone_hv_snap.h"
#include "vphone_hv_xlat.h"

#include <libkern/OSCacheControl.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static atomic_int g_x1_xlat_enabled = -1;

static inline bool x1_xlat_enabled(void) {
    int v = atomic_load_explicit(&g_x1_xlat_enabled, memory_order_relaxed);
    if (__builtin_expect(v < 0, 0)) {
        const char *e = getenv("VPHONE_HV_EXPERIMENTAL_X1_XLAT");
        v = (e && e[0] == '1' && e[1] == '\0') ? 1 : 0;
        atomic_store_explicit(&g_x1_xlat_enabled, v, memory_order_relaxed);
    }
    return v != 0;
}

static inline void record_milestone_once(atomic_uint_fast64_t *slot) {
    if (__builtin_expect(atomic_load_explicit(slot, memory_order_relaxed) == 0ULL, 0)) {
        uint64_t zero = 0ULL;
        atomic_compare_exchange_strong_explicit(slot, &zero, mach_absolute_time(),
                                                memory_order_release, memory_order_relaxed);
    }
}

static pthread_mutex_t g_uart_buf_lock = PTHREAD_MUTEX_INITIALIZER;
static char g_uart_line_buf[512];
static size_t g_uart_line_len = 0;

void vphone_hv_uart_flush(void) {
    pthread_mutex_lock(&g_uart_buf_lock);
    if (g_uart_line_len > 0) {
        (void)fwrite(g_uart_line_buf, 1, g_uart_line_len, stdout);
        g_uart_line_len = 0;
        fflush(stdout);
    }
    pthread_mutex_unlock(&g_uart_buf_lock);
}

static pthread_mutex_t g_uart_obs_lock = PTHREAD_MUTEX_INITIALIZER;
static char g_uart_obs_buf[256];
static size_t g_uart_obs_len = 0;

void vphone_hv_uart_observe_char(char ch) {
    record_milestone_once(&vphone_hv_g_t_first_uart);
    if (__builtin_expect(atomic_load_explicit(&vphone_hv_g_t_mount_root, memory_order_relaxed) != 0ULL, 1)) return;
    pthread_mutex_lock(&g_uart_obs_lock);
    if (g_uart_obs_len < sizeof(g_uart_obs_buf) - 1U) {
        g_uart_obs_buf[g_uart_obs_len++] = ch;
    }
    if (ch == '\n' || g_uart_obs_len >= sizeof(g_uart_obs_buf) - 1U) {
        g_uart_obs_buf[g_uart_obs_len] = '\0';
        if (strstr(g_uart_obs_buf, "mount-complete") || strstr(g_uart_obs_buf, "BSD root:")) {
            record_milestone_once(&vphone_hv_g_t_mount_root);
        }
        g_uart_obs_len = 0;
    }
    pthread_mutex_unlock(&g_uart_obs_lock);
}

static void uart_emit_char(char ch) {
    record_milestone_once(&vphone_hv_g_t_first_uart);
    pthread_mutex_lock(&g_uart_buf_lock);
    if (g_uart_line_len < sizeof(g_uart_line_buf) - 1U) {
        g_uart_line_buf[g_uart_line_len++] = ch;
    }
    if (ch == '\n' || g_uart_line_len >= sizeof(g_uart_line_buf) - 1U) {
        g_uart_line_buf[g_uart_line_len] = '\0';
        if (atomic_load_explicit(&vphone_hv_g_t_mount_root, memory_order_relaxed) == 0ULL &&
            (strstr(g_uart_line_buf, "mount-complete") || strstr(g_uart_line_buf, "BSD root:"))) {
            record_milestone_once(&vphone_hv_g_t_mount_root);
        }
        (void)fwrite(g_uart_line_buf, 1, g_uart_line_len, stdout);
        g_uart_line_len = 0;
    }
    pthread_mutex_unlock(&g_uart_buf_lock);
}

typedef struct { uint64_t va, pa0; uint32_t orig[16]; uint8_t patched[16]; } vbar_hook_t;
static pthread_mutex_t g_vbar_lock = PTHREAD_MUTEX_INITIALIZER;
static vbar_hook_t g_vbar_hooks[8];
static int g_vbar_hook_cnt;

typedef struct {
    uint64_t saved_pac_bits;
    bool     has_saved_pac_bits;
    uint64_t cached_tt1;
    uint64_t cached_nopac_va;
    uint64_t cached_nopac_pa;
    bool     cached_nopac_valid;
} nopac_vcpu_state_t;

static nopac_vcpu_state_t g_nopac_vcpu[VPHONE_MAX_AP_CPUS];

#define SHARED_CACHE_BASE 0x180000000ULL
#define SHARED_CACHE_END  0x300000000ULL
#define SCTLR_TSCXT (1ULL << 20) /* EL0 may not use SCXTNUM_EL0 */

#define MAX_PREEMPTED_PT_TIDS  128U
#define PREEMPTED_PT_MAX_DEPTH 4U
#define PREEMPTED_DISJOINT_CAP 64U
static atomic_uint_fast64_t g_preempted_pt_tids[MAX_PREEMPTED_PT_TIDS];
/* What the interrupted operation of each thread was asked to do, and the stack of genter
 * return PCs awaiting completion. For disjoint-buffer ops (6, 8, 21), we snapshot the (root, va)
 * pairs out of guest DRAM at the initial gexit BEFORE XNU runs and can overwrite per_cpu_data. */
typedef struct {
    atomic_uint op;
    uint32_t    depth;
    uint64_t    x0, x1, x2, x3;
    uint64_t    ret_pc[PREEMPTED_PT_MAX_DEPTH];
    uint32_t    disj_cnt;
    uint8_t     disj_valid;
    uint64_t    disj_r[PREEMPTED_DISJOINT_CAP];
    uint64_t    disj_va[PREEMPTED_DISJOINT_CAP];
} preempted_pt_op_t;
static preempted_pt_op_t g_preempted_pt_ops[MAX_PREEMPTED_PT_TIDS];
static _Thread_local uint32_t t_ff_replay_op = 0U;
static _Thread_local uint64_t t_ff_x0 = 0ULL, t_ff_x1 = 0ULL, t_ff_x2 = 0ULL, t_ff_x3 = 0ULL;
static _Thread_local uint32_t t_disj_replay_cnt = 0U;
static _Thread_local uint64_t t_disj_replay_r[PREEMPTED_DISJOINT_CAP];
static _Thread_local uint64_t t_disj_replay_va[PREEMPTED_DISJOINT_CAP];
static atomic_int g_preempted_pt_count = 0;
static atomic_int g_preempted_pt_zero = 0;
static atomic_int g_preempted_pt_overflow = 0;
/* Where SPTM hands an interrupted call to XNU. It is not in XNU's vector table at VBAR_EL1. */
static _Atomic uint64_t g_sptm_delegate_pc = 0;

/* Calls whose handler needs only their registers and may run twice. RETYPE (1) is the one interrupted most often, by far;
 * all that its handler does concerns the one page in X0. */
static inline bool is_exact_replayable_sptm_op(uint32_t op) {
    return vphone_hv_is_range_sptm_op(op) || op == 1U || (op >= 9U && op <= 12U) ||
           op == 14U || op == 15U || op == 39U;
}

static void capture_preempted_disjoint_ops(preempted_pt_op_t *o, uint32_t op,
                                           uint64_t x0, uint64_t x1, uint64_t x2) {
    o->disj_cnt = 0U;
    o->disj_valid = 0U;
    if (!vphone_hv_g_ram) return;
    if (op == 6U || op == 8U) {
        if (x2 >= 1ULL && x2 <= PREEMPTED_DISJOINT_CAP &&
            vphone_hv_valid_dram(x1, (size_t)(x2 * 24ULL))) {
            const uint8_t *base = vphone_hv_g_ram + (x1 - vphone_hv_g_dram_base);
            for (uint32_t k = 0U; k < (uint32_t)x2; k++) {
                memcpy(&o->disj_r[k], base + (size_t)k * 24U, sizeof(uint64_t));
                memcpy(&o->disj_va[k], base + (size_t)k * 24U + 8U, sizeof(uint64_t));
            }
            o->disj_cnt = (uint32_t)x2;
            o->disj_valid = 1U;
        }
    } else if (op == 21U) {
        if (x1 >= 1ULL && x1 <= 256ULL && vphone_hv_valid_dram(x0, (size_t)(x1 * 24ULL))) {
            const uint8_t *base = vphone_hv_g_ram + (x0 - vphone_hv_g_dram_base);
            uint64_t idx = 0ULL;
            uint32_t out_k = 0U;
            bool ok = true;
            while (idx < x1) {
                uint32_t nm = 0U;
                memcpy(&nm, base + idx * 24ULL + 16ULL, sizeof(nm));
                if (idx + 1ULL + (uint64_t)nm > x1 || out_k + nm > PREEMPTED_DISJOINT_CAP) {
                    ok = false;
                    break;
                }
                idx++;
                for (uint32_t j = 0U; j < nm; j++, idx++, out_k++) {
                    memcpy(&o->disj_r[out_k], base + idx * 24ULL, sizeof(uint64_t));
                    memcpy(&o->disj_va[out_k], base + idx * 24ULL + 8ULL, sizeof(uint64_t));
                }
            }
            if (ok) {
                o->disj_cnt = out_k;
                o->disj_valid = 1U;
            }
        }
    }
}

/* iOS/cloudOS 27.2+ routes sptm_return_from_exception through genter #0 with an entry-type
 * tag in bits [63:48] of x16:
 *   0x0400<<48: resume SPTM when the thread has no TXM context ([TPIDR_EL1+0x560] == NULL)
 *   0x0500<<48: resume SPTM/TXM when the thread has a TXM context (user-task threads)
 *   0x0600<<48: resume SK domain
 * Entry type 0x0200<<48 is the fleh exception-entry acknowledgement and must not match here. */
static inline bool is_sptm_resume_x16(uint64_t x16) {
    return x16 == 0x0400000000000000ULL ||
           x16 == 0x0500000000000000ULL ||
           x16 == 0x0600000000000000ULL;
}

static void atomic_dec_positive(atomic_int *ctr) {
    int cur = atomic_load_explicit(ctr, memory_order_acquire);
    while (cur > 0) {
        if (atomic_compare_exchange_weak_explicit(ctr, &cur, cur - 1,
                                                  memory_order_acq_rel, memory_order_acquire))
            return;
    }
}

static void preempted_pt_mark(uint64_t tid, uint32_t op, uint64_t x0, uint64_t x1, uint64_t x2, uint64_t x3, uint64_t ret_pc) {
    if (!tid) {
        atomic_fetch_add_explicit(&g_preempted_pt_zero, 1, memory_order_acq_rel);
        return;
    }
    if (atomic_load_explicit(&g_preempted_pt_overflow, memory_order_acquire)) return;
    for (uint32_t i = 0; i < MAX_PREEMPTED_PT_TIDS; i++) {
        if (atomic_load_explicit(&g_preempted_pt_tids[i], memory_order_acquire) != tid) continue;
        preempted_pt_op_t *o = &g_preempted_pt_ops[i];
        (void)atomic_load_explicit(&o->op, memory_order_acquire);
        if (o->depth < PREEMPTED_PT_MAX_DEPTH) o->ret_pc[o->depth] = ret_pc;
        o->depth++;
        o->disj_valid = 0U;
        o->disj_cnt = 0U;
        atomic_store_explicit(&o->op, 0U, memory_order_release);
        return;
    }
    atomic_fetch_add_explicit(&g_preempted_pt_count, 1, memory_order_acq_rel);
    for (uint32_t i = 0; i < MAX_PREEMPTED_PT_TIDS; i++) {
        uint64_t exp = 0ULL;
        if (atomic_compare_exchange_strong_explicit(&g_preempted_pt_tids[i], &exp, tid,
                                                    memory_order_acq_rel, memory_order_acquire)) {
            preempted_pt_op_t *o = &g_preempted_pt_ops[i];
            o->x0 = x0; o->x1 = x1; o->x2 = x2; o->x3 = x3;
            memset(o->ret_pc, 0, sizeof(o->ret_pc));
            o->ret_pc[0] = ret_pc;
            o->depth = 1U;
            capture_preempted_disjoint_ops(o, op, x0, x1, x2);
            atomic_store_explicit(&o->op, op, memory_order_release);
            return;
        }
    }
    atomic_store_explicit(&g_preempted_pt_overflow, 1, memory_order_release);
    atomic_dec_positive(&g_preempted_pt_count);
}

static inline bool preempted_pt_any_active(void) {
    return atomic_load_explicit(&g_preempted_pt_count, memory_order_acquire) > 0 ||
           atomic_load_explicit(&g_preempted_pt_zero, memory_order_acquire) > 0 ||
           atomic_load_explicit(&g_preempted_pt_overflow, memory_order_acquire) != 0;
}

static bool preempted_pt_has(uint64_t tid) {
    if (atomic_load_explicit(&g_preempted_pt_overflow, memory_order_acquire) != 0) return true;
    if (!tid) return atomic_load_explicit(&g_preempted_pt_zero, memory_order_acquire) > 0;
    for (uint32_t i = 0; i < MAX_PREEMPTED_PT_TIDS; i++) {
        if (atomic_load_explicit(&g_preempted_pt_tids[i], memory_order_acquire) == tid) return true;
    }
    return false;
}

static uint32_t preempted_pt_on_resume_exit(uint64_t tid, uint64_t elr_gl1, uint64_t saved_vbar_el1,
                                            uint64_t *out_x0, uint64_t *out_x1, uint64_t *out_x2) {
    *out_x0 = 0ULL; *out_x1 = 0ULL; *out_x2 = 0ULL;
    t_ff_replay_op = 0U;
    t_ff_x0 = 0ULL; t_ff_x1 = 0ULL; t_ff_x2 = 0ULL; t_ff_x3 = 0ULL;
    t_disj_replay_cnt = 0U;
    uint64_t delegate_pc = atomic_load_explicit(&g_sptm_delegate_pc, memory_order_relaxed);
    bool fallback_delegated =
        (delegate_pc != 0ULL && elr_gl1 == delegate_pc) ||
        (saved_vbar_el1 != 0ULL &&
         elr_gl1 >= saved_vbar_el1 &&
         elr_gl1 < saved_vbar_el1 + 0x800ULL);
    if (atomic_load_explicit(&g_preempted_pt_overflow, memory_order_acquire) != 0) return 0U;
    if (!tid) {
        if (!fallback_delegated) atomic_dec_positive(&g_preempted_pt_zero);
        return 0U;
    }
    for (uint32_t i = 0; i < MAX_PREEMPTED_PT_TIDS; i++) {
        if (atomic_load_explicit(&g_preempted_pt_tids[i], memory_order_acquire) != tid) continue;
        preempted_pt_op_t *o = &g_preempted_pt_ops[i];
        uint32_t op = atomic_load_explicit(&o->op, memory_order_acquire);
        uint32_t d = o->depth;
        uint64_t expected_pc = (d > 0U && d <= PREEMPTED_PT_MAX_DEPTH) ? o->ret_pc[d - 1U] : 0ULL;
        bool still_delegated = expected_pc ? (elr_gl1 != expected_pc) : fallback_delegated;
        if (d > 1U) {
            if (!still_delegated) {
                o->depth = d - 1U;
                if (o->depth < PREEMPTED_PT_MAX_DEPTH) o->ret_pc[o->depth] = 0ULL;
                atomic_store_explicit(&o->op, 0U, memory_order_release);
            }
            return 0U;
        }
        if (op != 0U) {
            t_ff_x0 = o->x0; t_ff_x1 = o->x1; t_ff_x2 = o->x2; t_ff_x3 = o->x3;
            if ((op == 6U || op == 8U || op == 21U) && o->disj_valid) {
                t_disj_replay_cnt = o->disj_cnt;
                if (t_disj_replay_cnt > 0U) {
                    memcpy(t_disj_replay_r, o->disj_r, (size_t)t_disj_replay_cnt * sizeof(uint64_t));
                    memcpy(t_disj_replay_va, o->disj_va, (size_t)t_disj_replay_cnt * sizeof(uint64_t));
                }
                t_ff_replay_op = 0xfeU;
            } else if (is_exact_replayable_sptm_op(op)) {
                t_ff_replay_op = op;
            }
        }
        if (still_delegated) return 0U;
        if (op != 0U) {
            *out_x0 = o->x0;
            *out_x1 = o->x1;
            *out_x2 = o->x2;
        }
        o->depth = 0U;
        o->disj_valid = 0U;
        o->disj_cnt = 0U;
        memset(o->ret_pc, 0, sizeof(o->ret_pc));
        atomic_store_explicit(&o->op, 0U, memory_order_relaxed);
        uint64_t exp = tid;
        if (atomic_compare_exchange_strong_explicit(&g_preempted_pt_tids[i], &exp, 0ULL,
                                                    memory_order_acq_rel, memory_order_relaxed)) {
            atomic_dec_positive(&g_preempted_pt_count);
        }
        return op;
    }
    return 0U;
}

void vphone_hv_sptm_on_genter(vphone_hv_ap_cpu_t *cpu, uint32_t gimm, uint64_t pc,
                              uint64_t tid, uint64_t x16, uint64_t x0, uint64_t x1, uint64_t x2) {
    vphone_hv_gxf_state_t *gxf = &cpu->gxf;
    /* iOS/cloudOS <=27.0.x uses genter #1 for sptm_resume_from_exception; 27.2+ uses genter #0
     * with x16 = 0x0400/0x0500/0x0600 << 48. */
    bool is_resume = (gimm == 1U) || (!gimm && is_sptm_resume_x16(x16));
    gxf->genter_imm = is_resume ? 1U : gimm;
    gxf->genter_ret_pc = pc;
    if (is_resume) {
        cpu->pending_op = (preempted_pt_any_active() && preempted_pt_has(tid)) ? 0xffU : 0U;
    } else if (!gimm) {
        cpu->pending_op = 0U;
        uint32_t op = (uint32_t)(x16 & 0xffffU);
        if ((x16 >> 16) == 0ULL && vphone_hv_is_pt_modifying_sptm_op(op)) {
            cpu->pending_op = op;
            cpu->pending_x16 = x16;
            cpu->pending_x0 = x0;
            cpu->pending_x1 = x1;
            cpu->pending_x2 = x2;
        }
    } else {
        cpu->pending_op = 0U;
    }
}

uint32_t vphone_hv_sptm_on_gexit(vphone_hv_ap_cpu_t *cpu, uint64_t tid, uint64_t elr_gl1) {
    vphone_hv_gxf_state_t *gxf = &cpu->gxf;
    uint32_t pop = cpu->pending_op;
    cpu->pending_op = 0U;
    if (vphone_hv_is_pt_modifying_sptm_op(pop) && gxf->genter_imm == 0U && elr_gl1 != gxf->genter_ret_pc) {
        /* This PT-modifying SPTM call was interrupted and delegated to XNU;
         * tag the thread so its subsequent sptm_return_from_exception resyncs. */
        preempted_pt_mark(tid, pop, cpu->pending_x0, cpu->pending_x1, cpu->pending_x2, cpu->pending_x3, gxf->genter_ret_pc);
        atomic_store_explicit(&g_sptm_delegate_pc, elr_gl1, memory_order_relaxed);
    }
    if (pop == 0xffU) {
        /* A resumed operation has run on. What it wrote after the interruption was published by nobody. */
        uint64_t x0 = 0ULL, x1 = 0ULL, x2 = 0ULL;
        uint32_t was = preempted_pt_on_resume_exit(tid, elr_gl1, gxf->el1_saved[1], &x0, &x1, &x2);
        if (vphone_hv_is_range_sptm_op(was)) {
            pop = was;
            cpu->pending_x16 = was;
            cpu->pending_x0 = x0;
            cpu->pending_x1 = x1;
            cpu->pending_x2 = x2;
        }
    }
    return pop;
}

/* A resumed call that vphone_hv_sptm_on_gexit gave as 0xff: the call it was, with its arguments pending again, or 0xfe for
 * its list of pages, or still 0xff when only a sync of everything will do. */
uint32_t vphone_hv_sptm_take_replay(vphone_hv_ap_cpu_t *cpu, uint32_t pop) {
    if (pop != 0xffU || t_ff_replay_op == 0U) return pop;
    pop = t_ff_replay_op;
    t_ff_replay_op = 0U;
    if (pop != 0xfeU) {
        cpu->pending_x16 = pop;
        cpu->pending_x0 = t_ff_x0;
        cpu->pending_x1 = t_ff_x1;
        cpu->pending_x2 = t_ff_x2;
        cpu->pending_x3 = t_ff_x3;
    }
    return pop;
}

static inline uint32_t ram_rd32(uint64_t pa) {
    uint32_t v = 0U;
    if (vphone_hv_valid_dram(pa, sizeof(v)))
        memcpy(&v, vphone_hv_g_ram + (pa - vphone_hv_g_dram_base), sizeof(v));
    return v;
}

static inline uint64_t ram_rd64(uint64_t pa) {
    uint64_t v = 0ULL;
    if (vphone_hv_valid_dram(pa, sizeof(v)))
        memcpy(&v, vphone_hv_g_ram + (pa - vphone_hv_g_dram_base), sizeof(v));
    return v;
}

static inline void ram_wr64(uint64_t pa, uint64_t v) {
    if (vphone_hv_valid_dram(pa, sizeof(v)))
        memcpy(vphone_hv_g_ram + (pa - vphone_hv_g_dram_base), &v, sizeof(v));
}

static inline uint64_t rd_va64(uint64_t tt, uint64_t va) {
    return ram_rd64(vphone_hv_va_to_pa(tt, va));
}

/* For a register that nearly always has the value already: a read then takes the place of the write. */
static inline void put_sys_reg(hv_vcpu_t vcpu, hv_sys_reg_t reg, uint64_t v) {
    uint64_t cur = 0ULL;
    if (hv_vcpu_get_sys_reg(vcpu, reg, &cur) == HV_SUCCESS && cur == v) return;
    hv_vcpu_set_sys_reg(vcpu, reg, v);
}

static inline void set_spsr_gl1(hv_vcpu_t vcpu, vphone_hv_gxf_state_t *gxf, uint64_t v) {
    gxf->s3_shadow[6][10][3] = v;
    if (vphone_hv_g_has_dbg45) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBVR5_EL1, v);
    else if (vphone_hv_g_has_csv2_2) {
        if (__builtin_available(macOS 15.2, *)) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCXTNUM_EL1, v);
    }
}

static inline uint64_t get_spsr_gl1(hv_vcpu_t vcpu, const vphone_hv_gxf_state_t *gxf) {
    if (vphone_hv_g_has_dbg45) { uint64_t v = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_DBGBVR5_EL1, &v); return v; }
    if (vphone_hv_g_has_csv2_2) {
        if (__builtin_available(macOS 15.2, *)) {
            uint64_t v = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCXTNUM_EL1, &v); return v;
        }
    }
    return gxf->s3_shadow[6][10][3];
}

static inline void set_elr_gl1(hv_vcpu_t vcpu, vphone_hv_gxf_state_t *gxf, uint64_t v) {
    gxf->s3_shadow[6][10][6] = v;
    if (vphone_hv_g_has_dbg45) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_DBGBVR4_EL1, v);
}

static inline uint64_t get_elr_gl1(hv_vcpu_t vcpu, const vphone_hv_gxf_state_t *gxf) {
    if (vphone_hv_g_has_dbg45) { uint64_t v = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_DBGBVR4_EL1, &v); return v; }
    return gxf->s3_shadow[6][10][6];
}

static inline void set_esr_gl1(hv_vcpu_t vcpu, vphone_hv_gxf_state_t *gxf, uint64_t v) {
    gxf->s3_shadow[6][10][5] = v;
    put_sys_reg(vcpu, HV_SYS_REG_CONTEXTIDR_EL1, v & 0xffffffffULL);
}

static inline void set_aspsr_gl1(hv_vcpu_t vcpu, vphone_hv_gxf_state_t *gxf, uint64_t v) {
    gxf->s3_shadow[6][10][4] = v;
    if (vphone_hv_g_has_afsr0) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AFSR0_EL1, v & 0xffffffffULL);
    else if (vphone_hv_g_has_mdccint) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MDCCINT_EL1, v & 0xffffffffULL);
    else if (vphone_hv_afsr1_backs_aspsr()) {
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AFSR1_EL1, gxf->guarded ? (((v & 0xffffffULL) << 1) | 1ULL) : 0ULL);
    } else if (vphone_hv_amair_backs_aspsr()) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AMAIR_EL1, v & 0xffffffffULL);
}

static inline uint64_t get_aspsr_gl1(hv_vcpu_t vcpu, const vphone_hv_gxf_state_t *gxf) {
    if (vphone_hv_g_has_afsr0) { uint64_t v = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_AFSR0_EL1, &v); return v; }
    if (vphone_hv_g_has_mdccint) { uint64_t v = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_MDCCINT_EL1, &v); return v; }
    if (vphone_hv_afsr1_backs_aspsr()) {
        if (!gxf->guarded) return gxf->s3_shadow[6][10][4];
        uint64_t v = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_AFSR1_EL1, &v); return (v >> 1) & 0xffffffULL;
    }
    if (vphone_hv_amair_backs_aspsr()) { uint64_t v = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_AMAIR_EL1, &v); return v; }
    return gxf->s3_shadow[6][10][4];
}

/* The register that stands for SPRR_PERM_EL1, or 0. */
static inline hv_sys_reg_t sprr1_reg(void) {
    if (vphone_hv_amair_backs_sprr1()) return HV_SYS_REG_AMAIR_EL1;
    if (vphone_hv_scxt1_backs_sprr1()) {
        if (__builtin_available(macOS 15.2, *)) return HV_SYS_REG_SCXTNUM_EL1;
    }
    return (hv_sys_reg_t)0;
}

static inline void sync_hw_sprr0(hv_vcpu_t vcpu, vphone_hv_gxf_state_t *gxf) {
    uint64_t s0 = gxf->guarded ? gxf->sprr_perm_el0 : gxf->normal_sprr_perm_el0;
    /* When scxtnum0 is active, SCTLR_EL1.TSCXT is cleared so EL0 can execute MSR SCXTNUM_EL0
     * untrapped; never trust cached hw_sprr0 there. This holds on GENTER too: SPTM saves what it reads
     * in SPRR_PERM_EL0 and writes it back, which would make a value from EL0 the guest's own. */
    if (vphone_hv_g_has_csv2_2 || vphone_hv_g_has_scxtnum0) {
        if (__builtin_available(macOS 15.2, *)) {
            if (s0 != gxf->hw_sprr0) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCXTNUM_EL0, s0);
            else if (vphone_hv_g_has_scxtnum0) put_sys_reg(vcpu, HV_SYS_REG_SCXTNUM_EL0, s0);
        }
    }
    gxf->hw_sprr0 = s0;
}

/* Inside GXF, SPTM sets the register without an exit (FAST_SITE_SPRR1_NATIVE), so sprr_perm_el1 and hw_sprr1 can be behind it
 * until GEXIT or SPTM's next write that does exit. Both have to look at the register: `in_gxf` says that the guest comes from
 * there. Outside GXF nothing but the VMM changes it. */
static inline void sync_hw_sprr1(hv_vcpu_t vcpu, vphone_hv_gxf_state_t *gxf, bool in_gxf) {
    uint64_t s1 = gxf->guarded ? gxf->sprr_perm_el1 : gxf->normal_sprr_perm_el1;
    hv_sys_reg_t reg = sprr1_reg();
    if (reg != (hv_sys_reg_t)0) {
        if (s1 != gxf->hw_sprr1) hv_vcpu_set_sys_reg(vcpu, reg, s1);
        else if (in_gxf) put_sys_reg(vcpu, reg, s1);
    }
    gxf->hw_sprr1 = s1;
}

static void install_vbar_gl1_hooks_va(hv_vcpu_t vcpu, uint64_t vbar_va) {
    if (!vbar_va) return;
    pthread_mutex_lock(&g_vbar_lock);
    for (int i = 0; i < g_vbar_hook_cnt; i++) if (g_vbar_hooks[i].va == vbar_va) { pthread_mutex_unlock(&g_vbar_lock); return; }
    uint64_t pa0 = vphone_hv_guest_va_to_pa_raw(vcpu, 0, vbar_va);
    if (!vphone_hv_valid_dram(pa0, 4) || g_vbar_hook_cnt >= 8) { pthread_mutex_unlock(&g_vbar_lock); return; }
    for (int i = 0; i < g_vbar_hook_cnt; i++) if (g_vbar_hooks[i].pa0 == pa0) {
        g_vbar_hooks[g_vbar_hook_cnt] = g_vbar_hooks[i]; g_vbar_hooks[g_vbar_hook_cnt++].va = vbar_va;
        pthread_mutex_unlock(&g_vbar_lock); return;
    }
    vbar_hook_t *h = &g_vbar_hooks[g_vbar_hook_cnt++]; memset(h, 0, sizeof(*h)); h->va = vbar_va; h->pa0 = pa0;
    for (uint32_t slot = 0; slot < 16U; slot++) {
        uint64_t spa = vphone_hv_guest_va_to_pa_raw(vcpu, 0, vbar_va + (uint64_t)slot * 0x80ULL);
        uint32_t orig_w = 0, hvc = 0xd4000002U | ((0x47e0U + slot) << 5);
        if (!vphone_hv_valid_dram(spa, 4)) continue;
        memcpy(&orig_w, vphone_hv_g_ram + (spa - vphone_hv_g_dram_base), 4);
        if (!orig_w || orig_w == hvc) continue;
        if (!vphone_hv_boot_ensure_ram_writable(spa, 4)) continue;
        h->orig[slot] = orig_w; h->patched[slot] = 1;
        memcpy(vphone_hv_g_ram + (spa - vphone_hv_g_dram_base), &hvc, 4);
        sys_icache_invalidate(vphone_hv_g_ram + (spa - vphone_hv_g_dram_base), 4);
    }
    __asm__ volatile("dsb ish" ::: "memory");
    if (vphone_hv_g_verbose) printf("[VMM] Runtime VBAR_GL1 hooked VA=0x%llx PA0=0x%llx\n", vbar_va, pa0);
    pthread_mutex_unlock(&g_vbar_lock);
}

static inline bool is_sprr_perm_el0_reg(uint32_t op1, uint32_t crm, uint32_t op2) {
    return (op1 == 6U && crm == 1U && op2 == 5U) || (op1 == 4U && crm == 2U && op2 == 7U) || (op1 == 4U && crm == 1U && op2 == 5U);
}

static inline bool is_sprr_perm_el1_reg(uint32_t op1, uint32_t crm, uint32_t op2) {
    return (op1 == 6U && crm == 1U && op2 == 6U) || (op1 == 4U && crm == 2U && op2 == 3U);
}

static uint64_t *s3_reg_slot(vphone_hv_gxf_state_t *gxf, uint32_t op1, uint32_t crm, uint32_t op2) {
    if (is_sprr_perm_el0_reg(op1, crm, op2)) return gxf->guarded ? &gxf->sprr_perm_el0 : &gxf->normal_sprr_perm_el0;
    if (is_sprr_perm_el1_reg(op1, crm, op2)) return gxf->guarded ? &gxf->sprr_perm_el1 : &gxf->normal_sprr_perm_el1;
    return &gxf->s3_shadow[op1][crm][op2];
}

void vphone_hv_handle_s3_access(vphone_hv_gxf_state_t *gxf, uint32_t is_r, uint32_t rt,
                                uint32_t op0, uint32_t op1, uint32_t crn, uint32_t crm, uint32_t op2, uint64_t pc) {
    if (op0 != 3 || crn != 15) {
        if (is_r) vphone_hv_set_gpr(rt, 0);
        if (vphone_hv_g_verbose) printf("[CPU%u S3 UNHANDLED] %c S%u_%u_c%u_c%u_%u PC=0x%llx\n", vphone_hv_t_cpu->cpu_id, is_r?'R':'W', op0, op1, crn, crm, op2, pc);
        return;
    }
    if (is_r && gxf->guarded && is_sprr_perm_el1_reg(op1, crm, op2) && sprr1_reg() != (hv_sys_reg_t)0)
        hv_vcpu_get_sys_reg(vphone_hv_t_cpu->vcpu, sprr1_reg(), &gxf->sprr_perm_el1); /* see sync_hw_sprr1 */
    if (is_r) {
        uint64_t v = (op1 == 6 && crm == 8 && op2 == 0) ? (gxf->guarded ? 1ULL : 0ULL) :
                     (op1 == 6 && crm == 10 && op2 == 4) ? get_aspsr_gl1(vphone_hv_t_cpu->vcpu, gxf) :
                     (op1 == 6 && crm == 12 && op2 == 4) ? 0xdeadbeef0001ULL :
                     (op1 == 4 && crm == 2 && op2 == 6 && !gxf->s3_shadow[4][2][6]) ? gxf->s3_shadow[6][3][0] :
                     *s3_reg_slot(gxf, op1, crm, op2);
        vphone_hv_set_gpr(rt, v);
    } else {
        uint64_t v = vphone_hv_get_gpr(rt);
        bool from_el0 = false;
        if (!gxf->guarded) {
            uint64_t cp = 0;
            hv_vcpu_get_reg(vphone_hv_t_cpu->vcpu, HV_REG_CPSR, &cp);
            from_el0 = ((cp & 0xfULL) == 0ULL);
        }
        if (is_sprr_perm_el0_reg(op1, crm, op2)) {
            if (from_el0) {
                if (v != gxf->normal_sprr_perm_el0) { gxf->normal_sprr_perm_el0 = v; vphone_hv_t_cpu->sprr_gen++; }
                gxf->sprr_perm_el0 = v;
            } else {
                gxf->sprr_perm_el0 = v;
                if ((!gxf->guarded || v != 0x8004000c8080ULL) && gxf->normal_sprr_perm_el0 != v) {
                    gxf->normal_sprr_perm_el0 = v; vphone_hv_t_cpu->sprr_gen++;
                }
            }
            sync_hw_sprr0(vphone_hv_t_cpu->vcpu, gxf);
            vphone_hv_sync_fast_vcpu_state(vphone_hv_t_cpu->cpu_id, gxf);
        } else if (is_sprr_perm_el1_reg(op1, crm, op2)) {
            if (!from_el0) {
                gxf->sprr_perm_el1 = v;
                bool update_normal = !gxf->guarded ||
                    (op1 == 6U && crm == 1U && op2 == 6U && !gxf->in_gl0 && v == VPHONE_SPRR1_OF_KERNEL);
                if (update_normal && gxf->normal_sprr_perm_el1 != v) {
                    gxf->normal_sprr_perm_el1 = v; vphone_hv_t_cpu->sprr_gen++;
                }
                sync_hw_sprr1(vphone_hv_t_cpu->vcpu, gxf, gxf->guarded);
                vphone_hv_sync_fast_vcpu_state(vphone_hv_t_cpu->cpu_id, gxf);
            }
        } else if (!from_el0 || op1 == 4U) {
            if (op1 == 6U && crm == 10U && op2 == 4U) {
                set_aspsr_gl1(vphone_hv_t_cpu->vcpu, gxf, v);
            } else {
                *s3_reg_slot(gxf, op1, crm, op2) = v;
            }
            if (op1 == 6U && crm == 3U && op2 == 0U && vphone_hv_t_cpu) {
                vphone_hv_sync_fast_vcpu_state(vphone_hv_t_cpu->cpu_id, gxf);
            }
            if (op1 == 6 && crm == 10 && op2 == 2) {
                if (gxf->guarded) hv_vcpu_set_sys_reg(vphone_hv_t_cpu->vcpu, HV_SYS_REG_VBAR_EL1, v);
                install_vbar_gl1_hooks_va(vphone_hv_t_cpu->vcpu, v);
            }
        }
    }
}

static bool emulate_vbar_slot(vphone_hv_gxf_state_t *gxf, uint32_t slot) {
    vbar_hook_t *h = NULL; uint64_t vbar_gl1 = gxf->s3_shadow[6][10][2];
    pthread_mutex_lock(&g_vbar_lock);
    for (int i = 0; i < g_vbar_hook_cnt; i++) if (g_vbar_hooks[i].va == vbar_gl1) { h = &g_vbar_hooks[i]; break; }
    pthread_mutex_unlock(&g_vbar_lock);
    if (!h || slot >= 16 || !h->patched[slot]) return false;
    uint32_t w = h->orig[slot]; uint64_t sva = vbar_gl1 + (uint64_t)slot * 0x80ULL;
    if ((w & 0xfc000000U) == 0x14000000U) hv_vcpu_set_reg(vphone_hv_t_cpu->vcpu, HV_REG_PC, sva + (uint64_t)((int64_t)((int32_t)(w << 6) >> 6) * 4));
    else if ((w & 0x9f000000U) == 0x90000000U) {
        int64_t imm21 = ((int64_t)((w >> 5) & 0x7ffffU) << 2) | ((w >> 29) & 0x3U); if (imm21 & (1LL << 20)) imm21 -= (1LL << 21);
        vphone_hv_set_gpr(w & 0x1fU, (sva & ~0xfffULL) + (uint64_t)(imm21 << 12)); hv_vcpu_set_reg(vphone_hv_t_cpu->vcpu, HV_REG_PC, sva + 4);
    } else if ((w & 0x7f800000U) == 0x52800000U) {
        uint64_t val = ((uint64_t)((w >> 5) & 0xffffU)) << (((w >> 21) & 3U) * 16U);
        vphone_hv_set_gpr(w & 0x1fU, ((w >> 31) & 1U) ? val : (val & 0xffffffffULL)); hv_vcpu_set_reg(vphone_hv_t_cpu->vcpu, HV_REG_PC, sva + 4);
    } else if ((w & 0xffe0001fU) == 0xd4000002U) {
        uint32_t himm = (w >> 5) & 0xffffU;
        if (himm >= 0x8000U) {
            uint32_t ow = vphone_hv_g_s3_descs[(himm - 0x8000U) >> 5];
            vphone_hv_handle_s3_access(gxf, (ow >> 21) & 1U, himm & 0x1fU, 3, (ow >> 16) & 7U, (ow >> 12) & 0xfU, (ow >> 8) & 0xfU, (ow >> 5) & 7U, sva);
        }
        hv_vcpu_set_reg(vphone_hv_t_cpu->vcpu, HV_REG_PC, sva + 4);
    } else if ((w & 0xffd00000U) == 0xd5100000U) {
        uint32_t key = w & ~0x1fU, rt = w & 0x1fU, is_r = (w >> 21) & 1U;
        hv_sys_reg_t sr = 0;
        if      (key == 0xd53003c0U || key == 0xd51003c0U) sr = HV_SYS_REG_DBGWVR3_EL1;
        else if (vphone_hv_g_has_dbg45 && (key == 0xd5300480U || key == 0xd5100480U)) sr = HV_SYS_REG_DBGBVR4_EL1;
        else if (vphone_hv_g_has_dbg45 && (key == 0xd5300580U || key == 0xd5100580U)) sr = HV_SYS_REG_DBGBVR5_EL1;
        else if (vphone_hv_g_has_amair && (key == 0xd538a300U || key == 0xd518a300U)) sr = HV_SYS_REG_AMAIR_EL1;
        else if (vphone_hv_g_has_afsr0 && (key == 0xd5385100U || key == 0xd5185100U)) sr = HV_SYS_REG_AFSR0_EL1;
        else if (!vphone_hv_g_has_afsr0 && vphone_hv_g_has_mdccint && (key == 0xd5300200U || key == 0xd5100200U)) sr = HV_SYS_REG_MDCCINT_EL1;
        else if (key == 0xd5385120U || key == 0xd5185120U) sr = HV_SYS_REG_AFSR1_EL1;
        else if (key == 0xd538d020U || key == 0xd518d020U) sr = HV_SYS_REG_CONTEXTIDR_EL1;
        else if ((vphone_hv_g_has_csv2_2 || vphone_hv_g_has_scxtnum0) && (key == 0xd53bd0e0U || key == 0xd51bd0e0U)) {
            if (__builtin_available(macOS 15.2, *)) sr = HV_SYS_REG_SCXTNUM_EL0;
            else return false;
        } else if (((!vphone_hv_g_has_dbg45 && vphone_hv_g_has_csv2_2) ||
                    (vphone_hv_g_has_dbg45 && vphone_hv_g_has_scxtnum1)) &&
                   (key == 0xd538d0e0U || key == 0xd518d0e0U)) {
            if (__builtin_available(macOS 15.2, *)) sr = HV_SYS_REG_SCXTNUM_EL1;
            else return false;
        } else return false;
        if (is_r) { uint64_t v = 0; hv_vcpu_get_sys_reg(vphone_hv_t_cpu->vcpu, sr, &v); vphone_hv_set_gpr((int)rt, v); }
        else hv_vcpu_set_sys_reg(vphone_hv_t_cpu->vcpu, sr, vphone_hv_get_gpr((int)rt));
        hv_vcpu_set_reg(vphone_hv_t_cpu->vcpu, HV_REG_PC, sva + 4);
    } else if (w == 0xd503201fU) hv_vcpu_set_reg(vphone_hv_t_cpu->vcpu, HV_REG_PC, sva + 4);
    else return false;
    return true;
}

static const hv_sys_reg_t k_el1_ctx_regs[6] = {HV_SYS_REG_SP_EL1, HV_SYS_REG_VBAR_EL1, HV_SYS_REG_ELR_EL1, HV_SYS_REG_SPSR_EL1, HV_SYS_REG_ESR_EL1, HV_SYS_REG_FAR_EL1};

void vphone_hv_put_el1_exception_regs(hv_vcpu_t vcpu, const vphone_hv_gxf_state_t *gxf) {
    for (int i = 2; i < 6; i++) hv_vcpu_set_sys_reg(vcpu, k_el1_ctx_regs[i], gxf->el1_saved[i]);
}

/* Inside GXF the vCPU's ELR, SPSR, ESR and FAR_EL1 equal el1_saved[2..5] whenever the guest goes on, so GEXIT need not write
 * them. SPTM cannot reach them: its accesses are HVCs, and a write changes both. An exception overwrites them, but it goes
 * to a slot of VBAR_GL1, whose HVC puts them back. */
static void swap_el1_ctx(hv_vcpu_t vcpu, vphone_hv_gxf_state_t *gxf, bool save) {
    if (save) {
        for (int i = 0; i < 6; i++) hv_vcpu_get_sys_reg(vcpu, k_el1_ctx_regs[i], &gxf->el1_saved[i]);
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SP_EL1, gxf->sp_gl1);
        if (gxf->s3_shadow[6][10][2]) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_VBAR_EL1, gxf->s3_shadow[6][10][2]);
    } else {
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SP_EL1, &gxf->sp_gl1);
        for (int i = 0; i < 2; i++) hv_vcpu_set_sys_reg(vcpu, k_el1_ctx_regs[i], gxf->el1_saved[i]);
        /* Before SPTM has set VBAR_GL1 there are no such slots. */
        if (!gxf->guarded || !gxf->s3_shadow[6][10][2]) vphone_hv_put_el1_exception_regs(vcpu, gxf);
    }
}

static inline vphone_hv_root_cache_ent_t *trap_root_cache_lookup(vphone_hv_ap_cpu_t *cpu, uint64_t r, uint64_t s0, uint64_t s1) {
    uint32_t set = (uint32_t)((r >> 14) & (ROOT_CACHE_SETS - 1U));
    uint64_t ek = vphone_shadow_eff_perm_key(s0, s1);
    for (uint32_t w = 0; w < ROOT_CACHE_WAYS; w++) {
        vphone_hv_root_cache_ent_t *e = &cpu->root_cache[set][w];
        if (e->guest_l1 == r && vphone_shadow_eff_perm_key(e->sprr0, e->sprr1) == ek) return e;
    }
    return NULL;
}

static inline void kick_l1_add(uint64_t *roots, uint32_t *cnt, bool *bcast, uint64_t r) {
    if (!r || *bcast) return;
    for (uint32_t i = 0; i < *cnt; i++) {
        if (roots[i] == r) return;
    }
    if (*cnt < 16U) roots[(*cnt)++] = r;
    else *bcast = true;
}

/* Whether a pending UNNEST_REGION has the arguments that XNU gives it. Anything else gets the whole pmap. */
bool vphone_hv_unnest_is_ranged(const vphone_hv_ap_cpu_t *cpu) {
    uint64_t va = cpu->pending_x2, npages = cpu->pending_x3;
    return vphone_hv_valid_dram(cpu->pending_x0, VPHONE_PAGE_SZ) && vphone_hv_valid_dram(cpu->pending_x1, VPHONE_PAGE_SZ) &&
           atomic_load_explicit(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(cpu->pending_x1)], memory_order_acquire) != 0 &&
           (va & (VPHONE_PAGE_SZ - 1ULL)) == 0ULL && va >= SHARED_CACHE_BASE && va < (1ULL << 46) &&
           npages >= 1ULL && npages <= 8192ULL;
}

/* SPTM_FUNCTIONID_UNNEST_REGION(pmap_ttep, shared_region_ttep, va, npages): the pmap gets tables of its own for the range,
 * and the shared region's entries in it stop being global. Nothing outside the range changes. Launching an app makes hundreds
 * of these calls, so walking every table of the pmap for each of them held up all the other CPUs. */
void vphone_hv_sptm_publish_unnest(const vphone_hv_ap_cpu_t *cpu, uint64_t al1, uint64_t *kick_l1s, uint32_t *kick_l1_cnt,
                                   bool *kick_bcast, uint8_t *tlbi_k, uint64_t *tlbi_va) {
    const uint64_t roots[2] = {cpu->pending_x0, cpu->pending_x1};
    for (uint32_t i = 0; i < 2U; i++) {
        uint64_t kl1 = 0;
        vphone_hv_publish_user_range(roots[i], cpu->pending_x2, (uint32_t)cpu->pending_x3 | VPHONE_VA_RING_TABLE_OP,
                                     al1, &kl1, kick_bcast, tlbi_k, tlbi_va);
        kick_l1_add(kick_l1s, kick_l1_cnt, kick_bcast, kl1);
    }
}

static void sptm_full_nested_resync(uint64_t extra_root, bool *kick_bcast,
                                    uint8_t *tlbi_k, uint64_t *tlbi_va) {
    vphone_shadow_bump_l3_dirty_gen();
    vphone_shadow_bump_shared_l2_gen();
    atomic_fetch_add_explicit(&vphone_hv_g_nested_full_seq, 1ULL, memory_order_release);
    *kick_bcast = true;
    vphone_hv_resync_active_roots_for_shootdown(vphone_hv_t_cpu->shadow, extra_root, true, tlbi_k, tlbi_va);
}

void vphone_hv_sptm_handle_shared_or_nest_op(uint32_t pop, uint64_t x0, uint64_t x1, uint64_t x2,
                                             uint64_t *kick_l1s, uint32_t *kick_l1_cnt, bool *kick_bcast,
                                             uint8_t *tlbi_k, uint64_t *tlbi_va) {
    /* SPTM swapped op 9 and op 10 between iOS 26.x and 27.1+:
     * - CONFIGURE_SHAREDREGION(shared_ttep=x0, vaddr=x1, npages=x2) passes vaddr inside
     *   [SHARED_CACHE_BASE, SHARED_CACHE_END) in x1 and npages <= max_sc_pages in x2.
     * - NEST_REGION(grand_ttep=x0, subord_ttep=x1, vaddr=x2, npages=x3) passes the page-aligned
     *   nested vaddr inside [SHARED_CACHE_BASE, SHARED_CACHE_END) in x2.
     * Checking both x1 and x2 avoids relying on DRAM bounds (an 8 GiB guest has DRAM
     * [0x80000000, 0x280000000), which overlaps SHARED_CACHE_BASE = 0x180000000). */
    const uint64_t max_sc_pages = (SHARED_CACHE_END - SHARED_CACHE_BASE) / VPHONE_PAGE_SZ;
    bool is_configure = (x1 >= SHARED_CACHE_BASE && x1 < SHARED_CACHE_END &&
                         x2 > 0ULL && x2 <= max_sc_pages);
    bool is_nest      = (!is_configure &&
                         x2 >= SHARED_CACHE_BASE && x2 < SHARED_CACHE_END &&
                         (x2 & (VPHONE_PAGE_SZ - 1ULL)) == 0ULL);
    if (!is_configure && !is_nest) {
        is_configure = (pop == 9U);
        is_nest      = (pop == 10U);
    }
    vphone_shadow_t *sh = vphone_hv_t_cpu ? vphone_hv_t_cpu->shadow : NULL;
    if (is_nest) {
        if (vphone_hv_valid_dram(x1, VPHONE_PAGE_SZ)) {
            atomic_store_explicit(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(x1)], 1, memory_order_release);
            uint64_t sl2 = vphone_hv_guest_l1_to_l2(x1, x2);
            if (sl2) vphone_shadow_mark_shared_l2(sl2);
            vphone_shadow_bump_shared_l2_gen();
        }
        if (vphone_hv_valid_dram(x0, VPHONE_PAGE_SZ)) {
            atomic_fetch_add_explicit(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(x0)], 1, memory_order_release);
            kick_l1_add(kick_l1s, kick_l1_cnt, kick_bcast, x0);
            vphone_hv_resync_active_roots_for_shootdown(sh, x0, false, tlbi_k, tlbi_va);
        }
    } else if (is_configure) {
        vphone_shadow_bump_shared_l2_gen();
        if (vphone_hv_valid_dram(x0, VPHONE_PAGE_SZ)) {
            atomic_store_explicit(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(x0)], 1, memory_order_release);
            atomic_fetch_add_explicit(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(x0)], 1, memory_order_release);
            kick_l1_add(kick_l1s, kick_l1_cnt, kick_bcast, x0);
            vphone_hv_resync_active_roots_for_shootdown(sh, x0, false, tlbi_k, tlbi_va);
        }
    }
}

static void el0_ec0_resume_ml_sign(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu,
                                   uint64_t tt1, uint64_t st_va, uint64_t next_pc, uint64_t slide,
                                   uint8_t tlbi_k, uint64_t tlbi_va) {
    hv_vcpu_set_reg(vcpu, HV_REG_X0, st_va);
    hv_vcpu_set_reg(vcpu, HV_REG_X1, next_pc);
    hv_vcpu_set_reg(vcpu, HV_REG_X2, rd_va64(tt1, st_va + 0x110) & 0xffffffffULL);
    hv_vcpu_set_reg(vcpu, HV_REG_X3, rd_va64(tt1, st_va + 0xf8));
    hv_vcpu_set_reg(vcpu, HV_REG_X4, rd_va64(tt1, st_va + 0x88));
    hv_vcpu_set_reg(vcpu, HV_REG_X5, rd_va64(tt1, st_va + 0x90));
    hv_vcpu_set_reg(vcpu, HV_REG_LR, vctx->hooks.el0_ec0_ret_va + slide);
    vphone_hv_arm_tlbi_or_jump(vctx, vcpu, tlbi_k, tlbi_va, vctx->hooks.ml_sign_state_va + slide);
}

/* Looked for when a program first needs it: only arm64e.x1 programs do. The kernel's text is one piece of memory. */
static uint32_t saved_q0_off(uint64_t tt1, uint64_t kc_va) {
    uint32_t off = atomic_load_explicit(&vphone_hv_g_saved_q0_off, memory_order_relaxed);
    if (off == 0U) {
        uint64_t pa = vphone_hv_va_to_pa(tt1, kc_va), len = 0ULL;
        while (pa && vphone_hv_valid_dram(pa + len, VPHONE_PAGE_SZ) && vphone_hv_va_to_pa(tt1, kc_va + len) == pa + len) len += VPHONE_PAGE_SZ;
        if (len) off = vphone_fw_find_saved_q0(vphone_hv_gpa_to_host(pa, (size_t)len), (size_t)len);
        if (off == 0U) {
            off = UINT32_MAX;
            fprintf(stderr, "[VMM] WARN: the kernel's saved vector registers were not found; launchd has to emulate GF(2^8)\n");
        }
        atomic_store_explicit(&vphone_hv_g_saved_q0_off, off, memory_order_relaxed);
    }
    return off;
}

/* A program's vector registers are in the state the kernel saved when it trapped, and the kernel loads them from
 * there when it returns. A result written to the vCPU's registers would be lost. */
static bool emulate_saved_gfni(uint64_t tt1, uint64_t st_va, uint64_t kc_va, uint32_t iw) {
    uint32_t off = saved_q0_off(tt1, kc_va);
    uint64_t q0 = st_va + off, d = 0ULL, n = 0ULL;
    if (off == UINT32_MAX || (q0 & 15ULL)) return false; /* aligned, so no register lies across two pages */
    d = vphone_hv_va_to_pa(tt1, q0 + (iw & 31U) * 16ULL);
    n = vphone_hv_va_to_pa(tt1, q0 + ((iw >> 5) & 31U) * 16ULL);
    return vphone_hv_valid_dram(d, 16U) && vphone_hv_valid_dram(n, 16U) &&
           vphone_xlat_emulate_gfni(iw, vphone_hv_gpa_to_host(d, 16U), vphone_hv_gpa_to_host(n, 16U));
}

bool vphone_hv_handle_hvc(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint32_t imm, uint64_t pc) {
    vphone_hv_gxf_state_t *gxf = &vphone_hv_t_cpu->gxf;
    vphone_hv_t_cpu->hvc_cnt++;
    if (imm >= 0x4500U && imm < 0x4520U) { vphone_hv_t_cpu->ttbr0_rd_cnt++; vphone_hv_set_gpr(imm & 0x1fU, gxf->guest_ttbr0_el1); }
    else if (imm >= 0x4520U && imm < 0x4540U) {
        vphone_hv_t_cpu->ttbr0_wr_cnt++;
        uint64_t v = vphone_hv_get_gpr(imm & 0x1fU), prev = gxf->active_shadow_guest_l1, root = v & 0x0000ffffffffc000ULL, asid = v & 0xffff000000000000ULL, sct = 0;
        gxf->guest_ttbr0_el1 = v;
        vphone_hv_sync_fast_vcpu_state(vphone_hv_t_cpu->cpu_id, gxf);
        if (vphone_hv_scxt1_backs_ttbr0()) {
            if (__builtin_available(macOS 15.2, *)) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCXTNUM_EL1, v);
        }
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &sct);
        uint8_t tlbi_k = TLBI_NONE; uint64_t tlbi_va = 0;
        if ((sct & 1ULL) && vphone_hv_t_cpu->genter_cnt > 0 && vphone_hv_valid_dram(root, VPHONE_PAGE_SZ) && !(asid == 0 && root < vctx->top_of_k)) {
            record_milestone_once(&vphone_hv_g_t_launchd);
            atomic_store_explicit(&vphone_hv_g_ap_active_l1[vphone_hv_t_cpu->cpu_id], root, memory_order_seq_cst);
            uint32_t eidx = vphone_hv_epoch_idx(root);
            uint64_t ep = atomic_load_explicit(&vphone_hv_g_root_epoch[eidx], memory_order_acquire),
                     nfseq = atomic_load_explicit(&vphone_hv_g_nested_full_seq, memory_order_acquire),
                     r_done = atomic_load_explicit(&vphone_hv_g_root_va_done[eidx], memory_order_acquire),
                     s_done = atomic_load_explicit(&vphone_hv_g_shared_va_done, memory_order_acquire),
                     vseq = atomic_load_explicit(&vphone_hv_g_va_seq, memory_order_acquire),
                     r_pending = atomic_load_explicit(&vphone_hv_g_root_va_pending[eidx], memory_order_acquire),
                     s_pending = atomic_load_explicit(&vphone_hv_g_shared_va_pending, memory_order_acquire),
                     sr = gxf->active_shadow_root_pa,
                     prev_sr = sr;
            uint64_t sprr0 = gxf->normal_sprr_perm_el0, sprr1 = gxf->normal_sprr_perm_el1;
            bool sprr_eff_same = (vphone_hv_t_cpu->last_sprr0 == sprr0 && vphone_hv_t_cpu->last_sprr1 == sprr1) ||
                                 (vphone_shadow_eff_perm_key(vphone_hv_t_cpu->last_sprr0, vphone_hv_t_cpu->last_sprr1) ==
                                  vphone_shadow_eff_perm_key(sprr0, sprr1));
            if (sprr_eff_same) {
                vphone_hv_t_cpu->last_sprr0 = sprr0;
                vphone_hv_t_cpu->last_sprr1 = sprr1;
            }
            if (root == prev && ep == vphone_hv_t_cpu->last_root_epoch && nfseq == vphone_hv_t_cpu->last_nested_full_seq &&
                sprr_eff_same) {
                if (vseq != vphone_hv_t_cpu->last_va_seq) {
                    if (r_done == r_pending && r_done == vphone_hv_t_cpu->last_root_va_seq &&
                        s_done == s_pending && s_done == vphone_hv_t_cpu->last_shared_va_seq) {
                        vphone_hv_t_cpu->last_va_seq = vseq;
                        vphone_hv_root_cache_ent_t *rc = trap_root_cache_lookup(vphone_hv_t_cpu, root, sprr0, sprr1);
                        if (rc) rc->va_seq = vseq;
                    } else if (vphone_hv_drain_va_ring_for_root(vphone_hv_t_cpu, root, vphone_hv_t_cpu->last_va_seq, vseq, &tlbi_k, &tlbi_va)) {
                        vphone_hv_t_cpu->last_va_seq = vseq;
                        if (r_done == r_pending) vphone_hv_t_cpu->last_root_va_seq = r_done;
                        if (s_done == s_pending) vphone_hv_t_cpu->last_shared_va_seq = s_done;
                        vphone_hv_root_cache_ent_t *rc = trap_root_cache_lookup(vphone_hv_t_cpu, root, sprr0, sprr1);
                        if (rc) {
                            rc->va_seq = vseq;
                            if (r_done == r_pending) rc->root_va_seq = r_done;
                            if (s_done == s_pending) rc->shared_va_seq = s_done;
                        }
                    } else {
                        bool ft = false; sr = vphone_hv_sync_cpu_shadow_full(vphone_hv_t_cpu, root, &ft);
                        if (ft) vphone_hv_tlbi_merge(&tlbi_k, &tlbi_va, (vphone_hv_g_smp_cpus > 1U) ? TLBI_ALL_IS : TLBI_ALL, 0);
                        else if (sr != prev_sr) vphone_hv_tlbi_merge(&tlbi_k, &tlbi_va, (sr && asid) ? TLBI_ASID : TLBI_ALL, 0);
                    }
                }
            } else {
                vphone_hv_root_cache_ent_t *rc = trap_root_cache_lookup(vphone_hv_t_cpu, root, sprr0, sprr1);
                bool hit = false;
                if (rc && rc->shadow_root &&
                    rc->arena_gen == vphone_shadow_arena_gen(vphone_hv_t_cpu->shadow) &&
                    rc->root_epoch == ep && rc->nested_full_seq == nfseq) {
                    bool va_ok = false;
                    if (rc->va_seq == vseq ||
                        (r_done == r_pending && r_done == rc->root_va_seq &&
                         s_done == s_pending && s_done == rc->shared_va_seq)) {
                        rc->va_seq = vseq;
                        va_ok = true;
                    } else if (vphone_hv_drain_va_ring_for_root(vphone_hv_t_cpu, root, rc->va_seq, vseq, &tlbi_k, &tlbi_va)) {
                        rc->va_seq = vseq;
                        if (r_done == r_pending) rc->root_va_seq = r_done;
                        if (s_done == s_pending) rc->shared_va_seq = s_done;
                        va_ok = true;
                    }
                    if (va_ok) hit = true;
                }
                if (hit) {
                    if (vphone_hv_t_cpu->last_sprr0 != sprr0 || vphone_hv_t_cpu->last_sprr1 != sprr1)
                        vphone_hv_t_cpu->sprr_gen++;
                    vphone_hv_t_cpu->last_sprr0 = sprr0;
                    vphone_hv_t_cpu->last_sprr1 = sprr1;
                    rc->sprr_gen = vphone_hv_t_cpu->sprr_gen;
                    sr = rc->shadow_root;
                    gxf->active_shadow_guest_l1 = root; gxf->active_shadow_root_pa = sr;
                    vphone_hv_t_cpu->last_root_epoch = ep; vphone_hv_t_cpu->last_nested_full_seq = nfseq;
                    vphone_hv_t_cpu->last_va_seq = vseq; vphone_hv_t_cpu->last_root_va_seq = rc->root_va_seq; vphone_hv_t_cpu->last_shared_va_seq = rc->shared_va_seq;
                    if (root == prev && sr != prev_sr)
                        vphone_hv_tlbi_merge(&tlbi_k, &tlbi_va, asid ? TLBI_ASID : TLBI_ALL, 0);
                } else {
                    bool ft = false; sr = vphone_hv_sync_cpu_shadow_full(vphone_hv_t_cpu, root, &ft);
                    if (ft) vphone_hv_tlbi_merge(&tlbi_k, &tlbi_va, (vphone_hv_g_smp_cpus > 1U) ? TLBI_ALL_IS : TLBI_ALL, 0);
                    else if (root == prev && sr != prev_sr)
                        vphone_hv_tlbi_merge(&tlbi_k, &tlbi_va, (sr && asid) ? TLBI_ASID : TLBI_ALL, 0);
                }
            }
            if (!sr) atomic_store_explicit(&vphone_hv_g_ap_active_l1[vphone_hv_t_cpu->cpu_id], 0, memory_order_seq_cst);
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_TTBR0_EL1, sr ? (asid | sr) : v);
            vphone_hv_check_asid_tlb_on_load(vphone_hv_t_cpu, v, sr, &tlbi_k, &tlbi_va);
            vphone_hv_update_dbgbvr0(vcpu, gxf);
            if (asid == 0 && (sr != prev_sr || (!sr && prev))) vphone_hv_tlbi_merge(&tlbi_k, &tlbi_va, TLBI_ALL, 0);
        } else {
            gxf->active_shadow_guest_l1 = 0; gxf->active_shadow_root_pa = 0;
            atomic_store_explicit(&vphone_hv_g_ap_active_l1[vphone_hv_t_cpu->cpu_id], 0, memory_order_seq_cst);
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_TTBR0_EL1, v);
            vphone_hv_check_asid_tlb_on_load(vphone_hv_t_cpu, v, 0ULL, &tlbi_k, &tlbi_va);
            vphone_hv_update_dbgbvr0(vcpu, gxf);
            if (asid == 0 && prev) vphone_hv_tlbi_merge(&tlbi_k, &tlbi_va, TLBI_ALL, 0);
        }
        if (vphone_hv_g_has_scxtnum0) { sync_hw_sprr0(vcpu, gxf); vphone_hv_sync_fast_vcpu_state(vphone_hv_t_cpu->cpu_id, gxf); }
        if (tlbi_k != TLBI_NONE) vphone_hv_arm_tlbi_or_jump(vctx, vcpu, tlbi_k, tlbi_va, pc);
    } else if (imm >= 0x4540U && imm < 0x4560U) {
        vphone_hv_t_cpu->sctlr_wr_cnt++;
        uint64_t raw = vphone_hv_get_gpr(imm & 0x1fU), nv = raw | (1ULL << 23), cv = 0;
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &cv);
        if (((cv & 0xc8002000ULL) == 0xc8002000ULL || gxf->hw_pac_off) && (nv & 1ULL)) {
            int np = ((raw & 0xc8002000ULL) == 0);
            if (np != gxf->want_el0_nopac) {
                gxf->want_el0_nopac = np;
                vphone_hv_update_dbgbvr0(vcpu, gxf);
            }
            nv |= 0xc8002000ULL; gxf->hw_pac_off = 0;
        }
        if (vphone_hv_g_has_scxtnum0) { gxf->sctlr_tscxt = raw & SCTLR_TSCXT; nv &= ~SCTLR_TSCXT; }
        vphone_hv_sync_fast_vcpu_state(vphone_hv_t_cpu->cpu_id, gxf);
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, nv);
        uint64_t cp = 0; hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &cp); if (cp & (1ULL << 22)) hv_vcpu_set_reg(vcpu, HV_REG_CPSR, cp & ~(1ULL << 22));
    } else if (imm >= 0x4560U && imm < 0x4580U) {
        vphone_hv_t_cpu->sctlr_rd_cnt++;
        uint64_t cv = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &cv);
        if (gxf->want_el0_nopac) cv &= ~0xc8002000ULL;
        if (vphone_hv_g_has_scxtnum0) cv = (cv & ~SCTLR_TSCXT) | gxf->sctlr_tscxt;
        vphone_hv_set_gpr(imm & 0x1fU, cv);
    } else if (imm == 0x5057U) {
        vphone_hv_t_cpu->tlbi_stub_cnt++;
        atomic_fetch_add(&vphone_hv_g_tlbi_cnt, 1);
        if (gxf->pending_tlbi_restore_x0) { hv_vcpu_set_reg(vcpu, HV_REG_X0, gxf->pending_tlbi_x0); gxf->pending_tlbi_restore_x0 = false; }
        hv_vcpu_set_reg(vcpu, HV_REG_CPSR, gxf->pending_tlbi_cpsr);
        uint64_t ret_pc = gxf->pending_tlbi_ret_pc; gxf->pending_tlbi_ret_pc = 0;
        gxf->pending_tlbi_stub = false;
        if (gxf->deferred_tlbi != TLBI_NONE) {
            /* Asked for while the stub was running. */
            uint8_t dk = gxf->deferred_tlbi; uint64_t dva = gxf->deferred_tlbi_va;
            gxf->deferred_tlbi = TLBI_NONE; gxf->deferred_tlbi_va = 0;
            vphone_hv_update_dbgbvr0(vcpu, gxf);
            vphone_hv_arm_tlbi_or_jump(vctx, vcpu, dk, dva, ret_pc);
        } else {
            vphone_hv_tlbi_settle(vphone_hv_t_cpu->cpu_id);
            hv_vcpu_set_reg(vcpu, HV_REG_PC, ret_pc);
        }
    } else if (imm >= 0x4740U && imm < 0x4760U) {
        vphone_hv_t_cpu->genter_cnt++; uint32_t gimm = imm - 0x4740U;
        uint64_t x16 = !gimm ? vphone_hv_get_gpr(16) : 0ULL;
        vphone_hv_count_genter(&vphone_hv_t_cpu->calls, gimm, x16);
        bool is_resume = (gimm == 1U) || (!gimm && is_sptm_resume_x16(x16));
        uint64_t tid = 0ULL, x0 = 0ULL, x1 = 0ULL, x2 = 0ULL;
        if (is_resume) {
            if (preempted_pt_any_active()) hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TPIDR_EL1, &tid);
        } else if (!gimm && (x16 >> 16) == 0ULL && vphone_hv_is_pt_modifying_sptm_op((uint32_t)(x16 & 0xffffU))) {
            x0 = vphone_hv_get_gpr(0); x1 = vphone_hv_get_gpr(1); x2 = vphone_hv_get_gpr(2);
            vphone_hv_t_cpu->pending_x3 = vphone_hv_get_gpr(3);
        }
        vphone_hv_sptm_on_genter(vphone_hv_t_cpu, gimm, pc, tid, x16, x0, x1, x2);
        uint64_t cp = 0; hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &cp);
        uint64_t aspsr = get_aspsr_gl1(vcpu, gxf);
        gxf->guarded = 1; gxf->in_gl0 = 0;
        set_elr_gl1(vcpu, gxf, pc);
        set_spsr_gl1(vcpu, gxf, cp);
        const uint64_t aspsr_in = (aspsr | 1ULL) & 0xffffffffULL;
        /* Where AFSR1_EL1 has it, it is not in the register outside GXF. Elsewhere it was just read from there. */
        if (vphone_hv_afsr1_backs_aspsr() || aspsr_in != aspsr) set_aspsr_gl1(vcpu, gxf, aspsr_in);
        else gxf->s3_shadow[6][10][4] = aspsr_in;
        if (!vphone_hv_afsr1_backs_aspsr())
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AFSR1_EL1, 1ULL);
        set_esr_gl1(vcpu, gxf, (0x16ULL << 26) | gimm);
        gxf->hw_pac_off = 0;
        hv_vcpu_set_reg(vcpu, HV_REG_CPSR, 0x3c5); swap_el1_ctx(vcpu, gxf, true);
        sync_hw_sprr1(vcpu, gxf, false);
        sync_hw_sprr0(vcpu, gxf);
        vphone_hv_sync_fast_vcpu_state(vphone_hv_t_cpu->cpu_id, gxf);
        atomic_store_explicit(&vphone_hv_g_ap_in_gxf[vphone_hv_t_cpu->cpu_id], 1, memory_order_release);
        vphone_hv_update_dbgbvr0(vcpu, gxf); hv_vcpu_set_reg(vcpu, HV_REG_PC, gxf->s3_shadow[6][8][1]);
    } else if (imm == 0x4760U) {
        vphone_hv_t_cpu->gexit_cnt++;
        if (vphone_hv_afsr1_backs_aspsr()) gxf->s3_shadow[6][10][4] = get_aspsr_gl1(vcpu, gxf);
        swap_el1_ctx(vcpu, gxf, false); gxf->guarded = 0; gxf->in_gl0 = 0;
        vphone_hv_update_dbgbvr0(vcpu, gxf);
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_AFSR1_EL1, 0ULL);
        gxf->sprr_perm_el0 = gxf->normal_sprr_perm_el0; gxf->sprr_perm_el1 = gxf->normal_sprr_perm_el1;
        sync_hw_sprr1(vcpu, gxf, true);
        sync_hw_sprr0(vcpu, gxf);
        vphone_hv_sync_fast_vcpu_state(vphone_hv_t_cpu->cpu_id, gxf);
        uint64_t spsr_gl1 = get_spsr_gl1(vcpu, gxf), sct = 0, al1 = gxf->active_shadow_guest_l1;
        uint64_t rcp = spsr_gl1 & 0xffffffffULL & ~(1ULL << 22);
        hv_vcpu_set_reg(vcpu, HV_REG_CPSR, rcp); hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &sct);
        if (sct & (1ULL << 57)) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, sct & ~(1ULL << 57));
        uint8_t tlbi_k = TLBI_NONE; uint64_t tlbi_va = 0;
        uint64_t kick_l1s[16]; uint32_t kick_l1_cnt = 0; bool kick_bcast = false;
        uint64_t elr_gl1 = get_elr_gl1(vcpu, gxf);
        uint32_t cur_pop = vphone_hv_t_cpu->pending_op;
        uint64_t tid = 0ULL;
        if (cur_pop == 0xffU ||
            (vphone_hv_is_pt_modifying_sptm_op(cur_pop) && gxf->genter_imm == 0U && elr_gl1 != gxf->genter_ret_pc)) {
            hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TPIDR_EL1, &tid);
        }
        uint32_t pop = vphone_hv_sptm_on_gexit(vphone_hv_t_cpu, tid, elr_gl1);
        pop = vphone_hv_sptm_take_replay(vphone_hv_t_cpu, pop);
        if (pop == 2U && vphone_hv_t_cpu->pending_x16 == 2ULL) {
            uint64_t x0 = vphone_hv_t_cpu->pending_x0, x1 = vphone_hv_t_cpu->pending_x1;
            if (x1 < 0x0001000000000000ULL && vphone_hv_valid_dram(x0, VPHONE_PAGE_SZ)) {
                uint64_t kl1 = 0;
                vphone_hv_publish_user_range(x0, x1, 1U, al1, &kl1, &kick_bcast, &tlbi_k, &tlbi_va);
                kick_l1_add(kick_l1s, &kick_l1_cnt, &kick_bcast, kl1);
            }
        } else if ((pop == 5U || pop == 7U) && vphone_hv_t_cpu->pending_x16 == pop) {
            uint64_t x0 = vphone_hv_t_cpu->pending_x0, x1 = vphone_hv_t_cpu->pending_x1, x2 = vphone_hv_t_cpu->pending_x2;
            if (x1 < 0x0001000000000000ULL && vphone_hv_valid_dram(x0, VPHONE_PAGE_SZ)) {
                if (x2 >= 1ULL && x2 <= 8192ULL) {
                    uint64_t kl1 = 0;
                    vphone_hv_publish_user_range(x0, x1, (uint32_t)x2, al1, &kl1, &kick_bcast, &tlbi_k, &tlbi_va);
                    kick_l1_add(kick_l1s, &kick_l1_cnt, &kick_bcast, kl1);
                } else {
                    bool is_nested = atomic_load_explicit(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(x0)], memory_order_acquire) != 0;
                    if (!is_nested) {
                        const uint64_t max_user_va = (0x800ULL << 36) - 1ULL;
                        uint64_t end_va = max_user_va;
                        if (x2 >= 1ULL && x2 <= (max_user_va >> 14)) {
                            uint64_t span_bytes = (x2 - 1ULL) * VPHONE_PAGE_SZ;
                            end_va = (span_bytes > max_user_va - x1) ? max_user_va : (x1 + span_bytes);
                        } else if (x2 == 0ULL) {
                            end_va = x1;
                        }
                        if (x1 > max_user_va) {
                            is_nested = true;
                        } else {
                            for (uint64_t s1 = (x1 >> 36) & 0x7ffULL, e1 = (end_va >> 36) & 0x7ffULL; s1 <= e1; s1++) {
                                uint64_t probe_va = s1 << 36;
                                uint64_t l2_pa = vphone_hv_guest_l1_to_l2(x0, probe_va);
                                uint64_t owner = l2_pa ? vphone_shadow_get_l2_owner(l2_pa) : 0;
                                if ((owner != 0 && owner != x0) || (al1 && x0 != al1 && l2_pa && vphone_hv_guest_l1_to_l2(al1, probe_va) == l2_pa)) {
                                    is_nested = true;
                                    break;
                                }
                            }
                        }
                    }
                    if (is_nested) {
                        sptm_full_nested_resync(x0, &kick_bcast, &tlbi_k, &tlbi_va);
                    } else {
                        vphone_shadow_bump_l3_dirty_gen();
                        atomic_fetch_add_explicit(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(x0)], 1, memory_order_release);
                        kick_l1_add(kick_l1s, &kick_l1_cnt, &kick_bcast, x0);
                        vphone_hv_resync_active_roots_for_shootdown(vphone_hv_t_cpu->shadow, x0, false, &tlbi_k, &tlbi_va);
                    }
                }
            }
        } else if ((pop == 6U || pop == 8U) && vphone_hv_t_cpu->pending_x16 == pop) {
            /* Each sptm_disjoint_op_t element is 24 bytes: root_pt_paddr@+0, vaddr@+8, pte_template@+16. */
            uint64_t x1 = vphone_hv_t_cpu->pending_x1, x2 = vphone_hv_t_cpu->pending_x2;
            if (x2 >= 1ULL && x2 <= 4096ULL && vphone_hv_valid_dram(x1, (size_t)(x2 * 24ULL))) {
                const uint8_t *base = vphone_hv_g_ram + (x1 - vphone_hv_g_dram_base);
                for (uint64_t i = 0; i < x2; i++) {
                    uint64_t r = 0, va = 0;
                    memcpy(&r, base + i * 24ULL, sizeof(r));
                    memcpy(&va, base + i * 24ULL + 8ULL, sizeof(va));
                    if (va && va < 0x0001000000000000ULL && vphone_hv_valid_dram(r, VPHONE_PAGE_SZ)) {
                        uint64_t kl1 = 0;
                        vphone_hv_publish_user_range(r, va, 1U, al1, &kl1, &kick_bcast, &tlbi_k, &tlbi_va);
                        kick_l1_add(kick_l1s, &kick_l1_cnt, &kick_bcast, kl1);
                    }
                }
            } else if (x2 >= 1ULL) {
                sptm_full_nested_resync(al1, &kick_bcast, &tlbi_k, &tlbi_va);
            } else if (al1) {
                vphone_shadow_bump_l3_dirty_gen();
                vphone_shadow_bump_shared_l2_gen();
                atomic_fetch_add_explicit(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(al1)], 1, memory_order_release);
                kick_l1_add(kick_l1s, &kick_l1_cnt, &kick_bcast, al1);
                vphone_hv_resync_active_roots_for_shootdown(vphone_hv_t_cpu->shadow, al1, false, &tlbi_k, &tlbi_va);
            }
        } else if (pop == 21U && vphone_hv_t_cpu->pending_x16 == 21ULL) {
            /* SPTM_FUNCTIONID_UPDATE_DISJOINT_MULTIPAGE: 24-byte stream of per_paddr_header
             * (paddr@+0, papt_pte@+8, uint32_t num_mappings@+16, uint32_t options@+20)
             * each followed by num_mappings 24-byte sptm_disjoint_op_t entries. */
            uint64_t x0 = vphone_hv_t_cpu->pending_x0, x1 = vphone_hv_t_cpu->pending_x1;
            bool ok = false;
            if (x1 >= 1ULL && x1 <= 4096ULL && vphone_hv_valid_dram(x0, (size_t)(x1 * 24ULL))) {
                const uint8_t *base = vphone_hv_g_ram + (x0 - vphone_hv_g_dram_base);
                uint64_t idx = 0;
                ok = true;
                while (idx < x1) {
                    uint32_t nm = 0;
                    memcpy(&nm, base + idx * 24ULL + 16ULL, sizeof(nm));
                    if (idx + 1ULL + (uint64_t)nm > x1) { ok = false; break; }
                    idx++;
                    for (uint32_t j = 0; j < nm; j++, idx++) {
                        uint64_t r = 0, va = 0;
                        memcpy(&r, base + idx * 24ULL, sizeof(r));
                        memcpy(&va, base + idx * 24ULL + 8ULL, sizeof(va));
                        if (va && va < 0x0001000000000000ULL && vphone_hv_valid_dram(r, VPHONE_PAGE_SZ)) {
                            uint64_t kl1 = 0;
                            vphone_hv_publish_user_range(r, va, 1U, al1, &kl1, &kick_bcast, &tlbi_k, &tlbi_va);
                            kick_l1_add(kick_l1s, &kick_l1_cnt, &kick_bcast, kl1);
                        }
                    }
                }
            }
            if (!ok && x1 >= 1ULL) {
                sptm_full_nested_resync(al1, &kick_bcast, &tlbi_k, &tlbi_va);
            }
        } else if (pop == 39U && vphone_hv_t_cpu->pending_x16 == 39ULL) {
            /* SPTM_FUNCTIONID_SET_SHARED_REGION(pmap_ttep, shared_region_ttep) */
            uint64_t x0 = vphone_hv_t_cpu->pending_x0, x1 = vphone_hv_t_cpu->pending_x1;
            if (vphone_hv_valid_dram(x1, VPHONE_PAGE_SZ)) {
                atomic_store_explicit(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(x1)], 1, memory_order_release);
                vphone_shadow_bump_shared_l2_gen();
            }
            if (vphone_hv_valid_dram(x0, VPHONE_PAGE_SZ)) {
                atomic_fetch_add_explicit(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(x0)], 1, memory_order_release);
                kick_l1_add(kick_l1s, &kick_l1_cnt, &kick_bcast, x0);
                vphone_hv_resync_active_roots_for_shootdown(vphone_hv_t_cpu->shadow, x0, false, &tlbi_k, &tlbi_va);
            }
        } else if ((pop == 9U || pop == 10U) && vphone_hv_t_cpu->pending_x16 == pop) {
            vphone_hv_sptm_handle_shared_or_nest_op(
                pop, vphone_hv_t_cpu->pending_x0, vphone_hv_t_cpu->pending_x1, vphone_hv_t_cpu->pending_x2,
                kick_l1s, &kick_l1_cnt, &kick_bcast, &tlbi_k, &tlbi_va);
        } else if (pop == 1U && vphone_hv_t_cpu->pending_x16 == 1ULL) {
            /* SPTM_FUNCTIONID_RETYPE: recycle freed shadow pages and invalidate cached L1/L2/L3 state. */
            uint64_t x0 = vphone_hv_t_cpu->pending_x0;
            if ((x0 & (VPHONE_PAGE_SZ - 1ULL)) == 0ULL && vphone_hv_valid_dram(x0, VPHONE_PAGE_SZ)) {
                atomic_thread_fence(memory_order_seq_cst);
                bool was_root = vphone_shadow_is_known_root(x0);
                uint64_t l2_own = vphone_shadow_get_l2_owner(x0), inv_owner = 0ULL;
                uint32_t inv = vphone_hv_t_cpu->shadow ? vphone_shadow_invalidate_pa(vphone_hv_t_cpu->shadow, x0, &inv_owner) : 0U;
                vphone_shadow_clear_l2_owner(x0);
                if (was_root || (inv & VPHONE_SHADOW_INV_L1) != 0U) {
                    uint32_t set = (uint32_t)((x0 >> 14) & (ROOT_CACHE_SETS - 1U));
                    for (uint32_t w = 0; w < ROOT_CACHE_WAYS; w++) {
                        if (vphone_hv_t_cpu->root_cache[set][w].guest_l1 == x0)
                            memset(&vphone_hv_t_cpu->root_cache[set][w], 0, sizeof(vphone_hv_root_cache_ent_t));
                    }
                    atomic_fetch_add_explicit(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(x0)], 1, memory_order_release);
                    kick_l1_add(kick_l1s, &kick_l1_cnt, &kick_bcast, x0);
                }
                if (l2_own != 0ULL && l2_own != 1ULL) {
                    atomic_fetch_add_explicit(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(l2_own)], 1, memory_order_release);
                    kick_l1_add(kick_l1s, &kick_l1_cnt, &kick_bcast, l2_own);
                }
                if (inv_owner != 0ULL && inv_owner != l2_own) {
                    atomic_fetch_add_explicit(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(inv_owner)], 1, memory_order_release);
                    kick_l1_add(kick_l1s, &kick_l1_cnt, &kick_bcast, inv_owner);
                }
                if (l2_own == 1ULL || (inv & VPHONE_SHADOW_INV_SHARED) != 0U) {
                    if ((inv & VPHONE_SHADOW_INV_SHARED) == 0U) vphone_shadow_bump_shared_l2_gen();
                    atomic_fetch_add_explicit(&vphone_hv_g_nested_full_seq, 1ULL, memory_order_release);
                    kick_bcast = true;
                }
                if (inv != 0U || was_root || l2_own != 0ULL) {
                    vphone_hv_tlbi_merge(&tlbi_k, &tlbi_va, TLBI_ALL_IS, 0);
                }
            }
        } else if (pop == 12U && vphone_hv_t_cpu->pending_x16 == 12ULL) {
            uint64_t x0 = vphone_hv_t_cpu->pending_x0;
            vphone_shadow_bump_l3_dirty_gen();
            vphone_shadow_bump_shared_l2_gen();
            if (vphone_hv_valid_dram(x0, VPHONE_PAGE_SZ)) {
                atomic_fetch_add_explicit(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(x0)], 1, memory_order_release);
                kick_l1_add(kick_l1s, &kick_l1_cnt, &kick_bcast, x0);
                vphone_hv_resync_active_roots_for_shootdown(vphone_hv_t_cpu->shadow, x0, false, &tlbi_k, &tlbi_va);
            }
        } else if ((pop == 3U || pop == 4U || pop == 43U || pop == 44U) && vphone_hv_t_cpu->pending_x16 == pop) {
            uint64_t x0 = vphone_hv_t_cpu->pending_x0, x1 = vphone_hv_t_cpu->pending_x1;
            bool leaf_bulk = (pop == 43U || pop == 44U);
            uint64_t sync_va = leaf_bulk ? (x1 & ~((2048ULL * VPHONE_PAGE_SZ) - 1ULL)) : x1;
            uint32_t sync_np = leaf_bulk ? 2048U : 1U;
            if (sync_va < 0x0001000000000000ULL && vphone_hv_valid_dram(x0, VPHONE_PAGE_SZ)) {
                uint64_t kl1 = 0;
                vphone_hv_publish_user_range(x0, sync_va, sync_np | VPHONE_VA_RING_TABLE_OP, al1, &kl1, &kick_bcast, &tlbi_k, &tlbi_va);
                kick_l1_add(kick_l1s, &kick_l1_cnt, &kick_bcast, kl1);
            }
        } else if (pop == 11U && vphone_hv_t_cpu->pending_x16 == 11ULL && vphone_hv_unnest_is_ranged(vphone_hv_t_cpu)) {
            vphone_hv_sptm_publish_unnest(vphone_hv_t_cpu, al1, kick_l1s, &kick_l1_cnt, &kick_bcast, &tlbi_k, &tlbi_va);
        } else if ((pop == 11U || pop == 14U || pop == 15U) && vphone_hv_t_cpu->pending_x16 == pop) {
            uint64_t x0 = vphone_hv_t_cpu->pending_x0;
            vphone_shadow_bump_l3_dirty_gen();
            vphone_shadow_bump_shared_l2_gen();
            if (vphone_hv_valid_dram(x0, VPHONE_PAGE_SZ)) {
                bool is_nested = atomic_load_explicit(&vphone_hv_g_is_nested_pmap[vphone_hv_epoch_idx(x0)], memory_order_acquire) != 0;
                if (is_nested) {
                    atomic_fetch_add_explicit(&vphone_hv_g_nested_full_seq, 1, memory_order_release);
                    kick_bcast = true;
                } else {
                    atomic_fetch_add_explicit(&vphone_hv_g_root_epoch[vphone_hv_epoch_idx(x0)], 1, memory_order_release);
                    kick_l1_add(kick_l1s, &kick_l1_cnt, &kick_bcast, x0);
                }
                vphone_hv_resync_active_roots_for_shootdown(vphone_hv_t_cpu->shadow, x0, is_nested, &tlbi_k, &tlbi_va);
            }
        } else if (pop == 0xfeU) {
            for (uint32_t k = 0U; k < t_disj_replay_cnt; k++) {
                uint64_t r = t_disj_replay_r[k], va = t_disj_replay_va[k];
                if (va && va < 0x0001000000000000ULL && vphone_hv_valid_dram(r, VPHONE_PAGE_SZ)) {
                    uint64_t kl1 = 0;
                    vphone_hv_publish_user_range(r, va, 1U, al1, &kl1, &kick_bcast, &tlbi_k, &tlbi_va);
                    kick_l1_add(kick_l1s, &kick_l1_cnt, &kick_bcast, kl1);
                }
            }
            t_disj_replay_cnt = 0U;
        } else if (pop != 0U) {
            sptm_full_nested_resync(al1, &kick_bcast, &tlbi_k, &tlbi_va);
        }
        /* Clear in_gxf with seq_cst BEFORE incremental sync so concurrent writers either see us
         * in GXF (and we observe their publish below) or see us out of GXF and kick us. */
        atomic_store_explicit(&vphone_hv_g_ap_in_gxf[vphone_hv_t_cpu->cpu_id], 0, memory_order_seq_cst);
        if (al1) vphone_hv_sync_cpu_shadow_incremental(vphone_hv_t_cpu, al1, &tlbi_k, &tlbi_va);
        if (kick_l1_cnt || kick_bcast)
            vphone_hv_kick_peer_cpus_for_l1s(vphone_hv_t_cpu->cpu_id, kick_l1s, kick_l1_cnt, kick_bcast);
        vphone_hv_tlbi_merge_owed_by_peers(vphone_hv_t_cpu->cpu_id, &tlbi_k, &tlbi_va);
        vphone_hv_tlbi_merge(&tlbi_k, &tlbi_va, gxf->deferred_tlbi, gxf->deferred_tlbi_va);
        gxf->deferred_tlbi = TLBI_NONE; gxf->deferred_tlbi_va = 0;
        vphone_hv_update_dbgbvr0(vcpu, gxf);
        vphone_hv_arm_tlbi_or_jump(vctx, vcpu, tlbi_k, tlbi_va, elr_gl1);
    } else if (imm == 0x4761U) {
        vphone_hv_t_cpu->eret_cnt++;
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
                vphone_hv_update_dbgbvr0(vcpu, gxf);
                vphone_hv_arm_tlbi_or_jump(vctx, vcpu, dk, dva, pc - 4ULL);
                if (gxf->deferred_tlbi == TLBI_NONE) return true;
            }
            uint64_t e1 = 0, s1 = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_ELR_EL1, &e1); hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SPSR_EL1, &s1);
            if ((s1 & 0xfULL) == 0 && gxf->want_el0_nopac && vctx->nopac_vbar_va) {
                uint64_t sct = 0, vb = 0, tt1 = 0;
                hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &sct);
                hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_VBAR_EL1, &vb);
                hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR1_EL1, &tt1);
                uint32_t cid = vphone_hv_t_cpu->cpu_id;
                nopac_vcpu_state_t *nc = (cid < VPHONE_MAX_AP_CPUS) ? &g_nopac_vcpu[cid] : NULL;
                uint64_t resolved_pa = 0ULL;
                if (sct & 1ULL) {
                    if (nc && nc->cached_nopac_valid &&
                        nc->cached_tt1 == tt1 &&
                        nc->cached_nopac_va == vctx->nopac_vbar_va) {
                        resolved_pa = nc->cached_nopac_pa;
                    } else {
                        resolved_pa = vphone_hv_va_to_pa(tt1, vctx->nopac_vbar_va);
                        if (nc && resolved_pa == vctx->nopac_vbar_pa) {
                            nc->cached_tt1 = tt1;
                            nc->cached_nopac_va = vctx->nopac_vbar_va;
                            nc->cached_nopac_pa = resolved_pa;
                            nc->cached_nopac_valid = true;
                        }
                    }
                }
                if ((sct & 1ULL) && resolved_pa == vctx->nopac_vbar_pa) {
                    if (vb != vctx->nopac_vbar_va) gxf->normal_vbar_el1 = vb;
                    if (nc && !gxf->hw_pac_off) {
                        nc->saved_pac_bits = sct & 0xc8002000ULL;
                        nc->has_saved_pac_bits = true;
                    }
                    if (!atomic_load_explicit(&vphone_hv_g_fast_nopac_armed, memory_order_acquire) && gxf->normal_vbar_el1) {
                        uint64_t pbits = (nc && nc->has_saved_pac_bits) ? nc->saved_pac_bits : (sct & 0xc8002000ULL);
                        vphone_hv_try_arm_fast_nopac(vctx, tt1, gxf->normal_vbar_el1, pbits);
                    }
                    if (atomic_load_explicit(&vphone_hv_g_fast_nopac_armed, memory_order_acquire))
                        vphone_hv_update_dbgbvr0(vcpu, gxf);
                    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_VBAR_EL1, vctx->nopac_vbar_va);
                    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, sct & ~0xc8002000ULL);
                    gxf->hw_pac_off = atomic_load_explicit(&vphone_hv_g_fast_nopac_armed, memory_order_acquire) ? 0 : 1;
                }
            }
            hv_vcpu_set_reg(vcpu, HV_REG_CPSR, s1); hv_vcpu_set_reg(vcpu, HV_REG_PC, e1);
        }
    } else if (imm >= 0x5060U && imm < 0x5070U) {
        vphone_hv_t_cpu->nopac_cnt++;
        uint32_t slot = imm - 0x5060U;
        uint32_t cid = vphone_hv_t_cpu->cpu_id;
        nopac_vcpu_state_t *nc = (cid < VPHONE_MAX_AP_CPUS) ? &g_nopac_vcpu[cid] : NULL;
        uint64_t pac_bits = (nc && nc->has_saved_pac_bits) ? nc->saved_pac_bits : 0xc8002000ULL;
        uint64_t sct = 0; hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, &sct);
        hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, (sct & ~0xc8002000ULL) | pac_bits);
        uint64_t nvbar = gxf->normal_vbar_el1 ? gxf->normal_vbar_el1
            : atomic_load_explicit(&vphone_hv_g_fast_nopac_normal_vbar, memory_order_acquire);
        if (nvbar) hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_VBAR_EL1, nvbar);
        gxf->hw_pac_off = 0;
        hv_vcpu_set_reg(vcpu, HV_REG_PC, nvbar + (uint64_t)slot * 0x80ULL);
    } else if (imm >= 0x8000U) {
        uint32_t s3_idx = (imm - 0x8000U) >> 5;
        vphone_hv_t_cpu->s3_hvc_cnt++;
        if (s3_idx < MAX_S3_DESCS) vphone_hv_t_cpu->s3_desc_hits[s3_idx]++;
        uint32_t ow = vphone_hv_g_s3_descs[s3_idx], is_r = (ow >> 21) & 1U, op1 = (ow >> 16) & 7U, crm = (ow >> 8) & 0xfU, op2 = (ow >> 5) & 7U;
        vphone_hv_handle_s3_access(gxf, is_r, imm & 0x1fU, 3, op1, (ow >> 12) & 0xfU, crm, op2, pc - 4);
        if (!is_r && ((ow >> 12) & 0xfU) == 15U &&
            (is_sprr_perm_el0_reg(op1, crm, op2) || is_sprr_perm_el1_reg(op1, crm, op2)) &&
            !gxf->guarded && gxf->active_shadow_guest_l1 &&
            (vphone_hv_t_cpu->last_sprr0 != gxf->normal_sprr_perm_el0 || vphone_hv_t_cpu->last_sprr1 != gxf->normal_sprr_perm_el1)) {
            if (vphone_shadow_eff_perm_key(vphone_hv_t_cpu->last_sprr0, vphone_hv_t_cpu->last_sprr1) ==
                vphone_shadow_eff_perm_key(gxf->normal_sprr_perm_el0, gxf->normal_sprr_perm_el1)) {
                vphone_hv_t_cpu->last_sprr0 = gxf->normal_sprr_perm_el0;
                vphone_hv_t_cpu->last_sprr1 = gxf->normal_sprr_perm_el1;
            } else {
                uint8_t tlbi_k = TLBI_NONE; uint64_t tlbi_va = 0;
                vphone_hv_sync_cpu_shadow_sprr(vphone_hv_t_cpu, gxf->active_shadow_guest_l1, &tlbi_k, &tlbi_va);
                if (tlbi_k != TLBI_NONE) vphone_hv_arm_tlbi_or_jump(vctx, vcpu, tlbi_k, tlbi_va, pc);
            }
        }
    } else if ((imm >= 0x4600U && imm < 0x4700U) || (imm >= 0x47a0U && imm < 0x47e0U)) {
        vphone_hv_t_cpu->exc_reg_cnt++;
        static const hv_sys_reg_t er[5] = {HV_SYS_REG_SPSR_EL1, HV_SYS_REG_ELR_EL1, HV_SYS_REG_ESR_EL1, HV_SYS_REG_FAR_EL1, HV_SYS_REG_VBAR_EL1};
        static const uint8_t idx_map[5] = {3, 2, 4, 5, 1};
        uint32_t sub = (imm >= 0x47a0U) ? (8U + ((imm - 0x47a0U) >> 5)) : ((imm - 0x4600U) >> 5), ri = sub >> 1, rt = imm & 0x1fU;
        if (sub & 1U) {
            uint64_t v = vphone_hv_get_gpr(rt);
            if (gxf->guarded) gxf->el1_saved[idx_map[ri]] = v;
            if (!gxf->guarded || er[ri] != HV_SYS_REG_VBAR_EL1) hv_vcpu_set_sys_reg(vcpu, er[ri], v); /* see swap_el1_ctx */
        } else { uint64_t v = gxf->el1_saved[idx_map[ri]]; if (!gxf->guarded) hv_vcpu_get_sys_reg(vcpu, er[ri], &v); vphone_hv_set_gpr(rt, v); }
    } else if (imm >= 0x4700U && imm < 0x4720U) { vphone_hv_t_cpu->pan_cnt++; vphone_hv_set_gpr(imm & 0x1fU, 1ULL << 22); }
    else if (imm == 0x4720U || imm == 0x4721U) {
        vphone_hv_t_cpu->pan_cnt++;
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
        vphone_hv_t_cpu->vbar_cnt++; vphone_hv_t_cpu->calls.vector[slot]++; return emulate_vbar_slot(gxf, slot);
    } else if (imm == 0x5058U) {
        vphone_hv_t_cpu->el0_ec0_cnt++;
        uint64_t hook_base = vctx->el0_ec0_hvc_va ? vctx->el0_ec0_hvc_va : vctx->hooks.el0_ec0_hook_va;
        uint64_t slide = (pc - 4) - hook_base, st_va = vphone_hv_get_gpr(19), tt1 = 0;
        uint64_t fallback_lr = vctx->hooks.el0_ec0_hook_va + 4ULL + slide;
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR1_EL1, &tt1);
        uint64_t st_pc_pa = vphone_hv_va_to_pa(tt1, st_va + 0x108);
        uint64_t upc = ram_rd64(st_pc_pa);
        uint64_t upa = upc ? vphone_hv_guest_va_to_pa_raw(vcpu, gxf->guest_ttbr0_el1, upc) : 0;
        uint32_t iw = ram_rd32(upa);
        uint32_t is_r = (iw >> 21) & 1U, op1 = (iw >> 16) & 7U, crm = (iw >> 8) & 0xfU, op2 = (iw >> 5) & 7U, rt = iw & 0x1fU;
        bool is_el0_sprr = is_sprr_perm_el0_reg(op1, crm, op2);
        bool el0_allowed = is_el0_sprr || (op1 == 4U && !is_sprr_perm_el1_reg(op1, crm, op2)) ||
                           (is_r && op1 == 6U && crm == 3U && op2 <= 3U);
        bool handled = false;
        if (vphone_hv_valid_dram(st_pc_pa, 8) && (iw & 0xffd00000U) == 0xd5100000U &&
            ((iw >> 12) & 0xfU) == 15U && el0_allowed) {
            uint64_t rpa = (rt < 31U) ? vphone_hv_va_to_pa(tt1, st_va + 0x08 + (uint64_t)rt * 8ULL) : 0ULL;
            if (is_r) {
                uint64_t rv = is_el0_sprr ? gxf->normal_sprr_perm_el0 :
                              (op1 == 4U && crm == 2U && op2 == 6U && !gxf->s3_shadow[4][2][6]) ? gxf->s3_shadow[6][3][0] :
                              *s3_reg_slot(gxf, op1, crm, op2);
                ram_wr64(rpa, rv);
            } else {
                uint64_t v = ram_rd64(rpa);
                if (is_el0_sprr) {
                    if (v != gxf->normal_sprr_perm_el0) { gxf->normal_sprr_perm_el0 = v; vphone_hv_t_cpu->sprr_gen++; }
                    gxf->sprr_perm_el0 = v;
                    sync_hw_sprr0(vcpu, gxf);
                    vphone_hv_sync_fast_vcpu_state(vphone_hv_t_cpu->cpu_id, gxf);
                } else {
                    *s3_reg_slot(gxf, op1, crm, op2) = v;
                    if (op1 == 6U && crm == 3U && op2 == 0U) {
                        vphone_hv_sync_fast_vcpu_state(vphone_hv_t_cpu->cpu_id, gxf);
                    }
                }
            }
            uint8_t el0_tlbi_k = TLBI_NONE; uint64_t el0_tlbi_va = 0;
            if (!is_r && is_el0_sprr && gxf->active_shadow_guest_l1 &&
                vphone_hv_t_cpu->last_sprr0 != gxf->normal_sprr_perm_el0) {
                if (vphone_shadow_eff_perm_key(vphone_hv_t_cpu->last_sprr0, vphone_hv_t_cpu->last_sprr1) ==
                    vphone_shadow_eff_perm_key(gxf->normal_sprr_perm_el0, gxf->normal_sprr_perm_el1)) {
                    vphone_hv_t_cpu->last_sprr0 = gxf->normal_sprr_perm_el0;
                } else {
                    vphone_hv_sync_cpu_shadow_sprr(vphone_hv_t_cpu, gxf->active_shadow_guest_l1, &el0_tlbi_k, &el0_tlbi_va);
                }
            }
            /* Code outside the shared cache is left alone: a program may look at its own. */
            if ((iw & ~0x1fU) == 0xd53ef1a0U && vphone_hv_g_has_scxtnum0 && gxf->active_shadow_guest_l1 &&
                upc >= SHARED_CACHE_BASE && upc < SHARED_CACHE_END &&
                vphone_shadow_copy_code(vphone_hv_t_cpu->shadow, gxf->active_shadow_guest_l1, upc, upa)) {
                el0_tlbi_k = (vphone_hv_g_smp_cpus > 1U) ? TLBI_VAA_IS : TLBI_VA; el0_tlbi_va = upc;
            }
            ram_wr64(st_pc_pa, upc + 4ULL);
            el0_ec0_resume_ml_sign(vctx, vcpu, tt1, st_va, upc + 4ULL, slide, el0_tlbi_k, el0_tlbi_va);
            handled = true;
        } else if (vphone_hv_valid_dram(st_pc_pa, 8) && upc && !upa) {
            /* The page went away after the exception. The program runs into it again, and the kernel reads the page in. */
            el0_ec0_resume_ml_sign(vctx, vcpu, tt1, st_va, upc, slide, TLBI_NONE, 0ULL);
            handled = true;
        } else if (x1_xlat_enabled() && vphone_hv_valid_dram(st_pc_pa, 8) && upa && gxf->active_shadow_guest_l1 &&
                   vphone_shadow_copy_x1_code(vphone_hv_t_cpu->shadow, gxf->active_shadow_guest_l1, upc, upa,
                                              (uint32_t)((upc & (VPHONE_PAGE_SZ - 1ULL)) >> 2),
                                              vphone_hv_g_has_scxtnum0)) {
            vphone_hv_t_cpu->el0_x1_cnt++;
            /* Resume at the same upc after flushing TLB so EL0 runs the lowered Shadow CodeCopy natively. */
            el0_ec0_resume_ml_sign(vctx, vcpu, tt1, st_va, upc, slide,
                                   (vphone_hv_g_smp_cpus > 1U) ? TLBI_VAA_IS : TLBI_VA, upc);
            handled = true;
        } else if (vphone_hv_valid_dram(st_pc_pa, 8) && upa && vphone_xlat_is_gfni_insn(iw) &&
                   emulate_saved_gfni(tt1, st_va, vctx->kc_rx_va + slide, iw)) {
            vphone_hv_t_cpu->el0_gfni_cnt++;
            ram_wr64(st_pc_pa, upc + 4ULL);
            el0_ec0_resume_ml_sign(vctx, vcpu, tt1, st_va, upc + 4ULL, slide, TLBI_NONE, 0ULL);
            handled = true;
        }
        if (!handled) {
            hv_vcpu_set_reg(vcpu, HV_REG_LR, fallback_lr);
            hv_vcpu_set_reg(vcpu, HV_REG_PC, vctx->el0_ec0_fallback_va + slide);
        }
    } else if (imm == 0x5055U) { vphone_hv_t_cpu->uart_putc_cnt++; uart_emit_char((char)(vphone_hv_get_gpr(0) & 0xff)); }
    else if (imm == 0x5056U) {
        uint64_t cp = 0, sp = 0, tt1 = 0; hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &cp);
        hv_vcpu_get_sys_reg(vcpu, (cp & 1) ? HV_SYS_REG_SP_EL1 : HV_SYS_REG_SP_EL0, &sp);
        hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_TTBR1_EL1, &tt1);
        uint64_t spa = vphone_hv_va_to_pa(tt1, sp + 0x10);
        if (vphone_hv_valid_dram(spa, 0x400)) {
            const char *m = (const char *)(vphone_hv_g_ram + (spa - vphone_hv_g_dram_base));
            size_t n = strnlen(m, 0x400);
            printf("[CPU%u SPTM] ", vphone_hv_t_cpu->cpu_id);
            if (n) fwrite(m, 1, n, stdout);
            if (!n || m[n - 1] != '\n') putchar('\n');
        }
        uint64_t vb = vctx->va_base ? vctx->va_base : 0xfffffe0000000000ULL;
        vphone_hv_set_gpr(8, vb + ((vctx->sptm_rx_pa + vctx->hooks.sptm_printf_adrp_val) - vphone_hv_g_dram_base));
    } else if (imm >= 0x4800U && imm < 0x5000U) {
        vphone_hv_t_cpu->txm_svc_cnt++;
        uint64_t cp = 0; hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &cp);
        gxf->in_gl0 = 0; set_elr_gl1(vcpu, gxf, pc);
        set_spsr_gl1(vcpu, gxf, cp & ~0xfULL);
        set_esr_gl1(vcpu, gxf, (0x15ULL << 26) | (1ULL << 25) | (imm - 0x4800U));
        hv_vcpu_set_reg(vcpu, HV_REG_CPSR, 0x3c5); hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SP_EL1, gxf->sp_gl1);
        return emulate_vbar_slot(gxf, 8);
    } else if (imm == 0U) {
        uint64_t x0 = vphone_hv_get_gpr(0), x1 = vphone_hv_get_gpr(1), x2 = vphone_hv_get_gpr(2), x3 = vphone_hv_get_gpr(3); bool sd = false;
        vphone_hv_set_gpr(0, vphone_smp_handle_psci(vphone_hv_g_smp, vphone_hv_t_cpu->cpu_id, x0, x1, x2, x3, &sd));
        if (x0 == 0xc4000003ULL || x0 == 0x84000003ULL) atomic_fetch_add(&vphone_hv_g_psci_on_cnt, 1);
        if (x0 == 0x84000002ULL) return false;
        if (sd) {
            if (x0 == 0x84000009ULL) {
                atomic_store_explicit(&vphone_hv_g_reboot_requested, 1, memory_order_release);
            }
            atomic_store_explicit(&vphone_hv_g_clean_exit, 1, memory_order_release);
            atomic_store_explicit(&vphone_hv_g_wd_fired, 1, memory_order_release);
            vphone_hv_kick_all_ap();
            return false;
        }
    }
    return true;
}

void vphone_hv_trap_reset(void) {
    memset(g_vbar_hooks, 0, sizeof(g_vbar_hooks));
    g_vbar_hook_cnt = 0;
    memset(g_nopac_vcpu, 0, sizeof(g_nopac_vcpu));
    for (uint32_t i = 0; i < MAX_PREEMPTED_PT_TIDS; i++) {
        atomic_store_explicit(&g_preempted_pt_tids[i], 0ULL, memory_order_relaxed);
        atomic_store_explicit(&g_preempted_pt_ops[i].op, 0U, memory_order_relaxed);
        g_preempted_pt_ops[i].depth = 0U;
        memset(g_preempted_pt_ops[i].ret_pc, 0, sizeof(g_preempted_pt_ops[i].ret_pc));
    }
    atomic_store_explicit(&g_preempted_pt_count, 0, memory_order_relaxed);
    atomic_store_explicit(&g_preempted_pt_zero, 0, memory_order_relaxed);
    atomic_store_explicit(&g_preempted_pt_overflow, 0, memory_order_release);
    atomic_store_explicit(&g_sptm_delegate_pc, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_x1_xlat_enabled, -1, memory_order_relaxed);
}

size_t vphone_hv_trap_save_vbar(void *dst, size_t cap, int *out_cnt) {
    pthread_mutex_lock(&g_vbar_lock);
    if (out_cnt) *out_cnt = g_vbar_hook_cnt;
    size_t n = sizeof(g_vbar_hooks);
    if (dst && cap >= n) memcpy(dst, g_vbar_hooks, n);
    pthread_mutex_unlock(&g_vbar_lock);
    return n;
}

void vphone_hv_trap_load_vbar(const void *src, size_t len, int cnt) {
    pthread_mutex_lock(&g_vbar_lock);
    if (src && len == sizeof(g_vbar_hooks)) {
        memcpy(g_vbar_hooks, src, len);
        g_vbar_hook_cnt = (cnt >= 0 && cnt <= 8) ? cnt : 0;
    }
    pthread_mutex_unlock(&g_vbar_lock);
}

typedef struct {
    nopac_vcpu_state_t nopac[VPHONE_MAX_AP_CPUS];
    uint64_t pt_tids[MAX_PREEMPTED_PT_TIDS];
    uint32_t pt_op[MAX_PREEMPTED_PT_TIDS];
    uint64_t pt_x0[MAX_PREEMPTED_PT_TIDS];
    uint64_t pt_x1[MAX_PREEMPTED_PT_TIDS];
    uint64_t pt_x2[MAX_PREEMPTED_PT_TIDS];
    int32_t  pt_count;
    int32_t  pt_zero;
    int32_t  pt_overflow;
    int32_t  _pad;
} vphone_trap_ext_snap_v1_t;

typedef struct {
    vphone_trap_ext_snap_v1_t v1;
    uint32_t pt_depth[MAX_PREEMPTED_PT_TIDS];
    uint64_t pt_ret_pc[MAX_PREEMPTED_PT_TIDS][PREEMPTED_PT_MAX_DEPTH];
    uint64_t sptm_delegate_pc;
} vphone_trap_ext_snap_t;

_Static_assert(offsetof(vphone_trap_ext_snap_t, pt_depth) == sizeof(vphone_trap_ext_snap_v1_t),
               "vphone_trap_ext_snap_t must pack directly after vphone_trap_ext_snap_v1_t");

size_t vphone_hv_trap_save_ext(void *buf, size_t cap) {
    if (!buf || cap < sizeof(vphone_trap_ext_snap_t)) return sizeof(vphone_trap_ext_snap_t);
    vphone_trap_ext_snap_t *st = calloc(1, sizeof(*st));
    if (!st) return 0;
    memcpy(st->v1.nopac, g_nopac_vcpu, sizeof(st->v1.nopac));
    for (uint32_t i = 0; i < MAX_PREEMPTED_PT_TIDS; i++) {
        st->v1.pt_tids[i] = atomic_load_explicit(&g_preempted_pt_tids[i], memory_order_acquire);
        st->v1.pt_op[i]   = atomic_load_explicit(&g_preempted_pt_ops[i].op, memory_order_acquire);
        st->v1.pt_x0[i]   = g_preempted_pt_ops[i].x0;
        st->v1.pt_x1[i]   = g_preempted_pt_ops[i].x1;
        st->v1.pt_x2[i]   = g_preempted_pt_ops[i].x2;
        st->pt_depth[i]   = g_preempted_pt_ops[i].depth;
        memcpy(st->pt_ret_pc[i], g_preempted_pt_ops[i].ret_pc, sizeof(st->pt_ret_pc[i]));
    }
    st->v1.pt_count    = atomic_load_explicit(&g_preempted_pt_count, memory_order_acquire);
    st->v1.pt_zero     = atomic_load_explicit(&g_preempted_pt_zero, memory_order_acquire);
    st->v1.pt_overflow = atomic_load_explicit(&g_preempted_pt_overflow, memory_order_acquire);
    st->sptm_delegate_pc = atomic_load_explicit(&g_sptm_delegate_pc, memory_order_relaxed);
    memcpy(buf, st, sizeof(*st));
    free(st);
    return sizeof(vphone_trap_ext_snap_t);
}

int vphone_hv_trap_load_ext(const void *buf, size_t len) {
    if (!buf || (len != sizeof(vphone_trap_ext_snap_t) && len != sizeof(vphone_trap_ext_snap_v1_t))) return -1;
    const vphone_trap_ext_snap_v1_t *v1 = (const vphone_trap_ext_snap_v1_t *)buf;
    const vphone_trap_ext_snap_t *st = (len == sizeof(vphone_trap_ext_snap_t))
        ? (const vphone_trap_ext_snap_t *)buf : NULL;
    memcpy(g_nopac_vcpu, v1->nopac, sizeof(g_nopac_vcpu));
    for (uint32_t i = 0; i < MAX_PREEMPTED_PT_TIDS; i++) {
        g_preempted_pt_ops[i].x0 = v1->pt_x0[i];
        g_preempted_pt_ops[i].x1 = v1->pt_x1[i];
        g_preempted_pt_ops[i].x2 = v1->pt_x2[i];
        g_preempted_pt_ops[i].x3 = 0ULL; /* Not in a snapshot: an UNNEST_REGION resumed from one gets the whole pmap. */
        g_preempted_pt_ops[i].disj_cnt = 0U;
        g_preempted_pt_ops[i].disj_valid = 0U;
        if (st) {
            g_preempted_pt_ops[i].depth = st->pt_depth[i];
            memcpy(g_preempted_pt_ops[i].ret_pc, st->pt_ret_pc[i], sizeof(g_preempted_pt_ops[i].ret_pc));
        } else {
            g_preempted_pt_ops[i].depth = v1->pt_tids[i] ? 1U : 0U;
            memset(g_preempted_pt_ops[i].ret_pc, 0, sizeof(g_preempted_pt_ops[i].ret_pc));
        }
        atomic_store_explicit(&g_preempted_pt_ops[i].op, v1->pt_op[i], memory_order_release);
        atomic_store_explicit(&g_preempted_pt_tids[i], v1->pt_tids[i], memory_order_release);
    }
    atomic_store_explicit(&g_preempted_pt_count, v1->pt_count, memory_order_release);
    atomic_store_explicit(&g_preempted_pt_zero, v1->pt_zero, memory_order_release);
    atomic_store_explicit(&g_preempted_pt_overflow, v1->pt_overflow, memory_order_release);
    atomic_store_explicit(&g_sptm_delegate_pc, st ? st->sptm_delegate_pc : 0ULL, memory_order_relaxed);
    return 0;
}

static pthread_mutex_t g_fast_nopac_lock = PTHREAD_MUTEX_INITIALIZER;

void vphone_hv_try_arm_fast_nopac(const vphone_hv_vmm_ctx_t *vctx, uint64_t ttbr1_el1, uint64_t normal_vbar_el1, uint64_t pac_bits) {
    if (atomic_load_explicit(&vphone_hv_g_fast_nopac_armed, memory_order_acquire)) return;
    const char *ev = getenv("VPHONE_FAST_NOPAC");
    if (ev && strcmp(ev, "0") == 0) return;
    if (!vctx || !vctx->nopac_vbar_pa || !vctx->nopac_vbar_va ||
        !ttbr1_el1 || !normal_vbar_el1 || normal_vbar_el1 == vctx->nopac_vbar_va) return;
    if ((pac_bits & 0xc8002000ULL) == 0ULL) return;

    /* Mark this vCPU quiescent before blocking so any concurrent remap pause cannot deadlock,
     * and serialize peer vCPUs so none enters EL0 on nopac_vbar while it is being patched. */
    vphone_hv_vcpu_enter_remap_trap();
    pthread_mutex_lock(&g_fast_nopac_lock);
    if (atomic_load_explicit(&vphone_hv_g_fast_nopac_armed, memory_order_acquire)) goto out_unlock;

    uint64_t vbar_pa = vphone_hv_va_to_pa(ttbr1_el1, normal_vbar_el1);
    if (!vphone_hv_valid_dram(vbar_pa, 0x800U)) goto out_unlock;

    /* Verify slots 8..11 (AArch64 EL0 Sync/IRQ/FIQ/SError) at normal_vbar_el1:
     * 1) +0x00 is unconditional B #imm26 whose target begins with `stp x0, x1, [sp, #-16]!` (0xa9bf07e0U),
     *    proving SP_EL1[-16..-1] is wired per-thread kernel exception stack overwritten on entry.
     * 2) +0x78 and +0x7c are unused NOPs (0xd503201fU) where we place `ldur x16, [sp, #-16]; b slot_base`. */
    const uint32_t *vw_ro = (const uint32_t *)(vphone_hv_g_ram + (vbar_pa - vphone_hv_g_dram_base));
    for (uint32_t s = 8U; s <= 11U; s++) {
        uint32_t br0 = vw_ro[s * 32U + 0U];
        uint32_t n30 = vw_ro[s * 32U + 30U];
        uint32_t n31 = vw_ro[s * 32U + 31U];
        bool ok_pad = (n30 == 0xd503201fU && n31 == 0xd503201fU) ||
                      (n30 == 0xf85f03f0U && n31 == 0x17ffffe1U);
        if ((br0 >> 26) != 5U || !ok_pad) {
            fprintf(stderr, "[VMM] fast_nopac skip: slot %u header/pad mismatch (%08x %08x %08x)\n", s, br0, n30, n31);
            goto out_unlock;
        }
        int64_t imm26 = ((int64_t)((int32_t)(br0 << 6) >> 6)) * 4;
        uint64_t tgt_va = (uint64_t)((int64_t)(normal_vbar_el1 + (uint64_t)s * 0x80ULL) + imm26);
        uint64_t tgt_pa = vphone_hv_va_to_pa(ttbr1_el1, tgt_va);
        if (!vphone_hv_valid_dram(tgt_pa, 4U)) {
            fprintf(stderr, "[VMM] fast_nopac skip: slot %u target PA invalid\n", s);
            goto out_unlock;
        }
        uint32_t tgt_w0 = 0U;
        memcpy(&tgt_w0, vphone_hv_g_ram + (tgt_pa - vphone_hv_g_dram_base), 4);
        if (tgt_w0 != 0xa9bf07e0U) {
            fprintf(stderr, "[VMM] fast_nopac skip: slot %u target insn 0x%08x != stp x0,x1,[sp,#-16]!\n", s, tgt_w0);
            goto out_unlock;
        }
    }

    if (!vphone_hv_boot_ensure_ram_writable(vbar_pa, 0x800U) ||
        !vphone_hv_boot_ensure_ram_writable(vctx->nopac_vbar_pa, 0x800U)) {
        fprintf(stderr, "[VMM] fast_nopac skip: ensure_ram_writable failed\n");
        goto out_unlock;
    }
    /* ensure_ram_writable clears remap_trap on return; re-mark quiescent before pausing peers. */
    vphone_hv_vcpu_enter_remap_trap();

    uint32_t orr_ia_ib = 0xd503201fU;
    if ((pac_bits & 0xc0000000ULL) == 0xc0000000ULL) orr_ia_ib = 0xb2620610U;
    else if (pac_bits & 0x80000000ULL) orr_ia_ib = 0xb2610210U;
    else if (pac_bits & 0x40000000ULL) orr_ia_ib = 0xb2620210U;
    uint32_t orr_da = (pac_bits & 0x08000000ULL) ? 0xb2650210U : 0xd503201fU;
    uint32_t orr_db = (pac_bits & 0x00002000ULL) ? 0xb2730210U : 0xd503201fU;

    uint8_t *norm_dst = vphone_hv_g_ram + (vbar_pa - vphone_hv_g_dram_base);
    uint8_t *vbar_dst = vphone_hv_g_ram + (vctx->nopac_vbar_pa - vphone_hv_g_dram_base);

    const uint64_t cssc_end = 0x800ULL + vphone_hv_cssc_nopac_bytes();
    const bool cssc = vphone_hv_valid_dram(vctx->nopac_vbar_pa, cssc_end) && vphone_hv_cssc_has_nopac(vbar_dst) &&
        vphone_hv_va_to_pa(ttbr1_el1, vctx->nopac_vbar_va + 0x800ULL) == vctx->nopac_vbar_pa + 0x800ULL &&
        vphone_hv_va_to_pa(ttbr1_el1, vctx->nopac_vbar_va + cssc_end - 4ULL) == vctx->nopac_vbar_pa + cssc_end - 4ULL;

    /* Pause peer vCPUs while rewriting live executable vectors to prevent ARM64 CMODX hazards. */
    vphone_hv_vcpu_pause_peers_for_remap();
    for (uint32_t s = 8U; s <= 11U; s++) {
        uint32_t tail_insns[2] = {
            0xf85f03f0U, /* ldur x16, [sp, #-16] */
            0x17ffffe1U, /* b    normal_vbar_el1 + s*0x80 (-31 insns) */
        };
        memcpy(norm_dst + (size_t)s * 0x80U + 0x78U, tail_insns, sizeof(tail_insns));

        uint32_t add_imm12 = (s * 0x80U + 0x78U) & 0xfffU;
        uint32_t slot_insns[15] = {
            0xf81f03f0U, /* stur x16, [sp, #-16] */
            0xd5381010U, /* mrs  x16, sctlr_el1 */
            orr_ia_ib,
            orr_da,
            orr_db,
            0xd5181010U, /* msr  sctlr_el1, x16 */
            0xd5033fdfU, /* isb */
            0xd2800010U | (((uint32_t)((normal_vbar_el1 >>  0) & 0xffffULL)) << 5),
            0xf2a00010U | (((uint32_t)((normal_vbar_el1 >> 16) & 0xffffULL)) << 5),
            0xf2c00010U | (((uint32_t)((normal_vbar_el1 >> 32) & 0xffffULL)) << 5),
            0xf2e00010U | (((uint32_t)((normal_vbar_el1 >> 48) & 0xffffULL)) << 5),
            0xd518c010U, /* msr  vbar_el1, x16 */
            0xd5033fdfU, /* isb */
            0x91000210U | (add_imm12 << 10), /* add x16, x16, #(s*0x80 + 0x78) */
            0xd61f0200U, /* br   x16 */
        };
        if (s == 8U && cssc) vphone_hv_cssc_arm_nopac(vbar_dst, slot_insns, sizeof(slot_insns) / sizeof(slot_insns[0]));
        else memcpy(vbar_dst + (size_t)s * 0x80U, slot_insns, sizeof(slot_insns));
    }
    __asm__ volatile("dsb ish" ::: "memory");
    sys_icache_invalidate(norm_dst, 0x800U);
    sys_icache_invalidate(vbar_dst, 0x800U);
    atomic_store_explicit(&vphone_hv_g_fast_nopac_normal_vbar, normal_vbar_el1, memory_order_release);
    atomic_store_explicit(&vphone_hv_g_fast_nopac_armed, 1, memory_order_release);
    vphone_hv_vcpu_resume_peers_after_remap();
    fprintf(stderr, "[VMM] Armed zero-exit EL0 No-PAC VBAR+ERET trampoline (normal_vbar=0x%llx, vbar_pa=0x%llx, pac_bits=0x%llx, cssc=%d)\n",
            (unsigned long long)normal_vbar_el1, (unsigned long long)vbar_pa, (unsigned long long)pac_bits, cssc);

out_unlock:
    pthread_mutex_unlock(&g_fast_nopac_lock);
    vphone_hv_vcpu_leave_remap_trap();
}
