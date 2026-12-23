#include <assert.h>
#include "../Native/vphoned_keyboard.m"

// The bridge against a registry with one keyboard: port 1 is the keyboard, 2
// its IOHIDInterface, 3 an event driver on that. Iterators are 10 and 11.

static bool present, driven, opens, registers;
static int openAfter; // Looks at the registry until iOS has opened the HID keyboard.
static CFTypeRef descriptor;
static bool interfaceSeen, driverSeen;
static int references, devices, keyboards;
static VPKeyboardReport callback;
static NSMutableArray<NSData *> *sent;

static CFMutableDictionaryRef matching(const char *name) {
    assert(!strcmp(name, "AppleVirtIOInputKeyboard"));
    return NULL;
}
static mach_port_t matchingService(mach_port_t port, CFDictionaryRef match) {
    (void)port;
    if (match) { // The bridge looks for its own keyboard, port 4.
        assert(CFEqual(CFDictionaryGetValue(match, CFSTR("IOProviderClass")), CFSTR("IOHIDUserDevice")));
        CFRelease(match);
        references++;
        return 4;
    }
    if (present) references++;
    return present ? 1 : 0;
}
static kern_return_t children(mach_port_t entry, const char *plane, mach_port_t *iterator) {
    assert(!strcmp(plane, "IOService"));
    *iterator = entry == 1 ? 10 : 11;
    interfaceSeen = entry == 1 ? false : interfaceSeen;
    driverSeen = false;
    references++;
    return KERN_SUCCESS;
}
static kern_return_t className(mach_port_t entry, char *name) {
    strcpy(name, entry == 2 ? "IOHIDInterface" : "AppleUserHIDEventService");
    return KERN_SUCCESS;
}
static mach_port_t next(mach_port_t iterator) {
    bool *seen = iterator == 10 ? &interfaceSeen : &driverSeen;
    if (*seen || (iterator == 11 && !driven)) return 0;
    *seen = true;
    references++;
    return iterator == 10 ? 2 : 3;
}
static CFTypeRef property(mach_port_t entry, CFStringRef key, CFAllocatorRef allocator, uint32_t options) {
    (void)allocator; (void)options;
    if (entry == 4) {
        assert(CFEqual(key, CFSTR("DeviceOpenedByEventSystem")));
        assert(!sent.count);
        return openAfter-- > 0 ? NULL : CFRetain(kCFBooleanTrue);
    }
    assert(entry == 1 && CFEqual(key, CFSTR("ReportDescriptor")));
    return descriptor ? CFRetain(descriptor) : NULL;
}
static kern_return_t release(mach_port_t entry) { assert(entry); references--; return KERN_SUCCESS; }
static CFTypeRef deviceCreate(CFAllocatorRef allocator, mach_port_t entry) {
    (void)allocator; assert(entry == 1); devices++;
    return CFDataCreate(NULL, NULL, 0);
}
static int deviceOpen(CFTypeRef device, uint32_t options) { assert(device && !options); return opens ? 0 : 0x2e2; }
static void deviceRegisterReport(CFTypeRef device, uint8_t *buffer, CFIndex length, VPKeyboardReport report, void *context) {
    assert(device && buffer && length >= 8 && !context);
    callback = report;
}
static void deviceSetQueue(CFTypeRef device, dispatch_queue_t queue) { assert(device && queue); }
static void deviceActivate(CFTypeRef device) { assert(device && callback); }
static CFTypeRef userDeviceCreate(CFAllocatorRef allocator, CFDictionaryRef properties) {
    (void)allocator;
    NSDictionary *values = (__bridge NSDictionary *)properties;
    assert([values[@"ReportDescriptor"] isEqual:(__bridge id)descriptor]);
    assert([values[@"PrimaryUsagePage"] isEqual:@1] && [values[@"PrimaryUsage"] isEqual:@6]);
    if (!registers) return NULL;
    keyboards++;
    return CFDataCreate(NULL, NULL, 0);
}
static int userDeviceReport(CFTypeRef device, const uint8_t *report, CFIndex length) {
    assert(device);
    [sent addObject:[NSData dataWithBytes:report length:(NSUInteger)length]];
    return 0;
}

