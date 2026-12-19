#define _DARWIN_C_SOURCE
#include "vphone_hv_blkio_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define TRACE_MAGIC   0x3130434152544c42ULL /* "BLTRAC01" */
#define TRACE_BUF_REC 2048U
#define TRACE_OPS     6U

struct trace_hdr {
    uint64_t magic;
    uint32_t version, rec_size;
    uint64_t disk_size, wall_time;
};

struct vphone_blktrace {
    pthread_mutex_t       lock;
    int                   fd;
    uint64_t              t0, off;
    uint32_t              n;
    vphone_blktrace_rec_t buf[TRACE_BUF_REC];
};

uint64_t vphone_blktrace_now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

vphone_blktrace_t *vphone_blktrace_open(const char *path, uint64_t disk_size) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) {
        BLKIO_LOG("cannot write trace %s: %s\n", path, strerror(errno));
        return NULL;
    }
    vphone_blktrace_t *t = blkio_xcalloc(sizeof(*t));
    pthread_mutex_init(&t->lock, NULL);
    t->fd = fd;
    t->t0 = vphone_blktrace_now();
    struct trace_hdr h = {
        .magic = TRACE_MAGIC, .version = 1U, .rec_size = sizeof(vphone_blktrace_rec_t),
        .disk_size = disk_size, .wall_time = (uint64_t)time(NULL),
    };
    (void)blkio_full_pwrite(fd, &h, sizeof(h), 0);
    t->off = sizeof(h);
    return t;
}

static void trace_flush_locked(vphone_blktrace_t *t) {
    size_t len = (size_t)t->n * sizeof(t->buf[0]);
    if (len && blkio_full_pwrite(t->fd, t->buf, len, t->off) == 0) t->off += len;
    t->n = 0U;
}

void vphone_blktrace_add(vphone_blktrace_t *t, uint64_t t_submit, uint64_t t_done, uint8_t op, uint8_t flags,
                         uint64_t offset, uint64_t length, uint32_t depth) {
    if (!t) return;
    uint64_t lat = t_done > t_submit ? t_done - t_submit : 0ULL;
    pthread_mutex_lock(&t->lock);
    t->buf[t->n++] = (vphone_blktrace_rec_t){
        .t_ns = t_submit > t->t0 ? t_submit - t->t0 : 0ULL,
        .offset = offset,
        .length = length > UINT32_MAX ? UINT32_MAX : (uint32_t)length,
        .latency_ns = lat > UINT32_MAX ? UINT32_MAX : (uint32_t)lat,
        .depth = depth > UINT16_MAX ? UINT16_MAX : (uint16_t)depth,
        .op = op,
        .flags = flags,
    };
    if (t->n == TRACE_BUF_REC) trace_flush_locked(t);
    pthread_mutex_unlock(&t->lock);
}

void vphone_blktrace_close(vphone_blktrace_t *t) {
    if (!t) return;
    pthread_mutex_lock(&t->lock);
    trace_flush_locked(t);
    pthread_mutex_unlock(&t->lock);
    close(t->fd);
    pthread_mutex_destroy(&t->lock);
    free(t);
}

static int cmp_time(const void *a, const void *b) {
    const vphone_blktrace_rec_t *x = a, *y = b;
    return x->t_ns < y->t_ns ? -1 : x->t_ns > y->t_ns;
}

vphone_blktrace_rec_t *vphone_blktrace_load(const char *path, size_t *out_count, uint64_t *out_disk_size) {
    *out_count = 0;
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    struct trace_hdr h;
    struct stat st;
    vphone_blktrace_rec_t *v = NULL;
    if (fd >= 0 && fstat(fd, &st) == 0 && pread(fd, &h, sizeof(h), 0) == (ssize_t)sizeof(h) &&
        h.magic == TRACE_MAGIC && h.version == 1U && h.rec_size == sizeof(*v)) {
        size_t n = (size_t)((uint64_t)st.st_size - sizeof(h)) / sizeof(*v);
        v = malloc((n ? n : 1U) * sizeof(*v));
        if (v && blkio_full_pread(fd, v, n * sizeof(*v), sizeof(h)) == 0) {
            qsort(v, n, sizeof(*v), cmp_time);
            *out_count = n;
            if (out_disk_size) *out_disk_size = h.disk_size;
        } else {
            free(v);
            v = NULL;
        }
    }
    if (fd >= 0) close(fd);
    return v;
}

/* ---- Summary ---- */

static int cmp_u32(const void *a, const void *b) {
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return x < y ? -1 : x > y;
}

