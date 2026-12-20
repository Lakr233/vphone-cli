#import "VPhoneAltimeterState.h"
#import <CoreMotion/CoreMotion.h>
#include <assert.h>
#include <notify.h>

static int token, starts, stops;
static _Atomic(CMAuthorizationStatus) status = CMAuthorizationStatusAuthorized;

@interface VPhoneTestAltimeter : NSObject
@end

@implementation VPhoneTestAltimeter
+ (BOOL)isRelativeAltitudeAvailable { return NO; }
+ (CMAuthorizationStatus)authorizationStatus { return status; }
- (void)startRelativeAltitudeUpdatesToQueue:(NSOperationQueue *)queue
                               withHandler:(void (^)(id, NSError *))handler { starts++; }
- (void)stopRelativeAltitudeUpdates { stops++; }
@end

static void publish(BOOL enabled, double pressure) {
    uint64_t bits = VPhonePressurePack((VPhonePressure){enabled, pressure});
    assert(notify_set_state(token, bits) == NOTIFY_STATUS_OK);
    assert(notify_post(VP_PRESSURE_NOTIFICATION) == NOTIFY_STATUS_OK);
}

static void waitSample(dispatch_semaphore_t signal) {
    assert(!dispatch_semaphore_wait(signal, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)));
}

static void testInvalidSample(double pressure, double metres, double timestamp) {
    id sample = [NSClassFromString(@"VPhoneAltitudeSample") new];
    assert(sample);
    [sample setValue:@(pressure) forKey:@"hpa"];
    [sample setValue:@(metres) forKey:@"metres"];
    [sample setValue:@(timestamp) forKey:@"sampleTime"];
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:sample requiringSecureCoding:YES error:nil];
    assert(data);
    assert(![NSKeyedUnarchiver unarchivedObjectOfClass:[sample class] fromData:data error:nil]);
}

static void testLifecycle(void) {
    VPhoneTestAltimeter *manager = [VPhoneTestAltimeter new];
    NSOperationQueue *queue = [NSOperationQueue new];
    dispatch_semaphore_t signal = dispatch_semaphore_create(0);
    void (^handler)(id, NSError *) = ^(id sample, NSError *error) {
        dispatch_semaphore_signal(signal);
    };
    [manager stopRelativeAltitudeUpdates];
    assert(starts == 0 && stops == 0);

    publish(YES, 1013.25);
    [manager startRelativeAltitudeUpdatesToQueue:queue withHandler:handler];
    waitSample(signal);
    [manager stopRelativeAltitudeUpdates];
    [manager stopRelativeAltitudeUpdates];
    assert(starts == 0 && stops == 0);

    publish(NO, 1013.25);
    [manager startRelativeAltitudeUpdatesToQueue:queue withHandler:handler];
    assert(starts == 1 && stops == 0);
    publish(YES, 1013.25);
    [manager startRelativeAltitudeUpdatesToQueue:queue withHandler:handler];
    assert(starts == 1 && stops == 1);
    waitSample(signal);
    [manager stopRelativeAltitudeUpdates];
    assert(starts == 1 && stops == 1);
    publish(NO, 1013.25);
    // Race the first session lookup and subsequent native starts/stops.
    VPhoneTestAltimeter *shared = [VPhoneTestAltimeter new];
    dispatch_group_t group = dispatch_group_create();
    for (int i = 0; i < 64; i++) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            [shared startRelativeAltitudeUpdatesToQueue:queue withHandler:handler];
            [shared stopRelativeAltitudeUpdates];
        });
    }
    assert(!dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
    assert(starts == 65 && stops == 65);
    starts = stops = 0;
}

