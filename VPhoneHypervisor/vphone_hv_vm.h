#pragma once

#include <Hypervisor/Hypervisor.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static inline bool vphone_hv_sep_park_enabled(void) {
    const char *opt = getenv("VPHONE_HV_SEP_PARK");
    return opt && strcmp(opt, "1") == 0;
}

/* With parking enabled a boot can coincide with a burst of SEP wakeups.
 * Give those workers priority (they retry at 2 ms). Bound initial allocation
 * well inside the parent's 3 s snapshot wait, including the AP/SEP race.
 * Leave all other errors and non-parking startup behaviour unchanged. */
static inline hv_return_t vphone_hv_create_initial_vm(hv_return_t (*create)(hv_vm_config_t), bool parking) {
    hv_return_t rc = create(NULL);
    if (!parking || rc != HV_NO_RESOURCES) return rc;
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 1200000000ULL;
    do {
        usleep(15000);
        rc = create(NULL);
    } while (rc == HV_NO_RESOURCES && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline);
    return rc;
}
