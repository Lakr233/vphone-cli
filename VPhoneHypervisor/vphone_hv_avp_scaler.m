#include "vphone_hv_qos.h"
#include "vphone_hv_snap.h"
#import "vphone_hv_avp_accel_internal.h"

#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#import <pthread.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>

#define SCALER_F_BULK_ATTACHMENTS       (1ULL << 0)

#define SCALER_QUEUES                   4U
#define SCALER_MAX_REQ_BYTES            (1U << 20)
#define SCALER_CAP_MAX_LEN              0x298ULL
#define SCALER_OP2_MIN_LEN_BASE         0x610U
#define SCALER_OP2_BULK_TAIL_LEN        0x400U
#define SCALER_OP2_MIN_LEN_BULK         (SCALER_OP2_MIN_LEN_BASE + SCALER_OP2_BULK_TAIL_LEN)
#define SCALER_AUX_PAIRS                4U
#define SCALER_AUX_IN_MAX_BYTES         0xbd20U
#define SCALER_AUX_OUT_MAX_BYTES        0x1008U
#define SCALER_AUX_SG_MAX_ENTRIES       8U
#define SCALER_AUX_SG_TABLE_SIZE        0x88U

/* ---------- Dynamic Symbol Loader (Zero Private Link-Time Dependencies) ---------- */
typedef int32_t (*iosfc_accel_create_fn)(CFAllocatorRef allocator,
                                         CFDictionaryRef properties,
                                         CFTypeRef *accelOut);
typedef int32_t (*iosfc_accel_paravirt_fn)(CFTypeRef accel,
                                           void *buf,
                                           size_t len);

static struct {
    iosfc_accel_create_fn   create;
    iosfc_accel_paravirt_fn paravirt_process;
    bool                    ready;
} g_scaler_syms;

static bool avp_load_scaler_syms(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/IOSurfaceAccelerator.framework/IOSurfaceAccelerator", RTLD_LAZY);
        if (!h) return;
        g_scaler_syms.create           = (iosfc_accel_create_fn)dlsym(h, "IOSurfaceAcceleratorCreate");
        g_scaler_syms.paravirt_process = (iosfc_accel_paravirt_fn)dlsym(h, "IOSurfaceAcceleratorParavirtProcessGuestData");
        g_scaler_syms.ready = g_scaler_syms.create && g_scaler_syms.paravirt_process;
    });
    return g_scaler_syms.ready;
}

/* ==========================================================================
 * Paravirtualized M2 Scaler (AvpM2ScalerDevice — 0x1a0b106b, 4 VQs)
 * ========================================================================== */

typedef struct {
    vphone_pci_dev_t         *pci_dev;
    CFTypeRef                 accel;
    uint32_t                  cfg_version;
    /* Waits for the Mac's scaler, so that the vCPU that rang the doorbell goes back to the guest at once. */
    pthread_t                 worker;
    pthread_mutex_t           wake_lock;
    pthread_cond_t            wake_cv;
    bool                      kicked, stop;
    pthread_mutex_t           request_lock; /* held from taking a request to answering it */
} avp_scaler_ctx_t;

typedef struct __attribute__((packed)) {
    uint64_t gpa;
    uint32_t len;
    uint32_t pad;
} scaler_sg_seg_t;

typedef struct __attribute__((packed)) {
    scaler_sg_seg_t segs[SCALER_AUX_SG_MAX_ENTRIES];
    uint32_t        count;
    uint32_t        pad;
} scaler_sg_table_t;

_Static_assert(sizeof(scaler_sg_table_t) == SCALER_AUX_SG_TABLE_SIZE,
               "scaler_sg_table_t size mismatch");

static bool scaler_gather_sg(vphone_pci_dev_t *dev, const uint8_t *table_ptr,
                             uint8_t *dst, uint32_t dst_len) {
    scaler_sg_table_t tbl;
    memcpy(&tbl, table_ptr, sizeof(tbl));
    if (tbl.count > SCALER_AUX_SG_MAX_ENTRIES) return false;
    uint32_t off = 0U;
    for (uint32_t i = 0U; i < tbl.count; i++) {
        uint32_t slen = tbl.segs[i].len;
        if (slen == 0U) continue;
        if (slen > dst_len - off) return false;
        void *hva = vphone_pci_gpa_to_hva(dev, tbl.segs[i].gpa, slen);
        if (!hva) return false;
        memcpy(dst + off, hva, slen);
        off += slen;
    }
    return true;
}

