// Which SEP failure cryptexd may ignore for the developer disk image.
//
// After cryptexd's native signature lock succeeds, the research SEP cannot
// store the manifest digest and the DDI would be unmounted again. Both shims
// that load into cryptexd drop exactly that error and nothing else:
// CryptexStagingFix on HomePod, Apple TV 4K and Vision Pro, and DeviceHubFix on
// iPhone. Tested by Tests/CryptexStagingTests.c.
#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <errno.h>
#include <stdbool.h>
#include <sys/stat.h>
#include <unistd.h>

// The native caller passes the already imported info asset's descriptor after
// cryptex_signature_lock succeeds. Read without changing its file position.
static bool vpIsDeveloperInfo(int fd) {
    struct stat status;
    if (fstat(fd, &status) != 0 || !S_ISREG(status.st_mode) ||
        status.st_size <= 0 || status.st_size > 65536)
        return false;
    CFMutableDataRef bytes = CFDataCreateMutable(kCFAllocatorDefault, status.st_size);
    if (!bytes) return false;
    CFDataSetLength(bytes, status.st_size);
    bool matched = false;
    if (pread(fd, CFDataGetMutableBytePtr(bytes), status.st_size, 0) == status.st_size) {
        CFPropertyListRef info = CFPropertyListCreateWithData(kCFAllocatorDefault, bytes,
                                                            kCFPropertyListImmutable, NULL, NULL);
        if (info && CFGetTypeID(info) == CFDictionaryGetTypeID()) {
            CFTypeRef name = CFDictionaryGetValue(info, CFSTR("CFBundleIdentifier"));
            CFTypeRef path = CFDictionaryGetValue(info, CFSTR("RequiredMountPath"));
            CFTypeRef developer = CFDictionaryGetValue(info, CFSTR("DeveloperModeRequired"));
            matched = name && CFEqual(name, CFSTR("com.apple.MobileAsset.DDI")) &&
                      path && CFEqual(path, CFSTR("/System/Developer")) &&
                      developer && CFEqual(developer, kCFBooleanTrue);
        }
        if (info) CFRelease(info);
    }
    CFRelease(bytes);
    return matched;
}

// Whether error is the research SEP's failure to store the digest of the
// developer disk image that infoFD describes.
static bool vpIsDDISEPStorageFailure(CFErrorRef error, int infoFD) {
    return error && CFErrorGetCode(error) == ENOTRECOVERABLE &&
           CFEqual(CFErrorGetDomain(error), CFSTR("com.apple.security.cryptex.posix")) &&
           vpIsDeveloperInfo(infoFD);
}
