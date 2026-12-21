#define _DARWIN_C_SOURCE
#include "vphone_hv_main_internal.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

/* ==================== Multi-vCPU SMP & PSCI Manager ==================== */

enum { SMP_OFF = 0, SMP_PENDING = 1, SMP_ON = 2 };

typedef struct {
    vphone_smp_t *smp;
    uint32_t id;
    uint64_t mpidr, gicr, entry_pa, ctx_id;
    hv_vcpu_t vcpu;
    hv_vcpu_exit_t *ex;
    atomic_int state;
    bool created, th_on, cv_init;
    pthread_cond_t wake_cv;
    pthread_t th;
} smp_cpu_t;

struct vphone_smp {
    uint32_t ncpus, ready;
    vphone_smp_run_fn run_fn;
    void *user_ctx;
    smp_cpu_t c[VPHONE_MAX_AP_CPUS];
    pthread_mutex_t lock;
    pthread_cond_t ready_cv;
    int err;
    atomic_int stop;
};

static void *smp_worker(void *arg) {
    smp_cpu_t *c = (smp_cpu_t *)arg;
    vphone_smp_t *smp = c->smp;
    hv_vcpu_t v = 0; hv_vcpu_exit_t *ex = NULL;
    hv_vcpu_config_t cfg = hv_vcpu_config_create();
    hv_return_t r = hv_vcpu_create(&v, &ex, cfg);
    if (cfg) os_release(cfg);
    if (r != HV_SUCCESS) {
        pthread_mutex_lock(&smp->lock);
        if (!smp->err) smp->err = (int)r;
        smp->ready++; pthread_cond_signal(&smp->ready_cv);
        pthread_mutex_unlock(&smp->lock);
        return NULL;
    }
    (void)hv_vcpu_set_vtimer_offset(v, vphone_hv_g_boot_cntvct);
    hv_vcpu_set_sys_reg(v, HV_SYS_REG_MPIDR_EL1, c->mpidr);
    hv_ipa_t rb = 0;
    if (hv_gic_get_redistributor_base(v, &rb) == HV_SUCCESS) c->gicr = rb;

    pthread_mutex_lock(&smp->lock);
    c->vcpu = v; c->ex = ex; c->created = true;
    smp->ready++; pthread_cond_signal(&smp->ready_cv);
    while (!atomic_load_explicit(&smp->stop, memory_order_acquire)) {
        while (!atomic_load_explicit(&smp->stop, memory_order_acquire) &&
               atomic_load_explicit(&c->state, memory_order_relaxed) != SMP_PENDING)
            pthread_cond_wait(&c->wake_cv, &smp->lock);
        if (atomic_load_explicit(&smp->stop, memory_order_acquire)) break;
        uint64_t entry = c->entry_pa, cid = c->ctx_id;
        atomic_store_explicit(&c->state, SMP_ON, memory_order_release);
        pthread_mutex_unlock(&smp->lock);

        for (int i = 1; i < 31; i++) hv_vcpu_set_reg(v, (hv_reg_t)(HV_REG_X0 + i), 0ULL);
        hv_vcpu_set_reg(v, HV_REG_X0, cid);
        hv_vcpu_set_reg(v, HV_REG_PC, entry);
        hv_vcpu_set_reg(v, HV_REG_CPSR, 0x3c5ULL);
        if (smp->run_fn) smp->run_fn(c->id, v, ex, entry, cid, smp->user_ctx);

        pthread_mutex_lock(&smp->lock);
        atomic_store_explicit(&c->state, SMP_OFF, memory_order_release);
    }
    c->created = false;
    pthread_mutex_unlock(&smp->lock);
    hv_vcpu_destroy(v);
    return NULL;
}

void vphone_smp_unregister_cpu0(vphone_smp_t *smp) {
    if (!smp) return;
    pthread_mutex_lock(&smp->lock);
    smp->c[0].created = false;
    pthread_mutex_unlock(&smp->lock);
}

