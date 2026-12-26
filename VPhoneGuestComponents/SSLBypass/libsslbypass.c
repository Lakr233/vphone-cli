// libsslbypass.dylib — systemwide TLS pinning bypass for Burp interception.
//
// Inserted into app processes beside SystemHook (DYLD_INSERT_LIBRARIES), the way
// libbatteryhealthfix and libdevicename are, so its interposes are in place
// before the app binds libboringssl and Security. It disables certificate
// validation only while /var/db/vphone/ssl-bypass.plist has Enabled=true; with
// the marker absent or false every interpose passes its call through unchanged,
// so an always-injected dylib is inert until the Husk Burp panel turns it on and
// resprings. A bypassed app accepts Burp's leaf certificate instead of the one
// it pinned, so its HTTPS traffic decrypts in Burp.
//
// Two layers, because pinning lives at different levels in different apps:
//   - BoringSSL custom-verify: NSURLSession/CFNetwork and most SDKs. The app's
//     verify callback is replaced with one that returns ssl_verify_ok.
//   - Security.framework SecTrust: apps that evaluate a SecTrust themselves.
//
// Calling an interposed symbol by name from inside this image reaches the real
// implementation (dyld does not interpose the image that registers the
// interpose), so the passthrough path is a plain call, as in libbatteryhealthfix.

#include <CoreFoundation/CoreFoundation.h>
#include <fcntl.h>
#include <Security/Security.h>
#include <os/log.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef VP_SSL_BYPASS_MARKER
#define VP_SSL_BYPASS_MARKER "/var/db/vphone/ssl-bypass.plist"
#endif
#define VP_SSL_BYPASS_KEY CFSTR("Enabled")

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"  // SecTrustEvaluate is still called by apps we must catch

static atomic_bool vp_enabled = false;

// --- BoringSSL, declared here (libboringssl.dylib ships no SDK header) ---
typedef struct ssl_st SSL;
typedef struct ssl_ctx_st SSL_CTX;
enum ssl_verify_result_t { ssl_verify_ok = 0, ssl_verify_invalid = 1, ssl_verify_retry = 2 };
typedef enum ssl_verify_result_t (*vp_verify_cb)(SSL *ssl, uint8_t *out_alert);

extern void SSL_set_custom_verify(SSL *ssl, int mode, vp_verify_cb callback);
extern void SSL_CTX_set_custom_verify(SSL_CTX *ctx, int mode, vp_verify_cb callback);

#define VP_SSL_VERIFY_NONE 0

static enum ssl_verify_result_t vp_always_ok(SSL *ssl, uint8_t *out_alert) {
    (void)ssl;
    (void)out_alert;
    return ssl_verify_ok;
}

static void vp_SSL_set_custom_verify(SSL *ssl, int mode, vp_verify_cb callback) {
    if (!atomic_load(&vp_enabled))
        return SSL_set_custom_verify(ssl, mode, callback);
    SSL_set_custom_verify(ssl, VP_SSL_VERIFY_NONE, vp_always_ok);
}

static void vp_SSL_CTX_set_custom_verify(SSL_CTX *ctx, int mode, vp_verify_cb callback) {
    if (!atomic_load(&vp_enabled))
        return SSL_CTX_set_custom_verify(ctx, mode, callback);
    SSL_CTX_set_custom_verify(ctx, VP_SSL_VERIFY_NONE, vp_always_ok);
}

// --- Security.framework SecTrust ---
static Boolean vp_SecTrustEvaluateWithError(SecTrustRef trust, CFErrorRef *error) {
    if (!atomic_load(&vp_enabled))
        return SecTrustEvaluateWithError(trust, error);
    if (error)
        *error = NULL;
    return true;
}

static OSStatus vp_SecTrustEvaluate(SecTrustRef trust, SecTrustResultType *result) {
    if (!atomic_load(&vp_enabled))
        return SecTrustEvaluate(trust, result);
    if (result)
        *result = kSecTrustResultProceed;
    return errSecSuccess;
}

int vphone_sslbypass_version(void) { return 1; }

// Read Enabled from the marker; absent/unreadable/invalid means off.
static bool vp_marker_enabled(void) {
    struct stat info;
    if (stat(VP_SSL_BYPASS_MARKER, &info) != 0 || info.st_size <= 0 || info.st_size > 64 * 1024)
        return false;
    int fd = open(VP_SSL_BYPASS_MARKER, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return false;
    UInt8 *bytes = malloc((size_t)info.st_size);
    if (!bytes) {
        close(fd);
        return false;
    }
    ssize_t count = pread(fd, bytes, (size_t)info.st_size, 0);
    close(fd);
    if (count != info.st_size) {
        free(bytes);
        return false;
    }
    bool enabled = false;
    CFDataRef data = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, bytes, info.st_size, kCFAllocatorNull);
    CFPropertyListRef plist = data ?
        CFPropertyListCreateWithData(kCFAllocatorDefault, data, kCFPropertyListImmutable, NULL, NULL) : NULL;
    if (data)
        CFRelease(data);
    if (plist) {
        if (CFGetTypeID(plist) == CFDictionaryGetTypeID()) {
            CFTypeRef value = CFDictionaryGetValue((CFDictionaryRef)plist, VP_SSL_BYPASS_KEY);
            enabled = value && CFGetTypeID(value) == CFBooleanGetTypeID() && CFBooleanGetValue(value);
        }
        CFRelease(plist);
    }
    free(bytes);
    return enabled;
}

__attribute__((constructor)) static void vp_sslbypass_init(void) {
    bool enabled = vp_marker_enabled();
    atomic_store(&vp_enabled, enabled);
    os_log(OS_LOG_DEFAULT, "[vphone-sslbypass] loaded, bypass %{public}s",
           enabled ? "ON" : "off");
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    const void *replacement;
    const void *replacee;
} vp_interpose[] = {
    {(const void *)vp_SSL_set_custom_verify, (const void *)SSL_set_custom_verify},
    {(const void *)vp_SSL_CTX_set_custom_verify, (const void *)SSL_CTX_set_custom_verify},
    {(const void *)vp_SecTrustEvaluateWithError, (const void *)SecTrustEvaluateWithError},
    {(const void *)vp_SecTrustEvaluate, (const void *)SecTrustEvaluate},
};

#pragma clang diagnostic pop
