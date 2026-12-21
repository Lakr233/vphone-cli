#ifndef VPHONE_HV_QOS_H
#define VPHONE_HV_QOS_H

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

/* Apply role-appropriate QoS class to a non-vCPU VMM worker pthread. */
void vphone_hv_qos_apply_role(vphone_hv_qos_role_t role);

/* Format a concise telemetry summary, e.g. "auto(S:2,P:4,E:6)" or "override(utility)". */
void vphone_hv_qos_summary(char *buf, size_t cap);

#endif /* VPHONE_HV_QOS_H */
