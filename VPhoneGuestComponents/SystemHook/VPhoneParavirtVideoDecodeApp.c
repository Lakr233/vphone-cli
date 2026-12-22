// VPhoneParavirtVideoDecodeApp.c
// App-side VideoToolbox paravirtual hardware-decode admission for virtualized
// iOS guests (both arm64 and arm64e processes).
//
// On virtualized iOS guests with AppleVirtIOParavirtVideoToolbox (host avp_vt):
// 1. Passing RequireHardwareAcceleratedVideoDecoder to VTDecompressionSessionCreate
//    fails with -12911 (kVTCouldNotFindVideoDecoderErr), while passing NULL
//    defaults to VideoToolbox's in-process software decoder instead of routing
//    to /usr/libexec/videocodecd. Injecting EnableHardwareAcceleratedVideoDecoder=TRUE
//    (and stripping RequireHardwareAcceleratedVideoDecoder) routes H.264/HEVC
//    sessions to videocodecd. When that fails, the caller's own specification is
//    tried unchanged. Other codecs, and callers that turned hardware decode off,
//    are never touched.
// 2. VTSessionCopyProperty(UsingHardwareAcceleratedVideoDecoder) returns -12900
//    or kCFBooleanFalse on paravirtual sessions, causing media frameworks that
//    verify hardware acceleration after session creation to tear down the
//    session and fall back to CPU decode. Only sessions opened by step 1 answer
//    TRUE; every other session keeps VideoToolbox's own answer.
// 3. VTIsHardwareDecodeSupported returns false for H.264/HEVC without physical
//    AVE hardware unless overridden for 'avc1' / 'hvc1' / 'hev1'.

#include <CoreFoundation/CoreFoundation.h>
#include <VideoToolbox/VideoToolbox.h>
#include <crt_externs.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifndef VP_PARAVIRT_VT_APP_TEST
struct vp_vt_interpose_tuple {
    const void *replacement;
    const void *replacee;
};
#define VP_VT_INTERPOSE(_replacement, _replacee)                                           \
    __attribute__((used)) static const struct vp_vt_interpose_tuple _vp_vt_##_replacee     \
        __attribute__((section("__DATA,__interpose"))) = {                                 \
            (const void *)(uintptr_t)&_replacement,                                        \
            (const void *)(uintptr_t)&_replacee,                                           \
        };
#else
#define VP_VT_INTERPOSE(_replacement, _replacee)
extern OSStatus vp_test_orig_VTDecompressionSessionCreate(
    CFAllocatorRef allocator,
    CMVideoFormatDescriptionRef videoFormatDescription,
    CFDictionaryRef videoDecoderSpecification,
    CFDictionaryRef destinationImageBufferAttributes,
    const VTDecompressionOutputCallbackRecord *outputCallback,
    VTDecompressionSessionRef *decompressionSessionOut);
extern void vp_test_orig_VTDecompressionSessionInvalidate(VTDecompressionSessionRef session);
extern OSStatus vp_test_orig_VTSessionCopyProperty(
    VTSessionRef session,
    CFStringRef propertyKey,
    CFAllocatorRef allocator,
    void *propertyValueOut);
extern Boolean vp_test_orig_VTIsHardwareDecodeSupported(CMVideoCodecType codecType);
extern const char *vp_test_process_path(void);
extern char *const *vp_test_process_environ(void);
extern pid_t vp_test_getpid(void);
#define VTDecompressionSessionCreate vp_test_orig_VTDecompressionSessionCreate
#define VTDecompressionSessionInvalidate vp_test_orig_VTDecompressionSessionInvalidate
#define VTSessionCopyProperty vp_test_orig_VTSessionCopyProperty
#define VTIsHardwareDecodeSupported vp_test_orig_VTIsHardwareDecodeSupported
#endif

static atomic_int g_vp_vthw_active = -1;

static bool vpParavirtVTPathHasSuffix(const char *path, const char *suffix) {
    size_t length = path ? strlen(path) : 0;
    size_t want = strlen(suffix);
    return length >= want && strcmp(path + length - want, suffix) == 0;
}

static bool vpParavirtVTEnvIsOne(char *const *envp, const char *name) {
    if (!envp || !name) return false;
    size_t nameLen = strlen(name);
    for (size_t i = 0; envp[i] != NULL; i++) {
        if (strncmp(envp[i], name, nameLen) == 0 &&
            envp[i][nameLen] == '=' &&
            strcmp(envp[i] + nameLen + 1, "1") == 0) {
            return true;
        }
    }
    return false;
}

