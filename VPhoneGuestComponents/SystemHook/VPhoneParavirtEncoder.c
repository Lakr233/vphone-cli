#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <unistd.h>

// Real Apple AGX Metal drivers implement -endEncoding directly on each leaf
// encoder class (AGXGxxFamilyBlitContext, RenderContext, ComputeContext).
// AppleParavirtGPUMetalIOGPUFamily instead implements -endEncoding on the
// shared superclass (PGSerializerCommandEncoder / PGSerializerParallelRenderCommandEncoder),
// leaving its concrete leaf classes without a direct entry.
//
// Third-party SDKs that swizzle -endEncoding via class_addMethod + class_replaceMethod
// with a mismatched swizzleClass (notably UnionOpenPlatform's NSObject(MTLSwizzle),
// which passes [commandBuffer class] instead of [NSObject class]) accidentally work
// on AGX because class_addMethod returns NO and method_exchangeImplementations
// mutates NSObject's swizzled method. On the paravirtual GPU class_addMethod returns
// YES, installing the original IMP on AppleParavirtCommandBuffer instead of NSObject,
// so NSObject's swizzled_endEncoding tail-calls itself in an infinite 100% CPU loop.
//
// Mirror AGX's layout by giving each paravirtual leaf encoder class a direct
// -endEncoding method that forwards to super. dyld4 fires add-image callbacks
// before libobjc maps the new image's classes, so we hook -[_MTLDevice init]
// (which runs when Metal instantiates AppleParavirtDevice right after dlopen
// maps AppleParavirtGPUMetalIOGPUFamily, before MTLCreateSystemDefaultDevice
// returns) and keep an add-image callback only to catch a lazily loaded Metal.

typedef void (*VPParavirtSuperSend)(struct objc_super *, SEL);
typedef id (*VPMTLDeviceInitIMP)(id, SEL);

typedef struct {
    const char *className;
    IMP forwardIMP;
    _Atomic(Class) *superSlot;
    bool handled;
} VPParavirtEncoderTarget;

static os_unfair_lock vpParavirtEncoderLock = OS_UNFAIR_LOCK_INIT;
static atomic_bool vpParavirtEncodersDone;
static atomic_bool vpMTLDeviceHookInstalled;
static atomic_bool vpParavirtEncoderRegistered;

static Class (*vpObjcGetClass)(const char *);
static SEL (*vpSelRegisterName)(const char *);
static Class (*vpClassGetSuperclass)(Class);
static Method (*vpClassGetInstanceMethod)(Class, SEL);
static BOOL (*vpClassAddMethod)(Class, SEL, IMP, const char *);
static IMP (*vpMethodGetImplementation)(Method);
static IMP (*vpMethodSetImplementation)(Method, IMP);
static const char *(*vpMethodGetTypeEncoding)(Method);
static VPParavirtSuperSend vpParavirtSuperSend;
static SEL vpEndEncodingSelector;
static SEL vpInitSelector;

static _Atomic(VPMTLDeviceInitIMP) vpOriginalMTLDeviceInit;
static _Atomic(Class) vpBlitEncoderSuper;
static _Atomic(Class) vpRenderEncoderSuper;
static _Atomic(Class) vpParallelRenderEncoderSuper;

static void vpForwardEndEncodingToSuper(id self, _Atomic(Class) *superSlot) {
    Class superClass = atomic_load_explicit(superSlot, memory_order_acquire);
    if (!superClass || !vpParavirtSuperSend || !vpEndEncodingSelector) return;
    struct objc_super target = { self, superClass };
    vpParavirtSuperSend(&target, vpEndEncodingSelector);
}

static void vpBlitEndEncoding(id self, SEL command) {
    (void)command;
    vpForwardEndEncodingToSuper(self, &vpBlitEncoderSuper);
}

static void vpRenderEndEncoding(id self, SEL command) {
    (void)command;
    vpForwardEndEncodingToSuper(self, &vpRenderEncoderSuper);
}

static void vpParallelRenderEndEncoding(id self, SEL command) {
    (void)command;
    vpForwardEndEncodingToSuper(self, &vpParallelRenderEncoderSuper);
}

static VPParavirtEncoderTarget vpParavirtEncoderTargets[] = {
    { "AppleParavirtBlitCommandEncoder", (IMP)vpBlitEndEncoding, &vpBlitEncoderSuper, false },
    { "AppleParavirtRenderCommandEncoder", (IMP)vpRenderEndEncoding, &vpRenderEncoderSuper, false },
    { "AppleParavirtParallelRenderCommandEncoder", (IMP)vpParallelRenderEndEncoding, &vpParallelRenderEncoderSuper, false },
};

