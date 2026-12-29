#define _DARWIN_C_SOURCE
#include "../vphone_hv_blkio_internal.h"
#include "BlkioFakeServer.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(cond, ...) do { \
    if (!(cond)) { \
        printf("FAIL %s:%d: %s: %s\n    ", __FILE__, __LINE__, g_test, #cond); \
        printf(__VA_ARGS__); \
        printf("\n"); \
        _exit(1); \
    } \
} while (0)

static const char *g_test = "", *g_self = "";
extern char      **environ;
static char        g_dir[96];
static uint64_t    g_seed;

static const char *tmp_path(const char *name) {
    static char buf[8][160];
    static uint32_t n;
    char *p = buf[n++ % 8U];
    snprintf(p, sizeof(buf[0]), "%s/%s", g_dir, name);
    return p;
}

static uint64_t rng(void) {
    g_seed ^= g_seed << 13;
    g_seed ^= g_seed >> 7;
    g_seed ^= g_seed << 17;
    return g_seed;
}

static uint64_t ms_now(void) { return blkio_now_ns() / 1000000ULL; }

static _Atomic bool g_slow_cache;
static _Atomic uint32_t g_recovered;

void blkio_test_recovered(void) { atomic_fetch_add(&g_recovered, 1U); }
static uint32_t     g_more_trims; /* Percentage of extra trims in the stress tests */

void blkio_test_cache_io(void) {
    if (atomic_load(&g_slow_cache) && arc4random() % 4U == 0U) usleep(arc4random() % 6000U);
}

/* ---- Synchronous requests ---- */

struct sync {
    vphone_blkio_req_t req;
    struct iovec       iov;
    pthread_mutex_t    lock;
    pthread_cond_t     cond;
    bool               done;
    int                status;
};

static void sync_cb(vphone_blkio_req_t *req, int status) {
    struct sync *s = req->user;
    pthread_mutex_lock(&s->lock);
    s->done = true;
    s->status = status;
    pthread_cond_broadcast(&s->cond);
    pthread_mutex_unlock(&s->lock);
}

static struct sync *start_no_kick(vphone_blkio_t *e, uint8_t op, uint8_t flags, uint64_t off, void *buf, uint64_t len) {
    struct sync *s = calloc(1, sizeof(*s));
    pthread_mutex_init(&s->lock, NULL);
    pthread_cond_init(&s->cond, NULL);
    s->iov = (struct iovec){ buf, (size_t)len };
    s->req = (vphone_blkio_req_t){ .op = op, .flags = flags, .offset = off, .length = len, .iov = &s->iov,
                                   .iovcnt = buf ? 1U : 0U, .done = sync_cb, .user = s };
    vphone_blkio_submit(e, &s->req);
    return s;
}

static struct sync *start(vphone_blkio_t *e, uint8_t op, uint8_t flags, uint64_t off, void *buf, uint64_t len) {
    struct sync *s = start_no_kick(e, op, flags, off, buf, len);
    vphone_blkio_kick(e);
    return s;
}

static bool is_done(struct sync *s) {
    pthread_mutex_lock(&s->lock);
    bool d = s->done;
    pthread_mutex_unlock(&s->lock);
    return d;
}

static int finish(struct sync *s) {
    pthread_mutex_lock(&s->lock);
    while (!s->done) pthread_cond_wait(&s->cond, &s->lock);
    pthread_mutex_unlock(&s->lock);
    return s->status; /* Leaked on purpose: the engine may still be leaving the callback */
}

static bool done_within(struct sync *s, uint32_t ms) {
    for (uint64_t end = ms_now() + ms; !is_done(s) && ms_now() < end;) usleep(500);
    return is_done(s);
}

static int io(vphone_blkio_t *e, uint8_t op, uint64_t off, void *buf, uint64_t len) {
    return finish(start(e, op, 0, off, buf, len));
}

static vphone_blkio_t *open_engine(const char *url, const vphone_blkio_options_t *o) {
    char err[512] = "";
    vphone_blkio_t *e = vphone_blkio_open(url, false, o, err, sizeof(err));
    CHECK(e, "open %s: %s", url, err);
    return e;
}

static vphone_blkio_stats_t stats(vphone_blkio_t *e) {
    vphone_blkio_stats_t st;
    vphone_blkio_get_stats(e, &st);
    return st;
}

static void pattern(uint8_t *p, uint64_t off, size_t len, uint32_t tag) {
    for (size_t i = 0; i < len; i += 8U) {
        uint64_t v = ((off + i) << 20) ^ ((uint64_t)tag * 0x9e3779b97f4a7c15ULL);
        memcpy(p + i, &v, 8U);
    }
}

static bool has_pattern(const uint8_t *p, uint64_t off, size_t len, uint32_t tag) {
    for (size_t i = 0; i < len; i += 8U) {
        uint64_t v = ((off + i) << 20) ^ ((uint64_t)tag * 0x9e3779b97f4a7c15ULL);
        if (memcmp(p + i, &v, 8U) != 0) return false;
    }
    return true;
}

/* ---- Random stress against a model ----
 *
 * Every written sector carries the number of the write it came from. Writes to one sector take
 * effect in submission order, so a read must return a number between the newest write that had
 * completed when the read was submitted and the newest one submitted when it completed. */

#define STRESS_DISK  (6U * 1024U * 1024U + 3U * 512U)
#define STRESS_SLOTS 24U
#define STRESS_IDS   200000U

struct model {
    pthread_mutex_t lock;
    pthread_cond_t  cond;
    uint64_t        sectors;
    uint32_t       *submitted, *completed, *zeroed, *trimmed; /* Per sector: newest id of each kind */
    uint32_t        next_id;
    uint32_t       *epoch_of;   /* Per id */
    uint32_t        epoch;
    fake_store_t   *store;
    bool            check_stable;
    uint32_t        running;
};

struct sector_tag { uint64_t sector; uint32_t id, magic; };

struct stress_req {
    vphone_blkio_req_t req;
    struct iovec       iov[3];
    struct model      *m;
    uint8_t           *buf;
    uint32_t           id;
    uint32_t          *lower;   /* Reads: completed[] at submission */
    uint32_t          *floor;   /* Flush: completed or submitted ids that must be stable */
    bool               busy;
};

static void fill_sectors(uint8_t *buf, uint64_t off, uint64_t len, uint32_t id) {
    for (uint64_t i = 0; i < len; i += 512U) {
        struct sector_tag t = { (off + i) / 512U, id, 0x5ec7095U };
        for (uint32_t k = 0; k < 512U; k += (uint32_t)sizeof(t)) memcpy(buf + i + k, &t, sizeof(t));
    }
}

/* Returns the id in a sector, 0 for zeros, UINT32_MAX for anything inconsistent. */
static uint32_t read_tag(const uint8_t *p, uint64_t sector) {
    struct sector_tag t;
    memcpy(&t, p, sizeof(t));
    for (uint32_t k = 0; k < 512U; k += (uint32_t)sizeof(t)) {
        if (memcmp(p + k, &t, sizeof(t)) != 0) return UINT32_MAX;
    }
    if (t.sector == 0U && t.id == 0U && t.magic == 0U) return 0U;
    return t.sector == sector && t.magic == 0x5ec7095U ? t.id : UINT32_MAX;
}

static bool acceptable_locked(const struct model *m, uint64_t sector, uint32_t got, uint32_t lower) {
    if (m->trimmed[sector] && m->trimmed[sector] >= lower) return true; /* Undefined until written again */
    if (got == 0U) return lower == 0U || m->zeroed[sector] >= lower;
    return got != UINT32_MAX && got >= lower && got <= m->submitted[sector];
}

static void stress_done(vphone_blkio_req_t *req, int status) {
    struct stress_req *r = req->user;
    struct model *m = r->m;
    CHECK(status == 0, "op %u at %llu+%llu failed: %s", req->op, req->offset, req->length, strerror(status));
    pthread_mutex_lock(&m->lock);
    uint64_t first = req->offset / 512U, n = req->length / 512U;
    if (req->op == VPHONE_BLKIO_READ) {
        for (uint64_t i = 0; i < n; i++) {
            uint32_t got = read_tag(r->buf + i * 512U, first + i);
            CHECK(acceptable_locked(m, first + i, got, r->lower[i]),
                  "sector %llu: read %u, newest completed at submit %u, newest submitted %u, zeroed %u", first + i, got,
                  r->lower[i], m->submitted[first + i], m->zeroed[first + i]);
        }
    } else if (req->op == VPHONE_BLKIO_FLUSH || (req->flags & VPHONE_BLKIO_F_FUA)) {
        bool fua = req->op != VPHONE_BLKIO_FLUSH;
        pthread_mutex_lock(&m->store->lock);
        for (uint64_t k = fua ? first : 0U; k < (fua ? first + n : m->sectors); k++) {
            uint32_t need = fua ? r->id : r->floor[k];
            uint32_t got = read_tag(m->store->stable + k * 512U, k);
            CHECK(acceptable_locked(m, k, got, need),
                  "after op %u flags %u id %u at %llu+%llu: sector %llu holds %u on stable storage (%u volatile), needs %u; "
                  "submitted %u completed %u zeroed %u trimmed %u", req->op, req->flags, r->id, first, n, k, got,
                  read_tag(m->store->vol + k * 512U, k), need, m->submitted[k], m->completed[k], m->zeroed[k], m->trimmed[k]);
        }
        pthread_mutex_unlock(&m->store->lock);
    }
    if (req->op == VPHONE_BLKIO_WRITE || req->op == VPHONE_BLKIO_WRITE_ZEROES || req->op == VPHONE_BLKIO_TRIM) {
        for (uint64_t k = first; k < first + n; k++) {
            if (m->completed[k] < r->id) m->completed[k] = r->id;
        }
    }
    r->busy = false;
    m->running--;
    pthread_cond_signal(&m->cond);
    pthread_mutex_unlock(&m->lock);
}

struct chaos { fake_server_t *a, *b; _Atomic bool stop; bool crash, failover, storage; pthread_t th; uint32_t kills; uint64_t seed; };

static void storage_set(fake_server_t *s, int err, uint32_t kinds) {
    atomic_store(&s->bad_read, kinds & 1U ? err : 0);
    atomic_store(&s->bad_write, kinds & 2U ? err : 0);
    atomic_store(&s->bad_flush, kinds & 4U ? err : 0);
    atomic_store(&s->bad_trim, kinds & 8U ? err : 0);
}

/* The storage behind one server or both fails in some way for a while. */
static void storage_chaos(struct chaos *c) {
    uint64_t r = c->seed >> 24;
    int err = r & 1U ? 5 : 108;
    storage_set(c->a, err, (uint32_t)(r >> 1) & 15U);
    storage_set(c->b, err, (r >> 5) % 4U ? 0U : (uint32_t)(r >> 8) & 15U);
    usleep((useconds_t)((r >> 12) % 20000U));
    storage_set(c->a, 0, 0U);
    storage_set(c->b, 0, 0U);
    fake_server_t *t = c->a;
    c->a = c->b;
    c->b = t;
}

static void *chaos_main(void *arg) {
    struct chaos *c = arg;
    fake_server_t *live = c->a, *idle = c->b;
    while (!atomic_load(&c->stop)) {
        c->seed = c->seed * 6364136223846793005ULL + 1442695040888963407ULL;
        usleep((useconds_t)(3000U + (c->seed >> 40) % 25000U) * (c->failover || c->storage ? 10U : 1U));
        if (c->storage) {
            storage_chaos(c);
            continue;
        }
        if (c->failover) {
            fake_server_kill(live, c->crash, true);
            fake_server_revive(idle);
            fake_server_t *t = live;
            live = idle;
            idle = t;
        } else {
            fake_server_kill(live, c->crash, false);
        }
        c->kills++;
    }
    return NULL;
}

static void model_init(struct model *m, fake_store_t *st, uint64_t size) {
    memset(m, 0, sizeof(*m));
    pthread_mutex_init(&m->lock, NULL);
    pthread_cond_init(&m->cond, NULL);
    m->sectors = size / 512U;
    m->submitted = calloc(m->sectors, 4U);
    m->completed = calloc(m->sectors, 4U);
    m->zeroed = calloc(m->sectors, 4U);
    m->trimmed = calloc(m->sectors, 4U);
    m->store = st;
    m->next_id = 1U;
}

static void model_free(struct model *m) {
    free(m->submitted);
    free(m->completed);
    free(m->zeroed);
    free(m->trimmed);
}

static void run_stress(struct model *m, vphone_blkio_t *e, uint32_t ops, uint64_t size) {
    static struct stress_req reqs[STRESS_SLOTS];
    uint64_t hot = (rng() % (size / 2U)) & ~4095ULL;
    uint64_t seq_pos = 0;
    for (uint32_t i = 0; i < STRESS_SLOTS; i++) {
        struct stress_req *r = &reqs[i];
        if (!r->buf) {
            r->buf = malloc(1U << 20);
            r->lower = malloc((1U << 20) / 512U * 4U);
            r->floor = malloc((size / 512U + 1U) * 4U);
        }
        r->m = m;
    }
    for (uint32_t done = 0; done < ops; done++) {
        pthread_mutex_lock(&m->lock);
        struct stress_req *r = NULL;
        while (!r) {
            for (uint32_t i = 0; i < STRESS_SLOTS && !r; i++) if (!reqs[i].busy) r = &reqs[i];
            if (!r) pthread_cond_wait(&m->cond, &m->lock);
        }
        uint32_t dice = (uint32_t)(rng() % 100U);
        uint8_t op = dice < 48U ? VPHONE_BLKIO_READ : dice < 86U ? VPHONE_BLKIO_WRITE : dice < 90U ? VPHONE_BLKIO_FLUSH
                   : dice < 93U ? VPHONE_BLKIO_BARRIER : dice < 96U ? VPHONE_BLKIO_TRIM : VPHONE_BLKIO_WRITE_ZEROES;
        if (dice < g_more_trims) op = VPHONE_BLKIO_TRIM;
        static const uint32_t k_len[] = { 512U, 1024U, 4096U, 4096U, 4096U, 8192U, 16384U, 65536U, 131072U, 300U * 1024U };
        uint64_t len = k_len[rng() % 10U];
        uint64_t off;
        if (rng() % 4U == 0U) { /* A sequential stream, to bring read-ahead in */
            len = len < 4096U ? 4096U : len;
            if (seq_pos + len > size) seq_pos = 0;
            off = seq_pos;
            seq_pos += len;
        } else if (rng() % 3U) { /* A small region, for overlaps */
            off = (hot + rng() % (512U * 1024U)) & ~511ULL;
        } else {
            off = rng() % size & ~511ULL;
        }
        if (op == VPHONE_BLKIO_TRIM) {
            off &= ~4095ULL;
            len = (len + 4095U) & ~4095ULL;
        }
        if (off + len > size) off = (size - len) & (op == VPHONE_BLKIO_TRIM ? ~4095ULL : ~511ULL);
        if (op == VPHONE_BLKIO_FLUSH || op == VPHONE_BLKIO_BARRIER) off = len = 0;
        r->req = (vphone_blkio_req_t){ .op = op, .offset = off, .length = len, .iov = r->iov, .iovcnt = 3,
                                       .done = stress_done, .user = r };
        uint32_t cut = len > 1024U ? 512U + (uint32_t)(rng() % (len / 2U)) : 0U, cut2 = cut / 3U;
        r->iov[0] = (struct iovec){ r->buf, cut2 };
        r->iov[1] = (struct iovec){ r->buf + cut2, cut - cut2 };
        r->iov[2] = (struct iovec){ r->buf + cut, (size_t)len - cut };
        r->id = 0;
        uint64_t first = off / 512U, n = len / 512U;
        if (op == VPHONE_BLKIO_READ) {
            memset(r->buf, 0xee, (size_t)len);
            memcpy(r->lower, &m->completed[first], n * 4U);
        } else if (op == VPHONE_BLKIO_FLUSH) {
            memcpy(r->floor, m->submitted, m->sectors * 4U);
        } else if (op != VPHONE_BLKIO_BARRIER) {
            r->id = m->next_id++;
            if (op != VPHONE_BLKIO_TRIM && rng() % 8U == 0U) r->req.flags = VPHONE_BLKIO_F_FUA;
            if (op == VPHONE_BLKIO_WRITE) fill_sectors(r->buf, off, len, r->id);
            for (uint64_t k = first; k < first + n; k++) {
                m->submitted[k] = r->id;
                if (op == VPHONE_BLKIO_WRITE_ZEROES) m->zeroed[k] = r->id;
                if (op == VPHONE_BLKIO_TRIM) m->trimmed[k] = r->id;
            }
        }
        r->busy = true;
        m->running++;
        pthread_mutex_unlock(&m->lock);
        vphone_blkio_submit(e, &r->req);
        if (rng() % 4U) vphone_blkio_kick(e);
        if (rng() % 64U == 0U) {
            vphone_blkio_kick(e);
            usleep((useconds_t)(rng() % 2000U));
        }
        /* Holding back kicks is fine only while more submissions follow. */
        pthread_mutex_lock(&m->lock);
        bool full = m->running == STRESS_SLOTS;
        pthread_mutex_unlock(&m->lock);
        if (full) vphone_blkio_kick(e);
    }
    vphone_blkio_kick(e);
    pthread_mutex_lock(&m->lock);
    while (m->running) pthread_cond_wait(&m->cond, &m->lock);
    pthread_mutex_unlock(&m->lock);
}

