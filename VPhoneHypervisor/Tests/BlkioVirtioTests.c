#define _DARWIN_C_SOURCE
#include "../vphone_hv_embed.h"
#include "../vphone_hv_pci_internal.h"
#include "../vphone_hv_snap.h"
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

/* A guest driver in miniature: it programs the PCI device through MMIO and owns one virtqueue in
 * fake guest RAM. No hypervisor is involved. */

#define CHECK(cond, ...) do { \
    if (!(cond)) { \
        printf("FAIL %s:%d: %s\n    ", __FILE__, __LINE__, #cond); \
        printf(__VA_ARGS__); \
        printf("\n"); \
        _exit(1); \
    } \
} while (0)

#define RAM_BASE  0x800000000ULL
#define RAM_SIZE  (64ULL << 20)
#define DISK_SIZE (16ULL << 20)
#define QSZ       256U
#define OFF_DESC  0x0000ULL
#define OFF_AVAIL 0x4000ULL
#define OFF_USED  0x8000ULL
#define OFF_HDRS  0x10000ULL  /* 64 bytes per request */
#define OFF_STAT  0x20000ULL
#define OFF_DATA  0x100000ULL
#define REQ_MAX   (256U * 1024U)
#define REQS      64U

static char g_dir[64];

struct guest {
    vphone_pci_bus_t *bus;
    uint8_t          *ram;
    int               fd;
    uint64_t          bar0, bar1;
    uint16_t          avail, used;
    _Atomic uint32_t  irqs;
    uint32_t          used_len[REQS];
    bool              busy[REQS];
};

static void on_msi(uint64_t addr, uint32_t data, uint32_t spi, void *ctx) {
    (void)addr; (void)data; (void)spi;
    atomic_fetch_add(&((struct guest *)ctx)->irqs, 1U);
}

static void wr(struct guest *g, uint64_t ipa, uint32_t sz, uint64_t v) { vphone_pci_mmio_write(g->bus, ipa, sz, v); }

static void guest_probe(struct guest *g) {
    uint64_t cfg = VPHONE_PCIE_ECAM_BASE + ((uint64_t)VPHONE_PCI_SLOT_BLK << 15);
    g->bar0 = vphone_pci_mmio_read(g->bus, cfg + 0x10U, 4U);
    g->bar1 = vphone_pci_mmio_read(g->bus, cfg + 0x14U, 4U);
    wr(g, cfg + 4U, 2U, PCI_CMD_MEMORY | PCI_CMD_BUS_MASTER);
    wr(g, cfg + 0x42U, 2U, PCI_MSIX_ENABLE);
    for (uint32_t i = 0; i < 2U; i++) {
        wr(g, g->bar1 + i * 16U, 4U, 0x1000U);
        wr(g, g->bar1 + i * 16U + 12U, 4U, 0U);
    }
}

static void guest_reset(struct guest *g) { wr(g, g->bar0 + 0x14U, 1U, 0U); }

static void guest_init_queue(struct guest *g) {
    memset(g->ram, 0, OFF_DATA);
    g->avail = g->used = 0;
    memset(g->busy, 0, sizeof(g->busy));
    wr(g, g->bar0 + 0x14U, 1U, 1U | 2U | 8U);
    wr(g, g->bar0 + 0x16U, 2U, 0U);
    wr(g, g->bar0 + 0x18U, 2U, QSZ);
    wr(g, g->bar0 + 0x1aU, 2U, 1U);
    wr(g, g->bar0 + 0x20U, 8U, RAM_BASE + OFF_DESC);
    wr(g, g->bar0 + 0x28U, 8U, RAM_BASE + OFF_AVAIL);
    wr(g, g->bar0 + 0x30U, 8U, RAM_BASE + OFF_USED);
    wr(g, g->bar0 + 0x1cU, 2U, 1U);
    wr(g, g->bar0 + 0x14U, 1U, 1U | 2U | 4U | 8U);
}

/* shared_ram: 0 private memory, 1 a second mapping of it given to the bus. */
static void guest_open(struct guest *g, const char *path, const vphone_blkio_options_t *o, int shared_ram) {
    memset(g, 0, sizeof(*g));
    g->fd = -1;
    if (shared_ram) {
        char name[32];
        snprintf(name, sizeof(name), "/blkiot%d", (int)getpid());
        g->fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
        CHECK(g->fd >= 0 && shm_unlink(name) == 0 && ftruncate(g->fd, (off_t)RAM_SIZE) == 0, "shm: %s", strerror(errno));
    }
    g->ram = mmap(NULL, RAM_SIZE, PROT_READ | PROT_WRITE, shared_ram ? MAP_SHARED : MAP_PRIVATE | MAP_ANON, g->fd, 0);
    CHECK(g->ram != MAP_FAILED, "mmap");
    g->bus = vphone_pci_create(g->ram, RAM_BASE, RAM_SIZE, on_msi, g);
    if (shared_ram) {
        void *second = mmap(NULL, RAM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, g->fd, 0);
        CHECK(second != MAP_FAILED, "second mapping");
        CHECK(vphone_pci_set_ram_shared(g->bus, second), "the bus did not take the second mapping");
    }
    CHECK(vphone_pci_attach_blk_opts(g->bus, VPHONE_PCI_SLOT_BLK, path, false, 0U, o) == 0, "attach %s", path);
    if (shared_ram) {
        void *late = mmap(NULL, RAM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, g->fd, 0);
        CHECK(late != MAP_FAILED && !vphone_pci_set_ram_shared(g->bus, late), "a mapping given after the disk is attached was taken");
    }
    guest_probe(g);
    guest_init_queue(g);
    CHECK(vphone_pci_mmio_read(g->bus, g->bar0 + 0xc000U, 8U) == DISK_SIZE / 512U, "capacity");
}

