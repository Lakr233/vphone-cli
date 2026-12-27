#include "VPhoneBTHCILocator.h"
#include <string.h>

#define PACIBSP 0xd503237fu
#define PACIBSPPC 0xdac1a7feu
#define PACNBIBSPPC 0xdac187feu
#define FUNCTION_WINDOW 8
#define SCO_SEND_WINDOW 24
#define SCO_COPY_WINDOW 48
#define SCO_BODY_WINDOW 80
#define VIRT_TABLE_WINDOW 16
#define SLOT_WINDOW 64
#define SLOT_COUNT 5

static int isFunctionPrologue(uint32_t w) {
    return w == PACIBSP || w == PACIBSPPC || w == PACNBIBSPPC;
}

static const char RegisterCBsName[] = "BTVirtualTransportRegisterCBs\n";
static const char VirtualSendName[] = "BTVirtual transport send packet type: 0x%x\n";
static const char CopyPayloadErrName[] = "OI_HciIfc_CopyPayload: OI_HCIIfc_Send_Req not in progress";
static const char HCIVirtualName[] = "HCI Transport is set to virtual\n";
static const char HandleReadName[] = "BTVirtual handle_read type %u, status 0x%x, size %d\n";
static const char DataReceivedName[] = "BTVirtual handle_read OI_HCIIfc_DataReceived\n";