/* After a clean close the server must hold the newest write of every sector, durably. */
static void check_final(const struct model *m) {
    for (uint64_t k = 0; k < m->sectors; k++) {
        uint32_t want = m->submitted[k], got = read_tag(m->store->stable + k * 512U, k);
        if (m->trimmed[k] == want && want) continue;
        if (m->zeroed[k] == want) want = 0U;
        CHECK(got == want, "final: sector %llu holds %u, expected %u", k, got, want);
    }
}

enum { F_WB = 1, F_RAM = 2, F_FILE = 4, F_RA = 8, F_ALL = 15 };
enum { FAULT_NONE, FAULT_DROP, FAULT_CRASH, FAULT_FAILOVER, FAULT_STORAGE, FAULT_KINDS };

static uint32_t g_inject_us;

static void stress_once(uint32_t features, int fault, uint32_t conns, uint16_t server_flags, uint32_t ops) {
    fake_store_t st;
    fake_store_init(&st, STRESS_DISK);
    st.rng ^= rng();
    fake_server_t *a = fake_server_start(&st, tmp_path("a.sock"), server_flags, 300U);
    fake_server_t *b = fake_server_start(&st, tmp_path("b.sock"), server_flags, 300U);
    extern bool g_structured_stress;
    atomic_store(&a->structured_reply, g_structured_stress);
    atomic_store(&b->structured_reply, g_structured_stress);
    if (fault == FAULT_FAILOVER) fake_server_kill(b, false, true);
    char url[600];
    bool two = fault == FAULT_FAILOVER || fault == FAULT_STORAGE;
    snprintf(url, sizeof(url), "%s%s%s", a->url, two ? "," : "", two ? b->url : "");
    const char *cache = tmp_path("stress.cache");
    (void)unlink(cache);
    vphone_blkio_options_t o = {
        .nbd_connections = conns, .no_write_behind = !(features & F_WB), .write_buffer_kb = 768U,
        .no_memory_cache = !(features & F_RAM), .memory_cache_kb = 1024U, .cache_path = (features & F_FILE) ? cache : NULL,
        .cache_mb = 3U, .volume_epoch = "1", .no_read_ahead = !(features & F_RA), .read_ahead_kb = 256U,
        .inject_read_us = g_inject_us, .inject_write_us = g_inject_us * 2U,
    };
    atomic_store(&g_slow_cache, (rng() & 1U) != 0U);
    struct model m;
    model_init(&m, &st, STRESS_DISK);
    struct chaos ch = { .a = a, .b = b, .storage = fault == FAULT_STORAGE, .crash = fault >= FAULT_CRASH, .failover = fault == FAULT_FAILOVER, .seed = rng() };
    vphone_blkio_stats_t s1 = { 0 }, s2 = { 0 };
    for (int round = 0; round < 2; round++) { /* The second round starts on the cache of the first */
        vphone_blkio_t *e = open_engine(url, &o);
        CHECK(vphone_blkio_size(e) == STRESS_DISK, "size %llu", vphone_blkio_size(e));
        if (round == 1 && (features & F_FILE)) CHECK(stats(e).cache_warm, "cache not reused after a clean close");
        atomic_store(&ch.stop, false);
        if (fault) pthread_create(&ch.th, NULL, chaos_main, &ch);
        run_stress(&m, e, ops / 2U, STRESS_DISK);
        if (fault) {
            atomic_store(&ch.stop, true);
            pthread_join(ch.th, NULL);
            fake_server_revive(a);
            fake_server_revive(b);
        }
        *(round ? &s2 : &s1) = stats(e);
        int rc = vphone_blkio_close(e);
        CHECK(rc == 0, "close: %s", strerror(rc));
        check_final(&m);
    }
    CHECK(st.overlaps == 0U, "%llu overlapping writes were in flight together", st.overlaps);
    if (fault) CHECK(ch.kills < 4U || s1.reconnects + s2.reconnects > 0U, "no reconnect despite %u kills", ch.kills);
    if (getenv("BLKIO_VERBOSE")) {
        printf("    f=%x fault=%d conns=%u kills=%u reconnects=%llu replayed=%llu stalls=%llu be_rd=%llu be_wr=%llu "
               "be_fl=%llu hit=%.0f%% ra=%llu\n", features, fault, conns, ch.kills, s1.reconnects + s2.reconnects,
               s1.replayed_writes + s2.replayed_writes, s1.write_stalls + s2.write_stalls, s1.backend_reads + s2.backend_reads,
               s1.backend_writes + s2.backend_writes, s1.backend_flushes + s2.backend_flushes,
               100.0 * (double)(s1.read_hit_bytes + s2.read_hit_bytes) / (double)(s1.read_bytes + s2.read_bytes + 1U),
               s1.read_ahead_chunks + s2.read_ahead_chunks);
    }
    atomic_store(&g_slow_cache, false);
    fake_server_stop(a);
    fake_server_stop(b);
    fake_store_free(&st);
    model_free(&m);
}

static uint32_t stress_ops(void) {
    const char *v = getenv("BLKIO_OPS");
    return v ? (uint32_t)atoi(v) : 1600U;
}

static void test_stress_features(void) {
    for (uint32_t f = 0; f <= F_ALL; f++) stress_once(f, FAULT_NONE, 1U, FAKE_FLAGS_ALL, stress_ops());
}

static void test_stress_drop(void) {
    for (uint32_t f = 0; f <= F_ALL; f++) stress_once(f, FAULT_DROP, 1U, FAKE_FLAGS_ALL, stress_ops());
}

static void test_stress_crash(void) {
    for (uint32_t f = 0; f <= F_ALL; f++) stress_once(f, FAULT_CRASH, 1U, FAKE_FLAGS_ALL, stress_ops());
}

/* Injected latency keeps answers waiting, so that many outlive the session they came from. */
static void test_stress_late_answers(void) {
    g_inject_us = 1500U;
    for (uint32_t f = 0; f <= F_ALL; f += 3U) stress_once(f, FAULT_CRASH, 1U, FAKE_FLAGS_ALL, stress_ops() / 2U);
    g_inject_us = 0U;
}

static void test_stress_trims(void) {
    g_more_trims = 30U;
    for (int fault = FAULT_NONE; fault <= FAULT_CRASH; fault++) {
        for (uint32_t f = 0; f <= F_ALL; f += 5U) stress_once(f, fault, 1U + f % 2U, FAKE_FLAGS_ALL, stress_ops());
    }
    g_more_trims = 0U;
}

static void test_stress_failover(void) {
    for (uint32_t f = 0; f <= F_ALL; f += 5U) stress_once(f, FAULT_FAILOVER, 1U, FAKE_FLAGS_ALL, stress_ops());
}

static void test_stress_storage_errors(void) {
    for (uint32_t f = 0; f <= F_ALL; f++) stress_once(f, FAULT_STORAGE, 1U + f % 3U, FAKE_FLAGS_ALL, stress_ops());
    g_inject_us = 1500U; /* Answers that outlive their session */
    for (uint32_t f = 0; f <= F_ALL; f += 5U) stress_once(f, FAULT_STORAGE, 1U, FAKE_FLAGS_ALL, stress_ops() / 2U);
    g_inject_us = 0U;
}

static void test_stress_multi_conn(void) {
    for (int fault = 0; fault < FAULT_KINDS; fault++) {
        stress_once(F_ALL, fault, 3U, FAKE_FLAGS_ALL, stress_ops());
        stress_once(0U, fault, 3U, FAKE_FLAGS_ALL, stress_ops());
    }
}

static void test_stress_server_flags(void) {
    /* Without FUA, TRIM, WRITE_ZEROES and multi-connection in turn. */
    static const uint16_t k_without[] = { 8U, 32U, 64U, 8U | 32U | 64U | 256U };
    for (uint32_t i = 0; i < 4U; i++) {
        for (int fault = FAULT_NONE; fault <= FAULT_CRASH; fault += 2) {
            stress_once(F_ALL, fault, 2U, (uint16_t)(FAKE_FLAGS_ALL & ~k_without[i]), stress_ops());
            stress_once(F_RAM, fault, 2U, (uint16_t)(FAKE_FLAGS_ALL & ~k_without[i]), stress_ops());
        }
    }
}

/* ---- Flush ---- */

static void test_flush_survives_server_crash(void) {
    for (int round = 0; round < 8; round++) {
        fake_store_t st;
        fake_store_init(&st, 4U << 20);
        st.rng ^= rng();
        fake_server_t *s = fake_server_start(&st, tmp_path("f.sock"), FAKE_FLAGS_ALL, 400U);
        vphone_blkio_options_t o = { .reconnect_timeout_s = 1U };
        vphone_blkio_t *e = open_engine(s->url, &o);
        static uint8_t buf[64][4096];
        struct sync *w[64];
        for (uint32_t i = 0; i < 64U; i++) {
            pattern(buf[i], i * 4096U * 7U, 4096U, i);
            w[i] = start(e, VPHONE_BLKIO_WRITE, 0, i * 4096U * 7U, buf[i], 4096U);
        }
        CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush failed");
        fake_server_kill(s, true, true); /* Everything unflushed is gone, and the server stays down */
        for (uint32_t i = 0; i < 64U; i++) {
            CHECK(finish(w[i]) == 0, "write %u failed", i);
            CHECK(has_pattern(st.stable + i * 4096U * 7U, i * 4096U * 7U, 4096U, i), "write %u lost after flush", i);
        }
        (void)vphone_blkio_close(e);
        fake_server_stop(s);
        fake_store_free(&st);
    }
}

static void test_flush_waits(void) {
    fake_store_t st;
    fake_store_init(&st, 4U << 20);
    fake_server_t *s = fake_server_start(&st, tmp_path("f.sock"), FAKE_FLAGS_ALL, 0U);
    vphone_blkio_options_t o = { .io_timeout_s = 1U };
    vphone_blkio_t *e = open_engine(s->url, &o);
    static uint8_t buf[4096];
    atomic_store(&s->mode, FAKE_HANG);
    struct sync *w = start(e, VPHONE_BLKIO_WRITE, 0, 0, buf, sizeof(buf));
    CHECK(finish(w) == 0, "a buffered write must complete without the server");
    struct sync *f = start(e, VPHONE_BLKIO_FLUSH, 0, 0, NULL, 0);
    usleep(300000);
    CHECK(!is_done(f), "flush completed while the server had not answered the write");
    atomic_store(&s->mode, FAKE_OK); /* The silent connection times out, the next one answers */
    CHECK(finish(f) == 0, "flush failed");
    CHECK(stats(e).reconnects == 1U, "reconnects %llu", stats(e).reconnects);
    CHECK(vphone_blkio_close(e) == 0, "close failed");
    fake_server_stop(s);
    fake_store_free(&st);
}

/* ---- Barriers ---- */

#define BAR_IDS 4000U
struct barrier_ctx {
    uint32_t submitted[BAR_IDS];  /* Writes per epoch */
    uint32_t durable[BAR_IDS];
    uint8_t  pending[BAR_IDS], is_durable[BAR_IDS];
    uint32_t epoch_of[BAR_IDS];
    uint32_t violations, seen, trims;
    fake_store_t *st;
};

static void barrier_check(struct barrier_ctx *b, uint64_t k) {
    for (uint32_t ep = 0; ep < b->epoch_of[k]; ep++) {
        if (b->durable[ep] != b->submitted[ep]) { b->violations++; break; }
    }
}

/* Each write goes to its own 4 KiB block and carries its epoch. */
static void barrier_on_write(void *ctx, uint64_t off, uint32_t len, const uint8_t *data) {
    struct barrier_ctx *b = ctx;
    (void)data;
    for (uint64_t k = off / 4096U; k < (off + len) / 4096U; k++) {
        barrier_check(b, k);
        b->pending[k] = 1;
        b->seen++;
    }
}

/* So does each trim, but no epoch waits for it. */
static void barrier_on_trim(void *ctx, uint64_t off, uint32_t len) {
    (void)len;
    barrier_check(ctx, off / 4096U);
    ((struct barrier_ctx *)ctx)->trims++;
}

static void barrier_on_flush(void *ctx) {
    struct barrier_ctx *b = ctx;
    for (uint32_t k = 0; k < BAR_IDS; k++) {
        if (b->pending[k] && !b->is_durable[k]) {
            b->is_durable[k] = 1;
            b->durable[b->epoch_of[k]]++;
        }
    }
}

static void barrier_run(int fault, bool write_behind) {
    fake_store_t st;
    fake_store_init(&st, BAR_IDS * 4096U);
    st.rng ^= rng();
    struct barrier_ctx *b = calloc(1, sizeof(*b));
    b->st = &st;
    st.ctx = b;
    st.on_write = barrier_on_write;
    st.on_trim = barrier_on_trim;
    st.on_flush = barrier_on_flush;
    fake_server_t *s = fake_server_start(&st, tmp_path("b.sock"), FAKE_FLAGS_ALL, 200U);
    vphone_blkio_options_t o = { .no_write_behind = !write_behind, .nbd_connections = 2U };
    vphone_blkio_t *e = open_engine(s->url, &o);
    struct chaos ch = { .a = s, .crash = true, .seed = rng() };
    if (fault) pthread_create(&ch.th, NULL, chaos_main, &ch);
    uint32_t epoch = 0, trims = 0;
    static uint8_t buf[4096];
    struct sync *w[BAR_IDS];
    for (uint32_t i = 0; i < BAR_IDS / 4U; i++) {
        pthread_mutex_lock(&st.lock);
        b->epoch_of[i] = epoch;
        b->submitted[epoch]++;
        pthread_mutex_unlock(&st.lock);
        w[i] = start(e, VPHONE_BLKIO_WRITE, 0, i * 4096U, buf, 4096U);
        if (rng() % 12U == 0U) {
            struct sync *x = start(e, VPHONE_BLKIO_BARRIER, 0, 0, NULL, 0);
            CHECK(is_done(x), "a barrier must not wait for the server");
            epoch++;
        }
        if (rng() % 4U == 0U) {
            uint32_t k = BAR_IDS / 2U + trims++;
            pthread_mutex_lock(&st.lock);
            b->epoch_of[k] = epoch;
            pthread_mutex_unlock(&st.lock);
            (void)start(e, VPHONE_BLKIO_TRIM, 0, k * 4096U, NULL, 4096U);
        }
    }
    for (uint32_t i = 0; i < BAR_IDS / 4U; i++) CHECK(finish(w[i]) == 0, "write failed");
    if (fault) {
        atomic_store(&ch.stop, true);
        pthread_join(ch.th, NULL);
    }
    CHECK(vphone_blkio_close(e) == 0, "close failed");
    CHECK(b->seen >= BAR_IDS / 4U, "server saw %u writes", b->seen);
    CHECK(b->trims >= trims, "server saw %u of %u trims", b->trims, trims);
    CHECK(b->violations == 0U, "%u writes and trims reached the server before an earlier epoch was durable", b->violations);
    fake_server_stop(s);
    fake_store_free(&st);
    free(b);
}

