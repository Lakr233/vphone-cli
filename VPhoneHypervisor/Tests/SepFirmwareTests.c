/* The SEP firmware that the kernel finds in memory: the device tree and the reserved range, read the way
 * AppleSEPManager and seputil read them. */
#define _DARWIN_C_SOURCE
#include "../vphone_hv.h"
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int failures;
#define CHECK(x) do { if (!(x)) { printf("line %d: %s\n", __LINE__, #x); failures++; } } while (0)

#define PAGE      0x4000U
#define STAGE_LEN (4U * PAGE)
#define STAGE_PA  0x8abcc000ULL
#define FILL      0xa5

static char path[] = "/tmp/vphone-sepfw.XXXXXX";
static uint8_t stage[STAGE_LEN + PAGE];

/* ---------- The device tree before the firmware is placed ---------- */

static void put(uint8_t **p, const void *v, uint32_t n) { memcpy(*p, v, n); *p += n; }
static void put_node(uint8_t **p, const char *name, uint32_t properties, uint32_t children) {
    char field[32] = "name";
    uint32_t n = (uint32_t)strlen(name) + 1U;
    properties++;
    put(p, &properties, 4); put(p, &children, 4); put(p, field, 32); put(p, &n, 4); put(p, name, n);
    while (n++ % 4U) *(*p)++ = 0;
}
static void put_range(uint8_t **p, const char *name, uint64_t start, uint64_t length) {
    char field[32] = {0};
    uint32_t n = 16;
    snprintf(field, sizeof(field), "%s", name);
    put(p, field, 32); put(p, &n, 4); put(p, &start, 8); put(p, &length, 8);
}

static vphone_dt_node_t *device_tree(bool with_sep) {
    uint8_t buf[1024], *p = buf;
    put_node(&p, "device-tree", 0, 2);
    put_node(&p, "chosen", 0, 1);
    put_node(&p, "memory-map", 2, 0);
    put_range(&p, "BootArgs", STAGE_PA - PAGE, PAGE);
    put_range(&p, "SEPFW", STAGE_PA, STAGE_LEN);
    put_node(&p, "arm-io", 0, with_sep ? 1 : 0);
    if (with_sep) put_node(&p, "sep", 0, 0);
    return vphone_dt_parse(buf, (size_t)(p - buf));
}

/* ---------- The guest's side ---------- */

/* What the kernel gets: the tree written out and read again. */
static vphone_dt_node_t *as_the_kernel_sees(vphone_dt_node_t *root) {
    uint8_t buf[2048];
    size_t len = vphone_dt_serialize(root, NULL);
    CHECK(len <= sizeof(buf));
    vphone_dt_serialize(root, buf);
    vphone_dt_free(root);
    return vphone_dt_parse(buf, len);
}

static bool range(const vphone_dt_node_t *map, const char *name, uint64_t start, uint64_t length) {
    uint32_t len = 0;
    uint64_t v[2];
    const uint8_t *p = vphone_dt_prop(map, name, &len);
    if (!p || len != sizeof(v)) return false;
    memcpy(v, p, sizeof(v));
    return v[0] == start && v[1] == length;
}

/* seputil wants 4 bytes that are not 0. The kernel only asks whether the property is there, so without
 * firmware in memory it must not be. */
static bool loaded(const vphone_dt_node_t *sep) {
    uint32_t len = 0, v = 0;
    const uint8_t *p = vphone_dt_prop(sep, "sepfw-loaded", &len);
    if (!p) return false;
    CHECK(len == 4);
    memcpy(&v, p, sizeof(v));
    CHECK(v == 1);
    return true;
}

/* ---------- Images ---------- */

/* A file of `len` bytes: { magic, bytes }, with the length in the header `off` by that many bytes. */
static uint8_t *image(size_t len, const char *magic, int off) {
    uint8_t *b = malloc(len);
    size_t body = len - 5U + (size_t)off;
    const uint8_t head[] = {0x30, 0x83, (uint8_t)(body >> 16), (uint8_t)(body >> 8), (uint8_t)body, 0x16, 4};
    for (size_t i = 0; i < len; i++) b[i] = (uint8_t)(i * 7U + i / 251U + 1U);
    memcpy(b, head, sizeof(head));
    memcpy(b + sizeof(head), magic, 4);
    return b;
}

static void write_file(const uint8_t *bytes, size_t len) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    CHECK(fd >= 0 && write(fd, bytes, len) == (ssize_t)len);
    close(fd);
}

static bool untouched(size_t from, size_t to) {
    for (size_t i = from; i < to; i++) if (stage[i] != FILL) return false;
    return true;
}

/* ---------- Cases ---------- */

static void placed(size_t len) {
    uint8_t *img = image(len, "IMG4", 0);
    write_file(img, len);
    memset(stage, FILL, sizeof(stage));
    vphone_dt_node_t *root = device_tree(true);
    CHECK(vphone_sep_preload_firmware(root, path, stage, STAGE_PA, STAGE_LEN));
    root = as_the_kernel_sees(root);
    size_t end = (len + PAGE - 1U) / PAGE * PAGE;
    vphone_dt_node_t *map = vphone_dt_find(root, "memory-map");
    CHECK(range(map, "SEPFW", STAGE_PA, end));
    CHECK(range(map, "BootArgs", STAGE_PA - PAGE, PAGE));
    CHECK(loaded(vphone_dt_find(root, "sep")));
    CHECK(!memcmp(stage, img, len));
    for (size_t i = len; i < end; i++) if (stage[i]) { CHECK(!"the rest of the last page is zero"); break; }
    CHECK(untouched(end, sizeof(stage)));
    vphone_dt_free(root);
    free(img);
}

/* The guest has to find what it finds without this: the whole range, nothing in it, no property. */
static void refused(const char *file, bool with_sep) {
    memset(stage, FILL, sizeof(stage));
    vphone_dt_node_t *root = device_tree(with_sep);
    CHECK(!vphone_sep_preload_firmware(root, file, stage, STAGE_PA, STAGE_LEN));
    root = as_the_kernel_sees(root);
    CHECK(range(vphone_dt_find(root, "memory-map"), "SEPFW", STAGE_PA, STAGE_LEN));
    CHECK(!loaded(vphone_dt_find(root, "sep")));
    CHECK(untouched(0, sizeof(stage)));
    vphone_dt_free(root);
}

static void refused_image(size_t len, const char *magic, int off) {
    uint8_t *img = image(len, magic, off);
    write_file(img, len);
    refused(path, true);
    free(img);
}

int main(void) {
    int fd = mkstemp(path);
    CHECK(fd >= 0);
    close(fd);

    placed(PAGE / 2U);
    placed(3U * PAGE - 1U);
    placed(3U * PAGE);
    placed(2U * PAGE + 1U);
    placed(STAGE_LEN);

    refused_image(STAGE_LEN + 1U, "IMG4", 0);
    refused_image(PAGE, "IM4P", 0);  /* no manifest: the SEP would refuse it */
    refused_image(PAGE, "IMG4", 1);  /* cut short */
    write_file((const uint8_t *)"\x30", 1);
    refused(path, true);
    write_file((const uint8_t *)"", 0);
    refused(path, true);
    uint8_t *img = image(PAGE, "IMG4", 0);
    write_file(img, PAGE);
    free(img);
    refused(path, false);            /* a device tree without a SEP */
    unlink(path);
    refused(path, true);

    if (failures) { printf("sep firmware: %d checks failed\n", failures); return 1; }
    puts("sep firmware: all checks passed");
    return 0;
}
