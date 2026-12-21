#include "../vphone_hv_qos.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>

static void check_vcpu(const vphone_hv_qos_topology_t *topo, const char *env,
                       uint32_t cpu, bool exp_apply, qos_class_t exp_cls,
                       int exp_rel, const char *exp_tier) {
    qos_class_t cls = QOS_CLASS_UNSPECIFIED;
    int rel = 99;
    const char *tier = NULL;
    bool ok = vphone_hv_qos_select_vcpu_for_topology(topo, env, cpu, &cls, &rel, &tier);
    assert(ok == exp_apply);
    assert(cls == exp_cls);
    assert(rel == exp_rel);
    assert(tier != NULL && strcmp(tier, exp_tier) == 0);
}

int main(void) {
    /* 1. Apple M3 Ultra: 20P + 8E */
    const vphone_hv_qos_topology_t m3u = { .total_cpus = 28, .n_levels = 2, .n_super = 0, .n_perf = 20, .n_eff = 8 };
    for (uint32_t c = 0; c < 8; c++)
        check_vcpu(&m3u, NULL, c, true, QOS_CLASS_USER_INTERACTIVE, 0, "P");
    check_vcpu(&m3u, NULL, 19, true, QOS_CLASS_USER_INTERACTIVE, 0, "P");
    check_vcpu(&m3u, NULL, 20, true, QOS_CLASS_USER_INITIATED, -8, "E-spill");

    /* 2. Apple M4: 4P + 6E */
    const vphone_hv_qos_topology_t m4 = { .total_cpus = 10, .n_levels = 2, .n_super = 0, .n_perf = 4, .n_eff = 6 };
    for (uint32_t c = 0; c < 4; c++)
        check_vcpu(&m4, NULL, c, true, QOS_CLASS_USER_INTERACTIVE, 0, "P");
    for (uint32_t c = 4; c < 8; c++)
        check_vcpu(&m4, NULL, c, true, QOS_CLASS_USER_INITIATED, -8, "E-spill");

    /* 3. Apple M5 Pro: 6S + 12P */
    const vphone_hv_qos_topology_t m5p = { .total_cpus = 18, .n_levels = 2, .n_super = 6, .n_perf = 12, .n_eff = 0 };
    for (uint32_t c = 0; c < 6; c++)
        check_vcpu(&m5p, NULL, c, true, QOS_CLASS_USER_INTERACTIVE, 0, "S");
    for (uint32_t c = 6; c < 18; c++)
        check_vcpu(&m5p, NULL, c, true, QOS_CLASS_USER_INTERACTIVE, -8, "P");

    /* 4. Apple M6: 2S + 4P + 6E */
    const vphone_hv_qos_topology_t m6 = { .total_cpus = 12, .n_levels = 3, .n_super = 2, .n_perf = 4, .n_eff = 6 };
    for (uint32_t c = 0; c < 2; c++)
        check_vcpu(&m6, NULL, c, true, QOS_CLASS_USER_INTERACTIVE, 0, "S");
    for (uint32_t c = 2; c < 6; c++)
        check_vcpu(&m6, NULL, c, true, QOS_CLASS_USER_INTERACTIVE, -8, "P");
    for (uint32_t c = 6; c < 8; c++)
        check_vcpu(&m6, NULL, c, true, QOS_CLASS_USER_INITIATED, -8, "E-spill");

    /* 5. Environment overrides */
    check_vcpu(&m6, "off", 0, false, QOS_CLASS_UNSPECIFIED, 0, "inherit");
    check_vcpu(&m6, "inherit", 0, false, QOS_CLASS_UNSPECIFIED, 0, "inherit");
    check_vcpu(&m6, "utility", 0, true, QOS_CLASS_UTILITY, 0, "util");
    check_vcpu(&m6, "user_interactive", 7, true, QOS_CLASS_USER_INTERACTIVE, 0, "ux");
    check_vcpu(&m6, "auto", 0, true, QOS_CLASS_USER_INTERACTIVE, 0, "S");
    check_vcpu(&m6, "auto", 2, true, QOS_CLASS_USER_INTERACTIVE, -8, "P");
    check_vcpu(&m6, "auto", 6, true, QOS_CLASS_USER_INITIATED, -8, "E-spill");

    /* 6. Live host topology query sanity */
    vphone_hv_qos_topology_t live = vphone_hv_qos_get_topology();
    assert(live.total_cpus >= 1U);
    assert(live.n_super + live.n_perf + live.n_eff >= 1U);
    char summary[64] = {0};
    vphone_hv_qos_summary(summary, sizeof(summary));
    assert(summary[0] != '\0');
    printf("QoSTests passed (live host: %s, total=%u S=%u P=%u E=%u)\n",
           summary, live.total_cpus, live.n_super, live.n_perf, live.n_eff);
    return 0;
}
