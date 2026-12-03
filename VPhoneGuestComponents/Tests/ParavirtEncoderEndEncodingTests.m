#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <assert.h>
#import <dlfcn.h>
#import <stdio.h>

#ifdef VP_PARAVIRT_MOCK_DRIVER

static int gSerializerEndCount = 0;
static int gParallelEndCount = 0;

int vpMockSerializerEndCount(void) { return gSerializerEndCount; }
int vpMockParallelEndCount(void) { return gParallelEndCount; }

// Matches Metal's _MTLDevice base class already loaded in the host process.
@interface _MTLDevice : NSObject
@end

@interface AppleParavirtDevice : _MTLDevice
@end
@implementation AppleParavirtDevice
- (instancetype)init {
    return [super init];
}
@end

// Paravirtual GPU hierarchy matching AppleParavirtGPUMetalIOGPUFamily:
// endEncoding is defined only on the shared PGSerializer* base classes.
@interface PGSerializerCommandEncoder : NSObject
- (void)endEncoding;
@end
@implementation PGSerializerCommandEncoder
- (void)endEncoding {
    gSerializerEndCount++;
}
@end

@interface PGSerializerBlitCommandEncoder : PGSerializerCommandEncoder
@end
@implementation PGSerializerBlitCommandEncoder
@end

@interface AppleParavirtBlitCommandEncoder : PGSerializerBlitCommandEncoder
@end
@implementation AppleParavirtBlitCommandEncoder
@end

@interface VPTestSubBlitEncoder : AppleParavirtBlitCommandEncoder
@end
@implementation VPTestSubBlitEncoder
@end

@interface PGSerializerRenderCommandEncoder : PGSerializerCommandEncoder
@end
@implementation PGSerializerRenderCommandEncoder
@end

@interface AppleParavirtRenderCommandEncoder : PGSerializerRenderCommandEncoder
@end
@implementation AppleParavirtRenderCommandEncoder
@end

@interface PGSerializerParallelRenderCommandEncoder : NSObject
- (void)endEncoding;
@end
@implementation PGSerializerParallelRenderCommandEncoder
- (void)endEncoding {
    gParallelEndCount++;
}
@end

@interface AppleParavirtParallelRenderCommandEncoder : PGSerializerParallelRenderCommandEncoder
@end
@implementation AppleParavirtParallelRenderCommandEncoder
@end

#else

extern void vpInstallParavirtEncoderEndEncoding(void);

static int gUnfixedEndCount = 0;
static int gBrokenSwizzleEntries = 0;
static int gFixedSwizzleEntries = 0;

// Stand-in for Metal.framework's _MTLDevice (already loaded by Metal.framework).
@interface _MTLDevice : NSObject
@end

static BOOL vpHasDirectMethod(Class cls, SEL selector) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    BOOL found = NO;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == selector) {
            found = YES;
            break;
        }
    }
    free(methods);
    return found;
}

// Mirrors UnionOpenPlatform's _GMRecordMetalMethodSwizzle (0x25f5c) verbatim.
static void vpUnionOpenPlatformSwizzle(Class origClass, SEL origSel,
                                       Class swizzleClass, SEL swizzleSel) {
    Method origMethod = class_getInstanceMethod(origClass, origSel);
    Method swizzleMethod = class_getInstanceMethod(swizzleClass, swizzleSel);
    BOOL didAdd = class_addMethod(origClass, origSel,
                                  method_getImplementation(swizzleMethod),
                                  method_getTypeEncoding(swizzleMethod));
    if (didAdd) {
        class_replaceMethod(swizzleClass, swizzleSel,
                            method_getImplementation(origMethod),
                            method_getTypeEncoding(origMethod));
    } else {
        method_exchangeImplementations(origMethod, swizzleMethod);
    }
}

@interface NSObject (VPTestMTLSwizzle)
- (void)vp_test_swizzled_endEncoding_broken;
- (void)vp_test_swizzled_endEncoding_fixed;
@end

@implementation NSObject (VPTestMTLSwizzle)
- (void)vp_test_swizzled_endEncoding_broken {
    gBrokenSwizzleEntries++;
    if (gBrokenSwizzleEntries >= 8) {
        // Guard against infinite recursion in the unfixed negative-control test.
        return;
    }
    [self vp_test_swizzled_endEncoding_broken];
}

- (void)vp_test_swizzled_endEncoding_fixed {
    gFixedSwizzleEntries++;
    assert(gFixedSwizzleEntries < 8);
    [self vp_test_swizzled_endEncoding_fixed];
}
@end

// Negative-control hierarchy (not touched by vpInstallParavirtEncoderEndEncoding).
@interface VPTestUnfixedBaseEncoder : NSObject
- (void)endEncoding;
@end
@implementation VPTestUnfixedBaseEncoder
- (void)endEncoding {
    gUnfixedEndCount++;
}
@end

