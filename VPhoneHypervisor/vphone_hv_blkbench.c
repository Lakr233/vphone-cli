#define _DARWIN_C_SOURCE
#include "vphone_hv_blkio.h"

#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/*
 * blkbench: the disk engine of vphone-hv without a guest.
 *
 * Every workload opens the disk anew with the given engine options, keeps a fixed number of requests
 * outstanding, and reports the time from submit to completion. The replay submits the requests of a
 * recorded trace in order, each as soon as no more requests are outstanding than when it was recorded.
 */

#define MAX_QD 1024U

struct bench;
struct slot {
    vphone_blkio_req_t req;
    struct iovec       iov;
    struct bench      *b;
    uint64_t           t0;
    struct slot       *next;
};

struct bench {
    vphone_blkio_t *e;
    pthread_mutex_t lock;
    pthread_cond_t  cond;
    struct slot     slots[MAX_QD], *free;
    uint32_t        outstanding;
    uint32_t       *lat[VPHONE_BLKIO_WRITE_ZEROES + 1]; /* 100 ns units */
    size_t          nlat[VPHONE_BLKIO_WRITE_ZEROES + 1], cap[VPHONE_BLKIO_WRITE_ZEROES + 1];
    uint64_t        bytes[VPHONE_BLKIO_WRITE_ZEROES + 1];
    int             error;
};

static const char *const k_ops[] = { "read", "write", "flush", "barrier", "trim", "write-zeroes" };

static void on_done(vphone_blkio_req_t *req, int status) {
    struct slot *s = req->user;
    struct bench *b = s->b;
    uint64_t dt = (vphone_blktrace_now() - s->t0) / 100ULL;
    pthread_mutex_lock(&b->lock);
    uint8_t op = req->op;
    if (b->nlat[op] == b->cap[op]) {
        b->cap[op] = b->cap[op] ? b->cap[op] * 2U : 65536U;
        b->lat[op] = realloc(b->lat[op], b->cap[op] * sizeof(uint32_t));
        if (!b->lat[op]) abort();
    }
    b->lat[op][b->nlat[op]++] = dt > UINT32_MAX ? UINT32_MAX : (uint32_t)dt;
    b->bytes[op] += req->length;
    if (status && !b->error) b->error = status;
    s->next = b->free;
    b->free = s;
    b->outstanding--;
    pthread_cond_signal(&b->cond);
    pthread_mutex_unlock(&b->lock);
}

static void bench_init(struct bench *b, vphone_blkio_t *e, uint32_t qd, size_t buf_len) {
    memset(b, 0, sizeof(*b));
    b->e = e;
    pthread_mutex_init(&b->lock, NULL);
    pthread_cond_init(&b->cond, NULL);
    for (uint32_t i = 0; i < qd; i++) {
        struct slot *s = &b->slots[i];
        s->b = b;
        s->iov.iov_base = valloc(buf_len);
        s->iov.iov_len = buf_len;
        if (!s->iov.iov_base) abort();
        arc4random_buf(s->iov.iov_base, buf_len);
        s->next = b->free;
        b->free = s;
    }
}

static void bench_free(struct bench *b) {
    for (uint32_t i = 0; i < MAX_QD; i++) free(b->slots[i].iov.iov_base);
    for (uint32_t i = 0; i <= VPHONE_BLKIO_WRITE_ZEROES; i++) free(b->lat[i]);
}

/* Waits until fewer than max requests are outstanding, then submits. */
static void issue(struct bench *b, uint32_t max, uint8_t op, uint8_t flags, uint64_t off, uint64_t len) {
    pthread_mutex_lock(&b->lock);
    if (b->outstanding >= max || !b->free) {
        pthread_mutex_unlock(&b->lock);
        vphone_blkio_kick(b->e);
        pthread_mutex_lock(&b->lock);
        while (b->outstanding >= max || !b->free) pthread_cond_wait(&b->cond, &b->lock);
    }
    struct slot *s = b->free;
    b->free = s->next;
    b->outstanding++;
    pthread_mutex_unlock(&b->lock);
    s->t0 = vphone_blktrace_now();
    s->req = (vphone_blkio_req_t){ .op = op, .flags = flags, .offset = off, .length = len, .iov = &s->iov, .iovcnt = 1U,
                                   .done = on_done, .user = s };
    vphone_blkio_submit(b->e, &s->req);
}

