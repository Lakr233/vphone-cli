#import "VPhoneCellularState.h"
#import <CoreTelephony/CTTelephonyNetworkInfo.h>
#import <objc/runtime.h>
#include <notify.h>
#include <stdatomic.h>

void VPInstallCellularStatus(void);
void VPInstallCellularSettings(void);

static _Atomic(uint64_t) current;
static NSHashTable<CTTelephonyNetworkInfo *> *observers;
static NSDictionary *(*nativeRadios)(id, SEL);
static NSString *(*nativeCurrentRadio)(id, SEL);
static NSString *(*nativeData)(id, SEL);
static void (*nativeSetDelegate)(id, SEL, id);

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

static void refresh(int token, bool deliver) {
    uint64_t bits;
    if (notify_get_state(token, &bits) != NOTIFY_STATUS_OK) return;
    VPCellularState next = VPCellularUnpack(bits);
    VPCellularState old = VPCellularUnpack(atomic_exchange(&current, VPCellularPack(next)));
    if (!deliver || (!old.enabled && !next.enabled)) return;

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
            // The private Settings and status bar models were verified on iOS 27.2.
            NSOperatingSystemVersion version = NSProcessInfo.processInfo.operatingSystemVersion;
            if (version.majorVersion != 27 || version.minorVersion != 2) return;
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
            refresh(t, true);
        }) != NOTIFY_STATUS_OK) {
            dispatch_activate(queue);
            return;
        }
        observers = [NSHashTable weakObjectsHashTable];
        refresh(token, false);
        nativeRadios = (void *)method_getImplementation(r);
        if (c) nativeCurrentRadio = (void *)method_getImplementation(c);
        nativeData = (void *)method_getImplementation(d);
        nativeSetDelegate = (void *)method_getImplementation(s);
        method_setImplementation(r, (IMP)radios);
        if (c) method_setImplementation(c, (IMP)currentRadio);
        method_setImplementation(d, (IMP)dataService);
        method_setImplementation(s, (IMP)setDelegate);
        dispatch_activate(queue);
    }
}
