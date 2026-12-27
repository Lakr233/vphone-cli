#import "VPhoneCellularState.h"
#import <CoreTelephony/CTCellularData.h>
#import <CoreTelephony/CTTelephonyNetworkInfo.h>
#import <objc/runtime.h>
#include <notify.h>
#include <stdatomic.h>

void VPInstallCellularStatus(void);
void VPInstallCellularSettings(void);

static _Atomic(uint64_t) current;
static NSHashTable<CTTelephonyNetworkInfo *> *observers;
static NSHashTable<CTCellularData *> *cellularDataClients;
static NSDictionary *(*nativeRadios)(id, SEL);
static NSString *(*nativeCurrentRadio)(id, SEL);
static NSString *(*nativeData)(id, SEL);
static void (*nativeSetDelegate)(id, SEL, id);
static CTCellularDataRestrictedState (*nativeRestrictedState)(id, SEL);
static void (*nativeSetRestrictionNotifier)(id, SEL, CellularDataRestrictionDidUpdateNotifier);
static NSDictionary *(*nativeSubscriberProviders)(id, SEL);
static id (*nativeSubscriberProvider)(id, SEL);
static BOOL (*nativeGetCarrierName)(id, SEL, NSMutableString *, id, NSError *__autoreleasing *);
static BOOL (*nativeGetMobileCountryCode)(id, SEL, NSMutableString *, NSMutableString *, id, NSError *__autoreleasing *);
static BOOL (*nativeGetMobileNetworkCode)(id, SEL, NSMutableString *, id, NSError *__autoreleasing *);
static BOOL (*nativeGetAllowsVOIP)(id, SEL, BOOL *, id, NSError *__autoreleasing *);
extern NSString *const kCTSIMSupportSIMStatusReady;

static NSDictionary *cachedSubscriberProfile;

static NSLock *subscriberProfileCacheLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

void VPCellularReloadSubscriberProfile(void) {
    NSDictionary *profile = VPCellularReadSubscriberProfileUncached();
    NSLock *lock = subscriberProfileCacheLock();
    [lock lock];
    cachedSubscriberProfile = profile;
    [lock unlock];
}

NSDictionary *VPCellularCachedSubscriberProfile(void) {
    NSLock *lock = subscriberProfileCacheLock();
    [lock lock];
    NSDictionary *profile = cachedSubscriberProfile;
    if (!profile) {
        profile = VPCellularReadSubscriberProfileUncached();
        cachedSubscriberProfile = profile;
    }
    [lock unlock];
    return profile;
}

static NSString *service(unsigned line) {
    return VPCellularServiceIdentifier(line);
}

static NSString *radioType(unsigned radio) {
    NSString *const types[] = {nil, CTRadioAccessTechnologyWCDMA, CTRadioAccessTechnologyLTE,
                               CTRadioAccessTechnologyNRNSA, CTRadioAccessTechnologyNR};
    return radio <= 4 ? types[radio] : nil;
}

static NSDictionary *radios(CTTelephonyNetworkInfo *info, SEL cmd) {
    VPCellularState state = VPCellularUnpack(atomic_load(&current));
    if (!state.enabled) return nativeRadios(info, cmd);
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (unsigned i = 0; i < 2; i++) {
        NSString *technology = radioType(VPCellularRadio(state, i));
        NSString *identifier = service(i + 1);
        if (technology && identifier) result[identifier] = technology;
    }
    return result.count ? [result copy] : nil;
}

static NSString *currentRadio(CTTelephonyNetworkInfo *info, SEL cmd) {
    VPCellularState state = VPCellularUnpack(atomic_load(&current));
    if (!state.enabled) return nativeCurrentRadio ? nativeCurrentRadio(info, cmd) : nil;
    return state.data ? radioType(VPCellularRadio(state, state.data - 1)) : nil;
}

static NSString *dataService(CTTelephonyNetworkInfo *info, SEL cmd) {
    VPCellularState state = VPCellularUnpack(atomic_load(&current));
    if (!state.enabled) return nativeData(info, cmd);
    return state.data ? service(state.data) : nil;
}

