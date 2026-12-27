#pragma once
#import <Foundation/Foundation.h>
#include <notify.h>
#include <string.h>
#include <sys/sysctl.h>

#ifndef VP_CELLULAR_NOTIFICATION
#define VP_CELLULAR_NOTIFICATION "com.vphone.cellular.changed"
#endif

typedef struct {
    bool enabled;
    uint8_t radio[2]; // Off, WCDMA, LTE, NR NSA, NR
    uint8_t data;     // 1-based, or zero when cellular data is off
    uint8_t disabled; // Bit per installed line. Keep its radio while disabled.
    uint8_t voice;
} VPCellularState;

#define VP_CELLULAR_BITS 13
#define VP_CELLULAR_MASK ((1ULL << VP_CELLULAR_BITS) - 1)
#define VP_CELLULAR_NOTIFY_SEEDED (1ULL << VP_CELLULAR_BITS)
#define VP_CELLULAR_DOMAIN CFSTR("com.apple.backboardd"), CFSTR("mobile"), kCFPreferencesAnyHost
#define VP_CELLULAR_STATE_KEY CFSTR("VPhoneCellularServices")
#define VP_CELLULAR_NAMES CFSTR("VPhoneCellularCarriers")
#define VP_CELLULAR_SUBSCRIBER_KEY CFSTR("VPhoneCellularSubscriber")
#define VP_CELLULAR_DEFAULT_CARRIER_1 @"Carrier"
#define VP_CELLULAR_DEFAULT_CARRIER_2 @"Carrier 2"
// Neutral ITU test network and reserved user-assigned country code.
#define VP_CELLULAR_DEFAULT_PHONE_MCC @"001"
#define VP_CELLULAR_DEFAULT_PHONE_MNC @"01"
#define VP_CELLULAR_DEFAULT_PHONE_ISO @"zz"

static inline uint8_t VPCellularRadio(VPCellularState s, unsigned index) {
    return index < 2 && !(s.disabled & (1 << index)) ? s.radio[index] : 0;
}

static inline uint8_t VPCellularFirst(VPCellularState s) {
    return VPCellularRadio(s, 0) ? 1 : VPCellularRadio(s, 1) ? 2 : 0;
}

static inline unsigned VPCellularPrimaryLine(VPCellularState s) {
    if (s.data && VPCellularRadio(s, s.data - 1)) return s.data;
    if (s.voice && VPCellularRadio(s, s.voice - 1)) return s.voice;
    return VPCellularFirst(s);
}

static inline VPCellularState VPCellularToggle(VPCellularState s, unsigned slot, bool on) {
    if (slot < 1 || slot > 2 || !s.radio[slot - 1]) return s;
    unsigned bit = 1 << (slot - 1);
    if (on) s.disabled &= ~bit;
    else s.disabled |= bit;
    if (!VPCellularRadio(s, s.voice - 1)) s.voice = VPCellularFirst(s);
    if (s.data && !VPCellularRadio(s, s.data - 1)) s.data = VPCellularFirst(s);
    return s;
}

static inline bool VPCellularValid(VPCellularState s) {
    if (s.radio[0] > 4 || s.radio[1] > 4) return false;
    unsigned installed = !!s.radio[0] | (!!s.radio[1] << 1);
    if (s.disabled & ~installed) return false;
    if (s.voice ? !VPCellularRadio(s, s.voice - 1) : VPCellularFirst(s) != 0) return false;
    return !s.data || VPCellularRadio(s, s.data - 1);
}

// Publish both radios and the selected data service atomically.
static inline uint64_t VPCellularPack(VPCellularState s) {
    return s.enabled | (s.radio[0] << 1) | (s.radio[1] << 4) | (s.data << 7) |
        (s.disabled << 9) | (s.voice << 11);
}

static inline VPCellularState VPCellularUnpack(uint64_t bits) {
    VPCellularState s = {bits & 1, {(bits >> 1) & 7, (bits >> 4) & 7}, (bits >> 7) & 3,
                         (bits >> 9) & 3, (bits >> 11) & 3};
    if (bits > VP_CELLULAR_MASK || !VPCellularValid(s)) return (VPCellularState){0};
    return s;
}

static inline uint64_t VPCellularEncodeNotify(VPCellularState s) {
    return VPCellularPack(s) | VP_CELLULAR_NOTIFY_SEEDED;
}

