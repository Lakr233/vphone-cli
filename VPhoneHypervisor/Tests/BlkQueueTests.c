#define _DARWIN_C_SOURCE
#include "BlkTestGuest.h"
#include "../vphone_hv_snap.h"

#include <stdarg.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/uio.h>

/*
 * The request queue of the plain local disk (vphone_hv_pci_blk.c). That file is built with its I/O
 * calls renamed to the hooks below, so a test can hold a request in flight and see what the others do.
 */

/* ---- Hooks ---- */

#define EVENTS 262144U
#define NO_OFF UINT64_MAX
#define SHORT_MS 40U /* Long enough for something that must not happen to happen */

enum { EV_READ, EV_WRITE, EV_PUNCH, EV_SYNC };
struct event { int kind; uint64_t off; pthread_t thread; };

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  g_cond = PTHREAD_COND_INITIALIZER;
static struct event    g_events[EVENTS];
static uint32_t        g_nevents, g_active;
static uint64_t        g_hold[8];
static uint32_t        g_jitter_us;
static uint32_t        g_created, g_start_ms;

static void enter(int kind, uint64_t off) {
    pthread_mutex_lock(&g_lock);
    CHECK(g_nevents < EVENTS, "too many events");
    g_events[g_nevents++] = (struct event){ kind, off, pthread_self() };
    g_active++;
    pthread_cond_broadcast(&g_cond);
    for (;;) {
        bool held = false;
        for (uint32_t i = 0; i < 8U; i++) held |= g_hold[i] == off;
        if (!held || kind == EV_SYNC) break;
        pthread_cond_wait(&g_cond, &g_lock);
    }
    uint32_t us = g_jitter_us ? arc4random_uniform(g_jitter_us) : 0U;
    pthread_mutex_unlock(&g_lock);
    if (us) usleep(us);
}

static void leave(void) {
    int e = errno;
    pthread_mutex_lock(&g_lock);
    g_active--;
    pthread_mutex_unlock(&g_lock);
    errno = e;
}

ssize_t blk_test_pread(int fd, void *p, size_t n, off_t off) {
    enter(EV_READ, (uint64_t)off);
    ssize_t rc = pread(fd, p, n, off);
    leave();
    return rc;
}
ssize_t blk_test_pwrite(int fd, const void *p, size_t n, off_t off) {
    enter(EV_WRITE, (uint64_t)off);
    ssize_t rc = pwrite(fd, p, n, off);
    leave();
    return rc;
}
ssize_t blk_test_preadv(int fd, const struct iovec *v, int n, off_t off) {
    enter(EV_READ, (uint64_t)off);
    ssize_t rc = preadv(fd, v, n, off);
    leave();
    return rc;
}
ssize_t blk_test_pwritev(int fd, const struct iovec *v, int n, off_t off) {
    enter(EV_WRITE, (uint64_t)off);
    ssize_t rc = pwritev(fd, v, n, off);
    leave();
    return rc;
}
int blk_test_fcntl(int fd, int cmd, ...) {
    va_list ap;
    va_start(ap, cmd);
    void *arg = va_arg(ap, void *);
    va_end(ap);
    if (cmd == F_FULLFSYNC) {
        enter(EV_SYNC, NO_OFF);
        leave();
        return 0;
    }
    CHECK(cmd == F_PUNCHHOLE, "fcntl %d", cmd);
    enter(EV_PUNCH, (uint64_t)((struct fpunchhole *)arg)->fp_offset);
    int rc = fcntl(fd, cmd, arg);
    leave();
    return rc;
}

struct starter { void *(*fn)(void *); void *arg; };

static void *starter_main(void *arg) {
    struct starter s = *(struct starter *)arg;
    free(arg);
    pthread_mutex_lock(&g_lock);
    uint32_t ms = g_start_ms;
    pthread_mutex_unlock(&g_lock);
    usleep(ms * arc4random_uniform(1000U));
    return s.fn(s.arg);
}