static void print_log2(const char *title, const uint64_t hist[33], uint64_t total, const char *unit) {
    printf("  %s:", title);
    for (uint32_t i = 0; i < 33U; i++) {
        if (hist[i]) printf(" <=%llu%s %.1f%%", 1ULL << i, unit, 100.0 * (double)hist[i] / (double)total);
    }
    printf("\n");
}

static uint32_t log2_ceil(uint64_t v) {
    uint32_t b = 0;
    while (b < 32U && (1ULL << b) < v) b++;
    return b;
}

int vphone_blktrace_summarize(const char *path) {
    static const char *const k_names[TRACE_OPS] = { "read", "write", "flush", "barrier", "trim", "write-zeroes" };
    size_t n = 0;
    uint64_t disk = 0;
    vphone_blktrace_rec_t *v = vphone_blktrace_load(path, &n, &disk);
    if (!v) {
        fprintf(stderr, "%s: not a readable trace\n", path);
        return 1;
    }
    double secs = n ? (double)(v[n - 1U].t_ns - v[0].t_ns) / 1e9 : 0.0;
    printf("%s: %zu requests in %.1f s, disk %llu MiB\n", path, n, secs, (unsigned long long)(disk >> 20));
    size_t nblocks = (size_t)(disk >> 12) + 1U;
    uint8_t *seen = malloc(nblocks / 8U + 1U);
    uint32_t *lat = malloc((n ? n : 1U) * sizeof(*lat));
    for (uint32_t op = 0; seen && lat && op < TRACE_OPS; op++) {
        uint64_t cnt = 0, bytes = 0, seq = 0, hits = 0, errors = 0, uniq = 0;
        uint64_t sizes[33] = { 0 }, depths[33] = { 0 };
        /* A request is sequential when it starts where one of the last 16 of its kind ended. */
        uint64_t ends[16];
        memset(ends, 0xff, sizeof(ends));
        memset(seen, 0, nblocks / 8U + 1U);
        for (size_t i = 0; i < n; i++) {
            const vphone_blktrace_rec_t *r = &v[i];
            if (r->op != op) continue;
            lat[cnt++] = r->latency_ns;
            bytes += r->length;
            hits += (r->flags & VPHONE_BLKTRACE_F_HIT) != 0U;
            errors += (r->flags & VPHONE_BLKTRACE_F_ERROR) != 0U;
            sizes[log2_ceil(r->length >> 10 ? r->length >> 10 : 1U)]++;
            depths[log2_ceil(r->depth)]++;
            uint32_t slot = (uint32_t)(cnt % 16U);
            for (uint32_t k = 0; k < 16U; k++) {
                if (ends[k] == r->offset) { seq++; slot = k; break; }
            }
            ends[slot] = r->offset + r->length;
            for (uint64_t b = r->offset >> 12; r->length && b <= (r->offset + r->length - 1ULL) >> 12 && b < nblocks; b++) {
                uint8_t bit = (uint8_t)(1U << (b & 7U));
                if (!(seen[b >> 3] & bit)) { seen[b >> 3] |= bit; uniq += 4096ULL; }
            }
        }
        if (cnt == 0ULL) continue;
        qsort(lat, (size_t)cnt, sizeof(*lat), cmp_u32);
        double total = 0;
        for (uint64_t i = 0; i < cnt; i++) total += lat[i];
        printf("%s: %llu requests, errors %llu", k_names[op], (unsigned long long)cnt, (unsigned long long)errors);
        if (bytes) {
            printf(", %.1f MiB, unique %.1f MiB, sequential %.1f%%", (double)bytes / 1048576.0, (double)uniq / 1048576.0,
                   100.0 * (double)seq / (double)cnt);
        }
        if (op == VPHONE_BLKIO_READ) printf(", cached %.1f%%", 100.0 * (double)hits / (double)cnt);
        printf("\n");
        if (bytes) print_log2("size", sizes, cnt, "K");
        print_log2("depth", depths, cnt, "");
        static const double k_pct[] = { 0.50, 0.90, 0.99, 0.999 };
        printf("  latency us: mean %.1f", total / (double)cnt / 1000.0);
        for (uint32_t p = 0; p < 4U; p++) {
            printf(", p%g %.1f", k_pct[p] * 100.0, (double)lat[(size_t)((double)(cnt - 1ULL) * k_pct[p])] / 1000.0);
        }
        printf(", max %.1f; total %.3f s\n", (double)lat[cnt - 1ULL] / 1000.0, total / 1e9);
    }
    free(seen);
    free(lat);
    free(v);
    return 0;
}
