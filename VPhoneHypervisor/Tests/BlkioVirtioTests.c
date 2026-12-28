#define _DARWIN_C_SOURCE
#include "../vphone_hv_embed.h"
#include "../vphone_hv_pci_internal.h"
#include "../vphone_hv_snap.h"
#include "BlkTestGuest.h"
#include "BlkioFakeServer.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static char g_dir[64];

static void check_basics(struct guest *g, bool remote) {
    CHECK(guest_io(g, BLK_T_GET_ID, 0, 20U, true) == BLK_S_OK && !strcmp((char *)data_of(g, 0), vphone_pci_int_blk_id(0U)), "id");
    for (uint32_t i = 0; i < 20U; i++) {
        uint32_t len = 512U << (i % 9U);
        fill(data_of(g, 0), len, i + 1U);
        CHECK(guest_io(g, BLK_T_OUT, i * 600U, len, false) == BLK_S_OK, "write %u", i);
        CHECK(g->used_len[0] == 1U, "write used_len %u", g->used_len[0]);
        if (i % 3U == 0U) CHECK(guest_io(g, BLK_T_APPLE_BARRIER, 0, 0, false) == BLK_S_OK, "barrier");
        memset(data_of(g, 0), 0, len);
        CHECK(guest_io(g, BLK_T_IN, i * 600U, len, true) == BLK_S_OK && filled(data_of(g, 0), len, i + 1U), "read %u", i);
        CHECK(g->used_len[0] == len + 1U, "read used_len %u", g->used_len[0]);
    }
    CHECK(guest_io(g, BLK_T_FLUSH, 0, 0, false) == BLK_S_OK, "flush");
    CHECK(guest_io(g, BLK_T_IN, DISK_SIZE / 512U, 512U, true) == BLK_S_IOERR, "read past the end");
    CHECK(guest_io(g, BLK_T_OUT, DISK_SIZE / 512U - 1U, 1024U, false) == BLK_S_IOERR, "write across the end");
    CHECK(guest_io(g, BLK_T_OUT, UINT64_MAX / 512U, 1024U, false) == BLK_S_IOERR, "sector overflow");
    CHECK(guest_io(g, 0x7777U, 0, 512U, true) == BLK_S_UNSUPP, "unknown type");
    struct { uint64_t sector; uint32_t n, flags; } segs[3] = { { 8U, 8U, 0 }, { 1ULL << 50, 8U, 0 }, { 4096U, 128U, 0 } };
    fill(data_of(g, 0), 4096U, 77U);
    CHECK(guest_io(g, BLK_T_OUT, 4224U, 4096U, false) == BLK_S_OK, "write behind the trim");
    memcpy(data_of(g, 0), segs, sizeof(segs));
    CHECK(guest_io(g, BLK_T_DISCARD, 0, sizeof(segs), false) == BLK_S_OK, "discard");
    CHECK(guest_io(g, BLK_T_IN, 4224U, 4096U, true) == BLK_S_OK && filled(data_of(g, 0), 4096U, 77U), "trim took too much");
    if (!remote) return;
    /* Extended headers, as sent to devices with Apple's vendor id */
    fill(data_of(g, 0), 8192U, 5U);
    CHECK(guest_io_ext(g, 0x101U, 9000U, 8192U, false, 32U) == BLK_S_OK, "extended write");
    memset(data_of(g, 0), 0, 8192U);
    CHECK(guest_io_ext(g, 0x100U, 9000U, 8192U, true, 32U) == BLK_S_OK && filled(data_of(g, 0), 8192U, 5U), "extended read");
    g->ram[OFF_HDRS + 0x11U] = 1U; /* Encrypted: the header survives guest_post */
    CHECK(guest_io_ext(g, 0x100U, 9000U, 8192U, true, 32U) == BLK_S_UNSUPP, "encrypted read");
    g->ram[OFF_HDRS + 0x11U] = 0U;
    CHECK(guest_io_ext(g, 0x101U, 9000U, 8192U, false, 8U) == BLK_S_IOERR, "short header");
}

