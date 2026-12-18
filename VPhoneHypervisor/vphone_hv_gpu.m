#import "vphone_hv.h"
#import "vphone_hv_ui.h"

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <ParavirtualizedGraphics/ParavirtualizedGraphics.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <math.h>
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
@interface PGIOSurfaceHostDevice : NSObject
- (nullable instancetype)initWithDescriptor:(PGIOSurfaceHostDeviceDescriptor *)descriptor;
- (uint64_t)mmioReadAtOffset:(uint64_t)offset;
- (void)mmioWriteAtOffset:(uint64_t)offset value:(uint64_t)value;
- (void)reset;
@end

@interface VPhonePGBridgeObj : NSObject {
@public
    id<MTLDevice> _mtlDevice;
    id<MTLCommandQueue> _cmdQueue;
    id<MTLTexture> _frameTex;
    id<MTLCommandBuffer> _lastCmdBuf;
    id<PGDevice> _pgDevice;
    id<PGDisplay> _pgDisplay;
    PGIOSurfaceHostDevice *_iosfcDevice;
    dispatch_queue_t _displayQueue;
    pthread_mutex_t _frameLock, _irqLock;
    uint32_t _width, _height, _texWidth, _texHeight;
    _Atomic uint64_t _frameCount, _gfxReads, _gfxWrites, _iosfcReads, _iosfcWrites, _spi48, _spi49;
    bool _gfxIrqHigh, _iosfcIrqHigh;
    _Atomic bool _destroyed;
    _Atomic bool _uiVisible;
    vphone_spi_fn _spiCb;
    void *_spiCtx;
    /* Optional live presentation sink (nil in headless mode -> zero AppKit touch) */
    __weak CAMetalLayer *_metalLayer;
    void (^_modeChangeBlock)(uint32_t w, uint32_t h);
}
- (void)presentExistingFrame;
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
            _frameTex && _metalLayer && _cmdQueue && _texWidth > 0U && _texHeight > 0U) {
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
        pthread_mutex_unlock(&_frameLock);
    }
}

@end

static inline VPhonePGBridgeObj *pg_obj(const vphone_pg_bridge_t *pg) {
    return pg ? (__bridge VPhonePGBridgeObj *)(const void *)pg : nil;
}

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

vphone_pg_bridge_t *vphone_pg_create_ex(uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
                                        uint32_t width, uint32_t height, uint32_t ppi, uint32_t scale,
                                        vphone_spi_fn spi_cb, void *spi_ctx) {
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

        PGDisplayDescriptor *dispDesc = [[PGDisplayDescriptor alloc] init];
        dispDesc.name = @"vPhone";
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
                pthread_mutex_lock(&s->_frameLock); [s renderCurrentFrameLocked]; pthread_mutex_unlock(&s->_frameLock);
                atomic_fetch_add_explicit(&s->_frameCount, 1ULL, memory_order_relaxed);
            }
        };

        id<PGDisplay> disp = [pgDev newDisplayWithDescriptor:dispDesc port:0 serialNum:0x56504831U];
        if (!disp) { [pgDev stop]; return NULL; }
        PGDisplayMode *mode = [[PGDisplayMode alloc] initWithSizeInPixels:(PGDisplayCoord_t){(uint16_t)width, (uint16_t)height}
                                                          refreshRateInHz:60.0];
        if (mode) disp.modeList = @[mode];
        obj->_pgDisplay = disp;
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
        if (!obj->_frameTex) [obj renderCurrentFrameLocked];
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

/* ---------- Interactive AppKit Metal Window (vphone_hv_ui.h) ---------- */

