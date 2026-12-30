/* Guest graphics run in the framework's service (Research/Host/graphics_released_memory.md).
 *
 * 1. Without the service in the framework, the descriptor keeps them in this process.
 * 2. Setting a shader cache path forwards it onto PGDeviceDescriptor and into PGRemoteTask.
 * 3. The device that vphone makes runs the kernel's graphics here and those of the guest's
 *    processes in the service, on the macOS of this Mac.
 * 4. Display physical size in millimeters round-trips through _PGDisplayNub float32 shared
 *    state and AppleParavirtDisplay::get_dot_pitch's 25.46 multiplier to the exact guest PPI. */
#import "../vphone_hv_embed.h"
#import "../vphone_hv_gpu_internal.h"

#import <limits.h>
#import <math.h>
#import <objc/runtime.h>
#import <stdint.h>
#import <stdlib.h>
#import <sys/mman.h>

#define PAGE 0x4000ULL
#define RAM_BASE 0x80000000ULL
#define RAM_PAGES 16U
#define ROOT_PAGE 2U
#define TABLE_PAGE 3U

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); exit(1); } } while (0)

@interface NSObject (GpuTaskTests)
- (void)createTaskID:(uint32_t)task taskRoot:(uint32_t)root length:(uint64_t)length restoring:(bool)restoring;
- (nullable NSString *)cachePath;
- (void)setBinaryVersion:(int)version;
- (nullable void *)sharedState;
@end

@interface TestDescriptor : NSObject
@property (nonatomic) BOOL enableProcessIsolation;
@property (nonatomic, copy, nullable) NSString *cachePath;
@end
@implementation TestDescriptor
@end

static void test_framework_without_service(void) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *framework = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    TestDescriptor *descriptor = [TestDescriptor new];
    descriptor.enableProcessIsolation = YES;
    CHECK(!vphone_pg_use_task_service((PGDeviceDescriptor *)descriptor, framework));
    CHECK(!descriptor.enableProcessIsolation);

    NSString *service = [framework stringByAppendingPathComponent:
                         @"XPCServices/com.apple.gpusw.ParavirtualizedGraphicsGPUTask.xpc"];
    CHECK([files createDirectoryAtPath:service withIntermediateDirectories:YES attributes:nil error:nil]);
    CHECK(vphone_pg_use_task_service((PGDeviceDescriptor *)descriptor, framework));
    CHECK(descriptor.enableProcessIsolation);
    CHECK([files removeItemAtPath:framework error:nil]);

    /* A framework that has nothing to set. */
    CHECK(!vphone_pg_use_task_service((PGDeviceDescriptor *)[NSObject new], framework));
}

static void test_cache_path_descriptor(void) {
    TestDescriptor *descriptor = [TestDescriptor new];
    CHECK(!vphone_pg_set_cache_path((PGDeviceDescriptor *)descriptor, NULL));
    CHECK(descriptor.cachePath == nil);
    CHECK(!vphone_pg_set_cache_path((PGDeviceDescriptor *)descriptor, ""));
    CHECK(descriptor.cachePath == nil);
    CHECK(vphone_pg_set_cache_path((PGDeviceDescriptor *)descriptor, "/tmp/vphone-shader-cache-test"));
    CHECK([descriptor.cachePath isEqualToString:@"/tmp/vphone-shader-cache-test"]);

    /* A descriptor without setCachePath:. */
    CHECK(!vphone_pg_set_cache_path((PGDeviceDescriptor *)[NSObject new], "/tmp/vphone-shader-cache-test"));
}

/* Matches AppleParavirtDisplay::get_dot_pitch(unsigned int *):
 *   d0 = (double)((float)mode0_width / shared_width_mm);
 *   return (uint32_t)fma(d0, 25.46, 0.5); */
static uint32_t guest_paravirt_dot_pitch_from_shared_width(uint16_t mode_w, float shared_width_mm) {
    const union { uint64_t bits; double value; } k25_46 = { 0x403975c28f5c28f6ULL };
    float ratio = (float)mode_w / shared_width_mm;
    return (uint32_t)fma((double)ratio, k25_46.value, 0.5);
}

