#define _DARWIN_C_SOURCE
#include "vphone_hv_qos.h"

#include <ctype.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/sysctl.h>

static pthread_once_t g_qos_once = PTHREAD_ONCE_INIT;
static vphone_hv_qos_topology_t g_qos_topo;

static uint32_t qos_sysctl_u32(const char *name) {
    uint32_t v = 0;
    size_t sz = sizeof(v);
    if (sysctlbyname(name, &v, &sz, NULL, 0) == 0) return v;
    uint64_t v64 = 0;
    sz = sizeof(v64);
    if (sysctlbyname(name, &v64, &sz, NULL, 0) == 0) return (uint32_t)v64;
    return 0U;
}

static void qos_sysctl_str(const char *name, char *buf, size_t cap) {
    if (!buf || cap == 0) return;
    buf[0] = '\0';
    size_t sz = cap - 1U;
    if (sysctlbyname(name, buf, &sz, NULL, 0) != 0) {
        buf[0] = '\0';
        return;
    }
    buf[sz < cap ? sz : cap - 1U] = '\0';
}

static bool qos_starts_with_ci(const char *s, const char *prefix) {
    if (!s || !prefix) return false;
    while (*prefix) {
        if (tolower((unsigned char)*s) != tolower((unsigned char)*prefix)) return false;
        s++;
        prefix++;
    }
    return true;
}

static void qos_init_once(void) {
    /*
     * Remote daemons (SSH, launchd, uterm exec) may spawn headless tools with
     * PRIO_DARWIN_BG or QOS_CLASS_DEFAULT, clamping threads to Efficiency cores.
     * Clear any inherited background clamp once at engine initialization.
     */
    if (getpriority(PRIO_DARWIN_PROCESS, 0) == PRIO_DARWIN_BG) {
        (void)setpriority(PRIO_DARWIN_PROCESS, 0, 0);
    }

    vphone_hv_qos_topology_t t;
    memset(&t, 0, sizeof(t));
    t.total_cpus = qos_sysctl_u32("hw.ncpu");
    if (t.total_cpus == 0U) t.total_cpus = 1U;

    uint32_t nlv = qos_sysctl_u32("hw.nperflevels");
    t.n_levels = nlv;
    if (nlv > 0U && nlv <= 8U) {
        for (uint32_t i = 0; i < nlv; i++) {
            char key_name[64], key_phys[64], key_log[64], name[64];
            snprintf(key_name, sizeof(key_name), "hw.perflevel%u.name", i);
            snprintf(key_phys, sizeof(key_phys), "hw.perflevel%u.physicalcpu", i);
            snprintf(key_log,  sizeof(key_log),  "hw.perflevel%u.logicalcpu", i);
            qos_sysctl_str(key_name, name, sizeof(name));
            uint32_t cnt = qos_sysctl_u32(key_phys);
            if (cnt == 0U) cnt = qos_sysctl_u32(key_log);
            if (cnt == 0U) continue;
            if (qos_starts_with_ci(name, "Super")) {
                t.n_super += cnt;
            } else if (qos_starts_with_ci(name, "Performance")) {
                t.n_perf += cnt;
            } else if (qos_starts_with_ci(name, "Efficiency")) {
                t.n_eff += cnt;
            } else if (i == 0U) {
                t.n_perf += cnt;
            } else {
                t.n_eff += cnt;
            }
        }
    }
    if (t.n_super + t.n_perf + t.n_eff == 0U) {
        t.n_perf = t.total_cpus;
        t.n_levels = 1U;
    }
    g_qos_topo = t;
}

void vphone_hv_qos_init_process(void) {
    (void)pthread_once(&g_qos_once, qos_init_once);
}

vphone_hv_qos_topology_t vphone_hv_qos_get_topology(void) {
    vphone_hv_qos_init_process();
    return g_qos_topo;
}