int main(void) {
    @autoreleasepool {
        assert(!VPhonePressureDecode(@{@"enabled": @YES, @"pressure_hpa": @299}).enabled);
        assert(!VPhonePressureDecode(@{@"enabled": @1, @"pressure_hpa": @900}).enabled);
        assert(!VPhonePressureUnpack(UINT64_MAX).enabled);
        assert(!VPhonePressureValid(NAN) && !VPhonePressureValid(INFINITY));
        assert(notify_register_check(VP_PRESSURE_NOTIFICATION, &token) == NOTIFY_STATUS_OK);
        publish(NO, 1013.25);
        VPhoneAltimeterInstall();
        testInvalidSample(299, 0, 1);
        testInvalidSample(1101, 0, 1);
        testInvalidSample(1013.25, NAN, 1);
        testInvalidSample(1013.25, 0, INFINITY);
        testLifecycle();
        assert(!VPhoneTestAltimeter.isRelativeAltitudeAvailable);
        VPhoneTestAltimeter *a = [VPhoneTestAltimeter new], *b = [VPhoneTestAltimeter new];
        NSOperationQueue *queue = [NSOperationQueue new];
        dispatch_semaphore_t signal = dispatch_semaphore_create(0);
        __block double metres, kPa;
        void (^receive)(id, NSError *) = ^(id sample, NSError *error) {
            assert(!error && NSOperationQueue.currentQueue == queue);
            assert([sample description].length && [[sample valueForKey:@"timestamp"] doubleValue] > 0);
            NSData *data = [NSKeyedArchiver archivedDataWithRootObject:[sample copy]
                                                requiringSecureCoding:YES error:nil];
            id decoded = [NSKeyedUnarchiver unarchivedObjectOfClass:[sample class] fromData:data error:nil];
            assert(decoded);
            metres = [[decoded valueForKey:@"relativeAltitude"] doubleValue];
            kPa = [[decoded valueForKey:@"pressure"] doubleValue];
            dispatch_semaphore_signal(signal);
        };
        [a startRelativeAltitudeUpdatesToQueue:queue withHandler:receive];
        [a stopRelativeAltitudeUpdates];
        publish(YES, 1013.25);
        assert(VPhoneTestAltimeter.isRelativeAltitudeAvailable);
        status = CMAuthorizationStatusDenied;
        [a startRelativeAltitudeUpdatesToQueue:queue withHandler:receive];
        [a stopRelativeAltitudeUpdates];
        assert(starts == 2 && stops == 2);
        status = CMAuthorizationStatusNotDetermined;
        [a startRelativeAltitudeUpdatesToQueue:queue withHandler:receive];
        waitSample(signal);
        assert(metres == 0 && kPa == 101.325 && starts == 2);
        [a stopRelativeAltitudeUpdates];
        status = CMAuthorizationStatusAuthorized;
        [a startRelativeAltitudeUpdatesToQueue:queue withHandler:receive];
        waitSample(signal);
        assert(metres == 0 && kPa == 101.325);
        publish(YES, 898.75);
        waitSample(signal);
        assert(fabs(metres - 1000) < 1 && kPa == 89.875);
        [b startRelativeAltitudeUpdatesToQueue:queue withHandler:receive];
        waitSample(signal);
        assert(metres == 0);
        [b stopRelativeAltitudeUpdates];
        publish(NO, 1013.25);
        assert(dispatch_semaphore_wait(signal, dispatch_time(DISPATCH_TIME_NOW, 1200 * NSEC_PER_MSEC)));
        publish(YES, 1100);
        waitSample(signal);
        assert(metres < -600 && kPa == 110);
        [a stopRelativeAltitudeUpdates];
        [a startRelativeAltitudeUpdatesToQueue:queue withHandler:receive];
        waitSample(signal);
        assert(metres == 0 && starts == 2);
        [a stopRelativeAltitudeUpdates];
        [queue waitUntilAllOperationsAreFinished];

        // A suspended consumer must not accumulate ticks or receive a stale
        // sample after stop. Check authorization at delivery, too.
        for (int attempt = 0; attempt < 2; attempt++) {
            queue.suspended = YES;
            [a startRelativeAltitudeUpdatesToQueue:queue withHandler:receive];
            for (int i = 0; i < 200 && !queue.operationCount; i++)
                [NSThread sleepForTimeInterval:0.01];
            assert(queue.operationCount == 1);
            if (attempt == 0) {
                [NSThread sleepForTimeInterval:1.2];
                assert(queue.operationCount == 1);
                [a stopRelativeAltitudeUpdates];
            } else {
                status = CMAuthorizationStatusRestricted;
            }
            queue.suspended = NO;
            [queue waitUntilAllOperationsAreFinished];
            assert(dispatch_semaphore_wait(signal, DISPATCH_TIME_NOW) != 0);
            if (attempt == 1) [a stopRelativeAltitudeUpdates];
        }
        notify_cancel(token);
        NSLog(@"Altimeter tests passed");
    }
}
