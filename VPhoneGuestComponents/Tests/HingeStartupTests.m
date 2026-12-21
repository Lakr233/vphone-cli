// Exercise the provider's startup order with a saved configuration, without
// touching the host's preferences, notifications or HID services.
#import <Foundation/Foundation.h>
#include <assert.h>
#include <dlfcn.h>
#include <notify.h>
#include "../MISFix/MISFixDetour.h"

static NSDictionary *savedConfiguration;
static dispatch_semaphore_t repeatedSample;
static void unexpectedHIDCall(void) { abort(); }
static void *fixtureLibrary(void) { return (void *)unexpectedHIDCall; }

@interface FixtureHIDService : NSObject
- (BOOL)dispatchEvent:(id)event;
@end
@implementation FixtureHIDService
- (BOOL)dispatchEvent:(id)event { abort(); }
@end

static void checkTimer(dispatch_source_t timer, dispatch_time_t start, uint64_t interval, uint64_t leeway) {
    assert(timer && "stored configuration must not schedule a timer before creation");
    dispatch_source_set_timer(timer, start, interval, leeway);
}

#define dispatch_source_set_timer checkTimer
#define CFPreferencesSynchronize(...) ((void)0)
#define CFPreferencesCopyValue(key, ...) CFBridgingRetain(CFEqual(key, CFSTR(VP_HINGE_CONFIGURATION)) ? savedConfiguration : nil)
#define CFPreferencesSetValue(key, value, ...) ((void)(value))
#define notify_register_check(...) NOTIFY_STATUS_FAILED
#define notify_register_dispatch(...) NOTIFY_STATUS_OK
#define dlopen(path, flags) fixtureLibrary()
#define dlsym(handle, symbol) (handle)
#define NSClassFromString(name) [FixtureHIDService class]
#define MISFixDetour(label, target, replacement, original) ((void)(replacement), abort(), MISFixDetourOK)
#define MISFixDetourDescribe(result) "unexpected detour"
#include "../Hinge/libvphonehinge.m"

@interface StartupProvider : VPhoneHingeProvider
@property (nonatomic) unsigned samples;
@end
@implementation StartupProvider
- (void)readConfiguration {
    assert(!self.timer && !self.heartbeat);
    [super readConfiguration];
}
- (void)createService {
    assert(self.timer && self.heartbeat);
    assert(self.state.enabled && self.currentAngle == 100 && !self.lastError);
    [self notification:10 withProperty:@{} forService:self.service];
}
- (void)dispatchOrientation {}
- (void)dispatchSample {
    assert(self.currentAngle == 100);
    // Enumeration sends once synchronously. The armed timer sends again.
    if (++self.samples == 2) dispatch_semaphore_signal(repeatedSample);
}
@end

int main(void) {
    @autoreleasepool {
        savedConfiguration = @{@"enabled": @YES, @"angle": @100};
        repeatedSample = dispatch_semaphore_create(0);
        StartupProvider *provider = [StartupProvider new];
        provider.queue = dispatch_queue_create("vphone.test.hinge", DISPATCH_QUEUE_SERIAL);
        dispatch_sync(provider.queue, ^{ [provider start]; });
        assert(dispatch_semaphore_wait(repeatedSample, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        dispatch_sync(provider.queue, ^{
            dispatch_source_cancel(provider.timer);
            dispatch_source_cancel(provider.heartbeat);
            provider.timer = provider.heartbeat = nil;
        });
        puts("Hinge startup: restored angle before timer creation and republished after enumeration");
    }
}
