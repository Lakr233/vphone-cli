/* Guest pages that the guest took back must not stay reachable through a texture.
 *
 * 1. The page walk, with a task, page table and memory map made here: pieces, read-only pages,
 *    holes, pages outside guest RAM and ranges past the end of the task.
 * 2. A discard repeats a detach that failed.
 * 3. Nothing is changed for a framework or a GPU that differs from what we know.
 * 4. Creating the graphics device turns the support on in the framework of this Mac.
 * 5. On this Mac's GPU: a texture keeps the pages of a dropped buffer, and follows a detached one,
 *    also if the GPU still uses the memory when it is detached. */
#import "../vphone_hv.h"
#import "../vphone_hv_gpu_detach.h"

#import <Metal/Metal.h>
#import <ParavirtualizedGraphics/ParavirtualizedGraphics.h>
#import <mach/mach.h>
#import <mach/mach_vm.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <sys/mman.h>

#define PAGE 0x4000ULL
#define RAM_BASE 0x80000000ULL
#define RAM_PAGES 64U

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); exit(1); } } while (0)

typedef struct { uint64_t address, length; } range_t;
typedef id (*ranges_fn)(id, SEL, uint32_t, uint64_t, bool *);

@interface NSObject (GpuDetachTests)
- (instancetype)initWithRanges:(const range_t *)ranges count:(NSUInteger)count;
- (const range_t *)ranges;
- (NSUInteger)count;
- (BOOL)detachBacking;
- (BOOL)replaceBackingWithRanges:(id)ranges readOnly:(BOOL)readOnly;
@end

// MARK: - A task made here

@interface TestIterator : NSObject { @public uint32_t _entries[16]; } /* bit 31: writable */
@end
@implementation TestIterator
- (void)visitPagesInRange:(uint64_t)offset length:(uint64_t)length visitor:(void (^)(uint64_t, uint32_t, bool))visitor {
    for (uint64_t at = offset; at < offset + length; at += PAGE) {
        uint32_t entry = _entries[at / PAGE];
        if (entry) visitor(at, entry & 0x7fffffffU, entry >> 31);
    }
}
@end

@interface TestDevice : NSObject { @public id _map; BOOL _supported; }
- (id)memoryMap;
@end
@implementation TestDevice
- (id)memoryMap { return _map; }
- (BOOL)supportsResourceDetachBacking { return _supported; }
- (BOOL)supportsBufferWithAddressRanges { return YES; }
- (BOOL)supportsHeapWithAddressRanges { return YES; }
@end

/* The base class as in the framework: the method exists and must not be reached. */
@interface TestBaseTask : NSObject
@end
@implementation TestBaseTask
- (id)addressRangesForVirtualPage:(uint32_t)page length:(uint64_t)length readOnly:(bool *)readOnly {
    (void)page; (void)length; (void)readOnly;
    abort();
}
- (BOOL)supportsResourceDetachBacking { return NO; }
- (BOOL)supportsBufferWithAddressRanges { return NO; }
- (BOOL)supportsHeapWithAddressRanges { return NO; }
@end

#define TASK_IVARS { @public TestIterator *_pageTableIterator; TestDevice *_device; uint64_t _length; }
@interface TestTask : TestBaseTask TASK_IVARS
@end
@implementation TestTask
@end
@interface TestTaskNoGpu : TestBaseTask TASK_IVARS
@end
@implementation TestTaskNoGpu
@end
@interface TestTaskWithOwnMethod : TestBaseTask TASK_IVARS
@end
@implementation TestTaskWithOwnMethod
- (id)addressRangesForVirtualPage:(uint32_t)page length:(uint64_t)length readOnly:(bool *)readOnly {
    (void)page; (void)length; (void)readOnly;
    return @"own";
}
@end
@interface TestTaskWithoutIterator : TestBaseTask { @public TestDevice *_device; uint64_t _length; }
@end
@implementation TestTaskWithoutIterator
@end
@interface TestTaskOtherLength : TestBaseTask { @public TestIterator *_pageTableIterator; TestDevice *_device; uint32_t _length; }
@end
@implementation TestTaskOtherLength
@end

