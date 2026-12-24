/* The guest's NVRAM.
 *
 * nvram.bin is the util disk that a restore writes the boot firmware to. One of
 * its regions is the NVRAM: two banks of the same size. Whoever saves it writes
 * the bank that is not in use and gives it the next generation, so a save that is
 * cut short leaves the other bank. On a device, and on a guest in DFU mode, iBoot
 * picks the newest bank, hands it to the kernel in /chosen and does what the guest
 * asked the firmware for. A normal boot here runs no iBoot, so this file does it. */
#define _DARWIN_C_SOURCE
#include "vphone_hv.h"
#include "vphone_hv_periph.h"

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* An entry of the util node's `regions` is {id, offset, size}. */
#define NVRAM_REGION_ID     2U
#define NVRAM_BANKS         2U
#define NVRAM_HEADER_SIZE   0x20U /* a partition header, Adler-32, generation, 8 unused bytes */
#define NVRAM_ADLER         0x10U
#define NVRAM_GENERATION    0x14U
#define NVRAM_UNSAVED_SIZE  0x2000U
#define NVRAM_V3_SIGNATURE  0x4e565633U /* 'NVV3' */
#define NVRAM_V3_VERSION    0x0eU
#define PARTITION_HEADER    16U

/* AppleVirtualPlatform keeps how far the guest's clock is from the virtual RTC in
 * this variable and reads it back at boot. timed takes an RTC without an offset
 * for one that was reset: it throws its state away and sets the clock to the last
 * time it saved that state, hours back. The RTC follows the Mac's clock over a
 * restart, so the saved state does fit, and any offset but zero lets timed use it.
 * Banks from a restore, and new ones, do not have the variable. */
static const char k_rtc_offset[] = "com.apple.System.rtc-offset=0x1";

/* Settings asks for Developer Mode with this variable. The firmware passes it on
 * once: it deletes the variable and puts the value into /chosen, and there AMFI
 * takes 1 or 2 for a start that may turn Developer Mode on or off. */
static const char k_mode_change[] = "security-mode-change-enable";

static uint8_t partition_checksum(const uint8_t *h) {
    uint32_t s = 0;
    for (uint32_t i = 0; i < PARTITION_HEADER; i++) if (i != 1) s += h[i];
    while (s > 0xffU) s = (s >> 8) + (s & 0xffU);
    return (uint8_t)s;
}

static void make_partition(uint8_t *h, uint8_t signature, uint32_t size, const char *name) {
    uint32_t blocks = size / 16U;
    h[0] = signature; h[2] = (uint8_t)(blocks & 0xffU); h[3] = (uint8_t)(blocks >> 8);
    memcpy(h + 4, name, strlen(name));
    h[1] = partition_checksum(h);
}

static uint32_t bank_adler(const uint8_t *bank, uint32_t size) {
    uint32_t s1 = 1U, s2 = 0U;
    for (uint32_t i = NVRAM_GENERATION; i < size;) {
        uint32_t end = (size - i > 5000U) ? i + 5000U : size;
        for (; i < end; i++) { s1 += bank[i]; s2 += s1; }
        s1 %= 65521U; s2 %= 65521U;
    }
    return (s2 << 16) | s1;
}

static uint32_t bank_word(const uint8_t *bank, uint32_t at) {
    uint32_t v;
    memcpy(&v, bank + at, sizeof(v));
    return v;
}

static void seal_bank(uint8_t *bank, uint32_t size, uint32_t generation) {
    memcpy(bank + NVRAM_GENERATION, &generation, 4);
    uint32_t adler = bank_adler(bank, size);
    memcpy(bank + NVRAM_ADLER, &adler, 4);
}

/* XNU looks at no more than this when it picks the newest bank. A bank keeps the
 * version it was made with, 1 or 2, over every save; they differ in the names. */
static bool header_valid(const uint8_t *bank) {
    return bank[1] == partition_checksum(bank) &&
           (memcmp(bank + 4, "nvram", 5) == 0 || memcmp(bank + 4, "2nvram", 6) == 0);
}

/* The partitions that a restore makes. */
static uint8_t *make_bank(uint32_t size) {
    uint8_t *bank = calloc(1, size);
    if (!bank) return NULL;
    make_partition(bank, 0x5a, NVRAM_HEADER_SIZE, "nvram");
    make_partition(bank + NVRAM_HEADER_SIZE, 0x71, size - NVRAM_HEADER_SIZE, "common");
    seal_bank(bank, size, 1U);
    return bank;
}

/* The variables of a partition, `name=value` strings one after the other. */
static uint8_t *find_partition(uint8_t *bank, uint32_t size, const char *name, uint32_t *len) {
    char v1[12] = {0}, v2[12] = {'2'};
    memcpy(v1, name, strlen(name)); memcpy(v2 + 1, name, strlen(name));
    for (uint32_t at = 0; size - at >= PARTITION_HEADER;) {
        uint32_t n = 16U * (bank[at + 2] | (uint32_t)bank[at + 3] << 8);
        if (n < PARTITION_HEADER || n > size - at) break;
        if (!memcmp(bank + at + 4, v1, 12) || !memcmp(bank + at + 4, v2, 12)) {
            *len = n - PARTITION_HEADER;
            return bank + at + PARTITION_HEADER;
        }
        at += n;
    }
    return NULL;
}

