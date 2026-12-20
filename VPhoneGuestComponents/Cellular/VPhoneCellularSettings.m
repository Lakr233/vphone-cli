#import "VPhoneCellularState.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <notify.h>

static int stateToken;
static _Atomic bool showCellular;
static int requestToken;

static VPCellularState configuration(void) {
    uint64_t bits;
    if (notify_get_state(stateToken, &bits) == NOTIFY_STATUS_OK) return VPCellularUnpack(bits);
    return (VPCellularState){0};
}

// Preferences caches its sidebar on launch. Keep the route available for
// that process lifetime or tapping a cached row opens a blank screen.
// The virtual rows themselves always follow the live simulation flag.
extern bool MobileGestalt_get_cellularDataCapability(void *device) __attribute__((weak_import));

static bool supportsData(void *device) {
    return showCellular || (MobileGestalt_get_cellularDataCapability && MobileGestalt_get_cellularDataCapability(device));
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    const void *replacement;
    const void *replacee;
} capabilities[] = {
    {(const void *)supportsData, (const void *)MobileGestalt_get_cellularDataCapability},
};

@protocol VPPlan <NSObject>
- (instancetype)initWithIccid:(NSString *)iccid uuid:(NSString *)uuid name:(NSString *)name phoneNumber:(NSString *)number
    cachedPhoneNumber:(NSString *)cached label:(id)label isLocalTransferToeSIMSupported:(BOOL)transfer
    isTransferred:(BOOL)transferred transferredStatus:(NSInteger)status transferredToDeviceDisplayName:(NSString *)device
    supportedTransferOption:(NSUInteger)opt settingsMode:(NSInteger)mode;
- (instancetype)initWithLabel:(NSString *)label;
- (instancetype)initWithUUID:(NSUUID *)uuid andSlot:(NSInteger)slot;
- (void)reloadSpecifiers;
- (id)specifierAtIndexPath:(NSIndexPath *)index;
- (NSString *)name;
- (void)setSubscriptionContextAndPlanProperties;
- (id)topAppUsageGroup;
- (NSString *)topAppUsageGroupTitle;
- (void)clearStoredSpecifiers;
- (void)setGroupSpecifierTitle:(NSString *)title;
- (NSInteger)cellType;
- (id)uuid;
- (id)planReference;
- (id)subscriptionContext;
- (id)iccid;
- (NSInteger)slotID;
@end

extern NSString *const kCTSIMSupportSIMStatusReady;

@interface VPSubscriptions : NSObject
@property(nonatomic) VPCellularState state;
@property(nonatomic, copy) NSArray *plans;
@property(nonatomic, copy) NSArray *contexts;
@property(nonatomic, strong) id info;
@property(nonatomic, strong) id data;
@property(nonatomic, strong) id voice;
@property(nonatomic, copy) NSArray *active;
@property(nonatomic, strong) id selected;
@end

@implementation VPSubscriptions
- (instancetype)initWithState:(VPCellularState)state {
    if (!(self = [super init])) return nil;
    _state = state;
    NSMutableArray *plans = [NSMutableArray array], *contexts = [NSMutableArray array];
    NSMutableArray *activeContexts = [NSMutableArray array];
    for (unsigned i = 0; i < 2; i++) {
        if (!state.radio[i]) continue;
        NSString *title = [NSString stringWithFormat:@"Line %u", i + 1];
        NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:i ? @"00000002-0000-4000-8000-000000000002"
                                                            : @"00000001-0000-4000-8000-000000000001"];
        id label = [(id<VPPlan>)[NSClassFromString(@"CTUserLabel") alloc] initWithLabel:title];
        id item = [(id<VPPlan>)[NSClassFromString(@"CTCellularPlanItem") alloc]
            initWithIccid:i ? @"8900000000000000002" : @"8900000000000000001" uuid:uuid.UUIDString name:title
            phoneNumber:nil cachedPhoneNumber:nil label:label isLocalTransferToeSIMSupported:NO
            isTransferred:NO transferredStatus:0 transferredToDeviceDisplayName:nil supportedTransferOption:0 settingsMode:0];
        BOOL powered = VPCellularRadio(state, i) != 0;
        BOOL active = state.data == i + 1;
        [item setValuesForKeysWithDictionary:@{@"type": @0, @"isSelectedOverride": @(powered),
                @"isActiveDataPlan": @(active), @"isDefaultVoice": @(state.voice == i + 1)}];
        id context = [(id<VPPlan>)[NSClassFromString(@"CTXPCServiceSubscriptionContext") alloc]
            initWithUUID:uuid andSlot:i + 1];
        [context setValuesForKeysWithDictionary:@{@"label": title, @"isSimGood": @(powered), @"isSimPresent": @YES,
                @"userDataPreferred": @(active), @"userDefaultVoice": @(state.voice == i + 1)}];
        if (!item || !context) return nil;
        if (powered) [activeContexts addObject:context];
        if (state.voice == i + 1) _voice = context;
        if (active) { _data = context; _selected = item; }
        [plans addObject:item];
        [contexts addObject:context];
    }
    _active = [activeContexts copy];
    _plans = [plans copy];
    _contexts = [contexts copy];
    _info = [NSClassFromString(@"CTXPCServiceSubscriptionInfo") new];
    [_info setValuesForKeysWithDictionary:@{@"subscriptions": _contexts, @"subscriptionsInUse": _active,
                                          @"subscriptionsValid": _contexts}];
    return self;
}
@end

