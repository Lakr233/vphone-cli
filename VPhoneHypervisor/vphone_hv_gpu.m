#include "vphone_hv_snap.h"
#import "vphone_hv.h"
#import "vphone_hv_gpu_internal.h"

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <ParavirtualizedGraphics/ParavirtualizedGraphics.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <stdatomic.h>
#import <stdlib.h>

#define VPHONE_PG_MMIO_SIZE 0x10000ULL

typedef struct { uint64_t physicalAddress, physicalLength; void *virtualAddress; } VPhonePGGuestRange_t;

@interface PGMemoryMapDescriptor : NSObject
- (void)addRange:(VPhonePGGuestRange_t)range;
@end
@interface PGDeviceDescriptor (VPhonePGPrivate)
@property (nonatomic, retain, nullable) PGMemoryMapDescriptor *memoryMapDescriptor;
@property (nonatomic) BOOL usingIOSurfaceMapper;
@end
@interface PGIOSurfaceHostDeviceDescriptor : NSObject
@property (nonatomic) uint64_t mmioLength;
@property (nonatomic, copy, nullable) bool (^raiseInterrupt)(uint32_t vector);
@property (nonatomic, retain, nullable) PGMemoryMapDescriptor *memoryMapDescriptor;
@end
@protocol VPhonePGDeviceSuspend <NSObject>
@optional
- (void)willSuspend;
- (nullable NSData *)finishSuspend;
- (BOOL)willResumeWithSuspendState:(NSData *)state error:(NSError **)error;
- (void)didResume;
@end

@interface PGIOSurfaceHostDevice : NSObject
- (nullable NSData *)saveState;
- (BOOL)restoreWithSavedState:(NSData *)state error:(NSError **)error;
- (nullable instancetype)initWithDescriptor:(PGIOSurfaceHostDeviceDescriptor *)descriptor;
- (uint64_t)mmioReadAtOffset:(uint64_t)offset;
- (void)mmioWriteAtOffset:(uint64_t)offset value:(uint64_t)value;
- (void)reset;
@end

@implementation VPhonePGBridgeObj

- (instancetype)init {
    if ((self = [super init])) {
        pthread_mutex_init(&_frameLock, NULL);
        pthread_mutex_init(&_irqLock, NULL);
        atomic_init(&_uiVisible, true);
    }
    return self;
}

- (void)dealloc {
    pthread_mutex_destroy(&_frameLock);
    pthread_mutex_destroy(&_irqLock);
}

- (void)setSPI:(uint32_t)spi raise:(bool)raise {
    bool *high = (spi == VPHONE_SPI_IOSFC) ? &_iosfcIrqHigh : &_gfxIrqHigh;
    if (raise) atomic_fetch_add_explicit((spi == VPHONE_SPI_IOSFC) ? &_spi48 : &_spi49, 1ULL, memory_order_relaxed);
    if (!_spiCb) return;
    pthread_mutex_lock(&_irqLock);
    if (raise) {
        if (*high) _spiCb(spi, false, _spiCtx);
        *high = true; _spiCb(spi, true, _spiCtx);
    } else if (*high) {
        *high = false; _spiCb(spi, false, _spiCtx);
    }
    pthread_mutex_unlock(&_irqLock);
}

