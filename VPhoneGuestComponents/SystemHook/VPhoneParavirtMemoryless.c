#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <unistd.h>

// Core Animation's offscreen passes carry a memoryless second color attachment
// with MTLLoadActionDontCare and use it as a per-pass mask: one draw writes it,
// a later draw reads it by framebuffer fetch. Some of those reads land on
// pixels that no draw of the pass wrote, so they return whatever the tile
// memory held. Under the paravirtual GPU that is sometimes a NaN half float.
// In a tab bar (the Phone app's, for one) a 1-pixel NaN outline around the
// icons reached the selection lens's backdrop capture, its blur spread the NaN
// and its filter turned it into an opaque black block over the icon under the
// lens (iOS 26.6.2 guest on an M2 host).
//
// DontCare allows any initial contents, so Clear is one valid choice of it, and
// on a tile-based GPU clearing a memoryless attachment touches no memory. The
// driver defines both encoder factories directly on AppleParavirtCommandBuffer;
// this replaces them with versions that switch each memoryless DontCare color
// attachment of the caller's descriptor to Clear for the call and put the
// caller's load action and clear color back afterwards.
//
// The driver's classes exist only once Metal has loaded
// AppleParavirtGPUMetalIOGPUFamily. As in VPhoneParavirtEncoder.c, dyld4 fires
// add-image callbacks before libobjc maps the new image's classes, so we hook
// -[_MTLDevice init] (which runs when Metal instantiates AppleParavirtDevice
// right after dlopen maps the driver, before MTLCreateSystemDefaultDevice
// returns) and keep an add-image callback only to catch a lazily loaded Metal.
// See Research/Guest/gpu_acceleration/memoryless-attachments.md.

typedef id (*VPParavirtEncoderFactoryIMP)(id, SEL, id);
typedef id (*VPMTLDeviceInitIMP)(id, SEL);

// MTLClearColor.
typedef struct {
    double red;
    double green;
    double blue;
    double alpha;
} VPClearColor;

typedef id (*VPSendObject)(id, SEL);
typedef id (*VPSendObjectAtIndex)(id, SEL, unsigned long);
typedef unsigned long (*VPSendUnsigned)(id, SEL);
typedef void (*VPSendSetUnsigned)(id, SEL, unsigned long);
typedef VPClearColor (*VPSendClearColor)(id, SEL);
typedef void (*VPSendSetClearColor)(id, SEL, VPClearColor);

// MTLStorageModeMemoryless, MTLLoadActionDontCare, MTLLoadActionClear and
// the number of color attachments a render pass descriptor has.
enum {
    VPStorageModeMemoryless = 3,
    VPLoadActionDontCare = 0,
    VPLoadActionClear = 2,
    VPMaxColorAttachments = 8,
};

typedef struct {
    id attachment;
    VPClearColor clearColor;
} VPClearedAttachment;

typedef struct {
    const char *selectorName;
    IMP replacementIMP;
    _Atomic(VPParavirtEncoderFactoryIMP) *originalSlot;
    bool handled;
} VPParavirtMemorylessTarget;

static os_unfair_lock vpParavirtMemorylessLock = OS_UNFAIR_LOCK_INIT;
static atomic_bool vpParavirtMemorylessDone;
static atomic_bool vpMTLDeviceHookInstalled;
static atomic_bool vpParavirtMemorylessRegistered;

static Class (*vpObjcGetClass)(const char *);
static SEL (*vpSelRegisterName)(const char *);
static Class (*vpClassGetSuperclass)(Class);
static Method (*vpClassGetInstanceMethod)(Class, SEL);
static Method *(*vpClassCopyMethodList)(Class, unsigned int *);
static SEL (*vpMethodGetName)(Method);
static IMP (*vpMethodGetImplementation)(Method);
static IMP (*vpMethodSetImplementation)(Method, IMP);
static void (*vpFree)(void *);
static VPSendObject vpSendObject;
static VPSendObjectAtIndex vpSendObjectAtIndex;
static VPSendUnsigned vpSendUnsigned;
static VPSendSetUnsigned vpSendSetUnsigned;
static VPSendClearColor vpSendClearColor;
static VPSendSetClearColor vpSendSetClearColor;
static SEL vpInitSelector;
static SEL vpColorAttachmentsSelector;
static SEL vpObjectAtIndexedSubscriptSelector;
static SEL vpTextureSelector;
static SEL vpStorageModeSelector;
static SEL vpLoadActionSelector;
static SEL vpSetLoadActionSelector;
static SEL vpClearColorSelector;
static SEL vpSetClearColorSelector;