int blk_test_pthread_create(pthread_t *t, const pthread_attr_t *a, void *(*fn)(void *), void *arg) {
    struct starter *s = malloc(sizeof(*s));
    CHECK(s, "malloc");
    *s = (struct starter){ fn, arg };
    pthread_mutex_lock(&g_lock);
    g_created++;
    pthread_mutex_unlock(&g_lock);
    return pthread_create(t, a, starter_main, s);
}

static void hooks_reset(void) {
    pthread_mutex_lock(&g_lock);
    g_nevents = 0U;
    g_jitter_us = 0U;
    g_start_ms = 0U;
    g_created = 0U;
    for (uint32_t i = 0; i < 8U; i++) g_hold[i] = NO_OFF;
    pthread_cond_broadcast(&g_cond);
    pthread_mutex_unlock(&g_lock);
}

static void hold(uint32_t slot, uint64_t sector) {
    pthread_mutex_lock(&g_lock);
    g_hold[slot] = sector * 512ULL;
    pthread_mutex_unlock(&g_lock);
}

static void let_go(uint32_t slot) {
    pthread_mutex_lock(&g_lock);
    g_hold[slot] = NO_OFF;
    pthread_cond_broadcast(&g_cond);
    pthread_mutex_unlock(&g_lock);
}

/* How often I/O of this kind started, at this sector if it is not NO_OFF. */
static uint32_t started(int kind, uint64_t sector) {
    uint32_t n = 0;
    pthread_mutex_lock(&g_lock);
    for (uint32_t i = 0; i < g_nevents; i++) {
        n += g_events[i].kind == kind && (sector == NO_OFF || g_events[i].off == sector * 512ULL);
    }
    pthread_mutex_unlock(&g_lock);
    return n;
}

static void wait_started(int kind, uint64_t sector) {
    for (uint32_t i = 0; i < 100000U && !started(kind, sector); i++) usleep(100);
    CHECK(started(kind, sector), "I/O %d at %llu never started", kind, sector);
}

static uint32_t active(void) {
    pthread_mutex_lock(&g_lock);
    uint32_t n = g_active;
    pthread_mutex_unlock(&g_lock);
    return n;
}

/* ---- Helpers ---- */

static char g_img[100];

static void image_new(void) {
    int fd = open(g_img, O_RDWR | O_CREAT | O_TRUNC, 0600);
    uint8_t *buf = malloc(1U << 20);
    CHECK(fd >= 0 && buf, "image");
    memset(buf, 0x11, 1U << 20);
    for (uint64_t off = 0; off < DISK_SIZE; off += 1U << 20) CHECK(pwrite(fd, buf, 1U << 20, (off_t)off) == 1 << 20, "image");
    free(buf);
    close(fd);
}

static void rd(struct guest *g, uint32_t r, uint64_t sector) { guest_post(g, r, BLK_T_IN, sector, 4096U, true, 16U, 1U); }

static void wt(struct guest *g, uint32_t r, uint64_t sector, uint8_t byte) {
    memset(data_of(g, r), byte, 4096U);
    guest_post(g, r, BLK_T_OUT, sector, 4096U, false, 16U, 1U);
}

static void discard(struct guest *g, uint32_t r, uint64_t a, uint64_t b) {
    struct { uint64_t sector; uint32_t n, flags; } segs[2] = { { a, 8U, 0 }, { b, 8U, 0 } };
    memcpy(data_of(g, r), segs, sizeof(segs));
    guest_post(g, r, BLK_T_DISCARD, 0, b ? 32U : 16U, false, 16U, 1U);
}

static void expect(struct guest *g, int r) {
    int got = guest_reap(g, 10000U);
    CHECK(got == r, "request %d completed, not %d", got, r);
    CHECK(g->ram[OFF_STAT + (uint32_t)r] == BLK_S_OK, "request %d failed", r);
}

static void expect_none(struct guest *g) {
    int got = guest_reap(g, SHORT_MS);
    CHECK(got == -1, "request %d completed too early", got);
}

