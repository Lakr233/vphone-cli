#include "VPhoneProductTypeConfig.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

bool vpProductTypeFromPlist(CFDataRef plist, uint32_t *type) {
    if (!plist) return false;
    CFPropertyListRef root = CFPropertyListCreateWithData(kCFAllocatorDefault, plist, kCFPropertyListImmutable, NULL, NULL);
    if (!root) return false;
    bool found = false;
    if (CFGetTypeID(root) == CFDictionaryGetTypeID()) {
        CFTypeRef value = CFDictionaryGetValue((CFDictionaryRef)root, CFSTR("ProductType"));
        long long number = 0;
        if (value && CFGetTypeID(value) == CFNumberGetTypeID() && !CFNumberIsFloatType((CFNumberRef)value) &&
            CFNumberGetValue((CFNumberRef)value, kCFNumberLongLongType, &number) && number > 0 &&
            number <= (long long)UINT32_MAX) {
            *type = (uint32_t)number;
            found = true;
        }
    }
    CFRelease(root);
    return found;
}

bool vpProductTypeFromFile(const char *path, uint32_t *type) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    struct stat info;
    bool found = false;
    // The file holds one small dictionary; anything larger is not this file.
    if (fstat(fd, &info) == 0 && S_ISREG(info.st_mode) && info.st_size > 0 && info.st_size <= 4096) {
        UInt8 bytes[4096];
        ssize_t length = read(fd, bytes, (size_t)info.st_size);
        if (length == info.st_size) {
            CFDataRef data = CFDataCreate(kCFAllocatorDefault, bytes, length);
            found = vpProductTypeFromPlist(data, type);
            if (data) CFRelease(data);
        }
    }
    close(fd);
    return found;
}
