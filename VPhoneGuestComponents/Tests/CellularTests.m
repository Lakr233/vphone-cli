#import "../Cellular/VPhoneCellularState.h"
#include <assert.h>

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
    return 0;
}
