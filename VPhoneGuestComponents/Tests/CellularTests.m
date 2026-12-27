#import "../Cellular/VPhoneCellularState.h"
#include <assert.h>
#include <unistd.h>

@interface VPMockCellularObject : NSObject <VPCellularIdentifiable>
@property(nonatomic, strong) id uuid;
@property(nonatomic, strong) id iccid;
@property(nonatomic) NSInteger slotID;
@end

@implementation VPMockCellularObject
@end

static void testIdentifiersAndMatching(void) {
    // Slot 1 and Slot 2 service identifiers both use telephony domain 1.
    assert([VPCellularServiceIdentifier(1) isEqualToString:@"0000000100000001"]);
    assert([VPCellularServiceIdentifier(2) isEqualToString:@"0000000100000002"]);
    assert(VPCellularServiceIdentifier(0) == nil);
    assert(VPCellularServiceIdentifier(3) == nil);

    // UUID normalization accepts NSUUID and non-empty NSString.
    NSUUID *uuid1 = [[NSUUID alloc] initWithUUIDString:@"00000001-0000-4000-8000-000000000001"];
    NSUUID *uuid2 = [[NSUUID alloc] initWithUUIDString:@"00000002-0000-4000-8000-000000000002"];
    assert([VPCellularUUIDString(uuid1) isEqualToString:@"00000001-0000-4000-8000-000000000001"]);
    assert([VPCellularUUIDString(@"00000002-0000-4000-8000-000000000002") isEqualToString:@"00000002-0000-4000-8000-000000000002"]);
    assert([VPCellularUUIDString(@"00000002-0000-4000-8000-000000000002".lowercaseString) isEqualToString:@"00000002-0000-4000-8000-000000000002"]);
    assert(VPCellularUUIDString(@"") == nil);
    assert(VPCellularUUIDString(nil) == nil);
    assert(VPCellularUUIDString(@42) == nil);

    // Context matching: pointer identity, normalized UUID, then slotID 1...2.
    VPMockCellularObject *ctx1 = [VPMockCellularObject new];
    ctx1.uuid = uuid1;
    ctx1.slotID = 1;
    VPMockCellularObject *ctx2 = [VPMockCellularObject new];
    ctx2.uuid = uuid2;
    ctx2.slotID = 2;
    NSArray *contexts = @[ctx1, ctx2];

    assert(VPCellularContextIndex(contexts, ctx1) == 0);
    assert(VPCellularContextIndex(contexts, ctx2) == 1);

    VPMockCellularObject *ctx2ByUUID = [VPMockCellularObject new];
    ctx2ByUUID.uuid = uuid2.UUIDString.lowercaseString;
    ctx2ByUUID.slotID = 0;
    assert(VPCellularContextIndex(contexts, ctx2ByUUID) == 1);

    VPMockCellularObject *ctx1BySlot = [VPMockCellularObject new];
    ctx1BySlot.slotID = 1;
    assert(VPCellularContextIndex(contexts, ctx1BySlot) == 0);

    VPMockCellularObject *ctxInvalidSlot = [VPMockCellularObject new];
    ctxInvalidSlot.slotID = 3;
    assert(VPCellularContextIndex(contexts, ctxInvalidSlot) == NSNotFound);
    assert(VPCellularContextIndex(contexts, [NSObject new]) == NSNotFound);
    assert(VPCellularContextIndex(contexts, nil) == NSNotFound);

    // Plan matching: pointer identity, normalized UUID, then NSString iccid.
    VPMockCellularObject *plan1 = [VPMockCellularObject new];
    plan1.uuid = uuid1.UUIDString;
    plan1.iccid = @"8900000000000000001";
    VPMockCellularObject *plan2 = [VPMockCellularObject new];
    plan2.uuid = uuid2.UUIDString;
    plan2.iccid = @"8900000000000000002";
    NSArray *plans = @[plan1, plan2];

    assert(VPCellularPlanIndex(plans, plan1) == 0);
    assert(VPCellularPlanIndex(plans, plan2) == 1);

    VPMockCellularObject *plan2ByUUID = [VPMockCellularObject new];
    plan2ByUUID.uuid = uuid2;
    assert(VPCellularPlanIndex(plans, plan2ByUUID) == 1);

    VPMockCellularObject *plan1ByIccid = [VPMockCellularObject new];
    plan1ByIccid.iccid = @"8900000000000000001";
    assert(VPCellularPlanIndex(plans, plan1ByIccid) == 0);

    VPMockCellularObject *planNonStringIccid = [VPMockCellularObject new];
    planNonStringIccid.iccid = @12345;
    assert(VPCellularPlanIndex(plans, planNonStringIccid) == NSNotFound);
    assert(VPCellularPlanIndex(plans, [NSObject new]) == NSNotFound);
    assert(VPCellularPlanIndex(plans, nil) == NSNotFound);
}

