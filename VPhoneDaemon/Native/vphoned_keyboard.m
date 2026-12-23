#import "Include/VphonedNative.h"

#include <dlfcn.h>
#include <mach/mach.h>
#include <string.h>
#include <unistd.h>

// vphone-hv gives the guest a VirtIO keyboard. Its kernel driver
// (AppleVirtIOInputKeyboard) publishes a boot-protocol HID keyboard, but iOS
// starts its keyboard event driver only on a HID device that carries the
// property HIDDefaultBehavior. USB HID devices and IOHIDUserDevice set it;
// this driver does not, and nothing the host puts in the device's config
// reaches the registry entry iOS matches on. Every key ends there unread.
//
// vphoned reads the keyboard's reports and hands each one, unchanged, to a
// HID keyboard of its own, which iOS takes as a hardware keyboard. Both go
// through IOKit's user clients: nothing in the kernel is added or patched, and
// without this bridge the guest runs on with no keyboard.
//
// iOS hides its on-screen keyboard while a hardware one is attached, so the HID
// keyboard is registered with the first key typed on the Mac, not at start.
// Reports wait until iOS has opened it, or that first key would be lost.
// See Research/Guest/hardware_keyboard.md.

typedef void (*VPKeyboardReport)(void *context, int result, void *sender, uint32_t type,
                                 uint32_t reportID, uint8_t *report, CFIndex length);

static struct {
    CFMutableDictionaryRef (*matching)(const char *);
    mach_port_t (*matchingService)(mach_port_t, CFDictionaryRef);
    kern_return_t (*children)(mach_port_t, const char *, mach_port_t *);
    kern_return_t (*className)(mach_port_t, char *);
    mach_port_t (*next)(mach_port_t);
    CFTypeRef (*property)(mach_port_t, CFStringRef, CFAllocatorRef, uint32_t);
    kern_return_t (*release)(mach_port_t);
    CFTypeRef (*deviceCreate)(CFAllocatorRef, mach_port_t);
    int (*deviceOpen)(CFTypeRef, uint32_t);
    void (*deviceRegisterReport)(CFTypeRef, uint8_t *, CFIndex, VPKeyboardReport, void *);
    void (*deviceSetQueue)(CFTypeRef, dispatch_queue_t);
    void (*deviceActivate)(CFTypeRef);
    CFTypeRef (*userDeviceCreate)(CFAllocatorRef, CFDictionaryRef);
    int (*userDeviceReport)(CFTypeRef, const uint8_t *, CFIndex);
} io;

static const useconds_t kRetryInterval = 1000000;
static const useconds_t kOpenInterval = 20000;
static const int kOpenChecks = 150;

static CFTypeRef gSource;
static NSDictionary *gProperties;
static uint8_t gReport[64];
static dispatch_queue_t gForwardQueue;
static CFTypeRef gKeyboard; // On gForwardQueue only.

static bool load_symbols(void) {
    void *ioKit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    if (!ioKit) return false;
    io.matching = dlsym(ioKit, "IOServiceMatching");
    io.matchingService = dlsym(ioKit, "IOServiceGetMatchingService");
    io.children = dlsym(ioKit, "IORegistryEntryGetChildIterator");
    io.className = dlsym(ioKit, "IOObjectGetClass");
    io.next = dlsym(ioKit, "IOIteratorNext");
    io.property = dlsym(ioKit, "IORegistryEntryCreateCFProperty");
    io.release = dlsym(ioKit, "IOObjectRelease");
    io.deviceCreate = dlsym(ioKit, "IOHIDDeviceCreate");
    io.deviceOpen = dlsym(ioKit, "IOHIDDeviceOpen");
    io.deviceRegisterReport = dlsym(ioKit, "IOHIDDeviceRegisterInputReportCallback");
    io.deviceSetQueue = dlsym(ioKit, "IOHIDDeviceSetDispatchQueue");
    io.deviceActivate = dlsym(ioKit, "IOHIDDeviceActivate");
    io.userDeviceCreate = dlsym(ioKit, "IOHIDUserDeviceCreate");
    io.userDeviceReport = dlsym(ioKit, "IOHIDUserDeviceHandleReport");
    return io.matching && io.matchingService && io.children && io.className && io.next && io.property && io.release &&
           io.deviceCreate && io.deviceOpen && io.deviceRegisterReport && io.deviceSetQueue &&
           io.deviceActivate && io.userDeviceCreate && io.userDeviceReport;
}

/// Whether iOS runs an event driver on the keyboard itself: a second keyboard
/// with the same reports would type every key twice.
static bool has_event_driver(mach_port_t keyboard) {
    bool found = false;
    mach_port_t interfaces = MACH_PORT_NULL;
    if (io.children(keyboard, "IOService", &interfaces) != KERN_SUCCESS) return false;
    for (mach_port_t interface; (interface = io.next(interfaces)); io.release(interface)) {
        char name[128] = "";
        if (io.className(interface, name) != KERN_SUCCESS || strcmp(name, "IOHIDInterface")) continue;
        mach_port_t drivers = MACH_PORT_NULL;
        if (io.children(interface, "IOService", &drivers) != KERN_SUCCESS) continue;
        for (mach_port_t driver; (driver = io.next(drivers)); io.release(driver)) found = true;
        io.release(drivers);
    }
    io.release(interfaces);
    return found;
}

