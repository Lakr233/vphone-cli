#import "vphone_hv_avp_accel.h"

#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <libkern/OSByteOrder.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <pthread.h>
#import <stdatomic.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>

#define VIRTIO_F_VERSION_1              (1ULL << 32)
#define SCALER_F_BULK_ATTACHMENTS       (1ULL << 0)
#define AVP_CLASS_PROC_ACCEL            0x120000U

#define CM_BLOCK_BUFFER_ASSURE_MEM_NOW  1U
#define VT_MAX_SUBS_SURFACES            5U
#define VT_FIFO_INIT_CAP                64U
#define VT_FIFO_MAX_CAP                 4096U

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

/* ---------- Global Diagnostic Counters ---------- */
static struct {
    _Atomic uint64_t vt_reqs;
    _Atomic uint64_t vt_notifs;
    _Atomic uint64_t vt_subs;
    _Atomic uint64_t vt_errs;
    _Atomic uint64_t scaler_op1;
    _Atomic uint64_t scaler_op2;
    _Atomic uint64_t scaler_errs;
} g_avp_stats;

void vphone_avp_accel_get_stats(vphone_avp_accel_stats_t *out) {
    if (!out) return;
    out->vt_reqs     = atomic_load_explicit(&g_avp_stats.vt_reqs, memory_order_relaxed);
    out->vt_notifs   = atomic_load_explicit(&g_avp_stats.vt_notifs, memory_order_relaxed);
    out->vt_subs     = atomic_load_explicit(&g_avp_stats.vt_subs, memory_order_relaxed);
    out->vt_errs     = atomic_load_explicit(&g_avp_stats.vt_errs, memory_order_relaxed);
    out->scaler_op1  = atomic_load_explicit(&g_avp_stats.scaler_op1, memory_order_relaxed);
    out->scaler_op2  = atomic_load_explicit(&g_avp_stats.scaler_op2, memory_order_relaxed);
    out->scaler_errs = atomic_load_explicit(&g_avp_stats.scaler_errs, memory_order_relaxed);
}

void vphone_avp_accel_reset_stats(void) {
    atomic_store_explicit(&g_avp_stats.vt_reqs, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_avp_stats.vt_notifs, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_avp_stats.vt_subs, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_avp_stats.vt_errs, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_avp_stats.scaler_op1, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_avp_stats.scaler_op2, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&g_avp_stats.scaler_errs, 0ULL, memory_order_relaxed);
}