static void setDelegate(CTTelephonyNetworkInfo *info, SEL cmd, id delegate) {
    nativeSetDelegate(info, cmd, delegate);
    @synchronized (observers) {
        if (delegate) [observers addObject:info];
        else [observers removeObject:info];
    }
}

static CTCellularDataRestrictedState restrictedState(CTCellularData *data, SEL cmd) {
    VPCellularState state = VPCellularUnpack(atomic_load(&current));
    if (state.enabled) return kCTCellularDataNotRestricted;
    return nativeRestrictedState(data, cmd);
}

static void setRestrictionNotifier(CTCellularData *data, SEL cmd, CellularDataRestrictionDidUpdateNotifier notifier) {
    nativeSetRestrictionNotifier(data, cmd, notifier);
    @synchronized (cellularDataClients) {
        if (notifier) [cellularDataClients addObject:data];
        else [cellularDataClients removeObject:data];
    }
    if (!notifier) return;
    VPCellularState state = VPCellularUnpack(atomic_load(&current));
    if (!state.enabled) return;
    CellularDataRestrictionDidUpdateNotifier callback = [notifier copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        callback(kCTCellularDataNotRestricted);
    });
}

static NSDictionary *subscriberProfileForState(VPCellularState state) {
    NSDictionary *profile = VPCellularCachedSubscriberProfile();
    return VPCellularProfileMatchesState(profile, state) ? profile : nil;
}

static NSDictionary *subscriberProvidersForProfile(NSDictionary *profile, VPCellularState state) {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (unsigned line = 1; line <= 2; line++) {
        if (VPCellularRadio(state, line - 1) == 0) continue;
        id carrier = VPCellularCreateCarrierForLine(profile, line);
        NSString *identifier = VPCellularServiceIdentifier(line);
        if (carrier && identifier) result[identifier] = carrier;
    }
    return result.count ? [result copy] : nil;
}

static NSDictionary *subscriberProviders(CTTelephonyNetworkInfo *info, SEL cmd) {
    VPCellularState state = VPCellularUnpack(atomic_load(&current));
    NSDictionary *profile = subscriberProfileForState(state);
    NSDictionary *result = profile ? subscriberProvidersForProfile(profile, state) : nil;
    if (result) return result;
    return nativeSubscriberProviders ? nativeSubscriberProviders(info, cmd) : nil;
}

static id subscriberProvider(CTTelephonyNetworkInfo *info, SEL cmd) {
    VPCellularState state = VPCellularUnpack(atomic_load(&current));
    NSDictionary *profile = subscriberProfileForState(state);
    if (profile) {
        id carrier = VPCellularCreateCarrierForLine(profile, VPCellularPrimaryLine(state));
        if (carrier) return carrier;
    }
    return nativeSubscriberProvider ? nativeSubscriberProvider(info, cmd) : nil;
}

static BOOL getCarrierName(CTTelephonyNetworkInfo *info, SEL cmd, NSMutableString *name,
                           id context, NSError *__autoreleasing *error) {
    VPCellularState state = VPCellularUnpack(atomic_load(&current));
    NSDictionary *profile = VPCellularCachedSubscriberProfile();
    if (VPCellularProfileMatchesContext(profile, state, context) &&
        [name respondsToSelector:@selector(setString:)]) {
        [name setString:profile[@"carrierName"]];
        if (error) *error = nil;
        return YES;
    }
    return nativeGetCarrierName ? nativeGetCarrierName(info, cmd, name, context, error) : NO;
}

static BOOL getMobileCountryCode(CTTelephonyNetworkInfo *info, SEL cmd, NSMutableString *mcc,
                                 NSMutableString *iso, id context, NSError *__autoreleasing *error) {
    VPCellularState state = VPCellularUnpack(atomic_load(&current));
    NSDictionary *profile = VPCellularCachedSubscriberProfile();
    if (VPCellularProfileMatchesContext(profile, state, context) &&
        [mcc respondsToSelector:@selector(setString:)] && [iso respondsToSelector:@selector(setString:)]) {
        [mcc setString:profile[@"mcc"]];
        [iso setString:profile[@"isoCountryCode"]];
        if (error) *error = nil;
        return YES;
    }
    return nativeGetMobileCountryCode
               ? nativeGetMobileCountryCode(info, cmd, mcc, iso, context, error)
               : NO;
}