static void test_barrier_order(void) {
    barrier_run(0, true);
    barrier_run(0, false);
    barrier_run(1, true);
    barrier_run(1, false);
}

static void test_barrier_is_flush(void) {
    fake_store_t st;
    fake_store_init(&st, 1U << 20);
    fake_server_t *s = fake_server_start(&st, tmp_path("b.sock"), FAKE_FLAGS_ALL, 100U);
    vphone_blkio_options_t o = { .barrier_is_flush = true };
    vphone_blkio_t *e = open_engine(s->url, &o);
    static uint8_t buf[4096];
    pattern(buf, 8192U, 4096U, 3U);
    CHECK(io(e, VPHONE_BLKIO_WRITE, 8192U, buf, 4096U) == 0, "write");
    CHECK(io(e, VPHONE_BLKIO_BARRIER, 0, NULL, 0) == 0, "barrier");
    pthread_mutex_lock(&st.lock);
    CHECK(has_pattern(st.stable + 8192U, 8192U, 4096U, 3U), "barrier returned before the write was durable");
    pthread_mutex_unlock(&st.lock);
    CHECK(vphone_blkio_close(e) == 0, "close");
    fake_server_stop(s);
    fake_store_free(&st);
}

/* ---- Trims ---- */

#define TRIMS 3000U

static uint64_t store_count(fake_store_t *st, const uint64_t *counter) {
    pthread_mutex_lock(&st->lock);
    uint64_t v = *counter;
    pthread_mutex_unlock(&st->lock);
    return v;
}

static bool on_stable(fake_store_t *st, uint64_t off, uint32_t len, uint32_t tag) {
    pthread_mutex_lock(&st->lock);
    bool ok = has_pattern(st->stable + off, off, len, tag);
    pthread_mutex_unlock(&st->lock);
    return ok;
}

static void start_trims(vphone_blkio_t *e, uint64_t off, uint32_t n) {
    for (uint32_t i = 0; i < n; i++) (void)start(e, VPHONE_BLKIO_TRIM, 0, off + i * 8192ULL, NULL, 4096U);
}

static void test_flush_passes_trims(void) {
    fake_store_t st;
    fake_store_init(&st, 32U << 20);
    fake_server_t *s = fake_server_start(&st, tmp_path("t.sock"), FAKE_FLAGS_ALL, 100U);
    vphone_blkio_t *e = open_engine(s->url, NULL);
    static uint8_t buf[4096];
    atomic_store(&s->hold_trims, true);
    start_trims(e, 1U << 20, TRIMS);
    for (uint32_t i = 0; i < 8U; i++) {
        pattern(buf, i * 4096U, 4096U, i + 1U);
        CHECK(io(e, VPHONE_BLKIO_WRITE, i * 4096U, buf, 4096U) == 0, "write");
        CHECK(io(e, i & 1U ? VPHONE_BLKIO_FLUSH : VPHONE_BLKIO_BARRIER, 0, NULL, 0) == 0, "barrier or flush");
        if (i & 1U) CHECK(on_stable(&st, (i - 1U) * 4096U, 4096U, i) && on_stable(&st, i * 4096U, 4096U, i + 1U), "write %u", i);
    }
    CHECK(store_count(&st, &st.trims) == 0U && stats(e).buffered_bytes >= TRIMS * 512U, "the trims are gone already");

    /* A write into a trimmed range, and a flush behind it, wait for that trim alone. */
    uint64_t last = (1U << 20) + (TRIMS - 1U) * 8192ULL;
    pattern(buf, last, 4096U, 99U);
    CHECK(io(e, VPHONE_BLKIO_WRITE, last, buf, 4096U) == 0, "write");
    struct sync *f = start(e, VPHONE_BLKIO_FLUSH, 0, 0, NULL, 0);
    usleep(50000);
    CHECK(!is_done(f), "flush did not wait for a write that waits for a trim");
    atomic_store(&s->hold_trims, false);
    CHECK(finish(f) == 0 && on_stable(&st, last, 4096U, 99U), "flush");
    uint64_t done = store_count(&st, &st.trims);
    CHECK(done < TRIMS / 2U, "%llu trims went ahead of the one a write waited for", done);
    CHECK(vphone_blkio_close(e) == 0, "close");
    CHECK(st.trims == TRIMS && st.overlaps == 0U, "%llu trims, %llu overlaps", st.trims, st.overlaps);
    CHECK(on_stable(&st, last, 4096U, 99U), "wiped by its trim");
    fake_server_stop(s);
    fake_store_free(&st);
}

/* More trims than the buffer has room for. */
static void test_trims_fill_the_buffer(void) {
    fake_store_t st;
    fake_store_init(&st, 32U << 20);
    fake_server_t *s = fake_server_start(&st, tmp_path("t.sock"), FAKE_FLAGS_ALL, 0U);
    vphone_blkio_options_t o = { .write_buffer_kb = 256U };
    vphone_blkio_t *e = open_engine(s->url, &o);
    static uint8_t buf[65536];
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush");
    atomic_store(&s->hold_trims, true);
    start_trims(e, 1U << 20, TRIMS);
    struct sync *f = start(e, VPHONE_BLKIO_FLUSH, 0, 0, NULL, 0);
    CHECK(done_within(f, 1000U) && f->status == 0, "flush waits for trims that wait for room");
    pattern(buf, 0, sizeof(buf), 1U);
    struct sync *w = start(e, VPHONE_BLKIO_WRITE, 0, 0, buf, sizeof(buf));
    f = start(e, VPHONE_BLKIO_FLUSH, 0, 0, NULL, 0);
    usleep(20000);
    CHECK(!is_done(w) && !is_done(f), "a write went past the limit of the buffer");
    atomic_store(&s->hold_trims, false);
    CHECK(finish(w) == 0 && finish(f) == 0 && on_stable(&st, 0, sizeof(buf), 1U), "write behind the trims");
    CHECK(stats(e).peak_buffered_bytes <= 256U * 1024U, "buffer grew to %llu", stats(e).peak_buffered_bytes);
    CHECK(vphone_blkio_close(e) == 0 && st.trims == TRIMS, "close, %llu trims", st.trims);
    fake_server_stop(s);
    fake_store_free(&st);
}

/* The trim's connection goes away: before and after it was carried out, before and after a flush
 * that did not wait for it. The write behind it must survive in every case. */
static void test_trim_order_across_reconnect(void) {
    for (uint32_t round = 0; round < 24U; round++) {
        bool flush_first = round & 1U, crash = round & 2U;
        fake_store_t st;
        fake_store_init(&st, (1ULL << 30) + (1U << 20));
        st.rng ^= rng();
        fake_server_t *s = fake_server_start(&st, tmp_path("t.sock"), FAKE_FLAGS_ALL, 100U);
        vphone_blkio_options_t o = { .no_memory_cache = (round & 4U) != 0U, .nbd_connections = 1U + (round >> 3 & 1U) };
        vphone_blkio_t *e = open_engine(s->url, &o);
        /* Across a chunk border and across the border between two trim buckets. */
        const uint64_t trim = (1ULL << 30) - 65536U, len = 131072U, in[2] = { (1ULL << 30) + 4096U, trim + 8192U };
        static uint8_t buf[131072], r[4096];
        pattern(buf, trim, sizeof(buf), 1U);
        CHECK(io(e, VPHONE_BLKIO_WRITE, trim, buf, len) == 0 && io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "old data");
        atomic_store(&s->hold_trims, true);
        CHECK(io(e, VPHONE_BLKIO_TRIM, trim, NULL, len) == 0, "trim");
        if (flush_first) {
            pattern(buf, 0, 4096U, 2U);
            CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == 0 && io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush");
            CHECK(on_stable(&st, 0, 4096U, 2U) && store_count(&st, &st.trims) == 0U, "flush waited for the trim");
            fake_server_kill(s, crash, false);
        }
        uint64_t writes = store_count(&st, &st.writes);
        for (uint32_t i = 0; i < 2U; i++) {
            pattern(buf, in[i], 4096U, 3U + i);
            CHECK(io(e, VPHONE_BLKIO_WRITE, in[i], buf, 4096U) == 0, "write");
        }
        struct sync *f = start(e, VPHONE_BLKIO_FLUSH, 0, 0, NULL, 0);
        usleep(10000);
        for (uint32_t i = 0; i < 2U; i++) {
            fake_server_kill(s, crash, false); /* A coin decides whether the trim was carried out */
            usleep((useconds_t)(rng() % 20000U));
            CHECK(store_count(&st, &st.writes) == writes, "a write overtook the trim before it");
            CHECK(io(e, VPHONE_BLKIO_READ, in[i], r, 4096U) == 0 && has_pattern(r, in[i], 4096U, 3U + i), "read");
        }
        CHECK(!is_done(f), "flush done before the writes");
        atomic_store(&s->hold_trims, false);
        if (round & 16U) fake_server_kill(s, crash, false);
        CHECK(finish(f) == 0, "flush");
        for (uint32_t i = 0; i < 2U; i++) CHECK(on_stable(&st, in[i], 4096U, 3U + i), "round %u: write %u wiped by a trim", round, i);
        CHECK(!flush_first || on_stable(&st, 0, 4096U, 2U), "flushed write lost");
        CHECK(vphone_blkio_close(e) == 0, "close");
        CHECK(on_stable(&st, in[0], 4096U, 3U) && on_stable(&st, in[1], 4096U, 4U), "round %u: wiped later", round);
        CHECK(st.trims >= 1U && st.overlaps == 0U, "%llu trims, %llu overlaps", st.trims, st.overlaps);
        fake_server_stop(s);
        fake_store_free(&st);
    }
}

enum { CLOSE_ANSWERED, CLOSE_OUTAGE, CLOSE_LOST, CLOSE_KINDS };
struct close_plan { fake_server_t *s; int kind; };

static void *close_main(void *arg) {
    struct close_plan *p = arg;
    if (p->kind == CLOSE_LOST) usleep(200000); /* After the last flush: that one has to succeed */
    if (p->kind != CLOSE_ANSWERED) fake_server_kill(p->s, false, true);
    if (p->kind == CLOSE_LOST) return NULL;
    usleep(300000);
    atomic_store(&p->s->hold_trims, false);
    fake_server_revive(p->s);
    return NULL;
}

static void test_close_waits_for_trims(void) {
    fake_store_t st;
    fake_store_init(&st, 4U << 20);
    fake_server_t *s = fake_server_start(&st, tmp_path("t.sock"), FAKE_FLAGS_ALL, 0U);
    for (int kind = 0; kind < CLOSE_KINDS; kind++) {
        vphone_blkio_options_t o = { .reconnect_timeout_s = kind == CLOSE_LOST ? 1U : 20U };
        vphone_blkio_t *e = open_engine(s->url, &o);
        static uint8_t buf[4096];
        pattern(buf, 0, 4096U, 1U + (uint32_t)kind);
        atomic_store(&s->hold_trims, true);
        uint64_t before = store_count(&st, &st.trims);
        start_trims(e, 1U << 20, 100U);
        CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == 0 && io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "write");
        struct close_plan p = { s, kind };
        pthread_t th;
        pthread_create(&th, NULL, close_main, &p);
        uint64_t t0 = ms_now();
        /* When the server never comes back for them, nothing is lost but the hint. */
        CHECK(vphone_blkio_close(e) == 0, "close %d: unfinished trims reported as data loss", kind);
        CHECK(ms_now() - t0 >= 250U, "close %d did not wait", kind);
        pthread_join(th, NULL);
        CHECK(kind == CLOSE_LOST || st.trims >= before + 100U, "close %d: %llu of 100 trims", kind, st.trims - before);
        CHECK(on_stable(&st, 0, 4096U, 1U + (uint32_t)kind), "write lost");
        fake_server_revive(s);
    }
    fake_server_stop(s);
    fake_store_free(&st);
}

/* With write-through a trim carries its request until the server answers. */
static void test_trims_end_with_the_engine(void) {
    fake_store_t st;
    fake_store_init(&st, 1U << 20);
    fake_server_t *s = fake_server_start(&st, tmp_path("t.sock"), FAKE_FLAGS_ALL, 0U);
    vphone_blkio_options_t o = { .reconnect_timeout_s = 1U, .no_write_behind = true };
    vphone_blkio_t *e = open_engine(s->url, &o);
    atomic_store(&s->hold_trims, true);
    struct sync *t[20];
    for (uint32_t i = 0; i < 20U; i++) t[i] = start(e, VPHONE_BLKIO_TRIM, 0, i * 4096U, NULL, 4096U);
    usleep(20000);
    for (uint32_t i = 0; i < 20U; i++) CHECK(!is_done(t[i]), "trim %u done without an answer", i);
    fake_server_kill(s, false, true);
    for (uint32_t i = 0; i < 20U; i++) CHECK(finish(t[i]) != 0, "trim %u succeeded without a server", i);
    CHECK(stats(e).failed && stats(e).lost_bytes == 0U, "lost %llu", stats(e).lost_bytes);
    CHECK(vphone_blkio_close(e) != 0, "close");
    fake_server_stop(s);
    fake_store_free(&st);
}

/* ---- Lost connections ---- */

static void test_acked_but_unflushed_is_replayed(void) {
    /* The server answers the write, then loses it in a crash before any flush. */
    fake_store_t st;
    fake_store_init(&st, 1U << 20);
    fake_server_t *s = fake_server_start(&st, tmp_path("r.sock"), FAKE_FLAGS_ALL, 0U);
    vphone_blkio_options_t o = { .no_write_behind = true };
    vphone_blkio_t *e = open_engine(s->url, &o);
    static uint8_t buf[4096];
    for (uint32_t i = 0; i < 32U; i++) {
        pattern(buf, i * 8192U, 4096U, i + 1U);
        CHECK(io(e, VPHONE_BLKIO_WRITE, i * 8192U, buf, 4096U) == 0, "write");
    }
    CHECK(stats(e).flushes == 0U && st.flushes == 0U, "unexpected flush");
    fake_server_kill(s, false, true);
    pthread_mutex_lock(&st.lock);
    memcpy(st.vol, st.stable, st.size); /* Nothing survived */
    memset(st.dirty, 0, st.size / 512U);
    pthread_mutex_unlock(&st.lock);
    fake_server_revive(s);
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush");
    for (uint32_t i = 0; i < 32U; i++) {
        CHECK(has_pattern(st.stable + i * 8192U, i * 8192U, 4096U, i + 1U), "answered write %u lost by the crash", i);
    }
    CHECK(vphone_blkio_close(e) == 0, "close");
    fake_server_stop(s);
    fake_store_free(&st);
}