static bool all_bytes(const uint8_t *p, uint32_t n, uint8_t v) {
    for (uint32_t i = 0; i < n; i++) if (p[i] != v) return false;
    return true;
}

static uint32_t used_count(struct guest *g) {
    return (uint16_t)(*(volatile uint16_t *)(g->ram + OFF_USED + 2U) - g->used);
}

static void begin(struct guest *g) {
    hooks_reset();
    image_new();
    guest_open(g, g_img, NULL, 1);
    hooks_reset();
}

/* ---- Order ---- */

static void test_reads_side_by_side(void) {
    struct guest g;
    begin(&g);
    /* In one batch, and the first request is the slow one */
    hold(0, 800U);
    rd(&g, 0, 800U);
    for (uint32_t r = 1; r < 6U; r++) rd(&g, r, r * 1600U);
    guest_kick(&g);
    for (uint32_t i = 1, seen = 0; i < 6U; i++) {
        int r = guest_reap(&g, 10000U);
        CHECK(r > 0 && !(seen & (1U << r)), "got %d", r);
        seen |= 1U << r;
    }
    /* Later, with its own doorbell, while the worker is still in the first */
    rd(&g, 7, 9000U);
    guest_kick(&g);
    expect(&g, 7);
    expect_none(&g);
    let_go(0);
    expect(&g, 0);
    guest_close(&g);
}

static void test_flush(uint8_t role, uint32_t type) {
    struct guest g;
    hooks_reset();
    image_new();
    guest_open_role(&g, g_img, NULL, 1, role);
    hooks_reset();
    hold(0, 80U);
    hold(1, 160U);
    rd(&g, 4, 2400U);
    wt(&g, 0, 80U, 0x21);
    wt(&g, 1, 160U, 0x22);
    guest_post(&g, 2, type, 0, 0, false, 16U, 1U);
    wt(&g, 3, 240U, 0x23);
    rd(&g, 5, 1600U);
    guest_kick(&g);
    int a = guest_reap(&g, 10000U), b = guest_reap(&g, 10000U);
    CHECK(a + b == 9 && (a == 4 || a == 5), "the reads around the flush did not pass it: %d %d", a, b);
    expect_none(&g);
    CHECK(!started(EV_WRITE, 160U) && !started(EV_WRITE, 240U) && !started(EV_SYNC, NO_OFF), "started before the first write was done");
    let_go(0);
    expect(&g, 0);
    expect_none(&g);
    CHECK(started(EV_WRITE, 160U) && !started(EV_WRITE, 240U) && !started(EV_SYNC, NO_OFF), "passed the second write");
    let_go(1);
    expect(&g, 1);
    expect(&g, 2);
    expect(&g, 3);
    CHECK(started(EV_SYNC, NO_OFF) == (role == 2U ? 1U : 0U), "%u syncs", started(EV_SYNC, NO_OFF));
    guest_close(&g);
}

static void test_flush_and_barrier(void) {
    test_flush(0U, BLK_T_FLUSH);
    test_flush(0U, BLK_T_APPLE_BARRIER);
    test_flush(2U, BLK_T_FLUSH);
    test_flush(2U, BLK_T_APPLE_BARRIER);
}

