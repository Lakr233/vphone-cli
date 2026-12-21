#import "VPhoneHingeClientDispatch.h"
#import "VPhoneHingeHID.h"
#import "VPhoneHingeRelayResend.h"
#import "VPhoneHingeState.h"
#include "../MISFix/MISFixDetour.h"
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <notify.h>
#include <objc/message.h>
#include <sys/sysctl.h>
#include <unistd.h>

// MARK: - HID provider in backboardd

@interface VPhoneHingeProvider : NSObject
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) dispatch_source_t timer;
@property (nonatomic, strong) dispatch_source_t sweepTimer;
@property (nonatomic, strong) dispatch_source_t heartbeat;
@property (nonatomic, strong) id<VPhoneHingeHIDService> service;
@property (nonatomic) VPhoneHingeVendorEventFactory factory;
@property (nonatomic) VPhoneHingeSerializer serialize;
@property (nonatomic, strong) NSMutableDictionary *properties;
@property (nonatomic) VPhoneHingeState state;
@property (nonatomic) double currentAngle;
// The orientation the relay was last given; 0 before any.
@property (nonatomic) int32_t orientation;
// The sweep in flight: from currentAngle to state.angle over its duration.
@property (nonatomic) VPhoneHingeSweep sweep;
@property (nonatomic) BOOL enumerated;
@property (nonatomic) BOOL cancelling;
@property (nonatomic) uint64_t interval;
@property (nonatomic) uint64_t dispatched;
@property (nonatomic) uint64_t failures;
@property (nonatomic) uint64_t sweeps;
@property (nonatomic) uint64_t clientControls;
@property (nonatomic, copy) NSString *clientDispatch;
@property (nonatomic) int notificationToken;
@property (nonatomic) int sampleToken;
@property (nonatomic) int ackToken;
@property (nonatomic) uint16_t ackGeneration;
@property (nonatomic) long lastDispatchedWholeAngle;
@property (nonatomic) BOOL hasDispatchedWholeAngle;
@property (nonatomic) int32_t lastNotifiedSampleState;
@property (nonatomic) long lastNotifiedSampleWholeAngle;
@property (nonatomic) BOOL hasNotifiedSample;
@property (nonatomic, copy) NSString *lastError;
- (void)start;
- (void)dispatchSample;
- (void)dispatchAngle:(double)angle velocity:(double)velocity state:(int32_t)state phase:(int32_t)phase;
- (void)takeClientEvent:(id)event angle:(double)angle;
@end

// MARK: - Client-dispatched hinge values
//
// backboardd's HID server hands a client's `io_hideventsystem_dispatch_event`
// to `_io_hideventsystem_dispatch_event`, which IOKit exports. The hinge
// detours it. A hinge-slider event is the hinge's: it frees the buffer as the
// server would and answers success, so the server neither refuses an
// unentitled client nor logs it. Every other event goes to the server
// unchanged. The table that names the routine is in the cache's
// __AUTH_CONST, whose pages refuse a copy-on-write (KERN_PROTECTION_FAILURE);
// the function's page takes one. The event is dispatched on the hinge's
// queue, since dispatching on its service from the server's receive path
// would wait on that path.

static VPhoneHingeProvider *VPhoneHingeClientProvider;
static VPhoneHingeDispatchEventServer VPhoneHingeDispatchEventOriginal;
static VPhoneHingeEventReader VPhoneHingeReader;

static kern_return_t VPhoneHingeDispatchEvent(mach_port_t server, vm_offset_t data, mach_msg_type_number_t length) {
    VPhoneHingeProvider *provider = VPhoneHingeClientProvider;
    if (provider && data && length && length <= VP_HINGE_CLIENT_EVENT_MAX_DATA) {
        @autoreleasepool {
            NSData *eventData = [NSData dataWithBytes:(const void *)data length:length];
            double angle = 0;
            id event = VPhoneHingeClientSliderEventAngle(eventData, &VPhoneHingeReader, &angle);
            if (event) {
                vm_deallocate(mach_task_self(), data, length);
                dispatch_async(provider.queue, ^{ [provider takeClientEvent:event angle:angle]; });
                return KERN_SUCCESS;
            }
        }
    }
    return VPhoneHingeDispatchEventOriginal(server, data, length);
}

