#ifndef BLK_TEST_GUEST_H
#define BLK_TEST_GUEST_H

/* A guest driver in miniature: it programs the PCI device through MMIO and owns one virtqueue in
 * fake guest RAM. No hypervisor is involved. */

#include "../vphone_hv_pci_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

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
#ifndef DISK_SIZE
#define DISK_SIZE (16ULL << 20)
#endif
#define QSZ       256U
#define OFF_DESC  0x0000ULL
#define OFF_AVAIL 0x4000ULL
#define OFF_USED  0x8000ULL
#define OFF_HDRS  0x10000ULL  /* 64 bytes per request */
#define OFF_STAT  0x20000ULL
#define OFF_DATA  0x100000ULL
#define REQ_MAX   (256U * 1024U)
#define REQS      64U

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

static inline void on_msi(uint64_t addr, uint32_t data, uint32_t spi, void *ctx) {
    (void)addr; (void)data; (void)spi;
    atomic_fetch_add(&((struct guest *)ctx)->irqs, 1U);
}

static inline void wr(struct guest *g, uint64_t ipa, uint32_t sz, uint64_t v) { vphone_pci_mmio_write(g->bus, ipa, sz, v); }

static inline void guest_probe(struct guest *g) {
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

static inline void guest_reset(struct guest *g) { wr(g, g->bar0 + 0x14U, 1U, 0U); }

static inline void guest_init_queue(struct guest *g) {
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
static inline void guest_open_role(struct guest *g, const char *path, const vphone_blkio_options_t *o, int shared_ram, uint8_t role) {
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
    CHECK(vphone_pci_attach_blk_opts(g->bus, VPHONE_PCI_SLOT_BLK, path, false, role, o) == 0, "attach %s", path);
    if (shared_ram) {
        void *late = mmap(NULL, RAM_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, g->fd, 0);
        CHECK(late != MAP_FAILED && !vphone_pci_set_ram_shared(g->bus, late), "a mapping given after the disk is attached was taken");
    }
    guest_probe(g);
    guest_init_queue(g);
    CHECK(vphone_pci_mmio_read(g->bus, g->bar0 + 0xc000U, 8U) == DISK_SIZE / 512U, "capacity");
}

static inline void guest_open(struct guest *g, const char *path, const vphone_blkio_options_t *o, int shared_ram) {
    guest_open_role(g, path, o, shared_ram, 0U);
}

static inline void guest_close(struct guest *g) {
    vphone_pci_destroy(g->bus);
    munmap(g->ram, RAM_SIZE);
    if (g->fd >= 0) close(g->fd);
}

static inline uint8_t *data_of(struct guest *g, uint32_t r) { return g->ram + OFF_DATA + (uint64_t)r * REQ_MAX; }

/* Queues a request whose data lives in data_of(r), in one or two descriptors. */
static inline void guest_post(struct guest *g, uint32_t r, uint32_t type, uint64_t sector, uint32_t len, bool dev_writes,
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

static inline void guest_kick(struct guest *g) { wr(g, g->bar0 + BAR0_NOTIFY, 2U, 0U); }

/* Takes completions off the used ring. Returns a finished request, or -1 after ms. */
static inline int guest_reap(struct guest *g, uint32_t ms) {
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

static inline uint8_t guest_io_ext(struct guest *g, uint32_t type, uint64_t sector, uint32_t len, bool dev_writes, uint32_t hdr_len) {
    guest_post(g, 0, type, sector, len, dev_writes, hdr_len, 2U);
    guest_kick(g);
    CHECK(guest_reap(g, 10000) == 0, "no completion for type %x", type);
    return g->ram[OFF_STAT];
}

static inline uint8_t guest_io(struct guest *g, uint32_t type, uint64_t sector, uint32_t len, bool dev_writes) {
    return guest_io_ext(g, type, sector, len, dev_writes, 16U);
}

static inline void fill(uint8_t *p, uint32_t len, uint32_t seed) {
    for (uint32_t i = 0; i < len; i += 4U) {
        uint32_t v = seed * 2654435761U + i;
        memcpy(p + i, &v, 4U);
    }
}

static inline bool filled(const uint8_t *p, uint32_t len, uint32_t seed) {
    for (uint32_t i = 0; i < len; i += 4U) {
        uint32_t v = seed * 2654435761U + i;
        if (memcmp(p + i, &v, 4U) != 0) return false;
    }
    return true;
}

#endif /* BLK_TEST_GUEST_H */
