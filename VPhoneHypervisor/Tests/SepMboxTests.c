#define _DARWIN_C_SOURCE
#include "../vphone_hv_sep_internal.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>

static void test_sep_mbox_raw_status_live_fifo_bits(void) {
    sep_shm_t shm;
    memset(&shm, 0, sizeof(shm));
    atomic_flag_clear(&shm.lock);

    /* Initially both queues are empty: bit 4 (RX non-empty) = 0, bit 5 (TX empty) = 1. */
    assert(vphone_sep_int_shm_reg_r(&shm, 0, 0x14) == (1u << 5));
    assert(vphone_sep_int_shm_reg_r(&shm, 1, 0x14) == (1u << 5));

    /* Enabling ctrl sets bit 31 while preserving live bits 4 and 5. */
    vphone_sep_int_shm_reg_w(&shm, 1, 0x10, 1u);
    assert(vphone_sep_int_shm_reg_r(&shm, 1, 0x14) == ((1u << 31) | (1u << 5)));

    /* Writing raw_status back (W1C) as SEPOS SEPControl does at startup must NOT clear
     * live TX-empty bit 5 while the peer inbox (mbox[0]) is still empty. */
    uint32_t st = vphone_sep_int_shm_reg_r(&shm, 1, 0x14);
    vphone_sep_int_shm_reg_w(&shm, 1, 0x14, st);
    assert(vphone_sep_int_shm_reg_r(&shm, 1, 0x14) == ((1u << 31) | (1u << 5)));

    /* SEP pushes a message to AP inbox (mbox[0]): SEP's TX-empty bit 5 clears and AP's
     * RX-non-empty bit 4 sets. */
    vphone_sep_int_shm_mbox_push(&shm, 0, 0x1122334455667788ULL, 0ULL);
    assert(vphone_sep_int_shm_reg_r(&shm, 1, 0x14) == (1u << 31));
    assert(vphone_sep_int_shm_reg_r(&shm, 0, 0x14) == ((1u << 4) | (1u << 5)));

    /* W1C on AP raw_status while mbox[0] still holds a message must preserve live bit 4. */
    vphone_sep_int_shm_reg_w(&shm, 0, 0x14, (1u << 4) | (1u << 5));
    assert(vphone_sep_int_shm_reg_r(&shm, 0, 0x14) == ((1u << 4) | (1u << 5)));

    /* AP pops the message: mbox[0] is empty again -> AP bit 4 clears, SEP bit 5 restores. */
    uint64_t lo = 0ULL, hi = 0ULL;
    assert(vphone_sep_int_shm_mbox_pop(&shm, 0, &lo, &hi));
    assert(lo == 0x1122334455667788ULL && hi == 0ULL);
    assert(vphone_sep_int_shm_reg_r(&shm, 0, 0x14) == (1u << 5));
    assert(vphone_sep_int_shm_reg_r(&shm, 1, 0x14) == ((1u << 31) | (1u << 5)));

    /* AP pushes to SEP inbox (mbox[1]): AP bit 5 clears, SEP bit 4 and bit 5 both set. */
    vphone_sep_int_shm_mbox_push(&shm, 1, 0xaabbccddeeff0011ULL, 0ULL);
    assert(vphone_sep_int_shm_reg_r(&shm, 0, 0x14) == 0u);
    assert(vphone_sep_int_shm_reg_r(&shm, 1, 0x14) == ((1u << 31) | (1u << 4) | (1u << 5)));

    /* W1C on SEP raw_status while mbox[1] has a message and mbox[0] is empty keeps both bits. */
    vphone_sep_int_shm_reg_w(&shm, 1, 0x14, (1u << 4) | (1u << 5));
    assert(vphone_sep_int_shm_reg_r(&shm, 1, 0x14) == ((1u << 31) | (1u << 4) | (1u << 5)));

    assert(vphone_sep_int_shm_mbox_pop(&shm, 1, &lo, &hi));
    assert(lo == 0xaabbccddeeff0011ULL && hi == 0ULL);
    assert(vphone_sep_int_shm_reg_r(&shm, 0, 0x14) == (1u << 5));
    assert(vphone_sep_int_shm_reg_r(&shm, 1, 0x14) == ((1u << 31) | (1u << 5)));
}

int main(void) {
    test_sep_mbox_raw_status_live_fifo_bits();
    printf("SepMboxTests: all tests passed\n");
    return 0;
}
