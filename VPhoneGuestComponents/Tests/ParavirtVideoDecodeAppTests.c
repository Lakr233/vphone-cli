#include <CoreFoundation/CoreFoundation.h>
#include <CoreMedia/CoreMedia.h>
#include <VideoToolbox/VideoToolbox.h>
#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

extern OSStatus vp_test_hook_VTDecompressionSessionCreate(
    CFAllocatorRef allocator,
    CMVideoFormatDescriptionRef videoFormatDescription,
    CFDictionaryRef videoDecoderSpecification,
    CFDictionaryRef destinationImageBufferAttributes,
    const VTDecompressionOutputCallbackRecord *outputCallback,
    VTDecompressionSessionRef *decompressionSessionOut);
extern void vp_test_hook_VTDecompressionSessionInvalidate(VTDecompressionSessionRef session);
extern OSStatus vp_test_hook_VTSessionCopyProperty(
    VTSessionRef session,
    CFStringRef propertyKey,
    CFAllocatorRef allocator,
    void *propertyValueOut);
extern Boolean vp_test_hook_VTIsHardwareDecodeSupported(CMVideoCodecType codecType);

static const char *g_mock_path = "/private/var/containers/Bundle/Application/UUID/Player.app/Player";
static char *g_default_env[] = { "HOME=/var/mobile", NULL };
static char *const *g_mock_env = g_default_env;
static pid_t g_mock_pid = 4242;

static int g_create_calls = 0;
static OSStatus g_first_create_status = noErr;
static OSStatus g_second_create_status = noErr;
static bool g_saw_enable_hw = false;
static bool g_saw_require_hw = false;
static bool g_saw_custom_key = false;
static bool g_last_spec_was_null = false;
static CFDictionaryRef g_last_spec = NULL;
static int g_invalidate_calls = 0;

static OSStatus g_copy_prop_status = -12900;
static CFTypeRef g_copy_prop_initial_val = NULL;

const char *vp_test_process_path(void) { return g_mock_path; }
char *const *vp_test_process_environ(void) { return g_mock_env; }
pid_t vp_test_getpid(void) { return g_mock_pid; }

OSStatus vp_test_orig_VTDecompressionSessionCreate(
    CFAllocatorRef allocator,
    CMVideoFormatDescriptionRef videoFormatDescription,
    CFDictionaryRef videoDecoderSpecification,
    CFDictionaryRef destinationImageBufferAttributes,
    const VTDecompressionOutputCallbackRecord *outputCallback,
    VTDecompressionSessionRef *decompressionSessionOut)
{
    (void)allocator;
    (void)videoFormatDescription;
    (void)destinationImageBufferAttributes;
    (void)outputCallback;
    g_create_calls++;
    g_last_spec_was_null = (videoDecoderSpecification == NULL);
    g_last_spec = videoDecoderSpecification;
    g_saw_enable_hw = false;
    g_saw_require_hw = false;
    g_saw_custom_key = false;
    if (videoDecoderSpecification) {
        CFBooleanRef en = CFDictionaryGetValue(
            videoDecoderSpecification, CFSTR("EnableHardwareAcceleratedVideoDecoder"));
        g_saw_enable_hw = (en == kCFBooleanTrue);
        g_saw_require_hw = CFDictionaryContainsKey(
            videoDecoderSpecification, CFSTR("RequireHardwareAcceleratedVideoDecoder"));
        g_saw_custom_key = CFDictionaryContainsKey(
            videoDecoderSpecification, CFSTR("CustomDecoderHint"));
    }
    OSStatus st = (g_create_calls == 1) ? g_first_create_status : g_second_create_status;
    if (st == noErr && decompressionSessionOut) {
        *decompressionSessionOut = (VTDecompressionSessionRef)(uintptr_t)0x12340000ULL;
    }
    return st;
}

void vp_test_orig_VTDecompressionSessionInvalidate(VTDecompressionSessionRef session) {
    (void)session;
    g_invalidate_calls++;
}

OSStatus vp_test_orig_VTSessionCopyProperty(
    VTSessionRef session,
    CFStringRef propertyKey,
    CFAllocatorRef allocator,
    void *propertyValueOut)
{
    (void)session;
    (void)propertyKey;
    (void)allocator;
    if (g_copy_prop_status == noErr && propertyValueOut && g_copy_prop_initial_val) {
        *(CFTypeRef *)propertyValueOut = CFRetain(g_copy_prop_initial_val);
    }
    return g_copy_prop_status;
}

Boolean vp_test_orig_VTIsHardwareDecodeSupported(CMVideoCodecType codecType) {
    (void)codecType;
    return false;
}

