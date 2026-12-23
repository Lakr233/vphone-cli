// What the window server tells every process about the Duo's render displays.
// The component's own code runs against stand-ins for CAWindowServer and
// CADisplay; `displayType` has the instructions of iOS 27.2's getter. A client
// here is a process without the component: it only copies the server's values.
#import <Foundation/Foundation.h>
#include <assert.h>
#include <notify.h>
#undef NDEBUG

static NSDictionary *request, *status;
@interface NSDictionary (Fixture)
@end
@implementation NSDictionary (Fixture)
+ (NSDictionary *)fixtureContents:(NSString *)path {
    return [path hasSuffix:@"request.plist"] ? request : [path hasSuffix:@"status.plist"] ? status : nil;
}
- (BOOL)fixtureWrite:(NSString *)path atomically:(BOOL)atomically {
    if ([path hasSuffix:@"status.plist"]) status = [self copy];
    return YES;
}
@end
#define dictionaryWithContentsOfFile fixtureContents
#define writeToFile fixtureWrite
#define notify_register_dispatch(...) NOTIFY_STATUS_OK
#define notify_post(...) ((void)0)
// QuartzCore has the real classes, also on a Mac.
static Class fixtureClass(const char *name) {
    return NSClassFromString([@"Fixture" stringByAppendingString:@(name)]);
}
#define objc_getClass(name) fixtureClass(name)
#include "../FoldDisplay/FoldDisplayBackboard.m"
#include "../FoldDisplay/FoldDisplayExternal.m"
void vpShareInnerDisplayPages(id display) {}
void vpInnerPagesWake(void) {}
void vpShareExternalDisplayPages(id display1080, id display4K, BOOL (^connected)(id display)) {}
void vpExternalPagesWake(void) {}

// MARK: - the window server

typedef struct { uint8_t space[0x2c8]; uint16_t flags; } ServerDisplay;
static const uint16_t otherFlags = 0xE3FF;

@interface FixtureCAWindowServerDisplay : NSObject {
    @public void *_impl;
}
@property NSString *name;
@property (nonatomic) NSInteger tag;
@property unsigned long long pointScale;
@property BOOL enabled;
- (long long)displayType;
@end
@interface FixtureCAWindowServerVirtualDisplay : FixtureCAWindowServerDisplay
- (instancetype)initWithOptions:(NSDictionary *)options;
@end
@interface FixtureCAWindowServer : NSObject
- (void)addDisplay:(id)display;
@end
@interface FixtureCADisplayProperties : NSObject
@property unsigned long long pointScale;
@end
@interface FixtureCADisplay : NSObject
@property FixtureCAWindowServerDisplay *server;
- (NSString *)name;
- (BOOL)isCloningSupported;
@end

static NSMutableArray<FixtureCADisplay *> *displays;
static NSString *missing;

__attribute__((naked)) static long long serverDisplayType(__unused id self, __unused SEL cmd) {
    __asm__("ldr x8, [x0, #0x8]\n cbz x8, 1f\n ldr x8, [x8, #0x40]\n ldr x8, [x8, #0x60]\n"
            "ldrh w8, [x8, #0x2c8]\n ubfx w8, w8, #10, #3\n sub w8, w8, #1\n cmp w8, #3\n b.hi 1f\n"
            "add x0, x8, #1\n ret\n 1: mov x0, #0\n ret\n");
}

