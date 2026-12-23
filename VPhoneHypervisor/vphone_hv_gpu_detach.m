#import "vphone_hv_gpu_detach.h"

#import <objc/message.h>
#import <objc/runtime.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/sysctl.h>
#import <unistd.h>

#define VPHONE_PG_PAGE_SHIFT 14U
#define VPHONE_PG_PAGE_SIZE  (1ULL << VPHONE_PG_PAGE_SHIFT)

/* MTLAddressRange */
typedef struct { uint64_t address, length; } vphone_pg_range_t;

@interface NSObject (VPhonePGDetach)
- (void)visitPagesInRange:(uint64_t)offset
                   length:(uint64_t)length
                  visitor:(void (^)(uint64_t offset, uint32_t page, bool writable))visitor;
- (void *)virtualAddressForPhysical:(uint64_t)address length:(uint64_t)length;
- (id)memoryMap;
- (instancetype)initWithRanges:(const vphone_pg_range_t *)ranges count:(NSUInteger)count;
- (BOOL)detachBacking;
@end

static const char *const k_support[3] = {
    "supportsResourceDetachBacking", "supportsBufferWithAddressRanges", "supportsHeapWithAddressRanges",
};
static const char k_support_type[] = "B16@0:8";
static const char k_ranges[] = "addressRangesForVirtualPage:length:readOnly:";
static const char k_ranges_type[] = "@36@0:8I16Q20^B28";

static Ivar g_iterator, g_device, g_length;

static BOOL vphone_pg_yes(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return YES;
}

/* The host addresses behind [virtualPage, virtualPage + length) of the guest's GPU task. Page
 * table, offset and length come from the guest. The iterator raises for a hole, a misaligned
 * range and a broken table, as it does for the framework's own mappings. nil for the rest: the
 * caller then fails to attach the memory and raises too. */
static id vphone_pg_address_ranges(id self, SEL _cmd, uint32_t virtualPage, uint64_t length, bool *readOnly) {
    (void)_cmd;
    uint64_t offset = (uint64_t)virtualPage << VPHONE_PG_PAGE_SHIFT, end = 0;
    uint64_t limit = *(const uint64_t *)((const uint8_t *)(__bridge const void *)self + ivar_getOffset(g_length));
    if (length == 0 || __builtin_add_overflow(offset, length, &end) || end > limit) return nil;

    id map = [object_getIvar(self, g_device) memoryMap];
    NSMutableData *ranges = [NSMutableData data];
    __block uint64_t mapped = 0;
    __block bool valid = map != nil, allWritable = true;
    [object_getIvar(self, g_iterator) visitPagesInRange:offset
                                                 length:length
                                                visitor:^(uint64_t at, uint32_t page, bool writable) {
        (void)at;
        if (!valid) return;
        /* Checks that the whole page lies in guest RAM. */
        uint64_t address = (uint64_t)[map virtualAddressForPhysical:(uint64_t)page << VPHONE_PG_PAGE_SHIFT
                                                             length:VPHONE_PG_PAGE_SIZE];
        if (!address) {
            valid = false;
            return;
        }
        allWritable = allWritable && writable;
        mapped += VPHONE_PG_PAGE_SIZE;
        NSUInteger count = ranges.length / sizeof(vphone_pg_range_t);
        vphone_pg_range_t *last = count ? (vphone_pg_range_t *)ranges.mutableBytes + (count - 1U) : NULL;
        if (last && last->address + last->length == address) {
            last->length += VPHONE_PG_PAGE_SIZE;
        } else {
            vphone_pg_range_t next = { address, VPHONE_PG_PAGE_SIZE };
            [ranges appendBytes:&next length:sizeof(next)];
        }
    }];
    /* The iterator skips holes for some tasks. Fewer pages than asked for would shift the rest. */
    if (!valid || mapped != length) return nil;
    if (readOnly) *readOnly = !allWritable;
    return [[objc_getClass("MTLResourceAddressRangeArray") alloc] initWithRanges:ranges.bytes
                                                                           count:ranges.length / sizeof(vphone_pg_range_t)];
}

static bool has_method(Class cls, const char *name, const char *type) {
    Method method = cls ? class_getInstanceMethod(cls, sel_registerName(name)) : NULL;
    const char *found = method ? method_getTypeEncoding(method) : NULL;
    return found && strcmp(found, type) == 0;
}

void vphone_pg_warn_stays_mapped(const char *why) {
    char chip[64] = "unknown chip", version[32] = "?";
    size_t size = sizeof(chip);
    (void)sysctlbyname("machdep.cpu.brand_string", chip, &size, NULL, 0);
    size = sizeof(version);
    (void)sysctlbyname("kern.osproductversion", version, &size, NULL, 0);
    fprintf(stderr, "[PG] WARNING: released graphics memory stays mapped (%s, macOS %s): %s. "
                    "The GPU can overwrite guest memory.\n", chip, version, why);
}

