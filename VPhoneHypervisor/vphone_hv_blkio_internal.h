#pragma once

#include "vphone_hv_blkio.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <sys/queue.h>

#define BLKIO_CHUNK_SHIFT 16U
#define BLKIO_CHUNK_SIZE  (1U << BLKIO_CHUNK_SHIFT)
#define BLKIO_SECTOR      512U
#define BLKIO_OP_PARTS    64U
#define BLKIO_NO_SLOT     UINT32_MAX

/* A backend operation that was not executed, or whose answer was lost, and must be issued again. */
#define BLKIO_RETRY (-1)

#define BLKIO_LOG(...) fprintf(stderr, "[BLKIO] " __VA_ARGS__)

static inline uint64_t blkio_now_ns(void) { return vphone_blktrace_now(); }

/* ---- Backends ---- */

typedef struct blkio_op blkio_op_t;
struct blkio_op {
    TAILQ_ENTRY(blkio_op) link;
    uint8_t      kind; /* VPHONE_BLKIO_READ, WRITE, FLUSH, TRIM or WRITE_ZEROES */
    bool         fua;
    uint64_t     offset;
    uint32_t     length;
    struct iovec iov[BLKIO_OP_PARTS];
    uint32_t     iovcnt;
    uint64_t     gen;  /* Backend session this operation belongs to */
    bool         refused; /* Set with BLKIO_RETRY: its server answered with a storage error, or not at all */
    /* Engine private */
    void        *parts[BLKIO_OP_PARTS];
    uint32_t     nparts;
    uint8_t      prio;
    int          error;
    uint64_t     due;
};
typedef TAILQ_HEAD(blkio_op_list, blkio_op) blkio_op_list_t;

/* Events arrive on backend threads with no backend lock held.
 *  up(gen)     a session started; operations tagged with gen may be submitted.
 *  down()      the session is gone. Whatever it had answered but not flushed may be lost.
 *  op_done     error is 0, an errno value, or BLKIO_RETRY.
 *  failed(err) the backend gave up; nothing will work again. */
typedef struct {
    void *ctx;
    void (*up)(void *ctx, uint64_t gen);
    void (*down)(void *ctx);
    void (*op_done)(void *ctx, blkio_op_t *op, int error);
    void (*failed)(void *ctx, int error);
} blkio_events_t;

typedef struct blkio_backend blkio_backend_t;
struct blkio_backend {
    /* Never blocks for long. An operation of an old session completes with BLKIO_RETRY. */
    void     (*submit)(blkio_backend_t *be, blkio_op_t *op);
    /* Flushes operations queued by submit(). May be NULL. */
    void     (*kick)(blkio_backend_t *be);
    void     (*start)(blkio_backend_t *be, const blkio_events_t *ev);
    /* The engine is closing: an endless outage must end in failed() from now on. */
    void     (*closing)(blkio_backend_t *be);
    /* Everything that ever came back refused has succeeded since, or is no longer wanted. May be NULL.
     * Called with the engine lock held. */
    void     (*recovered)(blkio_backend_t *be);
    uint64_t (*reconnects)(blkio_backend_t *be);
    void     (*destroy)(blkio_backend_t *be);
    uint64_t size;
    uint32_t max_io;
    uint32_t nconn;
    bool     read_only, can_flush, can_fua, can_trim, can_zero;
};

blkio_backend_t *blkio_nbd_open(const char *url, bool read_only, const vphone_blkio_options_t *o,
                                char *err, size_t err_cap);
blkio_backend_t *blkio_file_open(const char *path, bool read_only, char *err, size_t err_cap);
blkio_backend_t *blkio_host_open(vphone_blkio_host_t host, bool read_only, char *err, size_t err_cap);

/* ---- Worker pool (vphone_hv_blkio_file.c) ---- */

typedef struct blkio_pool blkio_pool_t;
blkio_pool_t *blkio_pool_create(uint32_t threads);
void          blkio_pool_post(blkio_pool_t *p, void (*fn)(void *arg), void *arg);
void          blkio_pool_destroy(blkio_pool_t *p); /* Runs what is queued first */

void  blkio_thread_setup(const char *name);
/* Sleeps until blkio_now_ns() reaches due, on a thread it makes real-time. */
void  blkio_precise_sleep(uint64_t due);
void *blkio_xcalloc(size_t size); /* Aborts when out of memory; small bookkeeping objects only */
int   blkio_full_pread(int fd, void *buf, size_t len, uint64_t off);
int   blkio_full_pwrite(int fd, const void *buf, size_t len, uint64_t off);

/* ---- File tier of the read cache (vphone_hv_blkio_cache.c) ----
 * Slot bookkeeping runs under the engine lock; blkio_cache_read/write run without it, on a slot the
 * caller holds a reference to. */

typedef struct blkio_cache blkio_cache_t;

/* Returns NULL and sets *fatal when the file belongs to another running engine. */
blkio_cache_t *blkio_cache_open(const char *path, uint64_t bytes, uint64_t disk_size, const char *epoch,
                                bool *fatal, char *err, size_t err_cap);
/* Makes sure no later run finds a cache at path. False when a file is still there. */
bool           blkio_cache_discard(const char *path);
bool           blkio_cache_is_warm(const blkio_cache_t *c);
uint32_t       blkio_cache_slots(const blkio_cache_t *c);
uint32_t       blkio_cache_used(const blkio_cache_t *c);
uint32_t       blkio_cache_lookup(blkio_cache_t *c, uint64_t chunk, bool touch);
/* Takes a free or evicted slot, referenced and not yet mapped. *evicted is the chunk that lost its
 * slot, or UINT64_MAX. */
uint32_t       blkio_cache_take(blkio_cache_t *c, uint64_t *evicted);
void           blkio_cache_commit(blkio_cache_t *c, uint64_t chunk, uint32_t slot);
void           blkio_cache_ref(blkio_cache_t *c, uint32_t slot);
void           blkio_cache_unref(blkio_cache_t *c, uint32_t slot);
void           blkio_cache_drop(blkio_cache_t *c, uint64_t chunk);
int            blkio_cache_read(blkio_cache_t *c, uint32_t slot, uint32_t off, void *buf, uint32_t len);
int            blkio_cache_write(blkio_cache_t *c, uint32_t slot, uint32_t off, const void *buf, uint32_t len);
/* clean: the server holds exactly what the cache says, so the next run may trust it. */
void           blkio_cache_close(blkio_cache_t *c, bool clean);

/* Boot set: the chunks read early in a boot, in first-read order. */
uint32_t *blkio_bootset_load(const char *path, uint64_t disk_size, uint32_t *count);
int       blkio_bootset_save(const char *path, uint64_t disk_size, const uint32_t *chunks, uint32_t count);

#ifdef BLKIO_TESTING
void blkio_test_recovered(void); /* Lets the tests see when an outage counts as over */
#else
static inline void blkio_test_recovered(void) {}
#endif

uint64_t blkio_hash64(const void *data, size_t len, uint64_t seed);