static uint32_t wordAt(const uint8_t *text, size_t index) {
    const uint8_t *p = text + index * 4;
    return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static int isAdrp(uint32_t w) { return (w & 0x9f000000u) == 0x90000000u; }
static int isAddX(uint32_t w) { return (w & 0xffc00000u) == 0x91000000u; }
static int isAddOrAddptXReg(uint32_t w) {
    uint32_t opcode = w & 0xffe0fc00u;
    return opcode == 0x8b000000u || opcode == 0x9a002000u;
}
static int isStrX(uint32_t w) { return (w & 0xffc00000u) == 0xf9000000u; }
static int isLdrX(uint32_t w) { return (w & 0xffc00000u) == 0xf9400000u; }
static int isLdrW(uint32_t w) { return (w & 0xffc00000u) == 0xb9400000u; }
static int isStrW(uint32_t w) { return (w & 0xffc00000u) == 0xb9000000u; }
static int isAddW1(uint32_t w) { return (w & 0xffc00000u) == 0x11000000u && ((w >> 10) & 0xfff) == 1; }
static int isSubsW1(uint32_t w) { return (w & 0xffc00000u) == 0x71000000u && ((w >> 10) & 0xfff) == 1; }
static int isBeq(uint32_t w) { return (w & 0xff00001fu) == 0x54000000u; }
static int isBl(uint32_t w) { return (w & 0xfc000000u) == 0x94000000u; }
static int isB(uint32_t w) { return (w & 0xfc000000u) == 0x14000000u; }
static int isMovXX0(uint32_t w) { return (w & 0xffffffe0u) == 0xaa0003e0u; }
static int isCbzW(uint32_t w) { return (w & 0xff000000u) == 0x34000000u; }

static unsigned rd(uint32_t w) { return w & 31; }
static unsigned rn(uint32_t w) { return (w >> 5) & 31; }
static uint32_t imm12(uint32_t w) { return (w >> 10) & 0xfff; }

static uint64_t adrpPage(uint32_t w, uint64_t pc) {
    uint32_t imm = ((w >> 29) & 3) | (((w >> 5) & 0x7ffff) << 2);
    int64_t signedImm = (int64_t)(imm ^ 0x100000u) - 0x100000;
    return (pc & ~UINT64_C(0xfff)) + (uint64_t)(signedImm * 4096);
}

static uint64_t blTarget(uint32_t w, uint64_t pc) {
    uint32_t imm26 = w & 0x03ffffffu;
    int64_t signedImm = (int64_t)(imm26 ^ 0x02000000u) - 0x02000000;
    return pc + (uint64_t)(signedImm * 4);
}

/// Index of the only match of the cstring (including NUL), or -1 for none or several.
static int64_t findUniqueCString(const uint8_t *cstrings, size_t size,
                                 const char *needle, size_t length) {
    int64_t found = -1;
    for (size_t i = 0; i + length <= size; i++) {
        if (memcmp(cstrings + i, needle, length) != 0)
            continue;
        if (found >= 0)
            return -1;
        found = (int64_t)i;
    }
    return found;
}

/// Word index of the only adrp/add pair resolving to `targetAddress`, or -1.
static int64_t findUniqueAdrpAdd(const uint8_t *text, size_t count, uint64_t textAddress,
                                 uint64_t targetAddress) {
    int64_t reference = -1;
    for (size_t i = 0; i + 1 < count; i++) {
        uint32_t adrp = wordAt(text, i), add = wordAt(text, i + 1);
        if (!isAdrp(adrp) || !isAddX(add) || rn(add) != rd(adrp) || rd(add) != rd(adrp))
            continue;
        if (adrpPage(adrp, textAddress + i * 4) + imm12(add) != targetAddress)
            continue;
        if (reference >= 0)
            return -1;
        reference = (int64_t)i;
    }
    return reference;
}

/// Index of the PACIBSP / PACIBSPPC / PACNBIBSPPC prologue at most `maxBack` words before `index`.
static int64_t functionStartWindow(const uint8_t *text, size_t index, size_t maxBack) {
    for (size_t back = 1; back <= maxBack && back <= index; back++)
        if (isFunctionPrologue(wordAt(text, index - back)))
            return (int64_t)(index - back);
    return -1;
}

static int64_t findCString(const uint8_t *cstrings, size_t size) {
    return findUniqueCString(cstrings, size, RegisterCBsName, sizeof(RegisterCBsName));
}

/// Index of the PACIBSP / PACIBSPPC prologue at most FUNCTION_WINDOW words before `index`, or -1.
static int64_t functionStart(const uint8_t *text, size_t index) {
    return functionStartWindow(text, index, FUNCTION_WINDOW);
}

/// Tests the run starting at word `index`; fills the mutex, counter, and call target on a match.
typedef int (*RunMatcher)(const uint8_t *text, size_t count, size_t index, uint64_t textAddress,
                          uint64_t *mutex, uint64_t *counter, uint64_t *call);

/// Finds the only PACIBSP / PACIBSPPC function with a matching run in its first FUNCTION_WINDOW words.
static int findFunction(const uint8_t *text, size_t count, uint64_t textAddress, RunMatcher match,
                        uint64_t *address, uint64_t *mutex, uint64_t *counter, uint64_t *call) {
    int found = 0;
    for (size_t start = 0; start < count; start++) {
        if (!isFunctionPrologue(wordAt(text, start)))
            continue;
        for (size_t offset = 1; offset < FUNCTION_WINDOW && start + offset < count; offset++) {
            if (isFunctionPrologue(wordAt(text, start + offset)))
                break;
            uint64_t m, c, t;
            if (!match(text, count, start + offset, textAddress, &m, &c, &t))
                continue;
            if (found++)
                return 0;
            *address = textAddress + start * 4;
            *mutex = m;
            *counter = c;
            *call = t;
            break;
        }
    }
    return found == 1;
}

/// adrp xA; ldr wB,[xA,#c]; subs wB,wB,#1; str wB,[xA,#c]; b.eq; adrp x0; add x0,x0,#m
static int matchUnlock(const uint8_t *text, size_t count, size_t i, uint64_t textAddress,
                       uint64_t *mutex, uint64_t *counter, uint64_t *call) {
    if (i + 7 > count)
        return 0;
    uint32_t w[7];
    for (size_t k = 0; k < 7; k++)
        w[k] = wordAt(text, i + k);
    if (!isAdrp(w[0]) || !isLdrW(w[1]) || !isSubsW1(w[2]) || !isStrW(w[3]) || !isBeq(w[4]) ||
        !isAdrp(w[5]) || !isAddX(w[6]))
        return 0;
    unsigned a = rd(w[0]), b = w[1] & 31;
    if (rn(w[1]) != a || rd(w[2]) != b || rn(w[2]) != b || (w[3] & 31) != b || rn(w[3]) != a ||
        imm12(w[1]) != imm12(w[3]) || rd(w[5]) != 0 || rd(w[6]) != 0 || rn(w[6]) != 0)
        return 0;
    *counter = adrpPage(w[0], textAddress + i * 4) + imm12(w[1]) * 4;
    *mutex = adrpPage(w[5], textAddress + (i + 5) * 4) + imm12(w[6]);
    *call = 0;
    return 1;
}

/// adrp x0; add x0,x0,#m; bl; adrp xA; ldr wB,[xA,#c]; add wB,wB,#1; str wB,[xA,#c]
static int matchLock(const uint8_t *text, size_t count, size_t i, uint64_t textAddress,
                     uint64_t *mutex, uint64_t *counter, uint64_t *call) {
    if (i + 7 > count)
        return 0;
    uint32_t w[7];
    for (size_t k = 0; k < 7; k++)
        w[k] = wordAt(text, i + k);
    if (!isAdrp(w[0]) || !isAddX(w[1]) || !isBl(w[2]) || !isAdrp(w[3]) || !isLdrW(w[4]) ||
        !isAddW1(w[5]) || !isStrW(w[6]))
        return 0;
    unsigned a = rd(w[3]), b = w[4] & 31;
    if (rd(w[0]) != 0 || rd(w[1]) != 0 || rn(w[1]) != 0 || rn(w[4]) != a || rd(w[5]) != b ||
        rn(w[5]) != b || (w[6] & 31) != b || rn(w[6]) != a || imm12(w[4]) != imm12(w[6]))
        return 0;
    *mutex = adrpPage(w[0], textAddress + i * 4) + imm12(w[1]);
    *counter = adrpPage(w[3], textAddress + (i + 3) * 4) + imm12(w[4]) * 4;
    *call = blTarget(w[2], textAddress + (i + 2) * 4);
    return 1;
}

/// iOS 26 unlock: bl; mov xR, x0; adrp x0; add x0,x0,#m; bl; cbz wR
static int matchUnlockIOS26(const uint8_t *text, size_t count, size_t i, uint64_t textAddress,
                            uint64_t *mutex, uint64_t *counter, uint64_t *call) {
    if (i + 6 > count)
        return 0;
    uint32_t w[6];
    for (size_t k = 0; k < 6; k++)
        w[k] = wordAt(text, i + k);
    if (!isBl(w[0]) || !isMovXX0(w[1]) || !isAdrp(w[2]) || !isAddX(w[3]) || !isBl(w[4]) ||
        !isCbzW(w[5]))
        return 0;
    unsigned r = rd(w[1]);
    if (r == 0 || rd(w[2]) != 0 || rd(w[3]) != 0 || rn(w[3]) != 0 || (w[5] & 31) != r)
        return 0;
    *mutex = adrpPage(w[2], textAddress + (i + 2) * 4) + imm12(w[3]);
    *counter = 0;
    *call = blTarget(w[4], textAddress + (i + 4) * 4);
    return 1;
}

/// iOS 26 lock: adrp x0; add x0,x0,#m; bl; bl (referencing `targetMutex`)
static int findLockIOS26(const uint8_t *text, size_t count, uint64_t textAddress,
                         uint64_t targetMutex, uint64_t *address, uint64_t *call) {
    int found = 0;
    for (size_t start = 0; start < count; start++) {
        if (!isFunctionPrologue(wordAt(text, start)))
            continue;
        for (size_t offset = 1; offset < FUNCTION_WINDOW && start + offset < count; offset++) {
            if (isFunctionPrologue(wordAt(text, start + offset)))
                break;
            size_t i = start + offset;
            if (i + 4 > count)
                break;
            uint32_t w0 = wordAt(text, i), w1 = wordAt(text, i + 1);
            uint32_t w2 = wordAt(text, i + 2), w3 = wordAt(text, i + 3);
            if (!isAdrp(w0) || !isAddX(w1) || !isBl(w2) || !isBl(w3))
                continue;
            if (rd(w0) != 0 || rd(w1) != 0 || rn(w1) != 0)
                continue;
            uint64_t m = adrpPage(w0, textAddress + i * 4) + imm12(w1);
            if (m != targetMutex)
                continue;
            if (found++)
                return 0;
            *address = textAddress + start * 4;
            *call = blTarget(w2, textAddress + (i + 2) * 4);
            break;
        }
    }
    return found == 1;
}

int VPhoneBTHCILocate(const uint8_t *text, uint64_t textAddress, size_t textSize,
                      const uint8_t *cstrings, uint64_t cstringAddress, size_t cstringSize,
                      VPhoneBTHCISites *out) {
    size_t count = textSize / 4;

    // 1. The cstring.
    int64_t stringIndex = findCString(cstrings, cstringSize);
    if (stringIndex < 0)
        return 0;
    uint64_t stringAddress = cstringAddress + (uint64_t)stringIndex;

    // 2. RegisterCBs: the only adrp/add pair resolving to the cstring, then back to a pacibsp.
    int64_t reference = -1;
    for (size_t i = 0; i + 1 < count; i++) {
        uint32_t adrp = wordAt(text, i), add = wordAt(text, i + 1);
        if (!isAdrp(adrp) || !isAddX(add) || rn(add) != rd(adrp) || rd(add) != rd(adrp))
            continue;
        if (adrpPage(adrp, textAddress + i * 4) + imm12(add) != stringAddress)
            continue;
        if (reference >= 0)
            return 0;
        reference = (int64_t)i;
    }
    if (reference < 0)
        return 0;
    int64_t start = functionStart(text, (size_t)reference);
    if (start < 0)
        return 0;

    // 3. The five slot stores.
    uint64_t targets[SLOT_COUNT];
    size_t stores = 0;
    for (size_t i = (size_t)start; i + 1 < (size_t)start + SLOT_WINDOW && i + 1 < count; i++) {
        uint32_t adrp = wordAt(text, i), store = wordAt(text, i + 1);
        if (!isAdrp(adrp) || !isStrX(store) || rn(store) != rd(adrp))
            continue;
        if (stores == SLOT_COUNT)
            return 0;
        targets[stores++] = adrpPage(adrp, textAddress + i * 4) + imm12(store) * 8;
    }
    if (stores != SLOT_COUNT)
        return 0;
    for (size_t i = 1; i < SLOT_COUNT; i++)
        if (targets[i] != targets[0] + 8 * i)
            return 0;

    // 4 and 5. Unlock, then lock with the same mutex (and counter on iOS 27+).
    uint64_t unlock, unlockMutex, unlockCounter, unlockCall = 0;
    uint64_t lock, lockMutex, lockCounter, lockCall = 0;
    int matched =
        findFunction(text, count, textAddress, matchUnlock, &unlock, &unlockMutex, &unlockCounter,
                     &unlockCall) &&
        findFunction(text, count, textAddress, matchLock, &lock, &lockMutex, &lockCounter,
                     &lockCall) &&
        lockMutex == unlockMutex && lockCounter == unlockCounter;
    if (!matched) {
        if (!findFunction(text, count, textAddress, matchUnlockIOS26, &unlock, &unlockMutex,
                          &unlockCounter, &unlockCall) ||
            !findLockIOS26(text, count, textAddress, unlockMutex, &lock, &lockCall))
            return 0;
    }

    out->slots = targets[0];
    out->lock = lock;
    out->unlock = unlock;
    out->lockCall = lockCall;
    out->unlockCall = unlockCall;
    return 1;
}

int VPhoneBTHCILocateSCO(const uint8_t *text, uint64_t textAddress, size_t textSize,
                         const uint8_t *cstrings, uint64_t cstringAddress, size_t cstringSize,
                         VPhoneBTHCISCOSites *out) {
    if (!text || !cstrings || !out)
        return 0;
    size_t count = textSize / 4;

    // 1. BTVirtual_send from its unique log format string.
    int64_t sendStr = findUniqueCString(cstrings, cstringSize, VirtualSendName, sizeof(VirtualSendName));
    if (sendStr < 0)
        return 0;
    int64_t sendRef = findUniqueAdrpAdd(text, count, textAddress, cstringAddress + (uint64_t)sendStr);
    if (sendRef < 0)
        return 0;
    int64_t sendStart = functionStartWindow(text, (size_t)sendRef, SCO_SEND_WINDOW);
    if (sendStart < 0)
        return 0;

    // 2. BTVirtual_send calls OI_HciIfc_CopyPayload via `cbz wN; add x0, xA, xB; bl <target>`.
    // The arm64e.x1 slice uses addpt for the same destination calculation.
    int foundCopy = 0;
    uint64_t copyTarget = 0;
    for (size_t i = (size_t)sendStart + 1;
         i + 2 < count && i < (size_t)sendStart + SCO_BODY_WINDOW; i++) {
        if (isFunctionPrologue(wordAt(text, i)))
            break;
        uint32_t w0 = wordAt(text, i), w1 = wordAt(text, i + 1), w2 = wordAt(text, i + 2);
        if (!isCbzW(w0) || !isAddOrAddptXReg(w1) || rd(w1) != 0 || !isBl(w2))
            continue;
        if (foundCopy++)
            return 0;
        copyTarget = blTarget(w2, textAddress + (i + 2) * 4);
    }
    if (foundCopy != 1)
        return 0;

    // Cross-check copyTarget against OI_HciIfc_CopyPayload's unique error cstring.
    int64_t copyStr = findUniqueCString(cstrings, cstringSize, CopyPayloadErrName, sizeof(CopyPayloadErrName));
    if (copyStr < 0)
        return 0;
    int64_t copyRef = findUniqueAdrpAdd(text, count, textAddress, cstringAddress + (uint64_t)copyStr);
    if (copyRef < 0)
        return 0;
    int64_t copyStart = functionStartWindow(text, (size_t)copyRef, SCO_COPY_WINDOW);
    if (copyStart < 0 || textAddress + (uint64_t)copyStart * 4 != copyTarget)
        return 0;

    // 3. Writable VIRT transport table loaded right after "HCI Transport is set to virtual\n".
    int64_t virtStr = findUniqueCString(cstrings, cstringSize, HCIVirtualName, sizeof(HCIVirtualName));
    if (virtStr < 0)
        return 0;
    int64_t virtRef = findUniqueAdrpAdd(text, count, textAddress, cstringAddress + (uint64_t)virtStr);
    if (virtRef < 0)
        return 0;
    int foundTable = 0;
    uint64_t virtTable = 0;
    for (size_t i = (size_t)virtRef + 2;
         i + 2 < count && i < (size_t)virtRef + VIRT_TABLE_WINDOW; i++) {
        uint32_t w0 = wordAt(text, i), w1 = wordAt(text, i + 1), w2 = wordAt(text, i + 2);
        // On 23G90 the next case (PCIe) also stores a table within this window.
        if (isB(w0) || isFunctionPrologue(w0))
            break;
        if (!isAdrp(w0) || !isAddX(w1) || rd(w1) != rd(w0) || rn(w1) != rd(w0) ||
            !isStrX(w2) || (w2 & 31) != rd(w0))
            continue;
        if (foundTable)
            return 0;
        virtTable = adrpPage(w0, textAddress + i * 4) + imm12(w1);
        foundTable = 1;
    }
    if (!foundTable)
        return 0;

    // 4. Both the read log and the delivery log must resolve to one handle_read function.
    int64_t readStr = findUniqueCString(cstrings, cstringSize, HandleReadName, sizeof(HandleReadName));
    if (readStr < 0)
        return 0;
    int64_t readRef = findUniqueAdrpAdd(text, count, textAddress, cstringAddress + (uint64_t)readStr);
    if (readRef < 0)
        return 0;
    int64_t readStart = functionStartWindow(text, (size_t)readRef, SCO_SEND_WINDOW);
    if (readStart < 0)
        return 0;
    int64_t dataStr = findUniqueCString(cstrings, cstringSize, DataReceivedName,
                                        sizeof(DataReceivedName));
    if (dataStr < 0)
        return 0;
    int64_t dataRef = findUniqueAdrpAdd(text, count, textAddress, cstringAddress + (uint64_t)dataStr);
    if (dataRef <= readRef ||
        functionStartWindow(text, (size_t)dataRef, SCO_BODY_WINDOW) != readStart)
        return 0;

    out->virtTable = virtTable;
    out->virtualSend = textAddress + (uint64_t)sendStart * 4;
    out->copyPayload = copyTarget;
    out->handleRead = textAddress + (uint64_t)readStart * 4;
    return 1;
}

int VPhoneBTHCIStubSlot(const uint8_t *stubs, uint64_t stubsAddress, size_t stubsSize,
                        uint64_t targetAddress, uint64_t *slotAddress) {
    if (!stubs || !slotAddress || targetAddress < stubsAddress)
        return 0;
    uint64_t off64 = targetAddress - stubsAddress;
    if ((off64 & 3u) != 0 || off64 > stubsSize)
        return 0;
    size_t off = (size_t)off64;
    const uint8_t *entry = stubs + off;

    // arm64e __auth_stubs: adrp x17, page; add x17, x17, #off; ldr x16, [x17]; braa x16, x17
    if (stubsSize - off >= 16) {
        uint32_t w0 = wordAt(entry, 0), w1 = wordAt(entry, 1);
        uint32_t w2 = wordAt(entry, 2), w3 = wordAt(entry, 3);
        if (isAdrp(w0) && rd(w0) == 17 && isAddX(w1) && rd(w1) == 17 && rn(w1) == 17 &&
            w2 == 0xf9400230u && w3 == 0xd71f0a11u) {
            *slotAddress = adrpPage(w0, targetAddress) + imm12(w1);
            return 1;
        }
    }

    // arm64 __stubs: adrp x16, page; ldr x16, [x16, #off]; br x16
    if (stubsSize - off >= 12) {
        uint32_t w0 = wordAt(entry, 0), w1 = wordAt(entry, 1), w2 = wordAt(entry, 2);
        if (isAdrp(w0) && rd(w0) == 16 && isLdrX(w1) && rd(w1) == 16 && rn(w1) == 16 &&
            w2 == 0xd61f0200u) {
            *slotAddress = adrpPage(w0, targetAddress) + imm12(w1) * 8;
            return 1;
        }
    }

    return 0;
}
