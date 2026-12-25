#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <assert.h>
#import <dlfcn.h>
#import <stdio.h>

// What a driver factory saw for each color attachment while it ran.
typedef struct {
    int calls;
    MTLLoadAction loadActions[4];
    MTLClearColor clearColors[4];
} VPSeenPass;

static void vpRecordPass(VPSeenPass *seen, MTLRenderPassDescriptor *descriptor) {
    seen->calls++;
    for (NSUInteger index = 0; index < 4; index++) {
        seen->loadActions[index] = descriptor.colorAttachments[index].loadAction;
        seen->clearColors[index] = descriptor.colorAttachments[index].clearColor;
    }
}

#ifdef VP_PARAVIRT_MOCK_DRIVER

static VPSeenPass gRenderSeen;
static VPSeenPass gParallelSeen;

VPSeenPass *vpMockRenderSeen(void) { return &gRenderSeen; }
VPSeenPass *vpMockParallelSeen(void) { return &gParallelSeen; }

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

// AppleParavirtGPUMetalIOGPUFamily defines both factories on the leaf class.
@interface AppleParavirtCommandBuffer : NSObject
- (id)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor;
- (id)parallelRenderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor;
@end
@implementation AppleParavirtCommandBuffer
- (id)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor {
    vpRecordPass(&gRenderSeen, descriptor);
    return descriptor ? @"render encoder" : nil;
}
- (id)parallelRenderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor {
    vpRecordPass(&gParallelSeen, descriptor);
    return descriptor ? @"parallel render encoder" : nil;
}
@end

#else

extern void vpInstallParavirtMemorylessClear(void);

static VPSeenPass gUnhookedSeen;

// Stand-in for Metal.framework's _MTLDevice (already loaded by Metal.framework).
@interface _MTLDevice : NSObject
@end

// Negative control: another command buffer class keeps the caller's DontCare.
@interface VPTestOtherCommandBuffer : NSObject
- (id)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor;
@end
@implementation VPTestOtherCommandBuffer
- (id)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor {
    vpRecordPass(&gUnhookedSeen, descriptor);
    return @"other encoder";
}
@end

@protocol VPTestEncoderFactories <NSObject>
- (id)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor;
- (id)parallelRenderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor;
@end

static BOOL vpSameColor(MTLClearColor a, MTLClearColor b) {
    return a.red == b.red && a.green == b.green && a.blue == b.blue && a.alpha == b.alpha;
}

static id<MTLTexture> vpTexture(id<MTLDevice> device, MTLStorageMode mode) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                          width:16
                                                                                         height:16
                                                                                      mipmapped:NO];
    descriptor.usage = MTLTextureUsageRenderTarget;
    descriptor.storageMode = mode;
    id<MTLTexture> texture = [device newTextureWithDescriptor:descriptor];
    assert(texture != nil);
    return texture;
}

// c0 private Load, c1 memoryless DontCare, c2 memoryless Clear, c3 private DontCare.
static MTLRenderPassDescriptor *vpPass(id<MTLDevice> device) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = vpTexture(device, MTLStorageModePrivate);
    pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
    pass.colorAttachments[1].texture = vpTexture(device, MTLStorageModeMemoryless);
    pass.colorAttachments[1].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[1].clearColor = MTLClearColorMake(0.25, 0.5, 0.75, 1);
    pass.colorAttachments[2].texture = vpTexture(device, MTLStorageModeMemoryless);
    pass.colorAttachments[2].loadAction = MTLLoadActionClear;
    pass.colorAttachments[2].clearColor = MTLClearColorMake(1, 0, 0, 1);
    pass.colorAttachments[3].texture = vpTexture(device, MTLStorageModePrivate);
    pass.colorAttachments[3].loadAction = MTLLoadActionDontCare;
    return pass;
}

// Only the memoryless DontCare attachment is cleared, to zero, during the call.
static void vpExpectClearedDuringCall(const VPSeenPass *seen) {
    assert(seen->loadActions[0] == MTLLoadActionLoad);
    assert(seen->loadActions[1] == MTLLoadActionClear);
    assert(vpSameColor(seen->clearColors[1], MTLClearColorMake(0, 0, 0, 0)));
    assert(seen->loadActions[2] == MTLLoadActionClear);
    assert(vpSameColor(seen->clearColors[2], MTLClearColorMake(1, 0, 0, 1)));
    assert(seen->loadActions[3] == MTLLoadActionDontCare);
}