/* ---------- Shared PGIOSurfaceHostDevice Helper ---------- */
static id avp_get_iosurface_host_device(const vphone_pg_bridge_t *pg) {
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

static IOSurfaceRef avp_retain_surface(id ioSurfaceDev, uint64_t mapping_id) {
    if (!ioSurfaceDev || mapping_id == 0ULL) return NULL;
    SEL sel = NSSelectorFromString(@"retainSurfaceWithMappingID:");
    if (![ioSurfaceDev respondsToSelector:sel]) return NULL;
    return ((IOSurfaceRef (*)(id, SEL, uint64_t))objc_msgSend)(ioSurfaceDev, sel, mapping_id);
}

/* ---------- Dynamic Symbol Loaders (Zero Private Link-Time Dependencies) ---------- */
typedef CFTypeRef CMBlockBufferOpaqueRef;

typedef int32_t (*cm_bb_create_fn)(CFAllocatorRef structureAllocator,
                                   void *memoryBlock,
                                   size_t blockLength,
                                   CFAllocatorRef blockAllocator,
                                   const void *customBlockSource,
                                   size_t offsetToData,
                                   size_t dataLength,
                                   uint32_t flags,
                                   CMBlockBufferOpaqueRef *blockBufferOut);
typedef int32_t (*cm_bb_get_ptr_fn)(CMBlockBufferOpaqueRef theBuffer,
                                    size_t offset,
                                    size_t *lengthAtOffsetOut,
                                    size_t *totalLengthOut,
                                    char **dataPointerOut);
typedef size_t  (*cm_bb_get_len_fn)(CMBlockBufferOpaqueRef theBuffer);

typedef int32_t (*vt_session_create_fn)(void (^sendToGuest)(CMBlockBufferOpaqueRef msg),
                                        CFTypeRef *sessionOut);
typedef int32_t (*vt_session_deliver_fn)(CFTypeRef session,
                                         CMBlockBufferOpaqueRef msg,
                                         uint32_t flags,
                                         IOSurfaceRef *surfaces,
                                         const uint64_t *mappingIDs,
                                         uint32_t surfaceCount);
typedef int32_t (*vt_session_terminate_msg_fn)(CMBlockBufferOpaqueRef *msgOut);
typedef void    (*vt_session_invalidate_fn)(CFTypeRef session);
typedef void    (*vt_session_complete_invalidate_fn)(CFTypeRef session);

typedef int32_t (*iosfc_accel_create_fn)(CFAllocatorRef allocator,
                                         CFDictionaryRef properties,
                                         CFTypeRef *accelOut);
typedef int32_t (*iosfc_accel_paravirt_fn)(CFTypeRef accel,
                                           void *buf,
                                           size_t len);

static struct {
    cm_bb_create_fn                   cm_create;
    cm_bb_get_ptr_fn                  cm_get_ptr;
    cm_bb_get_len_fn                  cm_get_len;
    vt_session_create_fn              vt_create;
    vt_session_deliver_fn             vt_deliver;
    vt_session_terminate_msg_fn       vt_terminate_msg;
    vt_session_invalidate_fn          vt_invalidate;
    vt_session_complete_invalidate_fn vt_complete_invalidate;
    bool                              ready;
} g_vt_syms;

static struct {
    iosfc_accel_create_fn   create;
    iosfc_accel_paravirt_fn paravirt_process;
    bool                    ready;
} g_scaler_syms;

static bool avp_load_vt_syms(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *cm = dlopen("/System/Library/Frameworks/CoreMedia.framework/CoreMedia", RTLD_LAZY);
        void *vt = dlopen("/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox", RTLD_LAZY);
        if (!cm || !vt) return;
        g_vt_syms.cm_create              = (cm_bb_create_fn)dlsym(cm, "CMBlockBufferCreateWithMemoryBlock");
        g_vt_syms.cm_get_ptr             = (cm_bb_get_ptr_fn)dlsym(cm, "CMBlockBufferGetDataPointer");
        g_vt_syms.cm_get_len             = (cm_bb_get_len_fn)dlsym(cm, "CMBlockBufferGetDataLength");
        g_vt_syms.vt_create              = (vt_session_create_fn)dlsym(vt, "VTParavirtualizationHostSessionCreate");
        g_vt_syms.vt_deliver             = (vt_session_deliver_fn)dlsym(vt, "VTParavirtualizationHostSessionDeliverMessageFromGuest");
        g_vt_syms.vt_terminate_msg       = (vt_session_terminate_msg_fn)dlsym(vt, "VTParavirtualizationHostSessionCreateTerminateAllSessionsMessage");
        g_vt_syms.vt_invalidate          = (vt_session_invalidate_fn)dlsym(vt, "VTParavirtualizationHostSessionInvalidate");
        g_vt_syms.vt_complete_invalidate = (vt_session_complete_invalidate_fn)dlsym(vt, "VTParavirtualizationHostSessionCompleteInvalidate");
        g_vt_syms.ready = g_vt_syms.cm_create && g_vt_syms.cm_get_ptr && g_vt_syms.cm_get_len &&
                          g_vt_syms.vt_create && g_vt_syms.vt_deliver && g_vt_syms.vt_terminate_msg &&
                          g_vt_syms.vt_invalidate && g_vt_syms.vt_complete_invalidate;
    });
    return g_vt_syms.ready;
}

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
 * 1. Paravirtualized VideoToolbox (AvpVideoToolboxDevice — 0x1a03106b, 2 VQs)
 * ========================================================================== */

typedef struct {
    vphone_pci_dev_t         *pci_dev;
    const vphone_pg_bridge_t *pg;
    pthread_mutex_t           lifecycle_lock;
    pthread_mutex_t           lock;
    CFTypeRef                 session;
    CMBlockBufferOpaqueRef   *fifo;
    uint32_t                  fifo_head;
    uint32_t                  fifo_tail;
    uint32_t                  fifo_count;
    uint32_t                  fifo_cap;
    bool                      destroyed;
} avp_vt_ctx_t;