static void test_outage_gives_up(void) {
    fake_store_t st;
    fake_store_init(&st, 1U << 20);
    fake_server_t *s = fake_server_start(&st, tmp_path("o.sock"), FAKE_FLAGS_ALL, 0U);
    vphone_blkio_options_t o = { .reconnect_timeout_s = 1U, .no_memory_cache = true, .cache_path = tmp_path("o.cache"),
                                 .cache_mb = 1U, .volume_epoch = "7" };
    (void)unlink(o.cache_path);
    vphone_blkio_t *e = open_engine(s->url, &o);
    static uint8_t buf[8192], rbuf[8192];
    CHECK(io(e, VPHONE_BLKIO_READ, 0, rbuf, 4096U) == 0, "read");
    fake_server_kill(s, false, true);
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == 0, "a buffered write must not notice an outage");
    uint64_t t0 = ms_now();
    struct sync *r = start(e, VPHONE_BLKIO_READ, 0, 512U * 1024U, rbuf, 4096U);
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) != 0, "flush succeeded without a server");
    uint64_t dt = ms_now() - t0;
    CHECK(dt >= 700U && dt < 4000U, "gave up after %llu ms", dt);
    CHECK(finish(r) != 0, "read succeeded without a server");
    fake_server_revive(s); /* Too late: an acknowledged write is lost, so the disk stays failed */
    usleep(100000);
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) != 0, "write accepted after the failure");
    CHECK(io(e, VPHONE_BLKIO_READ, 0, rbuf, 4096U) != 0, "read accepted after the failure");
    CHECK(stats(e).lost_bytes == 4096U, "lost %llu", stats(e).lost_bytes);
    CHECK(vphone_blkio_close(e) != 0, "close reported success");
    o.reconnect_timeout_s = 0U;
    e = open_engine(s->url, &o);
    CHECK(!stats(e).cache_warm, "cache trusted after a failed run");
    CHECK(vphone_blkio_close(e) == 0, "close");
    fake_server_stop(s);
    fake_store_free(&st);
}

static void *revive_later(void *arg) {
    usleep(400000);
    fake_server_revive(arg);
    return NULL;
}

static void test_close_during_outage(void) {
    fake_store_t st;
    fake_store_init(&st, 1U << 20);
    fake_server_t *s = fake_server_start(&st, tmp_path("o.sock"), FAKE_FLAGS_ALL, 0U);
    vphone_blkio_options_t o = { .reconnect_timeout_s = 20U };
    vphone_blkio_t *e = open_engine(s->url, &o);
    static uint8_t buf[4096];
    pattern(buf, 0, 4096U, 9U);
    fake_server_kill(s, true, true);
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == 0, "write");
    pthread_t th;
    pthread_create(&th, NULL, revive_later, s);
    CHECK(vphone_blkio_close(e) == 0, "close must wait for the server and drain");
    pthread_join(th, NULL);
    CHECK(has_pattern(st.stable, 0, 4096U, 9U), "buffered write lost at close");
    fake_server_stop(s);
    fake_store_free(&st);
}

static void test_failover(void) {
    fake_store_t st;
    fake_store_init(&st, 1U << 20);
    fake_server_t *a = fake_server_start(&st, tmp_path("a.sock"), FAKE_FLAGS_ALL, 100U);
    fake_server_t *b = fake_server_start(&st, tmp_path("b.sock"), FAKE_FLAGS_ALL, 100U);
    char url[600];
    snprintf(url, sizeof(url), "%s,%s", a->url, b->url);
    vphone_blkio_t *e = open_engine(url, NULL);
    static uint8_t buf[4096], r[4096];
    CHECK(atomic_load(&b->accepted) == 0U, "second endpoint used without need");
    for (uint32_t i = 0; i < 40U; i++) {
        pattern(buf, i * 4096U, 4096U, i + 1U);
        CHECK(io(e, VPHONE_BLKIO_WRITE, i * 4096U, buf, 4096U) == 0, "write");
        if (i == 20U) fake_server_kill(a, true, true);
    }
    uint64_t t0 = ms_now();
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush");
    CHECK(ms_now() - t0 < 1500U, "failover took %llu ms", ms_now() - t0);
    CHECK(atomic_load(&b->accepted) > 0U, "second endpoint never used");
    for (uint32_t i = 0; i < 40U; i++) {
        CHECK(has_pattern(st.stable + i * 4096U, i * 4096U, 4096U, i + 1U), "write %u lost", i);
        CHECK(io(e, VPHONE_BLKIO_READ, i * 4096U, r, 4096U) == 0 && has_pattern(r, i * 4096U, 4096U, i + 1U), "read %u", i);
    }
    CHECK(vphone_blkio_close(e) == 0, "close");
    fake_server_stop(a);
    fake_server_stop(b);
    fake_store_free(&st);
}

/* ---- Server errors ---- */

/* ---- Storage errors with a second endpoint ---- */

struct pair { fake_store_t st; fake_server_t *a, *b; char url[600]; };

static void pair_start(struct pair *p, uint32_t tag) {
    fake_store_init(&p->st, 4U << 20);
    pattern(p->st.vol, 0, p->st.size, tag);
    memcpy(p->st.stable, p->st.vol, p->st.size);
    p->a = fake_server_start(&p->st, tmp_path("sa.sock"), FAKE_FLAGS_ALL, 0U);
    p->b = fake_server_start(&p->st, tmp_path("sb.sock"), FAKE_FLAGS_ALL, 0U);
    snprintf(p->url, sizeof(p->url), "%s,%s", p->a->url, p->b->url);
}

static void pair_stop(struct pair *p) {
    fake_server_stop(p->a);
    fake_server_stop(p->b);
    fake_store_free(&p->st);
}

static void test_storage_error_moves_on(void) {
    static uint8_t buf[65536], r[65536];
    for (int err = 5; err <= 108; err += 103) {
        for (uint32_t kind = 0; kind < 5U; kind++) { /* read, write, flush, trim, write-through */
            struct pair p;
            pair_start(&p, 1U);
            vphone_blkio_options_t o = { .no_memory_cache = true, .no_write_behind = kind == 4U, .reconnect_timeout_s = 20U };
            vphone_blkio_t *e = open_engine(p.url, &o);
            storage_set(p.a, err, kind == 4U ? 2U : 1U << kind);
            uint64_t t0 = ms_now();
            pattern(buf, 0, sizeof(buf), 2U);
            if (kind == 0U) {
                CHECK(io(e, VPHONE_BLKIO_READ, 0, r, 4096U) == 0 && has_pattern(r, 0, 4096U, 1U), "read");
            } else if (kind == 3U) {
                CHECK(io(e, VPHONE_BLKIO_TRIM, 1U << 20, NULL, 65536U) == 0, "trim");
                CHECK(io(e, VPHONE_BLKIO_WRITE, 1U << 20, buf, 65536U) == 0, "write that waits for the trim");
                CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush");
                CHECK(p.st.trims == 1U && has_pattern(p.st.stable + (1U << 20), 0, 65536U, 2U), "trim or write lost");
            } else {
                CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, sizeof(buf)) == 0, "write");
                CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush");
                CHECK(has_pattern(p.st.stable, 0, sizeof(buf), 2U), "write lost");
            }
            CHECK(ms_now() - t0 < 1500U, "took %llu ms", ms_now() - t0);
            CHECK(atomic_load(&p.a->refused) == 1U, "%u refusals", atomic_load(&p.a->refused));
            CHECK(atomic_load(&p.b->accepted) == 1U && stats(e).reconnects == 1U, "error %d kind %u: %llu reconnects", err,
                  kind, stats(e).reconnects);
            CHECK(vphone_blkio_close(e) == 0, "close");
            pair_stop(&p);
        }
    }
}

/* Any other error is about the request, not about the server. */
static void test_storage_other_errors(void) {
    static const int k_errs[][2] = { { 1, EPERM }, { 12, ENOMEM }, { 22, EINVAL }, { 28, ENOSPC }, { 95, ENOTSUP } };
    static uint8_t buf[4096];
    for (uint32_t i = 0; i < 5U; i++) {
        struct pair p;
        pair_start(&p, 1U);
        vphone_blkio_t *e = open_engine(p.url, NULL);
        storage_set(p.a, k_errs[i][0], 2U);
        CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == 0, "write");
        CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == k_errs[i][1], "error %d", k_errs[i][0]);
        CHECK(atomic_load(&p.b->accepted) == 0U && stats(e).failed == k_errs[i][1], "failed=%d", stats(e).failed);
        CHECK(vphone_blkio_close(e) != 0, "close");
        pair_stop(&p);
    }
}

/* A write was answered, the flush was not. The server forgot the data and calls the next flush fine. */
static void test_storage_flush_loses_writes(void) {
    static uint8_t buf[4096], r[4096];
    struct pair p;
    pair_start(&p, 1U);
    const char *cache = tmp_path("sf.cache");
    (void)unlink(cache);
    vphone_blkio_options_t o = { .cache_path = cache, .cache_mb = 8U, .volume_epoch = "1", .reconnect_timeout_s = 20U };
    vphone_blkio_t *e = open_engine(p.url, &o);
    for (uint32_t i = 0; i < 64U; i++) CHECK(io(e, VPHONE_BLKIO_READ, i * 65536ULL, r, 4096U) == 0, "read");
    /* Three generations of the same blocks, with barriers between them, and one that was flushed. */
    for (uint32_t tag = 2U; tag <= 5U; tag++) {
        for (uint32_t i = 0; i < 64U; i++) {
            pattern(buf, i * 65536ULL, 4096U, tag);
            CHECK(io(e, VPHONE_BLKIO_WRITE, i * 65536ULL, buf, 4096U) == 0, "write");
        }
        if (tag == 2U) CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush");
        else CHECK(io(e, VPHONE_BLKIO_BARRIER, 0, NULL, 0) == 0, "barrier");
        if (tag == 2U) storage_set(p.a, 5, 4U);
    }
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush");
    CHECK(atomic_load(&p.a->refused) == 1U && atomic_load(&p.b->accepted) == 1U, "no failover");
    for (uint32_t i = 0; i < 64U; i++) {
        CHECK(has_pattern(p.st.stable + i * 65536ULL, i * 65536ULL, 4096U, 5U), "write %u lost or out of order", i);
        CHECK(io(e, VPHONE_BLKIO_READ, i * 65536ULL, r, 4096U) == 0 && has_pattern(r, i * 65536ULL, 4096U, 5U), "read %u", i);
    }
    CHECK(p.st.overlaps == 0U, "overlapping writes in flight");
    CHECK(vphone_blkio_close(e) == 0, "close");
    /* The next run reads the cache alone, and it must be what the volume holds. */
    uint64_t reads = p.st.reads;
    e = open_engine(p.url, &o);
    CHECK(stats(e).cache_warm, "cache cold after a clean close");
    for (uint32_t i = 0; i < 64U; i++) {
        CHECK(io(e, VPHONE_BLKIO_READ, i * 65536ULL, r, 4096U) == 0 &&
              !memcmp(r, p.st.stable + i * 65536ULL, 4096U), "cached block %u differs from the volume", i);
    }
    CHECK(p.st.reads == reads, "not served from the cache");
    CHECK(vphone_blkio_close(e) == 0, "close");
    pair_stop(&p);
}

/* While a refused write waits, reads return it. When it never arrives, no later run may see it. */
static void test_storage_cache_after_failure(void) {
    static uint8_t buf[4096], r[4096];
    struct pair p;
    pair_start(&p, 1U);
    const char *cache = tmp_path("sf.cache");
    (void)unlink(cache);
    vphone_blkio_options_t o = { .cache_path = cache, .cache_mb = 8U, .volume_epoch = "1", .reconnect_timeout_s = 1U };
    vphone_blkio_t *e = open_engine(p.url, &o);
    CHECK(io(e, VPHONE_BLKIO_READ, 0, r, 4096U) == 0, "read");
    storage_set(p.a, 5, 6U);
    storage_set(p.b, 5, 6U);
    pattern(buf, 0, 4096U, 2U);
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == 0, "write");
    usleep(200000);
    CHECK(io(e, VPHONE_BLKIO_READ, 0, r, 4096U) == 0 && has_pattern(r, 0, 4096U, 2U), "acknowledged write not visible");
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == EIO, "flush");
    CHECK(io(e, VPHONE_BLKIO_READ, 0, r, 4096U) == EIO, "read after the failure");
    CHECK(stats(e).lost_bytes == 4096U, "lost %llu", stats(e).lost_bytes);
    CHECK(vphone_blkio_close(e) == EIO, "close hid the loss");
    storage_set(p.a, 0, 0U);
    storage_set(p.b, 0, 0U);
    e = open_engine(p.url, &o);
    CHECK(!stats(e).cache_warm, "cache trusted after a failed run");
    CHECK(io(e, VPHONE_BLKIO_READ, 0, r, 4096U) == 0 && !memcmp(r, p.st.vol, 4096U), "read differs from the volume");
    CHECK(vphone_blkio_close(e) == 0, "close");
    pair_stop(&p);
}

/* The first server shakes hands, answers reads and flushes and refuses writes; the second is down. */
static void test_storage_error_timeout(void) {
    static uint8_t buf[4096], r[4096];
    for (int variant = 0; variant < 3; variant++) {
        struct pair p;
        pair_start(&p, 1U);
        if (variant < 2) fake_server_kill(p.b, false, true);
        else storage_set(p.b, 5, 4U); /* Both live, both refuse flushes only */
        storage_set(p.a, 5, variant == 0 ? 2U : 4U);
        vphone_blkio_options_t o = { .no_memory_cache = true, .reconnect_timeout_s = 3U };
        vphone_blkio_t *e = open_engine(p.url, &o);
        CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == 0, "write");
        uint64_t t0 = ms_now();
        struct sync *f = start(e, VPHONE_BLKIO_FLUSH, 0, 0, NULL, 0);
        uint32_t good = 0;
        while (!is_done(f) && ms_now() - t0 < 12000U) {
            /* Neither these answers nor the handshakes may keep the disk waiting for ever. */
            good += io(e, VPHONE_BLKIO_READ, 2U << 20, r, 4096U) == 0;
            usleep(5000);
        }
        uint64_t dt = ms_now() - t0;
        CHECK(is_done(f) && finish(f) == EIO, "variant %d: not given up with EIO", variant);
        CHECK(dt >= 2500U && dt < 6500U, "variant %d: gave up after %llu ms", variant, dt);
        CHECK(good > 0U, "reads were not served meanwhile");
        uint32_t tries = atomic_load(&p.a->accepted) + atomic_load(&p.b->accepted);
        CHECK(tries >= 4U && tries <= 10U, "variant %d: %u sessions in %llu ms", variant, tries, dt);
        CHECK(stats(e).failed == EIO, "failed=%d", stats(e).failed);
        CHECK(vphone_blkio_close(e) != 0, "close");
        pair_stop(&p);
    }
}

static void *heal_later(void *arg) {
    struct pair *p = arg;
    usleep(1200000);
    fake_server_revive(p->b);
    return NULL;
}

static void *heal_first_later(void *arg) {
    struct pair *p = arg;
    usleep(1200000);
    storage_set(p->a, 0, 0U);
    return NULL;
}

/* A replica turns up in time. The next trouble, later than the timeout, gets the whole timeout again. */
static void test_storage_error_recovers(void) {
    static uint8_t buf[4096];
    for (int first = 0; first < 2; first++) {
        struct pair p;
        pair_start(&p, 1U);
        fake_server_kill(p.b, false, true);
        vphone_blkio_options_t o = { .no_memory_cache = true, .reconnect_timeout_s = 2U };
        vphone_blkio_t *e = open_engine(p.url, &o);
        for (uint32_t round = 0; round < 2U; round++) {
            storage_set(p.a, 5, 6U);
            pthread_t th;
            pthread_create(&th, NULL, first ? heal_first_later : heal_later, &p);
            pattern(buf, 0, 4096U, 2U + round);
            CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == 0, "write");
            uint64_t t0 = ms_now();
            CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "round %u: gave up after %llu ms", round, ms_now() - t0);
            CHECK(ms_now() - t0 >= 1000U, "nothing was wrong");
            CHECK(has_pattern(p.st.stable, 0, 4096U, 2U + round), "write lost");
            pthread_join(th, NULL);
            usleep(1500000);
            if (!first) { /* Now the second one is in use; send it back the same way */
                storage_set(p.a, 0, 0U);
                fake_server_t *t = p.a;
                p.a = p.b;
                p.b = t;
                fake_server_kill(p.b, false, true);
            }
        }
        CHECK(vphone_blkio_close(e) == 0, "close");
        fake_server_revive(p.b);
        pair_stop(&p);
    }
}

