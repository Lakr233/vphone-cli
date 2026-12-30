#import "vphone_hv.h"
#import "vphone_hv_gpu_internal.h"

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <stdatomic.h>
#import <stdlib.h>

uint64_t vphone_pg_frame_count(const vphone_pg_bridge_t *pg) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    return obj ? atomic_load_explicit(&obj->_frameCount, memory_order_relaxed) : 0ULL;
}

uint64_t vphone_pg_first_frame_ticks(const vphone_pg_bridge_t *pg) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    return obj ? atomic_load_explicit(&obj->_firstFrameTicks, memory_order_acquire) : 0ULL;
}

static void vphone_pg_free_pixels(void *info, const void *data, size_t size) {
    (void)info;
    (void)size;
    free((void *)data);
}

void vphone_pg_set_metal_layer(vphone_pg_bridge_t *pg, void *ca_metal_layer_or_null) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj || atomic_load_explicit(&obj->_destroyed, memory_order_acquire)) return;
    @autoreleasepool {
        CAMetalLayer *ml = ca_metal_layer_or_null ? (__bridge CAMetalLayer *)ca_metal_layer_or_null : nil;
        pthread_mutex_lock(&obj->_frameLock);
        if (ml) {
            if (!ml.device) ml.device = obj->_mtlDevice;
            ml.pixelFormat = MTLPixelFormatBGRA8Unorm;
            ml.framebufferOnly = NO;
            if ((ml.drawableSize.width <= 0.0 || ml.drawableSize.height <= 0.0) &&
                obj->_width > 0U && obj->_height > 0U) {
                ml.drawableSize = CGSizeMake((CGFloat)obj->_width, (CGFloat)obj->_height);
            }
            obj->_metalLayer = ml;
        } else {
            obj->_metalLayer = nil;
        }
        pthread_mutex_unlock(&obj->_frameLock);
        if (ml) [obj presentExistingFrame];
    }
}

void vphone_pg_set_ui_visible(vphone_pg_bridge_t *pg, bool visible) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj || atomic_load_explicit(&obj->_destroyed, memory_order_acquire)) return;
    atomic_store_explicit(&obj->_uiVisible, visible, memory_order_release);
    if (visible) [obj presentExistingFrame];
}

void vphone_pg_present_existing_frame(vphone_pg_bridge_t *pg) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj || atomic_load_explicit(&obj->_destroyed, memory_order_acquire)) return;
    [obj presentExistingFrame];
}

void vphone_pg_get_display_size(const vphone_pg_bridge_t *pg, uint32_t *out_w, uint32_t *out_h) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    uint32_t w = 0U, h = 0U;
    if (obj && !atomic_load_explicit(&obj->_destroyed, memory_order_acquire)) {
        pthread_mutex_lock(&obj->_frameLock);
        w = obj->_width;
        h = obj->_height;
        pthread_mutex_unlock(&obj->_frameLock);
    }
    if (out_w) *out_w = w;
    if (out_h) *out_h = h;
}

CGImageRef vphone_pg_copy_cgimage(vphone_pg_bridge_t *pg) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj || atomic_load_explicit(&obj->_destroyed, memory_order_acquire) || !obj->_pgDisplay) return NULL;
    @autoreleasepool {
        pthread_mutex_lock(&obj->_frameLock);
        if (!obj->_frameTex || obj->_frameDirty) {
            if ([obj renderCurrentFrameLocked]) obj->_frameDirty = false;
        }
        id<MTLCommandBuffer> pending = obj->_lastCmdBuf;
        obj->_lastCmdBuf = nil;
        if (pending &&
            pending.status != MTLCommandBufferStatusCompleted &&
            pending.status != MTLCommandBufferStatusError) {
            [pending waitUntilCompleted];
        }
        id<MTLTexture> tex = obj->_frameTex;
        uint32_t w = obj->_texWidth, h = obj->_texHeight;
        size_t rowBytes = (size_t)w * 4U, totalBytes = rowBytes * (size_t)h;
        void *pixels = (tex && w && h) ? malloc(totalBytes) : NULL;
        if (pixels) [tex getBytes:pixels bytesPerRow:rowBytes fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
        pthread_mutex_unlock(&obj->_frameLock);
        if (!pixels) return NULL;

        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!cs) cs = CGColorSpaceCreateDeviceRGB();
        CGDataProviderRef dp = CGDataProviderCreateWithData(NULL, pixels, totalBytes, vphone_pg_free_pixels);
        if (!dp) {
            if (cs) CGColorSpaceRelease(cs);
            free(pixels);
            return NULL;
        }
        CGImageRef img = cs ? CGImageCreate(w, h, 8U, 32U, rowBytes, cs,
                                            kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst,
                                            dp, NULL, false, kCGRenderingIntentDefault) : NULL;
        CGDataProviderRelease(dp);
        if (cs) CGColorSpaceRelease(cs);
        return img;
    }
}

