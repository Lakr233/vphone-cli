#include "vphone_hv_snap.h"
#import "vphone_hv.h"
#import "vphone_hv_gpu_internal.h"
#import "vphone_hv_qos.h"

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
@property (nonatomic, copy, nullable) NSString *cachePath;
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

const void *const k_vphone_pg_display_queue_key = &k_vphone_pg_display_queue_key;

@implementation VPhonePGBridgeObj

- (instancetype)init {
    if ((self = [super init])) {
        pthread_mutex_init(&_frameLock, NULL);
        pthread_mutex_init(&_irqLock, NULL);
        pthread_mutex_init(&_gfxMmioLock, NULL);
        pthread_mutex_init(&_iosfcMmioLock, NULL);
        atomic_init(&_uiVisible, true);
        atomic_init(&_presentQueued, false);
        _presentQueue = dispatch_queue_create("com.vphone.pg.present",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    }
    return self;
}

- (void)releaseExportPoolLocked {
    for (int i = 0; i < 3; i++) {
        if (_exportSurfaces[i]) { CFRelease(_exportSurfaces[i]); _exportSurfaces[i] = NULL; }
    }
    _exportWidth = 0;
    _exportHeight = 0;
}

- (void)dealloc {
    [self releaseExportPoolLocked];
    pthread_mutex_destroy(&_frameLock);
    pthread_mutex_destroy(&_irqLock);
    pthread_mutex_destroy(&_gfxMmioLock);
    pthread_mutex_destroy(&_iosfcMmioLock);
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
    if (!cb || ![_pgDisplay encodeCurrentFrameToCommandBuffer:cb
                                                      texture:_frameTex
                                                       region:MTLRegionMake2D(0, 0, w, h)]) {
        return false;
    }

    if (_metalLayer) {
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

/* Shows the newest frame in the window. nextDrawable waits for the Mac's screen, and the guest's next frame waits
 * for newFrameEventHandler, so a drawable is only ever taken on a queue of its own: on a 60 Hz screen the guest
 * keeps its 120 frames a second, and the window shows the newest of them at each refresh. */
- (void)presentExistingFrame {
    if (atomic_exchange_explicit(&_presentQueued, true, memory_order_acq_rel)) return;
    __weak VPhonePGBridgeObj *weakSelf = self;
    dispatch_async(_presentQueue, ^{ @autoreleasepool { [weakSelf presentNewestFrame]; } });
}

- (CAMetalLayer *)visibleLayer {
    if (atomic_load_explicit(&_destroyed, memory_order_acquire) || !atomic_load_explicit(&_uiVisible, memory_order_acquire)) return nil;
    pthread_mutex_lock(&_frameLock);
    CAMetalLayer *layer = _metalLayer;
    pthread_mutex_unlock(&_frameLock);
    return layer;
}

- (void)presentNewestFrame {
    CAMetalLayer *layer = [self visibleLayer];
    id<CAMetalDrawable> drawable = [layer nextDrawable];
    /* From here on a new frame asks for another round, so none is missed. */
    (void)atomic_exchange_explicit(&_presentQueued, false, memory_order_seq_cst);
    /* A window that appeared or changed its layer until now could not ask, and a guest whose picture stands
     * still sends no further frame. */
    CAMetalLayer *now = [self visibleLayer];
    if (now != layer) {
        if (now) [self presentExistingFrame];
        return;
    }
    id<MTLTexture> target = drawable.texture;
    if (!target) return;
    bool presented = false;
    pthread_mutex_lock(&_frameLock);
    if (!atomic_load_explicit(&_destroyed, memory_order_acquire) && _cmdQueue && _metalLayer == layer) {
        if ((!_frameTex || _frameDirty) && [self renderCurrentFrameLocked]) _frameDirty = false;
        NSUInteger cw = MIN((NSUInteger)_texWidth, target.width), ch = MIN((NSUInteger)_texHeight, target.height);
        id<MTLCommandBuffer> cb = (_frameTex && cw > 0U && ch > 0U) ? [_cmdQueue commandBuffer] : nil;
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (blit) {
            [blit copyFromTexture:_frameTex
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(cw, ch, 1)
                        toTexture:target
                 destinationSlice:0
                 destinationLevel:0
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            [blit endEncoding];
            [cb presentDrawable:drawable];
            [cb commit];
            presented = true;
        }
    }
    pthread_mutex_unlock(&_frameLock);
    if (presented) vphone_hv_qos_note_preview();
}

@end

static inline VPhonePGBridgeObj *pg_live(__weak VPhonePGBridgeObj *w) {
    VPhonePGBridgeObj *s = w;
    return (s && !atomic_load_explicit(&s->_destroyed, memory_order_acquire)) ? s : nil;
}

/* Has the framework run the graphics of each guest process in a service process of its own, as
 * macOS 27 always does. macOS 26 has the same service, but uses it only if asked to. In our process
 * instead, the framework leaves pages that the guest took back mapped and writable for the GPU,
 * which then overwrites what the guest keeps there next (Research/Host/graphics_released_memory.md). */
bool vphone_pg_use_task_service(PGDeviceDescriptor *descriptor, NSString *framework) {
    static NSString *const service = @"XPCServices/com.apple.gpusw.ParavirtualizedGraphicsGPUTask.xpc";
    bool found = [NSFileManager.defaultManager fileExistsAtPath:[framework stringByAppendingPathComponent:service]];
    if ([descriptor respondsToSelector:NSSelectorFromString(@"setEnableProcessIsolation:")])
        [descriptor setValue:@(found) forKey:@"enableProcessIsolation"];
    if (!found)
        fprintf(stderr, "[PG] WARNING: macOS %s has no graphics service, so guest graphics run in this process; "
                "the guest can crash at random\n", NSProcessInfo.processInfo.operatingSystemVersionString.UTF8String);
    return found;
}

bool vphone_pg_set_cache_path(PGDeviceDescriptor *descriptor, const char *cache_path) {
    if (!descriptor || !cache_path || !cache_path[0]) return false;
    NSString *path = [NSString stringWithUTF8String:cache_path];
    if (!path.length || ![descriptor respondsToSelector:@selector(setCachePath:)]) return false;
    descriptor.cachePath = path;
    return true;
}

NSSize vphone_pg_display_size_mm(uint32_t width, uint32_t height, uint32_t ppi) {
    if (width == 0 || width > 0xffffU) width = 1488U;
    if (height == 0 || height > 0xffffU) height = 2266U;
    uint32_t resolved_ppi = (ppi >= 72U && ppi <= 1000U) ? ppi : 326U;
    /* AppleParavirtDisplay::get_dot_pitch multiplies pixels/mm by 25.46 (0x403975c28f5c28f6)
     * before +0.5 integer truncation, and com.apple.Virtualization.VirtualMachine divides PPI
     * by 25.46f (0x41cbae14) when populating PGDisplayDescriptor.sizeInMillimeters. Using 25.4
     * shifts 264/326/458/460 PPI displays up by +1 PPI in the guest and breaks MobileGestalt
     * and watchOS ClockFace screen-class matching. */
    float px_per_mm = (float)resolved_ppi / 25.46f;
    return NSMakeSize((double)((float)width / px_per_mm),
                      (double)((float)height / px_per_mm));
}

#if defined(__aarch64__)
/* The guest kernel's graphics, and all of them without the service, run in-process: with
 * PGMemoryMapDescriptor, _PGDevice creates PGLocalTask instances. On macOS 26.x, PGLocalTask implements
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
     * memoryMapDescriptor is set, also for the tasks in this process, where PGLocalTask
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
    uint32_t width, uint32_t height, uint32_t ppi, uint32_t scale, uint32_t refresh_hz,
    const char *shader_cache_path,
    vphone_spi_fn spi_cb, void *spi_ctx,
    const char *pg_restore_path, const char *iosfc_restore_path) {
    if (!ram || dram_size < VPHONE_PAGE_SZ) return NULL;
    if (width == 0 || width > 0xffffU) width = 1488U;
    if (height == 0 || height > 0xffffU) height = 2266U;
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
        obj->_displayQueue = dispatch_queue_create("com.vphone.pg.display",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        dispatch_queue_set_specific(obj->_displayQueue, k_vphone_pg_display_queue_key,
                                    (void *)k_vphone_pg_display_queue_key, NULL);
        __weak VPhonePGBridgeObj *weakObj = obj;

        Class ioDescCls = NSClassFromString(@"PGIOSurfaceHostDeviceDescriptor");
        Class ioDevCls = NSClassFromString(@"PGIOSurfaceHostDevice");
        if (ioDescCls && ioDevCls) {
            PGIOSurfaceHostDeviceDescriptor *ioDesc = [[ioDescCls alloc] init];
            ioDesc.mmioLength = VPHONE_PG_MMIO_SIZE;
            ioDesc.memoryMapDescriptor = mmapDesc;
            ioDesc.raiseInterrupt = ^bool(uint32_t v) {
                (void)v;
                [pg_live(weakObj) setSPI:VPHONE_SPI_IOSFC raise:true];
                return true;
            };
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
                    fprintf(stderr, "[PG] ERROR: IOSFC restore failed: %s\n",
                            ioErr ? ioErr.localizedDescription.UTF8String : "unknown");
                    return NULL;
                }
            }
        }

        PGDeviceDescriptor *devDesc = [[PGDeviceDescriptor alloc] init];
        devDesc.device = mtl; devDesc.mmioLength = VPHONE_PG_MMIO_SIZE; devDesc.displayPortCount = 1;
        vphone_pg_use_task_service(devDesc, [NSBundle bundleForClass:PGDeviceDescriptor.class].bundlePath);
        vphone_pg_set_cache_path(devDesc, shader_cache_path);
        if ([devDesc respondsToSelector:@selector(setMemoryMapDescriptor:)]) devDesc.memoryMapDescriptor = mmapDesc;
        if ([devDesc respondsToSelector:@selector(setUsingIOSurfaceMapper:)])
            devDesc.usingIOSurfaceMapper = (obj->_iosfcDevice != nil);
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
                fprintf(stderr, "[PG] ERROR: PGDevice restore failed: %s\n",
                        pgErr ? pgErr.localizedDescription.UTF8String : "unknown");
                [pgDev stop];
                return NULL;
            }
            need_did_resume = true;
        }

        PGDisplayDescriptor *dispDesc = [[PGDisplayDescriptor alloc] init];
        dispDesc.name = @"Apple Virtual Display";
        dispDesc.sizeInMillimeters = vphone_pg_display_size_mm(width, height, ppi);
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
                bool show = false;
                vphone_pg_frame_cb_t cb = NULL;
                void *cb_ctx = NULL;
                uint32_t fw = 0U, fh = 0U;
                pthread_mutex_lock(&s->_frameLock);
                if (s->_metalLayer && atomic_load_explicit(&s->_uiVisible, memory_order_acquire)) {
                    s->_frameDirty = ![s renderCurrentFrameLocked];
                    show = !s->_frameDirty;
                } else {
                    /* Headless or hidden window: defer GPU encode until screenshot or UI show. */
                    s->_frameDirty = true;
                }
                cb = s->_frameCb;
                cb_ctx = s->_frameCbCtx;
                fw = s->_width ? s->_width : 1488U;
                fh = s->_height ? s->_height : 2266U;
                pthread_mutex_unlock(&s->_frameLock);
                if (show) [s presentExistingFrame];
                uint64_t prev_fc = atomic_fetch_add_explicit(&s->_frameCount, 1ULL, memory_order_relaxed);
                if (prev_fc == 0ULL) {
                    uint64_t zero = 0ULL;
                    atomic_compare_exchange_strong_explicit(&s->_firstFrameTicks, &zero, mach_absolute_time(),
                                                            memory_order_release, memory_order_relaxed);
                }
                if (cb) cb(prev_fc + 1ULL, fw, fh, cb_ctx);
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
        PGDisplayMode *mode = [[PGDisplayMode alloc]
            initWithSizeInPixels:(PGDisplayCoord_t){(uint16_t)width, (uint16_t)height}
                 refreshRateInHz:(double)refresh_hz]; /* The guest draws at this rate. */
        if (mode) disp.modeList = @[mode];
        obj->_pgDisplay = disp;
        if (need_did_resume && [(id)obj->_pgDevice respondsToSelector:@selector(didResume)]) {
            // Embedders calling vphone_hv_session_create() from default- or
            // lower-QoS worker pthreads block on graphics services in didResume.
            // Raise QoS only for this synchronous call; skip when the caller
            // is already at QOS_CLASS_USER_INITIATED or higher (e.g. @MainActor).
            if (qos_class_self() < QOS_CLASS_USER_INITIATED) {
                dispatch_block_t resume = ^{
                    [(id<VPhonePGDeviceSuspend>)obj->_pgDevice didResume];
                };
                dispatch_block_t work = dispatch_block_create_with_qos_class(
                    DISPATCH_BLOCK_ENFORCE_QOS_CLASS, QOS_CLASS_USER_INITIATED, 0, resume);
                if (work) resume = work;
                resume();
            } else {
                [(id<VPhonePGDeviceSuspend>)obj->_pgDevice didResume];
            }
        }
        return (vphone_pg_bridge_t *)CFBridgingRetain(obj);
    }
}

vphone_pg_bridge_t *vphone_pg_create(uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
                                     uint32_t width, uint32_t height, vphone_spi_fn spi_cb, void *spi_ctx) {
    return vphone_pg_create_ex(ram, dram_base, dram_size, width, height, 326U, 2U, 60U, NULL, spi_cb, spi_ctx);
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
        [obj releaseExportPoolLocked];
        obj->_metalLayer = nil;
        obj->_modeChangeBlock = nil;
        obj->_frameCb = NULL;
        obj->_frameCbCtx = NULL;
        obj->_frameDirty = false;
        pthread_mutex_unlock(&obj->_frameLock);
        if (dispRef) CFRelease(dispRef);
        pthread_mutex_lock(&obj->_gfxMmioLock);
        id<PGDevice> pgDev = obj->_pgDevice;
        obj->_pgDevice = nil;
        pthread_mutex_unlock(&obj->_gfxMmioLock);
        if (pgDev) {
            [pgDev stop];
            Ivar iv = class_getInstanceVariable([pgDev class], "_mapperService");
            if (iv) object_setIvar(pgDev, iv, nil);
        }
        if (obj->_displayQueue) dispatch_sync(obj->_displayQueue, ^{});
        /* Deallocating the IOSurface device does not release the host surfaces the guest still has
         * mapped, and each is made of guest RAM ranges: one left behind keeps all of that RAM alive
         * after an in-process restart. reset releases them. */
        pthread_mutex_lock(&obj->_iosfcMmioLock);
        PGIOSurfaceHostDevice *ioDev = obj->_iosfcDevice;
        obj->_iosfcDevice = nil;
        pthread_mutex_unlock(&obj->_iosfcMmioLock);
        if ([ioDev respondsToSelector:@selector(reset)]) [ioDev reset];
        obj->_cmdQueue = nil; obj->_mtlDevice = nil;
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
            pthread_mutex_lock(&obj->_gfxMmioLock);
            if (!atomic_load_explicit(&obj->_destroyed, memory_order_acquire) && obj->_pgDevice) {
                if (off == 0x1018U) [obj setSPI:VPHONE_SPI_GFX raise:false];
                if (sz == 8U)
                    res = ((uint64_t)[obj->_pgDevice mmioReadAtOffset:off + 4U] << 32) |
                          [obj->_pgDevice mmioReadAtOffset:off];
                else if (sz == 4U) res = [obj->_pgDevice mmioReadAtOffset:off];
                else if (sz == 2U || sz == 1U)
                    res = ([obj->_pgDevice mmioReadAtOffset:(off & ~(size_t)3U)] >> ((off & 3U) * 8U)) &
                          ((sz == 2U) ? 0xFFFFULL : 0xFFULL);
            }
            pthread_mutex_unlock(&obj->_gfxMmioLock);
            return res;
        }
        if (ipa >= VPHONE_IOSFC_BASE && ipa < VPHONE_IOSFC_BASE + VPHONE_PG_MMIO_SIZE) {
            uint64_t off = ipa - VPHONE_IOSFC_BASE, res = 0;
            atomic_fetch_add_explicit(&obj->_iosfcReads, 1ULL, memory_order_relaxed);
            pthread_mutex_lock(&obj->_iosfcMmioLock);
            if (!atomic_load_explicit(&obj->_destroyed, memory_order_acquire) && obj->_iosfcDevice) {
                if (off == 0x1018U || off == 0x1020U || off == 0x1028U) [obj setSPI:VPHONE_SPI_IOSFC raise:false];
                if (sz == 8U) res = [obj->_iosfcDevice mmioReadAtOffset:off];
                else if (sz == 4U || sz == 2U || sz == 1U) {
                    uint64_t m = (sz == 4U) ? 0xFFFFFFFFULL : ((sz == 2U) ? 0xFFFFULL : 0xFFULL);
                    res = ([obj->_iosfcDevice mmioReadAtOffset:(off & ~7ULL)] >> ((off & 7ULL) * 8ULL)) & m;
                }
            }
            pthread_mutex_unlock(&obj->_iosfcMmioLock);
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
            pthread_mutex_lock(&obj->_gfxMmioLock);
            if (!atomic_load_explicit(&obj->_destroyed, memory_order_acquire) && obj->_pgDevice) {
                if (sz == 8U) {
                    [obj->_pgDevice mmioWriteAtOffset:off value:(uint32_t)val];
                    [obj->_pgDevice mmioWriteAtOffset:off + 4U value:(uint32_t)(val >> 32)];
                } else if (sz == 4U) {
                    [obj->_pgDevice mmioWriteAtOffset:off value:(uint32_t)val];
                } else if (sz == 2U || sz == 1U) {
                    size_t aligned = off & ~(size_t)3U;
                    uint32_t cur = [obj->_pgDevice mmioReadAtOffset:aligned],
                             sh = (uint32_t)((off & 3U) * 8U),
                             m = (sz == 2U) ? 0xFFFFU : 0xFFU;
                    [obj->_pgDevice mmioWriteAtOffset:aligned value:(cur & ~(m << sh)) | (((uint32_t)val & m) << sh)];
                }
            }
            pthread_mutex_unlock(&obj->_gfxMmioLock);
        } else if (ipa >= VPHONE_IOSFC_BASE && ipa < VPHONE_IOSFC_BASE + VPHONE_PG_MMIO_SIZE) {
            uint64_t off = ipa - VPHONE_IOSFC_BASE;
            atomic_fetch_add_explicit(&obj->_iosfcWrites, 1ULL, memory_order_relaxed);
            pthread_mutex_lock(&obj->_iosfcMmioLock);
            if (!atomic_load_explicit(&obj->_destroyed, memory_order_acquire) && obj->_iosfcDevice) {
                if (off == 0x1020U) [obj setSPI:VPHONE_SPI_IOSFC raise:false];
                if (sz == 8U) [obj->_iosfcDevice mmioWriteAtOffset:off value:val];
                else if (sz == 4U) [obj->_iosfcDevice mmioWriteAtOffset:off value:(val & 0xFFFFFFFFULL)];
            }
            pthread_mutex_unlock(&obj->_iosfcMmioLock);
        }
    }
}