static void testMachineClassificationAndDefaults(void) {
    const char *phones[] = {"iPhone17,3", "iPhone99,11", "iPhone14,6", "iPhone19,4"};
    for (size_t i = 0; i < sizeof(phones) / sizeof(phones[0]); i++) {
        assert(VPCellularMachineIsPhone(phones[i]));
        assert(!VPCellularMachineIsCellularPad(phones[i]));
        assert(VPCellularMachineSupportsCellular(phones[i]));
        VPCellularState def = VPCellularDefaultStateForMachine(phones[i]);
        assert(VPCellularValid(def));
        assert(def.enabled);
        assert(def.radio[0] == 4 && def.radio[1] == 0);
        assert(def.data == 1 && def.voice == 1 && def.disabled == 0);
    }

    const char *cellularPads[] = {
        "iPad16,2", "iPad15,8", "iPad15,4", "iPad15,6",
        "iPad16,4", "iPad16,6", "iPad17,2", "iPad17,4",
        "iPad13,19", "iPad14,2", "iPad14,4", "iPad14,6",
        "iPad14,9", "iPad14,11", "iPad16,9", "iPad16,11",
    };
    for (size_t i = 0; i < sizeof(cellularPads) / sizeof(cellularPads[0]); i++) {
        assert(!VPCellularMachineIsPhone(cellularPads[i]));
        assert(VPCellularMachineIsCellularPad(cellularPads[i]));
        assert(VPCellularMachineSupportsCellular(cellularPads[i]));
        VPCellularState def = VPCellularDefaultStateForMachine(cellularPads[i]);
        assert(VPCellularValid(def));
        assert(def.enabled);
        assert(def.radio[0] == 4 && def.radio[1] == 0);
        assert(def.data == 1 && def.voice == 1 && def.disabled == 0);
    }

    const char *nonCellular[] = {
        "iPad16,1", "iPad15,7", "iPad15,3", "iPad15,5",
        "iPad16,3", "iPad16,5", "iPad17,1", "iPad17,3",
        "AppleTV5,3", "AudioAccessory5,1", "HomeAccessory17,1",
        "Watch7,18", "RealityDevice14,1", "", NULL,
    };
    for (size_t i = 0; i < sizeof(nonCellular) / sizeof(nonCellular[0]); i++) {
        assert(!VPCellularMachineIsPhone(nonCellular[i]));
        assert(!VPCellularMachineIsCellularPad(nonCellular[i]));
        assert(!VPCellularMachineSupportsCellular(nonCellular[i]));
        VPCellularState def = VPCellularDefaultStateForMachine(nonCellular[i]);
        assert(VPCellularValid(def));
        assert(!def.enabled);
        assert(def.radio[0] == 0 && def.radio[1] == 0);
        assert(def.data == 0 && def.voice == 0 && def.disabled == 0);
    }
}