/* Many requests at once, each on its own 256 KiB of the disk, with the server failing now and then. */
static void check_parallel(struct guest *g, fake_server_t *s) {
    uint32_t version[REQS] = { 0 }, want[REQS] = { 0 }, done = 0;
    bool reading[REQS] = { 0 };
    uint32_t before = atomic_load(&g->irqs);
    for (uint32_t n = 0; n < 4000U || done < n;) {
        uint32_t posted = 0;
        for (uint32_t r = 0; r < REQS && n < 4000U; r++) {
            if (g->busy[r] || arc4random() % 3U == 0U) continue;
            uint32_t len = 4096U << (arc4random() % 4U);
            reading[r] = version[r] && arc4random() % 2U;
            if (!reading[r]) {
                fill(data_of(g, r), 32768U, want[r] = ++version[r] * 100U + r);
                len = 32768U;
            } else {
                memset(data_of(g, r), 0xaa, len);
            }
            guest_post(g, r, reading[r] ? BLK_T_IN : BLK_T_OUT, r * (DISK_SIZE / REQS / 512U), len, reading[r], 16U, 1U + r % 2U);
            g->used_len[r] = len;
            n++;
            posted++;
        }
        if (posted) guest_kick(g);
        if (s && arc4random() % 100U == 0U) fake_server_kill(s, true, false);
        int r;
        while ((r = guest_reap(g, posted ? 0U : 10000U)) >= 0 || (r = guest_reap(g, 1U)) >= 0) {
            CHECK(g->ram[OFF_STAT + (uint32_t)r] == BLK_S_OK, "request %d failed", r);
            if (reading[r]) {
                CHECK(g->used_len[r] > 4096U && filled(data_of(g, (uint32_t)r), g->used_len[r] - 1U, want[r]),
                      "request %d read something else", r);
            }
            done++;
        }
    }
    CHECK(done >= 4000U, "%u completions", done);
    printf("    4000 requests, %u interrupts\n", atomic_load(&g->irqs) - before);
}

static void test_remote(void) {
    fake_store_t st;
    fake_store_init(&st, DISK_SIZE);
    char sock[100], cache[100];
    snprintf(sock, sizeof(sock), "%s/v.sock", g_dir);
    snprintf(cache, sizeof(cache), "%s/v.cache", g_dir);
    fake_server_t *s = fake_server_start(&st, sock, FAKE_FLAGS_ALL, 200U);
    for (int shared = 0; shared < 2; shared++) {
        for (int cached = 0; cached < 2; cached++) {
            vphone_blkio_options_t o = { .cache_path = cached ? cache : NULL, .cache_mb = 4U, .volume_epoch = "v",
                                         .no_memory_cache = !cached, .write_buffer_kb = 1024U };
            struct guest g;
            guest_open(&g, s->url, &o, shared);
            check_basics(&g, true);
            check_parallel(&g, s);
            fill(data_of(&g, 0), 4096U, 4242U);
            CHECK(guest_io(&g, BLK_T_OUT, 0, 4096U, false) == BLK_S_OK, "last write");
            guest_close(&g); /* Must write everything back */
            CHECK(vphone_hv_last_disk_error() == 0, "close reported %d", vphone_hv_last_disk_error());
            CHECK(filled(st.stable, 4096U, 4242U), "the last write did not survive detaching");
        }
    }
    CHECK(st.overlaps == 0U, "overlapping writes in flight");
    fake_server_stop(s);
    fake_store_free(&st);
}

