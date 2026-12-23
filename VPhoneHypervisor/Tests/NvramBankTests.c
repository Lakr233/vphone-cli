/* The NVRAM that the kernel is given at boot, read the way XNU's IONVRAMCHRPHandler
 * reads it, and the two banks in nvram.bin that it comes from. */
#define _DARWIN_C_SOURCE
#include "../vphone_hv.h"
#include "../vphone_hv_periph.h"
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>

static int failures;
#define CHECK(x) do { if (!(x)) { printf("line %d: %s\n", __LINE__, #x); failures++; } } while (0)

#define BANK   0x4000U
#define REGION 0x9000U
#define RTC    "com.apple.System.rtc-offset"
#define MODE   "security-mode-change-enable"

/* ---------- A device tree with the util disk's regions ---------- */

static void put(uint8_t **p, const void *v, uint32_t n) { memcpy(*p, v, n); *p += n; }
static void put_word(uint8_t **p, uint32_t v) { put(p, &v, 4); }
static void put_property(uint8_t **p, const char *name, const void *v, uint32_t n) {
    char field[32] = {0};
    snprintf(field, sizeof(field), "%s", name);
    put(p, field, 32); put_word(p, n); put(p, v, n);
    while (n++ % 4U) *(*p)++ = 0;
}

static vphone_dt_node_t *device_tree(uint32_t region_id, uint32_t region_size) {
    const uint32_t regions[] = {1, 0, REGION, region_id, REGION, region_size, 3, REGION + region_size, 0x1000};
    uint8_t buf[1024], *p = buf;
    put_word(&p, 1); put_word(&p, 2); put_property(&p, "name", "device-tree", 12);
    put_word(&p, 1); put_word(&p, 0); put_property(&p, "name", "chosen", 7);
    put_word(&p, 2); put_word(&p, 0); put_property(&p, "name", "util", 5);
    put_property(&p, "regions", regions, sizeof(regions));
    return vphone_dt_parse(buf, (size_t)(p - buf));
}

/* ---------- XNU's side ---------- */

static uint32_t adler(const uint8_t *bank, uint32_t len) {
    uint32_t s1 = 1, s2 = 0;
    for (uint32_t i = 0x14; i < len; i++) { s1 = (s1 + bank[i]) % 65521U; s2 = (s2 + s1) % 65521U; }
    return s2 << 16 | s1;
}

static uint32_t word(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }

static uint8_t checksum(const uint8_t *h) {
    uint32_t sum = 0;
    for (int i = 0; i < 16; i++) if (i != 1) sum += h[i];
    while (sum > 0xffU) sum = (sum >> 8) + (sum & 0xffU);
    return (uint8_t)sum;
}

/* The value of a variable in one partition of a bank. The bank must be whole. */
static const char *variable(const uint8_t *bank, uint32_t len, const char *partition, const char *name) {
    CHECK(bank[0] == 0x5a && bank[1] == checksum(bank) && !memcmp(bank + 4, "nvram", 5));
    CHECK(word(bank + 0x10) == adler(bank, len));
    const char *value = NULL;
    uint32_t at = 0;
    while (at < len) {
        const uint8_t *h = bank + at;
        uint32_t n = 16U * (h[2] | (uint32_t)h[3] << 8);
        CHECK(h[0] == (at ? 0x71 : 0x5a) && h[1] == checksum(h) && n >= 16 && at + n <= len);
        if (n < 16 || at + n > len) return NULL;
        for (const char *e = (const char *)h + 16; !strncmp((const char *)h + 4, partition, 12) && *e; e += strlen(e) + 1) {
            CHECK((const uint8_t *)e + strlen(e) < h + n);
            size_t k = strlen(name);
            if (!strncmp(e, name, k) && e[k] == '=') { CHECK(!value); value = e + k + 1; }
        }
        at += n;
    }
    CHECK(at == len);
    return value;
}

static bool same(const char *a, const char *b) { return a && b && !strcmp(a, b); }

/* ---------- nvram.bin ---------- */

static char path[64];
static uint64_t base; /* of the util disk in the file */

static void partition(uint8_t *h, uint32_t size, const char *name, const char *const *entries) {
    memset(h, 0, size);
    h[0] = strcmp(name, "nvram") ? 0x71 : 0x5a; h[2] = (uint8_t)(size / 16U); h[3] = (uint8_t)(size / 16U >> 8);
    memcpy(h + 4, name, strlen(name));
    h[1] = checksum(h);
    for (uint8_t *p = h + 16; entries && *entries; entries++) { strcpy((char *)p, *entries); p += strlen(*entries) + 1; }
}