@interface VPTestUnfixedLeafEncoder : VPTestUnfixedBaseEncoder
@end
@implementation VPTestUnfixedLeafEncoder
@end

@interface VPTestCommandBuffer : NSObject
@end
@implementation VPTestCommandBuffer
@end

@protocol VPTestEndEncoding <NSObject>
- (void)endEncoding;
@end

int main(int argc, char **argv) {
    assert(argc == 2);
    @autoreleasepool {
        SEL endSel = @selector(endEncoding);

        // 1. Negative control: without a direct -endEncoding on the leaf encoder,
        // UnionOpenPlatform's swizzle recurses on NSObject instead of calling super.
        assert(!vpHasDirectMethod([VPTestUnfixedLeafEncoder class], endSel));
        vpUnionOpenPlatformSwizzle([VPTestUnfixedLeafEncoder class], endSel,
                                   [VPTestCommandBuffer class],
                                   @selector(vp_test_swizzled_endEncoding_broken));
        VPTestUnfixedLeafEncoder *brokenEncoder = [VPTestUnfixedLeafEncoder new];
        [brokenEncoder endEncoding];
        assert(gBrokenSwizzleEntries == 8);
        assert(gUnfixedEndCount == 0);

        // 2. Install before the driver bundle is loaded, matching real app launch
        // where SystemHook initializes before MTLCreateSystemDefaultDevice dlopens
        // AppleParavirtGPUMetalIOGPUFamily and instantiates AppleParavirtDevice.
        assert(objc_getClass("AppleParavirtBlitCommandEncoder") == Nil);
        vpInstallParavirtEncoderEndEncoding();

        void *driver = dlopen(argv[1], RTLD_NOW);
        assert(driver != NULL);
        int (*serializerEndCount)(void) = dlsym(driver, "vpMockSerializerEndCount");
        int (*parallelEndCount)(void) = dlsym(driver, "vpMockParallelEndCount");
        assert(serializerEndCount != NULL && parallelEndCount != NULL);

        // Simulate MTLCreateSystemDefaultDevice instantiating AppleParavirtDevice.
        Class deviceClass = objc_getClass("AppleParavirtDevice");
        assert(deviceClass != Nil);
        id device = [deviceClass new];
        assert(device != nil);

        Class blitClass = objc_getClass("AppleParavirtBlitCommandEncoder");
        Class renderClass = objc_getClass("AppleParavirtRenderCommandEncoder");
        Class parallelClass = objc_getClass("AppleParavirtParallelRenderCommandEncoder");
        Class subBlitClass = objc_getClass("VPTestSubBlitEncoder");
        assert(blitClass && renderClass && parallelClass && subBlitClass);

        // -[_MTLDevice init] must have installed direct -endEncoding methods
        // before MTLCreateSystemDefaultDevice returns the device.
        assert(vpHasDirectMethod(blitClass, endSel));
        assert(vpHasDirectMethod(renderClass, endSel));
        assert(vpHasDirectMethod(parallelClass, endSel));

        // 3. Direct calls on all three leaf encoders and a subclass forward cleanly to super.
        id<VPTestEndEncoding> blit = [blitClass new];
        id<VPTestEndEncoding> render = [renderClass new];
        id<VPTestEndEncoding> parallel = [parallelClass new];
        id<VPTestEndEncoding> subBlit = [subBlitClass new];

        [blit endEncoding];
        [render endEncoding];
        [subBlit endEncoding];
        [parallel endEncoding];
        assert(serializerEndCount() == 3);
        assert(parallelEndCount() == 1);

        // 4. Now apply UnionOpenPlatform's exact buggy swizzle (swizzleClass = CommandBuffer).
        // Because AppleParavirtBlitCommandEncoder directly owns -endEncoding,
        // class_addMethod returns NO and method_exchangeImplementations swaps cleanly.
        vpUnionOpenPlatformSwizzle(blitClass, endSel,
                                   [VPTestCommandBuffer class],
                                   @selector(vp_test_swizzled_endEncoding_fixed));

        [blit endEncoding];
        assert(gFixedSwizzleEntries == 1);
        assert(serializerEndCount() == 4);

        // Subclass of AppleParavirtBlitCommandEncoder also dispatches cleanly without looping.
        [subBlit endEncoding];
        assert(gFixedSwizzleEntries == 2);
        assert(serializerEndCount() == 5);

        // 5. Re-running installation or creating another device is idempotent.
        vpInstallParavirtEncoderEndEncoding();
        id secondDevice = [deviceClass new];
        assert(secondDevice != nil);
        [blit endEncoding];
        assert(gFixedSwizzleEntries == 3);
        assert(serializerEndCount() == 6);

        puts("ParavirtEncoderEndEncodingTests: all checks passed");
    }
    return 0;
}

#endif