static bool vpParavirtVTIsExcludedProcess(const char *path) {
    if (!path || !*path) return true;
    const char *name = strrchr(path, '/');
    name = name ? name + 1 : path;
    if (strcmp(name, "xpcproxy") == 0 ||
        strcmp(name, "vphoned") == 0 ||
        strcmp(name, "logd") == 0 ||
        strcmp(name, "notifyd") == 0 ||
        strcmp(name, "usermanagerd") == 0) {
        return true;
    }
    if (vpParavirtVTPathHasSuffix(path, "/usr/libexec/videocodecd") ||
        vpParavirtVTPathHasSuffix(path, "/SpringBoard.app/SpringBoard") ||
        vpParavirtVTPathHasSuffix(path, "/usr/libexec/backboardd") ||
        vpParavirtVTPathHasSuffix(path, "/usr/sbin/mediaserverd")) {
        return true;
    }
    return false;
}

static bool vpParavirtVTEvaluateProcess(const char *path, char *const *envp, pid_t pid) {
    if (pid == 1) return false;
    if (vpParavirtVTEnvIsOne(envp, "DISABLE_TWEAKS") ||
        vpParavirtVTEnvIsOne(envp, "_SafeMode") ||
        vpParavirtVTEnvIsOne(envp, "_MSSafeMode")) {
        return false;
    }
    return !vpParavirtVTIsExcludedProcess(path);
}

static bool vpParavirtVTIsActive(void) {
#ifdef VP_PARAVIRT_VT_APP_TEST
    (void)g_vp_vthw_active;
    return vpParavirtVTEvaluateProcess(
        vp_test_process_path(), vp_test_process_environ(), vp_test_getpid());
#else
    int cached = atomic_load_explicit(&g_vp_vthw_active, memory_order_relaxed);
    if (cached >= 0) return cached != 0;

    const char *path = NULL;
    char ***argvp = _NSGetArgv();
    if (argvp && *argvp && (*argvp)[0]) path = (*argvp)[0];
    char ***envpp = _NSGetEnviron();
    char *const *envp = envpp ? *envpp : NULL;

    bool active = vpParavirtVTEvaluateProcess(path, envp, getpid());
    atomic_store_explicit(&g_vp_vthw_active, active ? 1 : 0, memory_order_relaxed);
    return active;
#endif
}

// The codecs videocodecd hands to the host.
static bool vpParavirtVTDecodesCodec(CMVideoCodecType codecType) {
    return codecType == kCMVideoCodecType_HEVC ||
           codecType == 'hev1' ||
           codecType == kCMVideoCodecType_H264;
}

// Sessions opened through videocodecd, by address and unretained. An address is
// noted again at every create, so one left by a session that was released
// without being invalidated cannot answer for the next session to get it.
static os_unfair_lock g_vp_vt_sessions_lock = OS_UNFAIR_LOCK_INIT;
static CFMutableSetRef g_vp_vt_sessions;

static void vpParavirtVTNoteSession(VTSessionRef session, bool paravirtual) {
    if (!session) return;
    os_unfair_lock_lock(&g_vp_vt_sessions_lock);
    if (paravirtual) {
        if (!g_vp_vt_sessions) {
            g_vp_vt_sessions = CFSetCreateMutable(kCFAllocatorDefault, 0, NULL);
        }
        if (g_vp_vt_sessions) CFSetSetValue(g_vp_vt_sessions, session);
    } else if (g_vp_vt_sessions) {
        CFSetRemoveValue(g_vp_vt_sessions, session);
    }
    os_unfair_lock_unlock(&g_vp_vt_sessions_lock);
}

static bool vpParavirtVTIsNotedSession(VTSessionRef session) {
    os_unfair_lock_lock(&g_vp_vt_sessions_lock);
    bool noted = g_vp_vt_sessions && CFSetContainsValue(g_vp_vt_sessions, session);
    os_unfair_lock_unlock(&g_vp_vt_sessions_lock);
    return noted;
}

static bool vpParavirtVTCallerRefusesHardware(CFDictionaryRef spec) {
    CFTypeRef enable = spec
        ? CFDictionaryGetValue(spec, CFSTR("EnableHardwareAcceleratedVideoDecoder"))
        : NULL;
    return enable && CFGetTypeID(enable) == CFBooleanGetTypeID() &&
           !CFBooleanGetValue((CFBooleanRef)enable);
}

static CFDictionaryRef vpParavirtVTPatchDecoderSpec(CFDictionaryRef spec) {
    CFStringRef enableKey = CFSTR("EnableHardwareAcceleratedVideoDecoder");
    CFStringRef requireKey = CFSTR("RequireHardwareAcceleratedVideoDecoder");
    if (!spec) {
        CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 1,
            &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        if (dict) CFDictionarySetValue(dict, enableKey, kCFBooleanTrue);
        return dict;
    }
    CFMutableDictionaryRef copy = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, spec);
    if (!copy) return NULL;
    CFDictionaryRemoveValue(copy, requireKey);
    CFDictionarySetValue(copy, enableKey, kCFBooleanTrue);
    return copy;
}

