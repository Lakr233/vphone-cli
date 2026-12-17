#import "vphone_hv.h"

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <ParavirtualizedGraphics/ParavirtualizedGraphics.h>
#import <objc/runtime.h>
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
@property (nonatomic, copy, nullable) void (^raiseInterrupt)(uint32_t vector);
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
    id<PGDevice> _pgDevice;
    id<PGDisplay> _pgDisplay;
    PGIOSurfaceHostDevice *_iosfcDevice;
    dispatch_queue_t _displayQueue;
    pthread_mutex_t _frameLock, _irqLock;
    uint32_t _width, _height, _texWidth, _texHeight;
    _Atomic uint64_t _frameCount, _gfxReads, _gfxWrites, _iosfcReads, _iosfcWrites, _spi48, _spi49;
    bool _gfxIrqHigh, _iosfcIrqHigh;
    _Atomic bool _destroyed;
    vphone_spi_fn _spiCb;
    void *_spiCtx;
}
@end

@implementation VPhonePGBridgeObj

- (instancetype)init {
    if ((self = [super init])) { pthread_mutex_init(&_frameLock, NULL); pthread_mutex_init(&_irqLock, NULL); }
    return self;
}

- (void)dealloc {
    pthread_mutex_destroy(&_frameLock); pthread_mutex_destroy(&_irqLock);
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
    [cb commit]; [cb waitUntilCompleted];
    return cb.status == MTLCommandBufferStatusCompleted;
}

@end

static inline VPhonePGBridgeObj *pg_obj(const vphone_pg_bridge_t *pg) {
    return pg ? (__bridge VPhonePGBridgeObj *)(const void *)pg : nil;
}

static inline VPhonePGBridgeObj *pg_live(__weak VPhonePGBridgeObj *w) {
    VPhonePGBridgeObj *s = w;
    return (s && !atomic_load_explicit(&s->_destroyed, memory_order_acquire)) ? s : nil;
}

vphone_pg_bridge_t *vphone_pg_create(uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
                                     uint32_t width, uint32_t height, vphone_spi_fn spi_cb, void *spi_ctx) {
    if (!ram || dram_size < VPHONE_PAGE_SZ) return NULL;
    if (width == 0 || width > 0xffffU) width = 1488U;
    if (height == 0 || height > 0xffffU) height = 2266U;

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
            ioDesc.raiseInterrupt = ^(uint32_t v) { (void)v; [pg_live(weakObj) setSPI:VPHONE_SPI_IOSFC raise:true]; };
            obj->_iosfcDevice = [[ioDevCls alloc] initWithDescriptor:ioDesc];
        }

        PGDeviceDescriptor *devDesc = [[PGDeviceDescriptor alloc] init];
        devDesc.device = mtl; devDesc.mmioLength = VPHONE_PG_MMIO_SIZE; devDesc.displayPortCount = 1;
        if ([devDesc respondsToSelector:NSSelectorFromString(@"setEnableProcessIsolation:")])
            [devDesc setValue:@NO forKey:@"enableProcessIsolation"];
        if ([devDesc respondsToSelector:@selector(setMemoryMapDescriptor:)]) devDesc.memoryMapDescriptor = mmapDesc;
        if ([devDesc respondsToSelector:@selector(setUsingIOSurfaceMapper:)]) devDesc.usingIOSurfaceMapper = (obj->_iosfcDevice != nil);
        devDesc.raiseInterrupt = ^(uint32_t v) { (void)v; [pg_live(weakObj) setSPI:VPHONE_SPI_GFX raise:true]; };

        id<PGDevice> pgDev = PGCreateDeviceWithDescriptor(devDesc);
        if (!pgDev) return NULL;
        obj->_pgDevice = pgDev;
        if (obj->_iosfcDevice) {
            Ivar iv = class_getInstanceVariable([pgDev class], "_mapperService");
            if (iv) object_setIvar(pgDev, iv, obj->_iosfcDevice);
        }

        PGDisplayDescriptor *dispDesc = [[PGDisplayDescriptor alloc] init];
        dispDesc.name = @"vPhone";
        dispDesc.sizeInMillimeters = NSMakeSize((double)width * 25.4 / 326.0, (double)height * 25.4 / 326.0);
        if ([dispDesc respondsToSelector:NSSelectorFromString(@"setScaleFactor:")])
            [dispDesc setValue:@2 forKey:@"scaleFactor"];
        dispDesc.queue = obj->_displayQueue;
        dispDesc.modeChangeHandler = ^(PGDisplayCoord_t px, OSType fmt) {
            (void)fmt;
            VPhonePGBridgeObj *s = pg_live(weakObj);
            if (!s) return;
            pthread_mutex_lock(&s->_frameLock);
            if (px.x > 0 && px.y > 0) { s->_width = px.x; s->_height = px.y; }
            pthread_mutex_unlock(&s->_frameLock);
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

void vphone_pg_destroy(vphone_pg_bridge_t *pg) {
    if (!pg) return;
    @autoreleasepool {
        VPhonePGBridgeObj *obj = CFBridgingRelease((CFTypeRef)pg);
        if (!obj) return;
        atomic_store_explicit(&obj->_destroyed, true, memory_order_release);
        pthread_mutex_lock(&obj->_frameLock);
        CFTypeRef dispRef = obj->_pgDisplay ? CFBridgingRetain(obj->_pgDisplay) : NULL;
        obj->_pgDisplay = nil; obj->_frameTex = nil;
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
            if (sz == 8U) res = ((uint64_t)[obj->_pgDevice mmioReadAtOffset:off + 4U] << 32) | [obj->_pgDevice mmioReadAtOffset:off];
            else if (sz == 4U) res = [obj->_pgDevice mmioReadAtOffset:off];
            else if (sz == 2U || sz == 1U) res = ([obj->_pgDevice mmioReadAtOffset:(off & ~(size_t)3U)] >> ((off & 3U) * 8U)) & ((sz == 2U) ? 0xFFFFULL : 0xFFULL);
            if (off == 0x1018U) [obj setSPI:VPHONE_SPI_GFX raise:false];
            return res;
        }
        if (ipa >= VPHONE_IOSFC_BASE && ipa < VPHONE_IOSFC_BASE + VPHONE_PG_MMIO_SIZE) {
            uint64_t off = ipa - VPHONE_IOSFC_BASE, res = 0;
            atomic_fetch_add_explicit(&obj->_iosfcReads, 1ULL, memory_order_relaxed);
            if (!obj->_iosfcDevice) return 0;
            if (sz == 8U) res = [obj->_iosfcDevice mmioReadAtOffset:off];
            else if (sz == 4U || sz == 2U || sz == 1U) {
                uint64_t m = (sz == 4U) ? 0xFFFFFFFFULL : ((sz == 2U) ? 0xFFFFULL : 0xFFULL);
                res = ([obj->_iosfcDevice mmioReadAtOffset:(off & ~7ULL)] >> ((off & 7ULL) * 8ULL)) & m;
            }
            if (off == 0x1018U || off == 0x1028U) [obj setSPI:VPHONE_SPI_IOSFC raise:false];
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
            if (sz == 8U) [obj->_iosfcDevice mmioWriteAtOffset:off value:val];
            else if (sz == 4U) [obj->_iosfcDevice mmioWriteAtOffset:off value:(val & 0xFFFFFFFFULL)];
            if (off == 0x1020U) [obj setSPI:VPHONE_SPI_IOSFC raise:false];
        }
    }
}

