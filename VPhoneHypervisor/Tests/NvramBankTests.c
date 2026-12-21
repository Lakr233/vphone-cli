/* The NVRAM bank that the kernel is given at boot: its partitions, its checksum
 * and the one variable in it, read the way XNU's IONVRAMCHRPHandler reads them. */
#include "../vphone_hv.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures;
#define CHECK(x) do { if (!(x)) { printf("line %d: %s\n", __LINE__, #x); failures++; } } while (0)

static const uint8_t *property(const uint8_t *node, const char *name, uint32_t *len) {
    uint32_t count;
    memcpy(&count, node, 4);
    const uint8_t *p = node + 8;
    for (uint32_t i = 0; i < count; i++) {
        memcpy(len, p + 32, 4);
        if (strncmp((const char *)p, name, 32) == 0) return p + 36;
        p += 36 + ((*len + 3U) & ~3U);
    }
    return NULL;
}

static uint32_t partition(const uint8_t *bank, uint32_t at, const char *name) {
    uint32_t sum = 0;
    for (int i = 0; i < 16; i++) if (i != 1) sum += bank[at + i];
    while (sum > 0xffU) sum = (sum >> 8) + (sum & 0xffU);
    CHECK(bank[at] == 0x5a && bank[at + 1] == sum);
    CHECK(strncmp((const char *)bank + at + 4, name, 12) == 0);
    return at + 16U * (bank[at + 2] | (uint32_t)bank[at + 3] << 8);
}

int main(void) {
    static const uint8_t empty[8] = {0};
    static const char variable[] = "com.apple.System.rtc-offset=";
    vphone_dt_node_t *chosen = vphone_dt_parse(empty, sizeof(empty));
    if (!chosen) return 1;
    vphone_dt_populate_nvram(chosen);
    size_t size = vphone_dt_serialize(chosen, NULL);
    uint8_t *node = calloc(1, size);
    if (!node) return 1;
    vphone_dt_serialize(chosen, node);

    uint32_t len = 0, bank_len = 0;
    const uint8_t *bank_size = property(node, "nvram-bank-size", &len);
    const uint8_t *bank = property(node, "nvram-proxy-data", &bank_len);
    CHECK(bank_size && len == 4 && bank && memcmp(bank_size, &bank_len, 4) == 0);
    if (!bank) return 1;

    uint32_t s1 = 1, s2 = 0, adler;
    for (uint32_t i = 0x14; i < bank_len; i++) { s1 = (s1 + bank[i]) % 65521U; s2 = (s2 + s1) % 65521U; }
    memcpy(&adler, bank + 0x10, 4);
    CHECK(adler == (s2 << 16 | s1));

    uint32_t system = partition(bank, 0, "nvram");
    uint32_t common = partition(bank, system, "system");
    CHECK(partition(bank, common, "common") == bank_len);
    /* A name without a GUID is looked for in the common partition. */
    CHECK(bank[system + 16] == 0);
    const char *entry = (const char *)bank + common + 16;
    CHECK(strncmp(entry, variable, sizeof(variable) - 1) == 0);
    CHECK(strtoull(entry + sizeof(variable) - 1, NULL, 16) != 0);
    CHECK(entry[strlen(entry) + 1] == 0);

    free(node);
    vphone_dt_free(chosen);
    printf("nvram bank: %d failures\n", failures);
    return failures != 0;
}
