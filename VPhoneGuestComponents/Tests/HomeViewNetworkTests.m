// The network status of the HomeView library, on a VM without a Wi-Fi service.
#import <Foundation/Foundation.h>
#import <Network/Network.h>

// The monitor of the library, driven by the test.
static nw_path_monitor_update_handler_t Update;
static BOOL Reachable;
#define nw_path_monitor_create() ((nw_path_monitor_t)[NSObject new])
#define nw_path_monitor_set_queue(monitor, queue) ((void)(monitor))
#define nw_path_monitor_set_update_handler(monitor, block) (Update = [(block) copy])
#define nw_path_monitor_start(monitor) ((void)(monitor))
#define nw_path_monitor_cancel(monitor) ((void)(monitor))
#define nw_path_get_status(path) ((void)(path), Reachable ? nw_path_status_satisfied : nw_path_status_unsatisfied)
#define nw_path_uses_interface_type(path, type) NO
#define nw_path_has_ipv4(path) Reachable
#define nw_path_has_ipv6(path) NO
#define nw_path_has_dns(path) Reachable
#import "../HomeView/libvphonehomeview.m"

@interface CWFEventID : NSObject
@property (nonatomic) NSInteger type;
@end
@implementation CWFEventID
@end
@interface CWFEvent : NSObject
@property (nonatomic, strong) CWFEventID *eventID;
@property (nonatomic, strong) NSDate *timestamp;
@end
@implementation CWFEvent
@end

@interface Interface : NSObject
@property (nonatomic, copy) void (^eventHandler)(id);
@end
@implementation Interface
@end

/// CoreWiFi's class before the test gives it the setter.
@interface CWFInterface : NSObject
@end
@implementation CWFInterface
- (NSData *)SSID { return nil; }
- (BOOL)startMonitoringEventType:(__unused NSInteger)type error:(__unused NSError **)error { return NO; }
- (void (^)(id))eventHandler { return nil; }
@end
static void SetHandler(__unused id interface, __unused SEL selector, __unused id handler) {}

static NSData *Network;
static NSError *Refusal;
static NSData *OriginalSSID(__unused id interface, __unused SEL selector) { return Network; }
static void OriginalSetHandler(id interface, __unused SEL selector, void (^handler)(id)) {
    [interface setEventHandler:handler];
}
/// As CoreWiFi does: a lost connection takes the handler with it.
static BOOL OriginalStart(id interface, __unused SEL selector, __unused NSInteger type, NSError **error) {
    if (!Refusal) return YES;
    [interface setEventHandler:nil];
    if (error) *error = Refusal;
    return NO;
}

#define CHECK(condition) \
    do { if (!(condition)) { fprintf(stderr, "line %d: %s\n", __LINE__, #condition); return 1; } } while (0)

int main(void) {
    @autoreleasepool {
        // Without the setter nothing is hooked: a refused start stays refused.
        CWFInterface *stock = [CWFInterface new];
        VPInstallNetwork();
        CHECK(!VPOriginalStart && !VPOriginalSSID && !VPOriginalSetHandler);
        CHECK(![stock startMonitoringEventType:VPSSIDChanged error:NULL]);
        CHECK(class_addMethod(CWFInterface.class, @selector(setEventHandler:), (IMP)SetHandler, "v@:@?"));
        VPInstallNetwork();
        CHECK(VPOriginalStart && VPOriginalSSID && (IMP)VPOriginalSetHandler == (IMP)SetHandler);
        CHECK(class_getMethodImplementation(CWFInterface.class, @selector(setEventHandler:)) == (IMP)VPSetHandler);

        VPOriginalSSID = OriginalSSID;
        VPOriginalStart = OriginalStart;
        VPOriginalSetHandler = OriginalSetHandler;
        SEL start = @selector(startMonitoringEventType:error:), ssid = @selector(SSID);
        NSError *gone = [NSError errorWithDomain:NSCocoaErrorDomain code:NSXPCConnectionInvalid userInfo:nil];
        NSError *denied = [NSError errorWithDomain:NSPOSIXErrorDomain code:EPERM userInfo:nil];

        for (NSError *refusal in @[NSNull.null, gone]) {
            Refusal = (id)refusal == NSNull.null ? nil : refusal;
            Network = nil;
            Reachable = NO;
            Interface *interface = [Interface new];
            NSMutableArray *events = [NSMutableArray new];
            VPSetHandler(interface, @selector(setEventHandler:), ^(id event) { [events addObject:event]; });
            // The connection can be lost before the first start already.
            if (refusal == gone) interface.eventHandler = nil;
            NSError *error = nil;
            CHECK(VPStart(interface, start, VPSSIDChanged, &error) && !error);
            CHECK(VPStart(interface, start, 38, NULL));
            CHECK(!VPSSID(interface, ssid));
            Update((nw_path_t)[NSObject new]);
            CHECK(events.count == 0 && !VPSSID(interface, ssid));
            // The path comes up after BreadBoard has read the first state.
            Reachable = YES;
            Update((nw_path_t)[NSObject new]);
            CHECK(events.count == 1 && ((CWFEvent *)events[0]).eventID.type == VPSSIDChanged);
            CHECK([VPSSID(interface, ssid) isEqualToData:NSData.data]);
            Network = [@"real" dataUsingEncoding:NSUTF8StringEncoding];
            CHECK([VPSSID(interface, ssid) isEqualToData:Network]);
            Network = nil;
            Reachable = NO;
            Update((nw_path_t)[NSObject new]);
            CHECK(events.count == 2 && !VPSSID(interface, ssid));
            // A handler BreadBoard takes away is not called again.
            VPSetHandler(interface, @selector(setEventHandler:), nil);
            Reachable = YES;
            Update((nw_path_t)[NSObject new]);
            CHECK(events.count == 2);
        }

        // Any other refusal stays one.
        Refusal = denied;
        NSError *error = nil;
        CHECK(!VPStart([Interface new], start, VPSSIDChanged, &error) && error == denied);
        CHECK(!VPStart([Interface new], start, 38, NULL));
    }
    puts("HomeView network tests passed");
    return 0;
}
