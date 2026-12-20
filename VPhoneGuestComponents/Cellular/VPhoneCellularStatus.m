#import "VPhoneCellularState.h"
#import <objc/message.h>
#import <objc/runtime.h>
#include <notify.h>

// SpringBoard hosts the status bar on behalf of foreground apps. Change
// only its display data, keeping the native snapshot for immediate restore.
@protocol VPStatusEntry
+ (id)disabledEntry;
@end

typedef NS_ENUM(NSInteger, VPModernEntryFactory) {
    VPModernEntryFactoryFallback = 0,
    VPModernEntryFactoryWithSuffixAndSharing,
    VPModernEntryFactoryWithSuffix,
    VPModernEntryFactoryWithBootstrap,
    VPModernEntryFactoryLegacy18,
};

static VPCellularState state;
static BOOL restoring;
static NSArray<NSString *> *carriers;
static NSMapTable *snapshots;

static void loadCarriers(void) {
    carriers = VPCellularReadCarriers();
}

static void vpStatusSafeSetValue(id target, id value, NSString *key) {
    if (!target || !key) return;
    @try {
        [target setValue:value forKey:key];
    } @catch (__unused NSException *e) {
    }
}

static id modernEntry(Class cls, NSInteger type, NSString *name, NSString *badge) {
    static VPModernEntryFactory factory = VPModernEntryFactoryFallback;
    static SEL factorySel = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SEL withSuffixAndSharing = NSSelectorFromString(
            @"entryWithType:stringValue:suffixStringValue:crossfadeStringValue:badgeStringValue:"
            @"wifiCalling:callForwarding:showsSOSWhenDisabled:sosAvailable:isBootstrapCellular:"
            @"status:numberSharingState:lowDataMode:rawValue:displayValue:displayRawValue:");
        SEL withSuffix = NSSelectorFromString(
            @"entryWithType:stringValue:suffixStringValue:crossfadeStringValue:badgeStringValue:"
            @"wifiCalling:callForwarding:showsSOSWhenDisabled:sosAvailable:isBootstrapCellular:"
            @"status:lowDataMode:rawValue:displayValue:displayRawValue:");
        SEL withBootstrap = NSSelectorFromString(
            @"entryWithType:stringValue:crossfadeStringValue:badgeStringValue:"
            @"wifiCalling:callForwarding:showsSOSWhenDisabled:sosAvailable:isBootstrapCellular:"
            @"status:lowDataMode:rawValue:displayValue:displayRawValue:");
        SEL legacy18 = NSSelectorFromString(
            @"entryWithType:stringValue:crossfadeStringValue:badgeStringValue:"
            @"wifiCalling:callForwarding:showsSOSWhenDisabled:sosAvailable:"
            @"status:lowDataMode:rawValue:displayValue:displayRawValue:");
        if ([cls respondsToSelector:withSuffixAndSharing]) {
            factory = VPModernEntryFactoryWithSuffixAndSharing;
            factorySel = withSuffixAndSharing;
        } else if ([cls respondsToSelector:withSuffix]) {
            factory = VPModernEntryFactoryWithSuffix;
            factorySel = withSuffix;
        } else if ([cls respondsToSelector:withBootstrap]) {
            factory = VPModernEntryFactoryWithBootstrap;
            factorySel = withBootstrap;
        } else if ([cls respondsToSelector:legacy18]) {
            factory = VPModernEntryFactoryLegacy18;
            factorySel = legacy18;
        }
    });

    switch (factory) {
    case VPModernEntryFactoryWithSuffixAndSharing: {
        id (*fn)(id, SEL, NSInteger, NSString *, NSString *, NSString *, NSString *,
                 BOOL, BOOL, BOOL, BOOL, BOOL, NSInteger, NSInteger, BOOL, NSInteger, NSInteger, BOOL) =
            (void *)objc_msgSend;
        return fn(cls, factorySel, type, name, nil, nil, badge,
                  NO, NO, NO, NO, NO, 5, 0, NO, -75, 4, NO);
    }
    case VPModernEntryFactoryWithSuffix: {
        id (*fn)(id, SEL, NSInteger, NSString *, NSString *, NSString *, NSString *,
                 BOOL, BOOL, BOOL, BOOL, BOOL, NSInteger, BOOL, NSInteger, NSInteger, BOOL) =
            (void *)objc_msgSend;
        return fn(cls, factorySel, type, name, nil, nil, badge,
                  NO, NO, NO, NO, NO, 5, NO, -75, 4, NO);
    }
    case VPModernEntryFactoryWithBootstrap: {
        id (*fn)(id, SEL, NSInteger, NSString *, NSString *, NSString *,
                 BOOL, BOOL, BOOL, BOOL, BOOL, NSInteger, BOOL, NSInteger, NSInteger, BOOL) =
            (void *)objc_msgSend;
        return fn(cls, factorySel, type, name, nil, badge,
                  NO, NO, NO, NO, NO, 5, NO, -75, 4, NO);
    }
    case VPModernEntryFactoryLegacy18: {
        id (*fn)(id, SEL, NSInteger, NSString *, NSString *, NSString *,
                 BOOL, BOOL, BOOL, BOOL, NSInteger, BOOL, NSInteger, NSInteger, BOOL) =
            (void *)objc_msgSend;
        return fn(cls, factorySel, type, name, nil, badge,
                  NO, NO, NO, NO, 5, NO, -75, 4, NO);
    }
    case VPModernEntryFactoryFallback: {
        SEL entrySel = NSSelectorFromString(@"entry");
        id value = nil;
        if ([cls respondsToSelector:entrySel]) {
            value = ((id (*)(id, SEL))objc_msgSend)(cls, entrySel);
        } else if ([cls respondsToSelector:@selector(disabledEntry)]) {
            value = [[(Class<VPStatusEntry>)cls disabledEntry] copy];
        }
        if (!value) value = [cls new];
        vpStatusSafeSetValue(value, @YES, @"_enabled");
        vpStatusSafeSetValue(value, @(type), @"_type");
        vpStatusSafeSetValue(value, name, @"_string");
        vpStatusSafeSetValue(value, badge, @"_badgeString");
        vpStatusSafeSetValue(value, @5, @"_status");
        vpStatusSafeSetValue(value, @(-75), @"_rawValue");
        vpStatusSafeSetValue(value, @4, @"_displayValue");
        return value;
    }
    }
}