- (bool)renderCurrentFrameLocked {
    if (atomic_load_explicit(&_destroyed, memory_order_acquire) || !_pgDisplay || !_cmdQueue) return false;
    uint32_t w = _width ? _width : 1488U, h = _height ? _height : 2266U;
    if (!_frameTex || _texWidth != w || _texHeight != h) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:w height:h mipmapped:NO];
        td.usage = _pgDisplay.minimumTextureUsage | MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModeShared;
        _frameTex = [_mtlDevice newTextureWithDescriptor:td];
        _texWidth = _frameTex ? w : 0; _texHeight = _frameTex ? h : 0;
    }
    id<MTLCommandBuffer> cb = _frameTex ? [_cmdQueue commandBuffer] : nil;
    if (!cb || ![_pgDisplay encodeCurrentFrameToCommandBuffer:cb texture:_frameTex region:MTLRegionMake2D(0, 0, w, h)]) {
        return false;
    }

    CAMetalLayer *layer = _metalLayer;
    if (layer) {
        /* Live windowed GPU path: zero CPU readback via GPU blit -> CAMetalLayer drawable. */
        if (atomic_load_explicit(&_uiVisible, memory_order_acquire)) {
            id<CAMetalDrawable> drawable = [layer nextDrawable];
            if (drawable && drawable.texture) {
                uint32_t dw = (uint32_t)drawable.texture.width;
                uint32_t dh = (uint32_t)drawable.texture.height;
                uint32_t cw = w < dw ? w : dw;
                uint32_t ch = h < dh ? h : dh;
                if (cw > 0U && ch > 0U) {
                    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
                    if (blit) {
                        [blit copyFromTexture:_frameTex
                                  sourceSlice:0
                                  sourceLevel:0
                                 sourceOrigin:MTLOriginMake(0, 0, 0)
                                   sourceSize:MTLSizeMake(cw, ch, 1)
                                    toTexture:drawable.texture
                             destinationSlice:0
                             destinationLevel:0
                            destinationOrigin:MTLOriginMake(0, 0, 0)];
                        [blit endEncoding];
                        [cb presentDrawable:drawable];
                    }
                }
            }
        }
        [cb commit];
        _lastCmdBuf = cb;
        return true;
    }

    /* Headless path: preserve exact synchronous completion semantics. */
    [cb commit];
    [cb waitUntilCompleted];
    _lastCmdBuf = nil;
    return cb.status == MTLCommandBufferStatusCompleted;
}

- (void)presentExistingFrame {
    @autoreleasepool {
        pthread_mutex_lock(&_frameLock);
        if (!atomic_load_explicit(&_destroyed, memory_order_acquire) &&
            atomic_load_explicit(&_uiVisible, memory_order_acquire) &&
            _metalLayer && _cmdQueue) {
            if (!_frameTex || _frameDirty) {
                if ([self renderCurrentFrameLocked]) _frameDirty = false;
            } else if (_texWidth > 0U && _texHeight > 0U) {
                id<CAMetalDrawable> drawable = [_metalLayer nextDrawable];
                if (drawable && drawable.texture) {
                    uint32_t dw = (uint32_t)drawable.texture.width;
                    uint32_t dh = (uint32_t)drawable.texture.height;
                    uint32_t cw = _texWidth < dw ? _texWidth : dw;
                    uint32_t ch = _texHeight < dh ? _texHeight : dh;
                    id<MTLCommandBuffer> cb = (cw > 0U && ch > 0U) ? [_cmdQueue commandBuffer] : nil;
                    id<MTLBlitCommandEncoder> blit = cb ? [cb blitCommandEncoder] : nil;
                    if (blit) {
                        [blit copyFromTexture:_frameTex
                                  sourceSlice:0
                                  sourceLevel:0
                                 sourceOrigin:MTLOriginMake(0, 0, 0)
                                   sourceSize:MTLSizeMake(cw, ch, 1)
                                    toTexture:drawable.texture
                             destinationSlice:0
                             destinationLevel:0
                            destinationOrigin:MTLOriginMake(0, 0, 0)];
                        [blit endEncoding];
                        [cb presentDrawable:drawable];
                        [cb commit];
                    }
                }
            }
        }
        pthread_mutex_unlock(&_frameLock);
    }
}

@end

static inline VPhonePGBridgeObj *pg_live(__weak VPhonePGBridgeObj *w) {
    VPhonePGBridgeObj *s = w;
    return (s && !atomic_load_explicit(&s->_destroyed, memory_order_acquire)) ? s : nil;
}