/// Whether iOS's event system has opened vphoned's keyboard: it drops the
/// reports that come before.
static bool keyboard_is_open(void) {
    NSDictionary *match = @{
        @"IOProviderClass": @"IOHIDUserDevice",
        @"IOPropertyMatch": @{ @"SerialNumber": gProperties[@"SerialNumber"] },
    };
    mach_port_t service = io.matchingService(MACH_PORT_NULL, CFBridgingRetain(match));
    if (!service) return false;
    id opened = CFBridgingRelease(io.property(service, CFSTR("DeviceOpenedByEventSystem"), NULL, 0));
    io.release(service);
    return [opened respondsToSelector:@selector(boolValue)] && [opened boolValue];
}

/// Registers the HID keyboard and waits, at most three seconds, for iOS to open
/// it.
static bool register_keyboard(void) {
    gKeyboard = io.userDeviceCreate(kCFAllocatorDefault, (__bridge CFDictionaryRef)gProperties);
    static bool logged;
    if (!gKeyboard) {
        if (!logged) NSLog(@"vphoned: keyboard: the HID keyboard cannot be registered");
        logged = true;
        return false;
    }
    int checks = 0;
    while (checks < kOpenChecks && !keyboard_is_open()) {
        usleep(kOpenInterval);
        checks++;
    }
    NSLog(@"vphoned: keyboard: registered, %@", checks < kOpenChecks ? @"in use" : @"not opened by the guest");
    return true;
}

/// A boot report is a byte of modifiers, a reserved byte and six keys.
static bool has_key(NSData *report) {
    const uint8_t *bytes = report.bytes;
    for (NSUInteger index = 2; index < report.length; index++) {
        if (bytes[index]) return true;
    }
    return false;
}

static void forward_report(NSData *report) {
    // A modifier alone may be the start of a Mac shortcut. The report of the
    // key that follows carries the modifiers too.
    if (!gKeyboard && (!has_key(report) || !register_keyboard())) return;
    static int lastFailure;
    int failure = io.userDeviceReport(gKeyboard, report.bytes, (CFIndex)report.length);
    if (failure && failure != lastFailure) NSLog(@"vphoned: keyboard: report refused (0x%x)", failure);
    lastFailure = failure;
}

/// Takes each report off the kernel's queue at once. That queue is short, and
/// a release lost to a full one would leave its key down.
static void receive_report(void *context, int result, void *sender, uint32_t type,
                           uint32_t reportID, uint8_t *report, CFIndex length) {
    (void)context; (void)sender; (void)type; (void)reportID;
    if (result || !report || length <= 0) return;
    NSData *copy = [NSData dataWithBytes:report length:(NSUInteger)length];
    dispatch_async(gForwardQueue, ^{ forward_report(copy); });
}

/// Reads the reports of `keyboard`. Returns why it cannot, or nil.
static NSString *start_bridge(mach_port_t keyboard) {
    id descriptor = CFBridgingRelease(io.property(keyboard, CFSTR("ReportDescriptor"), NULL, 0));
    if (![descriptor isKindOfClass:NSData.class] || ![descriptor length]) {
        return @"the VirtIO keyboard has no report descriptor";
    }
    CFTypeRef source = io.deviceCreate(kCFAllocatorDefault, keyboard);
    if (!source) return @"the VirtIO keyboard cannot be read";
    int failure = io.deviceOpen(source, 0);
    if (failure) {
        CFRelease(source);
        return [NSString stringWithFormat:@"the VirtIO keyboard cannot be opened (0x%x)", failure];
    }
    gProperties = @{
        @"ReportDescriptor": descriptor,
        @"VendorID": @0x05ac, @"ProductID": @0x7652,
        @"Product": @"vphone keyboard", @"SerialNumber": @"vphone-keyboard",
        @"Transport": @"USB", @"PrimaryUsagePage": @1, @"PrimaryUsage": @6,
    };
    gSource = source; // For vphoned's lifetime.
    gForwardQueue = dispatch_queue_create("com.vphone.vphoned.keyboard-forward", DISPATCH_QUEUE_SERIAL);
    io.deviceRegisterReport(gSource, gReport, sizeof(gReport), receive_report, NULL);
    io.deviceSetQueue(gSource, dispatch_queue_create("com.vphone.vphoned.keyboard-reports", DISPATCH_QUEUE_SERIAL));
    io.deviceActivate(gSource);
    return nil;
}

/// One try. Returns what to log; `retry` is set when a later try may do better.
static NSString *start_keyboard(bool *retry) {
    *retry = true;
    mach_port_t keyboard = io.matchingService(MACH_PORT_NULL, io.matching("AppleVirtIOInputKeyboard"));
    // A VM set not to use the hardware keyboard has none.
    if (!keyboard) return @"no VirtIO keyboard";
    NSString *outcome;
    if (has_event_driver(keyboard)) {
        *retry = false;
        outcome = @"the guest reads the VirtIO keyboard itself";
    } else if (!(outcome = start_bridge(keyboard))) {
        *retry = false;
        outcome = @"ready for the first key";
    }
    io.release(keyboard);
    return outcome;
}

void vp_keyboard_start(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!load_symbols()) {
            NSLog(@"vphoned: keyboard: IOKit symbols missing");
            return;
        }
        dispatch_async(dispatch_queue_create("com.vphone.vphoned.keyboard", DISPATCH_QUEUE_SERIAL), ^{
            bool retry;
            NSString *outcome = start_keyboard(&retry);
            for (int tries = 1; retry && tries < 10; tries++) {
                usleep(kRetryInterval);
                outcome = start_keyboard(&retry);
            }
            NSLog(@"vphoned: keyboard: %@", outcome);
        });
    });
}