static void write_at(uint64_t offset, const void *data, size_t len) {
    int fd = open(path, O_RDWR);
    CHECK(fd >= 0 && pwrite(fd, data, len, (off_t)(base + offset)) == (ssize_t)len);
    close(fd);
}

static void read_at(uint64_t offset, void *data, size_t len) {
    int fd = open(path, O_RDONLY);
    CHECK(fd >= 0 && pread(fd, data, len, (off_t)(base + offset)) == (ssize_t)len);
    close(fd);
}

static void read_bank(uint32_t index, uint8_t *bank) { read_at(REGION + index * BANK, bank, BANK); }

static void save(uint32_t index, uint32_t generation, const char *const *system, const char *const *common) {
    uint8_t bank[BANK];
    memset(bank, 0, sizeof(bank));
    partition(bank, 0x20, "nvram", NULL);
    partition(bank + 0x20, 0x800, "system", system);
    partition(bank + 0x820, BANK - 0x820, "common", common);
    memcpy(bank + 0x14, &generation, 4);
    uint32_t sum = adler(bank, BANK);
    memcpy(bank + 0x10, &sum, 4);
    write_at(REGION + index * BANK, bank, BANK);
}

/* Cut a save short: the header is on the disk, the end of the bank is not. */
static void damage(uint32_t index) { write_at(REGION + index * BANK + BANK - 64, "half", 4); }

static void new_file(bool header) {
    base = header ? VZ_AUX_STORAGE_DATA_OFFSET : 0;
    snprintf(path, sizeof(path), "/tmp/vphone-nvram-XXXXXX");
    int fd = mkstemp(path);
    CHECK(fd >= 0 && ftruncate(fd, (off_t)(base + REGION + 2 * BANK + 0x1000)) == 0);
    uint64_t magic = VZ_AUX_STORAGE_MAGIC;
    if (header) CHECK(pwrite(fd, &magic, 8, 0) == 8);
    close(fd);
    uint8_t firmware[REGION];
    memset(firmware, 0xa5, sizeof(firmware));
    write_at(0, firmware, sizeof(firmware));
}

/* The bank that XNU takes for the newest once its driver is there: it reads no more
 * than the headers. */
static uint32_t newest_by_header(void) {
    uint32_t best = 0, generation = 0;
    for (uint32_t i = 0; i < 2; i++) {
        uint8_t h[0x20];
        read_at(REGION + i * BANK, h, sizeof(h));
        if (h[1] == checksum(h) && !memcmp(h + 4, "nvram", 5) && word(h + 0x14) >= generation) {
            best = i;
            generation = word(h + 0x14);
        }
    }
    return best;
}

/* ---------- One start ---------- */

typedef struct { bool saved; uint32_t size, count, current, mode; uint8_t bank[VPHONE_NVRAM_BANK_MAX]; } start_t;

static start_t *start_with(vphone_dt_node_t *root, const char *file) {
    static start_t s;
    memset(&s, 0, sizeof(s));
    CHECK(root);
    s.saved = vphone_nvram_prepare_boot(root, file);
    const vphone_dt_node_t *chosen = vphone_dt_find(root, "chosen");
    uint32_t len = 0;
    const uint8_t *p = vphone_dt_prop(chosen, "nvram-bank-size", &len);
    CHECK(p && len == 4); if (p) s.size = word(p);
    p = vphone_dt_prop(chosen, "nvram-bank-count", &len);
    CHECK(p && len == 4); if (p) s.count = word(p);
    p = vphone_dt_prop(chosen, "nvram-current-bank", &len);
    CHECK(p && len == 4); if (p) s.current = word(p);
    p = vphone_dt_prop(chosen, MODE, &len);
    if (p) { CHECK(len == 4); s.mode = word(p); }
    /* XNU panics when the length is not the bank's size. */
    p = vphone_dt_prop(chosen, "nvram-proxy-data", &len);
    CHECK(p && len == s.size && len <= sizeof(s.bank));
    if (p && len <= sizeof(s.bank)) memcpy(s.bank, p, len);
    vphone_dt_free(root);
    return &s;
}

static start_t *start(void) { return start_with(device_tree(2, 2 * BANK), path); }