static void testNotifySeeding(void) {
    VPCellularState out = {true, {4, 0}, 1, 0, 1};
    // Unseeded token state (0) or unseeded packed bits must fail decode.
    assert(!VPCellularDecodeNotify(0, &out));
    assert(!VPCellularDecodeNotify(VPCellularPack(out), &out));

    // Seeded disabled state encodes to VP_CELLULAR_NOTIFY_SEEDED and decodes cleanly.
    VPCellularState disabled = {0};
    uint64_t encodedDisabled = VPCellularEncodeNotify(disabled);
    assert(encodedDisabled == VP_CELLULAR_NOTIFY_SEEDED);
    assert(VPCellularDecodeNotify(encodedDisabled, &out));
    assert(!out.enabled && out.radio[0] == 0 && out.radio[1] == 0 &&
           out.data == 0 && out.disabled == 0 && out.voice == 0);

    // Invalid or out-of-range seeded values must fail decode.
    assert(!VPCellularDecodeNotify(UINT64_MAX, &out));
    assert(!VPCellularDecodeNotify(VP_CELLULAR_NOTIFY_SEEDED | (1ULL << 14), &out));
    assert(!VPCellularDecodeNotify(VP_CELLULAR_NOTIFY_SEEDED | VP_CELLULAR_MASK, &out));

    // Exhaustive round-trip of all valid 13-bit states through notify encode/decode.
    unsigned roundTripped = 0;
    for (unsigned bits = 0; bits <= VP_CELLULAR_MASK; bits++) {
        VPCellularState state = VPCellularUnpack(bits);
        if (VPCellularPack(state) != bits) {
            assert(!VPCellularDecodeNotify(VP_CELLULAR_NOTIFY_SEEDED | bits, &out));
            continue;
        }
        assert(VPCellularPack(state) <= VP_CELLULAR_MASK);
        uint64_t encoded = VPCellularEncodeNotify(state);
        assert((encoded & VP_CELLULAR_NOTIFY_SEEDED) == VP_CELLULAR_NOTIFY_SEEDED);
        assert((encoded & VP_CELLULAR_MASK) == bits);
        VPCellularState decoded = {0};
        assert(VPCellularDecodeNotify(encoded, &decoded));
        assert(decoded.enabled == state.enabled);
        assert(decoded.radio[0] == state.radio[0] && decoded.radio[1] == state.radio[1]);
        assert(decoded.data == state.data && decoded.disabled == state.disabled && decoded.voice == state.voice);
        roundTripped++;
    }
    assert(roundTripped == 402);

    // Default carrier names and validation.
    assert([VP_CELLULAR_DEFAULT_CARRIER_1 isEqualToString:@"Carrier"]);
    assert([VP_CELLULAR_DEFAULT_CARRIER_2 isEqualToString:@"Carrier 2"]);
    assert([VPCellularValidatedCarrier(nil, VP_CELLULAR_DEFAULT_CARRIER_1) isEqualToString:@"Carrier"]);
    assert([VPCellularValidatedCarrier(@"", VP_CELLULAR_DEFAULT_CARRIER_1) isEqualToString:@"Carrier"]);
    assert([VPCellularValidatedCarrier(@" Carrier ", VP_CELLULAR_DEFAULT_CARRIER_1) isEqualToString:@"Carrier"]);
    assert([VPCellularValidatedCarrier(@"Bad\nName", VP_CELLULAR_DEFAULT_CARRIER_2) isEqualToString:@"Carrier 2"]);
    assert([VPCellularValidatedCarrier(@"Custom 5G", VP_CELLULAR_DEFAULT_CARRIER_1) isEqualToString:@"Custom 5G"]);

    // Resolve helper with sandboxed fallback disabled returns default state when unseeded,
    // and reads seeded notify state when present regardless of allowPreferencesFallback.
    VPCellularState unseeded = VPCellularResolveNotifyState(NOTIFY_TOKEN_INVALID, false);
    VPCellularState hostDefault = VPCellularDefaultState();
    assert(VPCellularPack(unseeded) == VPCellularPack(hostDefault));

    int token = NOTIFY_TOKEN_INVALID;
    NSString *testKey = [NSString stringWithFormat:@"com.vphone.cellular.test.%d", getpid()];
    assert(notify_register_check(testKey.UTF8String, &token) == NOTIFY_STATUS_OK);
    VPCellularState seededDual = {true, {2, 4}, 2, 0, 1};
    assert(notify_set_state(token, VPCellularEncodeNotify(seededDual)) == NOTIFY_STATUS_OK);
    VPCellularState resolvedNoPrefs = VPCellularResolveNotifyState(token, false);
    VPCellularState resolvedWithPrefs = VPCellularResolveNotifyState(token, true);
    assert(VPCellularPack(resolvedNoPrefs) == VPCellularPack(seededDual));
    assert(VPCellularPack(resolvedWithPrefs) == VPCellularPack(seededDual));
    assert(notify_set_state(token, VPCellularEncodeNotify(disabled)) == NOTIFY_STATUS_OK);
    assert(!VPCellularResolveNotifyState(token, false).enabled);
    assert(!VPCellularResolveNotifyState(token, true).enabled);
    notify_cancel(token);
}

