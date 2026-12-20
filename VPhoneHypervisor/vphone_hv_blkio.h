#ifndef VPHONE_HV_BLKIO_H
#define VPHONE_HV_BLKIO_H

/*
 * Asynchronous block engine for disks that are not a plain local file.
 *
 * Guarantees towards the guest (details in README.md, "Remote disk"):
 *  - A completed write is visible to every later read, whatever its source.
 *  - FLUSH completes only after every write submitted before it was answered by the server and an
 *    NBD FLUSH sent after those answers was answered too.
 *  - BARRIER completes at once, but nothing submitted after it is sent to the server before every
 *    write submitted before it is durable there (answered, then covered by an NBD FLUSH).
 *  - TRIM is a hint. FLUSH and BARRIER hold it back but do not wait for it. It keeps its place among
 *    the writes that overlap it.
 *  - Writes the server answered but has not flushed stay in host memory and are sent again after a
 *    reconnect, so a server that lost its volatile cache cannot lose them.
 *  - A write that fails after the guest was told it succeeded makes the engine fail for good: the
 *    next FLUSH and every later request return an error.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/queue.h>
#include <sys/uio.h>

#include "vphone_hv_blkio_options.h"

#ifdef __cplusplus
extern "C" {
#endif


/* Parses one command line option. Returns the number of arguments consumed (1 or 2), 0 when the
 * option is not one of ours, or -1 when its value is missing or invalid. */
int         vphone_blkio_parse_option(vphone_blkio_options_t *o, const char *flag, const char *value);
const char *vphone_blkio_options_help(void);

typedef struct vphone_blkio vphone_blkio_t;

typedef enum {
    VPHONE_BLKIO_READ = 0,
    VPHONE_BLKIO_WRITE = 1,
    VPHONE_BLKIO_FLUSH = 2,
    VPHONE_BLKIO_BARRIER = 3,
    VPHONE_BLKIO_TRIM = 4,
    VPHONE_BLKIO_WRITE_ZEROES = 5,
} vphone_blkio_op_t;

#define VPHONE_BLKIO_F_FUA 1U /* Complete the write only once it is on stable storage. */

typedef struct vphone_blkio_req vphone_blkio_req_t;
struct vphone_blkio_req {
    /* Set by the caller and left alone until done() runs. offset and length are multiples of 512. */
    uint8_t  op;
    uint8_t  flags;
    uint64_t offset;
    uint64_t length;
    const struct iovec *iov;
    uint32_t iovcnt;
    /* Replaces iov when set: moves len bytes between host memory and the caller's buffer at off.
     * Returns false when the buffer is gone (device reset); the request is then abandoned. Called
     * from any thread, for distinct ranges possibly at the same time. */
    bool   (*copy)(vphone_blkio_req_t *req, uint64_t off, void *host, size_t len, bool to_caller);
    /* Runs exactly once, on any thread, possibly inside submit. status is 0 or an errno value.
     * It must not call back into the engine. */
    void   (*done)(vphone_blkio_req_t *req, int status);
    void    *user;

    /* Engine private */
    uint64_t seq, epoch, t_submit, hit_bytes;
    uint32_t pending, depth;
    int      status;
    TAILQ_ENTRY(vphone_blkio_req) link;
};

typedef struct {
    uint64_t reads, writes, flushes, barriers, trims;
    uint64_t read_bytes, write_bytes, read_hit_bytes;
    uint64_t backend_reads, backend_writes, backend_flushes, backend_trims;
    uint64_t backend_read_bytes, backend_write_bytes;
    uint64_t read_ahead_chunks, boot_prefetch_chunks, replayed_writes, write_stalls, reconnects;
    uint64_t buffered_bytes, peak_buffered_bytes, lost_bytes;
    uint64_t cache_slots, cache_used;
    bool     cache_warm;
    int      failed; /* errno of the failure that stopped the engine, 0 when healthy */
} vphone_blkio_stats_t;

/* True for nbd://, nbd+unix:// and file:// paths, which the engine serves. */
bool            vphone_blkio_is_url(const char *path);

/* url: nbd://host[:port]/export[,nbd://host2[:port]/export] (the second endpoint is for failover),
 * nbd+unix:///export?socket=/path, or file:///absolute/path. */
vphone_blkio_t *vphone_blkio_open(const char *url, bool read_only, const vphone_blkio_options_t *opts,
                                  char *err, size_t err_cap);
uint64_t        vphone_blkio_size(const vphone_blkio_t *e);

/* submit queues a request; kick sends what is queued. Call kick after one or more submits. */
void            vphone_blkio_submit(vphone_blkio_t *e, vphone_blkio_req_t *req);
void            vphone_blkio_kick(vphone_blkio_t *e);
void            vphone_blkio_get_stats(vphone_blkio_t *e, vphone_blkio_stats_t *out);

/* Waits for outstanding requests, writes everything back, flushes, sends the remaining trims, and
 * frees the engine. Returns 0, or an errno value when acknowledged writes did not reach the server. */
int             vphone_blkio_close(vphone_blkio_t *e);

/* ---- Request traces (vphone_hv_blktrace.c) ---- */

#define VPHONE_BLKTRACE_F_HIT   1U /* Served without waiting for the backend */
#define VPHONE_BLKTRACE_F_ERROR 2U
#define VPHONE_BLKTRACE_F_FUA   4U

typedef struct {
    uint64_t t_ns;       /* Submit time since the start of the trace */
    uint64_t offset;
    uint32_t length;
    uint32_t latency_ns; /* Saturates at UINT32_MAX */
    uint16_t depth;      /* Requests outstanding at submit, this one included */
    uint8_t  op;         /* vphone_blkio_op_t */
    uint8_t  flags;
    uint32_t reserved;
} vphone_blktrace_rec_t;

typedef struct vphone_blktrace vphone_blktrace_t;

vphone_blktrace_t *vphone_blktrace_open(const char *path, uint64_t disk_size);
uint64_t           vphone_blktrace_now(void); /* Monotonic nanoseconds */
void               vphone_blktrace_add(vphone_blktrace_t *t, uint64_t t_submit, uint64_t t_done, uint8_t op,
                                       uint8_t flags, uint64_t offset, uint64_t length, uint32_t depth);
void               vphone_blktrace_close(vphone_blktrace_t *t);
/* Returns a malloc'ed array sorted by submit time, or NULL. */
vphone_blktrace_rec_t *vphone_blktrace_load(const char *path, size_t *out_count, uint64_t *out_disk_size);
int                vphone_blktrace_summarize(const char *path);

#ifdef __cplusplus
}
#endif

#endif /* VPHONE_HV_BLKIO_H */