/* macOS virtual keycode (kVK_*) -> Linux evdev keycode (KEY_*). Returns 0 if unmapped. */
static uint16_t vphone_macos_vk_to_linux(uint16_t vk) {
    switch (vk) {
        case 0x00: return 30;  /* A */
        case 0x01: return 31;  /* S */
        case 0x02: return 32;  /* D */
        case 0x03: return 33;  /* F */
        case 0x04: return 35;  /* H */
        case 0x05: return 34;  /* G */
        case 0x06: return 44;  /* Z */
        case 0x07: return 45;  /* X */
        case 0x08: return 46;  /* C */
        case 0x09: return 47;  /* V */
        case 0x0A: return 86;  /* ISO Section -> KEY_102ND */
        case 0x0B: return 48;  /* B */
        case 0x0C: return 16;  /* Q */
        case 0x0D: return 17;  /* W */
        case 0x0E: return 18;  /* E */
        case 0x0F: return 19;  /* R */
        case 0x10: return 21;  /* Y */
        case 0x11: return 20;  /* T */
        case 0x12: return 2;   /* 1 */
        case 0x13: return 3;   /* 2 */
        case 0x14: return 4;   /* 3 */
        case 0x15: return 5;   /* 4 */
        case 0x16: return 7;   /* 6 */
        case 0x17: return 6;   /* 5 */
        case 0x18: return 13;  /* = */
        case 0x19: return 10;  /* 9 */
        case 0x1A: return 8;   /* 7 */
        case 0x1B: return 12;  /* - */
        case 0x1C: return 9;   /* 8 */
        case 0x1D: return 11;  /* 0 */
        case 0x1E: return 27;  /* ] */
        case 0x1F: return 24;  /* O */
        case 0x20: return 22;  /* U */
        case 0x21: return 26;  /* [ */
        case 0x22: return 23;  /* I */
        case 0x23: return 25;  /* P */
        case 0x24: return 28;  /* Return -> KEY_ENTER */
        case 0x25: return 38;  /* L */
        case 0x26: return 36;  /* J */
        case 0x27: return 40;  /* ' */
        case 0x28: return 37;  /* K */
        case 0x29: return 39;  /* ; */
        case 0x2A: return 43;  /* \ */
        case 0x2B: return 51;  /* , */
        case 0x2C: return 53;  /* / */
        case 0x2D: return 49;  /* N */
        case 0x2E: return 50;  /* M */
        case 0x2F: return 52;  /* . */
        case 0x30: return 15;  /* Tab */
        case 0x31: return 57;  /* Space */
        case 0x32: return 41;  /* ` */
        case 0x33: return 14;  /* Delete -> KEY_BACKSPACE */
        case 0x35: return 1;   /* Escape */
        case 0x36: return 126; /* Right Command -> KEY_RIGHTMETA */
        case 0x37: return 125; /* Left Command -> KEY_LEFTMETA */
        case 0x38: return 42;  /* Left Shift */
        case 0x39: return 58;  /* CapsLock */
        case 0x3A: return 56;  /* Left Option -> KEY_LEFTALT */
        case 0x3B: return 29;  /* Left Control */
        case 0x3C: return 54;  /* Right Shift */
        case 0x3D: return 100; /* Right Option -> KEY_RIGHTALT */
        case 0x3E: return 97;  /* Right Control */
        case 0x41: return 83;  /* KP . */
        case 0x43: return 55;  /* KP * */
        case 0x45: return 78;  /* KP + */
        case 0x47: return 69;  /* KP Clear -> KEY_NUMLOCK */
        case 0x48: return 115; /* Volume Up */
        case 0x49: return 114; /* Volume Down */
        case 0x4A: return 113; /* Mute */
        case 0x4B: return 98;  /* KP / */
        case 0x4C: return 96;  /* KP Enter */
        case 0x4E: return 74;  /* KP - */
        case 0x51: return 117; /* KP = */
        case 0x52: return 82;  /* KP 0 */
        case 0x53: return 79;  /* KP 1 */
        case 0x54: return 80;  /* KP 2 */
        case 0x55: return 81;  /* KP 3 */
        case 0x56: return 75;  /* KP 4 */
        case 0x57: return 76;  /* KP 5 */
        case 0x58: return 77;  /* KP 6 */
        case 0x59: return 71;  /* KP 7 */
        case 0x5B: return 72;  /* KP 8 */
        case 0x5C: return 73;  /* KP 9 */
        case 0x60: return 63;  /* F5 */
        case 0x61: return 64;  /* F6 */
        case 0x62: return 65;  /* F7 */
        case 0x63: return 61;  /* F3 */
        case 0x64: return 66;  /* F8 */
        case 0x65: return 67;  /* F9 */
        case 0x67: return 87;  /* F11 */
        case 0x6D: return 68;  /* F10 */
        case 0x6F: return 88;  /* F12 */
        case 0x72: return 110; /* Help / Insert */
        case 0x73: return 102; /* Home */
        case 0x74: return 104; /* PageUp */
        case 0x75: return 111; /* Forward Delete */
        case 0x76: return 62;  /* F4 */
        case 0x77: return 107; /* End */
        case 0x78: return 60;  /* F2 */
        case 0x79: return 109; /* PageDown */
        case 0x7A: return 59;  /* F1 */
        case 0x7B: return 105; /* Left */
        case 0x7C: return 106; /* Right */
        case 0x7D: return 108; /* Down */
        case 0x7E: return 103; /* Up */
        default:   return 0;
    }
}

