/*
 * Applies configd's network preferences
 * (/var/preferences/SystemConfiguration/preferences.plist) as they are.
 * IcliKit reads and changes them (GuestAPI+NetworkConfig.swift), but only
 * applies what it changed itself.
 *
 * iOS ships SCPreferences but its SDK marks the calls unavailable, so every
 * entry point is resolved with dlsym, as vphoned_touch.m does for IOKit.
 * Applying needs com.apple.SystemConfiguration.SCPreferences-write-access,
 * which vphoned already carries.
 */

#import <Foundation/Foundation.h>
#import <SystemConfiguration/SystemConfiguration.h>
#include <dlfcn.h>

#import "VphonedNative.h"

typedef SCPreferencesRef (*CreateFn)(CFAllocatorRef, CFStringRef, CFStringRef);
typedef Boolean (*LockFn)(SCPreferencesRef, Boolean);
typedef Boolean (*PrefsFn)(SCPreferencesRef);
typedef int (*ErrorFn)(void);

static CreateFn pCreate;
static LockFn pLock;
static PrefsFn pUnlock, pApply;
static ErrorFn pError;

static BOOL vp_network_load(NSString **error) {
    static BOOL loaded;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *sc = dlopen("/System/Library/Frameworks/SystemConfiguration.framework/SystemConfiguration", RTLD_NOW);
        if (!sc) return;
        pCreate = (CreateFn)dlsym(sc, "SCPreferencesCreate");
        pLock = (LockFn)dlsym(sc, "SCPreferencesLock");
        pUnlock = (PrefsFn)dlsym(sc, "SCPreferencesUnlock");
        pApply = (PrefsFn)dlsym(sc, "SCPreferencesApplyChanges");
        pError = (ErrorFn)dlsym(sc, "SCError");
        loaded = pCreate && pLock && pUnlock && pApply && pError;
    });
    if (!loaded && error) *error = @"SCPreferences is not available on this guest";
    return loaded;
}

static NSString *vp_sc_error(NSString *step) {
    return [NSString stringWithFormat:@"%@ failed (SCError %d)", step, pError ? pError() : -1];
}

BOOL vp_preferences_apply(NSString **error) {
    if (!vp_network_load(error)) return NO;
    SCPreferencesRef prefs = pCreate(NULL, CFSTR("vphoned"), NULL);
    if (!prefs) {
        if (error) *error = vp_sc_error(@"SCPreferencesCreate");
        return NO;
    }
    BOOL applied = NO;
    if (!pLock(prefs, true)) {
        if (error) *error = vp_sc_error(@"SCPreferencesLock");
    } else {
        applied = pApply(prefs);
        if (!applied && error) *error = vp_sc_error(@"SCPreferencesApplyChanges");
        pUnlock(prefs);
    }
    CFRelease(prefs);
    return applied;
}
