#import <Foundation/Foundation.h>
#import <Network/Network.h>
#import <objc/runtime.h>
#import <os/log.h>

// BreadBoard's WifiMonitor uses presence of SSID data as its link bit,
// then checks CoreWiFi warning flags. Virtio Ethernet has no SSID.
// Observe only the interface registered for SSID changes in this process.
@interface NSObject (VPHomeViewWiFi)
- (NSData *)SSID;
- (BOOL)startMonitoringEventType:(NSInteger)type error:(NSError **)error;
- (void (^)(id))eventHandler;
- (void)setEventHandler:(void (^)(id))handler;
@end

static const NSInteger VPSSIDChanged = 2;
static char VPLinkKey;
static char VPHandlerKey;
static NSData *(*VPOriginalSSID)(id, SEL);
static BOOL (*VPOriginalStart)(id, SEL, NSInteger, NSError **);
static void (*VPOriginalSetHandler)(id, SEL, void (^)(id));

@interface VPHomeViewLink : NSObject
@property (atomic) BOOL connected;
@property (nonatomic, strong) nw_path_monitor_t monitor;
@end

@implementation VPHomeViewLink
- (void)dealloc {
    if (_monitor) nw_path_monitor_cancel(_monitor);
}

- (void)observe:(id)interface {
    __weak id weakInterface = interface;
    __weak VPHomeViewLink *weakLink = self;
    _monitor = nw_path_monitor_create();
    nw_path_monitor_set_queue(_monitor, dispatch_get_main_queue());
    nw_path_monitor_set_update_handler(_monitor, ^(nw_path_t path) {
        id target = weakInterface;
        VPHomeViewLink *link = weakLink;
        if (!target || !link) return;
        BOOL up = nw_path_get_status(path) == nw_path_status_satisfied &&
            !nw_path_uses_interface_type(path, nw_interface_type_loopback) &&
            (nw_path_has_ipv4(path) || nw_path_has_ipv6(path)) && nw_path_has_dns(path);
        if (link.connected == up) return;
        link.connected = up;
        void (^handler)(id) = [target eventHandler] ?: (void (^)(id))objc_getAssociatedObject(target, &VPHandlerKey);
        if (!handler) return;
        id event = [NSClassFromString(@"CWFEvent") new];
        id eventID = [NSClassFromString(@"CWFEventID") new];
        [eventID setValue:@(VPSSIDChanged) forKey:@"type"];
        [event setValue:eventID forKey:@"eventID"];
        [event setValue:NSDate.date forKey:@"timestamp"];
        os_log(OS_LOG_DEFAULT, "[HomeViewNetwork] VM network path available: %d", up);
        handler(event);
    });
    nw_path_monitor_start(_monitor);
}
@end

static NSData *VPSSID(id interface, SEL selector) {
    VPHomeViewLink *link = objc_getAssociatedObject(interface, &VPLinkKey);
    // Keep real wireless data intact. An empty value carries no network name.
    NSData *ssid = VPOriginalSSID(interface, selector);
    return ssid ?: (link.connected ? NSData.data : nil);
}

static void VPSetHandler(id interface, SEL selector, void (^handler)(id)) {
    // CoreWiFi drops the handler together with its connection, not through here.
    objc_setAssociatedObject(interface, &VPHandlerKey, handler, OBJC_ASSOCIATION_COPY);
    VPOriginalSetHandler(interface, selector, handler);
}

static BOOL VPStart(id interface, SEL selector, NSInteger type, NSError **error) {
    NSError *failure = nil;
    BOOL result = VPOriginalStart(interface, selector, type, &failure);
    if (type == VPSSIDChanged && !objc_getAssociatedObject(interface, &VPLinkKey)) {
        VPHomeViewLink *link = [VPHomeViewLink new];
        objc_setAssociatedObject(interface, &VPLinkKey, link, OBJC_ASSOCIATION_RETAIN);
        [link observe:interface];
    }
    // launchd starts wifid only on a device tree with a radio, so 27.3.1 has no
    // Wi-Fi service in a VM. BreadBoard gives up its monitor at the first refused
    // event and keeps the warning. Without a radio no other event can come.
    if (!result && failure.code == NSXPCConnectionInvalid && [failure.domain isEqualToString:NSCocoaErrorDomain]) {
        os_log(OS_LOG_DEFAULT, "[HomeViewNetwork] No Wi-Fi service for event %ld", (long)type);
        return YES;
    }
    if (error) *error = failure;
    return result;
}