@interface VPhoneMetalView : NSView {
@public
    __weak VPhonePGBridgeObj *_pg;
    vphone_ui_touch_fn _touchCb;
    vphone_ui_key_fn _keyCb;
    void *_ctx;
    uint32_t _guestWidth;
    uint32_t _guestHeight;
    BOOL _touchActive;
    NSEventModifierFlags _lastModFlags;
}
@property (nonatomic, readonly) CAMetalLayer *metalLayer;
- (void)updateGuestSizeWithWidth:(uint32_t)w height:(uint32_t)h;
@end

@implementation VPhoneMetalView

- (instancetype)initWithFrame:(NSRect)frameRect {
    if ((self = [super initWithFrame:frameRect])) {
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
        _guestWidth = 1488U;
        _guestHeight = 2266U;
    }
    return self;
}

- (CALayer *)makeBackingLayer {
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = NO;
    layer.contentsGravity = kCAGravityResizeAspect;
    layer.displaySyncEnabled = YES;
    layer.backgroundColor = [NSColor colorWithSRGBRed:(CGFloat)0x1a / 255.0
                                                green:(CGFloat)0x1a / 255.0
                                                 blue:(CGFloat)0x1a / 255.0
                                                alpha:1.0].CGColor;
    return layer;
}

- (BOOL)wantsUpdateLayer { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }

- (CAMetalLayer *)metalLayer {
    return (CAMetalLayer *)self.layer;
}

- (void)updateGuestSizeWithWidth:(uint32_t)w height:(uint32_t)h {
    if (w == 0U || h == 0U) return;
    _guestWidth = w;
    _guestHeight = h;
    CAMetalLayer *ml = self.metalLayer;
    if (ml) ml.drawableSize = CGSizeMake((CGFloat)w, (CGFloat)h);
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    CAMetalLayer *ml = self.metalLayer;
    if (ml && self.window) ml.contentsScale = self.window.backingScaleFactor;
}

- (void)emitTouchEvent:(NSEvent *)event down:(BOOL)down {
    if (!_touchCb) return;
    NSRect bounds = self.bounds;
    if (bounds.size.width <= 0.0 || bounds.size.height <= 0.0) return;

    double gw = (double)(_guestWidth ? _guestWidth : 1488U);
    double gh = (double)(_guestHeight ? _guestHeight : 2266U);
    double srcAspect = gw / gh;
    double viewW = (double)bounds.size.width;
    double viewH = (double)bounds.size.height;
    double viewAspect = viewW / viewH;

    double drawW, drawH, drawX, drawY;
    if (viewAspect > srcAspect) {
        drawH = viewH;
        drawW = viewH * srcAspect;
        drawX = (viewW - drawW) * 0.5;
        drawY = 0.0;
    } else {
        drawW = viewW;
        drawH = viewW / srcAspect;
        drawX = 0.0;
        drawY = (viewH - drawH) * 0.5;
    }

    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    double nx = ((double)p.x - drawX) / drawW;
    double ny = 1.0 - (((double)p.y - drawY) / drawH);
    if (nx < 0.0) nx = 0.0; else if (nx > 1.0) nx = 1.0;
    if (ny < 0.0) ny = 0.0; else if (ny > 1.0) ny = 1.0;

    uint16_t ax = (uint16_t)llround(nx * 32767.0);
    uint16_t ay = (uint16_t)llround(ny * 32767.0);
    _touchCb(ax, ay, down ? true : false, _ctx);
}

- (void)mouseDown:(NSEvent *)event {
    [self.window makeFirstResponder:self];
    _touchActive = YES;
    [self emitTouchEvent:event down:YES];
}