#if defined(__aarch64__)
/* When PGDevice runs in-process (enableProcessIsolation = NO) with PGMemoryMapDescriptor,
 * _PGDevice creates PGLocalTask instances. On macOS 26.x, PGLocalTask implements
 * cursorFromVirtualOffsetInternal:length:needWritable: but inherits PGBaseTask's stub
 * writableCursorFromVirtualOffset:length: (which calls abort()). Forward the missing
 * override while preserving x8 (C++ std::shared_ptr indirect return) and setting w4 = 1. */
SEL g_vphone_pg_sel_cursor_internal = NULL;
IMP g_vphone_pg_imp_cursor_internal = NULL;
__attribute__((naked))
static void vphone_pg_local_writable_cursor_trampoline(void) {
    __asm__ volatile(
        "adrp x9, _g_vphone_pg_sel_cursor_internal@PAGE\n"
        "ldr  x1, [x9, _g_vphone_pg_sel_cursor_internal@PAGEOFF]\n"
        "mov  w4, #1\n"
        "adrp x9, _g_vphone_pg_imp_cursor_internal@PAGE\n"
        "ldr  x9, [x9, _g_vphone_pg_imp_cursor_internal@PAGEOFF]\n"
        "br   x9\n"
    );
}
#endif

static void vphone_pg_patch_inprocess_compat(id<PGDevice> pgDev) {
#if defined(__aarch64__)
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class localTaskCls = objc_getClass("PGLocalTask");
        if (!localTaskCls) return;
        Class superCls = class_getSuperclass(localTaskCls);
        if (!superCls) return;
        SEL selInt = sel_registerName("cursorFromVirtualOffsetInternal:length:needWritable:");
        SEL selWr = sel_registerName("writableCursorFromVirtualOffset:length:");
        Method mInt = class_getInstanceMethod(localTaskCls, selInt);
        Method mWr = class_getInstanceMethod(localTaskCls, selWr);
        Method mBase = class_getInstanceMethod(superCls, selWr);
        if (mInt && mWr && mBase && method_getImplementation(mWr) == method_getImplementation(mBase)) {
            g_vphone_pg_sel_cursor_internal = selInt;
            g_vphone_pg_imp_cursor_internal = method_getImplementation(mInt);
            class_addMethod(localTaskCls, selWr, (IMP)vphone_pg_local_writable_cursor_trampoline,
                            method_getTypeEncoding(mBase));
        }
    });
#endif
    /* _PGDevice initWithDescriptor: enables _supportsLarge{User,Kernel}Tasks whenever
     * memoryMapDescriptor is set, even with enableProcessIsolation = NO where PGLocalTask
     * enforces a 32 GiB task limit and throws "Task size too large" for >32 GiB requests. */
    Class pgCls = object_getClass(pgDev);
    const char *boolIvars[2] = { "_supportsLargeUserTasks", "_supportsLargeKernelTasks" };
    for (size_t i = 0; i < 2; i++) {
        Ivar iv = class_getInstanceVariable(pgCls, boolIvars[i]);
        const char *enc = iv ? ivar_getTypeEncoding(iv) : NULL;
        if (enc && (enc[0] == 'B' || enc[0] == 'c')) {
            *(bool *)((uint8_t *)(__bridge void *)pgDev + ivar_getOffset(iv)) = false;
        }
    }
}