static bool vt_fifo_push_locked(avp_vt_ctx_t *ctx, CMBlockBufferOpaqueRef msg) {
    if (ctx->fifo_count >= ctx->fifo_cap) {
        if (ctx->fifo_cap >= VT_FIFO_MAX_CAP) return false;
        uint32_t ncap = ctx->fifo_cap ? (ctx->fifo_cap * 2U) : VT_FIFO_INIT_CAP;
        if (ncap > VT_FIFO_MAX_CAP) ncap = VT_FIFO_MAX_CAP;
        CMBlockBufferOpaqueRef *nb = calloc(ncap, sizeof(*nb));
        if (!nb) return false;
        for (uint32_t i = 0; i < ctx->fifo_count; i++) {
            nb[i] = ctx->fifo[(ctx->fifo_head + i) % ctx->fifo_cap];
        }
        free(ctx->fifo);
        ctx->fifo = nb;
        ctx->fifo_head = 0U;
        ctx->fifo_tail = ctx->fifo_count;
        ctx->fifo_cap = ncap;
    }
    ctx->fifo[ctx->fifo_tail] = msg;
    ctx->fifo_tail = (ctx->fifo_tail + 1U) % ctx->fifo_cap;
    ctx->fifo_count++;
    return true;
}

static CMBlockBufferOpaqueRef vt_fifo_pop_locked(avp_vt_ctx_t *ctx) {
    if (ctx->fifo_count == 0U || !ctx->fifo) return NULL;
    CMBlockBufferOpaqueRef msg = ctx->fifo[ctx->fifo_head];
    ctx->fifo[ctx->fifo_head] = NULL;
    ctx->fifo_head = (ctx->fifo_head + 1U) % ctx->fifo_cap;
    ctx->fifo_count--;
    return msg;
}

static void vt_fifo_clear_locked(avp_vt_ctx_t *ctx) {
    while (ctx->fifo_count > 0U) {
        CMBlockBufferOpaqueRef m = vt_fifo_pop_locked(ctx);
        if (m) CFRelease(m);
    }
}

static uint32_t vt_write_blockbuf_to_chain(const vphone_vq_chain_t *chain, CMBlockBufferOpaqueRef msg) {
    if (!chain || !msg) return 0U;
    size_t total_len = g_vt_syms.cm_get_len(msg);
    if (total_len == 0U || total_len > chain->w_bytes) {
        if (total_len > chain->w_bytes) {
            atomic_fetch_add_explicit(&g_avp_stats.vt_errs, 1ULL, memory_order_relaxed);
        }
        return 0U;
    }
    size_t off = 0U;
    while (off < total_len) {
        size_t chunk_len = 0U;
        char *ptr = NULL;
        int32_t rc = g_vt_syms.cm_get_ptr(msg, off, &chunk_len, NULL, &ptr);
        if (rc != 0 || !ptr || chunk_len == 0U) {
            atomic_fetch_add_explicit(&g_avp_stats.vt_errs, 1ULL, memory_order_relaxed);
            return 0U;
        }
        if (off + chunk_len > total_len) chunk_len = total_len - off;
        vphone_vq_write_chain(chain, (uint32_t)off, ptr, (uint32_t)chunk_len);
        off += chunk_len;
    }
    return (uint32_t)total_len;
}

static void vt_drain_vq1(avp_vt_ctx_t *ctx) {
    if (!ctx || !ctx->pci_dev) return;
    for (;;) {
        uint16_t head = 0U;
        vphone_vq_chain_t chain;
        CMBlockBufferOpaqueRef msg = NULL;

        pthread_mutex_lock(&ctx->lock);
        if (ctx->destroyed || ctx->fifo_count == 0U) {
            pthread_mutex_unlock(&ctx->lock);
            return;
        }
        if (!vphone_vq_pop(ctx->pci_dev, 1U, &head, &chain)) {
            pthread_mutex_unlock(&ctx->lock);
            return;
        }
        msg = vt_fifo_pop_locked(ctx);
        pthread_mutex_unlock(&ctx->lock);

        uint32_t used_len = 0U;
        if (msg) {
            used_len = vt_write_blockbuf_to_chain(&chain, msg);
            if (used_len > 0U) {
                atomic_fetch_add_explicit(&g_avp_stats.vt_notifs, 1ULL, memory_order_relaxed);
            }
            CFRelease(msg);
        }
        vphone_vq_complete(ctx->pci_dev, 1U, head, used_len);
    }
}

