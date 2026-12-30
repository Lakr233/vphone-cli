#define _DARWIN_C_SOURCE
#include "vphone_hv_qos.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <pthread.h>
#include <stdio.h>
#include <time.h>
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
        } else if (!strcmp(env_override, "vphoned")) {
            qc = QOS_CLASS_DEFAULT; tier = "vphoned";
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

/* The vsock worker owns the expiry timer. An override can reach a vCPU
 * inside hv_vcpu_run, even before its next exit. Registration and teardown
 * share this lock with the timer so we never boost a recycled pthread. */
static pthread_mutex_t g_activity_lock = PTHREAD_MUTEX_INITIALIZER;
static vphone_hv_qos_activity_t *g_participants;
static uint64_t g_interactive_until;
static pthread_cond_t g_idle_cv = PTHREAD_COND_INITIALIZER;
static bool g_idle_waiting;
static uint64_t g_idle_after;
static int g_preview_wake_fd = -1;
static uint64_t g_preview_ns;
static const uint64_t kMaxReplyWait = 5800ULL * 1000000ULL;

bool vphone_hv_qos_tracks_vphoned(void) {
    const char *env = getenv("VPHONE_HV_VCPU_QOS");
    return env && !strcmp(env, "vphoned");
}

static void set_interactive(vphone_hv_qos_activity_t *entry, bool enable) {
    if (enable && !entry->override) {
        entry->override = pthread_override_qos_class_start_np(entry->thread, QOS_CLASS_USER_INTERACTIVE, 0);
    } else if (!enable && entry->override) {
        (void)pthread_override_qos_class_end_np(entry->override);
        entry->override = NULL;
    }
}

void vphone_hv_qos_register_vcpu(vphone_hv_qos_activity_t *entry) {
    pthread_mutex_lock(&g_activity_lock);
    entry->thread = pthread_self();
    entry->next = g_participants;
    g_participants = entry;
    if (g_interactive_until > clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) set_interactive(entry, true);
    pthread_mutex_unlock(&g_activity_lock);
}

void vphone_hv_qos_unregister_vcpu(vphone_hv_qos_activity_t *entry) {
    pthread_mutex_lock(&g_activity_lock);
    vphone_hv_qos_activity_t **p = &g_participants;
    while (*p && *p != entry) p = &(*p)->next;
    if (*p) *p = entry->next;
    set_interactive(entry, false);
    pthread_mutex_unlock(&g_activity_lock);
}

/* A short metadata poll should not leave a dense pool of animated guests
 * running unrestricted. Only a restored single-vCPU guest with a <6% idle
 * target uses the shorter RPC window; preview bursts keep their full timer. */
static bool dense_locked(void) {
    return g_preview_wake_fd >= 0 && g_participants && !g_participants->next && g_participants->dense;
}

static uint64_t request_window_locked(void) {
    return (dense_locked() ? 25ULL : 380ULL) * 1000000ULL;
}

static void defer_idle_locked(void) {
    /* The first reply can acknowledge an input before the app draws it.
     * Keep the vCPU runnable briefly after dropping its QoS override. */
    g_idle_after = g_interactive_until + (dense_locked() ? 250ULL : 1700ULL) * 1000000ULL;
    if (g_idle_waiting) pthread_cond_signal(&g_idle_cv);
}

static void extend_locked(uint64_t now, uint64_t duration_ns) {
    uint64_t until = now + duration_ns;
    if (until > g_interactive_until) g_interactive_until = until;
    defer_idle_locked();
    for (vphone_hv_qos_activity_t *e = g_participants; e; e = e->next) set_interactive(e, true);
}

static uint64_t boost_request(void) {
    pthread_mutex_lock(&g_activity_lock);
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    extend_locked(now, request_window_locked());
    pthread_mutex_unlock(&g_activity_lock);
    return now;
}

static unsigned policy_value(const char *name, unsigned max) {
    const char *value = getenv(name);
    if (!value || !*value || strspn(value, "0123456789") != strlen(value)) return 0;
    unsigned long parsed = strtoul(value, NULL, 10);
    return parsed <= max ? (unsigned)parsed : 0;
}

static uint64_t policy_ns(const char *name, unsigned max_ms) {
    return policy_value(name, max_ms) * 1000000ULL;
}

bool vphone_hv_qos_init_idle(vphone_hv_idle_budget_t *budget) {
    const char *name = "VPHONE_HV_VPHONED_IDLE_CPU_PERCENT";
    const char *value = getenv(name);
    /* Dense animation pools can use half-percent steps below 6%. */
    unsigned rate = value && value[0] >= '2' && value[0] <= '5' && !strcmp(value + 1, ".5")
        ? (unsigned)(value[0] - '0') * 10U + 5U : policy_value(name, 50) * 10U;
    if (rate < 20 || !policy_value("VPHONE_HV_VPHONED_PREVIEW_MS", 5000)) return false;
    *budget = (vphone_hv_idle_budget_t){
        .permille = rate,
        .next_sample = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 6000000000ULL,
    };
    return true;
}

/* Both clocks count nanoseconds. Ignore isolated CPU bursts. Use a lower
 * threshold for small targets so a paced vCPU does not keep falling below
 * the gate, running unrestricted and then hitting the gate again.
 * Keep at most 1 ms of unused CPU time and two maximum waits of debt. */
uint64_t vphone_hv_qos_idle_delay(vphone_hv_idle_budget_t *b, uint64_t now, uint64_t cpu) {
    if (!b->permille || now < b->next_sample) return 0;
    uint64_t elapsed = now - b->window_start;
    if (!b->window_start || elapsed >= 1000000000ULL) {
        unsigned threshold = b->permille < 60 ? b->permille / 10 - 1 : 5;
        b->sustained = b->window_start && elapsed < 2200000000ULL &&
            cpu > b->window_cpu && cpu - b->window_cpu >= elapsed * threshold / 100;
        b->window_start = now;
        b->window_cpu = cpu;
    }
    if (!b->sustained) {
        b->debt_ns = 0;
        b->last_sample = 0;
        b->next_sample = now + 75000000ULL;
        return 0;
    }
    uint64_t wall_delta = now - b->last_sample;
    uint64_t cpu_delta = cpu - b->last_cpu;
    if (!b->last_sample || wall_delta > 500000000ULL || cpu_delta > 1000000000ULL) {
        b->debt_ns = 0;
    } else {
        b->debt_ns += (int64_t)cpu_delta - (int64_t)(wall_delta * b->permille / 1000);
        int64_t limit = (int64_t)b->permille * 24000;
        if (b->debt_ns > limit) b->debt_ns = limit;
        if (b->debt_ns < -1000000) b->debt_ns = -1000000;
    }
    b->last_sample = now;
    b->last_cpu = cpu;
    int64_t delay = b->debt_ns * 1000 / b->permille;
    if (delay < 4000000) return 0;
    return delay < 12000000 ? (uint64_t)delay : 12000000ULL;
}

/* Leave paused video, static displays and a stalled compositor at full
 * speed. Recheck later, without trying to collect skipped CPU time. */
bool vphone_hv_qos_idle_motion(vphone_hv_idle_budget_t *b, uint64_t now, uint64_t frame) {
    if (now < b->next_sample) return false;
    /* A restored frame count alone is not evidence of animation. On a
     * small target wait for progress before starting the longer timeout. */
    bool dense = b->permille < 60;
    if (dense && !b->frame_check) {
        b->frame_count = frame;
        b->frame_check = b->next_sample = now + 75000000ULL;
        return false;
    }
    if (now < b->frame_check) return true;
    b->frame_check = now + 22000000ULL;
    if (frame != b->frame_count) {
        b->frame_count = frame;
        b->frame_time = now;
    } else if ((dense && !b->frame_time) || now - b->frame_time >= (dense ? 3800000000ULL : 250000000ULL)) {
        b->next_sample = now + 800000000ULL;
        b->last_sample = 0;
        b->debt_ns = 0;
        return false;
    }
    return true;
}

/* Sample between VM exits. The same lock guards activity and the timed
 * wait so a request or display subscription cannot miss the wakeup. */
void vphone_hv_qos_pace_idle(vphone_hv_idle_budget_t *b, uint64_t frame) {
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (!vphone_hv_qos_idle_motion(b, now, frame)) return;
    pthread_mutex_lock(&g_activity_lock);
    if (now < g_idle_after || g_preview_wake_fd < 0) {
        b->next_sample = g_idle_after;
        b->last_sample = 0;
        b->debt_ns = 0;
    } else {
        uint64_t cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
        uint64_t delay = cpu ? vphone_hv_qos_idle_delay(b, now, cpu) : 0;
        if (delay) {
            struct timespec wait = { .tv_nsec = (long)delay };
            g_idle_waiting = true;
            (void)pthread_cond_timedwait_relative_np(&g_idle_cv, &g_activity_lock, &wait);
            g_idle_waiting = false;
        }
    }
    pthread_mutex_unlock(&g_activity_lock);
}

void vphone_hv_qos_register_preview(int wake_fd) {
    uint64_t ns = policy_ns("VPHONE_HV_VPHONED_PREVIEW_MS", 5000UL);
    int flags = ns ? fcntl(wake_fd, F_GETFL, 0) : -1;
    pthread_mutex_lock(&g_activity_lock);
    g_preview_ns = ns;
    g_preview_wake_fd = flags >= 0 && (flags & O_NONBLOCK) ? wake_fd : -1;
    pthread_mutex_unlock(&g_activity_lock);
}

/* A subscriber can arrive while poll is waiting indefinitely. Wake the
 * worker on the first frame of a burst. An existing deadline already
 * bounds poll, so subsequent frames only renew that deadline in memory.
 * The worker detaches the pipe under this lock before PCI closes it. */
void vphone_hv_qos_note_preview(void) {
    pthread_mutex_lock(&g_activity_lock);
    if (g_preview_wake_fd >= 0) {
        bool armed = g_interactive_until != 0;
        if (!armed) {
            const uint8_t wake = 1;
            ssize_t rc = write(g_preview_wake_fd, &wake, sizeof(wake));
            armed = rc == 1 || (rc < 0 && errno == EAGAIN);
        }
        if (armed) extend_locked(clock_gettime_nsec_np(CLOCK_UPTIME_RAW), g_preview_ns);
    }
    pthread_mutex_unlock(&g_activity_lock);
}

uint64_t vphone_hv_qos_note_request(uint32_t guest_port) {
    if (guest_port != 1339U) return 0;
    return boost_request() + kMaxReplyWait;
}

/* Limit an existing poll timeout (negative means infinite). Reuse the
 * worker's poll loop to end overrides without adding an idle thread. */
int vphone_hv_qos_poll_timeout(int timeout_ms, uint64_t reply_deadline, bool stopping) {
    pthread_mutex_lock(&g_activity_lock);
    if (stopping) {
        g_preview_wake_fd = -1;
        g_idle_after = 0;
        if (g_idle_waiting) pthread_cond_signal(&g_idle_cv);
    }
    if (g_interactive_until) {
        const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        /* Slow launches and AX queries can outlive the first window. Recheck
         * pending replies at each expiry, with a hard limit for silent peers. */
        if (!stopping && now >= g_interactive_until && now < reply_deadline) {
            g_interactive_until = now + request_window_locked();
            if (g_interactive_until > reply_deadline) g_interactive_until = reply_deadline;
            defer_idle_locked();
        }
        if (stopping || now >= g_interactive_until) {
            g_interactive_until = 0;
            for (vphone_hv_qos_activity_t *e = g_participants; e; e = e->next) set_interactive(e, false);
        } else {
            int remain = (int)((g_interactive_until - now + 999999ULL) / 1000000ULL);
            if (timeout_ms < 0 || remain < timeout_ms) timeout_ms = remain;
        }
    }
    pthread_mutex_unlock(&g_activity_lock);
    return timeout_ms;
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
