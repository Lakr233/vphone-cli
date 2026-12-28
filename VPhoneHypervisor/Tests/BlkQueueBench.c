#define _DARWIN_C_SOURCE
#define DISK_SIZE (2ULL << 30)
#include "BlkTestGuest.h"

#include <mach/mach_time.h>
#include <sys/resource.h>
#include <sys/stat.h>

/*
 * The plain local disk under load, without a guest: one thread plays the vCPU, keeps a fixed number
 * of requests in the virtqueue and looks at the used ring only after an interrupt, as a guest does.
 *
 *   blk-queue-bench <file> [seconds per workload] [name filter] [depth]
 *
 * <file> is created, 2 GiB of random data, unless it has that size already. It is written to.
 * One line per workload: name, depth, IOPS, median, p99 and mean latency in us, requests per
 * interrupt, CPU us per request without the vCPU thread's own.
 */

#define MAX_LAT (4U << 20)

enum { UNCACHED, CACHED, COLD };
static const struct { const char *name; int mode; uint32_t len, writes; bool seq; } k_loads[] = {
    { "read4k-nocache",  UNCACHED, 4096U,   0U,  false },
    { "read4k-cached",   CACHED,   4096U,   0U,  false },
    { "mixed4k-nocache", UNCACHED, 4096U,   30U, false },
    { "mixed4k-cached",  CACHED,   4096U,   30U, false },
    { "seq128k-cold",    COLD,     131072U, 0U,  true },
    { "seq128k-cached",  CACHED,   131072U, 0U,  true },
};
/* Small enough to stay in the page cache of a busy Mac. */
#define CACHED_SPAN (256ULL << 20)

static uint32_t g_lat[MAX_LAT];
static mach_timebase_info_data_t g_tb;

static uint64_t now_ns(void) { return mach_absolute_time() * g_tb.numer / g_tb.denom; }

static uint64_t cpu_ns(bool self) {
    if (self) return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    return clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID);
}

static int cmp_u32(const void *a, const void *b) {
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return x < y ? -1 : x > y;
}

/* hv_gic_send_msi and the wakeup after it are not free; an empty callback would hide many interrupts. */
static void bench_msi(uint64_t addr, uint32_t data, uint32_t spi, void *ctx) {
    uint64_t end = now_ns() + 1000ULL;
    while (now_ns() < end) {}
    on_msi(addr, data, spi, ctx);
}

static void make_file(const char *path) {
    struct stat st;
    if (stat(path, &st) == 0 && (uint64_t)st.st_size == DISK_SIZE) return;
    int fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0600);
    uint8_t *buf = valloc(8U << 20);
    CHECK(fd >= 0 && buf && fcntl(fd, F_NOCACHE, 1) == 0, "%s: %s", path, strerror(errno));
    for (uint64_t off = 0; off < DISK_SIZE; off += 8U << 20) {
        arc4random_buf(buf, 8U << 20);
        CHECK(pwrite(fd, buf, 8U << 20, (off_t)off) == 8 << 20, "%s: %s", path, strerror(errno));
    }
    free(buf);
    close(fd);
}

/* Puts the first span bytes into the page cache, or drops the whole file from it. */
static void prepare(const char *path, int mode) {
    int fd = open(path, O_RDWR);
    CHECK(fd >= 0, "%s", strerror(errno));
    if (mode == CACHED) {
        uint8_t *buf = malloc(1U << 20);
        for (uint64_t off = 0; off < CACHED_SPAN; off += 1U << 20) CHECK(pread(fd, buf, 1U << 20, (off_t)off) > 0, "warm");
        free(buf);
    } else {
        void *m = mmap(NULL, DISK_SIZE, PROT_READ, MAP_SHARED, fd, 0);
        CHECK(m != MAP_FAILED && fsync(fd) == 0 && msync(m, DISK_SIZE, MS_INVALIDATE) == 0, "drop: %s", strerror(errno));
        munmap(m, DISK_SIZE);
    }
    close(fd);
}