static BOOL getMobileNetworkCode(CTTelephonyNetworkInfo *info, SEL cmd, NSMutableString *mnc,
                                 id context, NSError *__autoreleasing *error) {
    VPCellularState state = VPCellularUnpack(atomic_load(&current));
    NSDictionary *profile = VPCellularCachedSubscriberProfile();
    if (VPCellularProfileMatchesContext(profile, state, context) &&
        [mnc respondsToSelector:@selector(setString:)]) {
        [mnc setString:profile[@"mnc"]];
        if (error) *error = nil;
        return YES;
    }
    return nativeGetMobileNetworkCode ? nativeGetMobileNetworkCode(info, cmd, mnc, context, error) : NO;
}

static BOOL getAllowsVOIP(CTTelephonyNetworkInfo *info, SEL cmd, BOOL *allows,
                          id context, NSError *__autoreleasing *error) {
    VPCellularState state = VPCellularUnpack(atomic_load(&current));
    NSDictionary *profile = VPCellularCachedSubscriberProfile();
    if (!VPCellularProfileMatchesContext(profile, state, context))
        return nativeGetAllowsVOIP ? nativeGetAllowsVOIP(info, cmd, allows, context, error) : NO;
    if (allows) *allows = [profile[@"allowsVOIP"] boolValue];
    if (error) *error = nil;
    return YES;
}

static void swizzleNetworkInfoGetters(Class cls) {
    SEL sel = @selector(getCarrierName:forContext:withError:);
    Method m = class_getInstanceMethod(cls, sel);
    if (m && strcmp(method_getTypeEncoding(m), "B40@0:8@16@24^@32") == 0) {
        nativeGetCarrierName = (void *)method_getImplementation(m);
        method_setImplementation(m, (IMP)getCarrierName);
    }
    sel = @selector(getMobileCountryCode:andIsoCountryCode:forContext:withError:);
    m = class_getInstanceMethod(cls, sel);
    if (m && strcmp(method_getTypeEncoding(m), "B48@0:8@16@24@32^@40") == 0) {
        nativeGetMobileCountryCode = (void *)method_getImplementation(m);
        method_setImplementation(m, (IMP)getMobileCountryCode);
    }
    sel = @selector(getMobileNetworkCode:forContext:withError:);
    m = class_getInstanceMethod(cls, sel);
    if (m && strcmp(method_getTypeEncoding(m), "B40@0:8@16@24^@32") == 0) {
        nativeGetMobileNetworkCode = (void *)method_getImplementation(m);
        method_setImplementation(m, (IMP)getMobileNetworkCode);
    }
    sel = @selector(getAllowsVOIP:forContext:withError:);
    m = class_getInstanceMethod(cls, sel);
    if (m && strcmp(method_getTypeEncoding(m), "B40@0:8^B16@24^@32") == 0) {
        nativeGetAllowsVOIP = (void *)method_getImplementation(m);
        method_setImplementation(m, (IMP)getAllowsVOIP);
    }
}

static void swizzleClientObjectGetter(Class cls, NSString *name, id (^value)(NSDictionary *)) {
    SEL sel = NSSelectorFromString(name);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m || strcmp(method_getTypeEncoding(m), "@32@0:8@16^@24") != 0) return;
    IMP original = method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^id(id obj, id context, NSError *__autoreleasing *error) {
        VPCellularState state = VPCellularUnpack(atomic_load(&current));
        NSDictionary *profile = VPCellularCachedSubscriberProfile();
        if (VPCellularProfileMatchesContext(profile, state, context)) {
            id result = value(profile);
            if (result) {
                if (error) *error = nil;
                return result;
            }
        }
        return ((id (*)(id, SEL, id, NSError *__autoreleasing *))original)(obj, sel, context, error);
    }));
}

