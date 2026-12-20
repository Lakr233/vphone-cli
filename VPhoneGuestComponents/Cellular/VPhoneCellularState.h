#pragma once
#import <Foundation/Foundation.h>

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
#define VP_CELLULAR_DOMAIN CFSTR("com.apple.backboardd"), CFSTR("mobile"), kCFPreferencesAnyHost
#define VP_CELLULAR_NAMES CFSTR("VPhoneCellularCarriers")

static inline uint8_t VPCellularRadio(VPCellularState s, unsigned index) {
    return index < 2 && !(s.disabled & (1 << index)) ? s.radio[index] : 0;
}

static inline uint8_t VPCellularFirst(VPCellularState s) {
    return VPCellularRadio(s, 0) ? 1 : VPCellularRadio(s, 1) ? 2 : 0;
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
