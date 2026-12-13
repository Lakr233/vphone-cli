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

#define REGISTER_ADDRESS UINT64_C(0x1003c42a0)
#define LOCK_ADDRESS UINT64_C(0x100003a30)
#define UNLOCK_ADDRESS UINT64_C(0x100010fe8)
#define CSTRING_ADDRESS UINT64_C(0x100a370a5)
#define REGISTER_X1_ADDRESS UINT64_C(0x1003bcf40)
#define LOCK_X1_ADDRESS UINT64_C(0x100003a30)
#define UNLOCK_X1_ADDRESS UINT64_C(0x100010f84)
#define CSTRING_X1_ADDRESS UINT64_C(0x100a24da5)
#define LOCK_COPY_ADDRESS UINT64_C(0x100020000)
#define UNLOCK_COPY_ADDRESS UINT64_C(0x100030000)
#define TEXT_ADDRESS LOCK_ADDRESS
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

    free(image.text);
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
    queueTests();
    backoffTests();
    if (failures) {
        fprintf(stderr, "%d checks failed\n", failures);
        return 1;
    }
    puts("BTHCITransportTests: all checks passed");
    return 0;
}