static void installClientHooks(void) {
    Class client = NSClassFromString(@"CoreTelephonyClient");
    if (!client) return;
    swizzleClientObjectGetter(client, @"getPhoneNumber:error:", ^id(NSDictionary *profile) {
        return VPCellularCreatePhoneNumberInfo(profile);
    });
    swizzleClientObjectGetter(client, @"getLocalizedOperatorName:error:", ^id(NSDictionary *profile) {
        return profile[@"carrierName"];
    });
    swizzleClientObjectGetter(client, @"getEnglishCarrierNameFor:error:", ^id(NSDictionary *profile) {
        return profile[@"carrierName"];
    });
    swizzleClientObjectGetter(client, @"getOperatorName:error:", ^id(NSDictionary *profile) {
        return profile[@"carrierName"];
    });
    swizzleClientObjectGetter(client, @"copyMobileCountryCode:error:", ^id(NSDictionary *profile) {
        return profile[@"mcc"];
    });
    swizzleClientObjectGetter(client, @"copyLastKnownMobileCountryCode:error:", ^id(NSDictionary *profile) {
        return profile[@"mcc"];
    });
    swizzleClientObjectGetter(client, @"copyMobileSubscriberCountryCode:error:", ^id(NSDictionary *profile) {
        return profile[@"mcc"];
    });
    swizzleClientObjectGetter(client, @"copyMobileNetworkCode:error:", ^id(NSDictionary *profile) {
        return profile[@"mnc"];
    });
    swizzleClientObjectGetter(client, @"copyMobileSubscriberNetworkCode:error:", ^id(NSDictionary *profile) {
        return profile[@"mnc"];
    });
    swizzleClientObjectGetter(client, @"copyMobileSubscriberIsoCountryCode:error:", ^id(NSDictionary *profile) {
        return [(NSString *)profile[@"isoCountryCode"] uppercaseString];
    });
    swizzleClientObjectGetter(client, @"getSIMStatus:error:", ^id(__unused NSDictionary *profile) {
        return kCTSIMSupportSIMStatusReady;
    });
}

static void installSubscriberHooks(void) {
    Class cls = CTTelephonyNetworkInfo.class;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    SEL providersSel = @selector(serviceSubscriberCellularProviders);
    Method providers = class_getInstanceMethod(cls, providersSel);
    if (providers) {
        nativeSubscriberProviders = (void *)method_getImplementation(providers);
        method_setImplementation(providers, (IMP)subscriberProviders);
    }
    SEL providerSel = @selector(subscriberCellularProvider);
    Method provider = class_getInstanceMethod(cls, providerSel);
    if (provider) {
        nativeSubscriberProvider = (void *)method_getImplementation(provider);
        method_setImplementation(provider, (IMP)subscriberProvider);
    }
#pragma clang diagnostic pop
    swizzleNetworkInfoGetters(cls);
    installClientHooks();
}

static void refresh(int token, bool deliver) {
    VPCellularState next = VPCellularResolveNotifyState(token, false);
    VPCellularState old = VPCellularUnpack(atomic_exchange(&current, VPCellularPack(next)));
    if (!deliver || (!old.enabled && !next.enabled)) return;

    if (old.enabled != next.enabled && cellularDataClients) {
        NSArray<CTCellularData *> *dataClients;
        @synchronized (cellularDataClients) { dataClients = cellularDataClients.allObjects; }
        for (CTCellularData *data in dataClients) {
            CellularDataRestrictionDidUpdateNotifier notifier = data.cellularDataRestrictionDidUpdateNotifier;
            if (!notifier) continue;
            CTCellularDataRestrictedState nextState = next.enabled
                ? kCTCellularDataNotRestricted
                : nativeRestrictedState(data, @selector(restrictedState));
            CellularDataRestrictionDidUpdateNotifier callback = [notifier copy];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                callback(nextState);
            });
        }
    }

    for (unsigned i = 0; i < 2; i++) {
        unsigned oldRadio = old.enabled ? VPCellularRadio(old, i) : 0;
        unsigned nextRadio = next.enabled ? VPCellularRadio(next, i) : 0;
        if (oldRadio == nextRadio) continue;
        [NSNotificationCenter.defaultCenter postNotificationName:CTServiceRadioAccessTechnologyDidChangeNotification
                                                         object:service(i + 1)];
    }
    unsigned oldDataRadio = (old.enabled && old.data) ? VPCellularRadio(old, old.data - 1) : 0;
    unsigned nextDataRadio = (next.enabled && next.data) ? VPCellularRadio(next, next.data - 1) : 0;
    if (oldDataRadio != nextDataRadio) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [NSNotificationCenter.defaultCenter postNotificationName:CTRadioAccessTechnologyDidChangeNotification
                                                         object:radioType(nextDataRadio)];