@interface TestOtherBase : NSObject
@end
@implementation TestOtherBase
- (id)addressRangesForVirtualPage:(uint64_t)page length:(uint64_t)length readOnly:(bool *)readOnly {
    (void)page; (void)length; (void)readOnly;
    return @"other";
}
- (BOOL)supportsResourceDetachBacking { return NO; }
- (BOOL)supportsBufferWithAddressRanges { return NO; }
- (BOOL)supportsHeapWithAddressRanges { return NO; }
@end
@interface TestTaskOtherSignature : TestOtherBase TASK_IVARS
@end
@implementation TestTaskOtherSignature
@end

static const char *const k_support[3] = {
    "supportsResourceDetachBacking", "supportsBufferWithAddressRanges", "supportsHeapWithAddressRanges",
};
static SEL ranges_sel(void) { return sel_registerName("addressRangesForVirtualPage:length:readOnly:"); }

static bool overrides(Class cls, SEL sel) {
    return class_getMethodImplementation(cls, sel) != class_getMethodImplementation(class_getSuperclass(cls), sel);
}

static id memory_map(uint8_t *ram) {
    typedef struct { uint64_t address, length; void *host; } guest_range_t;
    id descriptor = [[NSClassFromString(@"PGMemoryMapDescriptor") alloc] init];
    ((void (*)(id, SEL, guest_range_t))objc_msgSend)(descriptor, sel_registerName("addRange:"),
                                                     (guest_range_t){ RAM_BASE, RAM_PAGES * PAGE, ram });
    return ((id (*)(id, SEL, id))objc_msgSend)([NSClassFromString(@"PGMemoryMap") alloc],
                                               sel_registerName("initWithDescriptor:"), descriptor);
}

static uint32_t ram_page(uint32_t index) { return (uint32_t)(RAM_BASE / PAGE) + index; }

static void test_page_walk(uint8_t *ram) {
    TestDevice *device = [TestDevice new];
    device->_supported = YES;
    device->_map = memory_map(ram);
    CHECK(device->_map);
    IMP base = class_getMethodImplementation([TestBaseTask class], ranges_sel());
    const char *why = NULL;
    if (!vphone_pg_enable_detach([TestTask class], device, &why)) {
        fprintf(stderr, "enable: %s\n", why);
        CHECK(false);
    }
    CHECK(overrides([TestTask class], ranges_sel()));
    CHECK(class_getMethodImplementation([TestBaseTask class], ranges_sel()) == base);

    TestTask *task = [TestTask new];
    task->_device = device;
    task->_length = 16U * PAGE;
    task->_pageTableIterator = [TestIterator new];
    for (size_t i = 0; i < 3U; i++)
        CHECK(((BOOL (*)(id, SEL))objc_msgSend)(task, sel_registerName(k_support[i])));
    uint32_t *entry = task->_pageTableIterator->_entries;
    const uint32_t w = 1U << 31;
    ranges_fn walk = (ranges_fn)objc_msgSend;
    bool readOnly = true;

    /* Pages 1 to 5: two together, one alone, then two together again. */
    entry[1] = ram_page(10) | w; entry[2] = ram_page(11) | w; entry[3] = ram_page(3) | w;
    entry[4] = ram_page(40) | w; entry[5] = ram_page(41) | w;
    id ranges = walk(task, ranges_sel(), 1, 5U * PAGE, &readOnly);
    CHECK(ranges && [ranges count] == 3U && !readOnly);
    const range_t *r = [ranges ranges];
    CHECK(r[0].address == (uint64_t)(ram + 10U * PAGE) && r[0].length == 2U * PAGE);
    CHECK(r[1].address == (uint64_t)(ram + 3U * PAGE) && r[1].length == PAGE);
    CHECK(r[2].address == (uint64_t)(ram + 40U * PAGE) && r[2].length == 2U * PAGE);

    /* One page that the guest mapped read-only makes the whole resource read-only. */
    entry[3] = ram_page(3);
    CHECK(walk(task, ranges_sel(), 1, 5U * PAGE, &readOnly) && readOnly);
    CHECK(walk(task, ranges_sel(), 1, 2U * PAGE, &readOnly) && !readOnly);

    /* A hole, and pages on both sides of guest RAM. */
    entry[3] = 0;
    CHECK(!walk(task, ranges_sel(), 1, 5U * PAGE, &readOnly));
    entry[3] = ram_page(RAM_PAGES) | w;
    CHECK(!walk(task, ranges_sel(), 1, 5U * PAGE, &readOnly));
    entry[3] = (ram_page(0) - 1U) | w;
    CHECK(!walk(task, ranges_sel(), 1, 5U * PAGE, &readOnly));
    entry[3] = 0x7fffffffU | w;
    CHECK(!walk(task, ranges_sel(), 1, 5U * PAGE, &readOnly));
    entry[3] = ram_page(RAM_PAGES - 1U) | w;
    CHECK(walk(task, ranges_sel(), 1, 5U * PAGE, &readOnly));

    /* Empty, past the end of the task, and so long that the end wraps. */
    CHECK(!walk(task, ranges_sel(), 1, 0, &readOnly));
    entry[15] = ram_page(1) | w;
    CHECK(walk(task, ranges_sel(), 15, PAGE, &readOnly));
    CHECK(!walk(task, ranges_sel(), 15, 2U * PAGE, &readOnly));
    CHECK(!walk(task, ranges_sel(), 16, PAGE, &readOnly));
    CHECK(!walk(task, ranges_sel(), UINT32_MAX, PAGE, &readOnly));
    CHECK(!walk(task, ranges_sel(), 1, UINT64_MAX - PAGE + 1U, &readOnly));
}

