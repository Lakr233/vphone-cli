// HingeTests.m — the hinge angle transport, and the host-control events.
//
// On a Mac, IOKit answers IOCFSerialize, IOCFUnserializeWithSize and
// IOHIDEventCreateVendorDefinedEvent as the guest's does, so a host-control
// dictionary is checked to fit locationd's 256-byte limit, to read back the
// way locationd parses it, and to land in a vendor-defined event on the
// host-control usage. A client's dispatched event is read back the way
// backboardd's hinge takes it: DeviceHub's slider only. Where a function is
// absent the event checks are skipped; the transport checks always run.
#import "../Hinge/VPhoneHingeClientDispatch.h"
#import "../Hinge/VPhoneHingeHID.h"
#import "../Hinge/VPhoneHingeRelayResend.h"
#import "../Hinge/VPhoneHingeState.h"
#include <assert.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <stdio.h>

// Stand-ins for the relay of iOS 27.2 and later and its interpolator, recording
// what reaches each, and for 27.1's relay, which has neither an angle nor an
// interpolator. The interpolator has Apple's name, the relay has one that no
// release uses.
@interface CMAngleInterpolator : NSObject
@property (nonatomic, strong) NSMutableArray<NSArray<NSNumber *> *> *calls;
@end
@implementation CMAngleInterpolator
- (instancetype)init {
    self = [super init];
    _calls = [NSMutableArray array];
    return self;
}
- (void)interpolateToAngle:(float)angle duration:(double)duration {
    [self.calls addObject:@[@(angle), @(duration)]];
}
@end

@interface VPhoneTestRelay : NSObject
@property (nonatomic, strong) NSNumber *effectiveAngle;
@property (nonatomic, strong) CMAngleInterpolator *interpolator;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *fed;
@end
@implementation VPhoneTestRelay
- (instancetype)init {
    self = [super init];
    _interpolator = [CMAngleInterpolator new];
    _fed = [NSMutableArray array];
    return self;
}
- (void)_feedAngleUpdate:(NSNumber *)angle {
    [self.fed addObject:angle];
}
@end

@interface VPhoneTestOlderRelay : NSObject
@end
@implementation VPhoneTestOlderRelay
- (void)_feedAngleUpdate:(NSNumber *)angle {
}
@end

// Relays whose methods have the names but another interface.
@interface VPhoneTestFloatRelay : NSObject
@property (nonatomic, strong) NSNumber *effectiveAngle;
@property (nonatomic, strong) CMAngleInterpolator *interpolator;
@end
@implementation VPhoneTestFloatRelay
- (void)_feedAngleUpdate:(float)angle {
}
@end

@interface VPhoneTestFloatInterpolator : NSObject
@end
@implementation VPhoneTestFloatInterpolator
- (void)interpolateToAngle:(float)angle duration:(float)duration {
}
@end

/// A relay outside this image, so that the search in the image does not see it:
/// one that holds an angle, or one with an interpolator declared as `type`.
static const char *VPhoneTestMakeRelay(const char *name, BOOL holdsAngle, const char *type) {
    Class cls = objc_allocateClassPair(NSObject.class, name, 0);
    IMP none = imp_implementationWithBlock(^id(__unused id relay) { return nil; });
    class_addMethod(cls, @selector(_feedAngleUpdate:), imp_implementationWithBlock(^(__unused id relay, __unused id angle){}), "v@:@");
    if (holdsAngle)
        class_addMethod(cls, @selector(effectiveAngle), none, "@@:");
    if (type) {
        class_addMethod(cls, @selector(interpolator), none, "@@:");
        objc_property_attribute_t attribute = {"T", type};
        class_addProperty(cls, "interpolator", &attribute, 1);
    }
    objc_registerClassPair(cls);
    return name;
}

static NSString *VPhoneTestInstall(NSArray<NSString *> *names) {
    const char *list[8] = {0};
    for (NSUInteger index = 0; index < names.count; index++)
        list[index] = names[index].UTF8String;
    return VPhoneHingeInstallRelayResend(list, (unsigned)names.count);
}