static inline bool VPCellularDecodeNotify(uint64_t raw, VPCellularState *out) {
    if ((raw & VP_CELLULAR_NOTIFY_SEEDED) == 0) return false;
    uint64_t bits = raw & ~VP_CELLULAR_NOTIFY_SEEDED;
    if (bits > VP_CELLULAR_MASK) return false;
    VPCellularState s = {bits & 1, {(bits >> 1) & 7, (bits >> 4) & 7}, (bits >> 7) & 3,
                         (bits >> 9) & 3, (bits >> 11) & 3};
    if (!VPCellularValid(s)) return false;
    if (out) *out = s;
    return true;
}

static inline bool VPCellularMachineIsPhone(const char *machine) {
    return machine != NULL && strncmp(machine, "iPhone", 6) == 0;
}

static inline bool VPCellularMachineIsCellularPad(const char *machine) {
    if (!machine) return false;
    static const char *const kCellularPads[] = {
        "iPad13,19",
        "iPad14,2",
        "iPad14,4",
        "iPad14,6",
        "iPad14,9",
        "iPad14,11",
        "iPad15,4",
        "iPad15,6",
        "iPad15,8",
        "iPad16,2",
        "iPad16,4",
        "iPad16,6",
        "iPad16,9",
        "iPad16,11",
        "iPad17,2",
        "iPad17,4",
    };
    for (size_t i = 0; i < sizeof(kCellularPads) / sizeof(kCellularPads[0]); i++) {
        if (strcmp(machine, kCellularPads[i]) == 0) return true;
    }
    return false;
}

static inline bool VPCellularMachineSupportsCellular(const char *machine) {
    return VPCellularMachineIsPhone(machine) || VPCellularMachineIsCellularPad(machine);
}

static inline VPCellularState VPCellularDefaultStateForMachine(const char *machine) {
    if (!VPCellularMachineSupportsCellular(machine)) return (VPCellularState){0};
    return (VPCellularState){ .enabled = true, .radio = {4, 0}, .data = 1, .disabled = 0, .voice = 1 };
}

static inline const char *VPCellularCurrentMachine(void) {
    static char machine[64];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        size_t size = sizeof(machine);
        if (sysctlbyname("hw.machine", machine, &size, NULL, 0) != 0 || size == 0) {
            machine[0] = '\0';
        } else {
            machine[sizeof(machine) - 1] = '\0';
        }
    });
    return machine;
}

static inline bool VPCellularDeviceIsPhone(void) {
    return VPCellularMachineIsPhone(VPCellularCurrentMachine());
}

static inline VPCellularState VPCellularDefaultState(void) {
    return VPCellularDefaultStateForMachine(VPCellularCurrentMachine());
}

static inline VPCellularState VPCellularReadStoredOrDefault(VPCellularState fallback) {
    CFPreferencesSynchronize(VP_CELLULAR_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyValue(VP_CELLULAR_STATE_KEY, VP_CELLULAR_DOMAIN));
    if (![stored isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)stored) == CFBooleanGetTypeID() ||
        CFNumberIsFloatType((__bridge CFNumberRef)stored)) {
        return fallback;
    }
    uint64_t bits = [(NSNumber *)stored unsignedLongLongValue];
    // Older local builds stored just the radios and the data selection.
    if (bits < 512) bits |= (uint64_t)((bits & 14) ? 1 : (bits & 112) ? 2 : 0) << 11;
    if (bits > VP_CELLULAR_MASK) return fallback;
    VPCellularState s = {bits & 1, {(bits >> 1) & 7, (bits >> 4) & 7}, (bits >> 7) & 3,
                         (bits >> 9) & 3, (bits >> 11) & 3};
    return VPCellularValid(s) ? s : fallback;
}

static inline VPCellularState VPCellularResolveNotifyState(int token, bool allowPreferencesFallback) {
    uint64_t raw = 0;
    VPCellularState state;
    if (notify_get_state(token, &raw) == NOTIFY_STATUS_OK && VPCellularDecodeNotify(raw, &state)) {
        return state;
    }
    VPCellularState fallback = VPCellularDefaultState();
    return allowPreferencesFallback ? VPCellularReadStoredOrDefault(fallback) : fallback;
}