static VPSubscriptions *current;
static __weak UIViewController<VPPlan> *page;
static __weak UIViewController *picker;
static BOOL deferredReload;

// The navigation stack may contain a SwiftUI host instead of the picker itself.
static void onAppearance(Class cls, void (^appeared)(UIViewController *)) {
    SEL sel = @selector(viewDidAppear:);
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return;
    void (*original)(id, SEL, BOOL) = (void *)method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^(UIViewController *controller, BOOL animated) {
        original(controller, sel, animated);
        appeared(controller);
    });
    if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(method)))
        method_setImplementation(method, replacement);
}

static VPSubscriptions *snapshot(void) {
    @synchronized (VPSubscriptions.class) { return current; }
}

static void refresh(void) {
    VPCellularState state = configuration();
    VPSubscriptions *next = nil;
    @try {
        if (state.enabled) next = [[VPSubscriptions alloc] initWithState:state];
    } @catch (__unused NSException *e) {
        // Leave the native caches untouched on unsupported guest releases.
    }
    VPSubscriptions *previous = snapshot();
    // Reloading the parent cancels an in-flight tap. Keep an independent picker
    // on its original snapshot and merge its edit when it reaches the daemon.
    VPCellularState old = previous.state;
    if (previous && next && picker.viewIfLoaded.window && old.disabled == state.disabled &&
        old.radio[0] == state.radio[0] && old.radio[1] == state.radio[1] &&
        ((old.data == state.data && [picker isKindOfClass:NSClassFromString(@"PSUICellularDataListItemsController")]) ||
         (old.voice == state.voice && [picker isKindOfClass:NSClassFromString(@"PSUIDefaultVoiceLineListItemsController")]))) {
        deferredReload = YES;
        return;
    }
    deferredReload = NO;
    @synchronized (VPSubscriptions.class) { current = next; }
    // Preferences can embed the controller in a SwiftUI navigation host.
    for (UIViewController *host = page; host; host = host.parentViewController) {
        UINavigationController *nav = host.navigationController;
        if (!nav || ![nav.viewControllers containsObject:host]) continue;
        NSUInteger index = [nav.viewControllers indexOfObject:host];
        if (!next.plans.count && index > 0) {
            [nav popToViewController:nav.viewControllers[index - 1] animated:NO];
            return;
        }
        if (nav.topViewController != host) [nav popToViewController:host animated:NO];
        break;
    }
    // The per-app usage group retains the data plan's title across reloads.
    if ([page respondsToSelector:@selector(setSubscriptionContextAndPlanProperties)])
        [page setSubscriptionContextAndPlanProperties];
    if (next.plans.count && [page respondsToSelector:@selector(topAppUsageGroup)] &&
        [page respondsToSelector:@selector(topAppUsageGroupTitle)]) {
        id<VPPlan> group = [page topAppUsageGroup];
        if ([group respondsToSelector:@selector(clearStoredSpecifiers)]) [group clearStoredSpecifiers];
        if ([group respondsToSelector:@selector(setGroupSpecifierTitle:)])
            [group setGroupSpecifierTitle:[page topAppUsageGroupTitle]];
    }
    [page reloadSpecifiers];
}