static void settle(struct bench *b) {
    vphone_blkio_kick(b->e);
    pthread_mutex_lock(&b->lock);
    while (b->outstanding) pthread_cond_wait(&b->cond, &b->lock);
    pthread_mutex_unlock(&b->lock);
}

static int cmp_u32(const void *a, const void *b) {
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return x < y ? -1 : x > y;
}

static void report(struct bench *b, const char *name, uint64_t ns) {
    double secs = (double)ns / 1e9;
    vphone_blkio_stats_t st;
    vphone_blkio_get_stats(b->e, &st);
    for (uint32_t op = 0; op <= VPHONE_BLKIO_WRITE_ZEROES; op++) {
        size_t n = b->nlat[op];
        if (!n) continue;
        uint32_t *v = b->lat[op];
        qsort(v, n, sizeof(*v), cmp_u32);
        double sum = 0;
        for (size_t i = 0; i < n; i++) sum += v[i];
        printf("%-18s %-7s %9zu ops %9.0f /s %8.1f MB/s  us: mean %8.1f p50 %8.1f p90 %8.1f p99 %8.1f max %9.1f", name,
               k_ops[op], n, (double)n / secs, (double)b->bytes[op] / 1e6 / secs, sum / (double)n / 10.0,
               v[(n - 1U) / 2U] / 10.0, v[(size_t)((double)(n - 1U) * 0.9)] / 10.0,
               v[(size_t)((double)(n - 1U) * 0.99)] / 10.0, v[n - 1U] / 10.0);
        if (op == VPHONE_BLKIO_READ && st.read_bytes) {
            printf("  cached %.0f%%", 100.0 * (double)st.read_hit_bytes / (double)st.read_bytes);
        }
        printf("\n");
    }
    if (b->error) printf("%-18s FAILED: %s\n", name, strerror(b->error));
}

struct work { const char *name; uint8_t op; bool random, flush; uint32_t len, qd; };

static const struct work k_work[] = {
    { "randread-4k-qd1", VPHONE_BLKIO_READ, true, false, 4096U, 1U },
    { "randread-4k-qd32", VPHONE_BLKIO_READ, true, false, 4096U, 32U },
    { "seqread-64k", VPHONE_BLKIO_READ, false, false, 65536U, 4U },
    { "seqread-1m", VPHONE_BLKIO_READ, false, false, 1048576U, 4U },
    { "seqwrite-64k", VPHONE_BLKIO_WRITE, false, false, 65536U, 4U },
    { "seqwrite-1m", VPHONE_BLKIO_WRITE, false, false, 1048576U, 4U },
    { "write-flush-4k", VPHONE_BLKIO_WRITE, true, true, 4096U, 1U },
};

struct args {
    const char *url, *only, *replay;
    uint64_t    span;
    uint32_t    seconds, qd;
    bool        writes, think;
    vphone_blkio_options_t io;
};

static vphone_blkio_t *open_disk(const struct args *a, const char *trace_suffix) {
    char url[2048], err[512], trace[1024];
    snprintf(url, sizeof(url), "%s%s", vphone_blkio_is_url(a->url) ? "" : "file://", a->url);
    vphone_blkio_options_t io = a->io;
    if (io.trace_path && trace_suffix) { /* One trace per workload */
        snprintf(trace, sizeof(trace), "%s.%s", io.trace_path, trace_suffix);
        io.trace_path = trace;
    }
    vphone_blkio_t *e = vphone_blkio_open(url, !a->writes, &io, err, sizeof(err));
    if (!e) fprintf(stderr, "blkbench: %s\n", err);
    return e;
}

static int close_disk(struct bench *b, const char *name) {
    int rc = b->error;
    int crc = vphone_blkio_close(b->e);
    if (crc) fprintf(stderr, "blkbench: %s: writes lost: %s\n", name, strerror(crc));
    bench_free(b);
    return rc || crc;
}