static inline NSString *VPCellularValidatedCarrier(id value, NSString *fallback) {
    if (![value isKindOfClass:NSString.class]) return fallback;
    NSString *name = (NSString *)value;
    if (!name.length || name.length > 32) return fallback;
    NSCharacterSet *whitespace = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    if (![[name stringByTrimmingCharactersInSet:whitespace] isEqualToString:name]) return fallback;
    static NSCharacterSet *disallowed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *set = [NSCharacterSet.controlCharacterSet mutableCopy];
        [set formUnionWithCharacterSet:NSCharacterSet.newlineCharacterSet];
        disallowed = [set copy];
    });
    if ([name rangeOfCharacterFromSet:disallowed].location != NSNotFound) return fallback;
    return name;
}

// CFPreferences with an explicit mobile user is not readable from inside a
// sandboxed app, though the same preference file is world-readable. Fall back
// to that file so apps see the same simulated subscriber as Settings and the
// status bar.
static inline id VPCellularReadStoredPreference(CFStringRef key) {
    CFPreferencesSynchronize(VP_CELLULAR_DOMAIN);
    id stored = CFBridgingRelease(CFPreferencesCopyValue(key, VP_CELLULAR_DOMAIN));
    if (stored) return stored;
    NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:@"/private/var/mobile/Library/Preferences/com.apple.backboardd.plist"];
    return [plist isKindOfClass:NSDictionary.class] ? plist[(__bridge NSString *)key] : nil;
}

static inline NSArray<NSString *> *VPCellularReadCarriers(void) {
    id stored = VPCellularReadStoredPreference(VP_CELLULAR_NAMES);
    NSArray *pair = [stored isKindOfClass:NSArray.class] && [(NSArray *)stored count] == 2 ? (NSArray *)stored : nil;
    NSString *carrier1 = VPCellularValidatedCarrier(pair ? pair[0] : nil, VP_CELLULAR_DEFAULT_CARRIER_1);
    NSString *carrier2 = VPCellularValidatedCarrier(pair ? pair[1] : nil, VP_CELLULAR_DEFAULT_CARRIER_2);
    return @[carrier1, carrier2];
}

static inline NSString *VPCellularValidatedText(id value, NSUInteger maxLength, NSString *fallback) {
    if (![value isKindOfClass:NSString.class]) return fallback;
    NSString *text = [(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!text.length || text.length > maxLength) return fallback;
    static NSCharacterSet *disallowed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *set = [NSCharacterSet.controlCharacterSet mutableCopy];
        [set formUnionWithCharacterSet:NSCharacterSet.newlineCharacterSet];
        disallowed = [set copy];
    });
    if ([text rangeOfCharacterFromSet:disallowed].location != NSNotFound) return fallback;
    return text;
}

static inline NSString *VPCellularValidatedPhoneNumber(id value) {
    if (![value isKindOfClass:NSString.class]) return @"";
    NSString *text = [(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!text.length || text.length > 32) return @"";
    NSMutableCharacterSet *allowed = [NSMutableCharacterSet decimalDigitCharacterSet];
    [allowed addCharactersInString:@"+() -"];
    if ([text rangeOfCharacterFromSet:allowed.invertedSet].location != NSNotFound) return @"";
    NSUInteger digits = 0;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c >= '0' && c <= '9') digits++;
        else if (c > 0x7f) return @"";
    }
    return digits >= 7 ? text : @"";
}

static inline NSString *VPCellularValidatedDigits(id value, NSUInteger minLength, NSUInteger maxLength, NSString *fallback) {
    if (![value isKindOfClass:NSString.class]) return fallback;
    NSString *text = [(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (text.length < minLength || text.length > maxLength) return fallback;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c < '0' || c > '9') return fallback;
    }
    return text;
}

static inline NSString *VPCellularValidatedISO(id value, NSString *fallback) {
    if (![value isKindOfClass:NSString.class]) return fallback;
    NSString *text = [(NSString *)value lowercaseString];
    if (text.length != 2) return fallback;
    for (NSUInteger i = 0; i < 2; i++) {
        unichar c = [text characterAtIndex:i];
        if (c < 'a' || c > 'z') return fallback;
    }
    return text;
}