static id entry(unsigned line, BOOL modern) {
    unsigned radio = line ? VPCellularRadio(state, line - 1) : 0;
    // UIKit status-bar types. Both 5G modes use the same glyph.
    const NSInteger types[] = {0, 4, 6, 10, 10};
    NSString *name = line && line <= carriers.count ? carriers[line - 1] : nil;
    BOOL dualActive = VPCellularRadio(state, 0) != 0 && VPCellularRadio(state, 1) != 0;
    NSString *badge = dualActive ? (line == 1 ? @"1" : @"2") : nil;
    if (modern) {
        Class cls = NSClassFromString(@"STStatusBarDataCellularEntry");
        if (!cls) return nil;
        if (!radio) {
            return [cls respondsToSelector:@selector(disabledEntry)]
                ? [(Class<VPStatusEntry>)cls disabledEntry]
                : nil;
        }
        return modernEntry(cls, state.data == line ? types[radio] : 0, name, badge);
    }
    Class legacyCls = NSClassFromString(@"_UIStatusBarDataCellularEntry");
    if (!legacyCls) return nil;
    id value = [legacyCls new];
    if (radio) {
        vpStatusSafeSetValue(value, @YES, @"enabled");
        vpStatusSafeSetValue(value, @(state.data == line ? types[radio] : 0), @"type");
        vpStatusSafeSetValue(value, name, @"string");
        vpStatusSafeSetValue(value, badge, @"badgeString");
        vpStatusSafeSetValue(value, @5, @"status");
        vpStatusSafeSetValue(value, @4, @"displayValue");
    } else {
        vpStatusSafeSetValue(value, @NO, @"enabled");
    }
    return value;
}

static id presented(id native, BOOL modern) {
    if ((!state.enabled && !restoring) || !native) return native;
    @try {
        id data = modern ? [native mutableCopy] : [native copy];
        BOOL airplaneMode = NO;
        if (!restoring) {
            @try {
                id airplane = [native valueForKey:@"airplaneModeEntry"];
                airplaneMode = airplane && [[airplane valueForKey:@"enabled"] boolValue];
            } @catch (__unused NSException *e) {
                airplaneMode = NO;
            }
        }
        // Missing keys in a native update mean "unchanged". Explicitly
        // clear simulated entries once when the guest has no cellular radio.
        unsigned first = state.data ?: state.voice ?: VPCellularFirst(state) ?: 1;
        id primary = restoring ? [native valueForKey:@"cellularEntry"]
                               : (airplaneMode ? entry(0, modern) : entry(first, modern));
        id secondary = restoring ? [native valueForKey:@"secondaryCellularEntry"]
                                 : (airplaneMode ? entry(0, modern) : entry(3 - first, modern));
        if (!primary) primary = entry(0, modern);
        if (!secondary) secondary = entry(0, modern);
        if (!primary || !secondary) return native;
        [data setValue:primary forKey:@"cellularEntry"];
        [data setValue:secondary forKey:@"secondaryCellularEntry"];
        return modern ? [data copy] : data;
    } @catch (NSException *exception) {
        // Private display types vary across guest releases.
        return native;
    }
}

static void installBar(NSString *name, BOOL modern) {
    SEL sel = NSSelectorFromString(@"_updateWithAggregatedData:");
    Method method = class_getInstanceMethod(NSClassFromString(name), sel);
    if (!method || method_getNumberOfArguments(method) != 3) return;
    void (*original)(id, SEL, id) = (void *)method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^(id bar, id data) {
        if (!NSThread.isMainThread) {
            original(bar, sel, data);
            return;
        }
        if (data) [snapshots setObject:data forKey:bar];
        else [snapshots removeObjectForKey:bar];
        original(bar, sel, presented(data, modern));
    }));
}

void VPInstallCellularStatus(void) {
    loadCarriers();
    snapshots = [NSMapTable weakToStrongObjectsMapTable];
    int token;
    if (notify_register_dispatch(VP_CELLULAR_NOTIFICATION, &token, dispatch_get_main_queue(), ^(int t) {
        VPCellularState next = VPCellularResolveNotifyState(t, true);
        restoring = state.enabled && !next.enabled;
        state = next;
        loadCarriers();
        if (!state.enabled && !restoring) return;
        SEL sel = NSSelectorFromString(@"_updateWithAggregatedData:");
        for (id bar in snapshots.keyEnumerator.allObjects) {
            void (*update)(id, SEL, id) = (void *)[bar methodForSelector:sel];
            update(bar, sel, [snapshots objectForKey:bar]);
        }
        restoring = NO;
    }) != NOTIFY_STATUS_OK) return;
    state = VPCellularResolveNotifyState(token, true);
    installBar(@"_UIStatusBar", NO);
    installBar(@"STUIStatusBar", YES);
}