#pragma clang diagnostic pop
    }
    if (old.enabled == next.enabled && old.data == next.data) return;
    NSArray *clients;
    @synchronized (observers) { clients = observers.allObjects; }
    for (CTTelephonyNetworkInfo *info in clients) {
        NSString *identifier = info.dataServiceIdentifier;
        id<CTTelephonyNetworkInfoDelegate> delegate = info.delegate;
        // The delegate takes a nonnull identifier. Radio notifications cover loss of service.
        if (identifier && [delegate respondsToSelector:@selector(dataServiceIdentifierDidChange:)])
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                [delegate dataServiceIdentifierDidChange:identifier];
            });
    }
}

__attribute__((constructor)) static void installCellular(void) {
    @autoreleasepool {
        NSString *process = NSProcessInfo.processInfo.processName;
        if ([process isEqualToString:@"SpringBoard"] || [process isEqualToString:@"Preferences"]) {
            // Private Settings and status bar hooks are supported on iOS / iPadOS 18, 26, and 27.
            NSOperatingSystemVersion version = NSProcessInfo.processInfo.operatingSystemVersion;
            if (version.majorVersion < 18) return;
            if ([process isEqualToString:@"Preferences"]) {
                VPInstallCellularSettings();
                return;
            }
            VPInstallCellularStatus();
            return;
        }
        Class cls = CTTelephonyNetworkInfo.class;
        Method r = class_getInstanceMethod(cls, @selector(serviceCurrentRadioAccessTechnology));
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        Method c = class_getInstanceMethod(cls, @selector(currentRadioAccessTechnology));
#pragma clang diagnostic pop
        Method d = class_getInstanceMethod(cls, @selector(dataServiceIdentifier));
        Method s = class_getInstanceMethod(cls, @selector(setDelegate:));
        if (!r || !d || !s) return;
        dispatch_queue_t queue = dispatch_queue_create("com.vphone.cellular", DISPATCH_QUEUE_SERIAL_INACTIVE);
        int token;
        if (notify_register_dispatch(VP_CELLULAR_NOTIFICATION, &token, queue, ^(int t) {
            VPCellularReloadSubscriberProfile();
            refresh(t, true);
        }) != NOTIFY_STATUS_OK) {
            dispatch_activate(queue);
            return;
        }
        observers = [NSHashTable weakObjectsHashTable];
        VPCellularReloadSubscriberProfile();
        refresh(token, false);
        nativeRadios = (void *)method_getImplementation(r);
        if (c) nativeCurrentRadio = (void *)method_getImplementation(c);
        nativeData = (void *)method_getImplementation(d);
        nativeSetDelegate = (void *)method_getImplementation(s);
        method_setImplementation(r, (IMP)radios);
        if (c) method_setImplementation(c, (IMP)currentRadio);
        method_setImplementation(d, (IMP)dataService);
        method_setImplementation(s, (IMP)setDelegate);
        installSubscriberHooks();

        Class dataCls = CTCellularData.class;
        Method rs = class_getInstanceMethod(dataCls, @selector(restrictedState));
        Method sn = class_getInstanceMethod(dataCls, @selector(setCellularDataRestrictionDidUpdateNotifier:));
        if (rs && sn) {
            cellularDataClients = [NSHashTable weakObjectsHashTable];
            nativeRestrictedState = (void *)method_getImplementation(rs);
            nativeSetRestrictionNotifier = (void *)method_getImplementation(sn);
            method_setImplementation(rs, (IMP)restrictedState);
            method_setImplementation(sn, (IMP)setRestrictionNotifier);
        }
        dispatch_activate(queue);
    }
}
