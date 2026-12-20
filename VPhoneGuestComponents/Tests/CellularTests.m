#import "../Cellular/VPhoneCellularState.h"
#include <assert.h>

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
    return 0;
}