/* The value of `name`, or NULL and in `end` where the variables stop. */
static uint8_t *find_variable(uint8_t *part, uint32_t len, const char *name, uint32_t *end) {
    size_t name_len = strlen(name);
    uint32_t at = 0;
    while (at < len && part[at]) {
        const uint8_t *stop = memchr(part + at, 0, len - at);
        if (!stop) break;
        uint32_t n = (uint32_t)(stop - (part + at));
        if (n > name_len && !memcmp(part + at, name, name_len) && part[at + name_len] == '=')
            return part + at + name_len + 1;
        at += n + 1U;
    }
    if (end) *end = at;
    return NULL;
}

static const char *const k_partitions[] = {"common", "system"};

static bool has_variable(uint8_t *bank, uint32_t size, const char *name) {
    for (size_t i = 0; i < 2; i++) {
        uint32_t len = 0;
        uint8_t *part = find_partition(bank, size, k_partitions[i], &len);
        if (part && find_variable(part, len, name, NULL)) return true;
    }
    return false;
}

/* Delete `name` from every partition. True if it was there, with its value. */
static bool take_variable(uint8_t *bank, uint32_t size, const char *name, uint32_t *value) {
    bool found = false;
    for (size_t i = 0; i < 2; i++) {
        uint32_t len = 0;
        uint8_t *part = find_partition(bank, size, k_partitions[i], &len), *hit;
        while (part && (hit = find_variable(part, len, name, NULL))) {
            if (!found) *value = (uint32_t)strtoul((const char *)hit, NULL, 0);
            found = true;
            uint8_t *start = hit - strlen(name) - 1, *next = hit + strlen((const char *)hit) + 1;
            size_t rest = (size_t)(part + len - next);
            memmove(start, next, rest);
            memset(start + rest, 0, (size_t)(next - start));
        }
    }
    return found;
}

static void add_rtc_offset(uint8_t *bank, uint32_t size) {
    static const char name[] = "com.apple.System.rtc-offset";
    if (has_variable(bank, size, name)) return;
    /* XNU looks for a name without a GUID in this partition. */
    uint32_t len = 0, end = 0;
    uint8_t *part = find_partition(bank, size, "common", &len);
    if (!part) return;
    (void)find_variable(part, len, name, &end);
    if (end >= len || len - end < sizeof(k_rtc_offset) + 1U) return;
    memcpy(part + end, k_rtc_offset, sizeof(k_rtc_offset));
    seal_bank(bank, size, bank_word(bank, NVRAM_GENERATION));
}

typedef struct { int fd; uint64_t offset; uint32_t bank_size; } nvram_store_t;

static bool open_store(vphone_dt_node_t *root, const char *path, nvram_store_t *out) {
    uint32_t len = 0, region[3] = {0};
    const uint8_t *regions = vphone_dt_prop(vphone_dt_find(root, "util"), "regions", &len);
    for (uint32_t at = 0; regions && at + sizeof(region) <= len; at += (uint32_t)sizeof(region)) {
        memcpy(region, regions + at, sizeof(region));
        if (region[0] == NVRAM_REGION_ID) break;
    }
    uint32_t bank_size = region[2] / NVRAM_BANKS;
    if (region[0] != NVRAM_REGION_ID || bank_size < NVRAM_UNSAVED_SIZE || bank_size > VPHONE_NVRAM_BANK_MAX ||
        bank_size % 16U) {
        printf("[nvram] the device tree names no NVRAM region\n");
        return false;
    }
    int fd = open(path, O_RDWR | O_CLOEXEC);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        printf("[nvram] %s cannot be opened for writing\n", path);
        if (fd >= 0) close(fd);
        return false;
    }
    uint64_t magic = 0, base = 0;
    if (pread(fd, &magic, sizeof(magic), 0) == (ssize_t)sizeof(magic) && magic == VZ_AUX_STORAGE_MAGIC)
        base = VZ_AUX_STORAGE_DATA_OFFSET;
    uint64_t offset = base + region[1];
    if ((uint64_t)st.st_size < offset + (uint64_t)bank_size * NVRAM_BANKS) {
        printf("[nvram] %s is too short to hold the NVRAM\n", path);
        close(fd);
        return false;
    }
    *out = (nvram_store_t){ .fd = fd, .offset = offset, .bank_size = bank_size };
    return true;
}

static bool write_bank(const nvram_store_t *st, uint32_t index, const uint8_t *data, uint32_t len) {
    uint64_t offset = st->offset + (uint64_t)index * st->bank_size;
    for (uint32_t done = 0; done < len;) {
        ssize_t n = pwrite(st->fd, data + done, len - done, (off_t)(offset + done));
        if (n <= 0) return false;
        done += (uint32_t)n;
    }
    return fcntl(st->fd, F_FULLFSYNC) == 0 || fsync(st->fd) == 0;
}