uint64_t vphone_pg_frame_count(const vphone_pg_bridge_t *pg) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    return obj ? atomic_load_explicit(&obj->_frameCount, memory_order_relaxed) : 0ULL;
}

int vphone_pg_save_png(vphone_pg_bridge_t *pg, const char *png_path) {
    VPhonePGBridgeObj *obj = pg_obj(pg);
    if (!obj || !png_path || atomic_load_explicit(&obj->_destroyed, memory_order_acquire) || !obj->_pgDisplay) return -1;
    @autoreleasepool {
        pthread_mutex_lock(&obj->_frameLock);
        if (!obj->_frameTex) [obj renderCurrentFrameLocked];
        id<MTLTexture> tex = obj->_frameTex; uint32_t w = obj->_texWidth, h = obj->_texHeight;
        size_t rowBytes = (size_t)w * 4U, totalBytes = rowBytes * (size_t)h;
        void *pixels = (tex && w && h) ? malloc(totalBytes) : NULL;
        if (pixels) [tex getBytes:pixels bytesPerRow:rowBytes fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
        pthread_mutex_unlock(&obj->_frameLock);
        if (!pixels) return -1;

        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (!cs) cs = CGColorSpaceCreateDeviceRGB();
        CGDataProviderRef dp = CGDataProviderCreateWithData(NULL, pixels, totalBytes, NULL);
        CGImageRef img = (cs && dp) ? CGImageCreate(w, h, 8U, 32U, rowBytes, cs,
                                                    kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst,
                                                    dp, NULL, false, kCGRenderingIntentDefault) : NULL;
        int rc = -1;
        NSString *pstr = img ? [NSString stringWithUTF8String:png_path] : nil;
        NSURL *url = pstr ? [NSURL fileURLWithPath:pstr] : nil;
        CGImageDestinationRef dst = url ? CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL) : NULL;
        if (dst) { CGImageDestinationAddImage(dst, img, NULL); if (CGImageDestinationFinalize(dst)) rc = 0; CFRelease(dst); }
        if (img) CGImageRelease(img);
        if (dp) CGDataProviderRelease(dp);
        if (cs) CGColorSpaceRelease(cs);
        free(pixels);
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