static void test_overlaps(void) {
    struct guest g;
    begin(&g);
    /* A read behind a write sees it, whether it overlaps it whole or in one sector. */
    hold(0, 80U);
    wt(&g, 0, 80U, 0x31);
    rd(&g, 1, 80U);
    rd(&g, 2, 87U);
    rd(&g, 3, 96U);
    rd(&g, 4, 72U);
    guest_kick(&g);
    int a = guest_reap(&g, 10000U), b = guest_reap(&g, 10000U);
    CHECK(a + b == 7 && (a == 3 || a == 4), "the neighbours waited: %d %d", a, b);
    expect_none(&g);
    CHECK(!started(EV_READ, 80U) && !started(EV_READ, 87U), "read before the write in front of it");
    let_go(0);
    expect(&g, 0);
    CHECK(guest_reap(&g, 10000U) > 0 && guest_reap(&g, 10000U) > 0, "the reads behind the write");
    CHECK(all_bytes(data_of(&g, 1), 4096U, 0x31) && all_bytes(data_of(&g, 2), 512U, 0x31) &&
          all_bytes(data_of(&g, 2) + 512U, 3584U, 0x11), "old data");
    /* A read in front of a write does not see it, though the write came with a later doorbell. */
    hold(0, 80U);
    rd(&g, 0, 80U);
    guest_kick(&g);
    wait_started(EV_READ, 80U);
    usleep(1000);
    wt(&g, 1, 84U, 0x32);
    rd(&g, 2, 800U);
    guest_kick(&g);
    expect(&g, 2);
    expect_none(&g);
    CHECK(!started(EV_WRITE, 84U), "written under a read");
    let_go(0);
    expect(&g, 0);
    expect(&g, 1);
    CHECK(all_bytes(data_of(&g, 0), 4096U, 0x31), "the read saw the write behind it");
    guest_close(&g);
}

static void test_discard(void) {
    struct guest g;
    begin(&g);
    hold(0, 80U);
    wt(&g, 0, 80U, 0x41);
    discard(&g, 1, 80U, 160U);
    rd(&g, 2, 80U);
    rd(&g, 3, 160U);
    wt(&g, 4, 80U, 0x42);
    rd(&g, 5, 80U);
    rd(&g, 6, 800U);
    guest_kick(&g);
    expect(&g, 6);
    expect_none(&g);
    CHECK(!started(EV_PUNCH, NO_OFF), "discarded before the write in front of it");
    let_go(0);
    expect(&g, 0);
    expect(&g, 1);
    for (int i = 0; i < 4; i++) CHECK(guest_reap(&g, 10000U) > 1, "the rest");
    CHECK(all_bytes(data_of(&g, 2), 4096U, 0) && all_bytes(data_of(&g, 3), 4096U, 0), "read before the discard");
    CHECK(all_bytes(data_of(&g, 5), 4096U, 0x42), "discarded a newer write");
    guest_close(&g);
}

/* WRITE ZEROES is not offered and is refused, but keeps its place all the same. */
static void test_others_run_alone(void) {
    struct guest g;
    begin(&g);
    hold(0, 80U);
    rd(&g, 0, 80U);
    guest_post(&g, 1, 13U, 80U, 16U, false, 16U, 1U);
    rd(&g, 2, 800U);
    guest_kick(&g);
    expect_none(&g);
    let_go(0);
    expect(&g, 0);
    CHECK(guest_reap(&g, 10000U) == 1 && g.ram[OFF_STAT + 1U] == BLK_S_UNSUPP, "write zeroes");
    expect(&g, 2);
    guest_close(&g);
}

static void test_stream_stays_in_order(void) {
    struct guest g;
    begin(&g);
    hold(0, 80U);
    for (uint32_t r = 0; r < 4U; r++) rd(&g, r, 80U + r * 8U);
    rd(&g, 4, 800U);
    guest_kick(&g);
    expect(&g, 4);
    expect_none(&g);
    CHECK(started(EV_READ, NO_OFF) == 2U, "the host saw the stream out of order");
    let_go(0);
    for (int r = 0; r < 4; r++) expect(&g, r);
    guest_close(&g);
}

/* One request at a time never leaves the worker, however slow the disk is. */
static void test_depth_one_stays_on_the_worker(void) {
    struct guest g;
    begin(&g);
    pthread_mutex_lock(&g_lock);
    g_jitter_us = 200U;
    pthread_mutex_unlock(&g_lock);
    for (uint32_t i = 0; i < 1000U; i++) {
        if (i % 4U == 3U) wt(&g, 0, i * 8U, 1); else rd(&g, 0, i * 8U);
        guest_kick(&g);
        expect(&g, 0);
    }
    pthread_mutex_lock(&g_lock);
    CHECK(g_created == 0U, "%u helpers for one request at a time", g_created);
    for (uint32_t i = 0; i < g_nevents; i++) {
        CHECK(pthread_equal(g_events[i].thread, g_events[0].thread), "request %u ran on another thread", i);
    }
    pthread_mutex_unlock(&g_lock);
    guest_close(&g);
}

