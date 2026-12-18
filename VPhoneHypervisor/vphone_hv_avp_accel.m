#import "vphone_hv_avp_accel_internal.h"

#import <objc/message.h>
#import <objc/runtime.h>

/* ---------- Global Diagnostic Counters ---------- */
vphone_avp_int_stats_t vphone_avp_int_stats = {0};

void vphone_avp_accel_get_stats(vphone_avp_accel_stats_t *out) {
    if (!out) return;
    out->vt_reqs     = atomic_load_explicit(&vphone_avp_int_stats.vt_reqs, memory_order_relaxed);
    out->vt_notifs   = atomic_load_explicit(&vphone_avp_int_stats.vt_notifs, memory_order_relaxed);
    out->vt_subs     = atomic_load_explicit(&vphone_avp_int_stats.vt_subs, memory_order_relaxed);
    out->vt_errs     = atomic_load_explicit(&vphone_avp_int_stats.vt_errs, memory_order_relaxed);
    out->scaler_op1  = atomic_load_explicit(&vphone_avp_int_stats.scaler_op1, memory_order_relaxed);
    out->scaler_op2  = atomic_load_explicit(&vphone_avp_int_stats.scaler_op2, memory_order_relaxed);
    out->scaler_errs = atomic_load_explicit(&vphone_avp_int_stats.scaler_errs, memory_order_relaxed);
}

void vphone_avp_accel_reset_stats(void) {
    atomic_store_explicit(&vphone_avp_int_stats.vt_reqs, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&vphone_avp_int_stats.vt_notifs, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&vphone_avp_int_stats.vt_subs, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&vphone_avp_int_stats.vt_errs, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&vphone_avp_int_stats.scaler_op1, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&vphone_avp_int_stats.scaler_op2, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&vphone_avp_int_stats.scaler_errs, 0ULL, memory_order_relaxed);
}

/* ---------- Shared PGIOSurfaceHostDevice Helper ---------- */
id vphone_avp_int_get_iosurface_host_device(const vphone_pg_bridge_t *pg) {
    Class cls = NSClassFromString(@"PGIOSurfaceHostDevice");
    SEL sel = NSSelectorFromString(@"ioSurfaceHostDevice");
    if (cls && [cls respondsToSelector:sel]) {
        id dev = ((id (*)(id, SEL))objc_msgSend)(cls, sel);
        if (dev) return dev;
    }
    if (pg) {
        void *raw = vphone_pg_get_iosurface_host_device(pg);
        if (raw) return (__bridge id)raw;
    }
    return nil;
}

IOSurfaceRef vphone_avp_int_retain_surface(id ioSurfaceDev, uint64_t mapping_id) {
    if (!ioSurfaceDev || mapping_id == 0ULL) return NULL;
    SEL sel = NSSelectorFromString(@"retainSurfaceWithMappingID:");
    if (![ioSurfaceDev respondsToSelector:sel]) return NULL;
    return ((IOSurfaceRef (*)(id, SEL, uint64_t))objc_msgSend)(ioSurfaceDev, sel, mapping_id);
}