void *vphone_pg_get_iosurface_host_device(const vphone_pg_bridge_t *pg) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj || atomic_load_explicit(&obj->_destroyed, memory_order_acquire)) return NULL;
    return (__bridge void *)obj->_iosfcDevice;
}

vphone_pg_bridge_t *vphone_pg_create_ex(uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
                                        uint32_t width, uint32_t height, uint32_t ppi, uint32_t scale, uint32_t refresh_hz,
                                        const char *shader_cache_path,
                                        vphone_spi_fn spi_cb, void *spi_ctx) {
    return vphone_pg_create_internal(ram, dram_base, dram_size, width, height, ppi, scale, refresh_hz,
                                     shader_cache_path, spi_cb, spi_ctx, NULL, NULL);
}

vphone_pg_bridge_t *vphone_pg_create_restore(
    uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
    uint32_t width, uint32_t height, uint32_t ppi, uint32_t scale, uint32_t refresh_hz,
    const char *shader_cache_path,
    vphone_spi_fn spi_cb, void *spi_ctx,
    const char *pg_path, const char *iosfc_path) {
    return vphone_pg_create_internal(
        ram, dram_base, dram_size, width, height, ppi, scale, refresh_hz,
        shader_cache_path, spi_cb, spi_ctx, pg_path, iosfc_path
    );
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

static pthread_mutex_t g_vphone_activity_lock = PTHREAD_MUTEX_INITIALIZER;
static id<NSObject> g_vphone_vm_activity = nil;

void vphone_hv_set_process_activity(bool active) {
    @autoreleasepool {
        id<NSObject> to_end = nil;
        pthread_mutex_lock(&g_vphone_activity_lock);
        if (active) {
            if (!g_vphone_vm_activity) {
                NSActivityOptions opts = NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical;
                g_vphone_vm_activity = [NSProcessInfo.processInfo
                    beginActivityWithOptions:opts
                                      reason:@"Running virtual machine vCPUs and paravirtualized display"];
            }
        } else if (g_vphone_vm_activity) {
            to_end = g_vphone_vm_activity;
            g_vphone_vm_activity = nil;
        }
        pthread_mutex_unlock(&g_vphone_activity_lock);
        if (to_end) {
            [NSProcessInfo.processInfo endActivity:to_end];
        }
    }
}