static vphone_pg_bridge_t *vphone_pg_create_internal(
    uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
    uint32_t width, uint32_t height, uint32_t ppi, uint32_t scale,
    vphone_spi_fn spi_cb, void *spi_ctx,
    const char *pg_restore_path, const char *iosfc_restore_path) {
    if (!ram || dram_size < VPHONE_PAGE_SZ) return NULL;
    if (width == 0 || width > 0xffffU) width = 1488U;
    if (height == 0 || height > 0xffffU) height = 2266U;
    double dpi = (ppi >= 72U && ppi <= 1000U) ? (double)ppi : 326.0;
    uint32_t scale_factor = (scale >= 1U && scale <= 4U) ? scale : 2U;

    @autoreleasepool {
        id<MTLDevice> mtl = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> cq = mtl ? [mtl newCommandQueue] : nil;
        Class mmapCls = NSClassFromString(@"PGMemoryMapDescriptor");
        if (!mtl || !cq || !mmapCls) return NULL;

        PGMemoryMapDescriptor *mmapDesc = [[mmapCls alloc] init];
        [mmapDesc addRange:(VPhonePGGuestRange_t){ dram_base, dram_size, ram }];

        VPhonePGBridgeObj *obj = [[VPhonePGBridgeObj alloc] init];
        obj->_mtlDevice = mtl; obj->_cmdQueue = cq; obj->_width = width; obj->_height = height;
        obj->_spiCb = spi_cb; obj->_spiCtx = spi_ctx;
        obj->_displayQueue = dispatch_queue_create("com.vphone.pg.display", DISPATCH_QUEUE_SERIAL);
        __weak VPhonePGBridgeObj *weakObj = obj;

        Class ioDescCls = NSClassFromString(@"PGIOSurfaceHostDeviceDescriptor");
        Class ioDevCls = NSClassFromString(@"PGIOSurfaceHostDevice");
        if (ioDescCls && ioDevCls) {
            PGIOSurfaceHostDeviceDescriptor *ioDesc = [[ioDescCls alloc] init];
            ioDesc.mmioLength = VPHONE_PG_MMIO_SIZE;
            ioDesc.memoryMapDescriptor = mmapDesc;
            ioDesc.raiseInterrupt = ^bool(uint32_t v) { (void)v; [pg_live(weakObj) setSPI:VPHONE_SPI_IOSFC raise:true]; return true; };
            obj->_iosfcDevice = [[ioDevCls alloc] initWithDescriptor:ioDesc];
            if (iosfc_restore_path && iosfc_restore_path[0]) {
                NSData *ioData = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:iosfc_restore_path]];
                if (!obj->_iosfcDevice || !ioData || ioData.length == 0 ||
                    ![obj->_iosfcDevice respondsToSelector:@selector(restoreWithSavedState:error:)]) {
                    fprintf(stderr, "[PG] ERROR: IOSFC restore state missing or unreadable\n");
                    return NULL;
                }
                NSError *ioErr = nil;
                if (![obj->_iosfcDevice restoreWithSavedState:ioData error:&ioErr]) {
                    fprintf(stderr, "[PG] ERROR: IOSFC restore failed: %s\n", ioErr ? ioErr.localizedDescription.UTF8String : "unknown");
                    return NULL;
                }
            }
        }

        PGDeviceDescriptor *devDesc = [[PGDeviceDescriptor alloc] init];
        devDesc.device = mtl; devDesc.mmioLength = VPHONE_PG_MMIO_SIZE; devDesc.displayPortCount = 1;
        if ([devDesc respondsToSelector:NSSelectorFromString(@"setEnableProcessIsolation:")])
            [devDesc setValue:@NO forKey:@"enableProcessIsolation"];
        if ([devDesc respondsToSelector:@selector(setMemoryMapDescriptor:)]) devDesc.memoryMapDescriptor = mmapDesc;
        if ([devDesc respondsToSelector:@selector(setUsingIOSurfaceMapper:)]) devDesc.usingIOSurfaceMapper = (obj->_iosfcDevice != nil);
        devDesc.raiseInterrupt = ^(uint32_t v) { (void)v; [pg_live(weakObj) setSPI:VPHONE_SPI_GFX raise:true]; };

        id<PGDevice> pgDev = nil;
        if (@available(macOS 15.2, *)) {
            pgDev = PGCreateDeviceWithDescriptor(devDesc);
        } else {
            typedef id<PGDevice> (*pg_new_fn)(PGDeviceDescriptor *) NS_RETURNS_RETAINED;
            pg_new_fn fn = (pg_new_fn)dlsym(RTLD_DEFAULT, "PGNewDeviceWithDescriptor");
            if (fn) pgDev = fn(devDesc);
        }
        if (!pgDev) return NULL;
        vphone_pg_patch_inprocess_compat(pgDev);
        obj->_pgDevice = pgDev;
        if (obj->_iosfcDevice) {
            Ivar iv = class_getInstanceVariable([pgDev class], "_mapperService");
            if (iv) object_setIvar(pgDev, iv, obj->_iosfcDevice);
        }
        bool need_did_resume = false;
        if (pg_restore_path && pg_restore_path[0]) {
            NSData *pgData = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:pg_restore_path]];
            if (!pgData || pgData.length == 0 ||
                ![(id)obj->_pgDevice respondsToSelector:@selector(willResumeWithSuspendState:error:)]) {
                fprintf(stderr, "[PG] ERROR: PGDevice restore state missing or unreadable\n");
                [pgDev stop];
                return NULL;
            }
            NSError *pgErr = nil;
            if (![(id<VPhonePGDeviceSuspend>)obj->_pgDevice willResumeWithSuspendState:pgData error:&pgErr]) {
                fprintf(stderr, "[PG] ERROR: PGDevice restore failed: %s\n", pgErr ? pgErr.localizedDescription.UTF8String : "unknown");
                [pgDev stop];
                return NULL;
            }
            need_did_resume = true;
        }

        PGDisplayDescriptor *dispDesc = [[PGDisplayDescriptor alloc] init];
        dispDesc.name = @"Apple Virtual Display";
        dispDesc.sizeInMillimeters = NSMakeSize((double)width * 25.4 / dpi, (double)height * 25.4 / dpi);
        if ([dispDesc respondsToSelector:NSSelectorFromString(@"setScaleFactor:")])
            [dispDesc setValue:@(scale_factor) forKey:@"scaleFactor"];
        dispDesc.queue = obj->_displayQueue;
        dispDesc.modeChangeHandler = ^(PGDisplayCoord_t px, OSType fmt) {
            (void)fmt;
            VPhonePGBridgeObj *s = pg_live(weakObj);
            if (!s) return;
            void (^notify)(uint32_t, uint32_t) = nil;
            pthread_mutex_lock(&s->_frameLock);
            if (px.x > 0 && px.y > 0) {
                if (s->_width != px.x || s->_height != px.y) s->_frameDirty = true;
                s->_width = px.x;
                s->_height = px.y;
                notify = s->_modeChangeBlock;
            }
            pthread_mutex_unlock(&s->_frameLock);
            if (notify) {
                uint32_t nw = px.x, nh = px.y;
                dispatch_async(dispatch_get_main_queue(), ^{ notify(nw, nh); });
            }
        };
        dispDesc.newFrameEventHandler = ^{
            @autoreleasepool {
                VPhonePGBridgeObj *s = pg_live(weakObj);
                if (!s) return;
                pthread_mutex_lock(&s->_frameLock);
                if (s->_metalLayer && atomic_load_explicit(&s->_uiVisible, memory_order_acquire)) {
                    if ([s renderCurrentFrameLocked]) s->_frameDirty = false;
                    else s->_frameDirty = true;
                } else {
                    /* Headless or hidden window: defer GPU encode until screenshot or UI show. */
                    s->_frameDirty = true;
                }
                pthread_mutex_unlock(&s->_frameLock);
                if (atomic_fetch_add_explicit(&s->_frameCount, 1ULL, memory_order_relaxed) == 0ULL) {
                    uint64_t zero = 0ULL;
                    atomic_compare_exchange_strong_explicit(&s->_firstFrameTicks, &zero, mach_absolute_time(),
                                                            memory_order_release, memory_order_relaxed);
                }
            }
        };

        static _Atomic uint32_t s_pg_display_serial = 1U;
        id<PGDisplay> disp = nil;
        for (int attempt = 0; attempt < 8 && !disp; attempt++) {
            uint32_t ser = atomic_fetch_add_explicit(&s_pg_display_serial, 1U, memory_order_relaxed);
            if (ser == 0U) ser = atomic_fetch_add_explicit(&s_pg_display_serial, 1U, memory_order_relaxed);
            disp = [pgDev newDisplayWithDescriptor:dispDesc port:0 serialNum:ser];
            if (!disp) usleep(10000);
        }
        if (!disp) { [pgDev stop]; return NULL; }
        PGDisplayMode *mode = [[PGDisplayMode alloc] initWithSizeInPixels:(PGDisplayCoord_t){(uint16_t)width, (uint16_t)height}
                                                          refreshRateInHz:60.0];
        if (mode) disp.modeList = @[mode];
        obj->_pgDisplay = disp;
        if (need_did_resume && [(id)obj->_pgDevice respondsToSelector:@selector(didResume)]) {
            [(id<VPhonePGDeviceSuspend>)obj->_pgDevice didResume];
        }
        return (vphone_pg_bridge_t *)CFBridgingRetain(obj);
    }
}