- (void)mouseDragged:(NSEvent *)event {
    if (_touchActive) [self emitTouchEvent:event down:YES];
}

- (void)mouseUp:(NSEvent *)event {
    if (!_touchActive) return;
    _touchActive = NO;
    [self emitTouchEvent:event down:NO];
}

- (void)keyDown:(NSEvent *)event {
    if (!_keyCb || event.isARepeat) return;
    uint16_t code = vphone_macos_vk_to_linux(event.keyCode);
    if (code) _keyCb(code, true, _ctx);
}

- (void)keyUp:(NSEvent *)event {
    if (!_keyCb) return;
    uint16_t code = vphone_macos_vk_to_linux(event.keyCode);
    if (code) _keyCb(code, false, _ctx);
}

- (void)flagsChanged:(NSEvent *)event {
    if (!_keyCb) return;
    NSEventModifierFlags flags = event.modifierFlags;
    uint16_t vk = event.keyCode;
    uint16_t code = vphone_macos_vk_to_linux(vk);
    if (!code) { _lastModFlags = flags; return; }

    NSEventModifierFlags mask = 0;
    switch (vk) {
        case 0x38: case 0x3C: mask = NSEventModifierFlagShift; break;
        case 0x3B: case 0x3E: mask = NSEventModifierFlagControl; break;
        case 0x3A: case 0x3D: mask = NSEventModifierFlagOption; break;
        case 0x37: case 0x36: mask = NSEventModifierFlagCommand; break;
        case 0x39:            mask = NSEventModifierFlagCapsLock; break;
        default: break;
    }
    if (mask) {
        BOOL wasDown = (_lastModFlags & mask) != 0;
        BOOL isDown  = (flags & mask) != 0;
        if (isDown != wasDown) _keyCb(code, isDown ? true : false, _ctx);
    }
    _lastModFlags = flags;
}

@end

@interface VPhoneUIController : NSObject <NSApplicationDelegate, NSWindowDelegate> {
@public
    __weak VPhonePGBridgeObj *_pg;
    NSWindow *_window;
    VPhoneMetalView *_view;
    vphone_ui_button_fn _btnCb;
    vphone_ui_close_fn _closeCb;
    void *_ctx;
    BOOL _closed;
}
- (void)detachAndCloseNotify:(BOOL)notify;
@end

static bool g_ui_running = false;
static _Atomic bool g_ui_stop_requested = false;
static VPhoneUIController *g_ui_controller = nil;

static void vphone_ui_stop_runloop_main(void) {
    [NSApp stop:nil];
    NSEvent *ev = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                     location:NSZeroPoint
                                modifierFlags:0
                                    timestamp:0
                                 windowNumber:0
                                      context:nil
                                      subtype:0
                                        data1:0
                                        data2:0];
    if (ev) [NSApp postEvent:ev atStart:YES];
}

@implementation VPhoneUIController

- (void)pulseButton:(uint8_t)pin {
    vphone_ui_button_fn cb = _btnCb;
    void *ctx = _ctx;
    if (!cb || _closed) return;
    cb(pin, true, ctx);
    __weak VPhoneUIController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(80 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        VPhoneUIController *s = weakSelf;
        if (s && !s->_closed && s->_btnCb) s->_btnCb(pin, false, s->_ctx);
    });
}

- (void)actionHome:(id)sender    { (void)sender; [self pulseButton:VPHONE_UI_BTN_HOME]; }
- (void)actionPower:(id)sender   { (void)sender; [self pulseButton:VPHONE_UI_BTN_POWER]; }
- (void)actionVolUp:(id)sender   { (void)sender; [self pulseButton:VPHONE_UI_BTN_VOL_UP]; }
- (void)actionVolDown:(id)sender { (void)sender; [self pulseButton:VPHONE_UI_BTN_VOL_DOWN]; }

- (void)actionQuit:(id)sender {
    (void)sender;
    [self detachAndCloseNotify:YES];
    g_ui_running = false;
    g_ui_controller = nil;
    vphone_ui_stop_runloop_main();
}