// The caller gets its own descriptor back unchanged.
static void vpExpectRestored(MTLRenderPassDescriptor *pass) {
    assert(pass.colorAttachments[0].loadAction == MTLLoadActionLoad);
    assert(pass.colorAttachments[1].loadAction == MTLLoadActionDontCare);
    assert(vpSameColor(pass.colorAttachments[1].clearColor, MTLClearColorMake(0.25, 0.5, 0.75, 1)));
    assert(pass.colorAttachments[2].loadAction == MTLLoadActionClear);
    assert(vpSameColor(pass.colorAttachments[2].clearColor, MTLClearColorMake(1, 0, 0, 1)));
    assert(pass.colorAttachments[3].loadAction == MTLLoadActionDontCare);
}

int main(int argc, char **argv) {
    assert(argc == 2);
    @autoreleasepool {
        id<MTLDevice> metal = MTLCreateSystemDefaultDevice();
        assert(metal != nil);

        // 1. Install before the driver bundle is loaded, matching real process
        // launch where SystemHook initializes before MTLCreateSystemDefaultDevice
        // dlopens AppleParavirtGPUMetalIOGPUFamily and instantiates AppleParavirtDevice.
        assert(objc_getClass("AppleParavirtCommandBuffer") == Nil);
        vpInstallParavirtMemorylessClear();

        void *driver = dlopen(argv[1], RTLD_NOW);
        assert(driver != NULL);
        VPSeenPass *(*renderSeen)(void) = dlsym(driver, "vpMockRenderSeen");
        VPSeenPass *(*parallelSeen)(void) = dlsym(driver, "vpMockParallelSeen");
        assert(renderSeen != NULL && parallelSeen != NULL);

        // Simulate MTLCreateSystemDefaultDevice instantiating AppleParavirtDevice.
        Class deviceClass = objc_getClass("AppleParavirtDevice");
        assert(deviceClass != Nil);
        id device = [deviceClass new];
        assert(device != nil);

        Class bufferClass = objc_getClass("AppleParavirtCommandBuffer");
        assert(bufferClass != Nil);
        id<VPTestEncoderFactories> buffer = [bufferClass new];

        // 2. Negative control: a class the shim does not target sees DontCare.
        MTLRenderPassDescriptor *other = vpPass(metal);
        assert([[VPTestOtherCommandBuffer new] renderCommandEncoderWithDescriptor:other] != nil);
        assert(gUnhookedSeen.calls == 1);
        assert(gUnhookedSeen.loadActions[1] == MTLLoadActionDontCare);

        // 3. Both factories run once per call with the memoryless attachment
        // cleared, return the driver's encoder, and leave the descriptor as it was.
        MTLRenderPassDescriptor *pass = vpPass(metal);
        assert([[buffer renderCommandEncoderWithDescriptor:pass] isEqual:@"render encoder"]);
        assert(renderSeen()->calls == 1);
        vpExpectClearedDuringCall(renderSeen());
        vpExpectRestored(pass);

        assert([[buffer parallelRenderCommandEncoderWithDescriptor:pass] isEqual:@"parallel render encoder"]);
        assert(parallelSeen()->calls == 1);
        vpExpectClearedDuringCall(parallelSeen());
        vpExpectRestored(pass);

        // 4. A nil descriptor reaches the driver as nil.
        assert([buffer renderCommandEncoderWithDescriptor:nil] == nil);
        assert(renderSeen()->calls == 2);

        // 5. Re-running installation or creating another device is idempotent:
        // the driver's factory still runs exactly once per call.
        vpInstallParavirtMemorylessClear();
        id secondDevice = [deviceClass new];
        assert(secondDevice != nil);
        assert([[buffer renderCommandEncoderWithDescriptor:pass] isEqual:@"render encoder"]);
        assert(renderSeen()->calls == 3);
        vpExpectClearedDuringCall(renderSeen());
        vpExpectRestored(pass);

        puts("ParavirtMemorylessClearTests: all checks passed");
    }
    return 0;
}

#endif