bool vphone_hv_qos_select_vcpu_for_topology(
    const vphone_hv_qos_topology_t *topo,
    const char *env_override,
    uint32_t cpu_id,
    qos_class_t *out_cls,
    int *out_rel,
    const char **out_tier)
{
    qos_class_t qc = QOS_CLASS_USER_INTERACTIVE;
    int rel = 0;
    const char *tier = "P";

    if (env_override && env_override[0]) {
        if (!strcmp(env_override, "off") || !strcmp(env_override, "inherit")) {
            if (out_cls) *out_cls = QOS_CLASS_UNSPECIFIED;
            if (out_rel) *out_rel = 0;
            if (out_tier) *out_tier = "inherit";
            return false;
        }
        if (!strcmp(env_override, "background")) {
            qc = QOS_CLASS_BACKGROUND; tier = "bg";
        } else if (!strcmp(env_override, "utility")) {
            qc = QOS_CLASS_UTILITY; tier = "util";
        } else if (!strcmp(env_override, "default")) {
            qc = QOS_CLASS_DEFAULT; tier = "def";
        } else if (!strcmp(env_override, "user_initiated")) {
            qc = QOS_CLASS_USER_INITIATED; tier = "ui";
        } else if (!strcmp(env_override, "user_interactive")) {
            qc = QOS_CLASS_USER_INTERACTIVE; tier = "ux";
        } else if (strcmp(env_override, "auto") != 0) {
            /* Unknown override value: do not silently change policy. */
            if (out_cls) *out_cls = QOS_CLASS_UNSPECIFIED;
            if (out_rel) *out_rel = 0;
            if (out_tier) *out_tier = "inherit";
            return false;
        } else {
            goto auto_policy;
        }
        if (out_cls) *out_cls = qc;
        if (out_rel) *out_rel = 0;
        if (out_tier) *out_tier = tier;
        return true;
    }

auto_policy:;
    uint32_t n_super = topo ? topo->n_super : 0U;
    uint32_t n_perf  = topo ? topo->n_perf  : 0U;
    uint32_t n_big   = n_super + n_perf;

    if (n_super > 0U) {
        if (cpu_id < n_super) {
            /* Tier 0: Super (S) cluster (e.g., M5 Pro 6S, M6 2S). */
            qc = QOS_CLASS_USER_INTERACTIVE;
            rel = 0;
            tier = "S";
        } else if (cpu_id < n_big) {
            /*
             * Tier 1: Performance (P) cluster when S cores also exist.
             * Relative priority -8 yields S cores to cpu0..(n_super-1) under
             * full-chip load, while still promoting onto an idle S core if the
             * guest schedules a single-core thread onto this vCPU.
             */
            qc = QOS_CLASS_USER_INTERACTIVE;
            rel = -8;
            tier = "P";
        } else {
            /*
             * Tier 2: Efficiency (E) spillover when smp > S+P (e.g., 8 vCPUs
             * on M6 2S+4P+6E). USER_INITIATED (-8) bursts onto idle S/P cores
             * during light loads (never trapping Single-Core on an E core) and
             * spills cleanly onto E cores when all S+P cores are saturated.
             */
            qc = QOS_CLASS_USER_INITIATED;
            rel = -8;
            tier = "E-spill";
        }
    } else if (n_perf > 0U) {
        if (cpu_id < n_perf) {
            /* Primary Performance (P) cluster (e.g., M3 Ultra 20P, M4 4P). */
            qc = QOS_CLASS_USER_INTERACTIVE;
            rel = 0;
            tier = "P";
        } else {
            /* Spillover vCPUs beyond P-core count (e.g., cpu4..7 on M4 4P+6E). */
            qc = QOS_CLASS_USER_INITIATED;
            rel = -8;
            tier = "E-spill";
        }
    } else {
        qc = QOS_CLASS_USER_INTERACTIVE;
        rel = 0;
        tier = "P";
    }

    if (out_cls) *out_cls = qc;
    if (out_rel) *out_rel = rel;
    if (out_tier) *out_tier = tier;
    return true;
}

void vphone_hv_qos_apply_vcpu(uint32_t cpu_id) {
    vphone_hv_qos_topology_t topo = vphone_hv_qos_get_topology();
    const char *env = getenv("VPHONE_HV_VCPU_QOS");
    qos_class_t qc = QOS_CLASS_UNSPECIFIED;
    int rel = 0;
    if (vphone_hv_qos_select_vcpu_for_topology(&topo, env, cpu_id, &qc, &rel, NULL)) {
        (void)pthread_set_qos_class_self_np(qc, rel);
    }
}

void vphone_hv_qos_apply_role(vphone_hv_qos_role_t role) {
    vphone_hv_qos_init_process();
    const char *env = getenv("VPHONE_HV_VCPU_QOS");
    if (env && (!strcmp(env, "off") || !strcmp(env, "inherit"))) return;

    switch (role) {
    case VPHONE_HV_QOS_ROLE_PRIMARY_COMPUTE:
        (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        break;
    case VPHONE_HV_QOS_ROLE_IO_FAST:
        /* Keep VirtIO-blk/vsock workers hot on S/P silicon without preempting rel=0 Tier-0 vCPUs. */
        (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, -4);
        break;
    case VPHONE_HV_QOS_ROLE_AUX_EFFICIENCY:
        /* Steers polling/auxiliary workers (SEP, watchdog, stdin, GDB) to E cores. */
        (void)pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
        break;
    }
}

void vphone_hv_qos_summary(char *buf, size_t cap) {
    if (!buf || cap == 0) return;
    vphone_hv_qos_topology_t t = vphone_hv_qos_get_topology();
    const char *env = getenv("VPHONE_HV_VCPU_QOS");
    if (env && env[0] && strcmp(env, "auto") != 0) {
        snprintf(buf, cap, "override(%s)", env);
        return;
    }
    char tiers[64] = {0};
    size_t off = 0;
    if (t.n_super > 0U)
        off += (size_t)snprintf(tiers + off, sizeof(tiers) - off, "%sS:%u", off ? "," : "", t.n_super);
    if (t.n_perf > 0U)
        off += (size_t)snprintf(tiers + off, sizeof(tiers) - off, "%sP:%u", off ? "," : "", t.n_perf);
    if (t.n_eff > 0U)
        off += (size_t)snprintf(tiers + off, sizeof(tiers) - off, "%sE:%u", off ? "," : "", t.n_eff);
    snprintf(buf, cap, "auto(%s)", tiers[0] ? tiers : "generic");
}