static void reset_mocks(void) {
    g_mock_path = "/private/var/containers/Bundle/Application/UUID/Player.app/Player";
    g_mock_env = g_default_env;
    g_mock_pid = 4242;
    g_create_calls = 0;
    g_first_create_status = noErr;
    g_second_create_status = noErr;
    g_saw_enable_hw = false;
    g_saw_require_hw = false;
    g_saw_custom_key = false;
    g_last_spec_was_null = false;
    g_last_spec = NULL;
    g_invalidate_calls = 0;
    g_copy_prop_status = -12900;
    g_copy_prop_initial_val = NULL;
}

static CMVideoFormatDescriptionRef make_format(CMVideoCodecType codec) {
    CMVideoFormatDescriptionRef format = NULL;
    OSStatus st = CMVideoFormatDescriptionCreate(kCFAllocatorDefault, codec, 1920, 1080, NULL, &format);
    assert(st == noErr && format);
    return format;
}

/* What the hook answers for UsingHardwareAcceleratedVideoDecoder: true, false, or
   the failure VideoToolbox itself returned. */
static OSStatus using_hardware(VTDecompressionSessionRef session, bool *value) {
    CFBooleanRef answer = NULL;
    OSStatus st = vp_test_hook_VTSessionCopyProperty(
        session, CFSTR("UsingHardwareAcceleratedVideoDecoder"), kCFAllocatorDefault, &answer);
    if (st == noErr) {
        assert(answer);
        *value = CFBooleanGetValue(answer);
        CFRelease(answer);
    }
    return st;
}