/* Storage that never trims: the disk lives, and does not reconnect for every trim. */
static void test_storage_refuses_trims(void) {
    static uint8_t buf[4096];
    struct pair p;
    pair_start(&p, 1U);
    storage_set(p.a, 5, 8U);
    storage_set(p.b, 5, 8U);
    vphone_blkio_options_t o = { .reconnect_timeout_s = 2U };
    vphone_blkio_t *e = open_engine(p.url, &o);
    uint64_t t0 = ms_now();
    for (uint32_t i = 0; ms_now() - t0 < 3000U; i++) {
        CHECK(io(e, VPHONE_BLKIO_TRIM, (i % 32U) * 65536ULL, NULL, 65536U) == 0, "trim");
        pattern(buf, 0, 4096U, i);
        CHECK(io(e, VPHONE_BLKIO_WRITE, (i % 32U) * 65536ULL, buf, 4096U) == 0, "write");
        CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush");
        CHECK(has_pattern(p.st.stable + (i % 32U) * 65536ULL, 0, 4096U, i), "write lost");
        usleep(2000);
    }
    CHECK(stats(e).reconnects == 2U, "%llu reconnects", stats(e).reconnects);
    CHECK(vphone_blkio_close(e) == 0, "close");
    pair_stop(&p);
}

/* The final write-back meets the error. */
static void test_storage_error_at_close(void) {
    static uint8_t buf[4096], r[4096];
    for (int healthy = 1; healthy >= 0; healthy--) {
        for (uint32_t kinds = 2U; kinds <= 4U; kinds += 2U) {
            struct pair p;
            pair_start(&p, 1U);
            const char *cache = tmp_path("sf.cache");
            (void)unlink(cache);
            vphone_blkio_options_t o = { .cache_path = cache, .cache_mb = 8U, .volume_epoch = "1", .reconnect_timeout_s = 1U };
            vphone_blkio_t *e = open_engine(p.url, &o);
            CHECK(io(e, VPHONE_BLKIO_READ, 0, r, 4096U) == 0, "read");
            storage_set(p.a, 5, kinds);
            if (!healthy) storage_set(p.b, 5, kinds);
            pattern(buf, 0, 4096U, 2U);
            CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == 0, "write");
            uint64_t t0 = ms_now();
            int rc = vphone_blkio_close(e);
            CHECK(ms_now() - t0 < 4000U, "close took %llu ms", ms_now() - t0);
            CHECK(rc == (healthy ? 0 : EIO), "close: %s", strerror(rc));
            if (healthy) CHECK(has_pattern(p.st.stable, 0, 4096U, 2U), "write lost at close");
            storage_set(p.a, 0, 0U);
            storage_set(p.b, 0, 0U);
            e = open_engine(p.url, &o);
            CHECK(stats(e).cache_warm == (healthy != 0), "warm=%d", stats(e).cache_warm);
            CHECK(io(e, VPHONE_BLKIO_READ, 0, r, 4096U) == 0 && !memcmp(r, p.st.vol, 4096U), "read differs from the volume");
            CHECK(vphone_blkio_close(e) == 0, "close");
            pair_stop(&p);
        }
    }
}

/* ---- Servers that stop answering ---- */

static void test_storage_stall_moves_on(void) {
    static uint8_t buf[65536], r[65536];
    for (uint32_t kind = 1U; kind <= 8U; kind *= 2U) {
        struct pair p;
        pair_start(&p, 1U);
        vphone_blkio_options_t o = { .no_memory_cache = true, .reconnect_timeout_s = 20U, .io_timeout_s = 1U };
        vphone_blkio_t *e = open_engine(p.url, &o);
        atomic_store(&p.a->stall, kind);
        uint64_t t0 = ms_now();
        pattern(buf, 0, sizeof(buf), 2U);
        if (kind == 1U) {
            CHECK(io(e, VPHONE_BLKIO_READ, 0, r, 4096U) == 0 && has_pattern(r, 0, 4096U, 1U), "read");
        } else {
            if (kind == 8U) CHECK(io(e, VPHONE_BLKIO_TRIM, 0, NULL, 65536U) == 0, "trim");
            CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, sizeof(buf)) == 0, "write");
            CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush");
            CHECK(has_pattern(p.st.stable, 0, sizeof(buf), 2U), "write lost");
        }
        uint64_t dt = ms_now() - t0;
        /* A connection that was idle notices up to 5 s late. */
        CHECK(dt >= 900U && dt < 8000U, "kind %u took %llu ms", kind, dt);
        CHECK(atomic_load(&p.b->accepted) == 1U && stats(e).reconnects == 1U, "%llu reconnects", stats(e).reconnects);
        CHECK(vphone_blkio_close(e) == 0, "close");
        CHECK(p.st.overlaps == 0U, "overlapping writes in flight");
        pair_stop(&p);
    }
}

/* Nobody answers flushes any more, although both shake hands and take writes. */
static void test_storage_stall_timeout(void) {
    static uint8_t buf[4096];
    struct pair p;
    pair_start(&p, 1U);
    atomic_store(&p.a->stall, 4U);
    atomic_store(&p.b->stall, 4U);
    vphone_blkio_options_t o = { .no_memory_cache = true, .reconnect_timeout_s = 5U, .io_timeout_s = 1U };
    vphone_blkio_t *e = open_engine(p.url, &o);
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == 0, "write");
    uint64_t t0 = ms_now();
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == ETIMEDOUT, "flush");
    uint64_t dt = ms_now() - t0; /* The first timeout, the outage, and at most one more timeout and poll */
    CHECK(dt >= 5500U && dt < 14000U, "gave up after %llu ms", dt);
    uint32_t tries = atomic_load(&p.a->accepted) + atomic_load(&p.b->accepted);
    CHECK(tries >= 3U && tries <= 6U, "%u sessions", tries);
    CHECK(vphone_blkio_close(e) != 0, "close");
    pair_stop(&p);
}

/* Both answer flushes, only later than the timeout allows. Patience has to grow until one gets through. */
static void test_storage_slow_servers(void) {
    static uint8_t buf[4096];
    struct pair p;
    pair_start(&p, 1U);
    atomic_store(&p.a->slow_flush_ms, 2500U);
    atomic_store(&p.b->slow_flush_ms, 2500U);
    vphone_blkio_options_t o = { .no_memory_cache = true, .reconnect_timeout_s = 40U, .io_timeout_s = 1U };
    vphone_blkio_t *e = open_engine(p.url, &o);
    pattern(buf, 0, 4096U, 2U);
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == 0, "write");
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "a slow server was given up");
    CHECK(has_pattern(p.st.stable, 0, 4096U, 2U), "write lost");
    CHECK(stats(e).reconnects >= 2U && stats(e).reconnects <= 5U, "%llu reconnects", stats(e).reconnects);
    atomic_store(&p.a->slow_flush_ms, 0U);
    atomic_store(&p.b->slow_flush_ms, 0U);
    CHECK(vphone_blkio_close(e) == 0, "close");
    pair_stop(&p);
}

/* One address: silence ends the session, and the same server is asked again, as ever. */
static void test_stall_one_endpoint(void) {
    static uint8_t r[4096];
    struct pair p;
    pair_start(&p, 1U);
    vphone_blkio_options_t o = { .no_memory_cache = true, .reconnect_timeout_s = 60U, .io_timeout_s = 1U };
    vphone_blkio_t *e = open_engine(p.a->url, &o);
    atomic_store(&p.a->stall, 1U);
    struct sync *s = start(e, VPHONE_BLKIO_READ, 0, 0, r, 4096U);
    for (uint64_t end = ms_now() + 30000U; stats(e).reconnects < 3U && ms_now() < end;) usleep(20000);
    CHECK(stats(e).reconnects >= 3U && !stats(e).failed && !is_done(s), "%llu reconnects", stats(e).reconnects);
    atomic_store(&p.a->stall, 0U);
    CHECK(finish(s) == 0 && has_pattern(r, 0, 4096U, 1U), "read");
    CHECK(vphone_blkio_close(e) == 0, "close");
    pair_stop(&p);
}

/* ---- What a repeated flush proves ---- */

#define COVER_W1 0ULL
#define COVER_W2 (1ULL << 20)
struct cover_script { fake_store_t *st; _Atomic uint32_t phase; };

static bool cover_hold(void *ctx, uint32_t session, uint16_t type, uint64_t off) {
    struct cover_script *c = ctx;
    if (session == 1U) {
        /* The first write is answered after the second, so that one flush has to cover both. */
        if (type != 1U || off != COVER_W1) return false;
        pthread_mutex_lock(&c->st->lock);
        bool second = c->st->writes > 0U;
        pthread_mutex_unlock(&c->st->lock);
        return !second;
    }
    if (type == 3U) return atomic_load(&c->phase) < 1U;
    return type == 1U && off == COVER_W2 && atomic_load(&c->phase) < 2U;
}

/* A flush over two writes is refused. When the first of them has been sent again, the guest's older
 * flush, which waits for that one only, goes out and succeeds. That says nothing about the second write,
 * so the outage must not count as over before a flush covers both. The order is the script's, not time's. */
static void test_storage_flush_cover(void) {
    static uint8_t w1[4096], w2[4096];
    struct pair p;
    pair_start(&p, 1U);
    fake_server_kill(p.b, false, true);
    struct cover_script script = { .st = &p.st };
    p.a->hold_ctx = &script;
    atomic_store(&p.a->hold, cover_hold);
    storage_set(p.a, 5, 4U);
    vphone_blkio_options_t o = { .no_memory_cache = true, .reconnect_timeout_s = 60U };
    vphone_blkio_t *e = open_engine(p.url, &o);
    atomic_store(&g_recovered, 0U);
    pattern(w1, COVER_W1, 4096U, 2U);
    pattern(w2, COVER_W2, 4096U, 2U);
    CHECK(io(e, VPHONE_BLKIO_WRITE, COVER_W1, w1, 4096U) == 0, "write");
    struct sync *f1 = start(e, VPHONE_BLKIO_FLUSH, 0, 0, NULL, 0);
    CHECK(io(e, VPHONE_BLKIO_WRITE, COVER_W2, w2, 4096U) == 0, "write");
    struct sync *f2 = start(e, VPHONE_BLKIO_FLUSH, 0, 0, NULL, 0);
    while (atomic_load(&p.a->accepted) < 2U) usleep(200);
    CHECK(atomic_load(&p.a->refused) == 1U && !is_done(f1) && !is_done(f2), "the first flush was not refused");
    storage_set(p.a, 0, 0U);
    atomic_store(&script.phase, 1U);
    CHECK(finish(f1) == 0, "first flush");
    CHECK(has_pattern(p.st.stable + COVER_W1, COVER_W1, 4096U, 2U), "first write lost");
    CHECK(!is_done(f2), "the second flush did not wait for its write");
    CHECK(atomic_load(&g_recovered) == 0U, "a flush without the second write ended the outage");
    atomic_store(&script.phase, 2U);
    CHECK(finish(f2) == 0, "second flush");
    CHECK(has_pattern(p.st.stable + COVER_W2, COVER_W2, 4096U, 2U), "second write lost");
    CHECK(atomic_load(&g_recovered) == 1U, "the outage did not end");
    CHECK(vphone_blkio_close(e) == 0, "close");
    pair_stop(&p);
}

static void test_errors(void) {
    fake_store_t st;
    fake_store_init(&st, 4U << 20);
    fake_server_t *s = fake_server_start(&st, tmp_path("e.sock"), FAKE_FLAGS_ALL, 0U);
    static uint8_t buf[4096], r[4096];
    pattern(buf, 0, 4096U, 1U);

    /* Reads: the error belongs to the request, the disk goes on. */
    vphone_blkio_t *e = open_engine(s->url, NULL);
    atomic_store(&s->fail_read, 5);
    CHECK(io(e, VPHONE_BLKIO_READ, 0, r, 4096U) == EIO, "read error not reported");
    CHECK(io(e, VPHONE_BLKIO_READ, 0, r, 4096U) == 0, "read after an error");
    /* Trim: harmless. */
    atomic_store(&s->fail_trim, 5);
    CHECK(io(e, VPHONE_BLKIO_TRIM, 1U << 20, NULL, 65536U) == 0, "trim");
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush after a refused trim");
    /* A buffered write that fails must surface at the next flush and stop the disk. */
    atomic_store(&s->fail_write, 28);
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == 0, "buffered write");
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) != 0, "flush hid a lost write");
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) != 0, "write after a lost write");
    CHECK(io(e, VPHONE_BLKIO_READ, 0, r, 4096U) != 0, "read after a lost write");
    CHECK(stats(e).failed == ENOSPC, "failed=%d", stats(e).failed);
    CHECK(vphone_blkio_close(e) != 0, "close hid a lost write");

    /* Write-through: the write itself reports it, and no cache keeps the refused data. */
    vphone_blkio_options_t o = { .no_write_behind = true };
    e = open_engine(s->url, &o);
    CHECK(io(e, VPHONE_BLKIO_READ, 0, r, 4096U) == 0, "read");
    atomic_store(&s->fail_write, 5);
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == EIO, "write-through error not reported");
    CHECK(io(e, VPHONE_BLKIO_READ, 0, r, 4096U) == 0 && !has_pattern(r, 0, 4096U, 1U), "refused data is served");
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == 0, "write after an error");
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush");
    CHECK(vphone_blkio_close(e) == 0, "close");

    /* A failed flush says nothing about which writes survived: stop. */
    e = open_engine(s->url, NULL);
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == 0, "write");
    atomic_store(&s->fail_flush, 5);
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) != 0, "flush error hidden");
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) != 0, "flush error forgotten");
    CHECK(vphone_blkio_close(e) != 0, "close hid a failed flush");
    fake_server_stop(s);
    fake_store_free(&st);
}

static void test_bad_requests(void) {
    fake_store_t st;
    fake_store_init(&st, 1U << 20);
    fake_server_t *s = fake_server_start(&st, tmp_path("e.sock"), FAKE_FLAGS_ALL, 0U);
    vphone_blkio_t *e = open_engine(s->url, NULL);
    static uint8_t buf[8192];
    CHECK(io(e, VPHONE_BLKIO_READ, 1U << 20, buf, 512U) == EINVAL, "read past the end");
    CHECK(io(e, VPHONE_BLKIO_READ, (1U << 20) - 512U, buf, 1024U) == EINVAL, "read across the end");
    CHECK(io(e, VPHONE_BLKIO_WRITE, UINT64_MAX - 511U, buf, 1024U) == EINVAL, "offset overflow");
    CHECK(io(e, VPHONE_BLKIO_WRITE, 100U, buf, 512U) == EINVAL, "unaligned offset");
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0U, buf, 100U) == EINVAL, "unaligned length");
    CHECK(io(e, 77U, 0U, buf, 512U) == ENOTSUP, "unknown operation");
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0U, buf, 0U) == 0, "empty write");
    CHECK(io(e, VPHONE_BLKIO_READ, (1U << 20) - 512U, buf, 512U) == 0, "last sector");
    CHECK(vphone_blkio_close(e) == 0, "close");
    char err[256];
    static const char *const k_bad[] = { "nbd://", "nbd:///x", "nbd://h:/x", "nbd://[::1", "nbd://h:99999999999999999/x",
                                         "nbd+unix:///x", "nbd+unix:///x?socket=", "nbd://h/%zz", "nbd://h/a,", "nbd://h/%0" };
    vphone_blkio_options_t o = { .connect_timeout_s = 1U };
    for (uint32_t i = 0; i < sizeof(k_bad) / sizeof(k_bad[0]); i++) {
        if (!strcmp(k_bad[i], "nbd://h/a,")) continue;
        CHECK(!vphone_blkio_open(k_bad[i], false, &o, err, sizeof(err)), "%s accepted", k_bad[i]);
    }
    fake_server_stop(s);
    fake_store_free(&st);
}