@interface TestBacking : NSObject { @public unsigned _failures, _calls; bool _detached; }
@end
@implementation TestBacking
- (BOOL)detachBacking {
    _calls++;
    if (_failures) { _failures--; return NO; }
    _detached = true;
    return YES;
}
@end
@interface TestResource : NSObject { @public TestBacking *_buffer; bool _wasDetached; }
@end
@implementation TestResource
- (void)discard { _wasDetached = _buffer->_detached; }
@end

static void test_discard_repeats_detach(void) {
    CHECK(!vphone_pg_finish_detach_on_discard([TestResource class], "_heap"));
    CHECK(!vphone_pg_finish_detach_on_discard([TestBacking class], "_detached"));
    CHECK(vphone_pg_finish_detach_on_discard([TestResource class], "_buffer"));
    const unsigned failures[3] = { 0, 1, 40 };
    for (size_t i = 0; i < 3U; i++) {
        TestResource *resource = [TestResource new];
        resource->_buffer = [TestBacking new];
        resource->_buffer->_failures = failures[i];
        ((void (*)(id, SEL))objc_msgSend)(resource, sel_registerName("discard"));
        CHECK(resource->_wasDetached && resource->_buffer->_calls == failures[i] + 1U);
    }
}

static void expect_unchanged(Class cls, id device) {
    IMP before[4], after[4];
    for (int pass = 0; pass < 2; pass++) {
        IMP *imp = pass ? after : before;
        for (size_t i = 0; i < 3U; i++) imp[i] = class_getMethodImplementation(cls, sel_registerName(k_support[i]));
        imp[3] = class_getMethodImplementation(cls, ranges_sel());
        const char *why = NULL;
        if (!pass) CHECK(!vphone_pg_enable_detach(cls, device, &why) && why && why[0]);
    }
    CHECK(memcmp(before, after, sizeof(before)) == 0);
}

static void test_unknown_frameworks(void) {
    TestDevice *device = [TestDevice new];
    device->_supported = YES;
    expect_unchanged([TestTaskWithOwnMethod class], device);
    expect_unchanged([TestTaskWithoutIterator class], device);
    expect_unchanged([TestTaskOtherLength class], device);
    expect_unchanged([TestTaskOtherSignature class], device);
    expect_unchanged([TestTaskNoGpu class], [NSObject new]);
    device->_supported = NO;
    expect_unchanged([TestTaskNoGpu class], device);
    CHECK(!vphone_pg_enable_detach(Nil, device, NULL));
}