/* Helpers that are slow to start while others come and go: there are never more than three. */
static void test_helpers_are_limited(void) {
    for (int round = 0; round < 40; round++) {
        struct guest g;
        begin(&g);
        pthread_mutex_lock(&g_lock);
        g_jitter_us = 200U;
        g_start_ms = 5U;
        pthread_mutex_unlock(&g_lock);
        for (int i = 0; i < 100; i++) {
            uint32_t n = 1U + arc4random_uniform(REQS);
            for (uint32_t r = 0; r < n; r++) rd(&g, r, arc4random_uniform(4000U) * 8U);
            guest_kick(&g);
            for (uint32_t r = 0; r < n; r++) CHECK(guest_reap(&g, 10000U) >= 0, "read");
        }
        guest_close(&g);
        CHECK(g_created <= 3U, "%u helpers", g_created);
    }
}

/* Random requests that overlap a lot, against a model that carries them out one after another. */
static void test_random_against_model(void) {
    enum { SPAN = 64 * 4096, OPS = 6000 };
    static uint8_t model[SPAN], want[REQS][16384], disk[SPAN];
    static struct { uint32_t type, len; uint64_t seq; } req[REQS];
    struct guest g;
    begin(&g);
    pthread_mutex_lock(&g_lock);
    g_jitter_us = 150U;
    pthread_mutex_unlock(&g_lock);
    memset(model, 0x11, SPAN);
    uint32_t posted = 0, done = 0, inflight = 0;
    while (posted < OPS || inflight) {
        bool kick = false;
        uint32_t before = done;
        for (uint32_t r = 0; r < REQS && posted < OPS; r++) {
            if (g.busy[r] || arc4random_uniform(4U) == 0U) continue;
            uint32_t pick = arc4random_uniform(100U), len = 512U << arc4random_uniform(6U);
            uint64_t off = arc4random_uniform((SPAN - len) / 512U) * 512ULL;
            req[r].len = len;
            req[r].seq = posted;
            req[r].type = pick < 55U ? BLK_T_IN : pick < 85U ? BLK_T_OUT : pick < 93U ? BLK_T_DISCARD :
                          pick < 97U ? BLK_T_FLUSH : BLK_T_APPLE_BARRIER;
            if (req[r].type == BLK_T_IN) {
                memcpy(want[r], model + off, len);
                memset(data_of(&g, r), 0xee, len);
                guest_post(&g, r, BLK_T_IN, off / 512U, len, true, 16U, 1U + r % 2U);
            } else if (req[r].type == BLK_T_OUT) {
                arc4random_buf(data_of(&g, r), len);
                memcpy(model + off, data_of(&g, r), len);
                guest_post(&g, r, BLK_T_OUT, off / 512U, len, false, 16U, 1U + r % 2U);
            } else if (req[r].type == BLK_T_DISCARD) {
                uint64_t a = arc4random_uniform(63U) + 1U, b = arc4random_uniform(63U) + 1U;
                memset(model + a * 4096U, 0, 4096U);
                memset(model + b * 4096U, 0, 4096U);
                discard(&g, r, a * 8U, b * 8U);
            } else {
                guest_post(&g, r, req[r].type, 0, 0, false, 16U, 1U);
            }
            posted++;
            inflight++;
            kick = true;
            if (arc4random_uniform(8U) == 0U) break;
        }
        if (kick) guest_kick(&g);
        for (int r; (r = guest_reap(&g, kick ? 0U : 10000U)) >= 0 || (r = guest_reap(&g, 1U)) >= 0;) {
            CHECK(g.ram[OFF_STAT + (uint32_t)r] == BLK_S_OK, "request %d failed", r);
            CHECK(req[r].type != BLK_T_IN || !memcmp(want[r], data_of(&g, (uint32_t)r), req[r].len),
                  "read %llu does not match the order of the queue", req[r].seq);
            for (uint32_t o = 0; o < REQS; o++) {
                CHECK(!g.busy[o] || req[o].type == BLK_T_IN || req[r].type == BLK_T_IN || req[o].seq > req[r].seq,
                      "a change or flush was completed before an older one");
            }
            inflight--;
            done++;
        }
        CHECK(kick || !inflight || done > before, "stuck with %u requests", inflight);
    }
    CHECK(done == OPS, "%u completions", done);
    guest_close(&g);
    int fd = open(g_img, O_RDONLY);
    CHECK(fd >= 0 && pread(fd, disk, SPAN, 0) == SPAN && !memcmp(disk, model, SPAN), "the image differs from the model");
    close(fd);
}