- (void)detachAndCloseNotify:(BOOL)notify {
    if (_closed) return;
    _closed = YES;

    VPhonePGBridgeObj *pg = _pg;
    if (pg) {
        pthread_mutex_lock(&pg->_frameLock);
        pg->_metalLayer = nil;
        pg->_modeChangeBlock = nil;
        pthread_mutex_unlock(&pg->_frameLock);
    }

    NSWindow *w = _window;
    _window = nil;
    if (w) {
        w.delegate = nil;
        [w orderOut:nil];
        [w close];
    }
    _view = nil;

    if (notify && _closeCb) {
        vphone_ui_close_fn cb = _closeCb;
        _closeCb = NULL;
        cb(_ctx);
    }
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    [self detachAndCloseNotify:YES];
    g_ui_running = false;
    g_ui_controller = nil;
    vphone_ui_stop_runloop_main();
}

- (void)windowDidChangeOcclusionState:(NSNotification *)notification {
    (void)notification;
    VPhonePGBridgeObj *pg = _pg;
    NSWindow *w = _window;
    if (!pg || !w) return;
    bool visible = (w.occlusionState & NSWindowOcclusionStateVisible) != 0;
    atomic_store_explicit(&pg->_uiVisible, visible, memory_order_release);
    if (visible) [pg presentExistingFrame];
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    (void)sender;
    [self detachAndCloseNotify:YES];
    g_ui_running = false;
    g_ui_controller = nil;
    vphone_ui_stop_runloop_main();
    return NSTerminateCancel;
}

@end

static NSMenu *vphone_ui_build_menu(VPhoneUIController *ctrl, NSString *appTitle) {
    NSMenu *bar = [[NSMenu alloc] init];

    /* App menu (intentionally omits Cmd+H Hide so Cmd+H triggers Guest Home) */
    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:appTitle];
    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Quit %@", appTitle]
                                                      action:@selector(actionQuit:)
                                               keyEquivalent:@"q"];
    quitItem.target = ctrl;
    [appMenu addItem:quitItem];
    appItem.submenu = appMenu;
    [bar addItem:appItem];

    /* Device menu */
    NSMenuItem *devItem = [[NSMenuItem alloc] init];
    NSMenu *devMenu = [[NSMenu alloc] initWithTitle:@"Device"];

    NSMenuItem *homeItem = [[NSMenuItem alloc] initWithTitle:@"Home" action:@selector(actionHome:) keyEquivalent:@"h"];
    homeItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    homeItem.target = ctrl;
    [devMenu addItem:homeItem];

    NSMenuItem *powerItem = [[NSMenuItem alloc] initWithTitle:@"Lock / Power" action:@selector(actionPower:) keyEquivalent:@"l"];
    powerItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    powerItem.target = ctrl;
    [devMenu addItem:powerItem];

    [devMenu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *volUpItem = [[NSMenuItem alloc] initWithTitle:@"Volume Up" action:@selector(actionVolUp:) keyEquivalent:@"="];
    volUpItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    volUpItem.target = ctrl;
    [devMenu addItem:volUpItem];

    NSMenuItem *volDownItem = [[NSMenuItem alloc] initWithTitle:@"Volume Down" action:@selector(actionVolDown:) keyEquivalent:@"-"];
    volDownItem.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    volDownItem.target = ctrl;
    [devMenu addItem:volDownItem];

    devItem.submenu = devMenu;
    [bar addItem:devItem];

    return bar;
}