static void overrideGetter(Class cls, NSString *name, id (^value)(VPSubscriptions *)) {
    SEL sel = NSSelectorFromString(name);
    Method method = class_getInstanceMethod(cls, sel);
    if (!method || method_getNumberOfArguments(method) != 2) return;
    IMP original = method_getImplementation(method);
    char type = method_getTypeEncoding(method)[0];
    IMP replacement;
    if (type == '@') {
        replacement = imp_implementationWithBlock(^id(id obj) {
            VPSubscriptions *s = snapshot();
            return s ? value(s) : ((id (*)(id, SEL))original)(obj, sel);
        });
    } else if (type == 'B') {
        replacement = imp_implementationWithBlock(^BOOL(id obj) {
            VPSubscriptions *s = snapshot();
            return s ? [value(s) boolValue] : ((BOOL (*)(id, SEL))original)(obj, sel);
        });
    } else return;
    if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(method)))
        method_setImplementation(method, replacement);
}

static NSUInteger contextIndex(VPSubscriptions *s, id context) {
    return s ? VPCellularContextIndex(s.contexts, context) : NSNotFound;
}

static NSUInteger planIndex(VPSubscriptions *s, id item) {
    return s ? VPCellularPlanIndex(s.plans, item) : NSNotFound;
}

static void mapPlan(Class cls, NSString *name, id (^value)(VPSubscriptions *, NSUInteger)) {
    SEL sel = NSSelectorFromString(name);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m || strcmp(method_getTypeEncoding(m), "@24@0:8@16")) return;
    id (*orig)(id,SEL,id) = (void *)method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^id(id obj, id key) {
        VPSubscriptions *s = snapshot();
        if (s && key) {
            NSUInteger index = contextIndex(s, key);
            if (index == NSNotFound) index = planIndex(s, key);
            if (index != NSNotFound) return value(s, index);
        }
        return orig(obj,sel,key);
    }));
}

static void publish(VPSubscriptions *s, VPCellularState next) {
    if (!VPCellularValid(next)) return;
    uint64_t request = (VPCellularPack(s.state) << VP_CELLULAR_BITS) | VPCellularPack(next);
    if (notify_set_state(requestToken, request) == NOTIFY_STATUS_OK) notify_post(VP_CELLULAR_REQUEST);
}

static void installSelection(NSString *className, NSString *setter, void (^apply)(VPSubscriptions *, id, id)) {
    Class cls = NSClassFromString(className);
    SEL sel = NSSelectorFromString(setter);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m || strcmp(method_getTypeEncoding(m), "v32@0:8@16@24")) return;
    void (*orig)(id, SEL, id, id) = (void *)method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^(id obj, id value, id specifier) {
        VPSubscriptions *s = snapshot();
        if (!s) return orig(obj, sel, value, specifier);
        apply(s, obj, value);
    }));
}

static void installPicker(NSString *className, BOOL voice) {
    Class cls = NSClassFromString(className);
    SEL sel = @selector(tableView:didSelectRowAtIndexPath:);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m || strcmp(method_getTypeEncoding(m), "v32@0:8@16@24")) return;
    onAppearance(cls, ^(UIViewController *controller) { picker = controller; });
    void (*orig)(id, SEL, UITableView *, NSIndexPath *) = (void *)method_getImplementation(m);
    IMP replacement = imp_implementationWithBlock(^(UIViewController<VPPlan> *controller, UITableView *table, NSIndexPath *path) {
        VPSubscriptions *s = snapshot();
        if (!s) return orig(controller, sel, table, path);
        [table deselectRowAtIndexPath:path animated:YES];
        if (![controller respondsToSelector:@selector(specifierAtIndexPath:)]) return;
        id<VPPlan> row = [controller specifierAtIndexPath:path];
        if (![row respondsToSelector:@selector(name)]) return;
        // The labels belong to our plan models. Never infer the slot from row order.
        if (!row.name) return;
        NSUInteger index = [[s.plans valueForKey:@"label"] indexOfObject:row.name];
        unsigned slot = 0;
        if (index != NSNotFound) {
            slot = [[s.contexts[index] valueForKey:@"slotID"] unsignedIntValue];
            if (!VPCellularRadio(s.state, slot - 1)) return;
        } else {
            // Off is the only non-plan option in the data group. iOS still
            // lists disabled plans and can sort them after active ones.
            NSInteger count = [table numberOfRowsInSection:path.section];
            if (voice || !s.active.count || count != (NSInteger)s.plans.count + 1) return;
            NSMutableSet *labels = [NSMutableSet setWithArray:[s.plans valueForKey:@"label"]];
            for (NSInteger i = 0; i < count; i++) {
                if (i == path.row) continue;
                NSIndexPath *other = [NSIndexPath indexPathForRow:i inSection:path.section];
                id<VPPlan> option = [controller specifierAtIndexPath:other];
                if (![option respondsToSelector:@selector(name)] || !option.name) return;
                [labels removeObject:option.name];
            }
            if (labels.count) return;
        }
        VPCellularState next = s.state;
        if (voice) next.voice = slot;
        else next.data = slot;
        publish(s, next);
        [controller.navigationController popViewControllerAnimated:YES];
    });
    if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(m)))
        method_setImplementation(m, replacement);
}