/// Installed from the constructor, before backboardd serves its clients: the
/// detour rewrites the function's first four instructions, which a thread must
/// not be running at the time.
static NSString *VPhoneHingeAcceptClientDispatches(void) {
    void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW | RTLD_LOCAL);
    VPhoneHingeReader = (VPhoneHingeEventReader){
        dlsym(iokit, "IOCFUnserializeBinary"), dlsym(iokit, "IOHIDEventCreateWithDataInternal"),
        dlsym(iokit, "IOHIDEventGetType"), dlsym(iokit, "IOHIDEventGetIntegerValue"),
        dlsym(iokit, "IOHIDEventGetDataValue"),
    };
    void *server = dlsym(iokit, "_io_hideventsystem_dispatch_event");
    if (!VPhoneHingeReader.unserializeBinary || !VPhoneHingeReader.createEventWithData ||
        !VPhoneHingeReader.eventType || !VPhoneHingeReader.eventInteger || !VPhoneHingeReader.eventData || !server)
        return @"HID server dispatch function unavailable";
    void *original = NULL;
    MISFixDetourResult result = MISFixDetour("HID server client dispatch", server, (void *)VPhoneHingeDispatchEvent,
                                             &original);
    if (result != MISFixDetourOK)
        return [NSString stringWithFormat:@"HID server dispatch not detoured: %s", MISFixDetourDescribe(result)];
    VPhoneHingeDispatchEventOriginal = (VPhoneHingeDispatchEventServer)original;
    return @"installed";
}

@implementation VPhoneHingeProvider

- (void)publishStatus {
    NSDictionary *status = @{
        @"enumerated": @(self.enumerated), @"service_id": @(self.service.serviceID),
        @"pid": @(getpid()), @"updated_at": @([NSDate date].timeIntervalSince1970),
        @"report_interval_us": @(self.interval), @"dispatched": @(self.dispatched),
        @"dispatch_failures": @(self.failures), @"sweeps": @(self.sweeps),
        @"sweeping": @(self.sweepTimer != nil), @"current_angle": @(self.currentAngle),
        @"client_dispatch": self.clientDispatch ?: @"", @"client_controls": @(self.clientControls),
        @"error": self.lastError ?: @"",
        @"configuration": VPhoneHingeEncode(self.state),
    };
    CFPreferencesSetValue(CFSTR(VP_HINGE_STATUS), (__bridge CFDictionaryRef)status,
                          CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    CFPreferencesSynchronize(CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
}

- (void)publishAck:(double)angle {
    if (self.ackToken < 0)
        return;
    self.ackGeneration++;
    notify_set_state(self.ackToken, VPhoneHingeAckPack((int32_t)getpid(), angle, self.ackGeneration));
    notify_post(VP_HINGE_ACK_NOTIFICATION);
}

- (void)readConfiguration {
    CFPreferencesSynchronize(CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
    id value = CFBridgingRelease(CFPreferencesCopyValue(CFSTR(VP_HINGE_CONFIGURATION),
                                  CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost));
    if (!value) {
        self.lastError = nil;
        [self publishStatus];
        return;
    }
    VPhoneHingeState state;
    if (VPhoneHingeDecode(value, &state)) {
        self.state = state;
        self.lastError = nil;
        if (state.enabled && state.sweep) {
            [self beginSweep];
        } else {
            [self endSweepTimer];
            if (state.enabled) {
                self.currentAngle = state.angle;
                self.hasDispatchedWholeAngle = YES;
                self.lastDispatchedWholeAngle = lround(state.angle);
            }
            // The stand-in's sample exists from the first request, before the
            // HID service enumerates and on the rare tick it is down.
            [self publishLatestAngle:self.currentAngle velocity:0
                               state:VPhoneHingeStateForAngle(self.currentAngle) phase:0];
            if (self.enumerated && state.enabled && !state.quiet)
                [self dispatchSample];
        }
        if (state.orientation && state.orientation != self.orientation) {
            self.orientation = state.orientation;
            if (self.enumerated)
                [self dispatchOrientation];
        }
        [self updateTimer];
        [self publishAck:state.enabled ? state.angle : self.currentAngle];
    } else {
        self.lastError = @"Stored hinge angle is malformed; keeping the last one";
    }
    [self publishStatus];
}

- (void)updateHeartbeat {
    // The status is republished every two seconds only while samples flow, as
    // with the accelerometer: cfprefsd need not carry a rewrite for the
    // guest's whole life, and vphoned judges an idle provider
    // (report_interval_us == 0) by its pid and enumerated flag alone.
    if (self.heartbeat) {
        BOOL flowing = self.enumerated && self.interval > 0;
        dispatch_source_set_timer(self.heartbeat,
                                  flowing ? dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC) : DISPATCH_TIME_FOREVER,
                                  2 * NSEC_PER_SEC, 100 * NSEC_PER_MSEC);
    }
}

- (void)updateTimer {
    // locationd's relay keeps the last value it was sent and never asks for
    // one; when locationd restarts it reseeds 0° and portrait. Stationary
    // values are therefore sent again every few seconds once configured, which
    // also hands the angle to a CoreMotion client started since (on 27.2 with
    // the relay's resend; see VPhoneHingeRelayResend.h).
    if (self.timer) {
        BOOL active = self.enumerated && (self.state.enabled || self.clientControls > 0);
        uint64_t period = active ? VP_HINGE_REPUSH_SECONDS * NSEC_PER_SEC : DISPATCH_TIME_FOREVER;
        dispatch_source_set_timer(self.timer, period == DISPATCH_TIME_FOREVER ? DISPATCH_TIME_FOREVER : DISPATCH_TIME_NOW,
                                  period, NSEC_PER_MSEC);
    }
    [self updateHeartbeat];
}

// MARK: - Apple's sweep model
//
// A foldable's screen state is not a jump: suiatool (whose help text ships in
// SpringBoardFoundation) and the Duo simulator's SBFHingeSamplePlayback both
// move the hinge from its current angle to a target over a profiled sweep on
// CoreMotion's 10.03 ms grid, reporting angle, velocity and hinge state on
// every sample. Opening is faster than closing; duration 0 is an instant
// swap. These methods reproduce that model with a synthetic ease, so no
// Apple-recorded sample data is shipped.

static double VPhoneHingeMillisecondsPerTick(void) {
    static mach_timebase_info_data_t timebase;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&timebase); });
    return (double)timebase.numer / timebase.denom / 1000000.0;
}