/* ---- Interrupts ---- */

static pthread_mutex_t g_msi_lock = PTHREAD_MUTEX_INITIALIZER;

static void gated_msi(uint64_t addr, uint32_t data, uint32_t spi, void *ctx) {
    on_msi(addr, data, spi, ctx);
    pthread_mutex_lock(&g_msi_lock);
    pthread_mutex_unlock(&g_msi_lock);
}

static void test_interrupts(void) {
    struct guest g;
    begin(&g);
    g.bus->msi_cb = gated_msi;
    /* All that finish while an interrupt is being raised share the next one. */
    pthread_mutex_lock(&g_msi_lock);
    for (uint32_t r = 0; r < 24U; r++) rd(&g, r, 80U + r * 80U);
    guest_kick(&g);
    for (uint32_t r = 0; r < 24U; r++) CHECK(guest_reap(&g, 10000U) >= 0, "completion %u waits for the interrupt", r);
    CHECK(atomic_load(&g.irqs) == 1U, "%u interrupts at once", atomic_load(&g.irqs));
    pthread_mutex_unlock(&g_msi_lock);
    for (uint32_t i = 0; i < 1000U && atomic_load(&g.irqs) < 2U; i++) usleep(1000);
    usleep(20000);
    CHECK(atomic_load(&g.irqs) == 2U, "%u interrupts for 24 requests", atomic_load(&g.irqs));
    /* None while the driver has them switched off */
    struct vring_avail *a = (struct vring_avail *)(g.ram + OFF_AVAIL);
    a->flags = VRING_AVAIL_NO_INT;
    for (uint32_t r = 0; r < 24U; r++) rd(&g, r, 80U + r * 80U);
    guest_kick(&g);
    for (uint32_t r = 0; r < 24U; r++) CHECK(guest_reap(&g, 10000U) >= 0, "completion %u", r);
    usleep(20000);
    CHECK(atomic_load(&g.irqs) == 2U, "interrupt though suppressed");
    a->flags = 0U;
    rd(&g, 0, 80U);
    guest_kick(&g);
    expect(&g, 0);
    for (uint32_t i = 0; i < 1000U && atomic_load(&g.irqs) < 3U; i++) usleep(1000);
    CHECK(atomic_load(&g.irqs) == 3U, "no interrupt after suppression ended");
    guest_close(&g);
}

/* ---- Pause, reset, stop ---- */

struct later { struct guest *g; atomic_bool done; void (*fn)(struct guest *); pthread_t t; };

static void *later_main(void *arg) {
    struct later *l = arg;
    l->fn(l->g);
    atomic_store(&l->done, true);
    return NULL;
}

static void run_later(struct later *l, struct guest *g, void (*fn)(struct guest *)) {
    l->g = g;
    l->fn = fn;
    atomic_init(&l->done, false);
    CHECK(pthread_create(&l->t, NULL, later_main, l) == 0, "thread");
}

