// Compile the actual extraction helper so malformed private-API responses are
// exercised without depending on FrontBoard being present on the test host.
#import "../Native/vphoned_display.m"
#include <stdio.h>
#include <stdlib.h>

@interface VPTestScene : NSObject
@end
@implementation VPTestScene
- (id)bundleIdentifier { return @"com.example.reader"; }
- (id)identifier { return @"reader-scene"; }
- (CGRect)frame { return CGRectMake(0, 0, 951, 669); }
- (CGRect)referenceFrame { return CGRectMake(0, 0, 669, 951); }
@end

@interface VPTestOwner : NSObject
@property(nonatomic, strong) id value;
@property(nonatomic) BOOL throws;
@end
@implementation VPTestOwner
- (id)bundleIdentifier {
    if (self.throws) [NSException raise:@"OwnerUnavailable" format:@"Owner lookup failed"];
    return self.value;
}
@end

@interface VPTestWrongOwnerABI : NSObject
@end
@implementation VPTestWrongOwnerABI
- (int)bundleIdentifier { return 42; }
@end

@interface VPTestLayout : NSObject
@property(nonatomic, copy) NSArray *elements;
@property(nonatomic) CGRect bounds;
@property(nonatomic) NSUInteger displayId;
@property(nonatomic) NSUInteger displayType;
@property(nonatomic) NSUInteger metadataReads;
@end
@implementation VPTestLayout
- (NSString *)name {
    self.metadataReads++;
    return @"test";
}
@end

static void checkDisplayInventory(void) {
    VPTestLayout *panel = [VPTestLayout new];
    panel.displayId = 12;
    panel.bounds = CGRectMake(0, 0, 951, 669);
    VPTestLayout *wireless = [VPTestLayout new];
    wireless.displayType = 2;
    NSArray *displays = @[panel, wireless, [NSObject new]];
    NSMutableDictionary *failures = [NSMutableDictionary dictionary];
    NSArray *first = vpLayoutInventory(displays, YES, YES, failures);
    if (first.count != 3 || panel.metadataReads || wireless.metadataReads
        || [first[0][@"displayId"] intValue] != 12 || [first[0][@"bounds"][@"width"] doubleValue] != 951
        || [first[1][@"displayType"] intValue] != 2 || ![first[1][@"empty_bounds"] boolValue]
        || first[2][@"empty_bounds"]) exit(EXIT_FAILURE);
    panel.displayId = 13;
    NSArray *second = vpLayoutInventory(displays, YES, YES, failures);
    if ([second[0][@"displayId"] intValue] != 13 || [first[0][@"displayId"] intValue] != 12) exit(EXIT_FAILURE);
    NSArray *diagnostic = vpLayoutInventory(displays, NO, NO, failures);
    if (![diagnostic[0][@"name"] isEqualToString:@"test"] || diagnostic[1][@"empty_bounds"]) exit(EXIT_FAILURE);
}

static void checkOwner(id owner, BOOL expectedAvailable) {
    VPTestLayout *layout = [VPTestLayout new];
    // The known scene comes first: rejecting the second owner must discard
    // this otherwise usable partial result, not declare it unique.
    layout.elements = @[[VPTestScene new], owner];
    NSMutableDictionary *row = [NSMutableDictionary dictionary];
    vpLayoutApplicationScenes(layout, @"com.example.reader", row, [NSMutableDictionary dictionary]);
    for (NSString *key in @[@"elements_available", @"elements_truncated"]) {
        if (!row[key] || CFGetTypeID((__bridge CFTypeRef)row[key]) != CFBooleanGetTypeID()) {
            fprintf(stderr, "%s must be a CFBoolean, not a boxed C integer\n", key.UTF8String);
            exit(EXIT_FAILURE);
        }
    }
    BOOL available = [row[@"elements_available"] boolValue];
    NSArray *scenes = row[@"application_scenes"];
    if (available != expectedAvailable
        || (expectedAvailable ? scenes.count != 1 : scenes != nil)) {
        fprintf(stderr, "scene owner %s: available=%d, published scenes=%s\n",
                class_getName([owner class]), available, scenes.description.UTF8String ?: "none");
        exit(EXIT_FAILURE);
    }
}

@interface VPTestMonitor : NSObject
@property(nonatomic) NSUInteger invalidations;
@end
@implementation VPTestMonitor
- (void)invalidate {
    if (!NSThread.isMainThread) exit(EXIT_FAILURE);
    self.invalidations++;
}
@end