static void run(const char *path, size_t load, uint32_t depth, double secs) {
    struct guest g;
    uint64_t t_post[REQS], span = k_loads[load].mode == CACHED ? CACHED_SPAN : DISK_SIZE;
    uint32_t len = k_loads[load].len, nlat = 0;
    uint64_t sum = 0, next = 0;
    prepare(path, k_loads[load].mode);
    guest_open(&g, path, NULL, 1);
    g.bus->msi_cb = bench_msi;
    if (k_loads[load].mode == UNCACHED) CHECK(fcntl(g.bus->slots[VPHONE_PCI_SLOT_BLK].u.blk.fd, F_NOCACHE, 1) == 0, "F_NOCACHE");
    memset(g.ram + OFF_DATA, 1, depth * (uint64_t)REQ_MAX);
    uint64_t start = now_ns(), end = start + (uint64_t)(secs * 1e9), cpu = cpu_ns(false) - cpu_ns(true);
    uint32_t seen = 0, out = 0;
    for (uint32_t r = 0; r < depth; r++) g.busy[r] = false;
    for (bool stop = false; !stop || out;) {
        bool posted = false;
        for (uint32_t r = 0; !stop && r < depth; r++) {
            if (g.busy[r]) continue;
            bool w = arc4random_uniform(100U) < k_loads[load].writes;
            uint64_t blk = k_loads[load].seq ? next++ % (span / len) : arc4random_uniform((uint32_t)(span / len));
            t_post[r] = now_ns();
            guest_post(&g, r, w ? BLK_T_OUT : BLK_T_IN, blk * (len / 512U), len, !w, 16U, 1U);
            out++;
            posted = true;
        }
        if (posted) guest_kick(&g);
        while (atomic_load(&g.irqs) == seen) __asm__ volatile("yield");
        seen = atomic_load(&g.irqs);
        uint64_t t = now_ns();
        for (int r; out && *(volatile uint16_t *)(g.ram + OFF_USED + 2U) != g.used && (r = guest_reap(&g, 1U)) >= 0; out--) {
            CHECK(g.ram[OFF_STAT + (uint32_t)r] == BLK_S_OK, "request failed");
            uint64_t d = t - t_post[r];
            sum += d;
            if (nlat < MAX_LAT) g_lat[nlat++] = d / 10ULL > UINT32_MAX ? UINT32_MAX : (uint32_t)(d / 10ULL);
        }
        stop = stop || t >= end || (k_loads[load].mode == COLD && next * len >= span);
    }
    uint64_t took = now_ns() - start;
    cpu = cpu_ns(false) - cpu_ns(true) - cpu;
    guest_close(&g);
    qsort(g_lat, nlat, sizeof(g_lat[0]), cmp_u32);
    printf("%-16s %2u %9.0f %8.1f %8.1f %8.1f %5.2f %6.2f\n", k_loads[load].name, depth, nlat * 1e9 / (double)took,
           g_lat[nlat / 2U] / 100.0, g_lat[nlat * 99ULL / 100U] / 100.0, (double)sum / nlat / 1e3, (double)nlat / seen,
           (double)cpu / nlat / 1e3);
}

int main(int argc, char **argv) {
    static const uint32_t k_depths[] = { 1U, 2U, 4U, 32U };
    if (argc < 2) {
        fprintf(stderr, "usage: %s <file> [seconds] [filter] [depth]\n", argv[0]);
        return 2;
    }
    setvbuf(stdout, NULL, _IOLBF, 0);
    mach_timebase_info(&g_tb);
    (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    make_file(argv[1]);
    double secs = argc > 2 ? atof(argv[2]) : 1.0;
    for (size_t l = 0; l < sizeof(k_loads) / sizeof(k_loads[0]); l++) {
        if (argc > 3 && !strstr(k_loads[l].name, argv[3])) continue;
        for (size_t d = 0; d < sizeof(k_depths) / sizeof(k_depths[0]); d++) {
            if (argc < 5 || k_depths[d] == (uint32_t)atoi(argv[4])) run(argv[1], l, k_depths[d], secs);
        }
    }
    return 0;
}
