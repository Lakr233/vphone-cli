#pragma once

#import "vphone_hv_avp_accel.h"

#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <stdatomic.h>

#define VIRTIO_F_VERSION_1              (1ULL << 32)
#define AVP_CLASS_PROC_ACCEL            0x120000U

typedef struct {
    _Atomic uint64_t vt_reqs;
    _Atomic uint64_t vt_notifs;
    _Atomic uint64_t vt_subs;
    _Atomic uint64_t vt_errs;
    _Atomic uint64_t scaler_op1;
    _Atomic uint64_t scaler_op2;
    _Atomic uint64_t scaler_errs;
} vphone_avp_int_stats_t;

extern vphone_avp_int_stats_t vphone_avp_int_stats;

id           vphone_avp_int_get_iosurface_host_device(const vphone_pg_bridge_t *pg);
IOSurfaceRef vphone_avp_int_retain_surface(id ioSurfaceDev, uint64_t mapping_id);