static void checkMonitorLifetime(BOOL confirm, BOOL available) {
    VPTestMonitor *monitor = [VPTestMonitor new];
    @autoreleasepool {
        VPLayoutQuery *query = [VPLayoutQuery new];
        NSMutableDictionary *capture = [@{@"query": query, @"owned_monitor": monitor} mutableCopy];
        NSMutableDictionary *report = [@{@"available": @(available)} mutableCopy];
        __block int completions = 0;
        void (^done)(NSDictionary *) = ^(NSDictionary *value) {
            if ([value[@"available"] boolValue] != available) exit(EXIT_FAILURE);
            completions++;
        };
        vpLayoutFinish(capture, report, done);
        if (completions != 1 || capture[@"owned_monitor"]) exit(EXIT_FAILURE);
        if (!available) {
            if (query.monitor || monitor.invalidations != 1) exit(EXIT_FAILURE);
        } else {
            if (query.monitor != monitor || monitor.invalidations) exit(EXIT_FAILURE);
            if (confirm) {
                capture[@"owned_monitor"] = [query takeMonitor];
                capture[@"confirming"] = @YES;
                vpLayoutFinish(capture, report, done);
                if (completions != 2 || query.monitor || monitor.invalidations != 1) exit(EXIT_FAILURE);
            }
        }
    }
    // A thrown AX query skips confirmation but still owns exactly one cleanup.
    if (monitor.invalidations != 1) exit(EXIT_FAILURE);
}

static void checkIdleReader(void) {
    NSString *bundle = @"com.example.reader";
    VPTestMonitor *a = [VPTestMonitor new];
    vpStoreIdleMonitor(a, bundle, 42);
    if (vpTakeIdleMonitor(bundle, 0) || a.invalidations) exit(EXIT_FAILURE);
    if (vpTakeIdleMonitor(bundle, 42) != a || vpTakeIdleMonitor(bundle, 42)) exit(EXIT_FAILURE);
    vpStoreIdleMonitor(a, bundle, 42);
    if (vpTakeIdleMonitor(bundle, 43) || a.invalidations != 1) exit(EXIT_FAILURE);

    VPTestMonitor *b = [VPTestMonitor new];
    vpStoreIdleMonitor(b, bundle, 42);
    if (vpTakeIdleMonitor(@"com.example.other", 42) || b.invalidations != 1) exit(EXIT_FAILURE);

    VPTestMonitor *c = [VPTestMonitor new], *d = [VPTestMonitor new];
    vpStoreIdleMonitor(c, bundle, 42);
    vpStoreIdleMonitor(d, bundle, 42);
    if (c.invalidations != 1 || d.invalidations) exit(EXIT_FAILURE);
    vpReleaseIdleMonitor();
    if (d.invalidations != 1 || vpTakeIdleMonitor(bundle, 42)) exit(EXIT_FAILURE);

    VPTestMonitor *aborted = [VPTestMonitor new];
    @autoreleasepool {
        VPLayoutQuery *query = [VPLayoutQuery new];
        query.readerPID = 42;
        NSMutableDictionary *capture = [@{@"query": query, @"owned_monitor": aborted, @"confirming": @YES} mutableCopy];
        vpLayoutFinish(capture, [@{@"available": @YES} mutableCopy], ^(NSDictionary *report) {
            if (![report[@"available"] boolValue]) exit(EXIT_FAILURE);
        });
        if (query.monitor != aborted || vpTakeIdleMonitor(bundle, 42)) exit(EXIT_FAILURE);
    }
    if (aborted.invalidations != 1) exit(EXIT_FAILURE);
}

int main(void) {
    @autoreleasepool {
        checkDisplayInventory();
        checkMonitorLifetime(YES, YES);
        checkMonitorLifetime(NO, YES);
        checkMonitorLifetime(NO, NO);
        checkIdleReader();
        VPTestLayout *display = [VPTestLayout new];
        NSMutableDictionary *failures = [NSMutableDictionary dictionary];
        BOOL empty = NO;
        if (vpLayoutRect(display, @"bounds", failures, &empty) || !empty) return EXIT_FAILURE;
        if (vpLayoutRect([NSObject new], @"bounds", failures, &empty) || empty) return EXIT_FAILURE;
        display.bounds = CGRectMake(0, 0, 1179, 2556);
        if (!vpLayoutRect(display, @"bounds", failures, &empty) || empty) return EXIT_FAILURE;

        VPTestOwner *nilOwner = [VPTestOwner new];
        checkOwner(nilOwner, YES);
        VPTestOwner *otherApp = [VPTestOwner new];
        otherApp.value = @"com.example.other";
        checkOwner(otherApp, YES);
        checkOwner([NSObject new], NO);
        checkOwner([VPTestWrongOwnerABI new], NO);
        VPTestOwner *malformed = [VPTestOwner new];
        malformed.value = @42;
        checkOwner(malformed, NO);
        VPTestOwner *overlong = [VPTestOwner new];
        overlong.value = [@"x" stringByPaddingToLength:256 withString:@"x" startingAtIndex:0];
        checkOwner(overlong, NO);
        VPTestOwner *throwing = [VPTestOwner new];
        throwing.throws = YES;
        checkOwner(throwing, NO);
        puts("display scene ownership: verified nil is allowed; unreadable owners discard partial inventories");
    }
    return EXIT_SUCCESS;
}