- (void)endSweepTimer {
    VPhoneHingeSweep sweep = self.sweep;
    VPhoneHingeSweepCancel(&sweep);
    self.sweep = sweep;
    if (self.sweepTimer) {
        dispatch_source_cancel(self.sweepTimer);
        self.sweepTimer = nil;
    }
}

- (void)beginSweep {
    [self endSweepTimer];
    double target = self.state.angle;
    double duration = self.state.durationMs;
    if (duration < 0)
        duration = target > self.currentAngle ? VP_HINGE_OPEN_DEFAULT_MS : VP_HINGE_CLOSE_DEFAULT_MS;
    // An instant swap (the "yoinking path") and a no-op target are one sample.
    if (duration < VP_HINGE_SWEEP_MS || fabs(target - self.currentAngle) < 0.5) {
        double previous = self.currentAngle;
        self.currentAngle = target;
        self.sweeps++;
        [self dispatchAngle:target
                  velocity:duration > 0 ? (target - previous) / (duration / 1000.0) : 0
                     state:VPhoneHingeStateForAngle(target)
                      phase:3];
        [self publishStatus];
        return;
    }
    VPhoneHingeSweep sweep = self.sweep;
    VPhoneHingeSweepBegin(&sweep, mach_absolute_time(), VPhoneHingeMillisecondsPerTick(),
                         self.currentAngle, target, duration, self.state.profile);
    self.sweep = sweep;
    uint64_t generation = sweep.generation;
    self.sweeps++;
    self.sweepTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
    dispatch_source_set_timer(self.sweepTimer, DISPATCH_TIME_NOW,
                              (uint64_t)(VP_HINGE_SWEEP_MS * NSEC_PER_MSEC), (uint64_t)(1 * NSEC_PER_MSEC));
    __weak VPhoneHingeProvider *weakSelf = self;
    dispatch_source_set_event_handler(self.sweepTimer, ^{
        @autoreleasepool {
            VPhoneHingeProvider *provider = weakSelf;
            if (!provider)
                return;
            // Dispatch timers coalesce missed ticks. Advance to the current
            // monotonic time instead of stretching the fold by one tick per callback.
            VPhoneHingeSweep current = provider.sweep;
            VPhoneHingeSweepSample sample;
            if (!VPhoneHingeSweepRead(&current, generation, mach_absolute_time(), &sample))
                return;
            provider.sweep = current;
            provider.currentAngle = sample.angle;
            if (sample.phase == 3)
                [provider endSweepTimer];
            [provider dispatchAngle:sample.angle
                         velocity:sample.velocity
                            state:VPhoneHingeStateForAngle(sample.angle)
                             phase:sample.phase];
            if (sample.phase == 3)
                [provider publishStatus];
        }
    });
    dispatch_resume(self.sweepTimer);
}