static void test_reset(void) {
    fake_store_t st;
    fake_store_init(&st, DISK_SIZE);
    memset(st.vol, 0x11, DISK_SIZE);
    memset(st.stable, 0x11, DISK_SIZE);
    char sock[100];
    snprintf(sock, sizeof(sock), "%s/r.sock", g_dir);
    fake_server_t *s = fake_server_start(&st, sock, FAKE_FLAGS_ALL, 0U);
    vphone_blkio_options_t o = { .no_memory_cache = true, .write_buffer_kb = 64U };
    struct guest g;
    guest_open(&g, s->url, &o, 1);
    for (int round = 0; round < 10; round++) {
        atomic_store(&s->mode, FAKE_HANG);
        for (uint32_t r = 0; r < REQS; r++) {
            fill(data_of(&g, r), 65536U, 9U);
            guest_post(&g, r, r & 1U ? BLK_T_IN : BLK_T_OUT, r * 512U, 65536U, (r & 1U) != 0U, 16U, 2U);
        }
        guest_kick(&g);
        usleep(2000);
        guest_reset(&g);
        /* From here on the memory is the guest's: nothing of the old requests may show up in it. */
        memset(g.ram + OFF_DATA, 0x5a, REQS * (uint64_t)REQ_MAX);
        guest_init_queue(&g);
        atomic_store(&s->mode, FAKE_OK);
        fake_server_kill(s, false, false);
        guest_post(&g, 5U, BLK_T_IN, 20000U, 4096U, true, 16U, 1U);
        guest_kick(&g);
        CHECK(guest_reap(&g, 10000U) == 5 && g.ram[OFF_STAT + 5U] == BLK_S_OK && data_of(&g, 5U)[0] == 0x11U, "first request after reset");
        CHECK(guest_reap(&g, 30U) == -1, "a completion from before the reset reached the new queue");
        memset(data_of(&g, 5U), 0x5a, 4096U);
        for (uint64_t i = 0; i < REQS * (uint64_t)REQ_MAX; i++) {
            CHECK(g.ram[OFF_DATA + i] == 0x5aU, "guest memory overwritten after reset at %llu", i);
        }
    }
    guest_close(&g);
    CHECK(vphone_hv_last_disk_error() == 0, "close reported %d", vphone_hv_last_disk_error());
    fake_server_stop(s);
    fake_store_free(&st);
}

static void test_loss_is_reported(void) {
    fake_store_t st;
    fake_store_init(&st, DISK_SIZE);
    char sock[100];
    snprintf(sock, sizeof(sock), "%s/l.sock", g_dir);
    fake_server_t *s = fake_server_start(&st, sock, FAKE_FLAGS_ALL, 0U);
    vphone_blkio_options_t o = { .reconnect_timeout_s = 1U };
    struct guest g;
    guest_open(&g, s->url, &o, 0);
    fake_server_kill(s, false, true);
    CHECK(guest_io(&g, BLK_T_OUT, 0, 4096U, false) == BLK_S_OK, "buffered write");
    CHECK(guest_io(&g, BLK_T_FLUSH, 0, 0, false) == BLK_S_IOERR, "flush without a server");
    guest_close(&g);
    CHECK(vphone_hv_last_disk_error() != 0, "loss not reported");
    fake_server_stop(s);
    fake_store_free(&st);
    CHECK(vphone_pci_attach_blk_opts(vphone_pci_create(NULL, 0, 0, NULL, NULL), VPHONE_PCI_SLOT_BLK,
                                     "nbd+unix:///x?socket=/nonexistent", false, 0U,
                                     &(vphone_blkio_options_t){ .connect_timeout_s = 1U }) != 0, "attached to nothing");
}

static void test_local(void) {
    char img[100], trace[100];
    snprintf(img, sizeof(img), "%s/local.img", g_dir);
    snprintf(trace, sizeof(trace), "%s/local.trace", g_dir);
    int fd = open(img, O_RDWR | O_CREAT | O_TRUNC, 0600);
    CHECK(fd >= 0 && ftruncate(fd, (off_t)DISK_SIZE) == 0, "image");
    close(fd);
    for (int shared = 0; shared < 2; shared++) {
        struct guest g;
        guest_open(&g, img, NULL, shared);
        check_basics(&g, false);
        check_parallel(&g, NULL);
        guest_close(&g);
    }
    struct guest g;
    vphone_blkio_options_t o = { .trace_path = trace, .inject_read_us = 20000U };
    guest_open(&g, img, &o, 1);
    for (uint32_t r = 0; r < 8U; r++) guest_post(&g, r, BLK_T_IN, r * 512U, 4096U, true, 16U, 1U);
    guest_kick(&g);
    for (uint32_t r = 0; r < 8U; r++) CHECK(guest_reap(&g, 10000U) >= 0, "read");
    CHECK(guest_io(&g, BLK_T_OUT, 64U, 512U, false) == BLK_S_OK, "write");
    guest_close(&g);
    size_t n = 0;
    vphone_blktrace_rec_t *v = vphone_blktrace_load(trace, &n, NULL);
    CHECK(v && n == 9U && v[0].op == VPHONE_BLKIO_READ, "trace has %zu records", n);
    uint32_t worst = 0, best = UINT32_MAX;
    for (size_t i = 0; i < n; i++) {
        if (v[i].op != VPHONE_BLKIO_READ) continue;
        if (v[i].latency_ns > worst) worst = v[i].latency_ns;
        if (v[i].latency_ns < best) best = v[i].latency_ns;
    }
    CHECK(best >= 20000000U, "a read took only %u ns", best);
    CHECK(worst < 8U * 20000000U, "8 reads side by side took %u ns", worst);
    free(v);
    (void)unlink(img);
    (void)unlink(trace);
}