/// Runs one try and checks the outcome, the registry references, and that no
/// HID keyboard is registered before a key is typed.
static void expect(NSString *prefix, bool wantRetry) {
    bool retry = !wantRetry;
    references = 0;
    NSString *outcome = start_keyboard(&retry);
    if (![outcome hasPrefix:prefix] || retry != wantRetry || keyboards || references) {
        fprintf(stderr, "FAIL want \"%s\" got \"%s\" retry=%d keyboards=%d references=%d\n",
                prefix.UTF8String, outcome.UTF8String, retry, keyboards, references);
        exit(1);
    }
}

/// Hands the bridge a report with one modifier byte and one key.
static void type(uint8_t modifiers, uint8_t key) {
    uint8_t report[8] = { modifiers, 0, key };
    callback(NULL, 0, NULL, 0, 0, report, sizeof(report));
}

static void expectSent(NSArray<NSArray<NSNumber *> *> *want) {
    dispatch_sync(gForwardQueue, ^{});
    NSMutableArray *got = [NSMutableArray array];
    for (NSData *report in sent) {
        assert(report.length == 8);
        const uint8_t *bytes = report.bytes;
        [got addObject:@[@(bytes[0]), @(bytes[2])]];
    }
    if (![got isEqual:want]) {
        fprintf(stderr, "FAIL sent %s, want %s\n", got.description.UTF8String, want.description.UTF8String);
        exit(1);
    }
    [sent removeAllObjects];
}

int main(void) {
    @autoreleasepool {
        io = (typeof(io)){ matching, matchingService, children, className, next, property, release, deviceCreate,
                           deviceOpen, deviceRegisterReport, deviceSetQueue, deviceActivate, userDeviceCreate,
                           userDeviceReport };
        const uint8_t bytes[] = { 0x05, 0x01, 0x09, 0x06, 0xa1, 0x01, 0xc0 };
        CFDataRef valid = CFDataCreate(NULL, bytes, sizeof(bytes)), empty = CFDataCreate(NULL, NULL, 0);
        sent = [NSMutableArray array];
        opens = true;
        descriptor = valid;

        // No keyboard yet, or the VM has it switched off.
        expect(@"no VirtIO keyboard", true);
        present = true;
        // iOS reads the keyboard itself: a second one would type twice.
        driven = true;
        expect(@"the guest reads", false);
        driven = false;
        descriptor = NULL;
        expect(@"the VirtIO keyboard has no report descriptor", true);
        descriptor = empty;
        expect(@"the VirtIO keyboard has no report descriptor", true);
        descriptor = CFSTR("05010906");
        expect(@"the VirtIO keyboard has no report descriptor", true);
        descriptor = valid;
        opens = false;
        expect(@"the VirtIO keyboard cannot be opened (0x2e2)", true);
        assert(!callback && !gSource);
        opens = true;
        expect(@"ready for the first key", false);

        // A Mac shortcut's Command leaves the on-screen keyboard alone.
        type(0x08, 0);
        type(0, 0);
        expectSent(@[]);
        assert(!keyboards);
        // No keyboard can be registered: nothing is sent, and the next key tries again.
        type(0, 0x04);
        type(0, 0);
        expectSent(@[]);
        // The first key and what follows wait until iOS has opened the keyboard.
        registers = true;
        openAfter = 3;
        type(0x02, 0);
        type(0x02, 0x04);
        type(0x02, 0);
        type(0, 0);
        type(0, 0x05);
        expectSent(@[@[@2, @4], @[@2, @0], @[@0, @0], @[@0, @5]]);
        assert(openAfter < 0 && keyboards == 1 && !references);
        type(0, 0);
        expectSent(@[@[@0, @0]]);
        assert(keyboards == 1);

        // A failed or empty read is not passed on.
        uint8_t report[8] = { 0, 0, 0x04 };
        callback(NULL, 0x2ed, NULL, 0, 0, report, sizeof(report));
        callback(NULL, 0, NULL, 0, 0, report, 0);
        expectSent(@[]);
        puts("keyboard bridge: ok");
    }
    return 0;
}