- (void)publishLatestAngle:(double)angle velocity:(double)velocity state:(int32_t)state phase:(int32_t)phase {
    // Publish O(1) packed telemetry in notifyd shared memory on every tick so
    // dtdeviceinfod and vphoned see live samples without cfprefsd IPC storms.
    if (self.sampleToken >= 0) {
        VPhoneHingeLiveSample live = {
            .enabled = self.state.enabled || self.clientControls > 0,
            .enumerated = self.enumerated,
            .phase = phase,
            .state = state,
            .orientation = self.orientation,
            .angle = angle,
            .velocity = velocity,
        };
        notify_set_state(self.sampleToken, VPhoneHingeSamplePack(live));
        long whole = lround(angle);
        BOOL significant = !self.hasNotifiedSample || phase != 2 ||
            state != self.lastNotifiedSampleState || whole != self.lastNotifiedSampleWholeAngle;
        if (significant) {
            self.hasNotifiedSample = YES;
            self.lastNotifiedSampleState = state;
            self.lastNotifiedSampleWholeAngle = whole;
            notify_post(VP_HINGE_SAMPLE_NOTIFICATION);
        }
    }
    // Persist the plist mirror only at rest / end-of-sweep so 100 Hz ticks do
    // not send 100 XPC preference writes/sec to cfprefsd.
    if (phase == 1 || phase == 2)
        return;
    NSDictionary *latest = @{
        @"angle": @(angle),
        @"mechanical_angle": @(angle),
        @"velocity": @(velocity),
        @"state": @(state),
        @"event_phase": @(phase),
        @"timestamp": @([NSDate date].timeIntervalSince1970),
    };
    CFPreferencesSetValue(CFSTR(VP_HINGE_LATEST), (__bridge CFDictionaryRef)latest,
                          CFSTR(VP_HINGE_DOMAIN), CFSTR("mobile"), kCFPreferencesAnyHost);
}

/// One host-control dictionary as a vendor-defined event on the service.
- (BOOL)dispatchControl:(NSDictionary *)control {
    NSData *data = CFBridgingRelease(self.serialize((__bridge CFTypeRef)control, 0));
    if (!data.length || data.length > VP_HOST_CONTROLS_MAX_DATA) {
        self.failures++;
        self.lastError = @"Host-control dictionary did not serialize within 256 bytes";
        return NO;
    }
    id event = CFBridgingRelease(self.factory(NULL, mach_absolute_time(), VP_HOST_CONTROLS_USAGE_PAGE,
                                              VP_HOST_CONTROLS_USAGE, 0, data.bytes, (long)data.length, 0));
    if (event && [self.service dispatchEvent:event]) {
        self.dispatched++;
        self.lastError = nil;
        return YES;
    }
    self.failures++;
    self.lastError = @"HID event dispatch failed";
    return NO;
}

- (void)dispatchAngle:(double)angle velocity:(double)velocity state:(int32_t)state phase:(int32_t)phase {
    // The relay reads the slider's value as whole degrees and derives the
    // velocity, hinge state and event phase CoreMotion reports itself. During
    // an active sweep, skip duplicate whole-degree HID dispatches so 27.2's
    // resend hook does not snap the interpolator mid-motion.
    long whole = lround(angle);
    BOOL skipHID = (phase == 1 || phase == 2) && self.hasDispatchedWholeAngle && whole == self.lastDispatchedWholeAngle;
    if (!skipHID) {
        [self dispatchControl:@{@"source": @"hinge-slider-control", @"type": @"range", @"value": @(whole)}];
        self.hasDispatchedWholeAngle = YES;
        self.lastDispatchedWholeAngle = whole;
    }
    [self publishLatestAngle:angle velocity:velocity state:state phase:phase];
}

- (void)dispatchOrientation {
    // The picker has no upside-down entry; that orientation stays with the
    // test-automation pose.
    NSDictionary *names = @{@1: @"portrait", @3: @"landscape-left", @4: @"landscape-right",
                            @5: @"faceup", @6: @"facedown"};
    NSString *name = names[@(self.orientation)];
    if (name)
        [self dispatchControl:@{@"source": @"orientation-picker-control", @"type": @"enum", @"value": name}];
}