static void testSubscriberProfileValidationAndDefaults(void) {
    // Phone number: ASCII digits and cosmetic separators, 7..32 characters.
    assert([VPCellularValidatedPhoneNumber(@" +1 (555) 010-0199 ") isEqualToString:@"+1 (555) 010-0199"]);
    assert([VPCellularValidatedPhoneNumber(@"1234567") isEqualToString:@"1234567"]);
    assert([VPCellularValidatedPhoneNumber(@"123456") isEqualToString:@""]);
    assert([VPCellularValidatedPhoneNumber(@"+1 (555) 010-0199x") isEqualToString:@""]);
    assert([VPCellularValidatedPhoneNumber(@"+1\t555 010 0199") isEqualToString:@""]);
    assert([VPCellularValidatedPhoneNumber([@"+1 (555) 010-0199" stringByAppendingString:@"12345678901234567890"]) isEqualToString:@""]);
    assert([VPCellularValidatedPhoneNumber(@42) isEqualToString:@""]);
    assert([VPCellularValidatedPhoneNumber(nil) isEqualToString:@""]);

    // MCC (3 digits), MNC (2 or 3 digits), and neutral ISO test fallback.
    assert([VPCellularValidatedDigits(@"001", 3, 3, @"fallback") isEqualToString:@"001"]);
    assert([VPCellularValidatedDigits(@" 01 ", 2, 3, @"fallback") isEqualToString:@"01"]);
    assert([VPCellularValidatedDigits(@"720", 2, 3, @"fallback") isEqualToString:@"720"]);
    assert([VPCellularValidatedDigits(@"0001", 3, 3, @"fallback") isEqualToString:@"fallback"]);
    assert([VPCellularValidatedDigits(@"0a1", 3, 3, @"fallback") isEqualToString:@"fallback"]);
    assert([VPCellularValidatedDigits(@1, 2, 3, @"fallback") isEqualToString:@"fallback"]);
    assert([VPCellularValidatedISO(@"CA", @"zz") isEqualToString:@"ca"]);
    assert([VPCellularValidatedISO(@"ca", @"zz") isEqualToString:@"ca"]);
    assert([VPCellularValidatedISO(@"zz", @"fallback") isEqualToString:@"zz"]);
    assert([VPCellularValidatedISO(@"c", @"fallback") isEqualToString:@"fallback"]);
    assert([VPCellularValidatedISO(@"c1", @"fallback") isEqualToString:@"fallback"]);
    assert([VPCellularValidatedISO(@42, @"fallback") isEqualToString:@"fallback"]);

    // Display label: trimmed, length-bounded, no embedded controls.
    assert([VPCellularValidatedText(@"  mobile  ", 32, @"fallback") isEqualToString:@"mobile"]);
    assert([VPCellularValidatedText(@"mo\nbile", 32, @"fallback") isEqualToString:@"fallback"]);
    assert([VPCellularValidatedText(@"   ", 32, @"fallback") isEqualToString:@"fallback"]);
    assert([VPCellularValidatedText(@42, 32, @"fallback") isEqualToString:@"fallback"]);
    NSString *tooLong = [@"a" stringByPaddingToLength:33 withString:@"a" startingAtIndex:0];
    assert([VPCellularValidatedText(tooLong, 32, @"fallback") isEqualToString:@"fallback"]);

    // Minimal profile uses neutral test-network defaults and the first carrier.
    NSDictionary *minimal = VPCellularBuildSubscriberProfile(
        @{@"phoneNumber": @"+1 (555) 010-0199"}, @[@"Test Carrier", @"Second Line"]);
    assert([minimal[@"phoneNumber"] isEqualToString:@"+1 (555) 010-0199"]);
    assert([minimal[@"label"] isEqualToString:@"mobile"]);
    assert([minimal[@"carrierName"] isEqualToString:@"Test Carrier"]);
    assert([minimal[@"mcc"] isEqualToString:@"001"]);
    assert([minimal[@"mnc"] isEqualToString:@"01"]);
    assert([minimal[@"isoCountryCode"] isEqualToString:@"zz"]);
    assert([minimal[@"allowsVOIP"] boolValue]);
    assert([minimal[@"line"] unsignedIntValue] == 1);
    assert([minimal[@"carriers"] isEqualToArray:(@[@"Test Carrier", @"Second Line"])]);

    // Explicit profile values, Line 2 fallback carrier, and validation fallbacks.
    NSDictionary *full = VPCellularBuildSubscriberProfile(
        @{@"phoneNumber": @"+1 (555) 010-0199", @"label": @"work", @"carrierName": @"Sim Carrier",
          @"mcc": @"302", @"mnc": @"720", @"isoCountryCode": @"CA", @"allowsVOIP": @NO, @"line": @2},
        @[@"First Line", @"Second Carrier"]);
    assert([full[@"label"] isEqualToString:@"work"]);
    assert([full[@"carrierName"] isEqualToString:@"Sim Carrier"]);
    assert([full[@"mcc"] isEqualToString:@"302"]);
    assert([full[@"mnc"] isEqualToString:@"720"]);
    assert([full[@"isoCountryCode"] isEqualToString:@"ca"]);
    assert(![full[@"allowsVOIP"] boolValue]);
    assert([full[@"line"] unsignedIntValue] == 2);
    NSDictionary *line2 = VPCellularBuildSubscriberProfile(
        @{@"phoneNumber": @"+1 (555) 010-0199", @"line": @2}, @[@"First Line", @"Second Carrier"]);
    assert([line2[@"carrierName"] isEqualToString:@"Second Carrier"]);

    NSDictionary *invalid = VPCellularBuildSubscriberProfile(
        @{@"phoneNumber": @"bad", @"label": @"bad\nlabel", @"carrierName": @" bad ",
          @"mcc": @"30", @"mnc": @"7200", @"isoCountryCode": @"c1", @"line": @3},
        @[@"Valid One", @"Valid Two"]);
    assert([invalid[@"phoneNumber"] isEqualToString:@""]);
    assert([invalid[@"label"] isEqualToString:@"mobile"]);
    assert([invalid[@"carrierName"] isEqualToString:@"Valid One"]);
    assert([invalid[@"mcc"] isEqualToString:@"001"]);
    assert([invalid[@"mnc"] isEqualToString:@"01"]);
    assert([invalid[@"isoCountryCode"] isEqualToString:@"zz"]);
    assert([invalid[@"line"] unsignedIntValue] == 1);

    NSDictionary *empty = VPCellularBuildSubscriberProfile(nil, nil);
    assert([empty[@"phoneNumber"] isEqualToString:@""]);
    assert([empty[@"carriers"] isEqualToArray:(@[VP_CELLULAR_DEFAULT_CARRIER_1, VP_CELLULAR_DEFAULT_CARRIER_2])]);
}