static void test_display_size_dot_pitch(void) {
    static const struct {
        uint32_t w;
        uint32_t h;
        uint32_t ppi;
    } presets[] = {
        { 416U, 496U, 326U },   /* Watch7,18 (Apple Watch Series 11) */
        { 750U, 1334U, 326U },  /* iPhone14,6 (iPhone SE 3) */
        { 1179U, 2556U, 460U }, /* iPhone17,3 (iPhone 16) */
        { 1170U, 2532U, 460U }, /* iPhone14,5 / 17,5 / 18,5 */
        { 1206U, 2622U, 460U }, /* iPhone17,1 / 18,1 / 18,3 / 19,2 */
        { 1320U, 2868U, 460U }, /* iPhone17,2 / 18,2 (Pro Max) */
        { 1290U, 2796U, 460U }, /* iPhone17,4 (iPhone 16 Plus) */
        { 1260U, 2736U, 460U }, /* iPhone18,4 (iPhone Air) */
        { 1398U, 2034U, 460U }, /* iPhone19,4 (iPhone Duo cover) */
        { 1242U, 2688U, 458U }, /* iPhone11,6 (iPhone XS Max) */
        { 1488U, 2266U, 326U }, /* iPad16,1 / 16,2 (iPad mini) */
        { 1640U, 2360U, 264U }, /* iPad15,3 / 15,4 / 15,7 / 15,8 */
        { 2048U, 2732U, 264U }, /* iPad15,5 / 15,6 (iPad Air 13-inch) */
        { 1668U, 2420U, 264U }, /* iPad16,3 / 16,4 / 17,1 / 17,2 */
        { 2064U, 2752U, 264U }, /* iPad16,5 / 16,6 / 17,3 / 17,4 */
        { 1920U, 1080U, 72U },  /* AppleTV5,3 (Apple TV HD) */
        { 3840U, 2160U, 144U }, /* AppleTV14,1 (Apple TV 4K) */
        { 1088U, 1088U, 264U }, /* HomeAccessory17,1 (HomeView) */
        { 320U, 320U, 72U },    /* AudioAccessory5,1 (HomePod) */
        { 1280U, 720U, 72U },   /* RealityDevice14,1 (Vision Pro) */
    };
    for (size_t i = 0; i < sizeof(presets) / sizeof(presets[0]); i++) {
        NSSize mm = vphone_pg_display_size_mm(presets[i].w, presets[i].h, presets[i].ppi);
        CHECK(mm.width > 0.0 && mm.height > 0.0);
        CHECK(guest_paravirt_dot_pitch_from_shared_width((uint16_t)presets[i].w, (float)mm.width) == presets[i].ppi);
        CHECK(guest_paravirt_dot_pitch_from_shared_width((uint16_t)presets[i].h, (float)mm.height) == presets[i].ppi);
    }

    /* Out-of-range dimensions and PPI fall back to 1488x2266 @ 326 PPI. */
    NSSize fallback_low = vphone_pg_display_size_mm(0U, 0U, 0U);
    NSSize fallback_high = vphone_pg_display_size_mm(0x10000U, 0x10000U, 2000U);
    NSSize expected_default = vphone_pg_display_size_mm(1488U, 2266U, 326U);
    CHECK(fallback_low.width == expected_default.width && fallback_low.height == expected_default.height);
    CHECK(fallback_high.width == expected_default.width && fallback_high.height == expected_default.height);
    CHECK(guest_paravirt_dot_pitch_from_shared_width(1488U, (float)fallback_low.width) == 326U);
}