int vphone_pg_save_png(vphone_pg_bridge_t *pg, const char *png_path) {
    if (!pg || !png_path) return -1;
    @autoreleasepool {
        CGImageRef img = vphone_pg_copy_cgimage(pg);
        if (!img) return -1;
        int rc = -1;
        NSString *pstr = [NSString stringWithUTF8String:png_path];
        NSURL *url = pstr ? [NSURL fileURLWithPath:pstr] : nil;
        CGImageDestinationRef dst = url
            ? CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL)
            : NULL;
        if (dst) {
            CGImageDestinationAddImage(dst, img, NULL);
            if (CGImageDestinationFinalize(dst)) rc = 0;
            CFRelease(dst);
        }
        CGImageRelease(img);
        return rc;
    }
}

vphone_pg_bridge_t *vphone_pg_retain(vphone_pg_bridge_t *pg) {
    return pg ? (vphone_pg_bridge_t *)CFRetain((CFTypeRef)pg) : NULL;
}

void vphone_pg_release(vphone_pg_bridge_t *pg) {
    if (pg) CFRelease((CFTypeRef)pg);
}

void vphone_pg_set_frame_callback(vphone_pg_bridge_t *pg, vphone_pg_frame_cb_t cb, void *ctx) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj) return;
    dispatch_queue_t q = nil;
    pthread_mutex_lock(&obj->_frameLock);
    obj->_frameCb = cb;
    obj->_frameCbCtx = ctx;
    if (!cb) q = obj->_displayQueue;
    pthread_mutex_unlock(&obj->_frameLock);
    if (!cb && q && dispatch_get_specific(k_vphone_pg_display_queue_key) != k_vphone_pg_display_queue_key) {
        dispatch_sync(q, ^{});
    }
}

static IOSurfaceRef create_export_iosurface(uint32_t w, uint32_t h) {
    size_t bpr = ((size_t)w * 4U + 63U) & ~63ULL;
    NSDictionary *props = @{
        (id)kIOSurfaceWidth: @(w),
        (id)kIOSurfaceHeight: @(h),
        (id)kIOSurfaceBytesPerElement: @4,
        (id)kIOSurfaceBytesPerRow: @(bpr),
        (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA'),
    };
    return IOSurfaceCreate((__bridge CFDictionaryRef)props);
}

/* A headless embedder owns the destination ring. Write its next slot directly,
 * on the normal serial render queue. The private screenshot texture and its
 * dirty flag still belong to renderCurrentFrameLocked. */
bool vphone_pg_render_iosurface(vphone_pg_bridge_t *pg, IOSurfaceRef dst) {
    return vphone_pg_render_slot(pg, dst, NULL);
}

bool vphone_pg_render_slot(vphone_pg_bridge_t *pg, IOSurfaceRef dst, CFTypeRef *slot) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj || !dst || IOSurfaceGetPixelFormat(dst) != (uint32_t)'BGRA' ||
        IOSurfaceGetBytesPerElement(dst) != 4U || IOSurfaceGetPlaneCount(dst) != 0U) return false;
    @autoreleasepool {
        pthread_mutex_lock(&obj->_frameLock);
        uint32_t w = obj->_width, h = obj->_height;
        size_t bpr = IOSurfaceGetBytesPerRow(dst);
        NSUInteger align = obj->_mtlDevice
            ? [obj->_mtlDevice minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatBGRA8Unorm]
            : 0U;
        if (atomic_load_explicit(&obj->_destroyed, memory_order_acquire) ||
            obj->_metalLayer || !obj->_pgDisplay || !obj->_mtlDevice || !obj->_cmdQueue || !w || !h ||
            w != IOSurfaceGetWidth(dst) || h != IOSurfaceGetHeight(dst) ||
            bpr < (size_t)w * 4U || (align > 0U && (bpr % align) != 0U)) {
            pthread_mutex_unlock(&obj->_frameLock);
            return false;
        }

        MTLTextureUsage usage = obj->_pgDisplay.minimumTextureUsage | MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> tex = slot ? (__bridge id<MTLTexture>)*slot : nil;
        if (!tex || tex.iosurface != dst || tex.device != obj->_mtlDevice ||
            tex.width != w || tex.height != h || (tex.usage & usage) != usage) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:w height:h mipmapped:NO];
            td.usage = usage;
            td.storageMode = MTLStorageModeShared;
            tex = [obj->_mtlDevice newTextureWithDescriptor:td iosurface:dst plane:0];
            if (slot && tex) {
                if (*slot) CFRelease(*slot);
                *slot = CFBridgingRetain(tex);
            }
        }
        id<MTLCommandBuffer> cb = tex ? [obj->_cmdQueue commandBuffer] : nil;
        bool encoded = cb && [obj->_pgDisplay encodeCurrentFrameToCommandBuffer:cb
                                                                       texture:tex
                                                                        region:MTLRegionMake2D(0, 0, w, h)];
        if (encoded) [cb commit];
        pthread_mutex_unlock(&obj->_frameLock);
        if (!encoded) return false;
        [cb waitUntilCompleted];
        return cb.status == MTLCommandBufferStatusCompleted;
    }
}

