/*
 * vphoned_devicehub — the controls Xcode's DeviceHub sends a virtual iPhone
 * Duo.
 *
 * DeviceHub's V68 controls (the closed / book / open buttons and their hinge
 * animation, and the orientation picker) send a vendor-defined HID report
 * (usage page 0xFF61, usage 0x5B) through CoreDevice. The DDI's dtuhidd
 * replays it from a virtual service it creates, "CoreDevice avpCustom", as a
 * vendor-defined event whose data is an IOKit binary-serialized dictionary:
 *
 *   provider = com.apple.Virtualization.VirtualMachines
 *   source   = hinge-slider-control,       type = range, value = degrees
 *   source   = orientation-picker-control, type = enum,  value = portrait, ...
 *
 * One button press is a run of hinge values as DeviceHub animates from the
 * current angle to the target. vphoned monitors the HID event system for
 * these events and hands each dictionary to Swift.
 */

#import "Include/VphonedNative.h"
#import "../../VPhoneGuestComponents/Hinge/VPhoneHingeState.h"

#include <dlfcn.h>
#include <notify.h>
#include <string.h>
#include <sys/sysctl.h>

typedef struct __IOHIDEventSystemClient *VPHIDEventSystemClientRef;
typedef struct __IOHIDEvent *VPHIDEventRef;
typedef void (*VPHIDEventCallback)(void *target, void *refcon, void *sender, VPHIDEventRef event);

static VPHIDEventSystemClientRef gClient;
static uint32_t (*vpEventType)(VPHIDEventRef);
static CFIndex (*vpEventInteger)(VPHIDEventRef, uint32_t);
static uint8_t *(*vpEventData)(VPHIDEventRef, uint32_t);
static CFTypeRef (*vpUnserializeBinary)(const char *, size_t, CFAllocatorRef, CFOptionFlags, CFStringRef *);
static void (^vpControlHandler)(NSDictionary *);

bool vp_devicehub_is_foldable(void) {
    static bool foldable;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        char product[64] = {0};
        size_t size = sizeof(product);
        foldable = sysctlbyname("hw.machine", product, &size, NULL, 0) == 0 && strcmp(product, "iPhone19,4") == 0;
    });
    return foldable;
}

static void vpDeviceHubEvent(void *target, void *refcon, void *sender, VPHIDEventRef event) {
    // kIOHIDEventTypeVendorDefined; its fields are the type << 16 plus usage
    // page 0, usage 1, version 2, data length 3, data 4.
    static const uint32_t vendorDefined = 1, field = vendorDefined << 16;
    if (!event || vpEventType(event) != vendorDefined || vpEventInteger(event, field) != 0xff61 ||
        vpEventInteger(event, field | 1) != 0x5b)
        return;
    CFIndex length = vpEventInteger(event, field | 3);
    uint8_t *data = vpEventData(event, field | 4);
    if (!data || length <= 0) return;
    @autoreleasepool {
        id control = CFBridgingRelease(
            vpUnserializeBinary((const char *)data, (size_t)length, kCFAllocatorDefault, 0, NULL)
        );
        if ([control isKindOfClass:NSDictionary.class] &&
            [control[@"provider"] isEqual:@"com.apple.Virtualization.VirtualMachines"])
            vpControlHandler(control);
    }
}