static _Atomic(VPMTLDeviceInitIMP) vpOriginalMTLDeviceInit;
static _Atomic(VPParavirtEncoderFactoryIMP) vpOriginalRenderEncoderFactory;
static _Atomic(VPParavirtEncoderFactoryIMP) vpOriginalParallelRenderEncoderFactory;

static size_t vpClearMemorylessAttachments(id descriptor, VPClearedAttachment *cleared) {
    if (!descriptor) return 0;
    id attachments = vpSendObject(descriptor, vpColorAttachmentsSelector);
    if (!attachments) return 0;
    size_t count = 0;
    for (unsigned long index = 0; index < VPMaxColorAttachments; index++) {
        id attachment = vpSendObjectAtIndex(attachments, vpObjectAtIndexedSubscriptSelector, index);
        if (!attachment) continue;
        id texture = vpSendObject(attachment, vpTextureSelector);
        if (!texture || vpSendUnsigned(texture, vpStorageModeSelector) != VPStorageModeMemoryless) continue;
        if (vpSendUnsigned(attachment, vpLoadActionSelector) != VPLoadActionDontCare) continue;
        cleared[count].attachment = attachment;
        cleared[count].clearColor = vpSendClearColor(attachment, vpClearColorSelector);
        count++;
        vpSendSetUnsigned(attachment, vpSetLoadActionSelector, VPLoadActionClear);
        vpSendSetClearColor(attachment, vpSetClearColorSelector, (VPClearColor){ 0, 0, 0, 0 });
    }
    return count;
}

static void vpRestoreMemorylessAttachments(const VPClearedAttachment *cleared, size_t count) {
    for (size_t index = 0; index < count; index++) {
        vpSendSetUnsigned(cleared[index].attachment, vpSetLoadActionSelector, VPLoadActionDontCare);
        vpSendSetClearColor(cleared[index].attachment, vpSetClearColorSelector, cleared[index].clearColor);
    }
}

static id vpForwardWithClearedMemoryless(id self, SEL command, id descriptor,
                                         _Atomic(VPParavirtEncoderFactoryIMP) *originalSlot) {
    VPParavirtEncoderFactoryIMP original = atomic_load_explicit(originalSlot, memory_order_acquire);
    if (!original) return nil;
    VPClearedAttachment cleared[VPMaxColorAttachments];
    size_t count = vpClearMemorylessAttachments(descriptor, cleared);
    id encoder = original(self, command, descriptor);
    vpRestoreMemorylessAttachments(cleared, count);
    return encoder;
}

static id vpRenderEncoderFactory(id self, SEL command, id descriptor) {
    return vpForwardWithClearedMemoryless(self, command, descriptor, &vpOriginalRenderEncoderFactory);
}

static id vpParallelRenderEncoderFactory(id self, SEL command, id descriptor) {
    return vpForwardWithClearedMemoryless(self, command, descriptor, &vpOriginalParallelRenderEncoderFactory);
}

static VPParavirtMemorylessTarget vpParavirtMemorylessTargets[] = {
    { "renderCommandEncoderWithDescriptor:", (IMP)vpRenderEncoderFactory, &vpOriginalRenderEncoderFactory, false },
    { "parallelRenderCommandEncoderWithDescriptor:", (IMP)vpParallelRenderEncoderFactory, &vpOriginalParallelRenderEncoderFactory, false },
};