// Resolve a stored subscriber dictionary into the validated profile used by
// the simulation. Pure helper so the defaults, validation and line selection
// can be covered by host tests.
static inline NSDictionary *VPCellularBuildSubscriberProfile(NSDictionary *stored, NSArray *carriers) {
    NSArray<NSString *> *resolvedCarriers = @[VP_CELLULAR_DEFAULT_CARRIER_1, VP_CELLULAR_DEFAULT_CARRIER_2];
    if ([carriers isKindOfClass:NSArray.class] && carriers.count == 2) {
        resolvedCarriers = @[
            VPCellularValidatedCarrier(carriers[0], VP_CELLULAR_DEFAULT_CARRIER_1),
            VPCellularValidatedCarrier(carriers[1], VP_CELLULAR_DEFAULT_CARRIER_2),
        ];
    }
    NSDictionary *d = [stored isKindOfClass:NSDictionary.class] ? stored : @{};
    unsigned line = [d[@"line"] isKindOfClass:NSNumber.class] ? [d[@"line"] unsignedIntValue] : 1;
    if (line < 1 || line > 2) line = 1;
    NSString *phone = VPCellularValidatedPhoneNumber(d[@"phoneNumber"]);
    NSString *label = VPCellularValidatedText(d[@"label"], 32, @"mobile");
    NSString *carrier = VPCellularValidatedCarrier(d[@"carrierName"], resolvedCarriers[line - 1]);
    NSString *mcc = VPCellularValidatedDigits(d[@"mcc"], 3, 3, VP_CELLULAR_DEFAULT_PHONE_MCC);
    NSString *mnc = VPCellularValidatedDigits(d[@"mnc"], 2, 3, VP_CELLULAR_DEFAULT_PHONE_MNC);
    NSString *iso = VPCellularValidatedISO(d[@"isoCountryCode"], VP_CELLULAR_DEFAULT_PHONE_ISO);
    BOOL allowsVOIP = [d[@"allowsVOIP"] isKindOfClass:NSNumber.class] ? [d[@"allowsVOIP"] boolValue] : YES;
    return @{@"phoneNumber": phone, @"label": label, @"carrierName": carrier,
             @"mcc": mcc, @"mnc": mnc, @"isoCountryCode": iso,
             @"allowsVOIP": @(allowsVOIP), @"line": @(line), @"carriers": resolvedCarriers};
}

// Uncached load: only called by the process cache and on notification refresh.
static inline NSDictionary *VPCellularReadSubscriberProfileUncached(void) {
    id stored = VPCellularReadStoredPreference(VP_CELLULAR_SUBSCRIBER_KEY);
    return VPCellularBuildSubscriberProfile(stored, VPCellularReadCarriers());
}

// Process-wide snapshot, owned by VPhoneCellular.m and refreshed when
// VP_CELLULAR_NOTIFICATION fires. Hot CoreTelephony getters use this cache.
NSDictionary *VPCellularCachedSubscriberProfile(void);
void VPCellularReloadSubscriberProfile(void);

static inline bool VPCellularProfileMatchesState(NSDictionary *profile, VPCellularState state) {
    if (!state.enabled || ![profile[@"phoneNumber"] length]) return false;
    unsigned line = [profile[@"line"] unsignedIntValue];
    return line >= 1 && line <= 2 && VPCellularRadio(state, line - 1) != 0;
}

static inline id VPCellularCreatePhoneNumberInfo(NSDictionary *profile) {
    Class cls = NSClassFromString(@"CTPhoneNumberInfo");
    if (!cls || ![profile[@"phoneNumber"] length]) return nil;
    id info = [[cls alloc] init];
    @try {
        [info setValue:profile[@"phoneNumber"] forKey:@"number"];
        [info setValue:profile[@"phoneNumber"] forKey:@"displayPhoneNumber"];
        [info setValue:profile[@"label"] forKey:@"label"];
        [info setValue:@YES forKey:@"isPresent"];
        [info setValue:@NO forKey:@"isEditable"];
    } @catch (__unused NSException *e) {
        return nil;
    }
    return info;
}