static void guest_close(struct guest *g) {
    vphone_pci_destroy(g->bus);
    munmap(g->ram, RAM_SIZE);
    if (g->fd >= 0) close(g->fd);
}

static uint8_t *data_of(struct guest *g, uint32_t r) { return g->ram + OFF_DATA + (uint64_t)r * REQ_MAX; }

/* Queues a request whose data lives in data_of(r), in one or two descriptors. */
static void guest_post(struct guest *g, uint32_t r, uint32_t type, uint64_t sector, uint32_t len, bool dev_writes,
                       uint32_t hdr_len, uint32_t nseg) {
    struct vring_desc *d = (struct vring_desc *)(g->ram + OFF_DESC);
    struct vring_avail *a = (struct vring_avail *)(g->ram + OFF_AVAIL);
    uint32_t first = r * 4U, k = first; /* Four descriptors each: header, two data parts, status */
    CHECK(!g->busy[r], "request %u is busy", r);
    struct virtio_blk_req_hdr h = { .type = type, .sector = sector };
    memcpy(g->ram + OFF_HDRS + r * 128U, &h, sizeof(h));
    g->ram[OFF_STAT + r] = 0xffU;
    d[k] = (struct vring_desc){ RAM_BASE + OFF_HDRS + r * 128U, hdr_len, VRING_F_NEXT, (uint16_t)(k + 1U) };
    uint64_t addr = RAM_BASE + OFF_DATA + (uint64_t)r * REQ_MAX;
    uint32_t part = nseg > 1U ? (len / 3U) & ~15U : 0U;
    for (uint32_t i = 0, off = 0; i < nseg && len; i++) {
        uint32_t n = i + 1U < nseg ? part : len - off;
        k++;
        d[k] = (struct vring_desc){ addr + off, n, (uint16_t)(VRING_F_NEXT | (dev_writes ? VRING_F_WRITE : 0)), (uint16_t)(k + 1U) };
        off += n;
    }
    k++;
    d[k] = (struct vring_desc){ RAM_BASE + OFF_STAT + r, 1U, VRING_F_WRITE, 0 };
    a->ring[g->avail % QSZ] = (uint16_t)first;
    atomic_thread_fence(memory_order_release);
    a->idx = ++g->avail;
    g->busy[r] = true;
}

static void guest_kick(struct guest *g) { wr(g, g->bar0 + BAR0_NOTIFY, 2U, 0U); }

/* Takes completions off the used ring. Returns a finished request, or -1 after ms. */
static int guest_reap(struct guest *g, uint32_t ms) {
    volatile struct vring_used *u = (volatile struct vring_used *)(g->ram + OFF_USED);
    for (uint32_t i = 0; i < ms * 20U; i++) {
        if (u->idx != g->used) {
            atomic_thread_fence(memory_order_acquire);
            uint32_t r = u->ring[g->used % QSZ].id / 4U;
            CHECK(r < REQS && g->busy[r], "device completed %u, which is not outstanding", r);
            g->used_len[r] = u->ring[g->used % QSZ].len;
            g->used++;
            g->busy[r] = false;
            return (int)r;
        }
        usleep(50);
    }
    return -1;
}

static uint8_t guest_io_ext(struct guest *g, uint32_t type, uint64_t sector, uint32_t len, bool dev_writes, uint32_t hdr_len) {
    guest_post(g, 0, type, sector, len, dev_writes, hdr_len, 2U);
    guest_kick(g);
    CHECK(guest_reap(g, 10000) == 0, "no completion for type %x", type);
    return g->ram[OFF_STAT];
}

static uint8_t guest_io(struct guest *g, uint32_t type, uint64_t sector, uint32_t len, bool dev_writes) {
    return guest_io_ext(g, type, sector, len, dev_writes, 16U);
}

static void fill(uint8_t *p, uint32_t len, uint32_t seed) {
    for (uint32_t i = 0; i < len; i += 4U) {
        uint32_t v = seed * 2654435761U + i;
        memcpy(p + i, &v, 4U);
    }
}

static bool filled(const uint8_t *p, uint32_t len, uint32_t seed) {
    for (uint32_t i = 0; i < len; i += 4U) {
        uint32_t v = seed * 2654435761U + i;
        if (memcmp(p + i, &v, 4U) != 0) return false;
    }
    return true;
}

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
    vphone_blkio_options_t o = { .trace_path = trace, .inject_read_us = 5000U };
    guest_open(&g, img, &o, 1);
    for (uint32_t r = 0; r < 8U; r++) guest_post(&g, r, BLK_T_IN, r * 512U, 4096U, true, 16U, 1U);
    guest_kick(&g);
    for (uint32_t r = 0; r < 8U; r++) CHECK(guest_reap(&g, 10000U) >= 0, "read");
    CHECK(guest_io(&g, BLK_T_OUT, 64U, 512U, false) == BLK_S_OK, "write");
    guest_close(&g);
    size_t n = 0;
    vphone_blktrace_rec_t *v = vphone_blktrace_load(trace, &n, NULL);
    CHECK(v && n == 9U && v[0].op == VPHONE_BLKIO_READ, "trace has %zu records", n);
    uint32_t worst = 0;
    for (size_t i = 0; i < n; i++) if (v[i].latency_ns > worst) worst = v[i].latency_ns;
    CHECK(worst >= 20000000U, "serial worker: the last of 8 reads took only %u ns", worst);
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