static bool vt_create_session_lifecycle_locked(avp_vt_ctx_t *ctx) {
    pthread_mutex_lock(&ctx->lock);
    bool already_destroyed = ctx->destroyed;
    pthread_mutex_unlock(&ctx->lock);
    if (already_destroyed) return false;

    avp_vt_ctx_t *raw_ctx = ctx;
    CFTypeRef new_sess = NULL;
    int32_t st = g_vt_syms.vt_create(^(CMBlockBufferOpaqueRef msg) {
        @autoreleasepool {
            if (!msg) return;
            CFRetain(msg);
            pthread_mutex_lock(&raw_ctx->lock);
            bool ok = !raw_ctx->destroyed && vt_fifo_push_locked(raw_ctx, msg);
            pthread_mutex_unlock(&raw_ctx->lock);
            if (!ok) {
                CFRelease(msg);
                return;
            }
            vt_drain_vq1(raw_ctx);
        }
    }, &new_sess);
    if (st != 0 || !new_sess) {
        fprintf(stderr, "[AVP-VT] VTParavirtualizationHostSessionCreate failed: %d\n", st);
        atomic_fetch_add_explicit(&g_avp_stats.vt_errs, 1ULL, memory_order_relaxed);
        return false;
    }

    CFTypeRef old_sess = NULL;
    bool destroyed = false;
    pthread_mutex_lock(&ctx->lock);
    destroyed = ctx->destroyed;
    if (destroyed) {
        old_sess = new_sess;
    } else {
        old_sess = ctx->session;
        ctx->session = new_sess;
    }
    pthread_mutex_unlock(&ctx->lock);

    if (old_sess) {
        g_vt_syms.vt_invalidate(old_sess);
        g_vt_syms.vt_complete_invalidate(old_sess);
        CFRelease(old_sess);
    }
    return !destroyed;
}

static bool vt_create_session(avp_vt_ctx_t *ctx) {
    pthread_mutex_lock(&ctx->lifecycle_lock);
    bool ok = vt_create_session_lifecycle_locked(ctx);
    pthread_mutex_unlock(&ctx->lifecycle_lock);
    return ok;
}

static void vt_handle_vq0(vphone_pci_dev_t *dev, avp_vt_ctx_t *ctx) {
    uint16_t head = 0U;
    vphone_vq_chain_t chain;
    while (vphone_vq_pop(dev, 0U, &head, &chain)) {
        @autoreleasepool {
            int32_t status = -1;
            CFTypeRef sess = NULL;
            pthread_mutex_lock(&ctx->lock);
            if (!ctx->destroyed && ctx->session) {
                sess = CFRetain(ctx->session);
            }
            pthread_mutex_unlock(&ctx->lock);

            if (sess) {
                CMBlockBufferOpaqueRef block_buf = NULL;
                int32_t brc = g_vt_syms.cm_create(kCFAllocatorDefault, NULL, chain.r_bytes,
                                                  kCFAllocatorDefault, NULL, 0U, chain.r_bytes,
                                                  CM_BLOCK_BUFFER_ASSURE_MEM_NOW, &block_buf);
                if (brc == 0 && block_buf) {
                    char *dst = NULL;
                    int32_t prc = (chain.r_bytes == 0U)
                        ? 0
                        : g_vt_syms.cm_get_ptr(block_buf, 0U, NULL, NULL, &dst);
                    if (prc == 0) {
                        if (chain.r_bytes > 0U && dst) {
                            vphone_vq_read_chain(&chain, 0U, dst, chain.r_bytes);
                        }

                        IOSurfaceRef surfaces[VT_MAX_SUBS_SURFACES] = {NULL, NULL, NULL, NULL, NULL};
                        uint64_t mapping_ids[VT_MAX_SUBS_SURFACES] = {0, 0, 0, 0, 0};
                        uint32_t surface_count = 0U;

                        if (chain.r_bytes >= 8U && dst) {
                            uint32_t box_sz_be = 0U;
                            memcpy(&box_sz_be, dst, 4U);
                            uint32_t box_sz = OSSwapBigToHostInt32(box_sz_be);
                            if (chain.r_bytes >= box_sz && box_sz == 0x30U &&
                                memcmp(dst + 4, "subs", 4U) == 0) {
                                id ioDev = avp_get_iosurface_host_device(ctx->pg);
                                for (uint32_t i = 0U; i < VT_MAX_SUBS_SURFACES; i++) {
                                    uint64_t mid_be = 0ULL;
                                    memcpy(&mid_be, dst + 8U + i * 8U, 8U);
                                    uint64_t mid = OSSwapBigToHostInt64(mid_be);
                                    if (mid == 0ULL) break;
                                    IOSurfaceRef surf = ioDev ? avp_retain_surface(ioDev, mid) : NULL;
                                    if (surf) {
                                        surfaces[surface_count] = surf;
                                        mapping_ids[surface_count] = mid;
                                        surface_count++;
                                    }
                                }
                                if (surface_count > 0U) {
                                    atomic_fetch_add_explicit(&g_avp_stats.vt_subs,
                                                              (uint64_t)surface_count,
                                                              memory_order_relaxed);
                                }
                            }
                        }

                        status = g_vt_syms.vt_deliver(sess, block_buf, 0U,
                                                      surface_count ? surfaces : NULL,
                                                      surface_count ? mapping_ids : NULL,
                                                      surface_count);
                        for (uint32_t i = 0U; i < surface_count; i++) {
                            if (surfaces[i]) CFRelease(surfaces[i]);
                        }
                    }
                    CFRelease(block_buf);
                }
                CFRelease(sess);
            }

            atomic_fetch_add_explicit(&g_avp_stats.vt_reqs, 1ULL, memory_order_relaxed);
            if (status != 0) {
                atomic_fetch_add_explicit(&g_avp_stats.vt_errs, 1ULL, memory_order_relaxed);
            }

            uint32_t used_len = 0U;
            if (chain.w_bytes >= sizeof(status)) {
                vphone_vq_write_chain(&chain, 0U, &status, (uint32_t)sizeof(status));
                used_len = (uint32_t)sizeof(status);
            }
            vphone_vq_complete(dev, 0U, head, used_len);
        }
    }
}