vphone_pg_bridge_t *vphone_pg_create(uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
                                     uint32_t width, uint32_t height, vphone_spi_fn spi_cb, void *spi_ctx) {
    return vphone_pg_create_ex(ram, dram_base, dram_size, width, height, 326U, 2U, spi_cb, spi_ctx);
}

void vphone_pg_destroy(vphone_pg_bridge_t *pg) {
    if (!pg) return;
    @autoreleasepool {
        VPhonePGBridgeObj *obj = CFBridgingRelease((CFTypeRef)pg);
        if (!obj) return;
        atomic_store_explicit(&obj->_destroyed, true, memory_order_release);
        pthread_mutex_lock(&obj->_frameLock);
        CFTypeRef dispRef = obj->_pgDisplay ? CFBridgingRetain(obj->_pgDisplay) : NULL;
        obj->_pgDisplay = nil;
        obj->_frameTex = nil;
        obj->_lastCmdBuf = nil;
        obj->_metalLayer = nil;
        obj->_modeChangeBlock = nil;
        obj->_frameDirty = false;
        pthread_mutex_unlock(&obj->_frameLock);
        if (dispRef) CFRelease(dispRef);
        if (obj->_pgDevice) {
            [obj->_pgDevice stop];
            Ivar iv = class_getInstanceVariable([obj->_pgDevice class], "_mapperService");
            if (iv) object_setIvar(obj->_pgDevice, iv, nil);
            obj->_pgDevice = nil;
        }
        if (obj->_displayQueue) dispatch_sync(obj->_displayQueue, ^{});
        obj->_iosfcDevice = nil; obj->_cmdQueue = nil; obj->_mtlDevice = nil;
    }
}