static inline id VPCellularCreateCarrierValues(NSString *name, NSString *mcc, NSString *mnc,
                                               NSString *isoCountryCode, BOOL allowsVOIP) {
    Class cls = NSClassFromString(@"CTCarrier");
    if (!cls || !name.length) return nil;
    id carrier = [[cls alloc] init];
    @try {
        [carrier setValue:name forKey:@"carrierName"];
        [carrier setValue:mcc forKey:@"mobileCountryCode"];
        [carrier setValue:mnc forKey:@"mobileNetworkCode"];
        [carrier setValue:isoCountryCode forKey:@"isoCountryCode"];
        [carrier setValue:@(allowsVOIP) forKey:@"allowsVOIP"];
    } @catch (__unused NSException *e) {
        return nil;
    }
    return carrier;
}

static inline id VPCellularCreateCarrier(NSDictionary *profile) {
    if (![profile[@"phoneNumber"] length]) return nil;
    return VPCellularCreateCarrierValues(profile[@"carrierName"], profile[@"mcc"], profile[@"mnc"],
                                         profile[@"isoCountryCode"], [profile[@"allowsVOIP"] boolValue]);
}

// Non-profile active lines still need a carrier object so dual-SIM
// serviceSubscriberCellularProviders does not hide them. They use their own
// display carrier name and the neutral test-network codes.
static inline id VPCellularCreateCarrierForLine(NSDictionary *profile, unsigned line) {
    if (line < 1 || line > 2) return nil;
    if (line == [profile[@"line"] unsignedIntValue]) return VPCellularCreateCarrier(profile);
    NSArray *carriers = profile[@"carriers"];
    NSString *fallback = line == 1 ? VP_CELLULAR_DEFAULT_CARRIER_1 : VP_CELLULAR_DEFAULT_CARRIER_2;
    NSString *name = [carriers isKindOfClass:NSArray.class] && carriers.count >= line
                         ? VPCellularValidatedCarrier(carriers[line - 1], fallback)
                         : fallback;
    return VPCellularCreateCarrierValues(name, VP_CELLULAR_DEFAULT_PHONE_MCC, VP_CELLULAR_DEFAULT_PHONE_MNC,
                                         VP_CELLULAR_DEFAULT_PHONE_ISO, YES);
}

#define VP_CELLULAR_REQUEST "com.vphone.cellular.settings.request"

// Combine independent edits only if neither side changed the installed or powered lines.
static inline bool VPCellularMerge(VPCellularState current, uint64_t expected, VPCellularState *value) {
    if (expected == VPCellularPack(current)) return true;
    VPCellularState base = VPCellularUnpack(expected);
    if (!base.enabled || !current.enabled || !value->enabled) return false;
    if (base.disabled != current.disabled || base.disabled != value->disabled) return false;
    for (unsigned i = 0; i < 2; ++i)
        if (base.radio[i] != current.radio[i] || base.radio[i] != value->radio[i]) return false;
    if (base.voice != current.voice && base.voice != value->voice) return false;
    if (base.data != current.data && base.data != value->data) return false;
    if (base.voice == value->voice) value->voice = current.voice;
    if (base.data == value->data) value->data = current.data;
    return VPCellularValid(*value);
}

// Settings can only edit an active simulation. Reject stale menu actions
// if the host changed either line while the menu was open.
static inline bool VPCellularAcceptEdit(VPCellularState current, uint64_t request, VPCellularState *next) {
    VPCellularState value = VPCellularUnpack(request & VP_CELLULAR_MASK);
    if (!current.enabled || !value.enabled || !VPCellularMerge(current, request >> VP_CELLULAR_BITS, &value)) return false;
    // Settings may change selections and power, but cannot create or replace a plan.
    if (current.radio[0] != value.radio[0] || current.radio[1] != value.radio[1]) return false;
    *next = value;
    return true;
}

static inline NSString *VPCellularServiceIdentifier(unsigned line) {
    if (line == 1) return @"0000000100000001";
    if (line == 2) return @"0000000100000002";
    return nil;
}

@protocol VPCellularIdentifiable <NSObject>
@optional
- (id)uuid;
- (id)iccid;
- (NSInteger)slotID;
@end

static inline NSString *VPCellularUUIDString(id value) {
    if ([value isKindOfClass:NSUUID.class]) return [(NSUUID *)value UUIDString].uppercaseString;
    if ([value isKindOfClass:NSString.class]) {
        NSString *text = (NSString *)value;
        return text.length ? text.uppercaseString : nil;
    }
    return nil;
}