static void vt_on_queue_notify(vphone_pci_dev_t *dev, uint16_t qid, void *opaque) {
    avp_vt_ctx_t *ctx = (avp_vt_ctx_t *)opaque;
    if (!ctx) return;
    if (qid == 0U) {
        vt_handle_vq0(dev, ctx);
    } else if (qid == 1U) {
        vt_drain_vq1(ctx);
    }
}

static void vt_on_reset(vphone_pci_dev_t *dev, void *opaque) {
    (void)dev;
    avp_vt_ctx_t *ctx = (avp_vt_ctx_t *)opaque;
    if (!ctx) return;

    pthread_mutex_lock(&ctx->lifecycle_lock);
    CFTypeRef old_sess = NULL;
    bool destroyed = false;
    pthread_mutex_lock(&ctx->lock);
    destroyed = ctx->destroyed;
    old_sess = ctx->session;
    ctx->session = NULL;
    vt_fifo_clear_locked(ctx);
    pthread_mutex_unlock(&ctx->lock);

    if (old_sess) {
        g_vt_syms.vt_invalidate(old_sess);
        g_vt_syms.vt_complete_invalidate(old_sess);
        CFRelease(old_sess);
    }
    if (!destroyed) {
        (void)vt_create_session_lifecycle_locked(ctx);
    }
    pthread_mutex_unlock(&ctx->lifecycle_lock);
}

static void vt_on_destroy(vphone_pci_dev_t *dev, void *opaque) {
    (void)dev;
    avp_vt_ctx_t *ctx = (avp_vt_ctx_t *)opaque;
    if (!ctx) return;

    pthread_mutex_lock(&ctx->lifecycle_lock);
    CFTypeRef sess = NULL;
    pthread_mutex_lock(&ctx->lock);
    ctx->destroyed = true;
    sess = ctx->session;
    ctx->session = NULL;
    vt_fifo_clear_locked(ctx);
    pthread_mutex_unlock(&ctx->lock);

    if (sess) {
        g_vt_syms.vt_invalidate(sess);
        g_vt_syms.vt_complete_invalidate(sess);
        CFRelease(sess);
    }
    pthread_mutex_unlock(&ctx->lifecycle_lock);

    pthread_mutex_destroy(&ctx->lifecycle_lock);
    pthread_mutex_destroy(&ctx->lock);
    free(ctx->fifo);
    free(ctx);
}