static bool scaler_scatter_sg(vphone_pci_dev_t *dev, const uint8_t *table_ptr,
                              const uint8_t *src, uint32_t src_len) {
    scaler_sg_table_t tbl;
    memcpy(&tbl, table_ptr, sizeof(tbl));
    if (tbl.count > SCALER_AUX_SG_MAX_ENTRIES) return false;
    uint32_t off = 0U;
    for (uint32_t i = 0U; i < tbl.count; i++) {
        uint32_t slen = tbl.segs[i].len;
        if (slen == 0U) continue;
        if (slen > src_len - off) return false;
        void *hva = vphone_pci_gpa_to_hva(dev, tbl.segs[i].gpa, slen);
        if (!hva) return false;
        memcpy(hva, src + off, slen);
        off += slen;
    }
    return true;
}

static void scaler_clear_aux_ptrs(uint8_t *buf, size_t len) {
    if (len < 0x1b8U) return;
    uint64_t zero = 0ULL;
    for (uint32_t p = 0U; p < SCALER_AUX_PAIRS; p++) {
        size_t base = 0x118U + (size_t)p * 0x28U;
        memcpy(buf + base + 0x08U, &zero, 8U); /* input host ptr */
        memcpy(buf + base + 0x18U, &zero, 8U); /* output host ptr (base + 0x14 + 0x04) */
    }
}

static void scaler_handle_op1(vphone_pci_dev_t *dev, avp_scaler_ctx_t *ctx,
                              uint8_t *buf, uint32_t len) {
    /* Op 1 intentionally populates the host IOSurfaceAccelerator capability struct
     * (IOSurfaceAcceleratorCapabilitiesDict in guest ioreg): guest AppleM2ScalerCSCDriver /
     * AppleM2ScalerParavirtDriver requires matching hardware parameters (LUT sizes, scaler
     * version, format masks) to encode op 2 transform requests, matching Virtualization.framework. */
    if (len < 0x20U) {
        atomic_fetch_add_explicit(&vphone_avp_int_stats.scaler_errs, 1ULL, memory_order_relaxed);
        return;
    }
    uint64_t cap_gpa = 0ULL, cap_len = 0ULL;
    memcpy(&cap_gpa, buf + 0x08U, 8U);
    memcpy(&cap_len, buf + 0x18U, 8U);

    uint64_t map_len = (cap_len > SCALER_CAP_MAX_LEN) ? SCALER_CAP_MAX_LEN : cap_len;
    void *hva = (map_len > 0ULL) ? vphone_pci_gpa_to_hva(dev, cap_gpa, map_len) : NULL;
    if (!hva) {
        memset(buf + 0x10U, 0, 8U);
        atomic_fetch_add_explicit(&vphone_avp_int_stats.scaler_errs, 1ULL, memory_order_relaxed);
        return;
    }

    uint64_t hva_val = (uint64_t)(uintptr_t)hva;
    memcpy(buf + 0x10U, &hva_val, 8U);
    int32_t rc = g_scaler_syms.paravirt_process(ctx->accel, buf, len);
    /* Never leak host pointer back into guest memory. */
    memset(buf + 0x10U, 0, 8U);

    atomic_fetch_add_explicit(&vphone_avp_int_stats.scaler_op1, 1ULL, memory_order_relaxed);
    if (rc != 0) {
        atomic_fetch_add_explicit(&vphone_avp_int_stats.scaler_errs, 1ULL, memory_order_relaxed);
    }
}