static void installEdits(void) {
    installSelection(@"PSUICellularDataSpecifier", @"setCellularDataEnabled:specifier:",
                     ^(VPSubscriptions *s, __unused id spec, id value) {
        VPCellularState next = s.state;
        if (s.active.count != 1) return;
        next.data = [value boolValue] ? [[s.active.firstObject valueForKey:@"slotID"] unsignedCharValue] : 0;
        publish(s, next);
    });
    installSelection(@"PSUITurnOnThisLineSpecifier", @"setPlanEnabled:specifier:",
                     ^(VPSubscriptions *s, id spec, id enabled) {
        NSUInteger index = NSNotFound;
        if ([spec respondsToSelector:@selector(subscriptionContext)])
            index = contextIndex(s, [(id<VPPlan>)spec subscriptionContext]);
        if (index == NSNotFound && [spec respondsToSelector:@selector(planReference)])
            index = planIndex(s, [(id<VPPlan>)spec planReference]);
        if (index == NSNotFound) index = planIndex(s, spec);
        if (index == NSNotFound) return;
        id<VPPlan> context = s.contexts[index];
        NSInteger slot = [context respondsToSelector:@selector(slotID)] ? [context slotID] : 0;
        if (slot < 1 || slot > 2) return;
        publish(s, VPCellularToggle(s.state, (unsigned)slot, [enabled boolValue]));
    });
}

// On guests without a baseband Settings may append both group headers
// before the same pair of plans. Keep Apple's SIMs section and plan rows.
static void installGroups(Class cls) {
    SEL sel = NSSelectorFromString(@"setUpPrivateNetworkListGroup:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m || strcmp(method_getTypeEncoding(m), "v24@0:8@16")) return;
    void (*orig)(id, SEL, id) = (void *)method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^(id controller, NSMutableArray *rows) {
        BOOL dual = snapshot().plans.count == 2 && [rows isKindOfClass:NSMutableArray.class];
        NSUInteger count = dual ? rows.count : 0;
        orig(controller, sel, rows);
        if (!count || rows.count <= count) return;
        id previous = rows[count - 1], header = rows[count];
        if ([previous respondsToSelector:@selector(cellType)] && [header respondsToSelector:@selector(cellType)] &&
            [previous cellType] == 0 && [header cellType] == 0) [rows removeObjectAtIndex:count];
    }));
}