int main(void) {
    CMVideoFormatDescriptionRef hevc = make_format(kCMVideoCodecType_HEVC);
    CMVideoFormatDescriptionRef vp9 = make_format(kCMVideoCodecType_VP9);
    bool hardware = false;
    /* 1. NULL videoDecoderSpecification injects EnableHardwareAcceleratedVideoDecoder=TRUE. */
    reset_mocks();
    VTDecompressionSessionRef sess = NULL;
    OSStatus st = vp_test_hook_VTDecompressionSessionCreate(
        kCFAllocatorDefault, hevc, NULL, NULL, NULL, &sess);
    assert(st == noErr);
    assert(g_create_calls == 1);
    assert(!g_last_spec_was_null);
    assert(g_saw_enable_hw);
    assert(!g_saw_require_hw);
    assert(sess != NULL);

    /* 2. RequireHardwareAcceleratedVideoDecoder is stripped while custom keys are preserved. */
    reset_mocks();
    CFMutableDictionaryRef reqSpec = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(reqSpec, CFSTR("RequireHardwareAcceleratedVideoDecoder"), kCFBooleanTrue);
    CFDictionarySetValue(reqSpec, CFSTR("CustomDecoderHint"), kCFBooleanTrue);
    st = vp_test_hook_VTDecompressionSessionCreate(
        kCFAllocatorDefault, hevc, reqSpec, NULL, NULL, &sess);
    CFRelease(reqSpec);
    assert(st == noErr);
    assert(g_create_calls == 1);
    assert(g_saw_enable_hw);
    assert(!g_saw_require_hw);
    assert(g_saw_custom_key);

    /* 3. A failed attempt is retried with exactly what the caller passed. */
    reset_mocks();
    g_first_create_status = -12911;
    st = vp_test_hook_VTDecompressionSessionCreate(
        kCFAllocatorDefault, hevc, NULL, NULL, NULL, &sess);
    assert(st == noErr);
    assert(g_create_calls == 2);
    assert(g_last_spec_was_null);

    CFMutableDictionaryRef hintSpec = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(hintSpec, CFSTR("CustomDecoderHint"), kCFBooleanTrue);
    reset_mocks();
    g_first_create_status = -12911;
    st = vp_test_hook_VTDecompressionSessionCreate(
        kCFAllocatorDefault, hevc, hintSpec, NULL, NULL, &sess);
    assert(st == noErr);
    assert(g_create_calls == 2);
    assert(g_last_spec == hintSpec);
    CFRelease(hintSpec);

    /* Both attempts failing reports the second failure. */
    reset_mocks();
    g_first_create_status = -12911;
    g_second_create_status = -12902;
    st = vp_test_hook_VTDecompressionSessionCreate(
        kCFAllocatorDefault, hevc, NULL, NULL, NULL, &sess);
    assert(st == -12902);

    /* A caller that turned hardware decode off keeps its specification. */
    CFMutableDictionaryRef offSpec = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(offSpec, CFSTR("EnableHardwareAcceleratedVideoDecoder"), kCFBooleanFalse);
    reset_mocks();
    st = vp_test_hook_VTDecompressionSessionCreate(
        kCFAllocatorDefault, hevc, offSpec, NULL, NULL, &sess);
    assert(st == noErr);
    assert(g_create_calls == 1);
    assert(g_last_spec == offSpec);
    assert(using_hardware(sess, &hardware) == -12900);
    CFRelease(offSpec);

    /* So does a codec the host is not asked to decode, and a missing format. */
    reset_mocks();
    st = vp_test_hook_VTDecompressionSessionCreate(
        kCFAllocatorDefault, vp9, NULL, NULL, NULL, &sess);
    assert(st == noErr);
    assert(g_create_calls == 1);
    assert(g_last_spec_was_null);
    assert(using_hardware(sess, &hardware) == -12900);

    reset_mocks();
    g_first_create_status = -12902;
    st = vp_test_hook_VTDecompressionSessionCreate(
        kCFAllocatorDefault, NULL, NULL, NULL, NULL, &sess);
    assert(st == -12902);
    assert(g_create_calls == 1);

    /* 4. UsingHardwareAcceleratedVideoDecoder is TRUE for a paravirtual session,
       whether VideoToolbox fails the query or answers FALSE. */
    reset_mocks();
    st = vp_test_hook_VTDecompressionSessionCreate(
        kCFAllocatorDefault, hevc, NULL, NULL, NULL, &sess);
    assert(st == noErr);
    assert(using_hardware(sess, &hardware) == noErr && hardware);
    g_copy_prop_status = noErr;
    g_copy_prop_initial_val = kCFBooleanFalse;
    assert(using_hardware(sess, &hardware) == noErr && hardware);

    /* Other properties, a NULL key and a NULL session keep VideoToolbox's answer. */
    reset_mocks();
    CFTypeRef other = NULL;
    assert(vp_test_hook_VTSessionCopyProperty(
        sess, CFSTR("PixelBufferPool"), kCFAllocatorDefault, &other) == -12900);
    assert(vp_test_hook_VTSessionCopyProperty(sess, NULL, kCFAllocatorDefault, &other) == -12900);
    g_copy_prop_status = -12903;
    assert(using_hardware(NULL, &hardware) == -12903);

    /* The software fallback reuses the address and must not inherit the answer. */
    reset_mocks();
    g_first_create_status = -12911;
    st = vp_test_hook_VTDecompressionSessionCreate(
        kCFAllocatorDefault, hevc, NULL, NULL, NULL, &sess);
    assert(st == noErr);
    assert(using_hardware(sess, &hardware) == -12900);
    g_copy_prop_status = noErr;
    g_copy_prop_initial_val = kCFBooleanFalse;
    assert(using_hardware(sess, &hardware) == noErr && !hardware);

    /* Invalidating a session forgets it and still reaches VideoToolbox. */
    reset_mocks();
    st = vp_test_hook_VTDecompressionSessionCreate(
        kCFAllocatorDefault, hevc, NULL, NULL, NULL, &sess);
    assert(st == noErr);
    assert(using_hardware(sess, &hardware) == noErr && hardware);
    vp_test_hook_VTDecompressionSessionInvalidate(sess);
    assert(g_invalidate_calls == 1);
    assert(using_hardware(sess, &hardware) == -12900);

    /* 5. VTIsHardwareDecodeSupported returns true for HEVC/H.264 and passes through others. */
    reset_mocks();
    assert(vp_test_hook_VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) == true);
    assert(vp_test_hook_VTIsHardwareDecodeSupported('hev1') == true);
    assert(vp_test_hook_VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) == true);
    assert(vp_test_hook_VTIsHardwareDecodeSupported('vp09') == false);

    /* 6. Excluded daemons, pid 1, and safe mode pass straight through untouched. */
    const char *excluded[] = {
        "/usr/libexec/videocodecd",
        "/System/Library/CoreServices/SpringBoard.app/SpringBoard",
        "/usr/libexec/backboardd",
        "/usr/sbin/mediaserverd",
        "/usr/libexec/xpcproxy",
        "/usr/bin/vphoned",
    };
    for (size_t i = 0; i < sizeof(excluded) / sizeof(excluded[0]); i++) {
        reset_mocks();
        g_mock_path = excluded[i];
        st = vp_test_hook_VTDecompressionSessionCreate(
            kCFAllocatorDefault, hevc, NULL, NULL, NULL, &sess);
        assert(st == noErr);
        assert(g_create_calls == 1);
        assert(g_last_spec_was_null);
        assert(vp_test_hook_VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) == false);
    }

    reset_mocks();
    char *safe_env[] = { "DISABLE_TWEAKS=1", NULL };
    g_mock_env = safe_env;
    assert(vp_test_hook_VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) == false);

    CFRelease(hevc);
    CFRelease(vp9);
    printf("[PASS] ParavirtVideoDecodeAppTests\n");
    return 0;
}
