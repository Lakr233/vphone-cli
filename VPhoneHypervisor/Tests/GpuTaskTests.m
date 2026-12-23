/* Guest graphics run in the framework's service (Research/Host/graphics_released_memory.md).
 *
 * 1. Without the service in the framework, the descriptor keeps them in this process.
 * 2. The device that vphone makes runs the kernel's graphics here and those of the guest's
 *    processes in the service, on the macOS of this Mac. */
#import "../vphone_hv_gpu_internal.h"

#import <objc/runtime.h>
#import <sys/mman.h>

#define PAGE 0x4000ULL
#define RAM_BASE 0x80000000ULL
#define RAM_PAGES 16U
#define ROOT_PAGE 2U
#define TABLE_PAGE 3U

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); exit(1); } } while (0)

@interface NSObject (GpuTaskTests)
- (void)createTaskID:(uint32_t)task taskRoot:(uint32_t)root length:(uint64_t)length restoring:(bool)restoring;
@end

@interface TestDescriptor : NSObject
@property (nonatomic) BOOL enableProcessIsolation;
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

static void test_device(uint8_t *ram) {
    uint32_t *root = (uint32_t *)(void *)(ram + ROOT_PAGE * PAGE);
    root[0] = (uint32_t)(RAM_BASE / PAGE) + TABLE_PAGE;
    root[1] = 1U; /* levels */
    vphone_pg_bridge_t *pg = vphone_pg_create(ram, RAM_BASE, RAM_PAGES * PAGE, 1206, 2622, NULL, NULL);
    CHECK(pg);
    id device = pg_obj(pg)->_pgDevice;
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
    }
    vphone_pg_destroy(pg);
}

int main(void) {
    @autoreleasepool {
        test_framework_without_service();
        if (!MTLCreateSystemDefaultDevice()) {
            printf("GpuTaskTests: no GPU here, the device was not tested\n");
            return 0;
        }
        uint8_t *ram = mmap(NULL, RAM_PAGES * PAGE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_SHARED, -1, 0);
        CHECK(ram != MAP_FAILED);
        test_device(ram);
    }
    printf("GpuTaskTests: ok\n");
    return 0;
}