static void installPage(void) {
    dlopen("/System/Library/PrivateFrameworks/SettingsCellularUI.framework/SettingsCellularUI", RTLD_LAZY);
    Class cls = NSClassFromString(@"PSUICellularController");
    Class cache = NSClassFromString(@"PSUICellularPlanManagerCache");
    Class sim = NSClassFromString(@"PSSimStatusCache");
    Class data = NSClassFromString(@"PSUICoreTelephonyDataCache");
    if (!cls || !sim || !cache || !data ||
        ![NSClassFromString(@"CTCellularPlanItem") instancesRespondToSelector:@selector(iccid)] ||
        ![NSClassFromString(@"CTXPCServiceSubscriptionContext") instancesRespondToSelector:@selector(slotID)]) return;
    refresh();
    id (^hasSIM)(VPSubscriptions *) = ^id(VPSubscriptions *s) { return @(s.plans.count > 0); };
    id (^yes)(__unused VPSubscriptions *) = ^id(__unused VPSubscriptions *s) { return @YES; };
    id (^no)(__unused VPSubscriptions *) = ^id(__unused VPSubscriptions *s) { return @NO; };
    overrideGetter(cache, @"planItems", ^id(VPSubscriptions *s) { return s.plans; });
    overrideGetter(cache, @"selectedPlanItem", ^id(VPSubscriptions *s) { return s.selected; });
    overrideGetter(cache, @"hasSubscriptions", hasSIM);
    overrideGetter(cache, @"isMultipleDataPlanSupportAvailable", yes);
    overrideGetter(cache, @"isCellularDisabled", no);
    overrideGetter(cache, @"shouldShowAddPlan", no);
    overrideGetter(sim, @"isDualSimCapable", yes);
    overrideGetter(sim, @"isAnySimPresent", hasSIM);
    overrideGetter(sim, @"isSIMMissing", ^id(VPSubscriptions *s) { return @(!s.plans.count); });
    overrideGetter(sim, @"subscriptionInfo", ^id(VPSubscriptions *s) { return s.info; });
    overrideGetter(sim, @"subscriptionContexts", ^id(VPSubscriptions *s) { return s.contexts; });
    overrideGetter(sim, @"subscriptionsInUse", ^id(VPSubscriptions *s) { return s.active; });
    for (NSString *key in @[@"activeDataSubscriptionContext", @"currentDataSubscriptionContext"])
        overrideGetter(sim, key, ^id(VPSubscriptions *s) { return s.data; });
    for (NSString *key in @[@"defaultVoiceSubscriptionContext", @"userDefaultVoiceSubscriptionContext"])
        overrideGetter(sim, key, ^id(VPSubscriptions *s) { return s.voice; });
    overrideGetter(data, @"isCellularDataEnabled", ^id(VPSubscriptions *s) { return @(s.state.data != 0); });
    overrideGetter(data, @"cellularDataSetting", ^id(VPSubscriptions *s) { return @(s.state.data != 0); });
    overrideGetter(data, @"cellularDataSettingInitialized", yes);
    installEdits();
    installPicker(@"PSUICellularDataListItemsController", NO);
    installPicker(@"PSUIDefaultVoiceLineListItemsController", YES);
    installGroups(cls);
    overrideGetter(cls, @"shouldShowNoSIMsOrActivatePlansUI", ^id(VPSubscriptions *s) { return @(!s.plans.count); });
    for (NSString *key in @[@"planFromReference:", @"planFromReferenceSafe:", @"planItemForSubscriptionContext:"])
        mapPlan(cache,key,^id(VPSubscriptions *s, NSUInteger i) { return s.plans[i]; });
    mapPlan(NSClassFromString(@"PSUICoreTelephonyRegistrationCache"), @"localizedOperatorName:",
        ^id(VPSubscriptions *s, NSUInteger i) { return [s.plans[i] valueForKey:@"label"]; });
    mapPlan(NSClassFromString(@"PSUICoreTelephonySubscriberCache"), @"shortLabel:",
        ^id(VPSubscriptions *s, NSUInteger i) { return [[s.contexts[i] valueForKey:@"slotID"] stringValue]; });
    SEL lookup = NSSelectorFromString(@"subscriptionContextForPlanItem:cachedSubscriptionContexts:");
    Method mapping = class_getInstanceMethod(cache,lookup);
    if (mapping && !strcmp(method_getTypeEncoding(mapping), "@32@0:8@16@24")) {
        id (*orig)(id,SEL,id,id) = (void *)method_getImplementation(mapping);
        method_setImplementation(mapping, imp_implementationWithBlock(^id(id obj, id item, id contexts) {
            VPSubscriptions *s = snapshot();
            NSUInteger index = planIndex(s, item);
            return index != NSNotFound ? s.contexts[index] : orig(obj,lookup,item,contexts);
        }));
    }
    SEL privateSIM = NSSelectorFromString(@"isPrivateNetworkSIM:");
    Method check = class_getInstanceMethod(data,privateSIM);
    if (check && !strcmp(method_getTypeEncoding(check), "B24@0:8@16")) {
        BOOL (*orig)(id,SEL,id) = (void *)method_getImplementation(check);
        method_setImplementation(check, imp_implementationWithBlock(^BOOL(id obj, id context) {
            return snapshot() ? NO : orig(obj,privateSIM,context);
        }));
    }
    SEL status = NSSelectorFromString(@"simStatus:");
    Method m = class_getInstanceMethod(sim, status);
    if (m && !strcmp(method_getTypeEncoding(m), "@24@0:8@16")) {
        id (*orig)(id,SEL,id) = (void *)method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^id(id obj, id context) {
            return contextIndex(snapshot(), context) != NSNotFound ? kCTSIMSupportSIMStatusReady : orig(obj,status,context);
        }));
    }
    onAppearance(cls, ^(UIViewController *controller) {
        page = (UIViewController<VPPlan> *)controller;
        picker = nil;
        if (deferredReload) refresh();
    });
}

void VPInstallCellularSettings(void) {
    if (notify_register_check(VP_CELLULAR_REQUEST, &requestToken) != NOTIFY_STATUS_OK) return;
    if (notify_register_dispatch(VP_CELLULAR_NOTIFICATION, &stateToken, dispatch_get_main_queue(), ^(__unused int token) {
        if (showCellular) refresh();
    }) != NOTIFY_STATUS_OK) return;
    showCellular = configuration().enabled;
    if (showCellular) dispatch_async(dispatch_get_main_queue(), ^{ installPage(); });
}