static void test_live_display_shared_state_dot_pitch(uint8_t *ram) {
    static const struct {
        uint32_t w;
        uint32_t h;
        uint32_t ppi;
        uint32_t scale;
    } cases[] = {
        { 416U, 496U, 326U, 2U },   /* Watch7,18 */
        { 1260U, 2736U, 460U, 3U }, /* iPhone18,4 */
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        vphone_pg_bridge_t *pg = vphone_pg_create_ex(ram, RAM_BASE, RAM_PAGES * PAGE,
                                                     cases[i].w, cases[i].h, cases[i].ppi, cases[i].scale,
                                                     60U, NULL, NULL, NULL);
        CHECK(pg);
        id<PGDisplay> disp = pg_obj(pg)->_pgDisplay;
        CHECK(disp != nil);
        NSSize expected = vphone_pg_display_size_mm(cases[i].w, cases[i].h, cases[i].ppi);
        NSSize dispMM = disp.sizeInMillimeters;
        CHECK(dispMM.width == expected.width && dispMM.height == expected.height);
        CHECK(guest_paravirt_dot_pitch_from_shared_width((uint16_t)cases[i].w, (float)dispMM.width) == cases[i].ppi);

        Ivar nubIvar = class_getInstanceVariable(object_getClass(disp), "_nub");
        if (nubIvar) {
            id nub = object_getIvar(disp, nubIvar);
            if (nub && [nub respondsToSelector:@selector(sharedState)]) {
                const uint8_t *state = (const uint8_t *)[nub sharedState];
                if (state) {
                    uint16_t modeCount = 0;
                    uint16_t modeWidth = 0;
                    float sharedWidthMM = 0.0f;
                    memcpy(&modeCount, state + 0x208, sizeof(modeCount));
                    memcpy(&modeWidth, state + 0x210, sizeof(modeWidth));
                    memcpy(&sharedWidthMM, state + 0x24, sizeof(sharedWidthMM));
                    CHECK(modeCount == 1U);
                    CHECK(modeWidth == (uint16_t)cases[i].w);
                    CHECK(guest_paravirt_dot_pitch_from_shared_width(modeWidth, sharedWidthMM) == cases[i].ppi);
                }
            }
        }
        vphone_pg_destroy(pg);
    }
}

static void test_device(uint8_t *ram) {
    uint32_t *root = (uint32_t *)(void *)(ram + ROOT_PAGE * PAGE);
    root[0] = (uint32_t)(RAM_BASE / PAGE) + TABLE_PAGE;
    root[1] = 1U; /* levels */
    vphone_pg_bridge_t *pg = vphone_pg_create(ram, RAM_BASE, RAM_PAGES * PAGE, 1206, 2622, NULL, NULL);
    CHECK(pg);
    id device = pg_obj(pg)->_pgDevice;
    if ([device respondsToSelector:@selector(cachePath)])
        CHECK([device cachePath] == nil);
    for (uint32_t task = 0; task < 2U; task++)
        [device createTaskID:task taskRoot:(uint32_t)(RAM_BASE / PAGE) + ROOT_PAGE length:16U * PAGE restoring:false];

    Ivar ivar = class_getInstanceVariable(object_getClass(device), "_tasks");
    CHECK(ivar);
    @autoreleasepool {
        NSDictionary *tasks = object_getIvar(device, ivar);
        Class local = objc_getClass("PGLocalTask");
        printf("GpuTaskTests: kernel %s, process %s\n", object_getClassName(tasks[@0]), object_getClassName(tasks[@1]));
        CHECK(local && [tasks[@0] isKindOfClass:local]);
        CHECK(tasks[@1] && ![tasks[@1] isKindOfClass:local]);
        Ivar taskCacheIvar = class_getInstanceVariable(object_getClass(tasks[@1]), "_cachePath");
        if (taskCacheIvar) CHECK(object_getIvar(tasks[@1], taskCacheIvar) == nil);
    }
    vphone_pg_destroy(pg);
}