// Resolve a CoreTelephony subscription context to vphone's 1-based line.
// A nil context follows the active data line, then the default voice line.
static inline unsigned VPCellularContextLine(id context, VPCellularState state) {
    if (!context) return VPCellularPrimaryLine(state);
    if ([context respondsToSelector:@selector(slotID)]) {
        NSInteger slot = [(id<VPCellularIdentifiable>)context slotID];
        if (slot >= 1 && slot <= 2) return (unsigned)slot;
    }
    if ([context respondsToSelector:@selector(uuid)]) {
        NSString *uuid = VPCellularUUIDString([(id<VPCellularIdentifiable>)context uuid]);
        if ([uuid isEqualToString:@"00000001-0000-4000-8000-000000000001"]) return 1;
        if ([uuid isEqualToString:@"00000002-0000-4000-8000-000000000002"]) return 2;
    }
    return 0;
}

static inline bool VPCellularProfileMatchesContext(NSDictionary *profile, VPCellularState state, id context) {
    if (!VPCellularProfileMatchesState(profile, state)) return false;
    unsigned line = VPCellularContextLine(context, state);
    return line != 0 && line == [profile[@"line"] unsignedIntValue];
}

static inline NSUInteger VPCellularContextIndex(NSArray *contexts, id context) {
    if (!contexts.count || !context) return NSNotFound;
    for (NSUInteger i = 0; i < contexts.count; i++) {
        if (contexts[i] == context) return i;
    }
    NSString *targetUUID = [context respondsToSelector:@selector(uuid)]
                               ? VPCellularUUIDString([(id<VPCellularIdentifiable>)context uuid])
                               : nil;
    if (targetUUID) {
        for (NSUInteger i = 0; i < contexts.count; i++) {
            id candidate = contexts[i];
            NSString *candidateUUID = [candidate respondsToSelector:@selector(uuid)]
                                          ? VPCellularUUIDString([(id<VPCellularIdentifiable>)candidate uuid])
                                          : nil;
            if (candidateUUID && [candidateUUID isEqualToString:targetUUID]) return i;
        }
    }
    Class contextClass = NSClassFromString(@"CTXPCServiceSubscriptionContext");
    if ((!contextClass || [context isKindOfClass:contextClass]) && [context respondsToSelector:@selector(slotID)]) {
        NSInteger targetSlot = [(id<VPCellularIdentifiable>)context slotID];
        if (targetSlot >= 1 && targetSlot <= 2) {
            for (NSUInteger i = 0; i < contexts.count; i++) {
                id candidate = contexts[i];
                if ([candidate respondsToSelector:@selector(slotID)] &&
                    [(id<VPCellularIdentifiable>)candidate slotID] == targetSlot) {
                    return i;
                }
            }
        }
    }
    return NSNotFound;
}

static inline NSUInteger VPCellularPlanIndex(NSArray *plans, id item) {
    if (!plans.count || !item) return NSNotFound;
    for (NSUInteger i = 0; i < plans.count; i++) {
        if (plans[i] == item) return i;
    }
    NSString *targetUUID = [item respondsToSelector:@selector(uuid)]
                               ? VPCellularUUIDString([(id<VPCellularIdentifiable>)item uuid])
                               : nil;
    if (targetUUID) {
        for (NSUInteger i = 0; i < plans.count; i++) {
            id plan = plans[i];
            NSString *planUUID = [plan respondsToSelector:@selector(uuid)]
                                     ? VPCellularUUIDString([(id<VPCellularIdentifiable>)plan uuid])
                                     : nil;
            if (planUUID && [planUUID isEqualToString:targetUUID]) return i;
        }
    }
    id rawIccid = [item respondsToSelector:@selector(iccid)] ? [(id<VPCellularIdentifiable>)item iccid] : nil;
    NSString *targetIccid = [rawIccid isKindOfClass:NSString.class] && [(NSString *)rawIccid length]
                                ? (NSString *)rawIccid
                                : nil;
    if (targetIccid) {
        for (NSUInteger i = 0; i < plans.count; i++) {
            id plan = plans[i];
            id planRawIccid = [plan respondsToSelector:@selector(iccid)]
                                  ? [(id<VPCellularIdentifiable>)plan iccid]
                                  : nil;
            if ([planRawIccid isKindOfClass:NSString.class] &&
                [(NSString *)planRawIccid isEqualToString:targetIccid]) {
                return i;
            }
        }
    }
    return NSNotFound;
}
