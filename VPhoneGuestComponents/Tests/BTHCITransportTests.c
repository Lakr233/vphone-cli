#include "VPhoneBTHCILocator.h"
#include "VPhoneBTHCIQueue.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures;

#define CHECK(condition)                                                                           \
    do {                                                                                           \
        if (!(condition)) {                                                                        \
            failures++;                                                                            \
            fprintf(stderr, "FAILED %s:%d: %s\n", __FILE__, __LINE__, #condition);                 \
        }                                                                                          \
    } while (0)

// Words copied from the stock 24A446 bluetoothd at their real addresses.
static const uint32_t registerWords[] = {
    0xd503237f, 0xa9be4ff4, 0xa9017bfd, 0x910043fd, 0xaa0003f3, 0xf0003380, 0x91029400, 0x97f723fd,
    0xb40002f3, 0xf9400268, 0xb40002a8, 0xf9400669, 0xb4000269, 0xf9400a6a, 0xb400022a, 0xf9400e6b,
    0xb40001eb, 0xf940126c, 0xb40001ac, 0x52800000, 0x900043ad, 0xf90195a8, 0x900043a8, 0xf9019909,
    0x900043a8, 0xf9019d0a, 0x900043a8, 0xf901a10b, 0x900043a8, 0xf901a50c, 0x14000005, 0xf0003380,
    0x91031000, 0x97f723e3, 0x52800e40, 0xa9417bfd, 0xa8c24ff4, 0xd65f0fff};
static const uint32_t lockWords[] = {0xd503237f, 0xa9bd57f6, 0xa9014ff4, 0xa9027bfd,
                                     0x910083fd, 0xd0006100, 0x912fe000, 0x94241fd1,
                                     0xd0006108, 0xb94c3909, 0x11000529, 0xb90c3909};
static const uint32_t unlockWords[] = {0xd503237f, 0xa9be4ff4, 0xa9017bfd, 0x910043fd, 0xb00060a8,
                                       0xb94c3909, 0x71000529, 0xb90c3909, 0x54000140, 0x900060a0,
                                       0x912fe000, 0xa9417bfd, 0xa8c24ff4, 0xd50323ff, 0xca1e07d0,
                                       0xb6f00050, 0xd4388e20, 0x1423ea61};

// Words copied from the stock 24A94425 (arm64e.x1) bluetoothd at their real addresses.
static const uint32_t registerWordsX1[] = {
    0xdac1a7fe, 0xa9be4ff4, 0xa9017bfd, 0x910043fd, 0xaa0003f3, 0x90003340, 0x91369400, 0x97f733d6,
    0xb40002f3, 0xf9400268, 0xb40002a8, 0xf9400669, 0xb4000269, 0xf9400a6a, 0xb400022a, 0xf9400e6b,
    0xb40001eb, 0xf940126c, 0xb40001ac, 0x52800000, 0x900043ad, 0xf90195a8, 0x900043a8, 0xf9019909,
    0x900043a8, 0xf9019d0a, 0x900043a8, 0xf901a10b, 0x900043a8, 0xf901a50c, 0x14000005, 0x90003340,
    0x91371000, 0x97f733bc, 0x52800e40, 0xa9417bfd, 0xa8c24ff4, 0x552004bf};
static const uint32_t lockWordsX1[] = {0xdac1a7fe, 0xa9bd57f6, 0xa9014ff4, 0xa9027bfd,
                                       0x910083fd, 0xd00060c0, 0x912fe000, 0x9423d70e,
                                       0xd00060c8, 0xb94c3909, 0x11000529, 0xb90c3909};
static const uint32_t unlockWordsX1[] = {0xdac1a7fe, 0xa9be4ff4, 0xa9017bfd, 0x910043fd, 0xb0006068,
                                         0xb94c3909, 0x71000529, 0xb90c3909, 0x540000e0, 0xb0006060,
                                         0x912fe000, 0xa9417bfd, 0xa8c24ff4, 0xf3a001bf, 0x1423a1ba};

// Words copied from the stock 23G90 (iOS 26.6.2) bluetoothd at their real addresses.
static const uint32_t registerWords26[] = {
    0xd503237f, 0xa9be4ff4, 0xa9017bfd, 0x910043fd, 0xaa0003f3, 0xb00034a0, 0x910e1400, 0x94004e6a,
    0xb40002f3, 0xf9400268, 0xb40002a8, 0xf9400669, 0xb4000269, 0xf9400a6a, 0xb400022a, 0xf9400e6b,
    0xb40001eb, 0xf940126c, 0xb40001ac, 0x52800000, 0xf000432d, 0xf904b1a8, 0xf0004328, 0xf904b509,
    0xf0004328, 0xf904b90a, 0xf0004328, 0xf904bd0b, 0xf0004328, 0xf904c10c, 0x14000005, 0xb00034a0,
    0x910e9000, 0x94004e50, 0x52800e40, 0xa9417bfd, 0xa8c24ff4, 0xd65f0fff};
static const uint32_t lockWords26[] = {0xd503237f, 0xa9bd57f6, 0xa9014ff4, 0xa9027bfd,
                                       0x910083fd, 0xf0005a00, 0x91054000, 0x9421a31e,
                                       0x9421a335, 0xf0005a13, 0x91064273, 0xaa1303e1};
static const uint32_t unlockWords26[] = {0xd503237f, 0xa9be4ff4, 0xa9017bfd, 0x910043fd,
                                         0x94005978, 0xaa0003f3, 0xf00059c0, 0x91054000,
                                         0x942182c1, 0x34000113, 0xa9417bfd, 0xa8c24ff4,
                                         0xd50323ff, 0xca1e07d0};

#define REGISTER_ADDRESS UINT64_C(0x1003c42a0)
#define LOCK_ADDRESS UINT64_C(0x100003a30)
#define UNLOCK_ADDRESS UINT64_C(0x100010fe8)
#define CSTRING_ADDRESS UINT64_C(0x100a370a5)
#define REGISTER_X1_ADDRESS UINT64_C(0x1003bcf40)
#define LOCK_X1_ADDRESS UINT64_C(0x100003a30)
#define UNLOCK_X1_ADDRESS UINT64_C(0x100010f84)
#define CSTRING_X1_ADDRESS UINT64_C(0x100a24da5)
#define REGISTER_26_ADDRESS UINT64_C(0x1002ef7ac)
#define LOCK_26_ADDRESS UINT64_C(0x100003930)
#define UNLOCK_26_ADDRESS UINT64_C(0x10000bac0)
#define CSTRING_26_ADDRESS UINT64_C(0x100984385)
#define LOCK_COPY_ADDRESS UINT64_C(0x100020000)
#define UNLOCK_COPY_ADDRESS UINT64_C(0x100030000)
#define TEXT_ADDRESS LOCK_26_ADDRESS
#define TEXT_SIZE ((size_t)(REGISTER_ADDRESS + 0x1000 - TEXT_ADDRESS))

typedef struct {
    uint8_t *text;
    uint8_t cstrings[64];
} Image;

static void put(Image *image, uint64_t address, const uint32_t *words, size_t count) {
    for (size_t i = 0; i < count; i++) {
        uint8_t *p = image->text + (address - TEXT_ADDRESS) + i * 4;
        p[0] = (uint8_t)words[i];
        p[1] = (uint8_t)(words[i] >> 8);
        p[2] = (uint8_t)(words[i] >> 16);
        p[3] = (uint8_t)(words[i] >> 24);
    }
}

#define PUT(image, address, words) put(image, address, words, sizeof(words) / sizeof(words[0]))

static uint32_t encodeAdrp(uint64_t pc, uint64_t target, unsigned reg) {
    int64_t delta = (int64_t)((target & ~UINT64_C(0xfff)) - (pc & ~UINT64_C(0xfff))) >> 12;
    uint32_t imm = (uint32_t)delta & 0x1fffffu;
    return 0x90000000u | ((imm & 3u) << 29) | (((imm >> 2) & 0x7ffffu) << 5) | (reg & 31u);
}

static void build(Image *image) {
    memset(image->text, 0, TEXT_SIZE);
    memset(image->cstrings, 0, sizeof(image->cstrings));
    PUT(image, REGISTER_ADDRESS, registerWords);
    PUT(image, LOCK_ADDRESS, lockWords);
    PUT(image, UNLOCK_ADDRESS, unlockWords);
    memcpy(image->cstrings, "BTVirtualTransportRegisterCBs\n", 31);
}

static int locate(Image *image, VPhoneBTHCISites *sites) {
    return VPhoneBTHCILocate(image->text, TEXT_ADDRESS, TEXT_SIZE, image->cstrings, CSTRING_ADDRESS,
                             sizeof(image->cstrings), sites);
}

static void locatorTests(void) {
    Image image;
    image.text = malloc(TEXT_SIZE);
    VPhoneBTHCISites sites;

    build(&image);
    CHECK(locate(&image, &sites) == 1);
    CHECK(sites.slots == UINT64_C(0x100c38328));
    CHECK(sites.lock == UINT64_C(0x100003a30));
    CHECK(sites.unlock == UINT64_C(0x100010fe8));
    CHECK(sites.lockCall == UINT64_C(0x10090b990));
    CHECK(sites.unlockCall == 0);

    build(&image);
    memset(image.cstrings, 0, sizeof(image.cstrings));
    CHECK(locate(&image, &sites) == 0);

    // The fourth slot store moves, so the targets are no longer consecutive.
    build(&image);
    uint32_t moved = registerWords[27] + 0x400;
    put(&image, REGISTER_ADDRESS + 27 * 4, &moved, 1);
    CHECK(locate(&image, &sites) == 0);

    build(&image);
    memset(image.text + (LOCK_ADDRESS - TEXT_ADDRESS), 0, sizeof(lockWords));
    CHECK(locate(&image, &sites) == 0);

    build(&image);
    PUT(&image, LOCK_COPY_ADDRESS, lockWords);
    CHECK(locate(&image, &sites) == 0);

    build(&image);
    memset(image.text + (UNLOCK_ADDRESS - TEXT_ADDRESS), 0, sizeof(unlockWords));
    CHECK(locate(&image, &sites) == 0);

    build(&image);
    PUT(&image, UNLOCK_COPY_ADDRESS, unlockWords);
    CHECK(locate(&image, &sites) == 0);

    // Stock 24A94425 (arm64e.x1) bluetoothd using PACIBSPPC prologues.
    memset(image.text, 0, TEXT_SIZE);
    memset(image.cstrings, 0, sizeof(image.cstrings));
    PUT(&image, REGISTER_X1_ADDRESS, registerWordsX1);
    PUT(&image, LOCK_X1_ADDRESS, lockWordsX1);
    PUT(&image, UNLOCK_X1_ADDRESS, unlockWordsX1);
    memcpy(image.cstrings, "BTVirtualTransportRegisterCBs\n", 31);
    CHECK(VPhoneBTHCILocate(image.text, TEXT_ADDRESS, TEXT_SIZE, image.cstrings,
                            CSTRING_X1_ADDRESS, sizeof(image.cstrings), &sites) == 1);
    CHECK(sites.slots == UINT64_C(0x100c30328));
    CHECK(sites.lock == LOCK_X1_ADDRESS);
    CHECK(sites.unlock == UNLOCK_X1_ADDRESS);
    CHECK(sites.lockCall == UINT64_C(0x1008f9684));
    CHECK(sites.unlockCall == 0);

    // PACNBIBSPPC and mixed lowered/unlowered prologues also match uniquely.
    uint32_t pacnbibsppc = 0xdac187feu;
    uint32_t pacibsp = 0xd503237fu;
    put(&image, REGISTER_X1_ADDRESS, &pacnbibsppc, 1);
    put(&image, LOCK_X1_ADDRESS, &pacibsp, 1);
    CHECK(VPhoneBTHCILocate(image.text, TEXT_ADDRESS, TEXT_SIZE, image.cstrings,
                            CSTRING_X1_ADDRESS, sizeof(image.cstrings), &sites) == 1);
    CHECK(sites.slots == UINT64_C(0x100c30328));
    CHECK(sites.lock == LOCK_X1_ADDRESS);
    CHECK(sites.unlock == UNLOCK_X1_ADDRESS);

    // A short function prologue immediately preceding unlock does not cause a double match.
    uint32_t stub[] = {0xdac1a7fe, 0x5520001f};
    put(&image, UNLOCK_X1_ADDRESS - sizeof(stub), stub, 2);
    CHECK(VPhoneBTHCILocate(image.text, TEXT_ADDRESS, TEXT_SIZE, image.cstrings,
                            CSTRING_X1_ADDRESS, sizeof(image.cstrings), &sites) == 1);
    CHECK(sites.unlock == UNLOCK_X1_ADDRESS);

    // Stock 23G90 (iOS 26.6.2) bluetoothd using direct pthread_mutex lock/unlock.
    memset(image.text, 0, TEXT_SIZE);
    memset(image.cstrings, 0, sizeof(image.cstrings));
    PUT(&image, REGISTER_26_ADDRESS, registerWords26);
    PUT(&image, LOCK_26_ADDRESS, lockWords26);
    PUT(&image, UNLOCK_26_ADDRESS, unlockWords26);
    memcpy(image.cstrings, "BTVirtualTransportRegisterCBs\n", 31);
    CHECK(VPhoneBTHCILocate(image.text, TEXT_ADDRESS, TEXT_SIZE, image.cstrings,
                            CSTRING_26_ADDRESS, sizeof(image.cstrings), &sites) == 1);
    CHECK(sites.slots == UINT64_C(0x100b56960));
    CHECK(sites.lock == LOCK_26_ADDRESS);
    CHECK(sites.unlock == UNLOCK_26_ADDRESS);
    CHECK(sites.lockCall == UINT64_C(0x10086c5c4));
    CHECK(sites.unlockCall == UINT64_C(0x10086c5e4));

    // Missing or duplicated iOS 26 lock/unlock must fail cleanly.
    memset(image.text + (LOCK_26_ADDRESS - TEXT_ADDRESS), 0, sizeof(lockWords26));
    CHECK(VPhoneBTHCILocate(image.text, TEXT_ADDRESS, TEXT_SIZE, image.cstrings,
                            CSTRING_26_ADDRESS, sizeof(image.cstrings), &sites) == 0);
    PUT(&image, LOCK_26_ADDRESS, lockWords26);
    memset(image.text + (UNLOCK_26_ADDRESS - TEXT_ADDRESS), 0, sizeof(unlockWords26));
    CHECK(VPhoneBTHCILocate(image.text, TEXT_ADDRESS, TEXT_SIZE, image.cstrings,
                            CSTRING_26_ADDRESS, sizeof(image.cstrings), &sites) == 0);
    PUT(&image, UNLOCK_26_ADDRESS, unlockWords26);

    // A verbatim copy at another address references a different mutex and must not collide.
    PUT(&image, LOCK_COPY_ADDRESS, lockWords26);
    CHECK(VPhoneBTHCILocate(image.text, TEXT_ADDRESS, TEXT_SIZE, image.cstrings,
                            CSTRING_26_ADDRESS, sizeof(image.cstrings), &sites) == 1);
    // Retargeting the duplicate's adrp to mutex 0x100b46150 must fail as a duplicated lock.
    uint32_t retargeted = encodeAdrp(LOCK_COPY_ADDRESS + 5 * 4, UINT64_C(0x100b46150), 0);
    put(&image, LOCK_COPY_ADDRESS + 5 * 4, &retargeted, 1);
    CHECK(VPhoneBTHCILocate(image.text, TEXT_ADDRESS, TEXT_SIZE, image.cstrings,
                            CSTRING_26_ADDRESS, sizeof(image.cstrings), &sites) == 0);
    memset(image.text + (LOCK_COPY_ADDRESS - TEXT_ADDRESS), 0, sizeof(lockWords26));

    // A duplicated iOS 26 unlock must fail cleanly.
    PUT(&image, UNLOCK_COPY_ADDRESS, unlockWords26);
    CHECK(VPhoneBTHCILocate(image.text, TEXT_ADDRESS, TEXT_SIZE, image.cstrings,
                            CSTRING_26_ADDRESS, sizeof(image.cstrings), &sites) == 0);

    free(image.text);
}

// Sparse instruction windows from the 23G90 arm64e guest bluetoothd, at their unslid addresses.
// Keep the branch and the next transport's similar store in the table window.
#define SCO_STRINGS UINT64_C(0x10095f000)
#define SCO_STRINGS_SIZE 0x26000
static const uint32_t scoSend26[] = {
    0xd503237f, [16] = 0xb00034a0, 0x911f0c00, [48] = 0x34000154, 0x8b1902e0, 0x97f4bef5};
static const uint32_t scoCopy26[] = {0xd503237f, [28] = 0x90004a00, 0x91312400};
static const uint32_t scoRead26[] = {
    0xd503237f, [12] = 0xb00034a0, 0x91185400, [58] = 0xb00034a0, 0x91192800};
static const uint32_t scoTable26[] = {
    0xd00036c0, 0x9105a000, 0x9401ad64, 0x52800000, 0x90004548, 0x911fc108,
    0xf9000288, 0x90004548, 0x911dc108, 0x14000014, 0xd00036c0, 0x91048800,
    0x9401ad5a, 0x52800000, 0xd0004528, 0x91006108, 0xf9000288};

static int locateSCO(Image *image, const uint8_t *strings, VPhoneBTHCISCOSites *sites) {
    return VPhoneBTHCILocateSCO(image->text, TEXT_ADDRESS, TEXT_SIZE, strings, SCO_STRINGS,
                               SCO_STRINGS_SIZE, sites);
}

static void scoLocatorTests(void) {
    Image image = {.text = calloc(1, TEXT_SIZE)};
    char *strings = calloc(1, SCO_STRINGS_SIZE);
    VPhoneBTHCISCOSites sites = {0};
    PUT(&image, UINT64_C(0x1002ef888), scoSend26);
    PUT(&image, UINT64_C(0x10001f524), scoCopy26);
    PUT(&image, UINT64_C(0x1002efd14), scoRead26);
    PUT(&image, UINT64_C(0x100297bd8), scoTable26);
    strcpy(strings + 0x257c3, "BTVirtual transport send packet type: 0x%x\n");
    strcpy(strings + 0x00c49, "OI_HciIfc_CopyPayload: OI_HCIIfc_Send_Req not in progress");
    strcpy(strings + 0x12168, "HCI Transport is set to virtual\n");
    strcpy(strings + 0x25615, "BTVirtual handle_read type %u, status 0x%x, size %d\n");
    strcpy(strings + 0x2564a, "BTVirtual handle_read OI_HCIIfc_DataReceived\n");
    const uint8_t *bytes = (const uint8_t *)strings;
    CHECK(locateSCO(&image, bytes, &sites) == 1);
    CHECK(sites.virtTable == UINT64_C(0x100b3f7f0));
    CHECK(sites.virtualSend == UINT64_C(0x1002ef888));
    CHECK(sites.copyPayload == UINT64_C(0x10001f524));
    CHECK(sites.handleRead == UINT64_C(0x1002efd14));

    // Substitute the 26B131 arm64e.x1 destination calculation in the 23G90 call sequence.
    uint32_t addpt = 0x9a1922c0; // addpt x0, x22, x25
    put(&image, UINT64_C(0x1002ef94c), &addpt, 1);
    sites.copyPayload = 0;
    CHECK(locateSCO(&image, bytes, &sites) == 1);
    CHECK(sites.copyPayload == UINT64_C(0x10001f524));
    uint32_t wrongDest = 0x9a1922c1; // addpt x1, x22, x25
    put(&image, UINT64_C(0x1002ef94c), &wrongDest, 1);
    CHECK(locateSCO(&image, bytes, &sites) == 0);
    uint32_t wrongOpcode = 0x9a1902c0; // adc x0, x22, x25
    put(&image, UINT64_C(0x1002ef94c), &wrongOpcode, 1);
    CHECK(locateSCO(&image, bytes, &sites) == 0);
    PUT(&image, UINT64_C(0x1002ef888), scoSend26);

    strcpy(strings, strings + 0x257c3);
    CHECK(locateSCO(&image, bytes, &sites) == 0);
    strings[0] = 0;

    // A second store in the virtual path is ambiguous, even though the first one looks valid.
    put(&image, UINT64_C(0x100297bfc), &scoTable26[6], 1);
    CHECK(locateSCO(&image, bytes, &sites) == 0);
    // The virtual path stores a different register. The PCIe case must not be a fallback.
    PUT(&image, UINT64_C(0x100297bd8), scoTable26);
    uint32_t wrongStore = 0xf9000289; // str x9, [x20] instead of x8
    put(&image, UINT64_C(0x100297bf0), &wrongStore, 1);
    CHECK(locateSCO(&image, bytes, &sites) == 0);
    PUT(&image, UINT64_C(0x100297bd8), scoTable26);

    uint32_t nop = 0xd503201f;
    put(&image, UINT64_C(0x1002ef950), &nop, 1);
    CHECK(locateSCO(&image, bytes, &sites) == 0);
    PUT(&image, UINT64_C(0x1002ef888), scoSend26);

    // Both receive strings must be referenced by the same function.
    put(&image, UINT64_C(0x1002efdf8), &scoRead26[0], 1);
    CHECK(locateSCO(&image, bytes, &sites) == 0);
    PUT(&image, UINT64_C(0x1002efd14), scoRead26);
    strings[0x2564a] = 0;
    CHECK(locateSCO(&image, bytes, &sites) == 0);
    free(strings);
    free(image.text);
}

static void stubSlotTests(void) {
    static const uint32_t authStub[4] = {0xd00015f1u, 0x911d0231u, 0xf9400230u, 0xd71f0a11u};
    static const uint32_t arm64Stub[3] = {0xd00003f0u, 0xf9442610u, 0xd61f0200u};
    uint8_t buf[16];
    uint64_t slot = 0;

    memcpy(buf, authStub, sizeof(authStub));
    CHECK(VPhoneBTHCIStubSlot(buf, UINT64_C(0x1008ca2dc), sizeof(buf), UINT64_C(0x1008ca2dc),
                              &slot) == 1);
    CHECK(slot == UINT64_C(0x100b88740));
    CHECK(VPhoneBTHCIStubSlot(buf, UINT64_C(0x1008ca2dc), 12, UINT64_C(0x1008ca2dc), &slot) == 0);
    CHECK(VPhoneBTHCIStubSlot(buf, UINT64_C(0x1008ca2dc), sizeof(buf), UINT64_C(0x1008ca2de),
                              &slot) == 0);
    CHECK(VPhoneBTHCIStubSlot(buf, UINT64_C(0x1008ca2dc), sizeof(buf), UINT64_C(0x1008ca2ec),
                              &slot) == 0);
    buf[12] ^= 1;
    CHECK(VPhoneBTHCIStubSlot(buf, UINT64_C(0x1008ca2dc), sizeof(buf), UINT64_C(0x1008ca2dc),
                              &slot) == 0);

    memcpy(buf, arm64Stub, sizeof(arm64Stub));
    CHECK(VPhoneBTHCIStubSlot(buf, UINT64_C(0x10025a218), sizeof(arm64Stub), UINT64_C(0x10025a218),
                              &slot) == 1);
    CHECK(slot == UINT64_C(0x1002d8848));
    CHECK(VPhoneBTHCIStubSlot(buf, UINT64_C(0x10025a218), 8, UINT64_C(0x10025a218), &slot) == 0);
    buf[8] ^= 1;
    CHECK(VPhoneBTHCIStubSlot(buf, UINT64_C(0x10025a218), sizeof(arm64Stub), UINT64_C(0x10025a218),
                              &slot) == 0);
}

static void queueTests(void) {
    VPhoneBTHCIQueue *queue = calloc(1, sizeof(*queue));
    uint8_t chunk[4096];
    uint8_t expected[VPHONE_BTHCI_QUEUE_CAPACITY];
    size_t total = 0;
    for (int i = 0; i < 16; i++) {
        memset(chunk, i + 1, sizeof(chunk));
        memset(expected + total, i + 1, sizeof(chunk));
        CHECK(VPhoneBTHCIQueueAppend(queue, chunk, sizeof(chunk)) == 1);
        total += sizeof(chunk);
    }
    CHECK(total == VPHONE_BTHCI_QUEUE_CAPACITY && queue->length == total);
    uint8_t one = 0xee;
    CHECK(VPhoneBTHCIQueueAppend(queue, &one, 1) == 0);
    CHECK(queue->length == VPHONE_BTHCI_QUEUE_CAPACITY);
    CHECK(memcmp(queue->bytes, expected, total) == 0);
    free(queue);
}

static void backoffTests(void) {
    static const unsigned expected[] = {100, 200, 400, 800, 1600, 2000, 2000};
    for (unsigned i = 0; i < 7; i++)
        CHECK(VPhoneBTHCIBackoffMilliseconds(i) == expected[i]);
    CHECK(VPhoneBTHCIBackoffMilliseconds(40) == 2000);
}

int main(void) {
    locatorTests();
    scoLocatorTests();
    stubSlotTests();
    queueTests();
    backoffTests();
    if (failures) {
        fprintf(stderr, "%d checks failed\n", failures);
        return 1;
    }
    puts("BTHCITransportTests: all checks passed");
    return 0;
}