bool vphone_pg_handles_ipa(uint64_t ipa) {
    return (ipa >= VPHONE_GFX_BASE && ipa < VPHONE_GFX_BASE + VPHONE_PG_MMIO_SIZE) ||
           (ipa >= VPHONE_IOSFC_BASE && ipa < VPHONE_IOSFC_BASE + VPHONE_PG_MMIO_SIZE);
}

uint64_t vphone_pg_mmio_read(vphone_pg_bridge_t *pg, uint64_t ipa, uint32_t sz) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj || atomic_load_explicit(&obj->_destroyed, memory_order_acquire)) return 0;
    @autoreleasepool {
        if (ipa >= VPHONE_GFX_BASE && ipa < VPHONE_GFX_BASE + VPHONE_PG_MMIO_SIZE) {
            size_t off = (size_t)(ipa - VPHONE_GFX_BASE); uint64_t res = 0;
            atomic_fetch_add_explicit(&obj->_gfxReads, 1ULL, memory_order_relaxed);
            if (off == 0x1018U) [obj setSPI:VPHONE_SPI_GFX raise:false];
            if (sz == 8U) res = ((uint64_t)[obj->_pgDevice mmioReadAtOffset:off + 4U] << 32) | [obj->_pgDevice mmioReadAtOffset:off];
            else if (sz == 4U) res = [obj->_pgDevice mmioReadAtOffset:off];
            else if (sz == 2U || sz == 1U) res = ([obj->_pgDevice mmioReadAtOffset:(off & ~(size_t)3U)] >> ((off & 3U) * 8U)) & ((sz == 2U) ? 0xFFFFULL : 0xFFULL);
            return res;
        }
        if (ipa >= VPHONE_IOSFC_BASE && ipa < VPHONE_IOSFC_BASE + VPHONE_PG_MMIO_SIZE) {
            uint64_t off = ipa - VPHONE_IOSFC_BASE, res = 0;
            atomic_fetch_add_explicit(&obj->_iosfcReads, 1ULL, memory_order_relaxed);
            if (!obj->_iosfcDevice) return 0;
            if (off == 0x1018U || off == 0x1020U || off == 0x1028U) [obj setSPI:VPHONE_SPI_IOSFC raise:false];
            if (sz == 8U) res = [obj->_iosfcDevice mmioReadAtOffset:off];
            else if (sz == 4U || sz == 2U || sz == 1U) {
                uint64_t m = (sz == 4U) ? 0xFFFFFFFFULL : ((sz == 2U) ? 0xFFFFULL : 0xFFULL);
                res = ([obj->_iosfcDevice mmioReadAtOffset:(off & ~7ULL)] >> ((off & 7ULL) * 8ULL)) & m;
            }
            return res;
        }
        return 0;
    }
}