int vphone_pci_attach_avp_videotoolbox(vphone_pci_bus_t *bus, const vphone_pg_bridge_t *pg) {
    if (!bus || !avp_load_vt_syms()) return -1;

    avp_vt_ctx_t *ctx = calloc(1U, sizeof(*ctx));
    if (!ctx) return -1;
    ctx->pg = pg;
    pthread_mutex_init(&ctx->lifecycle_lock, NULL);
    pthread_mutex_init(&ctx->lock, NULL);

    vphone_pci_custom_virtio_desc_t desc = {
        .slot                = VPHONE_PCI_SLOT_VT,
        .vendor_id           = VPHONE_PCI_VENDOR_APPLE,
        .device_id           = VPHONE_PCI_DEV_AVP_VT,
        .subsystem_vendor_id = VPHONE_PCI_VENDOR_APPLE,
        .subsystem_id        = VPHONE_PCI_DEV_AVP_VT,
        .class_code          = AVP_CLASS_PROC_ACCEL,
        .revision_id         = 1U,
        .num_queues          = 2U,
        .device_features     = VIRTIO_F_VERSION_1,
    };
    vphone_pci_custom_virtio_ops_t ops = {
        .on_queue_notify = vt_on_queue_notify,
        .on_reset        = vt_on_reset,
        .on_destroy      = vt_on_destroy,
    };

    ctx->pci_dev = vphone_pci_attach_custom(bus, &desc, &ops, ctx);
    if (!ctx->pci_dev) {
        pthread_mutex_destroy(&ctx->lifecycle_lock);
        pthread_mutex_destroy(&ctx->lock);
        free(ctx);
        return -1;
    }

    if (!vt_create_session(ctx)) {
        /* Leave device attached cleanly (will retry on guest reset) or return -1?
         * Device is already registered on bus and will be cleaned up by vphone_pci_destroy. */
        return -1;
    }
    return 0;
}

/* ==========================================================================
 * 2. Paravirtualized M2 Scaler (AvpM2ScalerDevice — 0x1a0b106b, 4 VQs)
 * ========================================================================== */

typedef struct {
    vphone_pci_dev_t         *pci_dev;
    const vphone_pg_bridge_t *pg;
    CFTypeRef                 accel;
    uint32_t                  cfg_version;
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
    if (len < 0x20U) {
        atomic_fetch_add_explicit(&g_avp_stats.scaler_errs, 1ULL, memory_order_relaxed);
        return;
    }
    uint64_t cap_gpa = 0ULL, cap_len = 0ULL;
    memcpy(&cap_gpa, buf + 0x08U, 8U);
    memcpy(&cap_len, buf + 0x18U, 8U);

    uint64_t map_len = (cap_len > SCALER_CAP_MAX_LEN) ? SCALER_CAP_MAX_LEN : cap_len;
    void *hva = (map_len > 0ULL) ? vphone_pci_gpa_to_hva(dev, cap_gpa, map_len) : NULL;
    if (!hva) {
        memset(buf + 0x10U, 0, 8U);
        atomic_fetch_add_explicit(&g_avp_stats.scaler_errs, 1ULL, memory_order_relaxed);
        return;
    }

    uint64_t hva_val = (uint64_t)(uintptr_t)hva;
    memcpy(buf + 0x10U, &hva_val, 8U);
    int32_t rc = g_scaler_syms.paravirt_process(ctx->accel, buf, len);
    /* Never leak host pointer back into guest memory. */
    memset(buf + 0x10U, 0, 8U);

    atomic_fetch_add_explicit(&g_avp_stats.scaler_op1, 1ULL, memory_order_relaxed);
    if (rc != 0) {
        atomic_fetch_add_explicit(&g_avp_stats.scaler_errs, 1ULL, memory_order_relaxed);
    }
}

static void scaler_handle_op2(vphone_pci_dev_t *dev, avp_scaler_ctx_t *ctx,
                              uint8_t *buf, uint32_t len) {
    bool has_bulk_feat = (vphone_pci_dev_driver_features(dev) & SCALER_F_BULK_ATTACHMENTS) != 0ULL;
    size_t min_len = has_bulk_feat ? SCALER_OP2_MIN_LEN_BULK : SCALER_OP2_MIN_LEN_BASE;
    if (len < min_len) {
        atomic_fetch_add_explicit(&g_avp_stats.scaler_errs, 1ULL, memory_order_relaxed);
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
        id ioDev = avp_get_iosurface_host_device(ctx->pg);
        if (ioDev) {
            if (src_mid != 0ULL) src_surf = avp_retain_surface(ioDev, src_mid);
            if (dst_mid != 0ULL) dst_surf = avp_retain_surface(ioDev, dst_mid);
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
                    atomic_fetch_add_explicit(&g_avp_stats.scaler_errs, 1ULL, memory_order_relaxed);
                }
            }
        }
        atomic_fetch_add_explicit(&g_avp_stats.scaler_op2, 1ULL, memory_order_relaxed);
        if (rc != 0) {
            atomic_fetch_add_explicit(&g_avp_stats.scaler_errs, 1ULL, memory_order_relaxed);
        }
    } else {
        atomic_fetch_add_explicit(&g_avp_stats.scaler_errs, 1ULL, memory_order_relaxed);
    }

    /* Always wipe host pointers before returning buffer to guest. */
    scaler_clear_aux_ptrs(buf, len);
    for (uint32_t p = 0U; p < SCALER_AUX_PAIRS; p++) {
        free(in_bufs[p]);
        free(out_bufs[p]);
    }
    if (src_surf) CFRelease(src_surf);
    if (dst_surf) CFRelease(dst_surf);
}