static void VPInstallNetwork(void) {
    Class wifi = NSClassFromString(@"CWFInterface");
    Method ssid = class_getInstanceMethod(wifi, @selector(SSID));
    Method start = class_getInstanceMethod(wifi, @selector(startMonitoringEventType:error:));
    // Without the handler a refused event would count as started while no later
    // change of the path could be reported.
    Method handler = class_getInstanceMethod(wifi, @selector(setEventHandler:));
    if (!ssid || method_getTypeEncoding(ssid)[0] != '@' || !start ||
        method_getTypeEncoding(start)[0] != 'B' || method_getNumberOfArguments(start) != 4 ||
        !handler || method_getTypeEncoding(handler)[0] != 'v' || method_getNumberOfArguments(handler) != 3 ||
        !class_getInstanceMethod(wifi, @selector(eventHandler)) ||
        !class_getInstanceMethod(NSClassFromString(@"CWFEventID"), NSSelectorFromString(@"setType:")) ||
        !class_getInstanceMethod(NSClassFromString(@"CWFEvent"), NSSelectorFromString(@"setEventID:"))) return;
    VPOriginalSetHandler = (void *)method_setImplementation(handler, (IMP)VPSetHandler);
    VPOriginalSSID = (void *)method_setImplementation(ssid, (IMP)VPSSID);
    VPOriginalStart = (void *)method_setImplementation(start, (IMP)VPStart);
}

// Charcuterie cancels the first Smart Stack read during guest prewarming.
// In its single-widget layout the local Weather tile needs a location.
// Use the native Month widget for that one unconfigured grid slot instead.
#import <dlfcn.h>

@interface NSObject (VPHomeViewWidgets)
- (NSString *)extensionBundleIdentifier;
- (id)initWithExtensionBundleIdentifier:(NSString *)extension
             containerBundleIdentifier:(NSString *)container deviceIdentifier:(id)device;
@end

typedef id (*VPWidgetInit)(id __attribute__((ns_consumed)), SEL, id, NSString *, NSInteger, id, id, id)
    __attribute__((ns_returns_retained));
static VPWidgetInit VPOriginalWidget;

static id __attribute__((ns_returns_retained)) VPWidget(id __attribute__((ns_consumed)) widget,
    SEL selector, id identity, NSString *kind, NSInteger family, id intent, id activity, id persona) {
    Dl_info caller;
    if (family == 1 && !activity && !persona && [kind isEqualToString:@"com.apple.weather"] &&
        [[identity extensionBundleIdentifier] isEqualToString:@"com.apple.weather.nonPersonal.widget"] &&
        dladdr(__builtin_return_address(0), &caller) && caller.dli_fname &&
        strstr(caller.dli_fname, "/Charcuterie.framework/Charcuterie")) {
        id month = [[NSClassFromString(@"CHSExtensionIdentity") alloc]
            initWithExtensionBundleIdentifier:@"com.apple.CalendarPebble.nonPersonal.CalendarWidgetExtension"
            containerBundleIdentifier:@"com.apple.CalendarPebble.nonPersonal" deviceIdentifier:nil];
        if (month) {
            os_log(OS_LOG_DEFAULT, "[HomeView] Using Calendar Month for the guest grid widget");
            return VPOriginalWidget(widget, selector, month, @"com.apple.CalendarWidget.CalendarMonthWidget",
                family, nil, nil, nil);
        }
    }
    return VPOriginalWidget(widget, selector, identity, kind, family, intent, activity, persona);
}

static void VPInstallWidgets(void) {
    Method initializer = class_getInstanceMethod(NSClassFromString(@"CHSWidget"),
        NSSelectorFromString(@"initWithExtensionIdentity:kind:family:intentReference:activityIdentifier:personaIdentifier:"));
    Class identity = NSClassFromString(@"CHSExtensionIdentity");
    if (!initializer || method_getNumberOfArguments(initializer) != 8 || method_getTypeEncoding(initializer)[0] != '@' ||
        !class_getInstanceMethod(identity, @selector(extensionBundleIdentifier)) ||
        !class_getInstanceMethod(identity, @selector(initWithExtensionBundleIdentifier:containerBundleIdentifier:deviceIdentifier:))) return;
    VPOriginalWidget = (void *)method_setImplementation(initializer, (IMP)VPWidget);
}

// The guest shell can keep ShowAppDrawer active after it presents an app.
// Use the existing DismissApp recognizer so Charcuterie owns the interactive
// transition, including the distance threshold and cancellation.
@interface NSObject (VPHomeViewScene)
- (NSString *)identifier;
- (id)settings;
- (BOOL)isForeground;
- (BOOL)isActive;
- (void)addObserver:(id)observer;
- (NSString *)name;
- (BOOL)isEnabled;
- (void)setEnabled:(BOOL)enabled;
@end

