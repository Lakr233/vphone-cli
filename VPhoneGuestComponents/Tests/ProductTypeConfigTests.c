// The configuration libvphoneproducttype reads: only a nonzero 32-bit integer
// ProductType in a dictionary is an answer.

#include "../ProductType/VPhoneProductTypeConfig.h"

#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(condition) do { \
    if (!(condition)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); abort(); } \
} while (0)

static CFDataRef plistWith(CFTypeRef value) {
    CFStringRef key = CFSTR("ProductType");
    CFDictionaryRef root = value
        ? CFDictionaryCreate(kCFAllocatorDefault, (const void **)&key, &value, 1,
                             &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)
        : CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                             &kCFTypeDictionaryValueCallBacks);
    CFDataRef data = CFPropertyListCreateData(kCFAllocatorDefault, root, kCFPropertyListBinaryFormat_v1_0, 0, NULL);
    CFRelease(root);
    return data;
}

static bool parse(CFTypeRef value, uint32_t *type) {
    CFDataRef data = plistWith(value);
    bool found = vpProductTypeFromPlist(data, type);
    CFRelease(data);
    return found;
}

static CFNumberRef number(long long value) {
    return CFNumberCreate(kCFAllocatorDefault, kCFNumberLongLongType, &value);
}

int main(void) {
    uint32_t type = 7;

    /* the iPhone 16's type, as cfw install writes it */
    CFNumberRef d47 = number(0x32bfe8d5);
    CHECK(parse(d47, &type) && type == 0x32bfe8d5);
    type = 7;

    /* the largest 32-bit type */
    CFNumberRef largest = number(0xffffffffLL);
    CHECK(parse(largest, &type) && type == 0xffffffffU);
    type = 7;

    /* refused, and the caller's value is left alone */
    CFNumberRef zero = number(0), negative = number(-1), wide = number(0x100000000LL);
    double half = 1.5;
    CFNumberRef fraction = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &half);
    CHECK(!parse(zero, &type) && type == 7);
    CHECK(!parse(negative, &type) && type == 7);
    CHECK(!parse(wide, &type) && type == 7);
    CHECK(!parse(fraction, &type) && type == 7);
    CHECK(!parse(CFSTR("0x32bfe8d5"), &type) && type == 7);
    CHECK(!parse(NULL, &type) && type == 7);

    /* not a dictionary, not a plist, nothing */
    CFArrayRef array = CFArrayCreate(kCFAllocatorDefault, (const void **)&d47, 1, &kCFTypeArrayCallBacks);
    CFDataRef arrayData = CFPropertyListCreateData(kCFAllocatorDefault, array, kCFPropertyListBinaryFormat_v1_0, 0, NULL);
    CHECK(!vpProductTypeFromPlist(arrayData, &type) && type == 7);
    CFDataRef garbage = CFDataCreate(kCFAllocatorDefault, (const UInt8 *)"not a plist", 11);
    CHECK(!vpProductTypeFromPlist(garbage, &type) && type == 7);
    CHECK(!vpProductTypeFromPlist(NULL, &type) && type == 7);

    /* from a file, and a file that is not there */
    char path[] = "/tmp/vphone-product-type-XXXXXX";
    int fd = mkstemp(path);
    CHECK(fd >= 0);
    CFDataRef data = plistWith(d47);
    CHECK(write(fd, CFDataGetBytePtr(data), (size_t)CFDataGetLength(data)) == CFDataGetLength(data));
    close(fd);
    CHECK(vpProductTypeFromFile(path, &type) && type == 0x32bfe8d5);
    unlink(path);
    type = 7;
    CHECK(!vpProductTypeFromFile(path, &type) && type == 7);

    CFRelease(data);
    CFRelease(garbage);
    CFRelease(arrayData);
    CFRelease(array);
    CFRelease(fraction);
    CFRelease(wide);
    CFRelease(negative);
    CFRelease(zero);
    CFRelease(largest);
    CFRelease(d47);
    printf("product type configuration tests passed\n");
    return 0;
}