void vphone_pg_mmio_write(vphone_pg_bridge_t *pg, uint64_t ipa, uint32_t sz, uint64_t val) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj || atomic_load_explicit(&obj->_destroyed, memory_order_acquire)) return;
    @autoreleasepool {
        if (ipa >= VPHONE_GFX_BASE && ipa < VPHONE_GFX_BASE + VPHONE_PG_MMIO_SIZE) {
            size_t off = (size_t)(ipa - VPHONE_GFX_BASE);
            atomic_fetch_add_explicit(&obj->_gfxWrites, 1ULL, memory_order_relaxed);
            if (sz == 8U) {
                [obj->_pgDevice mmioWriteAtOffset:off value:(uint32_t)val];
                [obj->_pgDevice mmioWriteAtOffset:off + 4U value:(uint32_t)(val >> 32)];
            } else if (sz == 4U) {
                [obj->_pgDevice mmioWriteAtOffset:off value:(uint32_t)val];
            } else if (sz == 2U || sz == 1U) {
                size_t aligned = off & ~(size_t)3U;
                uint32_t cur = [obj->_pgDevice mmioReadAtOffset:aligned], sh = (uint32_t)((off & 3U) * 8U), m = (sz == 2U) ? 0xFFFFU : 0xFFU;
                [obj->_pgDevice mmioWriteAtOffset:aligned value:(cur & ~(m << sh)) | (((uint32_t)val & m) << sh)];
            }
        } else if (ipa >= VPHONE_IOSFC_BASE && ipa < VPHONE_IOSFC_BASE + VPHONE_PG_MMIO_SIZE) {
            uint64_t off = ipa - VPHONE_IOSFC_BASE;
            atomic_fetch_add_explicit(&obj->_iosfcWrites, 1ULL, memory_order_relaxed);
            if (!obj->_iosfcDevice) return;
            if (off == 0x1020U) [obj setSPI:VPHONE_SPI_IOSFC raise:false];
            if (sz == 8U) [obj->_iosfcDevice mmioWriteAtOffset:off value:val];
            else if (sz == 4U) [obj->_iosfcDevice mmioWriteAtOffset:off value:(val & 0xFFFFFFFFULL)];
        }
    }
}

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
        if (pending && pending.status != MTLCommandBufferStatusCompleted && pending.status != MTLCommandBufferStatusError) {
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
        CGImageDestinationRef dst = url ? CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL) : NULL;
        if (dst) {
            CGImageDestinationAddImage(dst, img, NULL);
            if (CGImageDestinationFinalize(dst)) rc = 0;
            CFRelease(dst);
        }
        CGImageRelease(img);
        return rc;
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

void *vphone_pg_get_iosurface_host_device(const vphone_pg_bridge_t *pg) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj || atomic_load_explicit(&obj->_destroyed, memory_order_acquire)) return NULL;
    return (__bridge void *)obj->_iosfcDevice;
}

