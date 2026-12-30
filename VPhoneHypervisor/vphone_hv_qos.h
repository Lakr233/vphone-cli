#ifndef VPHONE_HV_QOS_H
#define VPHONE_HV_QOS_H

#include <pthread.h>
#include <pthread/qos.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/*
 * Topology-aware Apple Silicon S / P / E core-tier QoS scheduler.
 *
 * Queries sysctl hw.nperflevels / hw.perflevel<i>.{name,physicalcpu} once per
 * process and clears any inherited PRIO_DARWIN_BG daemon clamp so AP vCPUs,
 * fast VirtIO I/O workers, and auxiliary polling threads (SEP, watchdog, stdin,
 * GDB) land on their intended Super (S), Performance (P), and Efficiency (E)
 * clusters under Darwin's XNU AMP / Edge scheduler.
 */

typedef struct {
    uint32_t total_cpus;
    uint32_t n_levels;
    uint32_t n_super;
    uint32_t n_perf;
    uint32_t n_eff;
} vphone_hv_qos_topology_t;

typedef enum {
    VPHONE_HV_QOS_ROLE_PRIMARY_COMPUTE = 0, /* Primary S/P core benchmark or cpu0 */
    VPHONE_HV_QOS_ROLE_IO_FAST         = 1, /* VirtIO-blk, vsock, net, fs, USB */
    VPHONE_HV_QOS_ROLE_AUX_EFFICIENCY  = 2, /* SEP vCPU/events, watchdog, stdin, GDB */
} vphone_hv_qos_role_t;

/* Clear inherited PRIO_DARWIN_BG and cache host S/P/E core topology. */
void vphone_hv_qos_init_process(void);

/* Return cached host S/P/E topology (initializes lazily if needed). */
vphone_hv_qos_topology_t vphone_hv_qos_get_topology(void);

/*
 * Pure policy function (testable across synthetic topologies):
 * maps (topology, env_override, cpu_id) -> (qos_class_t, relative_priority, tier_tag).
 * Returns false if scheduling should be left untouched (VPHONE_HV_VCPU_QOS=off|inherit).
 */
bool vphone_hv_qos_select_vcpu_for_topology(
    const vphone_hv_qos_topology_t *topo,
    const char *env_override,
    uint32_t cpu_id,
    qos_class_t *out_cls,
    int *out_rel,
    const char **out_tier);

/* Apply the selected S/P/E QoS class to the current AP vCPU pthread. */
void vphone_hv_qos_apply_vcpu(uint32_t cpu_id);

/* With VPHONE_HV_VCPU_QOS=vphoned, only the AP threads of the guest
 * handling a control request temporarily run at interactive QoS. */
typedef struct vphone_hv_qos_activity {
    struct vphone_hv_qos_activity *next;
    pthread_t thread;
    pthread_override_t override;
    bool dense;
} vphone_hv_qos_activity_t;

/* Owned by a single restored vCPU. The idle budget is independent of guest
 * clocks and never changes the guest's CPU topology or the VMM's timers. */
typedef struct {
    unsigned permille;
    uint64_t frame_count, frame_time, frame_check;
    bool sustained;
    int64_t debt_ns;
    uint64_t next_sample, window_start, window_cpu, last_sample, last_cpu;
} vphone_hv_idle_budget_t;

bool vphone_hv_qos_init_idle(vphone_hv_idle_budget_t *budget);
uint64_t vphone_hv_qos_idle_delay(vphone_hv_idle_budget_t *budget, uint64_t now, uint64_t cpu);
bool vphone_hv_qos_idle_motion(vphone_hv_idle_budget_t *budget, uint64_t now, uint64_t frame);
void vphone_hv_qos_pace_idle(vphone_hv_idle_budget_t *budget, uint64_t frame);

bool vphone_hv_qos_tracks_vphoned(void);
void vphone_hv_qos_register_vcpu(vphone_hv_qos_activity_t *entry);
void vphone_hv_qos_unregister_vcpu(vphone_hv_qos_activity_t *entry);
/* A nonblocking pipe owned by the vsock worker until its final poll. */
void vphone_hv_qos_register_preview(int wake_fd);
void vphone_hv_qos_note_preview(void);
/* Returns an uptime deadline in ns for a pending control reply, or zero. */
uint64_t vphone_hv_qos_note_request(uint32_t guest_port);
int vphone_hv_qos_poll_timeout(int timeout_ms, uint64_t reply_deadline, bool stopping);

/* Apply role-appropriate QoS class to a non-vCPU VMM worker pthread. */
void vphone_hv_qos_apply_role(vphone_hv_qos_role_t role);

/* Format a concise telemetry summary, e.g. "auto(S:2,P:4,E:6)" or "override(utility)". */
void vphone_hv_qos_summary(char *buf, size_t cap);

#endif /* VPHONE_HV_QOS_H */