- (void)takeClientEvent:(id)event angle:(double)angle {
    // The client's own event, unchanged: vphoned follows a dictionary that
    // names the VM provider, as it follows DeviceHub's, and the relay reads it
    // from this service. Update currentAngle immediately so a pending resend
    // tick cannot snap back to the old angle before vphoned's quiet note lands.
    [self endSweepTimer];
    self.clientControls++;
    self.currentAngle = angle;
    self.hasDispatchedWholeAngle = YES;
    self.lastDispatchedWholeAngle = lround(angle);
    if (self.enumerated && [self.service dispatchEvent:event]) {
        self.dispatched++;
        self.lastError = nil;
    } else {
        self.failures++;
        self.lastError = @"Client hinge value dispatch failed";
    }
    [self publishLatestAngle:angle velocity:0 state:VPhoneHingeStateForAngle(angle) phase:0];
    [self updateTimer];
    [self publishStatus];
}

- (void)createService {
    self.enumerated = NO;
    self.cancelling = NO;
    self.interval = 0;
    self.properties[@"ReportInterval"] = @0;
    self.service = (id<VPhoneHingeHIDService>)[NSClassFromString(@"HIDVirtualEventService") new];
    if (!self.service) {
        self.lastError = @"HIDVirtualEventService creation failed";
        [self publishStatus];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), self.queue, ^{ [self createService]; });
        return;
    }
    self.service.delegate = self;
    [self.service setDispatchQueue:self.queue];
    __weak VPhoneHingeProvider *weakSelf = self;
    [self.service setCancelHandler:^{
        VPhoneHingeProvider *provider = weakSelf;
        if (!provider)
            return;
        provider.service = nil;
        // A reset invalidates the old service. Cancel completely before
        // releasing it, then register a new one with the restarted HID server.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), provider.queue,
                       ^{ [provider createService]; });
    }];
    [self.service activate];
}

- (void)dispatchSample {
    // A stationary report: the angle the last sweep or request left, no
    // motion, phase 0. Same path as a sweep tick so the latest sample the
    // CoreMotion stand-in reads is written here too.
    [self dispatchAngle:self.currentAngle
                velocity:0
                  state:VPhoneHingeStateForAngle(self.currentAngle)
                   phase:0];
}

- (void)start {
    self.sampleToken = -1;
    self.ackToken = -1;
    if (notify_register_check(VP_HINGE_SAMPLE_NOTIFICATION, &_sampleToken) != NOTIFY_STATUS_OK)
        self.sampleToken = -1;
    if (notify_register_check(VP_HINGE_ACK_NOTIFICATION, &_ackToken) != NOTIFY_STATUS_OK)
        self.ackToken = -1;
    void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW | RTLD_LOCAL);
    self.factory = (VPhoneHingeVendorEventFactory)dlsym(iokit, "IOHIDEventCreateVendorDefinedEvent");
    self.serialize = (VPhoneHingeSerializer)dlsym(iokit, "IOCFSerialize");
    dlopen("/System/Library/PrivateFrameworks/HID.framework/HID", RTLD_NOW | RTLD_LOCAL);
    Class serviceClass = NSClassFromString(@"HIDVirtualEventService");
    if (!iokit || !self.factory || !self.serialize || !serviceClass ||
        ![serviceClass instancesRespondToSelector:@selector(dispatchEvent:)]) {
        self.lastError = @"Required HID virtual-service API unavailable";
        NSLog(@"[vphone-hinge] %@", self.lastError);
        [self publishStatus];
        return;
    }
    // locationd's device-state relay subscribes to the host controls by
    // primary usage alone. It runs only when CoreMotion selects a foldable's
    // capabilities from the product-id — the foldable product identity
    // patch — so on any other guest the service sits unread.
    self.properties = [@{
        @"PrimaryUsagePage": @VP_HOST_CONTROLS_USAGE_PAGE, @"PrimaryUsage": @VP_HOST_CONTROLS_USAGE,
        @"DeviceUsagePairs": @[@{@"DeviceUsagePage": @VP_HOST_CONTROLS_USAGE_PAGE,
                                 @"DeviceUsage": @VP_HOST_CONTROLS_USAGE}],
        @"Product": @"VPhone Host Controls", @"Manufacturer": @"vphone",
        @"Transport": @"Virtual", @"Built-In": @YES,
        @"ReportInterval": @0, @"BatchInterval": @0,
    } mutableCopy];
    [self readConfiguration];
    int status = notify_register_dispatch(VP_HINGE_NOTIFICATION, &_notificationToken, self.queue,
                                          ^(int token) { [self readConfiguration]; });
    if (status != NOTIFY_STATUS_OK) {
        self.lastError = @"Hinge configuration notification registration failed";
        [self publishStatus];
        return;
    }
    self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
    dispatch_source_set_event_handler(self.timer, ^{
        @autoreleasepool {
            [self dispatchSample];
        }
    });
    self.heartbeat = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
    dispatch_source_set_event_handler(self.heartbeat, ^{ [self publishStatus]; });
    [self updateTimer];
    dispatch_resume(self.timer);
    dispatch_resume(self.heartbeat);
    [self createService];
}