static void smp_stop_secondaries(vphone_smp_t *smp) {
    vphone_smp_unregister_cpu0(smp);
    atomic_store_explicit(&smp->stop, 1, memory_order_release);
    vphone_smp_kick_all(smp);
    for (uint32_t i = 1; i < smp->ncpus; i++) {
        if (smp->c[i].th_on) {
            pthread_join(smp->c[i].th, NULL);
            smp->c[i].th_on = false;
        }
    }
    pthread_mutex_lock(&smp->lock);
    smp->ready = 0;
    pthread_mutex_unlock(&smp->lock);
}

vphone_smp_t *vphone_smp_create(uint32_t num_cpus, vphone_smp_run_fn run_fn, void *user_ctx) {
    if (!num_cpus || num_cpus > VPHONE_MAX_AP_CPUS) return NULL;
    vphone_smp_t *smp = calloc(1, sizeof(*smp));
    if (!smp) return NULL;
    smp->ncpus = num_cpus; smp->run_fn = run_fn; smp->user_ctx = user_ctx;
    pthread_mutex_init(&smp->lock, NULL);
    pthread_cond_init(&smp->ready_cv, NULL);
    smp->c[0].smp = smp; smp->c[0].id = 0; smp->c[0].mpidr = 0x80000000ULL;
    atomic_store_explicit(&smp->c[0].state, SMP_ON, memory_order_relaxed);
    for (uint32_t i = 1; i < num_cpus; i++) {
        smp->c[i].smp = smp; smp->c[i].id = i; smp->c[i].mpidr = 0x80000000ULL | i;
        atomic_store_explicit(&smp->c[i].state, SMP_OFF, memory_order_relaxed);
        pthread_cond_init(&smp->c[i].wake_cv, NULL);
        smp->c[i].cv_init = true;
    }
    return smp;
}

int vphone_smp_register_cpu0(vphone_smp_t *smp, hv_vcpu_t vcpu, uint64_t gicr_base) {
    if (!smp) return -1;
    pthread_mutex_lock(&smp->lock);
    smp->c[0].vcpu = vcpu; smp->c[0].gicr = gicr_base; smp->c[0].created = true;
    smp->ready = 0;
    smp->err = 0;
    pthread_mutex_unlock(&smp->lock);

    /* Spawn secondary vCPUs sequentially after cpu0 has created its hv_vcpu_t
     * so Hypervisor.framework assigns GICR[k] (0x10010000 + k * 0x20000) in
     * deterministic MPIDR order (cpu0 -> GICR[0], ..., cpuN-1 -> GICR[N-1]). */
    for (uint32_t i = 1; i < smp->ncpus; i++) {
        if (pthread_create(&smp->c[i].th, NULL, smp_worker, &smp->c[i]) != 0) {
            smp_stop_secondaries(smp);
            return -1;
        }
        smp->c[i].th_on = true;
        pthread_mutex_lock(&smp->lock);
        while (smp->ready < i) pthread_cond_wait(&smp->ready_cv, &smp->lock);
        int err = smp->err;
        pthread_mutex_unlock(&smp->lock);
        if (err) {
            smp_stop_secondaries(smp);
            return -1;
        }
    }
    for (uint32_t k = 0; k < smp->ncpus; k++) {
        uint64_t expected_gicr = VPHONE_GICR_BASE + (uint64_t)k * 0x20000ULL;
        if (smp->c[k].gicr != expected_gicr) {
            fprintf(stderr, "[SMP] WARN: cpu%u GICR=0x%llx (expected 0x%llx)\n",
                    k, (unsigned long long)smp->c[k].gicr, (unsigned long long)expected_gicr);
        }
    }
    return 0;
}

uint64_t vphone_smp_get_gicr(const vphone_smp_t *smp, uint32_t id) {
    return (smp && id < smp->ncpus) ? smp->c[id].gicr : 0ULL;
}