void vphone_ui_run_window(vphone_pg_bridge_t *pg, const char *title,
                          vphone_ui_touch_fn touch_cb, vphone_ui_key_fn key_cb,
                          vphone_ui_button_fn btn_cb, vphone_ui_close_fn close_cb, void *ctx) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj || atomic_load_explicit(&obj->_destroyed, memory_order_acquire)) return;

    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

        uint32_t gw = 1488U, gh = 2266U;
        pthread_mutex_lock(&obj->_frameLock);
        if (obj->_width > 0U && obj->_height > 0U) { gw = obj->_width; gh = obj->_height; }
        pthread_mutex_unlock(&obj->_frameLock);

        NSRect screenFrame = [NSScreen mainScreen] ? [NSScreen mainScreen].visibleFrame : NSMakeRect(0, 0, 1440, 900);
        CGFloat maxH = floor(screenFrame.size.height * 0.78);
        CGFloat maxW = floor(screenFrame.size.width * 0.78);
        CGFloat aspect = (CGFloat)gw / (CGFloat)gh;
        CGFloat winH = maxH;
        CGFloat winW = floor(winH * aspect);
        if (winW > maxW) {
            winW = maxW;
            winH = floor(winW / aspect);
        }
        if (winW < 280.0) { winW = 280.0; winH = floor(winW / aspect); }

        NSRect contentRect = NSMakeRect(0, 0, winW, winH);
        NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                  NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
        NSWindow *window = [[NSWindow alloc] initWithContentRect:contentRect
                                                       styleMask:style
                                                         backing:NSBackingStoreBuffered
                                                           defer:NO];
        window.releasedWhenClosed = NO;
        window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        window.backgroundColor = [NSColor colorWithSRGBRed:(CGFloat)0x1a / 255.0
                                                     green:(CGFloat)0x1a / 255.0
                                                      blue:(CGFloat)0x1a / 255.0
                                                     alpha:1.0];
        NSString *winTitle = (title && title[0] != '\0') ? [NSString stringWithUTF8String:title] : @"vPhone";
        window.title = winTitle ? winTitle : @"vPhone";
        window.contentAspectRatio = NSMakeSize((CGFloat)gw, (CGFloat)gh);
        window.contentMinSize = NSMakeSize(240.0, floor(240.0 / aspect));

        VPhoneMetalView *view = [[VPhoneMetalView alloc] initWithFrame:contentRect];
        view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        view->_pg = obj;
        view->_touchCb = touch_cb;
        view->_keyCb = key_cb;
        view->_ctx = ctx;

        CAMetalLayer *ml = view.metalLayer;
        ml.device = obj->_mtlDevice;
        ml.contentsScale = window.backingScaleFactor;
        [view updateGuestSizeWithWidth:gw height:gh];

        window.contentView = view;

        VPhoneUIController *ctrl = [[VPhoneUIController alloc] init];
        ctrl->_pg = obj;
        ctrl->_window = window;
        ctrl->_view = view;
        ctrl->_btnCb = btn_cb;
        ctrl->_closeCb = close_cb;
        ctrl->_ctx = ctx;

        window.delegate = ctrl;
        [NSApp setDelegate:ctrl];
        [NSApp setMainMenu:vphone_ui_build_menu(ctrl, window.title)];

        __weak VPhoneMetalView *weakView = view;
        __weak NSWindow *weakWindow = window;
        pthread_mutex_lock(&obj->_frameLock);
        obj->_metalLayer = ml;
        obj->_modeChangeBlock = ^(uint32_t nw, uint32_t nh) {
            VPhoneMetalView *sv = weakView;
            NSWindow *sw = weakWindow;
            if (sv) [sv updateGuestSizeWithWidth:nw height:nh];
            if (sw && nw > 0U && nh > 0U) sw.contentAspectRatio = NSMakeSize((CGFloat)nw, (CGFloat)nh);
        };
        pthread_mutex_unlock(&obj->_frameLock);
        atomic_store_explicit(&obj->_uiVisible, true, memory_order_release);

        g_ui_controller = ctrl;
        g_ui_running = true;

        [window center];
        [window makeKeyAndOrderFront:nil];
        [window makeFirstResponder:view];
        [NSApp activate];

        /* If a frame was already rendered before the window opened, display it immediately. */
        [obj presentExistingFrame];

        if (!atomic_load_explicit(&g_ui_stop_requested, memory_order_acquire)) {
            [NSApp run];
        }

        /* Ensure clean detachment if runloop exited externally. */
        if (g_ui_controller == ctrl) {
            [ctrl detachAndCloseNotify:NO];
            g_ui_controller = nil;
        }
        g_ui_running = false;
        atomic_store_explicit(&g_ui_stop_requested, false, memory_order_release);
        [NSApp setDelegate:nil];
    }
}

void vphone_ui_stop(void) {
    atomic_store_explicit(&g_ui_stop_requested, true, memory_order_release);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_ui_running) return;
        g_ui_running = false;
        if (g_ui_controller) {
            [g_ui_controller detachAndCloseNotify:NO];
            g_ui_controller = nil;
        }
        vphone_ui_stop_runloop_main();
    });
}