static void testSubscriberProfileMatchingAndContexts(void) {
    NSDictionary *profile1 = VPCellularBuildSubscriberProfile(
        @{@"phoneNumber": @"+1 (555) 010-0199", @"line": @1}, nil);
    NSDictionary *profile2 = VPCellularBuildSubscriberProfile(
        @{@"phoneNumber": @"+1 (555) 010-0199", @"line": @2}, nil);
    NSDictionary *empty = VPCellularBuildSubscriberProfile(nil, nil);

    VPCellularState single = {true, {4, 0}, 1, 0, 1};
    VPCellularState dualData1 = {true, {4, 4}, 1, 0, 1};
    VPCellularState dualData2 = {true, {4, 4}, 2, 0, 1};
    VPCellularState line1Off = {true, {4, 4}, 2, 1, 2};
    VPCellularState voice2 = {true, {4, 4}, 0, 0, 2};
    VPCellularState disabled = {false, {4, 0}, 1, 0, 1};

    assert(VPCellularProfileMatchesState(profile1, single));
    assert(!VPCellularProfileMatchesState(profile2, single));
    assert(VPCellularProfileMatchesState(profile2, dualData1));
    assert(VPCellularProfileMatchesState(profile1, line1Off) == false);
    assert(VPCellularProfileMatchesState(profile2, line1Off));
    assert(!VPCellularProfileMatchesState(empty, single));
    assert(!VPCellularProfileMatchesState(profile1, disabled));

    assert(VPCellularPrimaryLine(single) == 1);
    assert(VPCellularPrimaryLine(dualData1) == 1);
    assert(VPCellularPrimaryLine(dualData2) == 2);
    assert(VPCellularPrimaryLine(voice2) == 2);
    assert(VPCellularPrimaryLine(disabled) == 1);

    VPMockCellularObject *slot1 = [VPMockCellularObject new];
    slot1.slotID = 1;
    VPMockCellularObject *slot2 = [VPMockCellularObject new];
    slot2.slotID = 2;
    VPMockCellularObject *slot3 = [VPMockCellularObject new];
    slot3.slotID = 3;
    VPMockCellularObject *uuid1 = [VPMockCellularObject new];
    uuid1.uuid = @"00000001-0000-4000-8000-000000000001";
    VPMockCellularObject *uuid2 = [VPMockCellularObject new];
    uuid2.uuid = @"00000002-0000-4000-8000-000000000002".lowercaseString;

    assert(VPCellularContextLine(nil, dualData1) == 1);
    assert(VPCellularContextLine(nil, dualData2) == 2);
    assert(VPCellularContextLine(slot1, dualData2) == 1);
    assert(VPCellularContextLine(slot2, dualData1) == 2);
    assert(VPCellularContextLine(uuid1, dualData1) == 1);
    assert(VPCellularContextLine(uuid2, dualData1) == 2);
    assert(VPCellularContextLine(slot3, dualData1) == 0);
    assert(VPCellularContextLine([NSObject new], dualData1) == 0);

    // The configured line matches its own context, and nil context uses the
    // primary active line. Other slots never receive the profile.
    assert(VPCellularProfileMatchesContext(profile1, single, nil));
    assert(VPCellularProfileMatchesContext(profile1, dualData1, nil));
    assert(!VPCellularProfileMatchesContext(profile1, dualData2, nil));
    assert(VPCellularProfileMatchesContext(profile1, dualData2, slot1));
    assert(VPCellularProfileMatchesContext(profile1, dualData1, slot1));
    assert(!VPCellularProfileMatchesContext(profile1, dualData1, slot2));
    assert(VPCellularProfileMatchesContext(profile2, dualData1, slot2));
    assert(VPCellularProfileMatchesContext(profile2, dualData2, nil));
    assert(!VPCellularProfileMatchesContext(profile2, single, slot2));
    assert(VPCellularProfileMatchesContext(profile1, dualData1, uuid1));
    assert(!VPCellularProfileMatchesContext(profile1, dualData1, uuid2));
    assert(!VPCellularProfileMatchesContext(profile1, dualData1, slot3));
    assert(!VPCellularProfileMatchesContext(profile1, dualData1, [NSObject new]));
    assert(!VPCellularProfileMatchesContext(empty, dualData1, slot1));
}