#ifdef VP_PARAVIRT_VT_APP_TEST
OSStatus vp_test_hook_VTDecompressionSessionCreate(
#else
static OSStatus vpParavirtVTDecompressionSessionCreate(
#endif
    CFAllocatorRef allocator,
    CMVideoFormatDescriptionRef videoFormatDescription,
    CFDictionaryRef videoDecoderSpecification,
    CFDictionaryRef destinationImageBufferAttributes,
    const VTDecompressionOutputCallbackRecord *outputCallback,
    VTDecompressionSessionRef *decompressionSessionOut)
{
    if (!vpParavirtVTIsActive()) {
        return VTDecompressionSessionCreate(
            allocator, videoFormatDescription, videoDecoderSpecification,
            destinationImageBufferAttributes, outputCallback, decompressionSessionOut);
    }
    CFDictionaryRef patched = NULL;
    if (videoFormatDescription &&
        vpParavirtVTDecodesCodec(CMFormatDescriptionGetMediaSubType(videoFormatDescription)) &&
        !vpParavirtVTCallerRefusesHardware(videoDecoderSpecification)) {
        patched = vpParavirtVTPatchDecoderSpec(videoDecoderSpecification);
    }
    bool paravirtual = false;
    OSStatus status = noErr;
    if (patched) {
        status = VTDecompressionSessionCreate(
            allocator, videoFormatDescription, patched,
            destinationImageBufferAttributes, outputCallback, decompressionSessionOut);
        CFRelease(patched);
        paravirtual = status == noErr;
    }
    if (!paravirtual) {
        status = VTDecompressionSessionCreate(
            allocator, videoFormatDescription, videoDecoderSpecification,
            destinationImageBufferAttributes, outputCallback, decompressionSessionOut);
    }
    if (status == noErr && decompressionSessionOut) {
        vpParavirtVTNoteSession(*decompressionSessionOut, paravirtual);
    }
    return status;
}
VP_VT_INTERPOSE(vpParavirtVTDecompressionSessionCreate, VTDecompressionSessionCreate)

#ifdef VP_PARAVIRT_VT_APP_TEST
void vp_test_hook_VTDecompressionSessionInvalidate(VTDecompressionSessionRef session)
#else
static void vpParavirtVTDecompressionSessionInvalidate(VTDecompressionSessionRef session)
#endif
{
    vpParavirtVTNoteSession(session, false);
    VTDecompressionSessionInvalidate(session);
}
VP_VT_INTERPOSE(vpParavirtVTDecompressionSessionInvalidate, VTDecompressionSessionInvalidate)

#ifdef VP_PARAVIRT_VT_APP_TEST
OSStatus vp_test_hook_VTSessionCopyProperty(
#else
static OSStatus vpParavirtVTSessionCopyProperty(
#endif
    VTSessionRef session,
    CFStringRef propertyKey,
    CFAllocatorRef allocator,
    void *propertyValueOut)
{
    OSStatus status = VTSessionCopyProperty(session, propertyKey, allocator, propertyValueOut);
    if (!vpParavirtVTIsActive() || !session || !propertyKey) return status;
    if (CFEqual(propertyKey, CFSTR("UsingHardwareAcceleratedVideoDecoder")) &&
        vpParavirtVTIsNotedSession(session)) {
        if (propertyValueOut) {
            if (status == noErr && *(CFTypeRef *)propertyValueOut != NULL) {
                CFRelease(*(CFTypeRef *)propertyValueOut);
            }
            *(CFTypeRef *)propertyValueOut = CFRetain(kCFBooleanTrue);
        }
        return noErr;
    }
    return status;
}
VP_VT_INTERPOSE(vpParavirtVTSessionCopyProperty, VTSessionCopyProperty)

#ifdef VP_PARAVIRT_VT_APP_TEST
Boolean vp_test_hook_VTIsHardwareDecodeSupported(CMVideoCodecType codecType)
#else
static Boolean vpParavirtVTIsHardwareDecodeSupported(CMVideoCodecType codecType)
#endif
{
    Boolean orig = VTIsHardwareDecodeSupported(codecType);
    return vpParavirtVTIsActive() && vpParavirtVTDecodesCodec(codecType) ? true : orig;
}
VP_VT_INTERPOSE(vpParavirtVTIsHardwareDecodeSupported, VTIsHardwareDecodeSupported)