/* Two reads held, one write waiting for the first of them, one more write behind it. */
static void put_in_flight(struct guest *g) {
    hold(0, 80U);
    hold(1, 800U);
    rd(g, 0, 80U);
    rd(g, 1, 800U);
    wt(g, 2, 80U, 0x51);
    wt(g, 3, 1600U, 0x52);
    guest_kick(g);
    wait_started(EV_READ, 80U);
    wait_started(EV_READ, 800U);
}

static void do_quiesce(struct guest *g) { CHECK(vphone_pci_quiesce_workers(g->bus) == 0, "quiesce failed"); }
static void do_reset(struct guest *g) { guest_reset(g); }
static void do_destroy(struct guest *g) { vphone_pci_destroy(g->bus); }

static void test_quiesce(void) {
    struct guest g;
    struct later l;
    begin(&g);
    for (int round = 0; round < 5; round++) {
        hooks_reset();
        uint32_t irqs = atomic_load(&g.irqs);
        put_in_flight(&g);
        run_later(&l, &g, do_quiesce);
        usleep(SHORT_MS * 1000U);
        CHECK(!atomic_load(&l.done), "paused with requests in flight");
        let_go(0);
        usleep(SHORT_MS * 1000U);
        CHECK(!atomic_load(&l.done), "paused with one request in flight");
        let_go(1);
        pthread_join(l.t, NULL);
        CHECK(active() == 0U && used_count(&g) == 4U, "%u requests completed when paused", used_count(&g));
        CHECK(atomic_load(&g.irqs) > irqs, "paused before the interrupt");
        CHECK(started(EV_SYNC, NO_OFF) == 1U, "the image was not flushed");
        for (int i = 0; i < 4; i++) CHECK(guest_reap(&g, 0U) >= 0 || guest_reap(&g, 1U) >= 0, "completion %d", i);
        CHECK(all_bytes(data_of(&g, 0), 4096U, round ? 0x51 : 0x11), "the read saw the write behind it");
        /* Nothing moves until the resume, and nothing is lost by then. */
        rd(&g, 5, 2400U);
        rd(&g, 6, 3200U);
        guest_kick(&g);
        expect_none(&g);
        CHECK(!started(EV_READ, 2400U), "I/O while paused");
        vphone_pci_resume_workers(g.bus);
        CHECK(guest_reap(&g, 10000U) + guest_reap(&g, 10000U) == 11, "after the resume");
    }
    guest_close(&g);
}

static void test_reset(void) {
    struct guest g;
    struct later l;
    begin(&g);
    for (int round = 0; round < 5; round++) {
        hooks_reset();
        put_in_flight(&g);
        run_later(&l, &g, do_reset);
        usleep(SHORT_MS * 1000U);
        CHECK(!atomic_load(&l.done), "reset with requests in flight");
        let_go(0);
        let_go(1);
        pthread_join(l.t, NULL);
        CHECK(active() == 0U, "I/O after the reset");
        memset(g.ram + OFF_DATA, 0x5a, 8U * (uint64_t)REQ_MAX);
        guest_init_queue(&g);
        rd(&g, 7, 4000U);
        guest_kick(&g);
        expect(&g, 7);
        expect_none(&g);
        CHECK(all_bytes(g.ram + OFF_DATA, 7U * REQ_MAX, 0x5a), "guest memory written after the reset");
    }
    guest_close(&g);
}

static void test_stop(void) {
    for (int round = 0; round < 5; round++) {
        struct guest g;
        struct later l;
        begin(&g);
        put_in_flight(&g);
        run_later(&l, &g, do_destroy);
        usleep(SHORT_MS * 1000U);
        CHECK(!atomic_load(&l.done), "detached with requests in flight");
        let_go(0);
        let_go(1);
        pthread_join(l.t, NULL);
        CHECK(active() == 0U, "I/O after the detach");
        CHECK(started(EV_WRITE, 80U) == 1U && started(EV_WRITE, 1600U) == 1U, "a write that was taken is missing");
        munmap(g.ram, RAM_SIZE);
        close(g.fd);
    }
}

