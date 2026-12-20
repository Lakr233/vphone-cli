#import "VPhoneCellularState.h"
#import <objc/runtime.h>
#include <notify.h>

// SpringBoard hosts the status bar on behalf of foreground apps. Change
// only its display data, keeping the native snapshot for immediate restore.
@protocol VPStatusEntry
+ (id)entryWithType:(NSInteger)type stringValue:(NSString *)name crossfadeStringValue:(NSString *)crossfade
    badgeStringValue:(NSString *)badge wifiCalling:(BOOL)wifi callForwarding:(BOOL)forward
    showsSOSWhenDisabled:(BOOL)showSOS sosAvailable:(BOOL)sos isBootstrapCellular:(BOOL)bootstrap
    status:(NSInteger)status lowDataMode:(BOOL)low rawValue:(NSInteger)raw
    displayValue:(NSInteger)bars displayRawValue:(BOOL)displayRaw;
+ (id)disabledEntry;
@end

static VPCellularState state;
static BOOL restoring;
static NSArray *carriers;

static void loadCarriers(void) {
    CFPreferencesSynchronize(VP_CELLULAR_DOMAIN);
    id value = CFBridgingRelease(CFPreferencesCopyValue(VP_CELLULAR_NAMES, VP_CELLULAR_DOMAIN));
    carriers = [value isKindOfClass:NSArray.class] && [value count] == 2 &&
        [value[0] isKindOfClass:NSString.class] && [value[1] isKindOfClass:NSString.class]
        ? value : @[@"Test Carrier 1", @"Test Carrier 2"];
}
static NSMapTable *snapshots;

static id entry(unsigned line, BOOL modern) {
    unsigned radio = line ? VPCellularRadio(state, line - 1) : 0;
    // UIKit status-bar types. Both 5G modes use the same glyph.
    const NSInteger types[] = {0, 4, 6, 10, 10};
    NSString *name = line ? carriers[line - 1] : nil;
    NSString *badge = line == 1 ? @"1" : @"2";
    if (modern) {
        Class<VPStatusEntry> cls = NSClassFromString(@"STStatusBarDataCellularEntry");
        if (!radio) return [cls disabledEntry];
        return [cls entryWithType:(state.data == line ? types[radio] : 0) stringValue:name crossfadeStringValue:nil
                 badgeStringValue:badge wifiCalling:NO callForwarding:NO showsSOSWhenDisabled:NO
                 sosAvailable:NO isBootstrapCellular:NO status:5 lowDataMode:NO
                 rawValue:-75 displayValue:4 displayRawValue:NO];
    }
    id value = [NSClassFromString(@"_UIStatusBarDataCellularEntry") new];
    if (radio) {
        [value setValuesForKeysWithDictionary:@{@"enabled": @YES, @"type": @(state.data == line ? types[radio] : 0),
            @"string": name, @"badgeString": badge, @"status": @5, @"displayValue": @4}];
    } else {
        [value setValue:@NO forKey:@"enabled"];
    }
    return value;
}

static id presented(id native, BOOL modern) {
    if ((!state.enabled && !restoring) || !native) return native;
    @try {
        id data = modern ? [native mutableCopy] : [native copy];
        // Missing keys in a native update mean "unchanged". Explicitly
        // clear simulated entries once when the guest has no cellular radio.
        unsigned first = state.data ?: state.voice ?: 1;
        id primary = restoring ? [native valueForKey:@"cellularEntry"] : entry(first, modern);
        id secondary = restoring ? [native valueForKey:@"secondaryCellularEntry"]
                                 : entry(3 - first, modern);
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
        uint64_t bits;
        if (notify_get_state(t, &bits) != NOTIFY_STATUS_OK) return;
        VPCellularState next = VPCellularUnpack(bits);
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
    uint64_t bits;
    if (notify_get_state(token, &bits) == NOTIFY_STATUS_OK) state = VPCellularUnpack(bits);
    installBar(@"_UIStatusBar", NO);
    installBar(@"STUIStatusBar", YES);
}