static void scaler_on_queue_notify(vphone_pci_dev_t *dev, uint16_t qid, void *opaque) {
    avp_scaler_ctx_t *ctx = (avp_scaler_ctx_t *)opaque;
    if (!ctx || !ctx->accel) return;

    uint8_t sbuf[4096];
    uint16_t head = 0U;
    vphone_vq_chain_t chain;
    while (vphone_vq_pop(dev, qid, &head, &chain)) {
        uint32_t len = chain.r_bytes;
        uint32_t used_len = 0U;

        if (len >= 8U && len <= SCALER_MAX_REQ_BYTES && chain.w_bytes >= len) {
            uint8_t *buf = (len <= sizeof(sbuf)) ? sbuf : malloc(len);
            if (buf) {
                vphone_vq_read_chain(&chain, 0U, buf, len);
                uint32_t op = 0U;
                memcpy(&op, buf, 4U);
                if (op == 1U) {
                    scaler_handle_op1(dev, ctx, buf, len);
                } else if (op == 2U) {
                    scaler_handle_op2(dev, ctx, buf, len);
                } else {
                    atomic_fetch_add_explicit(&g_avp_stats.scaler_errs, 1ULL, memory_order_relaxed);
                }
                vphone_vq_write_chain(&chain, 0U, buf, len);
                used_len = len;
                if (buf != sbuf) free(buf);
            } else {
                atomic_fetch_add_explicit(&g_avp_stats.scaler_errs, 1ULL, memory_order_relaxed);
            }
        } else {
            atomic_fetch_add_explicit(&g_avp_stats.scaler_errs, 1ULL, memory_order_relaxed);
        }

        vphone_vq_complete(dev, qid, head, used_len);
    }
}

static void scaler_on_destroy(vphone_pci_dev_t *dev, void *opaque) {
    (void)dev;
    avp_scaler_ctx_t *ctx = (avp_scaler_ctx_t *)opaque;
    if (!ctx) return;
    if (ctx->accel) {
        CFRelease(ctx->accel);
        ctx->accel = NULL;
    }
    free(ctx);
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
    ctx->pg = pg;
    ctx->accel = accel;
    ctx->cfg_version = 1U;

    vphone_pci_custom_virtio_desc_t desc = {
        .slot                = VPHONE_PCI_SLOT_SCALER,
        .vendor_id           = VPHONE_PCI_VENDOR_APPLE,
        .device_id           = VPHONE_PCI_DEV_AVP_SCALER,
        .subsystem_vendor_id = VPHONE_PCI_VENDOR_APPLE,
        .subsystem_id        = VPHONE_PCI_DEV_AVP_SCALER,
        .class_code          = AVP_CLASS_PROC_ACCEL,
        .revision_id         = 1U,
        .num_queues          = 4U,
        .device_features     = VIRTIO_F_VERSION_1 | SCALER_F_BULK_ATTACHMENTS,
        .dev_cfg             = &ctx->cfg_version,
        .dev_cfg_len         = (uint32_t)sizeof(ctx->cfg_version),
    };
    vphone_pci_custom_virtio_ops_t ops = {
        .on_queue_notify = scaler_on_queue_notify,
        .on_destroy      = scaler_on_destroy,
    };

    ctx->pci_dev = vphone_pci_attach_custom(bus, &desc, &ops, ctx);
    if (!ctx->pci_dev) {
        CFRelease(accel);
        free(ctx);
        return -1;
    }
    return 0;
}
