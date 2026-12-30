/* Links libvphone_hv.a with -Wl,-dead_strip using only the production install entry points
 * (no direct references to the test-only interior label symbols), verifying Mach-O subsection
 * splitting does not strip interior blocks out of _vphone_hv_cssc_code or _vphone_hv_read_guard_code. */
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../vphone_hv_cssc.h"

static void put32(uint8_t *buf, size_t off, uint32_t w) { memcpy(buf + off, &w, 4); }
static uint32_t get32(const uint8_t *buf, size_t off) { uint32_t w; memcpy(&w, buf + off, 4); return w; }
static uint32_t enc_b(size_t from_word, size_t to_word) {
    return 0x14000000U | ((uint32_t)(to_word - from_word) & 0x03ffffffU);
}

int main(void) {
    enum { SIZE = 0x20000, TABLE = 0x2000, HANDLER = 0x3000, ERET = 0x6000, AT = 0x10000, READ = 0x10100, RESUME = 0x10140 };
    const size_t nopac_bytes = vphone_hv_cssc_nopac_bytes();
    const size_t guard_bytes = vphone_hv_read_guard_bytes();
    /* Full CSSC + nopac tail is > 500 bytes (153 words); dead-stripping _vphone_hv_cssc_read shrinks it to 132 bytes. */
    assert(nopac_bytes >= 600U && (nopac_bytes & 3U) == 0U);
    assert(guard_bytes == 44U);

    uint8_t *text = calloc(1, SIZE);
    assert(text != NULL);
    memset(text, 0x55, SIZE / 2U); /* leave upper half zeroed as a cave */
    for (size_t s = 0; s < 16; s++) {
        for (size_t i = 1; i < 32; i++) put32(text, TABLE + (s * 32U + i) * 4U, 0xd503201fU);
    }
    put32(text, TABLE + 0U * 0x80U, enc_b((TABLE + 0U * 0x80U) / 4U, (HANDLER + 0x00U) / 4U));
    put32(text, HANDLER + 0x00U, 0xa9bf07e0U);
    put32(text, TABLE + 4U * 0x80U, enc_b((TABLE + 4U * 0x80U) / 4U, (HANDLER + 0x40U) / 4U));
    put32(text, HANDLER + 0x40U, 0xd5384032U);
    for (size_t s = 8; s < 12; s++) {
        size_t h = HANDLER + (s - 6U) * 0x40U;
        put32(text, TABLE + s * 0x80U, enc_b((TABLE + s * 0x80U) / 4U, h / 4U));
        put32(text, h, 0xa9bf07e0U);
    }

    assert(vphone_hv_cssc_install(text, SIZE, ERET));
    /* Walk vector 8's installed cave branch and confirm _vphone_hv_cssc_read (ldtr w1, [x0] = 0xb8400801) is intact. */
    uint32_t v8 = get32(text, TABLE + 8U * 0x80U);
    assert((v8 >> 26) == 5U);
    size_t cave = (size_t)((int64_t)(TABLE + 8U * 0x80U) + (int64_t)((int32_t)(v8 << 6) >> 6) * 4);
    assert(get32(text, cave + 0x28U) == 0xb8400801U);

    assert(vphone_hv_read_guard_install(text, SIZE, AT, READ, RESUME));
    assert(get32(text, AT + guard_bytes - 4U) == 0xd69f03e0U);

    uint8_t *nopac = calloc(1, 0x800U + nopac_bytes);
    assert(nopac != NULL);
    vphone_hv_cssc_put_nopac(nopac);
    assert(vphone_hv_cssc_has_nopac(nopac));
    assert(get32(nopac, 0x800U + 0x28U) == 0xb8400801U);

    free(nopac);
    free(text);
    puts("ok: -Wl,-dead_strip preserves full CSSC and read-guard atoms");
    return 0;
}