static void scaler_handle_op2(vphone_pci_dev_t *dev, avp_scaler_ctx_t *ctx,
                              uint8_t *buf, uint32_t len) {
    bool has_bulk_feat = (vphone_pci_dev_driver_features(dev) & SCALER_F_BULK_ATTACHMENTS) != 0ULL;
    size_t min_len = has_bulk_feat ? SCALER_OP2_MIN_LEN_BULK : SCALER_OP2_MIN_LEN_BASE;
    if (len < min_len) {
        atomic_fetch_add_explicit(&vphone_avp_int_stats.scaler_errs, 1ULL, memory_order_relaxed);
        return;
    }

    bool has_bulk_tail = ((size_t)len >= SCALER_OP2_MIN_LEN_BULK);
    size_t tail_off = has_bulk_tail ? ((size_t)len - SCALER_OP2_BULK_TAIL_LEN) : (size_t)len;
    uint64_t src_mid = 0ULL, dst_mid = 0ULL;
    memcpy(&src_mid, buf + tail_off - 0x458U, 8U);
    memcpy(&dst_mid, buf + tail_off - 0x450U, 8U);
    bool has_aux = (buf[tail_off - 0x08U] & 1U) != 0U;

    IOSurfaceRef src_surf = NULL, dst_surf = NULL;
    @autoreleasepool {
        id ioDev = (__bridge_transfer id)vphone_hv_copy_current_iosurface_host_device();
        if (ioDev) {
            if (src_mid != 0ULL) src_surf = vphone_avp_int_retain_surface(ioDev, src_mid);
            if (dst_mid != 0ULL) dst_surf = vphone_avp_int_retain_surface(ioDev, dst_mid);
            if (src_surf || src_mid != 0ULL) {
                uint32_t sid = src_surf ? IOSurfaceGetID(src_surf) : 0U;
                memcpy(buf + 0x08U, &sid, 4U);
            }
            if (dst_surf || dst_mid != 0ULL) {
                uint32_t did = dst_surf ? IOSurfaceGetID(dst_surf) : 0U;
                memcpy(buf + 0x0cU, &did, 4U);
            }
        }
    }

    uint8_t *in_bufs[SCALER_AUX_PAIRS] = {NULL, NULL, NULL, NULL};
    uint8_t *out_bufs[SCALER_AUX_PAIRS] = {NULL, NULL, NULL, NULL};
    uint32_t out_sizes[SCALER_AUX_PAIRS] = {0, 0, 0, 0};
    bool aux_ok = true;

    scaler_clear_aux_ptrs(buf, len);
    if (!has_aux) {
        memset(buf + tail_off - 0x448U, 0, SCALER_AUX_PAIRS * 2U * SCALER_AUX_SG_TABLE_SIZE);
    } else {
        for (uint32_t p = 0U; p < SCALER_AUX_PAIRS && aux_ok; p++) {
            size_t base = 0x118U + (size_t)p * 0x28U;
            size_t in_tbl_off  = tail_off - 0x448U + (size_t)(2U * p) * SCALER_AUX_SG_TABLE_SIZE;

            int32_t in_mode = 0, out_mode = 0;
            uint32_t in_size = 0U, out_size = 0U;
            memcpy(&in_mode,  buf + base + 0x00U, 4U);
            memcpy(&in_size,  buf + base + 0x10U, 4U);
            memcpy(&out_mode, buf + base + 0x14U, 4U);
            memcpy(&out_size, buf + base + 0x20U, 4U);

            if ((uint32_t)in_mode > 6U || in_size > SCALER_AUX_IN_MAX_BYTES ||
                (uint32_t)out_mode > 3U || out_size > SCALER_AUX_OUT_MAX_BYTES) {
                aux_ok = false;
                break;
            }
            if (in_mode > 0 && in_size > 0U) {
                in_bufs[p] = calloc(1U, in_size);
                if (!in_bufs[p] || !scaler_gather_sg(dev, buf + in_tbl_off, in_bufs[p], in_size)) {
                    aux_ok = false;
                    break;
                }
                uint64_t ptr_val = (uint64_t)(uintptr_t)in_bufs[p];
                memcpy(buf + base + 0x08U, &ptr_val, 8U);
            }
            if (out_mode > 0 && out_size > 0U) {
                out_bufs[p] = calloc(1U, out_size);
                if (!out_bufs[p]) {
                    aux_ok = false;
                    break;
                }
                out_sizes[p] = out_size;
                uint64_t ptr_val = (uint64_t)(uintptr_t)out_bufs[p];
                memcpy(buf + base + 0x18U, &ptr_val, 8U);
            }
        }
    }

    if (aux_ok) {
        int32_t rc = g_scaler_syms.paravirt_process(ctx->accel, buf, len);
        if (rc == 0 && has_aux) {
            for (uint32_t p = 0U; p < SCALER_AUX_PAIRS; p++) {
                if (!out_bufs[p] || out_sizes[p] == 0U) continue;
                size_t out_tbl_off = tail_off - 0x448U + (size_t)(2U * p + 1U) * SCALER_AUX_SG_TABLE_SIZE;
                if (!scaler_scatter_sg(dev, buf + out_tbl_off, out_bufs[p], out_sizes[p])) {
                    atomic_fetch_add_explicit(&vphone_avp_int_stats.scaler_errs, 1ULL, memory_order_relaxed);
                }
            }
        }
        atomic_fetch_add_explicit(&vphone_avp_int_stats.scaler_op2, 1ULL, memory_order_relaxed);
        if (rc != 0) {
            atomic_fetch_add_explicit(&vphone_avp_int_stats.scaler_errs, 1ULL, memory_order_relaxed);
        }
    } else {
        atomic_fetch_add_explicit(&vphone_avp_int_stats.scaler_errs, 1ULL, memory_order_relaxed);
    }

    /* Always wipe host pointers and host WindowServer IOSurfaceIDs before returning buffer to guest. */
    memset(buf + 0x08U, 0, 8U);
    scaler_clear_aux_ptrs(buf, len);
    for (uint32_t p = 0U; p < SCALER_AUX_PAIRS; p++) {
        free(in_bufs[p]);
        free(out_bufs[p]);
    }
    if (src_surf) CFRelease(src_surf);
    if (dst_surf) CFRelease(dst_surf);
}