/* ---- Hostile servers ---- */

static void test_malformed_replies(void) {
    static const int k_modes[] = { FAKE_BAD_MAGIC, FAKE_BAD_SERIAL, FAKE_BAD_SLOT, FAKE_DUPLICATE, FAKE_STRUCTURED,
                                   FAKE_GARBAGE, FAKE_TRUNCATED, FAKE_SHUTDOWN_ERROR };
    fake_store_t st;
    fake_store_init(&st, 4U << 20);
    pattern(st.vol, 0, 4U << 20, 5U);
    memcpy(st.stable, st.vol, 4U << 20);
    fake_server_t *s = fake_server_start(&st, tmp_path("m.sock"), FAKE_FLAGS_ALL, 50U);
    vphone_blkio_options_t o = { .no_memory_cache = true, .reconnect_timeout_s = 10U };
    static uint8_t buf[300U * 1024U], r[300U * 1024U];
    for (uint32_t i = 0; i < sizeof(k_modes) / sizeof(k_modes[0]); i++) {
        vphone_blkio_t *e = open_engine(s->url, &o);
        for (uint32_t n = 0; n < 2U; n++) {
            uint64_t off = (rng() % (3U << 20)) & ~4095ULL;
            uint32_t tag = 100U + i * 10U + n;
            struct sync *w = NULL;
            atomic_store(&s->mode_once, k_modes[i]);
            if (n & 1U) {
                pattern(buf, off, sizeof(buf), tag);
                w = start(e, VPHONE_BLKIO_WRITE, 0, off, buf, sizeof(buf));
            }
            CHECK(io(e, VPHONE_BLKIO_READ, off, r, sizeof(r)) == 0, "mode %d: read", k_modes[i]);
            if (w) {
                CHECK(finish(w) == 0 && io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "mode %d: write", k_modes[i]);
                CHECK(has_pattern(r, off, sizeof(r), tag), "mode %d: read data wrong", k_modes[i]);
                CHECK(has_pattern(st.stable + off, off, sizeof(buf), tag), "mode %d: written data wrong", k_modes[i]);
            }
        }
        atomic_store(&s->mode_once, FAKE_OK);
        CHECK(stats(e).reconnects > 0U, "mode %d went unnoticed", k_modes[i]);
        CHECK(vphone_blkio_close(e) == 0, "mode %d: close", k_modes[i]);
    }
    /* A server that never gets better: give up, with errors rather than wrong data. */
    for (uint32_t i = 0; i < 6U; i++) {
        o.reconnect_timeout_s = 1U;
        vphone_blkio_t *e = open_engine(s->url, &o);
        atomic_store(&s->mode, k_modes[i]);
        int rc = io(e, VPHONE_BLKIO_READ, 0, r, 4096U);
        CHECK(rc != 0 || k_modes[i] == FAKE_DUPLICATE, "mode %d: read succeeded", k_modes[i]);
        (void)vphone_blkio_close(e);
        atomic_store(&s->mode, FAKE_OK);
    }
    fake_server_stop(s);
    fake_store_free(&st);
}

static void test_malformed_handshake(void) {
    fake_store_t st;
    fake_store_init(&st, 1U << 20);
    fake_server_t *s = fake_server_start(&st, tmp_path("h.sock"), FAKE_FLAGS_ALL, 0U);
    vphone_blkio_options_t o = { .connect_timeout_s = 1U };
    char err[256];
    for (int m = FAKE_HS_BAD_MAGIC; m < FAKE_MODES; m++) {
        if (m == FAKE_HS_NO_FLUSH || m == FAKE_HS_OTHER_SIZE) continue;
        atomic_store(&s->mode, m);
        CHECK(!vphone_blkio_open(s->url, false, &o, err, sizeof(err)), "handshake mode %d accepted", m);
    }
    atomic_store(&s->mode, FAKE_OK);
    /* Another volume behind the same address must not be written to. */
    vphone_blkio_options_t o2 = { .reconnect_timeout_s = 1U };
    vphone_blkio_t *e = open_engine(s->url, &o2);
    static uint8_t buf[4096];
    memset(buf, 0x77, sizeof(buf));
    atomic_store(&s->mode, FAKE_HS_OTHER_SIZE);
    fake_server_kill(s, false, false);
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf, 4096U) == 0, "write");
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) != 0, "flushed to a different export");
    CHECK(st.vol[0] == 0U, "wrote to a different export");
    (void)vphone_blkio_close(e);
    /* No FLUSH on offer: writes are not acknowledged early. */
    atomic_store(&s->mode, FAKE_HS_NO_FLUSH);
    e = open_engine(s->url, &o2);
    atomic_store(&s->mode, FAKE_HANG);
    struct sync *w = start(e, VPHONE_BLKIO_WRITE, 0, 0, buf, 4096U);
    usleep(100000);
    CHECK(!is_done(w), "write-behind without FLUSH support");
    fake_server_kill(s, false, true);
    (void)finish(w);
    (void)vphone_blkio_close(e);
    fake_server_stop(s);
    fake_store_free(&st);
}

/* ---- Write buffer ---- */

static void test_back_pressure(void) {
    fake_store_t st;
    fake_store_init(&st, 16U << 20);
    fake_server_t *s = fake_server_start(&st, tmp_path("p.sock"), FAKE_FLAGS_ALL, 0U);
    vphone_blkio_options_t o = { .write_buffer_kb = 256U, .io_timeout_s = 30U };
    vphone_blkio_t *e = open_engine(s->url, &o);
    static uint8_t buf[64][65536];
    struct sync *w[64];
    atomic_store(&s->mode, FAKE_HANG);
    for (uint32_t i = 0; i < 64U; i++) {
        pattern(buf[i], i * 65536U, 65536U, i + 1U);
        w[i] = start(e, VPHONE_BLKIO_WRITE, 0, i * 65536U, buf[i], 65536U);
    }
    uint32_t done = 0;
    for (uint32_t i = 0; i < 64U; i++) done += is_done(w[i]);
    CHECK(done == 3U, "%u of 64 writes accepted into a buffer for 3", done);
    CHECK(stats(e).peak_buffered_bytes <= 256U * 1024U, "buffer grew to %llu", stats(e).peak_buffered_bytes);
    atomic_store(&s->mode, FAKE_OK);
    fake_server_kill(s, false, false); /* The hung requests come back as retries */
    for (uint32_t i = 0; i < 64U; i++) CHECK(finish(w[i]) == 0, "write %u", i);
    CHECK(stats(e).peak_buffered_bytes <= 256U * 1024U, "buffer grew to %llu", stats(e).peak_buffered_bytes);
    /* A single write larger than the whole buffer must still get through. */
    static uint8_t big[1U << 20];
    pattern(big, 8U << 20, sizeof(big), 99U);
    CHECK(io(e, VPHONE_BLKIO_WRITE, 8U << 20, big, sizeof(big)) == 0, "oversized write");
    CHECK(vphone_blkio_close(e) == 0, "close");
    for (uint32_t i = 0; i < 64U; i++) CHECK(has_pattern(st.stable + i * 65536U, i * 65536U, 65536U, i + 1U), "data %u", i);
    CHECK(has_pattern(st.stable + (8U << 20), 8U << 20, sizeof(big), 99U), "oversized data");
    fake_server_stop(s);
    fake_store_free(&st);
}

/* ---- Cache file ---- */

static uint8_t g_cbuf[4U << 20];

static void cache_fill(const char *url, const vphone_blkio_options_t *o, bool want_warm, uint32_t tag) {
    vphone_blkio_t *e = open_engine(url, o);
    CHECK(stats(e).cache_warm == want_warm, "cache warm=%d, expected %d", stats(e).cache_warm, want_warm);
    for (uint64_t off = 0; off < sizeof(g_cbuf); off += 65536U) {
        CHECK(io(e, VPHONE_BLKIO_READ, off, g_cbuf + off, 4096U) == 0, "read");
        CHECK(has_pattern(g_cbuf + off, off, 4096U, tag), "stale data at %llu", off);
    }
    CHECK(vphone_blkio_close(e) == 0, "close");
}

static void store_set(fake_store_t *st, uint32_t tag) {
    pthread_mutex_lock(&st->lock);
    pattern(st->vol, 0, st->size, tag);
    memcpy(st->stable, st->vol, st->size);
    pthread_mutex_unlock(&st->lock);
}

/* Runs in a process of its own, which ends without closing the engine. */
static int child_attach(const char *url, const char *cache, const char *epoch) {
    vphone_blkio_options_t o = { .cache_path = cache, .cache_mb = 8U, .volume_epoch = epoch, .no_memory_cache = true };
    vphone_blkio_t *e = open_engine(url, &o);
    static uint8_t w[4096];
    if (io(e, VPHONE_BLKIO_WRITE, 0, w, 4096U) != 0) _exit(2);
    _exit(stats(e).cache_warm ? 0 : 1);
}

static void test_cache_trust(void) {
    fake_store_t st;
    fake_store_init(&st, sizeof(g_cbuf));
    fake_server_t *s = fake_server_start(&st, tmp_path("c.sock"), FAKE_FLAGS_ALL, 0U);
    const char *cache = tmp_path("trust.cache");
    (void)unlink(cache);
    vphone_blkio_options_t o = { .cache_path = cache, .cache_mb = 8U, .volume_epoch = "epoch-1", .no_memory_cache = true };
    store_set(&st, 1U);
    cache_fill(s->url, &o, false, 1U);
    uint64_t reads = st.reads;
    cache_fill(s->url, &o, true, 1U);
    CHECK(st.reads == reads, "warm cache still read from the server");

    /* The volume changed elsewhere and the caller says so. */
    store_set(&st, 2U);
    o.volume_epoch = "epoch-2";
    cache_fill(s->url, &o, false, 2U);
    cache_fill(s->url, &o, true, 2U);

    /* Without an epoch nothing carries over, in either direction. */
    store_set(&st, 3U);
    o.volume_epoch = NULL;
    cache_fill(s->url, &o, false, 3U);
    store_set(&st, 4U);
    cache_fill(s->url, &o, false, 4U);
    o.volume_epoch = "epoch-2";
    cache_fill(s->url, &o, false, 4U);

    /* Killed while attached: same epoch, but the cache was not closed. */
    char *const child[] = { (char *)(uintptr_t)g_self, "__attach", s->url, (char *)(uintptr_t)cache, "epoch-2", NULL };
    pid_t pid = 0;
    int wst = 0;
    CHECK(posix_spawn(&pid, g_self, NULL, NULL, child, environ) == 0, "spawn");
    waitpid(pid, &wst, 0);
    CHECK(WIFEXITED(wst) && WEXITSTATUS(wst) == 0, "child status %d", wst);
    store_set(&st, 5U);
    cache_fill(s->url, &o, false, 5U);

    /* Damage of the header, the map, or the geometry. */
    for (uint32_t i = 0; i < 4U; i++) {
        cache_fill(s->url, &o, true, 5U);
        int fd = open(cache, O_RDWR);
        uint8_t byte = 0;
        static const off_t k_at[] = { 20, 60, 16384, 16384 + 37 };
        CHECK(pread(fd, &byte, 1, k_at[i]) == 1, "pread");
        byte ^= 0x40U;
        CHECK(pwrite(fd, &byte, 1, k_at[i]) == 1, "pwrite");
        close(fd);
        cache_fill(s->url, &o, false, 5U);
    }
    {
        /* Two valid entries exchanged: every field is in range, only the checksum can tell. */
        cache_fill(s->url, &o, true, 5U);
        int fd = open(cache, O_RDWR);
        uint32_t pair[2];
        CHECK(pread(fd, pair, sizeof(pair), 16384) == sizeof(pair) && pair[0] && pair[1], "pread");
        uint32_t swapped[2] = { pair[1], pair[0] };
        CHECK(pwrite(fd, swapped, sizeof(swapped), 16384) == sizeof(swapped), "pwrite");
        close(fd);
        cache_fill(s->url, &o, false, 5U);
    }
    o.cache_mb = 2U;
    cache_fill(s->url, &o, false, 5U);

    /* A second engine on the same file would mean two writers on one volume. */
    vphone_blkio_t *e = open_engine(s->url, &o);
    char err[256];
    CHECK(!vphone_blkio_open(s->url, false, &o, err, sizeof(err)), "cache file shared by two engines");
    CHECK(vphone_blkio_close(e) == 0, "close");
    /* An unusable cache path costs the cache, not the disk. */
    o.cache_path = "/nonexistent/dir/cache";
    e = open_engine(s->url, &o);
    CHECK(io(e, VPHONE_BLKIO_READ, 0, g_cbuf, 4096U) == 0, "read without a cache");
    CHECK(vphone_blkio_close(e) == 0, "close");

    /* A clean cache that one run could not open must not be there for the next: the run in between
     * wrote to the volume under the same epoch. */
    o.cache_path = cache;
    cache_fill(s->url, &o, true, 5U);
    CHECK(chmod(cache, 0) == 0, "chmod");
    e = open_engine(s->url, &o);
    CHECK(stats(e).cache_slots == 0U, "an unreadable cache was opened");
    static uint8_t w[4096];
    pattern(w, 0, sizeof(w), 6U);
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0, w, sizeof(w)) == 0, "write");
    CHECK(vphone_blkio_close(e) == 0, "close");
    e = open_engine(s->url, &o);
    CHECK(!stats(e).cache_warm, "a cache from before the last writes was reused");
    CHECK(io(e, VPHONE_BLKIO_READ, 0, g_cbuf, sizeof(w)) == 0 && has_pattern(g_cbuf, 0, sizeof(w), 6U), "stale data");
    CHECK(vphone_blkio_close(e) == 0, "close");

    /* Neither usable nor removable: better no disk than a stale one next time. */
    const char *dir = tmp_path("locked");
    char inner[1100];
    snprintf(inner, sizeof(inner), "%s/cache", dir);
    CHECK(mkdir(dir, 0700) == 0, "mkdir");
    int lfd = open(inner, O_CREAT | O_WRONLY, 0);
    CHECK(lfd >= 0 && close(lfd) == 0 && chmod(dir, 0500) == 0, "locked cache");
    o.cache_path = inner;
    CHECK(!vphone_blkio_open(s->url, false, &o, err, sizeof(err)), "opened beside a cache it cannot invalidate");
    CHECK(chmod(dir, 0700) == 0 && unlink(inner) == 0 && rmdir(dir) == 0, "cleanup");
    fake_server_stop(s);
    fake_store_free(&st);
}