static const char *common(const start_t *s, const char *name) { return variable(s->bank, s->size, "common", name); }

#define LIST(...) ((const char *const[]){__VA_ARGS__, NULL})

static void test_not_saved(void) {
    new_file(false);
    vphone_dt_node_t *trees[] = {device_tree(2, 2 * BANK), device_tree(2, 2 * BANK), device_tree(9, 2 * BANK),
                                 device_tree(2, 4 * VPHONE_NVRAM_BANK_MAX), device_tree(2, 8 * BANK)};
    const char *files[] = {NULL, "/nonexistent/nvram.bin", path, path, path};
    for (int i = 0; i < 5; i++) {
        start_t *s = start_with(trees[i], files[i]);
        CHECK(!s->saved && s->size == 0x2000 && s->count == 1 && s->current == 0 && !s->mode);
        CHECK(common(s, RTC) && strtoull(common(s, RTC), NULL, 16) != 0);
        /* A name without a GUID is looked for in the common partition. */
        CHECK(!variable(s->bank, s->size, "system", RTC));
    }
    unlink(path);
}

static void test_empty(bool header) {
    new_file(header);
    start_t *s = start();
    CHECK(s->saved && s->size == BANK && s->count == 2);
    CHECK(same(common(s, RTC), "0x1"));
    uint8_t bank[BANK], zero[BANK] = {0};
    for (uint32_t i = 0; i < 2; i++) { read_bank(i, bank); CHECK(!memcmp(bank, zero, BANK)); }
    unlink(path);
}

static void test_newest(bool header) {
    new_file(header);
    save(0, 7, LIST("a=1"), LIST("b=new", RTC "=0xfffffffffffffff0"));
    save(1, 6, LIST("a=0"), LIST("b=old"));
    uint8_t before[BANK], after[BANK];
    read_bank(0, before);
    start_t *s = start();
    CHECK(s->saved && s->current == 0 && !s->mode && !memcmp(s->bank, before, BANK));
    CHECK(same(common(s, RTC), "0xfffffffffffffff0"));
    read_bank(0, after);
    CHECK(!memcmp(before, after, BANK));

    save(1, 9, LIST("a=0"), LIST("b=newer"));
    s = start();
    CHECK(s->current == 1 && same(common(s, "b"), "newer") && word(s->bank + 0x14) == 9);
    CHECK(same(common(s, RTC), "0x1"));
    CHECK(same(variable(s->bank, s->size, "system", "a"), "0"));

    save(0, 9, NULL, LIST("b=tie"));
    CHECK(start()->current == newest_by_header());
    unlink(path);
}

static void test_damaged(void) {
    for (uint32_t bad = 0; bad < 2; bad++) {
        new_file(true);
        save(bad, 12, NULL, LIST("b=half"));
        save(!bad, 11, NULL, LIST("b=whole"));
        damage(bad);
        CHECK(newest_by_header() == bad);
        start_t *s = start();
        CHECK(s->saved && s->current == !bad && same(common(s, "b"), "whole"));
        CHECK(newest_by_header() == !bad);
        unlink(path);
    }
    new_file(true);
    save(0, 12, NULL, LIST("b=half"));
    save(1, 11, NULL, LIST("b=half"));
    damage(0); damage(1);
    start_t *s = start();
    CHECK(s->saved && s->count == 2 && s->size == BANK && !common(s, "b") && same(common(s, RTC), "0x1"));
    unlink(path);
}

static void test_mode_change(void) {
    const char *const *places[2][2] = {
        {NULL, LIST("b=1", MODE "=2", "c=3", RTC "=0x5")},
        {LIST(MODE "=2", "a=0"), LIST("b=1", "c=3", RTC "=0x5")},
    };
    for (int place = 0; place < 2; place++) for (uint32_t cur = 0; cur < 2; cur++) {
        new_file(true);
        save(!cur, 20, NULL, LIST("b=old"));
        save(cur, 21, places[place][0], places[place][1]);
        start_t *s = start();
        CHECK(s->saved && s->mode == 2 && s->current == !cur && word(s->bank + 0x14) == 22);
        CHECK(!common(s, MODE) && !variable(s->bank, s->size, "system", MODE));
        CHECK(same(common(s, "b"), "1") && same(common(s, "c"), "3") && same(common(s, RTC), "0x5"));
        CHECK(place == 0 || same(variable(s->bank, s->size, "system", "a"), "0"));
        /* It is on the disk before the guest starts, and the bank before it is still there. */
        uint8_t bank[BANK];
        read_bank(!cur, bank);
        CHECK(!memcmp(bank, s->bank, BANK) && newest_by_header() == !cur);
        read_bank(cur, bank);
        CHECK(word(bank + 0x14) == 21 && word(bank + 0x10) == adler(bank, BANK));
        /* One request, one start. */
        s = start();
        CHECK(!s->mode && s->current == !cur && same(common(s, "b"), "1"));

        /* The Mac lost power while the request was taken off: it is taken again. */
        damage(!cur);
        s = start();
        CHECK(s->mode == 2 && s->current == !cur && !common(s, MODE));
        CHECK(!start()->mode);
        unlink(path);
    }
}