static int run_work(const struct args *a, const struct work *w) {
    vphone_blkio_t *e = open_disk(a, w->name);
    if (!e) return 1;
    static struct bench b;
    uint32_t qd = a->qd ? a->qd : w->qd;
    bench_init(&b, e, qd, w->len);
    uint64_t size = vphone_blkio_size(e);
    if (a->span && a->span < size) size = a->span;
    uint64_t blocks = size / w->len, pos = 0;
    if (blocks == 0U) {
        fprintf(stderr, "blkbench: disk too small for %s\n", w->name);
        return close_disk(&b, w->name);
    }
    uint64_t t0 = vphone_blktrace_now(), end = t0 + a->seconds * 1000000000ULL;
    uint32_t batch = 0;
    while (vphone_blktrace_now() < end && !b.error) {
        uint64_t k = w->random ? (((uint64_t)arc4random() << 32) | arc4random()) % blocks : pos++ % blocks;
        issue(&b, qd, w->op, 0, k * w->len, w->len);
        if (w->flush) issue(&b, qd, VPHONE_BLKIO_FLUSH, 0, 0, 0);
        if (++batch % 8U == 0U || qd < 8U) vphone_blkio_kick(e);
    }
    if (w->op == VPHONE_BLKIO_WRITE && !w->flush) {
        /* What counts is data on the server, not in our buffer. */
        issue(&b, qd, VPHONE_BLKIO_FLUSH, 0, 0, 0);
    }
    settle(&b);
    report(&b, w->name, vphone_blktrace_now() - t0);
    return close_disk(&b, w->name);
}

static int run_replay(const struct args *a) {
    size_t n = 0;
    uint64_t disk = 0, skipped = 0, max_len = 4096U;
    vphone_blktrace_rec_t *v = vphone_blktrace_load(a->replay, &n, &disk);
    if (!v || n == 0U) {
        fprintf(stderr, "blkbench: %s: no usable trace\n", a->replay);
        free(v);
        return 1;
    }
    vphone_blkio_t *e = open_disk(a, NULL);
    if (!e) {
        free(v);
        return 1;
    }
    for (size_t i = 0; i < n; i++) {
        if (v[i].op <= VPHONE_BLKIO_WRITE && v[i].length > max_len && v[i].length <= (64U << 20)) max_len = v[i].length;
    }
    uint32_t qd = 1;
    for (size_t i = 0; i < n; i++) if (v[i].depth > qd) qd = v[i].depth;
    if (qd > MAX_QD) qd = MAX_QD;
    static struct bench b;
    bench_init(&b, e, qd, (size_t)max_len);
    uint64_t size = vphone_blkio_size(e), t0 = vphone_blktrace_now(), idle_at = v[0].t_ns, recorded_io = 0;
    for (size_t i = 0; i < n && !b.error; i++) {
        const vphone_blktrace_rec_t *r = &v[i];
        bool write = r->op != VPHONE_BLKIO_READ && r->op != VPHONE_BLKIO_FLUSH && r->op != VPHONE_BLKIO_BARRIER;
        uint64_t gap = r->t_ns > idle_at ? r->t_ns - idle_at : 0ULL;
        if (r->t_ns + r->latency_ns > idle_at) {
            recorded_io += r->t_ns + r->latency_ns - (r->t_ns > idle_at ? r->t_ns : idle_at);
            idle_at = r->t_ns + r->latency_ns;
        }
        if (r->op > VPHONE_BLKIO_WRITE_ZEROES || (write && !a->writes) || r->offset > size || r->length > size - r->offset ||
            (r->op <= VPHONE_BLKIO_WRITE && r->length > max_len)) {
            skipped++;
            continue;
        }
        if (a->think && gap) {
            settle(&b);
            usleep((useconds_t)(gap / 1000ULL > 1000000ULL ? 1000000ULL : gap / 1000ULL));
        }
        uint32_t depth = r->depth ? r->depth : 1U;
        issue(&b, depth > qd ? qd : depth, r->op, (r->flags & VPHONE_BLKTRACE_F_FUA) ? VPHONE_BLKIO_F_FUA : 0U, r->offset,
              r->length);
        if (i + 1U == n || v[i + 1U].t_ns - r->t_ns > 2000ULL) vphone_blkio_kick(e); /* Submitted together, sent together */
    }
    settle(&b);
    uint64_t ns = vphone_blktrace_now() - t0;
    printf("replayed %zu of %zu requests in %.3f s (recorded: busy %.3f s of %.3f s)\n", n - (size_t)skipped, n,
           (double)ns / 1e9, (double)recorded_io / 1e9, (double)(idle_at - v[0].t_ns) / 1e9);
    if (skipped) printf("skipped %llu requests%s\n", skipped, a->writes ? "" : " (writes need --allow-writes)");
    report(&b, "replay", ns);
    free(v);
    return close_disk(&b, "replay");
}

