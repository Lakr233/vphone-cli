#include "vphone_hv_snap.h"
#import "vphone_hv_avp_accel_internal.h"

#import <CoreFoundation/CoreFoundation.h>
#import <libkern/OSByteOrder.h>
#import <dlfcn.h>
#import <pthread.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>

#define CM_BLOCK_BUFFER_ASSURE_MEM_NOW  1U
#define VT_MAX_SUBS_SURFACES            5U
#define VT_FIFO_INIT_CAP                64U
#define VT_FIFO_MAX_CAP                 4096U

/* ---------- Dynamic Symbol Loader (Zero Private Link-Time Dependencies) ---------- */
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
        g_vt_syms.vt_deliver = (vt_session_deliver_fn)dlsym(
            vt, "VTParavirtualizationHostSessionDeliverMessageFromGuest"
        );
        g_vt_syms.vt_terminate_msg = (vt_session_terminate_msg_fn)dlsym(
            vt, "VTParavirtualizationHostSessionCreateTerminateAllSessionsMessage"
        );
        g_vt_syms.vt_invalidate = (vt_session_invalidate_fn)dlsym(
            vt, "VTParavirtualizationHostSessionInvalidate"
        );
        g_vt_syms.vt_complete_invalidate = (vt_session_complete_invalidate_fn)dlsym(
            vt, "VTParavirtualizationHostSessionCompleteInvalidate"
        );
        g_vt_syms.ready = g_vt_syms.cm_create && g_vt_syms.cm_get_ptr && g_vt_syms.cm_get_len &&
                          g_vt_syms.vt_create && g_vt_syms.vt_deliver && g_vt_syms.vt_terminate_msg &&
                          g_vt_syms.vt_invalidate && g_vt_syms.vt_complete_invalidate;
    });
    return g_vt_syms.ready;
}

/* ==========================================================================
 * Paravirtualized VideoToolbox (AvpVideoToolboxDevice — 0x1a03106b, 2 VQs)
 * ========================================================================== */

typedef struct {
    vphone_pci_dev_t         *pci_dev;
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
            atomic_fetch_add_explicit(&vphone_avp_int_stats.vt_errs, 1ULL, memory_order_relaxed);
        }
        return 0U;
    }
    size_t off = 0U;
    while (off < total_len) {
        size_t chunk_len = 0U;
        char *ptr = NULL;
        int32_t rc = g_vt_syms.cm_get_ptr(msg, off, &chunk_len, NULL, &ptr);
        if (rc != 0 || !ptr || chunk_len == 0U) {
            atomic_fetch_add_explicit(&vphone_avp_int_stats.vt_errs, 1ULL, memory_order_relaxed);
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
                atomic_fetch_add_explicit(&vphone_avp_int_stats.vt_notifs, 1ULL, memory_order_relaxed);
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
        atomic_fetch_add_explicit(&vphone_avp_int_stats.vt_errs, 1ULL, memory_order_relaxed);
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
                                id ioDev = (__bridge_transfer id)vphone_hv_copy_current_iosurface_host_device();
                                for (uint32_t i = 0U; i < VT_MAX_SUBS_SURFACES; i++) {
                                    uint64_t mid_be = 0ULL;
                                    memcpy(&mid_be, dst + 8U + i * 8U, 8U);
                                    uint64_t mid = OSSwapBigToHostInt64(mid_be);
                                    if (mid == 0ULL) break;
                                    IOSurfaceRef surf = ioDev ? vphone_avp_int_retain_surface(ioDev, mid) : NULL;
                                    if (surf) {
                                        surfaces[surface_count] = surf;
                                        mapping_ids[surface_count] = mid;
                                        surface_count++;
                                    }
                                }
                                if (surface_count > 0U) {
                                    atomic_fetch_add_explicit(&vphone_avp_int_stats.vt_subs,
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

            atomic_fetch_add_explicit(&vphone_avp_int_stats.vt_reqs, 1ULL, memory_order_relaxed);
            if (status != 0) {
                atomic_fetch_add_explicit(&vphone_avp_int_stats.vt_errs, 1ULL, memory_order_relaxed);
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

    (void)pg;
    avp_vt_ctx_t *ctx = calloc(1U, sizeof(*ctx));
    if (!ctx) return -1;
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