IOSurfaceRef vphone_pg_copy_iosurface(vphone_pg_bridge_t *pg) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj || atomic_load_explicit(&obj->_destroyed, memory_order_acquire) || !obj->_pgDisplay) return NULL;
    @autoreleasepool {
        IOSurfaceRef outSurf = NULL;
        id<MTLCommandBuffer> blitCb = nil;

        pthread_mutex_lock(&obj->_frameLock);
        if (atomic_load_explicit(&obj->_destroyed, memory_order_acquire) || !obj->_pgDisplay || !obj->_cmdQueue) {
            pthread_mutex_unlock(&obj->_frameLock);
            return NULL;
        }
        /* Headless zero-blit fast path: when no live CAMetalLayer is presenting and the display is
         * dirty (or _frameTex has not been allocated yet), encode PGDisplay directly into the
         * isolated export IOSurface in a single command buffer instead of rendering into _frameTex
         * and doing a second full-frame GPU blit + wait. */
        bool directEncode = (!obj->_metalLayer && (!obj->_frameTex || obj->_frameDirty));
        id<MTLTexture> srcTex = nil;
        uint32_t w = 0U, h = 0U;
        if (directEncode) {
            w = obj->_width ? obj->_width : 1488U;
            h = obj->_height ? obj->_height : 2266U;
        } else {
            if (!obj->_frameTex || obj->_frameDirty) {
                if ([obj renderCurrentFrameLocked]) obj->_frameDirty = false;
            }
            srcTex = obj->_frameTex;
            w = obj->_texWidth;
            h = obj->_texHeight;
            if (!srcTex || w == 0U || h == 0U) {
                pthread_mutex_unlock(&obj->_frameLock);
                return NULL;
            }
        }
        if (obj->_exportWidth != w || obj->_exportHeight != h) {
            [obj releaseExportPoolLocked];
            obj->_exportWidth = w;
            obj->_exportHeight = h;
        }

        /* Select a pooled surface not held by any caller (retainCount == 1) and not in use by
         * IOSurface consumers. Retain under _frameLock so concurrent callers cannot claim the same slot. */
        for (int i = 0; i < 3; i++) {
            if (!obj->_exportSurfaces[i]) {
                IOSurfaceRef s = create_export_iosurface(w, h);
                if (s) {
                    obj->_exportSurfaces[i] = s;
                    outSurf = (IOSurfaceRef)CFRetain(s);
                    break;
                }
            } else if (CFGetRetainCount(obj->_exportSurfaces[i]) == 1 &&
                       !IOSurfaceIsInUse(obj->_exportSurfaces[i])) {
                outSurf = (IOSurfaceRef)CFRetain(obj->_exportSurfaces[i]);
                break;
            }
        }
        /* All 3 pooled slots busy: fall back to a one-shot IOSurface so an in-use frame is never overwritten. */
        if (!outSurf) {
            outSurf = create_export_iosurface(w, h);
        }

        if (outSurf) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:w height:h mipmapped:NO];
            td.usage = (directEncode ? obj->_pgDisplay.minimumTextureUsage : 0) |
                       MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            td.storageMode = MTLStorageModeShared;
            id<MTLTexture> dstTex = [obj->_mtlDevice newTextureWithDescriptor:td iosurface:outSurf plane:0];
            blitCb = dstTex ? [obj->_cmdQueue commandBuffer] : nil;
            if (directEncode) {
                if (blitCb && [obj->_pgDisplay encodeCurrentFrameToCommandBuffer:blitCb
                                                                         texture:dstTex
                                                                          region:MTLRegionMake2D(0, 0, w, h)]) {
                    [blitCb commit];
                } else {
                    blitCb = nil;
                    CFRelease(outSurf);
                    outSurf = NULL;
                }
            } else {
                /* Enqueue GPU blit on the same serial _cmdQueue after any pending _lastCmdBuf render;
                 * do not clear _lastCmdBuf here so concurrent copy_cgimage() callers remain synchronized. */
                id<MTLBlitCommandEncoder> blit = blitCb ? [blitCb blitCommandEncoder] : nil;
                if (blit) {
                    [blit copyFromTexture:srcTex
                              sourceSlice:0
                              sourceLevel:0
                             sourceOrigin:MTLOriginMake(0, 0, 0)
                               sourceSize:MTLSizeMake(w, h, 1)
                                toTexture:dstTex
                         destinationSlice:0
                         destinationLevel:0
                        destinationOrigin:MTLOriginMake(0, 0, 0)];
                    [blit endEncoding];
                    [blitCb commit];
                } else {
                    blitCb = nil;
                    CFRelease(outSurf);
                    outSurf = NULL;
                }
            }
        }
        pthread_mutex_unlock(&obj->_frameLock);

        if (blitCb) {
            [blitCb waitUntilCompleted];
            if (blitCb.status == MTLCommandBufferStatusError) {
                CFRelease(outSurf);
                return NULL;
            }
        }
        return outSurf;
    }
}

