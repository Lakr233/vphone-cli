/* Guest graphics run in the framework's service (Research/Host/graphics_released_memory.md).
 *
 * 1. Without the service in the framework, the descriptor keeps them in this process.
 * 2. Setting a shader cache path forwards it onto PGDeviceDescriptor and into PGRemoteTask.
 * 3. The device that vphone makes runs the kernel's graphics here and those of the guest's
 *    processes in the service, on the macOS of this Mac. */
#import "../vphone_hv_gpu_internal.h"

#import <limits.h>
#import <objc/runtime.h>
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

int main(void) {
    @autoreleasepool {
        test_framework_without_service();
        test_cache_path_descriptor();
        if (!MTLCreateSystemDefaultDevice()) {
            printf("GpuTaskTests: no GPU here, the device was not tested\n");
            return 0;
        }
        uint8_t *ram = mmap(NULL, RAM_PAGES * PAGE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_SHARED, -1, 0);
        CHECK(ram != MAP_FAILED);
        test_device(ram);
        test_device_shader_cache(ram);
    }
    printf("GpuTaskTests: ok\n");
    return 0;
}