bool vp_devicehub_controls_start(void (^handler)(NSDictionary *control)) {
    if (!vp_devicehub_is_foldable()) return false;
    void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    VPHIDEventSystemClientRef (*create)(CFAllocatorRef, int, CFDictionaryRef) =
        iokit ? dlsym(iokit, "IOHIDEventSystemClientCreateWithType") : NULL;
    void (*registerCallback)(VPHIDEventSystemClientRef, VPHIDEventCallback, void *, void *) =
        iokit ? dlsym(iokit, "IOHIDEventSystemClientRegisterEventCallback") : NULL;
    void (*schedule)(VPHIDEventSystemClientRef, dispatch_queue_t) =
        iokit ? dlsym(iokit, "IOHIDEventSystemClientScheduleWithDispatchQueue") : NULL;
    vpEventType = iokit ? dlsym(iokit, "IOHIDEventGetType") : NULL;
    vpEventInteger = iokit ? dlsym(iokit, "IOHIDEventGetIntegerValue") : NULL;
    vpEventData = iokit ? dlsym(iokit, "IOHIDEventGetDataValue") : NULL;
    vpUnserializeBinary = iokit ? dlsym(iokit, "IOCFUnserializeBinary") : NULL;
    if (!create || !registerCallback || !schedule || !vpEventType || !vpEventInteger || !vpEventData ||
        !vpUnserializeBinary)
        return false;
    // Monitor client (type 1) intentionally stays unmatched: dtuhidd creates
    // the avpCustom service lazily on the first report, and vp_devicehub_is_foldable()
    // already gates this client out on every non-foldable guest.
    gClient = create(kCFAllocatorDefault, 1, NULL);
    if (!gClient) return false;
    vpControlHandler = [handler copy];
    registerCallback(gClient, vpDeviceHubEvent, NULL, NULL);
    schedule(gClient, dispatch_queue_create("vphoned.devicehub-controls", DISPATCH_QUEUE_SERIAL));
    return true;
}

static int vpDeviceHubSampleToken(void) {
    static int token = -1;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (notify_register_check(VP_HINGE_SAMPLE_NOTIFICATION, &token) != NOTIFY_STATUS_OK)
            token = -1;
    });
    return token;
}

void vp_device_orientation_publish(int deviceOrientation) {
    // Beside the virtual hinge's newest sample, where the device state
    // stand-in in dtdeviceinfod reads the hinge.
    CFPreferencesSetValue(CFSTR("VPhoneDeviceOrientation"), (__bridge CFNumberRef)@(deviceOrientation),
                          CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    CFPreferencesSynchronize(CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    int token = vpDeviceHubSampleToken();
    if (token >= 0) {
        uint64_t packed = 0;
        VPhoneHingeLiveSample live = {0};
        if (notify_get_state(token, &packed) == NOTIFY_STATUS_OK && VPhoneHingeSampleUnpack(packed, &live)) {
            live.orientation = deviceOrientation;
            notify_set_state(token, VPhoneHingeSamplePack(live));
            notify_post(VP_HINGE_SAMPLE_NOTIFICATION);
        }
    }
}

void vp_hinge_reading_publish(double angleDegrees, int hingeState) {
    // Publish O(1) live telemetry in notifyd shared memory without a disk sync
    // per 60 Hz slider frame; cfprefsd still gets an in-memory value for legacy readers.
    int token = vpDeviceHubSampleToken();
    if (token >= 0) {
        uint64_t packed = 0;
        VPhoneHingeLiveSample live = {0};
        if (notify_get_state(token, &packed) != NOTIFY_STATUS_OK || !VPhoneHingeSampleUnpack(packed, &live))
            live = (VPhoneHingeLiveSample){.enabled = YES, .enumerated = YES};
        live.enabled = YES;
        live.angle = angleDegrees;
        live.velocity = 0;
        live.state = hingeState;
        live.phase = 2;
        notify_set_state(token, VPhoneHingeSamplePack(live));
        notify_post(VP_HINGE_SAMPLE_NOTIFICATION);
    }
    NSDictionary *latest = @{
        @"angle": @(angleDegrees), @"mechanical_angle": @(angleDegrees), @"velocity": @0,
        @"state": @(hingeState), @"event_phase": @2, @"timestamp": @(NSDate.date.timeIntervalSince1970),
    };
    CFPreferencesSetValue(CFSTR(VP_HINGE_LATEST), (__bridge CFDictionaryRef)latest, CFSTR(VP_HINGE_DOMAIN),
                          CFSTR("mobile"), kCFPreferencesAnyHost);
}