// MARK: - HIDVirtualEventServiceDelegate selectors

- (id)propertyForKey:(NSString *)key forService:(id)service {
    return self.properties[key];
}

- (BOOL)setProperty:(id)value forKey:(NSString *)key forService:(id)service {
    if (service != self.service)
        return NO;
    if ([key isEqualToString:@"ReportInterval"]) {
        self.interval = VPhoneHingeInterval(value);
        self.properties[key] = @(self.interval);
        [self updateHeartbeat];
        [self publishStatus];
        return YES;
    }
    if ([key isEqualToString:@"BatchInterval"])
        return YES; // No FIFO: samples are delivered as they are made.
    return NO;
}

- (id)copyEventMatching:(NSDictionary *)matching forService:(id)service {
    return nil; // The relay only consumes events as they are dispatched.
}

- (BOOL)setOutputEvent:(id)event forService:(id)service {
    return NO;
}

- (void)notification:(NSInteger)type withProperty:(NSDictionary *)property forService:(id)service {
    if (service != self.service)
        return;
    if (type == 10) { // HIDVirtualServiceNotificationTypeEnumerated
        self.enumerated = YES;
        self.lastError = nil;
        NSLog(@"[vphone-hinge] HID service enumerated: %llu", self.service.serviceID);
        if (self.state.enabled || self.clientControls > 0) {
            [self dispatchSample];
            [self dispatchOrientation];
        } else {
            [self publishLatestAngle:self.currentAngle velocity:0
                               state:VPhoneHingeStateForAngle(self.currentAngle) phase:0];
        }
    } else if (type == 11 && !self.cancelling) { // Terminated or reset
        self.enumerated = NO;
        self.cancelling = YES;
        self.lastError = @"HID service terminated; waiting to register again";
        [self.service cancel];
    }
    [self updateTimer];
    [self publishStatus];
}
@end

__attribute__((constructor)) static void VPhoneHingeStart(void) {
    // Only a foldable has a hinge to set; vphoned follows DeviceHub's controls
    // on the same product.
    char product[64] = {0};
    size_t size = sizeof(product);
    BOOL foldable = sysctlbyname("hw.machine", product, &size, NULL, 0) == 0 && strcmp(product, "iPhone19,4") == 0;
    if (!foldable)
        return;
    if (strcmp(getprogname(), "locationd") == 0) {
        BOOL installed = VPhoneHingeInstallRelayResend(NSClassFromString(@"CMDeviceStateRelayManager"),
                                                       NSClassFromString(@"CMAngleInterpolator"));
        NSLog(@"[vphone-hinge] relay resends an unchanged angle: %@", installed ? @"yes" : @"no, not 27.2's relay");
        return;
    }
    // Only backboardd creates the HID service. Starting asynchronously avoids
    // calling the HID server while its daemon is still running image
    // constructors.
    if (strcmp(getprogname(), "backboardd") != 0)
        return;
    static VPhoneHingeProvider *provider;
    provider = [VPhoneHingeProvider new];
    provider.queue = dispatch_queue_create("com.vphone.motion.hinge", DISPATCH_QUEUE_SERIAL);
    VPhoneHingeClientProvider = provider;
    provider.clientDispatch = VPhoneHingeAcceptClientDispatches();
    NSLog(@"[vphone-hinge] client hinge values: %@", provider.clientDispatch);
    dispatch_async(provider.queue, ^{ [provider start]; });
}