static bool vpResolveParavirtMemorylessObjC(void) {
    if (vpInitSelector && vpSetClearColorSelector) return true;
    Class (*getClass)(const char *) = dlsym(RTLD_DEFAULT, "objc_getClass");
    SEL (*registerSel)(const char *) = dlsym(RTLD_DEFAULT, "sel_registerName");
    Class (*getSuperclass)(Class) = dlsym(RTLD_DEFAULT, "class_getSuperclass");
    Method (*getInstanceMethod)(Class, SEL) = dlsym(RTLD_DEFAULT, "class_getInstanceMethod");
    Method *(*copyMethodList)(Class, unsigned int *) = dlsym(RTLD_DEFAULT, "class_copyMethodList");
    SEL (*getName)(Method) = dlsym(RTLD_DEFAULT, "method_getName");
    IMP (*getImplementation)(Method) = dlsym(RTLD_DEFAULT, "method_getImplementation");
    IMP (*setImplementation)(Method, IMP) = dlsym(RTLD_DEFAULT, "method_setImplementation");
    void (*freeMemory)(void *) = dlsym(RTLD_DEFAULT, "free");
    void *send = dlsym(RTLD_DEFAULT, "objc_msgSend");
    if (!getClass || !registerSel || !getSuperclass || !getInstanceMethod || !copyMethodList ||
        !getName || !getImplementation || !setImplementation || !freeMemory || !send) {
        return false;
    }
    vpObjcGetClass = getClass;
    vpSelRegisterName = registerSel;
    vpClassGetSuperclass = getSuperclass;
    vpClassGetInstanceMethod = getInstanceMethod;
    vpClassCopyMethodList = copyMethodList;
    vpMethodGetName = getName;
    vpMethodGetImplementation = getImplementation;
    vpMethodSetImplementation = setImplementation;
    vpFree = freeMemory;
    vpSendObject = (VPSendObject)send;
    vpSendObjectAtIndex = (VPSendObjectAtIndex)send;
    vpSendUnsigned = (VPSendUnsigned)send;
    vpSendSetUnsigned = (VPSendSetUnsigned)send;
    vpSendClearColor = (VPSendClearColor)send;
    vpSendSetClearColor = (VPSendSetClearColor)send;
    vpColorAttachmentsSelector = vpSelRegisterName("colorAttachments");
    vpObjectAtIndexedSubscriptSelector = vpSelRegisterName("objectAtIndexedSubscript:");
    vpTextureSelector = vpSelRegisterName("texture");
    vpStorageModeSelector = vpSelRegisterName("storageMode");
    vpLoadActionSelector = vpSelRegisterName("loadAction");
    vpSetLoadActionSelector = vpSelRegisterName("setLoadAction:");
    vpClearColorSelector = vpSelRegisterName("clearColor");
    vpInitSelector = vpSelRegisterName("init");
    vpSetClearColorSelector = vpSelRegisterName("setClearColor:");
    return vpInitSelector != NULL && vpSetClearColorSelector != NULL;
}

// The class's own method, never one it inherits: replacing an inherited IMP
// would change every other class that shares it.
static Method vpDirectMethod(Class cls, SEL selector) {
    unsigned int count = 0;
    Method *methods = vpClassCopyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int index = 0; index < count && !found; index++) {
        if (vpMethodGetName(methods[index]) == selector) found = methods[index];
    }
    vpFree(methods);
    return found;
}

static bool vpEnsureClearedMemorylessLocked(Class cls, VPParavirtMemorylessTarget *target) {
    if (target->handled) return true;
    Method method = vpDirectMethod(cls, vpSelRegisterName(target->selectorName));
    if (!method) {
        // A future driver that inherits the factory gets no replacement.
        target->handled = true;
        return true;
    }
    IMP previous = vpMethodGetImplementation(method);
    if (previous && previous != target->replacementIMP) {
        atomic_store_explicit(target->originalSlot, (VPParavirtEncoderFactoryIMP)previous, memory_order_release);
        IMP replaced = vpMethodSetImplementation(method, target->replacementIMP);
        if (replaced && replaced != previous && replaced != target->replacementIMP) {
            atomic_store_explicit(target->originalSlot, (VPParavirtEncoderFactoryIMP)replaced, memory_order_release);
        }
    }
    target->handled = true;
    return true;
}