/* The epoch alone names the contents: how the volume is reached may change between runs and during one. */
static void test_cache_endpoints(void) {
    fake_store_t st;
    fake_store_init(&st, sizeof(g_cbuf));
    store_set(&st, 1U);
    fake_server_t *a = fake_server_start(&st, tmp_path("ea.sock"), FAKE_FLAGS_ALL, 0U);
    fake_server_t *b = fake_server_start(&st, tmp_path("eb.sock"), FAKE_FLAGS_ALL, 0U);
    char ab[600], ba[600], renamed[300];
    snprintf(ab, sizeof(ab), "%s,%s", a->url, b->url);
    snprintf(ba, sizeof(ba), "%s,%s", b->url, a->url);
    const char *q = strchr(b->url, '?');
    CHECK(q != NULL, "server URL without a query");
    snprintf(renamed, sizeof(renamed), "nbd+unix:///fresh-name%s", q);
    const char *cache = tmp_path("endpoints.cache");
    (void)unlink(cache);
    vphone_blkio_options_t o = { .cache_path = cache, .cache_mb = 8U, .volume_epoch = "vol/1", .no_memory_cache = true };

    cache_fill(ab, &o, false, 1U);
    uint64_t reads = st.reads;
    cache_fill(ab, &o, true, 1U);
    cache_fill(ba, &o, true, 1U);
    cache_fill(a->url, &o, true, 1U);
    cache_fill(renamed, &o, true, 1U);
    CHECK(st.reads == reads, "warm cache still read from a server");

    /* Lose the first endpoint, and what it had not flushed, in the middle of a run that writes over
     * cached blocks. The cache must hold what the volume holds, then and in the next run. */
    vphone_blkio_t *e = open_engine(ab, &o);
    CHECK(stats(e).cache_warm, "not warm before the failover");
    static uint8_t w[4096];
    uint32_t before = atomic_load(&b->accepted);
    for (uint64_t off = 0, i = 0; off < sizeof(g_cbuf); off += 65536U, i++) {
        pattern(w, off, sizeof(w), 2U);
        CHECK(io(e, VPHONE_BLKIO_WRITE, off, w, sizeof(w)) == 0, "write");
        if (i == 20U) fake_server_kill(a, true, true);
    }
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush");
    CHECK(atomic_load(&b->accepted) > before, "second endpoint never used");
    for (uint64_t off = 0; off < sizeof(g_cbuf); off += 65536U) {
        CHECK(io(e, VPHONE_BLKIO_READ, off, g_cbuf, 8192U) == 0, "read");
        CHECK(has_pattern(g_cbuf, off, 4096U, 2U) && has_pattern(g_cbuf + 4096U, off + 4096U, 4096U, 1U), "stale data at %llu", off);
        CHECK(has_pattern(st.stable + off, off, 4096U, 2U), "volume lacks the write at %llu", off);
    }
    CHECK(vphone_blkio_close(e) == 0, "close");
    fake_server_revive(a);
    reads = st.reads;
    cache_fill(ba, &o, true, 2U);
    cache_fill(ab, &o, true, 2U);
    CHECK(st.reads == reads, "the cache did not survive the failover");

    store_set(&st, 3U);
    o.volume_epoch = "vol/2";
    cache_fill(ab, &o, false, 3U);
    fake_server_stop(a);
    fake_server_stop(b);
    fake_store_free(&st);
}

static void test_cache_eviction(void) {
    fake_store_t st;
    fake_store_init(&st, sizeof(g_cbuf));
    store_set(&st, 6U);
    fake_server_t *s = fake_server_start(&st, tmp_path("c.sock"), FAKE_FLAGS_ALL, 0U);
    const char *cache = tmp_path("evict.cache");
    (void)unlink(cache);
    vphone_blkio_options_t o = { .cache_path = cache, .cache_mb = 1U, .volume_epoch = "x", .no_memory_cache = true };
    for (int i = 0; i < 3; i++) cache_fill(s->url, &o, i > 0, 6U);
    struct stat sb;
    CHECK(stat(cache, &sb) == 0 && sb.st_blocks * 512LL <= (1LL << 20) + 131072, "cache uses %lld bytes", sb.st_blocks * 512LL);
    vphone_blkio_t *e = open_engine(s->url, &o);
    CHECK(stats(e).cache_slots == 16U && stats(e).cache_used == 16U, "slots %llu used %llu", stats(e).cache_slots,
          stats(e).cache_used);
    CHECK(vphone_blkio_close(e) == 0, "close");
    fake_server_stop(s);
    fake_store_free(&st);
}

/* ---- Read-ahead and boot set ---- */

static void test_read_ahead(void) {
    fake_store_t st;
    fake_store_init(&st, sizeof(g_cbuf));
    store_set(&st, 7U);
    fake_server_t *s = fake_server_start(&st, tmp_path("ra.sock"), FAKE_FLAGS_ALL, 0U);
    for (int on = 0; on < 2; on++) {
        vphone_blkio_options_t o = { .no_read_ahead = !on };
        vphone_blkio_t *e = open_engine(s->url, &o);
        static uint8_t r[65536];
        for (uint64_t off = 0; off < sizeof(g_cbuf); off += sizeof(r)) {
            CHECK(io(e, VPHONE_BLKIO_READ, off, r, sizeof(r)) == 0 && has_pattern(r, off, sizeof(r), 7U), "read");
            usleep(300);
        }
        vphone_blkio_stats_t v = stats(e);
        if (on) CHECK(v.read_ahead_chunks > 30U && v.read_hit_bytes > sizeof(g_cbuf) / 2U, "ahead %llu hits %llu",
                      v.read_ahead_chunks, v.read_hit_bytes);
        else CHECK(v.read_ahead_chunks == 0U && v.read_hit_bytes == 0U, "read-ahead although disabled");
        CHECK(vphone_blkio_close(e) == 0, "close");
    }
    fake_server_stop(s);
    fake_store_free(&st);
}

static void test_boot_set(void) {
    fake_store_t st;
    fake_store_init(&st, sizeof(g_cbuf));
    store_set(&st, 8U);
    fake_server_t *s = fake_server_start(&st, tmp_path("bs.sock"), FAKE_FLAGS_ALL, 100U);
    const char *set = tmp_path("boot.set"), *cache = tmp_path("boot.cache");
    (void)unlink(set);
    (void)unlink(cache);
    vphone_blkio_options_t o = { .cache_path = cache, .cache_mb = 8U, .volume_epoch = "1", .boot_set_path = set,
                                 .no_read_ahead = true, .boot_set_seconds = 30U };
    static const uint32_t k_chunks[] = { 40, 41, 42, 43, 44, 3, 17, 18, 60, 5 };
    static uint8_t r[65536];
    vphone_blkio_t *e = open_engine(s->url, &o);
    for (uint32_t i = 0; i < 10U; i++) CHECK(io(e, VPHONE_BLKIO_READ, k_chunks[i] * 65536ULL, r, 4096U) == 0, "read");
    CHECK(vphone_blkio_close(e) == 0, "close");
    uint32_t n = 0, *v = blkio_bootset_load(set, sizeof(g_cbuf), &n);
    CHECK(v && n == 10U && memcmp(v, k_chunks, sizeof(k_chunks)) == 0, "boot set has %u entries", n);
    free(v);

    o.volume_epoch = "2"; /* The next boot starts with an empty cache and fetches the set by itself */
    e = open_engine(s->url, &o);
    for (int i = 0; i < 200 && stats(e).cache_used < 10U; i++) usleep(10000);
    CHECK(stats(e).boot_prefetch_chunks == 10U && stats(e).cache_used == 10U, "prefetched %llu, cached %llu",
          stats(e).boot_prefetch_chunks, stats(e).cache_used);
    for (uint32_t i = 0; i < 10U; i++) {
        uint64_t off = k_chunks[i] * 65536ULL;
        CHECK(io(e, VPHONE_BLKIO_READ, off, r, 65536U) == 0 && has_pattern(r, off, 65536U, 8U), "prefetched data");
    }
    CHECK(stats(e).read_hit_bytes == 10U * 65536U, "hits %llu", stats(e).read_hit_bytes);
    CHECK(vphone_blkio_close(e) == 0, "close");
    /* A damaged or foreign file is ignored. */
    int fd = open(set, O_RDWR);
    (void)pwrite(fd, "\xff\xff\xff\xff", 4, 32);
    close(fd);
    CHECK(!blkio_bootset_load(set, sizeof(g_cbuf), &n) && n == 0U, "damaged boot set accepted");
    fake_server_stop(s);
    fake_store_free(&st);
}

/* ---- Trace, injection, file backend ---- */

struct host_test_disk {
    pthread_mutex_t lock;
    unsigned flushes;
    unsigned trims;
    uint8_t bytes[2U << 20];
};

static int host_test_transfer(void *ctx, uint8_t kind, uint64_t offset, void *buf, uint32_t len) {
    struct host_test_disk *disk = ctx;
    CHECK(offset <= sizeof(disk->bytes) && len <= sizeof(disk->bytes) - offset, "host disk bounds");
    if (kind == VPHONE_BLKIO_READ && offset >= (1U << 20) + 4096U) return -1;
    if (kind == VPHONE_BLKIO_READ && offset >= 1U << 20) return EIO;
    int err = 0;
    pthread_mutex_lock(&disk->lock);
    switch (kind) {
    case VPHONE_BLKIO_READ: memcpy(buf, disk->bytes + offset, len); break;
    case VPHONE_BLKIO_WRITE: memcpy(disk->bytes + offset, buf, len); break;
    case VPHONE_BLKIO_FLUSH: disk->flushes++; break;
    case VPHONE_BLKIO_TRIM:
        disk->trims++;
        memset(disk->bytes + offset, 0, len);
        break;
    case VPHONE_BLKIO_WRITE_ZEROES: memset(disk->bytes + offset, 0, len); break;
    default: err = EINVAL;
    }
    pthread_mutex_unlock(&disk->lock);
    return err;
}

static void test_host_disk(void) {
    char err[256];
    const char *url = "host://root";
    CHECK(vphone_blkio_is_url(url), "host URL");
    CHECK(!vphone_blkio_open(url, false, NULL, err, sizeof(err)), "no implicit disk");
    static struct host_test_disk disk = { .lock = PTHREAD_MUTEX_INITIALIZER };
    vphone_blkio_options_t o = {
        .host = { &disk, sizeof(disk.bytes), host_test_transfer },
        .no_read_ahead = true, .no_memory_cache = true,
    };
    vphone_blkio_t *e = open_engine(url, &o);
    static uint8_t expected[384U << 10], actual[sizeof(expected)];
    pattern(expected, 512, sizeof(expected), 5U);
    CHECK(io(e, VPHONE_BLKIO_WRITE, 512, expected, sizeof(expected)) == 0, "cross-chunk write");
    CHECK(io(e, VPHONE_BLKIO_BARRIER, 0, NULL, 0) == 0, "barrier");
    CHECK(finish(start(e, VPHONE_BLKIO_WRITE, VPHONE_BLKIO_F_FUA, 512, expected, 4096)) == 0, "FUA");
    CHECK(io(e, VPHONE_BLKIO_WRITE_ZEROES, 4096, NULL, 4096) == 0, "zero");
    memset(expected + 4096 - 512, 0, 4096);
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush");
    CHECK(io(e, VPHONE_BLKIO_READ, 512, actual, sizeof(actual)) == 0, "read");
    CHECK(!memcmp(expected, actual, sizeof(actual)), "round trip");
    CHECK(io(e, VPHONE_BLKIO_TRIM, 8192, NULL, 4096) == 0, "trim");
    memset(expected + 8192 - 512, 0, 4096);
    /* Issue concurrent reads across the worker pool to exercise transfer() concurrency. */
    static uint8_t conc_buf[8][4096];
    struct sync *conc[8];
    for (unsigned i = 0; i < 8U; i++)
        conc[i] = start(e, VPHONE_BLKIO_READ, 0, 16384ULL + i * 4096ULL, conc_buf[i], 4096U);
    for (unsigned i = 0; i < 8U; i++) {
        CHECK(finish(conc[i]) == 0, "concurrent host read");
        CHECK(!memcmp(expected + 16384U - 512U + i * 4096U, conc_buf[i], 4096U), "concurrent host read data");
    }
    CHECK(io(e, VPHONE_BLKIO_READ, 1U << 20, actual, 512) == EIO, "propagate host read errors");
    CHECK(io(e, VPHONE_BLKIO_READ, (1U << 20) + 4096U, actual, 512) == EIO, "map negative host return to EIO");
    CHECK(io(e, VPHONE_BLKIO_READ, sizeof(disk.bytes), actual, 512) != 0, "out of bounds");
    CHECK(vphone_blkio_close(e) == 0, "close");
    CHECK(disk.flushes && disk.trims && !memcmp(expected, disk.bytes + 512, sizeof(expected)), "flushed contents");
    e = vphone_blkio_open(url, true, &o, err, sizeof(err));
    CHECK(e && io(e, VPHONE_BLKIO_WRITE, 0, expected, 512) != 0, "read-only host disk");
    CHECK(vphone_blkio_close(e) == 0, "close read-only disk");

    /* A boot set still needs the auxiliary pool when there is no file cache. */
    o.boot_set_path = tmp_path("host-boot.set");
    (void)unlink(o.boot_set_path);
    e = open_engine(url, &o);
    CHECK(io(e, VPHONE_BLKIO_READ, 65536U, actual, 4096U) == 0, "record boot read");
    CHECK(vphone_blkio_close(e) == 0, "close boot recorder");
    uint32_t n = 0;
    uint32_t *chunks = blkio_bootset_load(o.boot_set_path, sizeof(disk.bytes), &n);
    CHECK(chunks && n == 1U && chunks[0] == 1U, "read boot set without cache");
    free(chunks);
}

static void test_trace_and_injection(void) {
    const char *img = tmp_path("local.img"), *trace = tmp_path("t.trace");
    int fd = open(img, O_RDWR | O_CREAT | O_TRUNC, 0600);
    CHECK(ftruncate(fd, 4 << 20) == 0, "ftruncate");
    close(fd);
    char url[300];
    snprintf(url, sizeof(url), "file://%s", img);
    vphone_blkio_options_t o = { .trace_path = trace, .inject_read_us = 20000U, .inject_write_us = 40000U,
                                 .no_memory_cache = true, .no_write_behind = true };
    vphone_blkio_t *e = open_engine(url, &o);
    static uint8_t buf[8][4096];
    uint64_t t0 = ms_now();
    struct sync *r[8];
    for (uint32_t i = 0; i < 8U; i++) r[i] = start(e, VPHONE_BLKIO_READ, 0, i * 65536U, buf[i], 4096U);
    for (uint32_t i = 0; i < 8U; i++) CHECK(finish(r[i]) == 0, "read");
    uint64_t dt = ms_now() - t0;
    CHECK(dt >= 19U && dt < 100U, "8 parallel reads with 20 ms each took %llu ms", dt); /* Not one after another */
    t0 = ms_now();
    CHECK(io(e, VPHONE_BLKIO_WRITE, 0, buf[0], 4096U) == 0, "write");
    CHECK(ms_now() - t0 >= 39U, "write latency not injected");
    CHECK(vphone_blkio_close(e) == 0, "close");
    size_t n = 0;
    uint64_t disk = 0;
    vphone_blktrace_rec_t *v = vphone_blktrace_load(trace, &n, &disk);
    CHECK(v && n == 9U && disk == 4U << 20, "trace has %zu records", n);
    uint32_t depth = 0;
    for (size_t i = 0; i < n; i++) {
        CHECK(v[i].latency_ns >= 19000000U && v[i].length == 4096U, "record %zu", i);
        if (v[i].depth > depth) depth = v[i].depth;
    }
    CHECK(depth == 8U, "depth %u", depth);
    free(v);
    CHECK(vphone_blktrace_summarize(trace) == 0, "summary");
}