// MARK: - The framework and GPU of this Mac

static bool gpu_can_detach(id<MTLDevice> gpu) {
    for (size_t i = 0; i < 3U; i++) {
        SEL sel = sel_registerName(k_support[i]);
        if (![(id)gpu respondsToSelector:sel] || !((BOOL (*)(id, SEL))objc_msgSend)(gpu, sel)) return false;
    }
    return true;
}

static void test_graphics_device(uint8_t *ram) {
    vphone_pg_bridge_t *pg = vphone_pg_create(ram, RAM_BASE, RAM_PAGES * PAGE, 1206, 2622, NULL, NULL);
    CHECK(pg);
    Class task = objc_getClass("PGLocalTask");
    CHECK(task && overrides(task, ranges_sel()));
    for (size_t i = 0; i < 3U; i++) CHECK(overrides(task, sel_registerName(k_support[i])));
    vphone_pg_destroy(pg);
}

static void clear_texture(id<MTLCommandQueue> queue, id<MTLTexture> texture) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(1, 1, 1, 1);
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    [[commands renderCommandEncoderWithDescriptor:pass] endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    CHECK(commands.status == MTLCommandBufferStatusCompleted);
}

static bool page_is(const uint8_t *ram, uint32_t page, uint8_t value) {
    for (uint64_t i = 0; i < PAGE; i++) if (ram[page * PAGE + i] != value) return false;
    return true;
}

static id make_ranges(uint8_t *ram, uint32_t first, uint32_t second) {
    range_t r[2] = { { (uint64_t)(ram + first * PAGE), PAGE }, { (uint64_t)(ram + second * PAGE), PAGE } };
    return [[NSClassFromString(@"MTLResourceAddressRangeArray") alloc] initWithRanges:r count:2];
}

/* A buffer whose memory can be taken away and replaced, as the framework makes it. */
static id new_detachable_buffer(id<MTLDevice> gpu, uint64_t length) {
    mach_vm_address_t reserved = 0;
    CHECK(mach_vm_allocate(mach_task_self(), &reserved, length, VM_FLAGS_ANYWHERE) == KERN_SUCCESS);
    id descriptor = [NSClassFromString(@"MTLBufferDescriptor") new];
    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(descriptor, sel_registerName("setLength:"), length);
    ((void (*)(id, SEL, void *))objc_msgSend)(descriptor, sel_registerName("setContents:"), (void *)reserved);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(descriptor, sel_registerName("setNoCopy:"), YES);
    id buffer = ((id (*)(id, SEL, id))objc_msgSend)(gpu, sel_registerName("newBufferWithDescriptor:"), descriptor);
    CHECK(buffer && [buffer detachBacking]);
    return buffer;
}

static void test_texture_follows(id<MTLDevice> gpu, uint8_t *ram) {
    id<MTLCommandQueue> queue = [gpu newCommandQueue];
    MTLTextureDescriptor *shape = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                     width:128 height:256 mipmapped:NO];
    shape.usage = MTLTextureUsageRenderTarget;
    shape.storageMode = MTLStorageModeShared;

    /* What the framework does without detach: the texture keeps the buffer and its pages. */
    memset(ram, 0, RAM_PAGES * PAGE);
    __block bool freed = false;
    id<MTLTexture> texture = nil;
    @autoreleasepool {
        id<MTLBuffer> buffer = [gpu newBufferWithBytesNoCopy:ram + 2U * PAGE length:2U * PAGE options:0
                                                 deallocator:^(void *p, NSUInteger n) { (void)p; (void)n; freed = true; }];
        texture = [buffer newTextureWithDescriptor:shape offset:0 bytesPerRow:128];
    }
    CHECK(texture && !freed);
    clear_texture(queue, texture);
    CHECK(page_is(ram, 2, 0xff) && page_is(ram, 3, 0xff));

    /* With detach: the same texture writes the new pages and leaves the old ones alone. */
    memset(ram, 0, RAM_PAGES * PAGE);
    id buffer = new_detachable_buffer(gpu, 2U * PAGE);
    CHECK([buffer replaceBackingWithRanges:make_ranges(ram, 2, 5) readOnly:NO]);
    texture = [buffer newTextureWithDescriptor:shape offset:0 bytesPerRow:128];
    clear_texture(queue, texture);
    CHECK(page_is(ram, 2, 0xff) && page_is(ram, 5, 0xff));
    memset(ram, 0, RAM_PAGES * PAGE);
    CHECK([buffer detachBacking]);
    CHECK([buffer replaceBackingWithRanges:make_ranges(ram, 9, 7) readOnly:NO]);
    clear_texture(queue, texture);
    CHECK(page_is(ram, 9, 0xff) && page_is(ram, 7, 0xff));
    for (uint32_t page = 0; page < RAM_PAGES; page++) CHECK(page == 9U || page == 7U || page_is(ram, page, 0));
}