static void usage(void) {
    printf("Usage: blkbench <disk> [--run <name>[,<name>...]] [options]\n"
           "       blkbench <disk> --replay <trace> [--think] [--allow-writes] [options]\n"
           "       blkbench --summary <trace>\n"
           "  <disk>           nbd://host[:port]/export, nbd+unix:///export?socket=<path>, or a local file\n"
           "  --run <names>    Workloads to run (default: every read workload, and writes with --allow-writes):\n"
           "                  ");
    for (size_t i = 0; i < sizeof(k_work) / sizeof(k_work[0]); i++) printf(" %s", k_work[i].name);
    printf("\n"
           "  --allow-writes   Run workloads that OVERWRITE the disk, or replay recorded writes\n"
           "  --seconds <s>    Time per workload (default: 5)\n"
           "  --span-mb <MB>   Use only the first part of the disk\n"
           "  --qd <n>         Override the queue depth of every workload\n"
           "  --think          Replay: keep the recorded pauses between requests\n%s", vphone_blkio_options_help());
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    signal(SIGPIPE, SIG_IGN);
    struct args a = { .seconds = 5U };
    for (int i = 1; i < argc; i++) {
        const char *k = argv[i], *v = i + 1 < argc ? argv[i + 1] : NULL;
        int used = vphone_blkio_parse_option(&a.io, k, v);
        if (used > 0) { i += used - 1; continue; }
        if (!strcmp(k, "-h") || !strcmp(k, "--help")) { usage(); return 0; }
        else if (!strcmp(k, "--allow-writes")) a.writes = true;
        else if (!strcmp(k, "--think")) a.think = true;
        else if (used == 0 && (!strcmp(k, "--summary") || !strcmp(k, "--disk-trace-summary")) && v) return vphone_blktrace_summarize(v);
        else if (!strcmp(k, "--run") && v) { a.only = v; i++; }
        else if (!strcmp(k, "--replay") && v) { a.replay = v; i++; }
        else if (!strcmp(k, "--seconds") && v && atoi(v) > 0) { a.seconds = (uint32_t)atoi(v); i++; }
        else if (!strcmp(k, "--span-mb") && v && atoi(v) > 0) { a.span = (uint64_t)atoi(v) << 20; i++; }
        else if (!strcmp(k, "--qd") && v && atoi(v) > 0 && atoi(v) <= (int)MAX_QD) { a.qd = (uint32_t)atoi(v); i++; }
        else if (k[0] != '-' && !a.url) a.url = k;
        else { fprintf(stderr, "blkbench: bad argument %s\n", k); return 2; }
    }
    if (!a.url) { usage(); return 2; }
    if (a.replay) return run_replay(&a);
    int rc = 0;
    bool any = false;
    for (size_t i = 0; i < sizeof(k_work) / sizeof(k_work[0]); i++) {
        const struct work *w = &k_work[i];
        bool writes = w->op == VPHONE_BLKIO_WRITE, want = !a.only && (!writes || a.writes);
        for (const char *p = a.only; p && *p;) {
            size_t len = strcspn(p, ",");
            if (strlen(w->name) == len && !strncmp(w->name, p, len)) want = true;
            p += len + (p[len] ? 1U : 0U);
        }
        if (!want) continue;
        if (writes && !a.writes) {
            fprintf(stderr, "blkbench: %s overwrites the disk; pass --allow-writes\n", w->name);
            return 2;
        }
        any = true;
        rc |= run_work(&a, w);
    }
    if (!any) fprintf(stderr, "blkbench: no such workload\n");
    return rc || !any;
}
