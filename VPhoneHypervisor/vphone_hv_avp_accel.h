#pragma once

#include "vphone_hv.h"
#include "vphone_hv_periph.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint64_t vt_reqs;
    uint64_t vt_notifs;
    uint64_t vt_subs;
    uint64_t vt_errs;
    uint64_t scaler_op1;
    uint64_t scaler_op2;
    uint64_t scaler_errs;
} vphone_avp_accel_stats_t;

/* Attach Apple Paravirtualized VideoToolbox (0x1a03106b, class 0x120000, 2 VQs) at slot 9.
 * `pg` must already be created so PGIOSurfaceHostDevice is active.
 * Returns 0 on success, -1 if unavailable on this host (non-fatal). */
int  vphone_pci_attach_avp_videotoolbox(vphone_pci_bus_t *bus, const vphone_pg_bridge_t *pg);

/* Attach Apple Paravirtualized M2 Scaler (0x1a0b106b, class 0x120000, 4 VQs) at slot 10.
 * `pg` is used to translate guest IOSurface mapping IDs for op=2 transforms.
 * Returns 0 on success, -1 if unavailable on this host (non-fatal). */
int  vphone_pci_attach_avp_scaler(vphone_pci_bus_t *bus, const vphone_pg_bridge_t *pg);

/* Diagnostics counters */
void vphone_avp_accel_get_stats(vphone_avp_accel_stats_t *out);
void vphone_avp_accel_reset_stats(void);

#ifdef __cplusplus
}
#endif
