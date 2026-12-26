// Host checks for the marker and the replacement decisions in libsslbypass.
// No TLS connection or device state is used.
#ifndef VP_SSL_BYPASS_MARKER
#define VP_SSL_BYPASS_MARKER "/tmp/vphone-ssl-bypass-tests.plist"
#endif

#include "../SSLBypass/libsslbypass.c"

#include <assert.h>
#include <stdio.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static SSL *seen_ssl;
static SSL_CTX *seen_ctx;
static int seen_mode;
static vp_verify_cb seen_verify_callback;

void SSL_set_custom_verify(SSL *ssl, int mode, vp_verify_cb callback) {
    seen_ssl = ssl;
    seen_mode = mode;
    seen_verify_callback = callback;
}

void SSL_CTX_set_custom_verify(SSL_CTX *ctx, int mode, vp_verify_cb callback) {
    seen_ctx = ctx;
    seen_mode = mode;
    seen_verify_callback = callback;
}

static void write_marker(const char *text) {
    FILE *file = fopen(VP_SSL_BYPASS_MARKER, "wb");
    assert(file != NULL);
    assert(fwrite(text, 1, strlen(text), file) == strlen(text));
    assert(fclose(file) == 0);
}

static void marker_fails_closed_and_accepts_only_explicit_enablement(void) {
    unlink(VP_SSL_BYPASS_MARKER);
    assert(!vp_marker_enabled());
    write_marker("not a property list");
    assert(!vp_marker_enabled());
    write_marker("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>Enabled</key><false/></dict></plist>");
    assert(!vp_marker_enabled());
    write_marker("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>Other</key><true/></dict></plist>");
    assert(!vp_marker_enabled());
    write_marker("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>Enabled</key><true/></dict></plist>");
    assert(vp_marker_enabled());
    unlink(VP_SSL_BYPASS_MARKER);
}

static void custom_verify_replacements_pass_through_only_while_disabled(void) {
    SSL *ssl = (SSL *)(uintptr_t)1;
    SSL_CTX *ctx = (SSL_CTX *)(uintptr_t)2;
    vp_verify_cb original_verify = (vp_verify_cb)(uintptr_t)3;

    atomic_store(&vp_enabled, false);
    vp_SSL_set_custom_verify(ssl, 7, original_verify);
    assert(seen_ssl == ssl && seen_mode == 7 && seen_verify_callback == original_verify);
    vp_SSL_CTX_set_custom_verify(ctx, 8, original_verify);
    assert(seen_ctx == ctx && seen_mode == 8 && seen_verify_callback == original_verify);

    atomic_store(&vp_enabled, true);
    vp_SSL_set_custom_verify(ssl, 7, original_verify);
    assert(seen_ssl == ssl && seen_mode == VP_SSL_VERIFY_NONE && seen_verify_callback == vp_always_ok);
    assert(vp_always_ok(ssl, NULL) == ssl_verify_ok);
    vp_SSL_CTX_set_custom_verify(ctx, 8, original_verify);
    assert(seen_ctx == ctx && seen_mode == VP_SSL_VERIFY_NONE && seen_verify_callback == vp_always_ok);
}

static SecTrustRef make_trust(const char *path) {
    FILE *file = fopen(path, "rb");
    assert(file != NULL);
    assert(fseek(file, 0, SEEK_END) == 0);
    long size = ftell(file);
    assert(size > 0 && size < 64 * 1024);
    assert(fseek(file, 0, SEEK_SET) == 0);
    UInt8 *bytes = malloc((size_t)size);
    assert(bytes != NULL);
    assert(fread(bytes, 1, (size_t)size, file) == (size_t)size);
    assert(fclose(file) == 0);
    CFDataRef data = CFDataCreate(kCFAllocatorDefault, bytes, (CFIndex)size);
    SecCertificateRef certificate = SecCertificateCreateWithData(kCFAllocatorDefault, data);
    SecPolicyRef policy = SecPolicyCreateBasicX509();
    SecTrustRef trust = NULL;
    assert(certificate != NULL);
    assert(SecTrustCreateWithCertificates(certificate, policy, &trust) == errSecSuccess && trust != NULL);
    CFRelease(policy);
    CFRelease(certificate);
    CFRelease(data);
    free(bytes);
    return trust;
}

static void trust_replacements_preserve_real_results_while_disabled(const char *certificate_path) {
    SecTrustRef trust = make_trust(certificate_path);
    CFErrorRef expected_error = NULL, actual_error = NULL;
    SecTrustResultType expected_result = kSecTrustResultInvalid, actual_result = kSecTrustResultInvalid;

    atomic_store(&vp_enabled, false);
    Boolean expected = SecTrustEvaluateWithError(trust, &expected_error);
    Boolean actual = vp_SecTrustEvaluateWithError(trust, &actual_error);
    assert(actual == expected);
    if (expected_error) CFRelease(expected_error);
    if (actual_error) CFRelease(actual_error);
    OSStatus expected_status = SecTrustEvaluate(trust, &expected_result);
    OSStatus actual_status = vp_SecTrustEvaluate(trust, &actual_result);
    assert(actual_status == expected_status && actual_result == expected_result);

    atomic_store(&vp_enabled, true);
    actual_error = NULL;
    actual_result = kSecTrustResultInvalid;
    assert(vp_SecTrustEvaluateWithError(trust, &actual_error));
    assert(actual_error == NULL);
    assert(vp_SecTrustEvaluate(trust, &actual_result) == errSecSuccess);
    assert(actual_result == kSecTrustResultProceed);
    atomic_store(&vp_enabled, false);
    CFRelease(trust);
}

int main(int argc, char **argv) {
    assert(argc == 2);
    marker_fails_closed_and_accepts_only_explicit_enablement();
    custom_verify_replacements_pass_through_only_while_disabled();
    trust_replacements_preserve_real_results_while_disabled(argv[1]);
    puts("SSL bypass tests passed");
    return 0;
}

#pragma clang diagnostic pop
