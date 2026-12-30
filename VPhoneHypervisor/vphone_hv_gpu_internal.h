#pragma once

#import "vphone_hv.h"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <ParavirtualizedGraphics/ParavirtualizedGraphics.h>
#import <QuartzCore/CAMetalLayer.h>
#import <stdatomic.h>

@class PGIOSurfaceHostDevice;

@interface VPhonePGBridgeObj : NSObject {
@public
    id<MTLDevice> _mtlDevice;
    id<MTLCommandQueue> _cmdQueue;
    id<MTLTexture> _frameTex;
    /* Export IOSurface pool (lazy, isolated from live _frameTex; stores only IOSurfaceRef so idle retainCount == 1) */
    IOSurfaceRef _exportSurfaces[3];
    uint32_t _exportWidth, _exportHeight;
    id<MTLCommandBuffer> _lastCmdBuf;
    id<PGDevice> _pgDevice;
    id<PGDisplay> _pgDisplay;
    PGIOSurfaceHostDevice *_iosfcDevice;
    dispatch_queue_t _displayQueue, _presentQueue;
    pthread_mutex_t _frameLock, _irqLock, _gfxMmioLock, _iosfcMmioLock;
    uint32_t _width, _height, _texWidth, _texHeight;
    _Atomic uint64_t _frameCount, _firstFrameTicks, _gfxReads, _gfxWrites, _iosfcReads, _iosfcWrites, _spi48, _spi49;
    bool _gfxIrqHigh, _iosfcIrqHigh, _frameDirty;
    _Atomic bool _destroyed;
    _Atomic bool _uiVisible, _presentQueued;
    vphone_spi_fn _spiCb;
    void *_spiCtx;
    /* Optional live presentation sink (nil in headless mode -> zero AppKit touch) */
    __weak CAMetalLayer *_metalLayer;
    void (^_modeChangeBlock)(uint32_t w, uint32_t h);
    vphone_pg_frame_cb_t _frameCb;
    void *_frameCbCtx;
}
- (bool)renderCurrentFrameLocked;
- (void)presentExistingFrame;
- (void)releaseExportPoolLocked;
@end

/* framework: the path of ParavirtualizedGraphics.framework. False: no service there, as before. */
bool vphone_pg_use_task_service(PGDeviceDescriptor *descriptor, NSString *framework);
extern const void *const k_vphone_pg_display_queue_key;
/* Sets the private PGDeviceDescriptor.cachePath when cache_path is non-empty and supported. */
bool vphone_pg_set_cache_path(PGDeviceDescriptor *descriptor, const char *cache_path);
/* Computes PGDisplayDescriptor.sizeInMillimeters matching Virtualization.framework and
 * AppleParavirtDisplay::get_dot_pitch, both of which use 25.46 mm/inch rather than 25.4. */
NSSize vphone_pg_display_size_mm(uint32_t width, uint32_t height, uint32_t ppi);
/* Holds or releases an App Nap / latency-critical activity assertion while vCPUs are running. */
void vphone_hv_set_process_activity(bool active);

static inline VPhonePGBridgeObj *pg_obj(const vphone_pg_bridge_t *pg) {
    return pg ? (__bridge VPhonePGBridgeObj *)(const void *)pg : nil;
}