static void test_flush_under_load(void) {
    fake_store_t st;
    fake_store_init(&st, DISK_SIZE);
    char sock[100];
    snprintf(sock, sizeof(sock), "%s/flush.sock", g_dir);
    fake_server_t *s = fake_server_start(&st, sock, FAKE_FLAGS_ALL, 100U);
    vphone_blkio_options_t o = { .no_memory_cache = true, .write_buffer_kb = 1024U };
    struct guest g;
    guest_open(&g, s->url, &o, true);

    extern bool vphone_hv_g_external_disk_snapshot;
    bool prev_ext = vphone_hv_g_external_disk_snapshot;
    vphone_hv_g_external_disk_snapshot = true;

    /* 1. Freshly opened engine with no writes: flush is a fast no-op. */
    CHECK(vphone_pci_flush_blk(g.bus) == 0, "cold flush failed");
    CHECK(vphone_pci_get_blk_size(g.bus) == DISK_SIZE, "blkio export size mismatch");

    /* 2. Write-behind I/O followed by vphone_pci_flush_blk: drains and persists to server stable store. */
    fill(data_of(&g, 0), 4096U, 7777U);
    CHECK(guest_io(&g, BLK_T_OUT, 0, 4096U, false) == BLK_S_OK, "write-behind io");
    CHECK(vphone_pci_flush_blk(g.bus) == 0, "flush after writes failed");
    CHECK(filled(st.stable, 4096U, 7777U), "write did not reach server stable store after vphone_pci_flush_blk");

    /* 3. Default (external_disk_snapshot == false) rejects flush on blkio engine. */
    vphone_hv_g_external_disk_snapshot = false;
    CHECK(vphone_pci_flush_blk(g.bus) == -1, "default flush should fail on blkio engine");

    vphone_hv_g_external_disk_snapshot = prev_ext;
    guest_close(&g);
    fake_server_stop(s);
    fake_store_free(&st);
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    signal(SIGPIPE, SIG_IGN);
    snprintf(g_dir, sizeof(g_dir), "/tmp/blkiov.%d", (int)getpid());
    CHECK(mkdir(g_dir, 0700) == 0, "mkdir");
    char path[120];
    snprintf(path, sizeof(path), "%s/log", g_dir);
    if (!getenv("BLKIO_LOG")) (void)freopen(path, "w", stderr);
    static const struct { const char *name; void (*fn)(void); } k_tests[] = {
        { "virtio_local", test_local }, { "virtio_remote", test_remote }, { "virtio_reset", test_reset },
        { "virtio_loss_is_reported", test_loss_is_reported }, { "virtio_flush_under_load", test_flush_under_load },
    };
    for (size_t i = 0; i < sizeof(k_tests) / sizeof(k_tests[0]); i++) {
        k_tests[i].fn();
        printf("ok   %s\n", k_tests[i].name);
    }
    (void)unlink(path);
    snprintf(path, sizeof(path), "%s/v.cache", g_dir);
    (void)unlink(path);
    (void)rmdir(g_dir);
    return 0;
}