void vphone_smp_kick_all(vphone_smp_t *smp) {
    if (!smp) return;
    hv_vcpu_t list[VPHONE_MAX_AP_CPUS]; uint32_t n = 0;
    pthread_mutex_lock(&smp->lock);
    for (uint32_t i = 0; i < smp->ncpus; i++) {
        if (smp->c[i].cv_init) pthread_cond_signal(&smp->c[i].wake_cv);
        if (smp->c[i].created) list[n++] = smp->c[i].vcpu;
    }
    pthread_mutex_unlock(&smp->lock);
    if (n) hv_vcpus_exit(list, n);
}

void vphone_smp_destroy(vphone_smp_t *smp) {
    if (!smp) return;
    smp_stop_secondaries(smp);
    for (uint32_t i = 1; i < smp->ncpus; i++) {
        if (smp->c[i].cv_init) { pthread_cond_destroy(&smp->c[i].wake_cv); smp->c[i].cv_init = false; }
    }
    pthread_cond_destroy(&smp->ready_cv); pthread_mutex_destroy(&smp->lock);
    free(smp);
}

uint64_t vphone_smp_handle_psci(vphone_smp_t *smp, uint32_t caller, uint64_t fn,
                                uint64_t x1, uint64_t x2, uint64_t x3, bool *out_sd) {
    if (out_sd) *out_sd = false;
    switch (fn) {
    case 0x84000000ULL: return 0x00010000ULL;
    case 0x8400000aULL: return (x1 == 0x84000000ULL || x1 == 0x84000002ULL || x1 == 0x84000003ULL ||
                                x1 == 0xc4000003ULL || x1 == 0x84000004ULL || x1 == 0xc4000004ULL ||
                                x1 == 0x84000008ULL || x1 == 0x84000009ULL) ? 0ULL : (uint64_t)-1LL;
    case 0x84000001ULL: case 0xc4000001ULL: return 0ULL;
    case 0x84000002ULL:
        /* Secondary workers publish SMP_OFF after run_fn exits so CPU_ON cannot race teardown. */
        if (smp && caller == 0U) atomic_store_explicit(&smp->c[0].state, SMP_OFF, memory_order_release);
        return 0ULL;
    case 0x84000003ULL: case 0xc4000003ULL: {
        if (!smp) return (uint64_t)-2LL;
        uint32_t tgt = (uint32_t)(x1 & 0xffULL);
        if (tgt >= smp->ncpus || (x1 & ~0x800000ffULL) != 0ULL) return (uint64_t)-2LL;
        pthread_mutex_lock(&smp->lock);
        if (atomic_load_explicit(&smp->c[tgt].state, memory_order_relaxed) != SMP_OFF) {
            pthread_mutex_unlock(&smp->lock);
            return (uint64_t)-4LL;
        }
        smp->c[tgt].entry_pa = x2; smp->c[tgt].ctx_id = x3;
        atomic_store_explicit(&smp->c[tgt].state, SMP_PENDING, memory_order_release);
        if (smp->c[tgt].cv_init) pthread_cond_signal(&smp->c[tgt].wake_cv);
        pthread_mutex_unlock(&smp->lock);
        return 0ULL;
    }
    case 0x84000004ULL: case 0xc4000004ULL: {
        if (!smp) return (uint64_t)-2LL;
        uint32_t tgt = (uint32_t)(x1 & 0xffULL);
        if (tgt >= smp->ncpus || (x1 & ~0x800000ffULL) != 0ULL) return (uint64_t)-2LL;
        int st = atomic_load_explicit(&smp->c[tgt].state, memory_order_acquire);
        return (st == SMP_ON) ? 0ULL : (st == SMP_PENDING) ? 2ULL : 1ULL;
    }
    case 0x84000008ULL: case 0x84000009ULL:
        if (out_sd) *out_sd = true;
        return 0ULL;
    default: return (uint64_t)-1LL;
    }
}