@interface VPHomeViewGestures : NSObject
@property (nonatomic, weak) id drawer;
@property (nonatomic, weak) id dismiss;
@property (nonatomic, strong) NSHashTable *apps;
@property (nonatomic) BOOL routingApp;
@end

@implementation VPHomeViewGestures
- (void)refresh {
    id drawer = self.drawer, dismiss = self.dismiss;
    if (!drawer || !dismiss) return;
    BOOL foreground = NO;
    for (id scene in self.apps) {
        id settings = [scene settings];
        if ([scene isActive] && [settings respondsToSelector:@selector(isForeground)] && [settings isForeground]) {
            foreground = YES;
            break;
        }
    }
    if (foreground == self.routingApp) return;
    if (foreground && (![drawer isEnabled] || [dismiss isEnabled])) return;
    self.routingApp = foreground;
    [drawer setEnabled:!foreground];
    [dismiss setEnabled:foreground];
    os_log(OS_LOG_DEFAULT, "[HomeView] App dismissal gesture enabled: %d", foreground);
}

- (void)track:(id)scene {
    if (![self.apps containsObject:scene]) {
        [self.apps addObject:scene];
        [scene addObserver:self];
        os_log_debug(OS_LOG_DEFAULT, "[HomeView] Tracking app scene for gesture routing");
    }
    [self refresh];
}

- (void)sceneDidActivate:(id)scene { [self refresh]; }
- (void)scene:(id)scene didUpdateSettings:(id)settings { [self refresh]; }
- (void)sceneWillDeactivate:(id)scene withContext:(id)context {
    dispatch_async(dispatch_get_main_queue(), ^{ [self refresh]; });
}
- (void)sceneDidInvalidate:(id)scene {
    [self.apps removeObject:scene];
    [self refresh];
}
@end

static VPHomeViewGestures *VPGestures;
static void (*VPOriginalParent)(id, SEL, id);
static void (*VPOriginalRegister)(id, SEL, id, NSInteger, id);

static void VPSetParent(id scene, SEL selector, id parent) {
    VPOriginalParent(scene, selector, parent);
    if ([[scene identifier] hasPrefix:@"app-"]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [VPGestures track:scene]; });
    }
}

static void VPRegister(id manager, SEL selector, id recognizer, NSInteger event, id display) {
    VPOriginalRegister(manager, selector, recognizer, event, display);
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *name = [recognizer name];
        if ([name isEqualToString:@"DismissApp"]) VPGestures.dismiss = recognizer;
        else if ([name isEqualToString:@"ShowAppDrawer"]) VPGestures.drawer = recognizer;
        else return;
        os_log_debug(OS_LOG_DEFAULT, "[HomeView] Registered gesture %{public}@", name);
        [VPGestures refresh];
    });
}

static void VPInstallGestures(void) {
    Class scene = NSClassFromString(@"FBScene");
    Method parent = class_getInstanceMethod(scene, NSSelectorFromString(@"setParentScene:"));
    Method registration = class_getInstanceMethod(NSClassFromString(@"_UISystemGestureManager"),
        NSSelectorFromString(@"addGestureRecognizer:recognitionEvent:toDisplayWithIdentity:"));
    if (!parent || method_getNumberOfArguments(parent) != 3 || method_getTypeEncoding(parent)[0] != 'v' ||
        !registration || method_getNumberOfArguments(registration) != 5 || method_getTypeEncoding(registration)[0] != 'v' ||
        !class_getInstanceMethod(scene, @selector(addObserver:)) ||
        !class_getInstanceMethod(scene, @selector(isActive)) ||
        !class_getInstanceMethod(scene, @selector(settings))) return;
    VPGestures = [VPHomeViewGestures new];
    VPGestures.apps = [NSHashTable weakObjectsHashTable];
    VPOriginalParent = (void *)method_setImplementation(parent, (IMP)VPSetParent);
    VPOriginalRegister = (void *)method_setImplementation(registration, (IMP)VPRegister);
}

__attribute__((constructor)) static void VPInstall(void) {
    @autoreleasepool {
        if (![NSProcessInfo.processInfo.processName isEqualToString:@"BreadBoard"]) return;
        NSURL *url = [NSURL fileURLWithPath:@"/usr/share/vphone/HomeView.plist"];
        NSDictionary *policy = [NSDictionary dictionaryWithContentsOfURL:url error:nil];
        if ([policy[@"HomeGesture"] boolValue]) VPInstallGestures();
        if ([policy[@"WidgetFallback"] boolValue]) VPInstallWidgets();
        if ([policy[@"WiredNetwork"] boolValue]) VPInstallNetwork();
    }
}