/* Pauses, resets and stops at random points of a load. */
static void test_interruptions_under_load(void) {
    for (int round = 0; round < 12; round++) {
        struct guest g;
        begin(&g);
        pthread_mutex_lock(&g_lock);
        g_jitter_us = 100U;
        pthread_mutex_unlock(&g_lock);
        for (int step = 0; step < 25; step++) {
            for (uint32_t r = 0; r < REQS; r++) {
                if (g.busy[r]) continue;
                if (r % 4U == 0U) wt(&g, r, arc4random_uniform(64U) * 8U, (uint8_t)r);
                else rd(&g, r, arc4random_uniform(64U) * 8U);
                if (r % 16U == 15U) guest_kick(&g);
            }
            usleep(arc4random_uniform(400U));
            if (step % 2) {
                do_quiesce(&g);
                CHECK(active() == 0U, "I/O while paused");
                vphone_pci_resume_workers(g.bus);
                for (uint32_t r = 0; r < REQS; r++) CHECK(guest_reap(&g, 10000U) >= 0, "lost a request over a pause");
            } else {
                guest_reset(&g);
                CHECK(active() == 0U, "I/O after the reset");
                guest_init_queue(&g);
            }
        }
        for (uint32_t r = 0; r < REQS; r++) rd(&g, r, r * 80U);
        guest_kick(&g);
        guest_close(&g);
        CHECK(active() == 0U, "I/O after the detach");
    }
}

static uint64_t cpu_us(void) {
    struct rusage u;
    getrusage(RUSAGE_SELF, &u);
    return (uint64_t)(u.ru_utime.tv_sec + u.ru_stime.tv_sec) * 1000000ULL + (uint64_t)(u.ru_utime.tv_usec + u.ru_stime.tv_usec);
}

static void test_idle(void) {
    struct guest g;
    begin(&g);
    pthread_mutex_lock(&g_lock);
    g_jitter_us = 300U;
    pthread_mutex_unlock(&g_lock);
    for (int i = 0; i < 50; i++) {
        for (uint32_t r = 0; r < 32U; r++) rd(&g, r, arc4random_uniform(4000U) * 8U);
        guest_kick(&g);
        for (uint32_t r = 0; r < 32U; r++) CHECK(guest_reap(&g, 10000U) >= 0, "read");
    }
    usleep(50000);
    uint64_t before = cpu_us();
    usleep(500000);
    CHECK(cpu_us() - before < 10000ULL, "%llu us of CPU in half a second without a request", cpu_us() - before);
    rd(&g, 0, 80U);
    guest_kick(&g);
    expect(&g, 0);
    guest_close(&g);
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
    char dir[64];
    snprintf(dir, sizeof(dir), "/tmp/blkqueue.%d", (int)getpid());
    CHECK(mkdir(dir, 0700) == 0, "mkdir");
    snprintf(g_img, sizeof(g_img), "%s/disk.img", dir);
    static const struct { const char *name; void (*fn)(void); } k_tests[] = {
        { "reads_side_by_side", test_reads_side_by_side }, { "flush_and_barrier", test_flush_and_barrier },
        { "overlaps", test_overlaps }, { "discard", test_discard }, { "others_run_alone", test_others_run_alone },
        { "stream_stays_in_order", test_stream_stays_in_order },
        { "depth_one_stays_on_the_worker", test_depth_one_stays_on_the_worker },
        { "helpers_are_limited", test_helpers_are_limited },
        { "random_against_model", test_random_against_model }, { "interrupts", test_interrupts },
        { "quiesce", test_quiesce }, { "reset", test_reset }, { "stop", test_stop },
        { "interruptions_under_load", test_interruptions_under_load }, { "idle", test_idle },
    };
    for (size_t i = 0; i < sizeof(k_tests) / sizeof(k_tests[0]); i++) {
        if (argc > 1 && !strstr(k_tests[i].name, argv[1])) continue;
        k_tests[i].fn();
        printf("ok   %s\n", k_tests[i].name);
    }
    (void)unlink(g_img);
    (void)rmdir(dir);
    return 0;
}