@implementation FixtureCAWindowServerDisplay
- (long long)displayType { return -1; }
@end
@implementation FixtureCAWindowServerVirtualDisplay
- (instancetype)initWithOptions:(NSDictionary *)options {
    self = [super init];
    uint8_t *impl = calloc(1, 0x80), *server = calloc(1, 0x80);
    ServerDisplay *display = calloc(1, sizeof(ServerDisplay));
    display->flags = otherFlags | 3 << 10;
    *(void **)(server + 0x60) = display;
    *(void **)(impl + 0x40) = server;
    _impl = impl;
    self.name = options[@"kCAVirtualDisplayName"];
    self.pointScale = 1;
    return self;
}
- (uint16_t)flags { return (*(ServerDisplay **)(*(uint8_t **)((uint8_t *)_impl + 0x40) + 0x60))->flags; }
@end
@implementation FixtureCAWindowServer
+ (id)serverIfRunning { static id server; return server = server ?: [self new]; }
- (void)addDisplay:(id)display {
    FixtureCADisplay *client = [FixtureCADisplay new];
    client.server = display;
    if (![client.name isEqual:missing]) [displays addObject:client];
}
@end
@implementation FixtureCADisplayProperties
@end
@implementation FixtureCADisplay
+ (NSArray *)displays { return displays; }
- (NSString *)name { return self.server.name; }
- (long long)displayType { return self.server.displayType; }
- (BOOL)isExternal { return self.displayType == 1 || self.displayType == 2; }
- (NSUInteger)pointScale { return self.server.pointScale; }
- (BOOL)isCloningSupported { return NO; }
- (BOOL)setDisplayProperties:(FixtureCADisplayProperties *)properties {
    self.server.pointScale = properties.pointScale;
    return YES;
}
@end
NSString *NSStringFromBKSDisplayTags(NSUInteger tags) {
    return tags == 4 ? @"AirPlay" : tags == 1 << 16 ? @"unknown" : @"other";
}

// MARK: - checks

typedef struct { long long type; BOOL external; unsigned long long scale; NSInteger tag; BOOL enabled; } Seen;
static Seen seen(NSString *name) {
    for (FixtureCADisplay *display in displays) {
        FixtureCAWindowServerDisplay *server = display.server;
        if (![server.name isEqual:name]) continue;
        long long type = server.displayType;
        // -[CADisplay isExternal], which FBSDisplayIdentity keeps as its own.
        return (Seen){type, type == 1 || type == 2, server.pointScale, server.tag, server.enabled};
    }
    abort();
}
static void ask(BOOL enabled, int width, int height) {
    request = @{@"nonce": NSUUID.UUID.UUIDString, @"enabled": @(enabled), @"width": @(width), @"height": @(height)};
    vpApplyExternalRequest();
}
static void runMainQueue(double seconds) {
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        displays = [NSMutableArray array];
        method_setImplementation(class_getInstanceMethod(FixtureCAWindowServerDisplay.class, @selector(displayType)),
                                 (IMP)serverDisplayType);
        // One run with a render server that never lists the 4K display.
        if (argc > 1) missing = @"VPhone External 4K";
        vpInstallExternalDisplay(YES);
        assert(vpAddInnerRenderDisplayToServer([FixtureCAWindowServer serverIfRunning]));
        assert(displays.count == (missing ? 2 : 3));
        runMainQueue(0.2);

        Seen inner = seen(@"VPhone Duo Inner");
        assert(inner.type == 0 && !inner.external && inner.scale == 3 && "the inner panel is built in, at 3x");
        for (FixtureCADisplay *display in displays)
            assert((((FixtureCAWindowServerVirtualDisplay *)display.server).flags & otherFlags) == otherFlags &&
                   "the display's other flags stay");

        for (int round = 0; round < 3; round++) {
            for (int width = 1920; width <= 3840; width += 1920) {
                NSString *name = width == 3840 ? @"VPhone External 4K" : @"VPhone External 1080p";
                ask(YES, width, width * 9 / 16);
                if (missing && width == 3840) {
                    assert([status[@"ok"] isEqual:@NO] && [status[@"enabled"] isEqual:@NO] &&
                           "a display that is still virtual is not connected");
                    continue;
                }
                Seen monitor = seen(name);
                assert([status[@"ok"] isEqual:@YES] && monitor.enabled && monitor.tag == 4);
                assert(monitor.external && "every process sees an external display when it connects");
                assert(monitor.type == 2 && "an AirPlay display is a wireless one");
                assert(monitor.scale == (width == 3840 ? 2 : 1) && "4K is laid out at 2x in every process");
                ask(NO, width, width * 9 / 16);
                monitor = seen(name);
                assert(!monitor.enabled && monitor.tag == 0 && monitor.external);
            }
        }
        for (FixtureCADisplay *display in displays)
            assert(display.isCloningSupported == [display.name hasPrefix:@"VPhone External"]);
        puts(missing ? "external display, not listed: passed" : "external display: passed");
    }
    return 0;
}