void vphone_pg_get_stats(const vphone_pg_bridge_t *pg, uint64_t *gfx_r, uint64_t *gfx_w,
                         uint64_t *iosfc_r, uint64_t *iosfc_w, uint64_t *spi48, uint64_t *spi49) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (gfx_r)   *gfx_r   = obj ? atomic_load_explicit(&obj->_gfxReads, memory_order_relaxed) : 0ULL;
    if (gfx_w)   *gfx_w   = obj ? atomic_load_explicit(&obj->_gfxWrites, memory_order_relaxed) : 0ULL;
    if (iosfc_r) *iosfc_r = obj ? atomic_load_explicit(&obj->_iosfcReads, memory_order_relaxed) : 0ULL;
    if (iosfc_w) *iosfc_w = obj ? atomic_load_explicit(&obj->_iosfcWrites, memory_order_relaxed) : 0ULL;
    if (spi48)   *spi48   = obj ? atomic_load_explicit(&obj->_spi48, memory_order_relaxed) : 0ULL;
    if (spi49)   *spi49   = obj ? atomic_load_explicit(&obj->_spi49, memory_order_relaxed) : 0ULL;
}

void vphone_pg_extract_ui_state(vphone_pg_bridge_t *pg, void **out_metal_layer,
                                void **out_mode_cb, bool *out_ui_visible,
                                void **out_frame_cb, void **out_frame_cb_ctx) {
    if (out_metal_layer) *out_metal_layer = NULL;
    if (out_mode_cb) *out_mode_cb = NULL;
    if (out_ui_visible) *out_ui_visible = false;
    if (out_frame_cb) *out_frame_cb = NULL;
    if (out_frame_cb_ctx) *out_frame_cb_ctx = NULL;
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj) return;
    @autoreleasepool {
        pthread_mutex_lock(&obj->_frameLock);
        if (out_metal_layer && obj->_metalLayer) *out_metal_layer = (void *)CFBridgingRetain(obj->_metalLayer);
        if (out_mode_cb && obj->_modeChangeBlock) *out_mode_cb = (void *)CFBridgingRetain(obj->_modeChangeBlock);
        if (out_ui_visible) *out_ui_visible = atomic_load_explicit(&obj->_uiVisible, memory_order_acquire);
        if (out_frame_cb) *out_frame_cb = (void *)obj->_frameCb;
        if (out_frame_cb_ctx) *out_frame_cb_ctx = obj->_frameCbCtx;
        pthread_mutex_unlock(&obj->_frameLock);
    }
}

void vphone_pg_apply_ui_state(vphone_pg_bridge_t *pg, void *metal_layer,
                              void *mode_cb, bool ui_visible,
                              void *frame_cb, void *frame_cb_ctx) {
    @autoreleasepool {
        CAMetalLayer *ml = metal_layer ? CFBridgingRelease((CFTypeRef)metal_layer) : nil;
        void (^cb)(uint32_t, uint32_t) = mode_cb ? CFBridgingRelease((CFTypeRef)mode_cb) : nil;
        VPhonePGBridgeObj *obj = pg_obj(pg);
        if (!obj) return;
        pthread_mutex_lock(&obj->_frameLock);
        obj->_metalLayer = ml;
        obj->_modeChangeBlock = cb;
        obj->_frameCb = (vphone_pg_frame_cb_t)frame_cb;
        obj->_frameCbCtx = frame_cb_ctx;
        atomic_store_explicit(&obj->_uiVisible, ui_visible, memory_order_release);
        obj->_frameDirty = true;
        pthread_mutex_unlock(&obj->_frameLock);
    }
}