/* -detachBacking waits until the GPU no longer uses the memory. After such a wait it often returns
 * NO and has detached nothing; the next call then succeeds, within a millisecond on an M1. The
 * framework ignores the result, so the pages would stay mapped, and attaching new ones would raise. */
static void finish_detach(id backing) {
    for (unsigned attempt = 0; attempt < 1000U; attempt++) {
        if ([backing detachBacking]) return;
        if (attempt >= 16U) usleep(1000);
    }
    vphone_pg_warn_stays_mapped("the GPU does not let go of it");
}

bool vphone_pg_finish_detach_on_discard(Class resource, const char *backing) {
    SEL sel = sel_registerName("discard");
    Ivar ivar = resource ? class_getInstanceVariable(resource, backing) : NULL;
    const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    if (!type || type[0] != '@' || !has_method(resource, "discard", "v16@0:8")) return false;
    void (*original)(id, SEL) = (void (*)(id, SEL))class_getMethodImplementation(resource, sel);
    class_replaceMethod(resource, sel, imp_implementationWithBlock(^(id self) {
        finish_detach(object_getIvar(self, ivar));
        original(self, sel);
    }), "v16@0:8");
    return true;
}

static Ivar find_ivar(Class cls, const char *name, const char *type) {
    Ivar ivar = class_getInstanceVariable(cls, name);
    const char *found = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    return found && strcmp(found, type) == 0 ? ivar : NULL;
}

static Class ivar_class(Ivar ivar) {
    const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL; /* @"Name" */
    size_t length = type ? strlen(type) : 0U;
    if (length < 4U || type[0] != '@' || type[1] != '"') return Nil;
    char name[64];
    if (length - 3U >= sizeof(name)) return Nil;
    memcpy(name, type + 2, length - 3U);
    name[length - 3U] = '\0';
    return objc_getClass(name);
}

bool vphone_pg_enable_detach(Class localTask, id device, const char **why) {
    const char *unused;
    if (!why) why = &unused;
    *why = "the framework differs from the versions we know";
    Class base = localTask ? class_getSuperclass(localTask) : Nil;
    if (!base) return false;

    SEL rangesSel = sel_registerName(k_ranges);
    if (!has_method(localTask, k_ranges, k_ranges_type)) return false;
    if (class_getMethodImplementation(localTask, rangesSel) != class_getMethodImplementation(base, rangesSel)) {
        *why = "the framework has its own method";
        return false;
    }
    for (size_t i = 0; i < 3U; i++) {
        SEL sel = sel_registerName(k_support[i]);
        if (!has_method(localTask, k_support[i], k_support_type) ||
            class_getMethodImplementation(localTask, sel) != class_getMethodImplementation(base, sel)) return false;
    }

    Ivar iterator = class_getInstanceVariable(localTask, "_pageTableIterator");
    Ivar owner = class_getInstanceVariable(localTask, "_device");
    Ivar length = find_ivar(localTask, "_length", "Q");
    Class ownerClass = ivar_class(owner);
    Class buffer = objc_getClass("PGDetachBufferResource"), heap = objc_getClass("PGDetachHeapResource");
    if (!length ||
        !has_method(ivar_class(iterator), "visitPagesInRange:length:visitor:", "v40@0:8Q16Q24@?32") ||
        !has_method(ownerClass, "memoryMap", "@16@0:8") ||
        !has_method(objc_getClass("PGMemoryMap"), "virtualAddressForPhysical:length:", "^v32@0:8Q16Q24") ||
        !has_method(objc_getClass("MTLResourceAddressRangeArray"), "initWithRanges:count:",
                    "@32@0:8^{MTLAddressRange=QQ}16Q24") ||
        !has_method(buffer, "discard", "v16@0:8") || !class_getInstanceVariable(buffer, "_buffer") ||
        !has_method(heap, "discard", "v16@0:8") || !class_getInstanceVariable(heap, "_heap")) return false;

    for (size_t i = 0; i < 3U; i++) {
        SEL sel = sel_registerName(k_support[i]);
        if (!has_method(object_getClass(device), k_support[i], k_support_type) ||
            !((BOOL (*)(id, SEL))objc_msgSend)(device, sel)) {
            *why = "the GPU cannot detach memory";
            return false;
        }
    }

    g_iterator = iterator;
    g_device = owner;
    g_length = length;
    static bool finishing; /* once, however often this is called */
    if (!finishing) {
        if (!vphone_pg_finish_detach_on_discard(buffer, "_buffer") ||
            !vphone_pg_finish_detach_on_discard(heap, "_heap")) return false;
        finishing = true;
    }
    /* The answers last: with one of them and without the method, the framework would abort. */
    if (!class_addMethod(localTask, rangesSel, (IMP)vphone_pg_address_ranges, k_ranges_type)) {
        *why = "the framework has its own method";
        return false;
    }
    for (size_t i = 0; i < 3U; i++)
        class_replaceMethod(localTask, sel_registerName(k_support[i]), (IMP)vphone_pg_yes, k_support_type);
    *why = "";
    return true;
}