static bool vpResolveParavirtEncoderObjC(void) {
    if (vpEndEncodingSelector && vpInitSelector) return true;
    Class (*getClass)(const char *) = dlsym(RTLD_DEFAULT, "objc_getClass");
    SEL (*registerSel)(const char *) = dlsym(RTLD_DEFAULT, "sel_registerName");
    Class (*getSuperclass)(Class) = dlsym(RTLD_DEFAULT, "class_getSuperclass");
    Method (*getInstanceMethod)(Class, SEL) = dlsym(RTLD_DEFAULT, "class_getInstanceMethod");
    BOOL (*addMethod)(Class, SEL, IMP, const char *) = dlsym(RTLD_DEFAULT, "class_addMethod");
    IMP (*getImplementation)(Method) = dlsym(RTLD_DEFAULT, "method_getImplementation");
    IMP (*setImplementation)(Method, IMP) = dlsym(RTLD_DEFAULT, "method_setImplementation");
    const char *(*getTypeEncoding)(Method) = dlsym(RTLD_DEFAULT, "method_getTypeEncoding");
    VPParavirtSuperSend sendSuper = (VPParavirtSuperSend)dlsym(RTLD_DEFAULT, "objc_msgSendSuper");
    if (!getClass || !registerSel || !getSuperclass || !getInstanceMethod ||
        !addMethod || !getImplementation || !setImplementation || !getTypeEncoding || !sendSuper) {
        return false;
    }
    vpObjcGetClass = getClass;
    vpSelRegisterName = registerSel;
    vpClassGetSuperclass = getSuperclass;
    vpClassGetInstanceMethod = getInstanceMethod;
    vpClassAddMethod = addMethod;
    vpMethodGetImplementation = getImplementation;
    vpMethodSetImplementation = setImplementation;
    vpMethodGetTypeEncoding = getTypeEncoding;
    vpParavirtSuperSend = sendSuper;
    vpEndEncodingSelector = vpSelRegisterName("endEncoding");
    vpInitSelector = vpSelRegisterName("init");
    return vpEndEncodingSelector != NULL && vpInitSelector != NULL;
}

static bool vpEnsureDirectEndEncodingLocked(VPParavirtEncoderTarget *target) {
    if (target->handled) return true;
    Class cls = vpObjcGetClass(target->className);
    if (!cls) return false;
    Class superClass = vpClassGetSuperclass(cls);
    Method inherited = vpClassGetInstanceMethod(cls, vpEndEncodingSelector);
    if (!superClass || !inherited) {
        target->handled = true;
        return true;
    }
    const char *types = vpMethodGetTypeEncoding(inherited);
    atomic_store_explicit(target->superSlot, superClass, memory_order_release);
    // No-op if the leaf class already declares -endEncoding directly.
    (void)vpClassAddMethod(cls, vpEndEncodingSelector, target->forwardIMP, types ? types : "v16@0:8");
    target->handled = true;
    return true;
}

static void vpEnsureAllParavirtEncoders(void) {
    if (atomic_load_explicit(&vpParavirtEncodersDone, memory_order_acquire)) return;
    os_unfair_lock_lock(&vpParavirtEncoderLock);
    bool allHandled = true;
    size_t count = sizeof(vpParavirtEncoderTargets) / sizeof(vpParavirtEncoderTargets[0]);
    for (size_t index = 0; index < count; index++) {
        if (!vpEnsureDirectEndEncodingLocked(&vpParavirtEncoderTargets[index])) {
            allHandled = false;
        }
    }
    if (allHandled) {
        atomic_store_explicit(&vpParavirtEncodersDone, true, memory_order_release);
    }
    os_unfair_lock_unlock(&vpParavirtEncoderLock);
}

static id vpMTLDeviceInit(id self, SEL command) {
    vpEnsureAllParavirtEncoders();
    VPMTLDeviceInitIMP original = atomic_load_explicit(&vpOriginalMTLDeviceInit, memory_order_acquire);
    return original ? original(self, command) : self;
}

static void vpInstallMTLDeviceHook(void) {
    if (atomic_load_explicit(&vpMTLDeviceHookInstalled, memory_order_acquire)) return;
    Class deviceClass = vpObjcGetClass("_MTLDevice");
    if (!deviceClass) return;

    os_unfair_lock_lock(&vpParavirtEncoderLock);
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
    os_unfair_lock_unlock(&vpParavirtEncoderLock);
}

static void vpParavirtEncoderImageAdded(const struct mach_header *header, intptr_t slide) {
    (void)header;
    (void)slide;
    if (atomic_load_explicit(&vpParavirtEncodersDone, memory_order_acquire)) return;
    vpEnsureAllParavirtEncoders();
    if (!atomic_load_explicit(&vpParavirtEncodersDone, memory_order_acquire)) {
        vpInstallMTLDeviceHook();
    }
}

void vpInstallParavirtEncoderEndEncoding(void) {
    if (getpid() == 1) return;
    if (!vpResolveParavirtEncoderObjC()) return;
    vpEnsureAllParavirtEncoders();
    if (atomic_load_explicit(&vpParavirtEncodersDone, memory_order_acquire)) return;
    vpInstallMTLDeviceHook();
    if (!atomic_load_explicit(&vpMTLDeviceHookInstalled, memory_order_acquire) &&
        !atomic_exchange_explicit(&vpParavirtEncoderRegistered, true, memory_order_acq_rel)) {
        _dyld_register_func_for_add_image(vpParavirtEncoderImageAdded);
    }
}