static void test_device_shader_cache(uint8_t *ram) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *cacheDir = [NSTemporaryDirectory() stringByAppendingPathComponent:
                          [@"vphone-pg-cache-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    CHECK([files createDirectoryAtPath:cacheDir withIntermediateDirectories:YES attributes:nil error:nil]);
    char resolvedBuf[PATH_MAX];
    CHECK(realpath(cacheDir.UTF8String, resolvedBuf) != NULL);
    NSString *resolved = [NSString stringWithUTF8String:resolvedBuf];

    uint32_t *root = (uint32_t *)(void *)(ram + ROOT_PAGE * PAGE);
    root[0] = (uint32_t)(RAM_BASE / PAGE) + TABLE_PAGE;
    root[1] = 1U; /* levels */
    memset((uint8_t *)root + 0x28, 0x42, 20U);

    vphone_pg_bridge_t *pg = vphone_pg_create_ex(ram, RAM_BASE, RAM_PAGES * PAGE, 1206, 2622, 326U, 2U, 60U,
                                                 cacheDir.UTF8String, NULL, NULL);
    CHECK(pg);
    id device = pg_obj(pg)->_pgDevice;
    if ([device respondsToSelector:@selector(cachePath)]) {
        NSString *deviceCache = [device cachePath];
        printf("GpuTaskTests: device cachePath=%s\n", deviceCache ? deviceCache.UTF8String : "(null)");
        CHECK([deviceCache isEqualToString:resolved]);
    }
    if ([device respondsToSelector:@selector(setBinaryVersion:)]) [device setBinaryVersion:252];
    [device createTaskID:1U taskRoot:(uint32_t)(RAM_BASE / PAGE) + ROOT_PAGE length:16U * PAGE restoring:false];

    Ivar ivar = class_getInstanceVariable(object_getClass(device), "_tasks");
    CHECK(ivar);
    @autoreleasepool {
        NSDictionary *tasks = object_getIvar(device, ivar);
        id remoteTask = tasks[@1];
        CHECK(remoteTask != nil);
        Ivar taskCacheIvar = class_getInstanceVariable(object_getClass(remoteTask), "_cachePath");
        Ivar cdhashIvar = class_getInstanceVariable(object_getClass(remoteTask), "_usingGuestCDHash");
        if (cdhashIvar) {
            bool usingCDHash = *(bool *)((uint8_t *)(__bridge void *)remoteTask + ivar_getOffset(cdhashIvar));
            CHECK(usingCDHash);
        }
        if (taskCacheIvar) {
            NSString *taskCache = object_getIvar(remoteTask, taskCacheIvar);
            printf("GpuTaskTests: task cachePath=%s\n", taskCache ? taskCache.UTF8String : "(null)");
            NSString *expectedTaskDir = [resolved stringByAppendingPathComponent:
                                         @"task-4242424242424242424242424242424242424242"];
            CHECK(taskCache && [taskCache isEqualToString:expectedTaskDir]);
            BOOL isDir = NO;
            CHECK([files fileExistsAtPath:taskCache isDirectory:&isDir] && isDir);
        }
    }
    vphone_pg_destroy(pg);
    CHECK([files removeItemAtPath:cacheDir error:nil]);
}

static IOSurfaceRef make_test_surface(uint32_t w, uint32_t h, uint32_t bpr, uint32_t fmt) {
    NSDictionary *props = @{
        (id)kIOSurfaceWidth: @(w),
        (id)kIOSurfaceHeight: @(h),
        (id)kIOSurfaceBytesPerElement: @4,
        (id)kIOSurfaceBytesPerRow: @(bpr),
        (id)kIOSurfaceAllocSize: @((size_t)bpr * (size_t)h),
        (id)kIOSurfacePixelFormat: @(fmt),
    };
    return IOSurfaceCreate((__bridge CFDictionaryRef)props);
}

static IOSurfaceRef make_planar_surface(uint32_t w, uint32_t h) {
    uint32_t y_bpr = (w + 63U) & ~63U;
    uint32_t uv_bpr = (w + 63U) & ~63U;
    NSArray *planes = @[
        @{
            (id)kIOSurfacePlaneWidth: @(w),
            (id)kIOSurfacePlaneHeight: @(h),
            (id)kIOSurfacePlaneBytesPerRow: @(y_bpr),
            (id)kIOSurfacePlaneBytesPerElement: @1,
            (id)kIOSurfacePlaneOffset: @0,
            (id)kIOSurfacePlaneSize: @((size_t)y_bpr * h),
        },
        @{
            (id)kIOSurfacePlaneWidth: @(w / 2U),
            (id)kIOSurfacePlaneHeight: @(h / 2U),
            (id)kIOSurfacePlaneBytesPerRow: @(uv_bpr),
            (id)kIOSurfacePlaneBytesPerElement: @2,
            (id)kIOSurfacePlaneOffset: @((size_t)y_bpr * h),
            (id)kIOSurfacePlaneSize: @((size_t)uv_bpr * (h / 2U)),
        },
    ];
    NSDictionary *props = @{
        (id)kIOSurfaceWidth: @(w),
        (id)kIOSurfaceHeight: @(h),
        (id)kIOSurfacePixelFormat: @((uint32_t)'420v'),
        (id)kIOSurfacePlaneInfo: planes,
    };
    return IOSurfaceCreate((__bridge CFDictionaryRef)props);
}

static void test_render_iosurface_null_guards(void) {
    CHECK(!vphone_pg_render_iosurface(NULL, NULL));
    CHECK(!vphone_hv_session_render_iosurface(NULL, NULL));
    IOSurfaceRef surf = make_test_surface(64U, 64U, 256U, (uint32_t)'BGRA');
    CHECK(surf != NULL);
    CHECK(!vphone_pg_render_iosurface(NULL, surf));
    CHECK(!vphone_hv_session_render_iosurface(NULL, surf));
    CFRelease(surf);
}

static void test_render_iosurface_device_guards(uint8_t *ram) {
    /* 1206 * 4 = 4824 is intentionally not a multiple of 64 to exercise alignment rejection. */
    const uint32_t w = 1206U, h = 2622U;
    vphone_pg_bridge_t *pg = vphone_pg_create(ram, RAM_BASE, RAM_PAGES * PAGE, w, h, NULL, NULL);
    CHECK(pg);

    /* NULL surface */
    CHECK(!vphone_pg_render_iosurface(pg, NULL));

    /* Non-BGRA pixel format */
    IOSurfaceRef rgba = make_test_surface(w, h, (w * 4U + 63U) & ~63U, (uint32_t)'RGBA');
    CHECK(rgba != NULL);
    CHECK(!vphone_pg_render_iosurface(pg, rgba));
    CFRelease(rgba);

    /* Planar surface */
    IOSurfaceRef planar = make_planar_surface(w, h);
    CHECK(planar != NULL);
    CHECK(!vphone_pg_render_iosurface(pg, planar));
    CFRelease(planar);

    /* Dimension mismatch */
    IOSurfaceRef wrong_dim = make_test_surface(64U, 64U, 256U, (uint32_t)'BGRA');
    CHECK(wrong_dim != NULL);
    CHECK(!vphone_pg_render_iosurface(pg, wrong_dim));
    CFRelease(wrong_dim);

    /* Unaligned bytesPerRow for odd display width */
    NSUInteger align = [pg_obj(pg)->_mtlDevice minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatBGRA8Unorm];
    if (align > 1U && ((w * 4U) % align) != 0U) {
        IOSurfaceRef unaligned = make_test_surface(w, h, w * 4U, (uint32_t)'BGRA');
        if (unaligned) {
            if ((IOSurfaceGetBytesPerRow(unaligned) % align) != 0U) {
                CHECK(!vphone_pg_render_iosurface(pg, unaligned));
            }
            CFRelease(unaligned);
        }
    }

    /* Valid aligned BGRA surface succeeds */
    uint32_t aligned_bpr = (uint32_t)((align > 1U) ? (((size_t)w * 4U + align - 1U) & ~(align - 1U)) : ((size_t)w * 4U));
    IOSurfaceRef good = make_test_surface(w, h, aligned_bpr, (uint32_t)'BGRA');
    CHECK(good != NULL);
    CHECK(vphone_pg_render_iosurface(pg, good));
    CFTypeRef slot = NULL;
    CHECK(vphone_pg_render_slot(pg, good, &slot));
    CHECK(slot != NULL && ((__bridge id<MTLTexture>)slot).iosurface == good);
    CFTypeRef first = CFRetain(slot);
    CHECK(vphone_pg_render_slot(pg, good, &slot));
    CHECK(slot == first);
    CHECK(!vphone_pg_render_slot(pg, NULL, &slot));
    CHECK(slot == first);

    /* Another slot can have identical dimensions and usage on a distinct IOSurface. */
    IOSurfaceRef next = make_test_surface(w, h, aligned_bpr, (uint32_t)'BGRA');
    CHECK(next != NULL);
    CHECK(vphone_pg_render_slot(pg, next, &slot));
    CHECK(slot != NULL && slot != first && ((__bridge id<MTLTexture>)slot).iosurface == next);
    CFRelease(first);
    CFRelease(good);
    CFRelease(slot);
    CFRelease(next);

    vphone_pg_destroy(pg);
}

int main(void) {
    @autoreleasepool {
        test_framework_without_service();
        test_cache_path_descriptor();
        test_display_size_dot_pitch();
        test_render_iosurface_null_guards();
        if (!MTLCreateSystemDefaultDevice()) {
            printf("GpuTaskTests: no GPU here, the device was not tested\n");
            return 0;
        }
        uint8_t *ram = mmap(NULL, RAM_PAGES * PAGE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_SHARED, -1, 0);
        CHECK(ram != MAP_FAILED);
        test_device(ram);
        test_live_display_shared_state_dot_pitch(ram);
        test_device_shader_cache(ram);
        test_render_iosurface_device_guards(ram);
    }
    printf("GpuTaskTests: ok\n");
    return 0;
}