static bool read_bank(const nvram_store_t *st, uint32_t index, uint8_t *out) {
    uint64_t offset = st->offset + (uint64_t)index * st->bank_size;
    for (uint32_t done = 0; done < st->bank_size;) {
        ssize_t n = pread(st->fd, out + done, st->bank_size - done, (off_t)(offset + done));
        if (n <= 0) return false;
        done += (uint32_t)n;
    }
    return true;
}

/* A bank that holds data in a form this file does not read: its Adler-32 is right
 * and its header is not one of the two above, or it is one of XNU's third format,
 * which has no checksum over the bank. The guest's next save could go over it. */
static bool has_unknown_bank(const nvram_store_t *st) {
    bool found = false;
    uint8_t *bank = malloc(st->bank_size);
    for (uint32_t i = 0; bank && !found && i < NVRAM_BANKS; i++) {
        if (!read_bank(st, i, bank) || header_valid(bank)) continue;
        found = bank_word(bank, NVRAM_ADLER) == bank_adler(bank, st->bank_size) ||
                (bank_word(bank, 0) == NVRAM_V3_SIGNATURE && bank[NVRAM_V3_VERSION] == 1U);
        if (found) printf("[nvram] bank %u has an unknown format and is left as it is\n", i);
    }
    free(bank);
    return found;
}

/* The newest bank that is whole, or a new one when none is. */
static uint8_t *read_newest_bank(const nvram_store_t *st, uint32_t *current) {
    uint8_t *newest = NULL;
    *current = 0;
    for (uint32_t i = 0; i < NVRAM_BANKS; i++) {
        uint8_t *bank = malloc(st->bank_size);
        if (!bank || !read_bank(st, i, bank)) {
            printf("[nvram] bank %u cannot be read\n", i);
        } else if (header_valid(bank)) {
            if (bank_word(bank, NVRAM_ADLER) != bank_adler(bank, st->bank_size)) {
                /* XNU would take it for the newest by its header, and save over
                 * the bank that is whole. */
                static const uint8_t none[NVRAM_HEADER_SIZE] = {0};
                printf("[nvram] bank %u was not saved completely and is dropped\n", i);
                (void)write_bank(st, i, none, sizeof(none));
            } else if (!newest || bank_word(bank, NVRAM_GENERATION) >= bank_word(newest, NVRAM_GENERATION)) {
                free(newest);
                newest = bank;
                bank = NULL;
                *current = i;
            }
        }
        free(bank);
    }
    if (newest) return newest;
    printf("[nvram] no saved NVRAM, the guest starts with an empty one\n");
    return make_bank(st->bank_size);
}

/* Do what iBoot does with the guest's request to change Developer Mode. The request
 * is off the disk before the guest starts, so that one request works for one start. */
static uint8_t *take_mode_change(const nvram_store_t *st, uint8_t *bank, uint32_t *current, vphone_dt_node_t *chosen) {
    if (!has_variable(bank, st->bank_size, k_mode_change)) return bank;
    uint8_t *next = malloc(st->bank_size);
    if (!next) return bank;
    memcpy(next, bank, st->bank_size);
    uint32_t value = 0, index = (*current + 1U) % NVRAM_BANKS;
    (void)take_variable(next, st->bank_size, k_mode_change, &value);
    seal_bank(next, st->bank_size, bank_word(bank, NVRAM_GENERATION) + 1U);
    if (!write_bank(st, index, next, st->bank_size)) {
        printf("[nvram] the Developer Mode request is left for the next start: the NVRAM cannot be saved\n");
        free(next);
        return bank;
    }
    printf("[nvram] the guest asked to change Developer Mode (%u)\n", value);
    vphone_dt_set_prop(chosen, k_mode_change, &value, sizeof(value));
    free(bank);
    *current = index;
    return next;
}

bool vphone_nvram_prepare_boot(vphone_dt_node_t *root, const char *path) {
    vphone_dt_node_t *chosen = vphone_dt_find(root, "chosen");
    if (!chosen) return false;
    nvram_store_t st = { .fd = -1 };
    uint32_t size = NVRAM_UNSAVED_SIZE, count = 1U, current = 0U;
    uint8_t *bank = NULL;
    bool saved = path && path[0] && open_store(root, path, &st);
    if (saved && has_unknown_bank(&st)) {
        close(st.fd);
        saved = false;
    }
    if (saved) {
        size = st.bank_size;
        count = NVRAM_BANKS;
        bank = read_newest_bank(&st, &current);
        if (bank) bank = take_mode_change(&st, bank, &current, chosen);
        close(st.fd);
    } else {
        printf("[nvram] what the guest saves in this start is not kept\n");
        bank = make_bank(size);
    }
    if (!bank) return false;
    add_rtc_offset(bank, size);
    vphone_dt_set_prop(chosen, "nvram-bank-size", &size, 4);
    vphone_dt_set_prop(chosen, "nvram-bank-count", &count, 4);
    vphone_dt_set_prop(chosen, "nvram-current-bank", &current, 4);
    vphone_dt_set_prop(chosen, "nvram-proxy-data", bank, size);
    free(bank);
    return saved;
}