static bool scaler_answer_next(vphone_pci_dev_t *dev, uint16_t qid, avp_scaler_ctx_t *ctx) {
    uint8_t sbuf[4096] = {0};
    uint16_t head = 0U;
    vphone_vq_chain_t chain;
    if (!vphone_vq_pop(dev, qid, &head, &chain)) return false;
    uint32_t len = chain.r_bytes;
    uint32_t used_len = 0U;

    if (len >= 8U && len <= SCALER_MAX_REQ_BYTES && chain.w_bytes >= len) {
        uint8_t *buf = (len <= sizeof(sbuf)) ? sbuf : calloc(1U, len);
        if (buf) {
            if (buf == sbuf) memset(sbuf, 0, len);
            if (vphone_vq_read_chain(&chain, 0U, buf, len) == len) {
                uint32_t op = 0U;
                memcpy(&op, buf, 4U);
                if (op == 1U) {
                    scaler_handle_op1(dev, ctx, buf, len);
                } else if (op == 2U) {
                    scaler_handle_op2(dev, ctx, buf, len);
                } else {
                    atomic_fetch_add_explicit(&vphone_avp_int_stats.scaler_errs, 1ULL, memory_order_relaxed);
                }
                vphone_vq_write_chain(&chain, 0U, buf, len);
                used_len = len;
            } else {
                atomic_fetch_add_explicit(&vphone_avp_int_stats.scaler_errs, 1ULL, memory_order_relaxed);
            }
            if (buf != sbuf) free(buf);
        } else {
            atomic_fetch_add_explicit(&vphone_avp_int_stats.scaler_errs, 1ULL, memory_order_relaxed);
        }
    } else {
        atomic_fetch_add_explicit(&vphone_avp_int_stats.scaler_errs, 1ULL, memory_order_relaxed);
    }

    vphone_vq_complete(dev, qid, head, used_len);
    return true;
}

static void *scaler_worker(void *opaque) {
    avp_scaler_ctx_t *ctx = (avp_scaler_ctx_t *)opaque;
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
    for (;;) {
        pthread_mutex_lock(&ctx->wake_lock);
        while (!ctx->stop && !ctx->kicked && !vphone_pci_dev_is_quiesced(ctx->pci_dev))
            pthread_cond_wait(&ctx->wake_cv, &ctx->wake_lock);
        vphone_pci_dev_t *dev = ctx->pci_dev;
        bool stop = ctx->stop;
        ctx->kicked = false;
        pthread_mutex_unlock(&ctx->wake_lock);
        if (stop) return NULL;
        for (uint16_t qid = 0U; qid < SCALER_QUEUES; qid++) {
            bool more = true;
            while (more) {
                pthread_mutex_lock(&ctx->request_lock);
                @autoreleasepool {
                    more = scaler_answer_next(dev, qid, ctx);
                }
                pthread_mutex_unlock(&ctx->request_lock);
            }
        }
        /* No request is half answered here. One that came in since its queue was looked at stays in the
         * queue, also in a saved state: scaler_on_restored has it answered. */
        vphone_pci_dev_quiesce_point(dev);
    }
}

static void scaler_wake(avp_scaler_ctx_t *ctx, bool stop) {
    pthread_mutex_lock(&ctx->wake_lock);
    ctx->kicked = true;
    ctx->stop = ctx->stop || stop;
    pthread_cond_signal(&ctx->wake_cv);
    pthread_mutex_unlock(&ctx->wake_lock);
}

static void scaler_on_queue_notify(vphone_pci_dev_t *dev, uint16_t qid, void *opaque) {
    (void)dev; (void)qid;
    scaler_wake((avp_scaler_ctx_t *)opaque, false);
}