static void vpEnsureAllParavirtMemoryless(void) {
    if (atomic_load_explicit(&vpParavirtMemorylessDone, memory_order_acquire)) return;
    Class cls = vpObjcGetClass("AppleParavirtCommandBuffer");
    if (!cls) return;
    os_unfair_lock_lock(&vpParavirtMemorylessLock);
    size_t count = sizeof(vpParavirtMemorylessTargets) / sizeof(vpParavirtMemorylessTargets[0]);
    for (size_t index = 0; index < count; index++) {
        (void)vpEnsureClearedMemorylessLocked(cls, &vpParavirtMemorylessTargets[index]);
    }
    atomic_store_explicit(&vpParavirtMemorylessDone, true, memory_order_release);
    os_unfair_lock_unlock(&vpParavirtMemorylessLock);
}

static id vpMTLDeviceInit(id self, SEL command) {
    vpEnsureAllParavirtMemoryless();
    VPMTLDeviceInitIMP original = atomic_load_explicit(&vpOriginalMTLDeviceInit, memory_order_acquire);
    return original ? original(self, command) : self;
}

static void vpInstallMTLDeviceHook(void) {
    if (atomic_load_explicit(&vpMTLDeviceHookInstalled, memory_order_acquire)) return;
    Class deviceClass = vpObjcGetClass("_MTLDevice");
    if (!deviceClass) return;

    os_unfair_lock_lock(&vpParavirtMemorylessLock);
    if (!atomic_load_explicit(&vpMTLDeviceHookInstalled, memory_order_relaxed)) {
        Method initMethod = vpClassGetInstanceMethod(deviceClass, vpInitSelector);
        Class superClass = vpClassGetSuperclass(deviceClass);
        Method superInitMethod = superClass ? vpClassGetInstanceMethod(superClass, vpInitSelector) : NULL;
        // Only swap _MTLDevice's own -init, never an inherited NSObject -init.
        if (initMethod && initMethod != superInitMethod) {
            IMP previous = vpMethodGetImplementation(initMethod);
            if (previous && previous != (IMP)vpMTLDeviceInit) {
                atomic_store_explicit(&vpOriginalMTLDeviceInit, (VPMTLDeviceInitIMP)previous, memory_order_release);
                IMP replaced = vpMethodSetImplementation(initMethod, (IMP)vpMTLDeviceInit);
                if (replaced && replaced != previous && replaced != (IMP)vpMTLDeviceInit) {
                    atomic_store_explicit(&vpOriginalMTLDeviceInit, (VPMTLDeviceInitIMP)replaced, memory_order_release);
                }
            }
            atomic_store_explicit(&vpMTLDeviceHookInstalled, true, memory_order_release);
        }
    }
    os_unfair_lock_unlock(&vpParavirtMemorylessLock);
}

static void vpParavirtMemorylessImageAdded(const struct mach_header *header, intptr_t slide) {
    (void)header;
    (void)slide;
    if (atomic_load_explicit(&vpParavirtMemorylessDone, memory_order_acquire)) return;
    vpEnsureAllParavirtMemoryless();
    if (!atomic_load_explicit(&vpParavirtMemorylessDone, memory_order_acquire)) {
        vpInstallMTLDeviceHook();
    }
}

void vpInstallParavirtMemorylessClear(void) {
    if (getpid() == 1) return;
    if (!vpResolveParavirtMemorylessObjC()) return;
    vpEnsureAllParavirtMemoryless();
    if (atomic_load_explicit(&vpParavirtMemorylessDone, memory_order_acquire)) return;
    vpInstallMTLDeviceHook();
    if (!atomic_load_explicit(&vpMTLDeviceHookInstalled, memory_order_acquire) &&
        !atomic_exchange_explicit(&vpParavirtMemorylessRegistered, true, memory_order_acq_rel)) {
        _dyld_register_func_for_add_image(vpParavirtMemorylessImageAdded);
    }
}