@interface TestGpuResource : NSObject { @public id _backing; }
@end
@implementation TestGpuResource
- (void)discard {}
@end

/* The guest takes the memory back while a command still writes to it. */
static void test_discard_in_flight(id<MTLDevice> gpu, uint8_t *ram) {
    NSString *source = @"#include <metal_stdlib>\n"
        "kernel void fill(device uint *p [[buffer(0)]], uint i [[thread_position_in_grid]]) {\n"
        "    uint x = i;\n"
        "    for (uint n = 0; n < 60000; n++) x = x * 1664525u + 1013904223u;\n"
        "    p[i] = x | 1u;\n"
        "}\n";
    NSError *error = nil;
    id<MTLLibrary> library = [gpu newLibraryWithSource:source options:nil error:&error];
    id<MTLComputePipelineState> fill = library
        ? [gpu newComputePipelineStateWithFunction:[library newFunctionWithName:@"fill"] error:&error] : nil;
    CHECK(fill);
    CHECK(vphone_pg_finish_detach_on_discard([TestGpuResource class], "_backing"));
    id<MTLCommandQueue> queue = [gpu newCommandQueue];
    for (int round = 0; round < 6; round++) {
        TestGpuResource *resource = [TestGpuResource new];
        resource->_backing = new_detachable_buffer(gpu, 2U * PAGE);
        CHECK([resource->_backing replaceBackingWithRanges:make_ranges(ram, 2, 5) readOnly:NO]);
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
        [encoder setComputePipelineState:fill];
        [encoder setBuffer:resource->_backing offset:0 atIndex:0];
        for (int i = 0; i < 40 + 20 * round; i++)
            [encoder dispatchThreads:MTLSizeMake(2U * PAGE / 4U, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        [encoder endEncoding];
        [commands commit];
        [commands waitUntilScheduled];

        ((void (*)(id, SEL))objc_msgSend)(resource, sel_registerName("discard"));
        memset(ram, 0, RAM_PAGES * PAGE);
        CHECK([resource->_backing replaceBackingWithRanges:make_ranges(ram, 9, 7) readOnly:NO]);
        [commands waitUntilCompleted];
        CHECK(commands.status == MTLCommandBufferStatusCompleted);
        CHECK(page_is(ram, 2, 0) && page_is(ram, 5, 0));
    }
}

int main(void) {
    @autoreleasepool {
        uint8_t *ram = mmap(NULL, RAM_PAGES * PAGE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_SHARED, -1, 0);
        CHECK(ram != MAP_FAILED);
        test_unknown_frameworks();
        test_page_walk(ram);
        test_discard_repeats_detach();
        id<MTLDevice> gpu = MTLCreateSystemDefaultDevice();
        if (gpu && gpu_can_detach(gpu)) {
            test_graphics_device(ram);
            test_texture_follows(gpu, ram);
            test_discard_in_flight(gpu, ram);
        } else {
            puts("GpuDetachTests: no GPU that can detach memory, skipped the tests on the GPU");
        }
    }
    puts("GpuDetachTests: ok");
    return 0;
}