/* The queues are off by now, so nothing new starts. The guest may use the memory of the request that is
 * being answered for something else as soon as this returns. */
static void scaler_on_reset(vphone_pci_dev_t *dev, void *opaque) {
    (void)dev;
    avp_scaler_ctx_t *ctx = (avp_scaler_ctx_t *)opaque;
    pthread_mutex_lock(&ctx->request_lock);
    pthread_mutex_unlock(&ctx->request_lock);
}

static void scaler_wake_worker(vphone_pci_dev_t *dev, void *opaque) {
    (void)dev;
    scaler_wake((avp_scaler_ctx_t *)opaque, false);
}

/* The guest rang for a request in the saved state before the state was saved, and does not ring again. */
static void scaler_on_restored(vphone_pci_dev_t *dev, uint8_t status, uint8_t snap_state, void *opaque) {
    (void)dev; (void)status; (void)snap_state;
    scaler_wake((avp_scaler_ctx_t *)opaque, false);
}

static void scaler_free(avp_scaler_ctx_t *ctx) {
    CFRelease(ctx->accel);
    pthread_mutex_destroy(&ctx->wake_lock);
    pthread_cond_destroy(&ctx->wake_cv);
    pthread_mutex_destroy(&ctx->request_lock);
    free(ctx);
}

static void scaler_on_destroy(vphone_pci_dev_t *dev, void *opaque) {
    (void)dev;
    avp_scaler_ctx_t *ctx = (avp_scaler_ctx_t *)opaque;
    scaler_wake(ctx, true);
    pthread_join(ctx->worker, NULL);
    scaler_free(ctx);
}

int vphone_pci_attach_avp_scaler(vphone_pci_bus_t *bus, const vphone_pg_bridge_t *pg) {
    if (!bus || !avp_load_scaler_syms()) return -1;

    CFTypeRef accel = NULL;
    int32_t rc = g_scaler_syms.create(kCFAllocatorDefault, NULL, &accel);
    if (rc != 0 || !accel) {
        fprintf(stderr, "[AVP-SCALER] IOSurfaceAcceleratorCreate failed: 0x%x\n", (unsigned)rc);
        return -1;
    }

    avp_scaler_ctx_t *ctx = calloc(1U, sizeof(*ctx));
    if (!ctx) {
        CFRelease(accel);
        return -1;
    }
    (void)pg;
    ctx->accel = accel;
    ctx->cfg_version = 1U;
    pthread_mutex_init(&ctx->wake_lock, NULL);
    pthread_cond_init(&ctx->wake_cv, NULL);
    pthread_mutex_init(&ctx->request_lock, NULL);
    if (pthread_create(&ctx->worker, NULL, scaler_worker, ctx) != 0) {
        scaler_free(ctx);
        return -1;
    }

    vphone_pci_custom_virtio_desc_t desc = {
        .slot                = VPHONE_PCI_SLOT_SCALER,
        .vendor_id           = VPHONE_PCI_VENDOR_APPLE,
        .device_id           = VPHONE_PCI_DEV_AVP_SCALER,
        .subsystem_vendor_id = VPHONE_PCI_VENDOR_APPLE,
        .subsystem_id        = VPHONE_PCI_DEV_AVP_SCALER,
        .class_code          = AVP_CLASS_PROC_ACCEL,
        .revision_id         = 1U,
        .num_queues          = SCALER_QUEUES,
        .device_features     = VIRTIO_F_VERSION_1 | SCALER_F_BULK_ATTACHMENTS,
        .dev_cfg             = &ctx->cfg_version,
        .dev_cfg_len         = (uint32_t)sizeof(ctx->cfg_version),
    };
    vphone_pci_custom_virtio_ops_t ops = {
        .on_queue_notify = scaler_on_queue_notify,
        .on_reset        = scaler_on_reset,
        .on_destroy      = scaler_on_destroy,
        .wake_worker     = scaler_wake_worker,
        .on_restored     = scaler_on_restored,
    };

    vphone_pci_dev_t *dev = vphone_pci_attach_custom(bus, &desc, &ops, ctx);
    if (!dev) {
        scaler_on_destroy(NULL, ctx);
        return -1;
    }
    pthread_mutex_lock(&ctx->wake_lock);
    ctx->pci_dev = dev;
    pthread_mutex_unlock(&ctx->wake_lock);
    return 0;
}