static void test_kick_batches_requests(void) {
    fake_store_t st;
    fake_store_init(&st, 16U << 20);
    pattern(st.vol, 0, 16U << 20, 77U);
    memcpy(st.stable, st.vol, 16U << 20);
    fake_server_t *s = fake_server_start(&st, tmp_path("batch.sock"), FAKE_FLAGS_ALL, 0U);
    vphone_blkio_options_t o = { .nbd_connections = 1U, .no_memory_cache = true };
    vphone_blkio_t *e = open_engine(s->url, &o);
    CHECK(io(e, VPHONE_BLKIO_FLUSH, 0ULL, NULL, 0U) == 0, "session up");

    /* 32 non-adjacent 4 KiB reads submitted before a single kick must leave in one writev(). */
    enum { N = 32 };
    static uint8_t rbufs[N][4096], wbufs[8][4096];
    struct sync *rs[N], *ws[8];
    atomic_store(&s->recv_calls, 0U);
    atomic_store(&s->max_recv_bytes, 0U);
    for (uint32_t i = 0; i < N; i++) {
        uint64_t off = (uint64_t)i * 2ULL * BLKIO_CHUNK_SIZE; /* Separate 64 KiB chunks so read_op_locked keeps N ops */
        rs[i] = start_no_kick(e, VPHONE_BLKIO_READ, 0U, off, rbufs[i], sizeof(rbufs[i]));
    }
    CHECK(atomic_load(&s->recv_calls) == 0U, "requests sent before kick");
    vphone_blkio_kick(e);
    for (uint32_t i = 0; i < N; i++) {
        uint64_t off = (uint64_t)i * 2ULL * BLKIO_CHUNK_SIZE;
        CHECK(finish(rs[i]) == 0, "read %u", i);
        CHECK(has_pattern(rbufs[i], off, sizeof(rbufs[i]), 77U), "read %u data", i);
    }
    uint32_t rcalls = atomic_load(&s->recv_calls), max_b = atomic_load(&s->max_recv_bytes);
    CHECK(max_b >= 16U * 28U && rcalls <= 4U, "expected coalesced recvs for %uB, got %u calls (max %uB)",
          N * 28U, rcalls, max_b);

    /* Non-adjacent writes + flush submitted together also coalesce on the sender thread. */
    atomic_store(&s->recv_calls, 0U);
    atomic_store(&s->max_recv_bytes, 0U);
    for (uint32_t i = 0; i < 8U; i++) {
        uint64_t off = ((uint64_t)i * 2ULL + 1ULL) * BLKIO_CHUNK_SIZE;
        pattern(wbufs[i], off, sizeof(wbufs[i]), 91U + i);
        ws[i] = start_no_kick(e, VPHONE_BLKIO_WRITE, 0U, off, wbufs[i], sizeof(wbufs[i]));
    }
    struct sync *fl = start_no_kick(e, VPHONE_BLKIO_FLUSH, 0U, 0ULL, NULL, 0U);
    vphone_blkio_kick(e);
    for (uint32_t i = 0; i < 8U; i++) CHECK(finish(ws[i]) == 0, "write %u", i);
    CHECK(finish(fl) == 0, "flush");
    for (uint32_t i = 0; i < 8U; i++) {
        uint64_t off = ((uint64_t)i * 2ULL + 1ULL) * BLKIO_CHUNK_SIZE;
        CHECK(has_pattern(st.stable + off, off, sizeof(wbufs[i]), 91U + i), "stable write %u", i);
    }
    CHECK(atomic_load(&s->max_recv_bytes) >= 6U * (28U + 4096U), "writes were not coalesced (max %uB)",
          atomic_load(&s->max_recv_bytes));

    CHECK(vphone_blkio_close(e) == 0, "close");
    fake_server_stop(s);
    (void)unlink(tmp_path("batch.sock"));
    fake_store_free(&st);
}

bool g_structured_stress;

static void test_structured_replies(void) {
    fake_store_t st;
    fake_store_init(&st, 8U << 20);
    /* Sparse layout: mostly holes with scattered non-zero islands across 64 KiB chunk boundaries. */
    pattern(st.vol + 4096U, 4096U, 8192U, 11U);
    pattern(st.vol + 60U * 1024U, 60U * 1024U, 16384U, 22U);
    pattern(st.vol + 192U * 1024U, 192U * 1024U, 4096U, 33U);
    memcpy(st.stable, st.vol, 8U << 20);

    fake_server_t *s = fake_server_start(&st, tmp_path("sr.sock"), FAKE_FLAGS_ALL, 25U);
    atomic_store(&s->structured_reply, true);
    vphone_blkio_options_t o = { .nbd_connections = 3U, .no_memory_cache = true, .reconnect_timeout_s = 10U };
    vphone_blkio_t *e = open_engine(s->url, &o);

    static uint8_t rbuf[512U * 1024U];
    memset(rbuf, 0xa5, sizeof(rbuf)); /* Non-zero poison to prove OFFSET_HOLE zeroes every hole byte */
    CHECK(io(e, VPHONE_BLKIO_READ, 0ULL, rbuf, sizeof(rbuf)) == 0, "sparse read");
    CHECK(memcmp(rbuf, st.vol, sizeof(rbuf)) == 0, "sparse read mismatch");
    CHECK(atomic_load(&s->hole_chunks) >= 3ULL && atomic_load(&s->data_chunks) >= 3ULL,
          "expected hole & data chunks (holes=%llu data=%llu)",
          (unsigned long long)atomic_load(&s->hole_chunks), (unsigned long long)atomic_load(&s->data_chunks));
    CHECK(atomic_load(&s->wire_read_bytes) < 64U * 1024U,
          "512 KiB sparse read sent %llu wire bytes", (unsigned long long)atomic_load(&s->wire_read_bytes));

    /* Out-of-order structured chunks (descending offsets) must reassemble identically. */
    atomic_store(&s->sr_reverse_chunks, true);
    memset(rbuf, 0x5a, 256U * 1024U);
    CHECK(io(e, VPHONE_BLKIO_READ, 0ULL, rbuf, 256U * 1024U) == 0, "reverse-chunk read");
    CHECK(memcmp(rbuf, st.vol, 256U * 1024U) == 0, "reverse-chunk mismatch");
    atomic_store(&s->sr_reverse_chunks, false);

    /* Structured error chunk (NBD_REPLY_TYPE_ERROR) surfaces the exact errno without breaking the session. */
    atomic_store(&s->fail_read, 28); /* NBD_ENOSPC -> ENOSPC */
    CHECK(io(e, VPHONE_BLKIO_READ, 0ULL, rbuf, 4096U) == ENOSPC, "structured error errno");
    CHECK(stats(e).reconnects == 0ULL, "single-endpoint structured error caused reconnect");

    /* Malformed structured chunks (incomplete coverage, overlapping chunks, out-of-bounds) must trigger reconnect
     * rather than returning uninitialized or corrupted buffers. */
    static const int k_bad_sr[] = { FAKE_SR_TRUNCATED_COVER, FAKE_SR_OVERLAP, FAKE_SR_OUT_OF_BOUNDS };
    for (uint32_t i = 0; i < sizeof(k_bad_sr) / sizeof(k_bad_sr[0]); i++) {
        uint64_t before = stats(e).reconnects;
        atomic_store(&s->mode_once, k_bad_sr[i]);
        memset(rbuf, 0xcc, 65536U);
        CHECK(io(e, VPHONE_BLKIO_READ, 0ULL, rbuf, 65536U) == 0, "recover from bad sr mode %d", k_bad_sr[i]);
        CHECK(memcmp(rbuf, st.vol, 65536U) == 0, "data after bad sr mode %d", k_bad_sr[i]);
        CHECK(stats(e).reconnects > before, "bad sr mode %d went unnoticed", k_bad_sr[i]);
    }

    CHECK(vphone_blkio_close(e) == 0, "close");
    fake_server_stop(s);
    (void)unlink(tmp_path("sr.sock"));
    fake_store_free(&st);

    g_structured_stress = true;
    for (int fault = 0; fault < FAULT_KINDS; fault++) {
        stress_once(F_ALL, fault, 3U, FAKE_FLAGS_ALL, stress_ops() / 2U);
        stress_once(0U, fault, 3U, FAKE_FLAGS_ALL, stress_ops() / 2U);
    }
    g_structured_stress = false;
}

static void test_options(void) {
    vphone_blkio_options_t o = { 0 };
    CHECK(vphone_blkio_parse_option(&o, "--disk", "x") == 0, "--disk is not ours");
    CHECK(vphone_blkio_parse_option(&o, "--disk-no-write-behind", NULL) == 1 && o.no_write_behind, "flag");
    CHECK(vphone_blkio_parse_option(&o, "--disk-write-buffer-mb", "32") == 2 && o.write_buffer_kb == 32768U, "size");
    CHECK(vphone_blkio_parse_option(&o, "--disk-write-buffer-mb", "32x") == -1, "garbage");
    CHECK(vphone_blkio_parse_option(&o, "--disk-cache-mb", "-1") == -1, "negative");
    CHECK(vphone_blkio_parse_option(&o, "--disk-cache", NULL) == -1, "missing value");
    CHECK(vphone_blkio_parse_option(&o, "--disk-reconnect-timeout", "forever") == 2 && o.reconnect_timeout_s == UINT32_MAX,
          "forever");
}

/* ---- The real server ---- */

static void test_qemu_nbd(void) {
    const char *bin = getenv("QEMU_NBD") ? getenv("QEMU_NBD") : "/opt/homebrew/bin/qemu-nbd";
    if (access(bin, X_OK) != 0) {
        printf("    skipped: no %s\n", bin);
        return;
    }
    const char *img = tmp_path("q.img"), *sock = tmp_path("q.sock"), *cache = tmp_path("q.cache");
    int fd = open(img, O_RDWR | O_CREAT | O_TRUNC, 0600);
    CHECK(ftruncate(fd, STRESS_DISK) == 0, "ftruncate");
    char url[300], k_arg[200];
    char *const argv[] = { (char *)(uintptr_t)bin, "--persistent", "--shared=3", "--format=raw", "--discard=unmap",
                           "--export-name=disk", "--bind=127.0.0.1", k_arg, (char *)(uintptr_t)img, NULL };
    /* The engine is checked against the image itself, so the store only lends its buffers. */
    fake_store_t st;
    fake_store_init(&st, STRESS_DISK);
    struct model m;
    model_init(&m, &st, STRESS_DISK);
    for (uint32_t conns = 1; conns <= 3U; conns += 2U) {
        if (conns == 1U) {
            snprintf(url, sizeof(url), "nbd+unix:///disk?socket=%s", sock);
            snprintf(k_arg, sizeof(k_arg), "--socket=%s", sock);
        } else {
            uint32_t port = 20000U + (uint32_t)getpid() % 20000U;
            snprintf(url, sizeof(url), "nbd://127.0.0.1:%u/disk", port);
            snprintf(k_arg, sizeof(k_arg), "--port=%u", port);
        }
        (void)unlink(sock);
        pid_t pid = 0;
        CHECK(posix_spawn(&pid, bin, NULL, NULL, argv, environ) == 0, "spawn");
        vphone_blkio_options_t o = { .nbd_connections = conns, .cache_path = cache, .cache_mb = 3U, .memory_cache_kb = 1024U,
                                     .write_buffer_kb = 1024U, .volume_epoch = "q" };
        vphone_blkio_t *e = open_engine(url, &o);
        static uint8_t w[4096], r[4096];
        for (uint32_t i = 0; i < 600U; i++) {
            uint64_t off = (rng() % (STRESS_DISK / 4096U)) * 4096U;
            uint32_t id = m.next_id++;
            fill_sectors(w, off, sizeof(w), id);
            CHECK(io(e, VPHONE_BLKIO_WRITE, off, w, sizeof(w)) == 0, "write");
            for (uint64_t k = off / 512U; k < off / 512U + 8U; k++) m.submitted[k] = id;
            uint64_t ro = (rng() % (STRESS_DISK / 4096U)) * 4096U;
            CHECK(io(e, VPHONE_BLKIO_READ, ro, r, sizeof(r)) == 0, "read");
            for (uint32_t k = 0; k < 8U; k++) {
                CHECK(read_tag(r + k * 512U, ro / 512U + k) == m.submitted[ro / 512U + k], "wrong data at %llu", ro);
            }
            if (i % 50U == 0U) CHECK(io(e, VPHONE_BLKIO_FLUSH, 0, NULL, 0) == 0, "flush");
            if (i % 60U == 0U) CHECK(io(e, VPHONE_BLKIO_BARRIER, 0, NULL, 0) == 0, "barrier");
            if (i == 300U) { /* Kill the server; its replacement serves the same file */
                kill(pid, SIGKILL);
                waitpid(pid, NULL, 0);
                (void)unlink(sock);
                CHECK(posix_spawn(&pid, bin, NULL, NULL, argv, environ) == 0, "respawn");
            }
        }
        uint64_t trim = 1U << 20;
        CHECK(io(e, VPHONE_BLKIO_TRIM, trim, NULL, 65536U) == 0, "trim");
        CHECK(io(e, VPHONE_BLKIO_WRITE_ZEROES, 2U * trim, NULL, 81920U) == 0, "write zeroes");
        for (uint64_t k = trim / 512U; k < trim / 512U + 128U; k++) m.submitted[k] = 0U;
        for (uint64_t k = 2U * trim / 512U; k < 2U * trim / 512U + 160U; k++) m.submitted[k] = 0U;
        uint64_t rc = stats(e).reconnects;
        CHECK(rc >= 1U, "no reconnect after killing qemu-nbd");
        CHECK(vphone_blkio_close(e) == 0, "close");
        kill(pid, SIGTERM);
        waitpid(pid, NULL, 0);
        for (uint64_t k = 0; k < m.sectors; k++) {
            uint8_t sec[512];
            CHECK(pread(fd, sec, sizeof(sec), (off_t)(k * 512U)) == 512, "pread");
            CHECK(read_tag(sec, k) == m.submitted[k], "image sector %llu holds %u, expected %u", k, read_tag(sec, k), m.submitted[k]);
        }
    }
    close(fd);
    model_free(&m);
    fake_store_free(&st);
}

/* ---- Runner ---- */

#define T(name) { #name, test_##name }
static const struct { const char *name; void (*fn)(void); } k_tests[] = {
    T(options), T(bad_requests), T(stress_features), T(stress_drop), T(stress_crash), T(stress_late_answers), T(stress_trims),
    T(stress_failover), T(stress_multi_conn), T(stress_server_flags), T(flush_waits), T(flush_survives_server_crash),
    T(barrier_order), T(barrier_is_flush), T(flush_passes_trims), T(trims_fill_the_buffer), T(trim_order_across_reconnect),
    T(close_waits_for_trims), T(trims_end_with_the_engine), T(acked_but_unflushed_is_replayed), T(outage_gives_up),
    T(close_during_outage), T(failover), T(stress_storage_errors), T(storage_error_moves_on), T(storage_other_errors), T(storage_flush_loses_writes),
    T(storage_cache_after_failure), T(storage_error_timeout), T(storage_error_recovers), T(storage_refuses_trims),
    T(storage_error_at_close), T(storage_stall_moves_on), T(storage_stall_timeout), T(storage_slow_servers), T(stall_one_endpoint),
    T(storage_flush_cover), T(errors), T(malformed_replies), T(malformed_handshake), T(back_pressure), T(cache_trust), T(cache_endpoints), T(cache_eviction),
    T(read_ahead), T(boot_set), T(host_disk), T(trace_and_injection), T(kick_batches_requests), T(structured_replies), T(qemu_nbd),
};

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
    signal(SIGPIPE, SIG_IGN);
    g_self = argv[0];
    if (argc == 5 && !strcmp(argv[1], "__attach")) return child_attach(argv[2], argv[3], argv[4]);
    const char *seed = getenv("BLKIO_SEED");
    g_seed = seed ? strtoull(seed, NULL, 0) : (blkio_now_ns() | 1ULL);
    snprintf(g_dir, sizeof(g_dir), "/tmp/blkio.%d", (int)getpid()); /* Short enough for socket paths */
    CHECK(mkdir(g_dir, 0700) == 0, "mkdir %s", g_dir);
    printf("seed %llu, files in %s\n", g_seed, g_dir);
    if (!getenv("BLKIO_LOG")) (void)freopen(tmp_path("log"), "w", stderr);
    for (size_t i = 0; i < sizeof(k_tests) / sizeof(k_tests[0]); i++) {
        bool run = argc < 2;
        for (int a = 1; a < argc; a++) run |= strstr(k_tests[i].name, argv[a]) != NULL;
        if (!run) continue;
        g_test = k_tests[i].name;
        uint64_t t0 = ms_now();
        k_tests[i].fn();
        printf("ok   %-34s %6llu ms\n", k_tests[i].name, ms_now() - t0);
    }
    static const char *const k_files[] = { "a.sock", "b.sock", "log", "stress.cache", "o.cache", "trust.cache", "evict.cache", "endpoints.cache", "sf.cache",
                                           "boot.cache", "boot.set", "host-boot.set", "local.img", "t.trace", "q.img", "q.sock", "q.cache" };
    for (size_t i = 0; i < sizeof(k_files) / sizeof(k_files[0]); i++) (void)unlink(tmp_path(k_files[i]));
    (void)rmdir(g_dir);
    return 0;
}