int main(void) {
    @autoreleasepool {
        VPhoneHingeState state;
        NSDictionary *sample = @{
            @"enabled": @YES, @"angle": @90.0,
            @"sweep": @YES, @"duration_ms": @-1.0, @"profile": @0,
        };
        // The transport is a property list, including a real Boolean. Test
        // after serialization, as cfprefsd crosses a process boundary.
        NSData *wire = [NSPropertyListSerialization dataWithPropertyList:sample
                                     format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
        id decoded = [NSPropertyListSerialization propertyListWithData:wire options:0 format:nil error:nil];
        assert(VPhoneHingeDecode(decoded, &state));
        assert(state.enabled && state.sweep && state.angle == 90.0);
        assert(state.durationMs == -1.0 && state.profile == 0);
        assert([VPhoneHingeEncode(state) isEqual:sample]);

        // An instant set carries no sweep.
        NSDictionary *instant = @{@"enabled": @YES, @"angle": @180.0};
        NSData *instantWire = [NSPropertyListSerialization dataWithPropertyList:instant
                                     format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
        id instantRead = [NSPropertyListSerialization propertyListWithData:instantWire options:0 format:nil error:nil];
        assert(VPhoneHingeDecode(instantRead, &state));
        assert(state.enabled && !state.sweep && state.angle == 180.0 && state.profile == 0);

        NSMutableDictionary *closed = [sample mutableCopy];
        closed[@"angle"] = @0.0;
        assert(VPhoneHingeDecode(closed, &state) && state.angle == 0.0);
        closed[@"angle"] = @180.0;
        assert(VPhoneHingeDecode(closed, &state) && state.angle == 180.0);
        closed[@"duration_ms"] = @0.0;
        assert(VPhoneHingeDecode(closed, &state) && state.durationMs == 0.0);
        closed[@"profile"] = @1;
        assert(VPhoneHingeDecode(closed, &state) && state.profile == 1);
        NSMutableDictionary *disabled = [sample mutableCopy];
        disabled[@"enabled"] = @NO;
        assert(VPhoneHingeDecode(disabled, &state) && !state.enabled && state.angle == 90.0);

        for (id invalid in @[@YES, @"90", NSNull.null, @(NAN), @(INFINITY), @-0.5, @180.5]) {
            NSMutableDictionary *bad = [sample mutableCopy];
            bad[@"angle"] = invalid;
            assert(!VPhoneHingeDecode(bad, &state));
            assert(!state.enabled && state.angle == 0);
        }
        for (NSString *key in @[@"enabled", @"angle"]) {
            NSMutableDictionary *bad = [sample mutableCopy];
            [bad removeObjectForKey:key];
            assert(!VPhoneHingeDecode(bad, &state));
        }
        // The optional sweep fields reject malformed values: a profile that
        // is not one of the two, a boolean duration, an out-of-range
        // duration.
        for (id invalid in @[@2, @YES]) {
            NSMutableDictionary *bad = [sample mutableCopy];
            bad[@"profile"] = invalid;
            assert(!VPhoneHingeDecode(bad, &state));
        }
        for (id invalid in @[@YES, @-2, @10001]) {
            NSMutableDictionary *bad = [sample mutableCopy];
            bad[@"duration_ms"] = invalid;
            assert(!VPhoneHingeDecode(bad, &state));
        }
        // The host controls' orientation: 1–6, 0 leaving it, absent as 0;
        // encoded only when given, so an angle-only request round-trips.
        NSMutableDictionary *oriented = [sample mutableCopy];
        oriented[@"orientation"] = @3;
        assert(VPhoneHingeDecode(oriented, &state) && state.orientation == 3);
        assert([VPhoneHingeEncode(state) isEqual:oriented]);
        assert(VPhoneHingeDecode(sample, &state) && state.orientation == 0);
        for (id invalid in @[@7, @-1, @1.5, @YES, @"portrait"]) {
            NSMutableDictionary *bad = [sample mutableCopy];
            bad[@"orientation"] = invalid;
            assert(!VPhoneHingeDecode(bad, &state));
        }
        // A quiet update: a boolean, absent as no, encoded only when set.
        NSMutableDictionary *quiet = [sample mutableCopy];
        quiet[@"quiet"] = @YES;
        assert(VPhoneHingeDecode(quiet, &state) && state.quiet);
        assert([VPhoneHingeEncode(state) isEqual:quiet]);
        assert(VPhoneHingeDecode(sample, &state) && !state.quiet);
        for (id invalid in @[@1, @"yes"]) {
            NSMutableDictionary *bad = [sample mutableCopy];
            bad[@"quiet"] = invalid;
            assert(!VPhoneHingeDecode(bad, &state));
        }
        assert(!VPhoneHingeDecode(@"flat", &state));
        assert(VPhoneHingeInterval(nil) == 0);
        assert(VPhoneHingeInterval(@YES) == 0);
        assert(VPhoneHingeInterval(@0) == 0);
        assert(VPhoneHingeInterval(@(-5)) == 0);
        assert(VPhoneHingeInterval(@(4000.5)) == 5000);
        assert(VPhoneHingeInterval(@(16000)) == 16000);
        assert(VPhoneHingeInterval(@(2e9)) == 1000000);

        // Shared hinge state thresholds and 64-bit notify sample/ack packers.
        assert(VPhoneHingeStateForAngle(0.0) == 1);
        assert(VPhoneHingeStateForAngle(4.99) == 1);
        assert(VPhoneHingeStateForAngle(5.0) == 2);
        assert(VPhoneHingeStateForAngle(100.0) == 2);
        assert(VPhoneHingeStateForAngle(169.99) == 2);
        assert(VPhoneHingeStateForAngle(170.0) == 3);
        assert(VPhoneHingeStateForAngle(180.0) == 3);

        VPhoneHingeLiveSample unpacked = {0};
        assert(!VPhoneHingeSampleUnpack(0, &unpacked));
        VPhoneHingeLiveSample packedIn = {
            .enabled = YES, .enumerated = YES, .phase = 2, .state = 2,
            .orientation = 3, .angle = 123.45, .velocity = -245.67,
        };
        uint64_t packedWord = VPhoneHingeSamplePack(packedIn);
        assert(VPhoneHingeSampleUnpack(packedWord, &unpacked));
        assert(unpacked.enabled && unpacked.enumerated);
        assert(unpacked.phase == 2 && unpacked.state == 2 && unpacked.orientation == 3);
        assert(fabs(unpacked.angle - 123.45) < 0.011);
        assert(fabs(unpacked.velocity - (-245.67)) < 0.011);

        int32_t ackPid = 0;
        double ackAngle = 0;
        uint16_t ackGen = 0;
        uint64_t ackWord = VPhoneHingeAckPack(4242, 100.25, 19);
        assert(VPhoneHingeAckUnpack(ackWord, &ackPid, &ackAngle, &ackGen));
        assert(ackPid == 4242 && fabs(ackAngle - 100.25) < 0.011 && ackGen == 19);
        assert(!VPhoneHingeAckUnpack(0, &ackPid, &ackAngle, &ackGen));

        // Only the class that takes an angle as an object and has the last one
        // and an interpolator is a relay. 27.1's has neither.
        unsigned classCount = 0;
        const char **classNames = objc_copyClassNamesForImage(_dyld_get_image_name(0), &classCount);
        assert(classCount >= 5);
        assert([VPhoneHingeRelays(classNames, classCount, VPhoneHingeRelaySkipsEqual) isEqual:@[VPhoneTestRelay.class]]);
        assert([VPhoneHingeRelays(classNames, classCount, VPhoneHingeRelaySendsAll) isEqual:@[VPhoneTestOlderRelay.class]]);
        assert(VPhoneHingeRelays(NULL, 0, VPhoneHingeRelaySkipsEqual).count == 0);
        free(classNames);

        // Nothing changes where the relay is absent, ambiguous or different, and
        // only a relay that was found and holds no angle is said to need nothing.
        IMP feed = [VPhoneTestRelay instanceMethodForSelector:@selector(_feedAngleUpdate:)];
        VPhoneTestMakeRelay("VPhoneTestAngleRelay", YES, NULL);
        VPhoneTestMakeRelay("VPhoneTestUntypedRelay", YES, "@");
        VPhoneTestMakeRelay("VPhoneTestUnknownRelay", YES, "@\"VPhoneTestNoSuchClass\"");
        VPhoneTestMakeRelay("VPhoneTestFloatStepRelay", YES, "@\"VPhoneTestFloatInterpolator\"");
        assert([VPhoneTestInstall(@[@"VPhoneTestOlderRelay"])
            isEqual:@"not needed, VPhoneTestOlderRelay sends every angle"]);
        assert([VPhoneTestInstall(@[]) hasPrefix:@"MISSING, 0 classes"]);
        assert([VPhoneTestInstall(@[@"VPhoneTestNoSuchRelay", @"CMAngleInterpolator"]) hasPrefix:@"MISSING, 0 classes"]);
        assert([VPhoneTestInstall(@[@"VPhoneTestAngleRelay"]) hasPrefix:@"MISSING, 0 classes"]);
        assert([VPhoneTestInstall(@[@"VPhoneTestFloatRelay"]) hasPrefix:@"MISSING, 0 classes"]);
        assert([VPhoneTestInstall(@[@"VPhoneTestRelay", @"VPhoneTestUntypedRelay"]) hasPrefix:@"MISSING, 2 classes"]);
        for (NSString *name in @[@"VPhoneTestUntypedRelay", @"VPhoneTestUnknownRelay", @"VPhoneTestFloatStepRelay"]) {
            NSString *miss = [NSString stringWithFormat:@"MISSING, the angle interpolator of %@ has another interface", name];
            assert([VPhoneTestInstall(@[name]) isEqual:miss]);
        }
        assert([VPhoneTestRelay instanceMethodForSelector:@selector(_feedAngleUpdate:)] == feed);

        assert([VPhoneHingeFindAndInstallRelayResend() isEqual:@"installed in VPhoneTestRelay"]);
        assert(VPhoneHingeRelayFeed == feed);
        // A second run must not store the hook as its own original.
        assert([VPhoneHingeFindAndInstallRelayResend() isEqual:@"already installed"]);
        assert(VPhoneHingeRelayFeed == feed);
        VPhoneTestRelay *relay = [VPhoneTestRelay new];
        // Before the relay has an angle, and for a different one, its own path.
        [relay _feedAngleUpdate:@180];
        relay.effectiveAngle = @(180.0f);
        [relay _feedAngleUpdate:@100];
        assert([relay.fed isEqual:(@[@180, @100])] && relay.interpolator.calls.count == 0);
        // The angle it holds: one step to it, with no duration.
        [relay _feedAngleUpdate:@180];
        assert(relay.fed.count == 2 && [relay.interpolator.calls isEqual:(@[@[@180.0f, @0.0]])]);

        void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW | RTLD_LOCAL);
        VPhoneHingeSerializer serialize = (VPhoneHingeSerializer)dlsym(iokit, "IOCFSerialize");
        CFTypeRef (*unserialize)(const char *, size_t, CFAllocatorRef, uint32_t, CFStringRef *) =
            dlsym(iokit, "IOCFUnserializeWithSize");
        VPhoneHingeVendorEventFactory factory =
            (VPhoneHingeVendorEventFactory)dlsym(iokit, "IOHIDEventCreateVendorDefinedEvent");
        if (!serialize || !unserialize || !factory) {
            printf("IOKit host-control functions unavailable here; transport checks only\n");
            printf("hinge tests passed\n");
            return 0;
        }
        // The longest dictionaries the provider sends.
        NSArray *controls = @[
            @{@"source": @"hinge-slider-control", @"type": @"range", @"value": @180L},
            @{@"source": @"orientation-picker-control", @"type": @"enum", @"value": @"landscape-right"},
        ];
        for (NSDictionary *control in controls) {
            NSData *data = CFBridgingRelease(serialize((__bridge CFTypeRef)control, 0));
            assert(data.length > 0 && data.length <= VP_HOST_CONTROLS_MAX_DATA);
            id read = CFBridgingRelease(unserialize(data.bytes, data.length, NULL, 0, NULL));
            assert([read isEqual:control]);
            id event = CFBridgingRelease(factory(NULL, mach_absolute_time(), VP_HOST_CONTROLS_USAGE_PAGE,
                                                 VP_HOST_CONTROLS_USAGE, 0, data.bytes, (long)data.length, 0));
            assert(event);
            // The description is column-formatted; collapse the runs of
            // spaces before matching, so a wider label column still passes.
            NSArray *fields = [[event description] componentsSeparatedByCharactersInSet:
                               [NSCharacterSet whitespaceCharacterSet]];
            NSString *flat = [[fields filteredArrayUsingPredicate:
                               [NSPredicate predicateWithFormat:@"length > 0"]] componentsJoinedByString:@" "];
            assert([flat localizedCaseInsensitiveContainsString:@"VendorDefined"]);
        }

        // A client's dispatch, as IOHIDEventSystemClientDispatchEvent sends
        // it: the event's data in a binary property list, the buffer the HID
        // server function receives.
        CFDataRef (*eventData)(CFAllocatorRef, CFTypeRef) = dlsym(iokit, "IOHIDEventCreateDataInternal");
        VPhoneHingeEventReader reader = {
            dlsym(iokit, "IOCFUnserializeBinary"), dlsym(iokit, "IOHIDEventCreateWithDataInternal"),
            dlsym(iokit, "IOHIDEventGetType"), dlsym(iokit, "IOHIDEventGetIntegerValue"),
            dlsym(iokit, "IOHIDEventGetDataValue"),
        };
        if (!eventData || !reader.unserializeBinary || !reader.createEventWithData || !reader.eventType ||
            !reader.eventInteger || !reader.eventData) {
            printf("IOKit event data functions unavailable here; client dispatch checks skipped\n");
            printf("hinge tests passed\n");
            return 0;
        }
        NSData * (^dispatched)(NSDictionary *, uint32_t) = ^NSData *(NSDictionary *control, uint32_t page) {
            NSData *payload = CFBridgingRelease(serialize((__bridge CFTypeRef)control, 1));
            id event = CFBridgingRelease(factory(NULL, mach_absolute_time(), page, VP_HOST_CONTROLS_USAGE, 0,
                                                 payload.bytes, (long)payload.length, 0));
            NSData *data = CFBridgingRelease(eventData(NULL, (__bridge CFTypeRef)event));
            NSData *wire = [NSPropertyListSerialization dataWithPropertyList:data
                                     format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
            assert(wire.length <= VP_HINGE_CLIENT_EVENT_MAX_DATA);
            return wire;
        };
        // WebDriverAgent's payload: DeviceHub's slider, value a double.
        NSDictionary *slider = @{
            @"provider": @"com.apple.Virtualization.VirtualMachines", @"source": @"hinge-slider-control",
            @"type": @"range", @"value": @120.0,
        };
        double parsedAngle = -1;
        assert(VPhoneHingeClientSliderEventAngle(dispatched(slider, VP_HOST_CONTROLS_USAGE_PAGE), &reader, &parsedAngle));
        assert(fabs(parsedAngle - 120.0) < 0.001);
        assert(VPhoneHingeClientSliderEvent(dispatched(slider, VP_HOST_CONTROLS_USAGE_PAGE), &reader));
        assert(!VPhoneHingeClientSliderEvent(dispatched(slider, 0xff00), &reader));
        NSArray *refused = @[
            @{@"source": @"hinge-slider-control", @"type": @"range", @"value": @120},
            @{@"provider": @"com.apple.Virtualization.VirtualMachines", @"source": @"orientation-picker-control",
              @"type": @"enum", @"value": @"portrait"},
        ];
        for (NSDictionary *control in refused)
            assert(!VPhoneHingeClientSliderEvent(dispatched(control, VP_HOST_CONTROLS_USAGE_PAGE), &reader));
        for (id value in @[@-1, @181, @YES, @"120"]) {
            NSMutableDictionary *bad = [slider mutableCopy];
            bad[@"value"] = value;
            assert(!VPhoneHingeClientSliderEvent(dispatched(bad, VP_HOST_CONTROLS_USAGE_PAGE), &reader));
        }
        printf("hinge tests passed\n");
        return 0;
    }
}