int main(void) {
    unsigned valid = 0;
    for (unsigned bits = 0; bits <= VP_CELLULAR_MASK; bits++) {
        unsigned a = (bits >> 1) & 7, b = (bits >> 4) & 7, data = (bits >> 7) & 3;
        unsigned disabled = (bits >> 9) & 3, voice = bits >> 11;
        bool first = a && !(disabled & 1), second = b && !(disabled & 2);
        VPCellularState state = VPCellularUnpack(bits);
        if (a <= 4 && b <= 4 && (!(disabled & 1) || a) && (!(disabled & 2) || b) &&
            (data == 0 || (data == 1 && first) || (data == 2 && second)) &&
            ((!voice && !first && !second) || (voice == 1 && first) || (voice == 2 && second))) {
            assert(VPCellularPack(state) == bits);
            // Exhaust both power directions for every installed slot, including Data Off.
            for (unsigned slot = 1; slot <= 2; ++slot) {
                for (unsigned on = 0; on <= 1; ++on) {
                    VPCellularState next = VPCellularToggle(state, slot, on);
                    assert(VPCellularValid(next) && next.enabled == state.enabled);
                    assert(next.radio[0] == a && next.radio[1] == b);
                    assert(VPCellularRadio(next, slot - 1) == (on ? state.radio[slot - 1] : 0));
                    assert(VPCellularRadio(next, 2 - slot) == VPCellularRadio(state, 2 - slot));
                    assert(next.data == (data == slot && !on ? VPCellularFirst(next) : data));
                    assert(next.voice == (!voice || (voice == slot && !on) ? VPCellularFirst(next) : voice));
                }
            }
            valid++;
        } else {
            assert(!state.enabled && !state.data && !state.radio[0] && !state.radio[1]);
        }
    }
    assert(valid == 402);
    assert(!VPCellularUnpack(UINT64_MAX).enabled);
    VPCellularState dual = {true, {2, 4}, 1, 0, 1}, edited = dual;
    edited.data = 2;
    uint64_t request = (VPCellularPack(dual) << VP_CELLULAR_BITS) | VPCellularPack(edited);
    VPCellularState next;
    assert(VPCellularAcceptEdit(dual, request, &next) && next.data == 2);
    assert(!VPCellularAcceptEdit(edited, request, &next));
    assert(!VPCellularAcceptEdit(dual, request & ~1ULL, &next));
    assert(!VPCellularAcceptEdit(dual, request | VP_CELLULAR_MASK, &next));
    VPCellularState voice = dual;
    voice.voice = 2;
    assert(VPCellularAcceptEdit(voice, request, &next) && next.data == 2 && next.voice == 2);
    assert(VPCellularMerge(edited, VPCellularPack(dual), &voice) && voice.voice == 2 && voice.data == 2);
    VPCellularState off = dual;
    off.data = 0;
    assert(!VPCellularAcceptEdit(off, request, &next));
    assert(!VPCellularMerge(edited, VPCellularPack(dual), &off));
    assert(!VPCellularAcceptEdit(VPCellularToggle(dual, 1, false), request, &next));
    next = VPCellularToggle(dual, 1, false);
    assert(next.voice == 2 && next.data == 2 && next.radio[0] == 2 && !VPCellularRadio(next, 0));
    next = VPCellularToggle(next, 2, false);
    assert(!next.voice && !next.data && VPCellularValid(next));
    next = VPCellularToggle(next, 1, true);
    assert(next.voice == 1 && !next.data && VPCellularRadio(next, 0) == 2);
    edited.radio[0] = 4;
    assert(!VPCellularAcceptEdit(dual, (VPCellularPack(dual) << VP_CELLULAR_BITS) | VPCellularPack(edited), &next));
    dual.enabled = false;
    assert(!VPCellularAcceptEdit(dual, request & ~(1ULL << VP_CELLULAR_BITS), &next));
    testIdentifiersAndMatching();
    testMachineClassificationAndDefaults();
    testSubscriberProfileValidationAndDefaults();
    testSubscriberProfileMatchingAndContexts();
    testNotifySeeding();
    return 0;
}