vphone_pg_bridge_t *vphone_pg_create_ex(uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
                                        uint32_t width, uint32_t height, uint32_t ppi, uint32_t scale,
                                        vphone_spi_fn spi_cb, void *spi_ctx) {
    return vphone_pg_create_internal(ram, dram_base, dram_size, width, height, ppi, scale, spi_cb, spi_ctx, NULL, NULL);
}

vphone_pg_bridge_t *vphone_pg_create_restore(
    uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
    uint32_t width, uint32_t height, uint32_t ppi, uint32_t scale,
    vphone_spi_fn spi_cb, void *spi_ctx,
    const char *pg_path, const char *iosfc_path) {
    return vphone_pg_create_internal(ram, dram_base, dram_size, width, height, ppi, scale, spi_cb, spi_ctx, pg_path, iosfc_path);
}

int vphone_pg_save_state(vphone_pg_bridge_t *pg, const char *pg_path, const char *iosfc_path) {
    if (!pg || !pg_path || !iosfc_path) return -1;
    @autoreleasepool {
        VPhonePGBridgeObj *obj = (__bridge VPhonePGBridgeObj *)pg;
        if (!obj->_pgDevice ||
            ![(id)obj->_pgDevice respondsToSelector:@selector(willSuspend)] ||
            ![(id)obj->_pgDevice respondsToSelector:@selector(finishSuspend)]) {
            return -1;
        }
        [(id<VPhonePGDeviceSuspend>)obj->_pgDevice willSuspend];
        NSData *pgData = [(id<VPhonePGDeviceSuspend>)obj->_pgDevice finishSuspend];
        if (!pgData || pgData.length == 0 ||
            vphone_snap_write_file_0600(pg_path, pgData.bytes, (size_t)pgData.length) != 0) {
            return -1;
        }
        if (!obj->_iosfcDevice || ![obj->_iosfcDevice respondsToSelector:@selector(saveState)]) {
            return -1;
        }
        NSData *ioData = [obj->_iosfcDevice saveState];
        if (!ioData || ioData.length == 0 ||
            vphone_snap_write_file_0600(iosfc_path, ioData.bytes, (size_t)ioData.length) != 0) {
            return -1;
        }
    }
    return 0;
}

void vphone_pg_extract_ui_state(vphone_pg_bridge_t *pg, void **out_metal_layer,
                                void **out_mode_cb, bool *out_ui_visible) {
    if (out_metal_layer) *out_metal_layer = NULL;
    if (out_mode_cb) *out_mode_cb = NULL;
    if (out_ui_visible) *out_ui_visible = false;
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj) return;
    @autoreleasepool {
        pthread_mutex_lock(&obj->_frameLock);
        if (out_metal_layer && obj->_metalLayer) *out_metal_layer = (void *)CFBridgingRetain(obj->_metalLayer);
        if (out_mode_cb && obj->_modeChangeBlock) *out_mode_cb = (void *)CFBridgingRetain(obj->_modeChangeBlock);
        if (out_ui_visible) *out_ui_visible = atomic_load_explicit(&obj->_uiVisible, memory_order_acquire);
        pthread_mutex_unlock(&obj->_frameLock);
    }
}

void vphone_pg_apply_ui_state(vphone_pg_bridge_t *pg, void *metal_layer,
                              void *mode_cb, bool ui_visible) {
    @autoreleasepool {
        CAMetalLayer *ml = metal_layer ? CFBridgingRelease((CFTypeRef)metal_layer) : nil;
        void (^cb)(uint32_t, uint32_t) = mode_cb ? CFBridgingRelease((CFTypeRef)mode_cb) : nil;
        VPhonePGBridgeObj *obj = pg_obj(pg);
        if (!obj) return;
        pthread_mutex_lock(&obj->_frameLock);
        obj->_metalLayer = ml;
        obj->_modeChangeBlock = cb;
        atomic_store_explicit(&obj->_uiVisible, ui_visible, memory_order_release);
        obj->_frameDirty = true;
        pthread_mutex_unlock(&obj->_frameLock);
    }
}
