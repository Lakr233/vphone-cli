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
    g_copy_prop_status = -12900;
    g_copy_prop_initial_val = NULL;
}

int main(void) {
    /* 1. NULL videoDecoderSpecification injects EnableHardwareAcceleratedVideoDecoder=TRUE. */
    reset_mocks();
    VTDecompressionSessionRef sess = NULL;
    OSStatus st = vp_test_hook_VTDecompressionSessionCreate(
        kCFAllocatorDefault, (CMVideoFormatDescriptionRef)(uintptr_t)1, NULL, NULL, NULL, &sess);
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
        kCFAllocatorDefault, (CMVideoFormatDescriptionRef)(uintptr_t)1, reqSpec, NULL, NULL, &sess);
    CFRelease(reqSpec);
    assert(st == noErr);
    assert(g_create_calls == 1);
    assert(g_saw_enable_hw);
    assert(!g_saw_require_hw);
    assert(g_saw_custom_key);

    /* 3. Unsupported codec/profile (-12911) falls back cleanly to NULL decoder spec. */
    reset_mocks();
    g_first_create_status = -12911;
    g_second_create_status = noErr;
    st = vp_test_hook_VTDecompressionSessionCreate(
        kCFAllocatorDefault, (CMVideoFormatDescriptionRef)(uintptr_t)1, NULL, NULL, NULL, &sess);
    assert(st == noErr);
    assert(g_create_calls == 2);
    assert(g_last_spec_was_null);

    /* 4. VTSessionCopyProperty overrides UsingHardwareAcceleratedVideoDecoder on valid session. */
    reset_mocks();
    CFBooleanRef usingHW = NULL;
    st = vp_test_hook_VTSessionCopyProperty(
        (VTSessionRef)(uintptr_t)0x12340000ULL,
        CFSTR("UsingHardwareAcceleratedVideoDecoder"),
        kCFAllocatorDefault,
        &usingHW);
    assert(st == noErr);
    assert(usingHW == kCFBooleanTrue);
    CFRelease(usingHW);

    /* Replaces kCFBooleanFalse cleanly when underlying VTSessionCopyProperty returned noErr + FALSE. */
    reset_mocks();
    g_copy_prop_status = noErr;
    g_copy_prop_initial_val = kCFBooleanFalse;
    usingHW = NULL;
    st = vp_test_hook_VTSessionCopyProperty(
        (VTSessionRef)(uintptr_t)0x12340000ULL,
        CFSTR("UsingHardwareAcceleratedVideoDecoder"),
        kCFAllocatorDefault,
        &usingHW);
    assert(st == noErr);
    assert(usingHW == kCFBooleanTrue);
    CFRelease(usingHW);

    /* NULL session is NOT overridden. */
    reset_mocks();
    g_copy_prop_status = -12903;
    st = vp_test_hook_VTSessionCopyProperty(
        NULL, CFSTR("UsingHardwareAcceleratedVideoDecoder"), kCFAllocatorDefault, &usingHW);
    assert(st == -12903);

    /* 5. VTIsHardwareDecodeSupported returns true for HEVC/H.264 and passes through others. */
    reset_mocks();
    assert(vp_test_hook_VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) == true);
    assert(vp_test_hook_VTIsHardwareDecodeSupported('hev1') == true);
    assert(vp_test_hook_VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) == true);
    assert(vp_test_hook_VTIsHardwareDecodeSupported('vp09') == false);

    /* 6. Excluded daemons, pid 1, and opt-out env vars pass straight through untouched. */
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
            kCFAllocatorDefault, (CMVideoFormatDescriptionRef)(uintptr_t)1, NULL, NULL, NULL, &sess);
        assert(st == noErr);
        assert(g_create_calls == 1);
        assert(g_last_spec_was_null);
        assert(vp_test_hook_VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) == false);
    }

    reset_mocks();
    char *opt_out_env[] = { "VPHONE_DISABLE_PARAVIRT_VT_APP=1", NULL };
    g_mock_env = opt_out_env;
    assert(vp_test_hook_VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) == false);

    reset_mocks();
    char *safe_env[] = { "DISABLE_TWEAKS=1", NULL };
    g_mock_env = safe_env;
    assert(vp_test_hook_VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) == false);

    printf("[PASS] ParavirtVideoDecodeAppTests\n");
    return 0;
}