/* A request that cannot be taken off the disk would come back at every start. */
static void test_mode_change_not_saved(void) {
    new_file(false);
    save(0, 3, NULL, LIST(MODE "=2", "b=1"));
    struct rlimit old, none = {.rlim_cur = 1};
    CHECK(getrlimit(RLIMIT_FSIZE, &old) == 0);
    none.rlim_max = old.rlim_max;
    signal(SIGXFSZ, SIG_IGN);
    vphone_dt_node_t *tree = device_tree(2, 2 * BANK);
    CHECK(setrlimit(RLIMIT_FSIZE, &none) == 0);
    start_t *s = start_with(tree, path);
    CHECK(setrlimit(RLIMIT_FSIZE, &old) == 0);
    CHECK(s->saved && !s->mode && s->current == 0 && same(common(s, MODE), "2") && same(common(s, "b"), "1"));
    s = start();
    CHECK(s->mode == 2 && s->current == 1);
    unlink(path);
}

static void test_full(void) {
    char *entry = malloc(BANK);
    if (!entry) return;
    uint32_t len = BANK - 0x820 - 16; /* the last byte ends the list */
    memset(entry, 'x', len);
    entry[1] = '=';
    entry[len - 2] = 0;
    new_file(true);
    save(0, 3, NULL, LIST(entry));
    start_t *s = start();
    CHECK(s->saved && same(common(s, "x"), entry + 2) && !common(s, RTC));
    unlink(path);
    free(entry);
}

/* The banks that a restore leaves are 512 KiB long and have no system partition. */
static void test_restored(void) {
    static uint8_t bank[VPHONE_NVRAM_BANK_MAX], after[VPHONE_NVRAM_BANK_MAX];
    const uint32_t size = VPHONE_NVRAM_BANK_MAX;
    new_file(false);
    CHECK(truncate(path, REGION + 2 * (off_t)size) == 0);
    for (uint32_t i = 0; i < 2; i++) {
        uint32_t generation = 14 - i;
        memset(bank, 0, size);
        partition(bank, 0x20, "nvram", NULL);
        partition(bank + 0x20, size - 0x20, "common",
                  i ? LIST("auto-boot=true", "boot-args=", "restore-outcome=initial_engine_success", "bootdelay=0")
                    : LIST("auto-boot=true", "boot-args=", "bootdelay=0", MODE "=2"));
        memcpy(bank + 0x14, &generation, 4);
        uint32_t sum = adler(bank, size);
        memcpy(bank + 0x10, &sum, 4);
        write_at(REGION + i * size, bank, size);
    }
    start_t *s = start_with(device_tree(2, 2 * size), path);
    CHECK(s->saved && s->size == size && s->count == 2 && s->current == 1 && s->mode == 2);
    CHECK(word(s->bank + 0x14) == 15 && !common(s, MODE) && same(common(s, "bootdelay"), "0"));
    CHECK(same(common(s, "boot-args"), "") && same(common(s, "auto-boot"), "true") && same(common(s, RTC), "0x1"));
    read_at(REGION + size, after, size);
    CHECK(word(after + 0x14) == 15 && !variable(after, size, "common", MODE) && !variable(after, size, "common", RTC));
    unlink(path);
}

int main(void) {
    test_not_saved();
    test_empty(false);
    test_empty(true);
    test_newest(false);
    test_newest(true);
    test_damaged();
    test_mode_change();
    test_mode_change_not_saved();
    test_full();
    test_restored();
    printf("nvram bank: %d failures\n", failures);
    return failures != 0;
}
