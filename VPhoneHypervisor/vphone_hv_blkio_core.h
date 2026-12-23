#pragma once

#include "vphone_hv_blkio_internal.h"

/* Private to the engine: its state, shared by vphone_hv_blkio.c, _read.c and _send.c. */

/*
 * How data stays consistent
 *
 * Everything is tracked per 64 KiB chunk, under one lock. A guest write becomes one record per chunk
 * it touches. A record is kept until it is durable on the server AND written to the chunk's cache
 * slot, if it has one; until then every read of the chunk copies the record over what it got from
 * below. A read from below (cache file or server) that started before a record became redundant may
 * have missed it, so the record also outlives every such read ("loads", ordered by tick).
 *
 * Records leave a chunk strictly in order, oldest first, so an old record can never cover newer
 * data. Records that overlap are never on their way to the server at the same time. Those two rules
 * make resending after a reconnect safe: the newest data always lands last.
 *
 * Barriers split writes into epochs. Nothing of an epoch is sent before the writes of all earlier
 * epochs were answered and an NBD FLUSH after that was answered as well.
 *
 * A storage error or endless silence from one of several servers is treated like a lost connection: the operation comes
 * back as BLKIO_RETRY, and so does everything else the session had not made durable. A write is still
 * a record then, so no read and no cache slot loses it, and what part of it reached the volume does
 * not matter because all of it is sent again. After a refused flush the server may have thrown the
 * data away and report the next flush as fine, so all writes since the last good flush are sent again.
 *
 * A trim is a hint. It takes its place among overlapping records and behind barriers, but neither
 * flushes nor barriers wait for it, and it is forgotten once answered. Until then no newer record
 * that overlaps it is sent, so a trim repeated after a reconnect finds only data older than itself.
 */

enum { PRIO_DEMAND = 0, PRIO_AHEAD = 1, PRIO_BOOT = 2, PRIO_COUNT = 3 };
enum { REC_QUEUED = 0, REC_INFLIGHT, REC_ACKED, REC_FLUSHING, REC_DURABLE };
enum { LOAD_QUEUED = 0, LOAD_RUNNING };

#define HASH_SIZE       4096U /* Matches the shift in blkio_chunk_slot */
#define RA_STREAMS      8U
#define RECORD_OVERHEAD 512U /* Charged to the write buffer for each record */
#define REQ_MAX_SHIFT   30U  /* No request is longer; also the span of a trim bucket */
#define TRIM_BUCKETS    128U

struct buf {
    _Atomic uint32_t refs;
    uint32_t         cap;
    struct buf      *next;
    uint8_t          data[];
};

struct chunk;

/* One write, trim or zeroing. Data and zero records lie within a chunk; trims span any range. */
struct rec {
    TAILQ_ENTRY(rec) c_link;  /* chunk->recs, or a list of e->trims */
    TAILQ_ENTRY(rec) s_link;  /* e->unacked, e->acked or e->flushing; not used by trims */
    TAILQ_ENTRY(rec) q_link;  /* e->wqueue or e->tqueue while QUEUED */
    uint64_t       seq, epoch, off, len, stable_tick;
    struct chunk  *c;
    struct buf    *data;
    vphone_blkio_req_t *req;  /* Waits for the server's answer (write-through, FUA) */
    struct rec    *behind;    /* Writes in e->wqueue: the unanswered trim found to be in the way */
    uint32_t       holds;     /* Trims: how many writes have it as their behind */
    uint8_t        op, state;
    bool           fua, in_file;
    bool           refused;   /* Counted in e->nrefused */
};
TAILQ_HEAD(rec_list, rec);

struct piece {
    STAILQ_ENTRY(piece) link;
    vphone_blkio_req_t *req;
    uint64_t            req_off;
    uint32_t            c_off, len;
    struct buf         *buf;     /* For pieces that need no load */
    uint32_t            buf_lo;
};
STAILQ_HEAD(piece_list, piece);

/* A read of [lo, hi) of a chunk from below. */
struct load {
    TAILQ_ENTRY(load) c_link;
    TAILQ_ENTRY(load) q_link;
    struct vphone_blkio *e;
    struct chunk     *c;
    uint32_t          lo, hi, slot;
    uint8_t           state, prio;
    bool              from_file, no_insert, refused;
    uint64_t          tick;
    struct buf       *buf;
    struct piece_list waiters;
};
TAILQ_HEAD(load_list, load);

struct chunk {
    struct chunk      *h_next;
    TAILQ_ENTRY(chunk) lru;   /* While ram is set */
    uint64_t           idx;
    struct rec_list    recs;  /* In sequence order */
    struct load_list   loads;
    struct buf        *ram;   /* Complete, current copy of the chunk */
    bool               file_busy, file_drop;
};

struct flush_entry {
    TAILQ_ENTRY(flush_entry) link;
    uint64_t            seq, epoch;
    vphone_blkio_req_t *req; /* NULL for a barrier */
};
TAILQ_HEAD(flush_list, flush_entry);

struct ra_stream { uint64_t next, end, used; uint32_t window, hits; };

struct delay_line {
    struct vphone_blkio *e;
    uint64_t        delay;
    pthread_t       thread;
    bool            running;
    pthread_cond_t  cond;
    blkio_op_list_t ops;
};

struct vphone_blkio {
    pthread_mutex_t lock;
    pthread_cond_t  idle;
    blkio_backend_t *be;
    blkio_pool_t    *pool;
    vphone_blktrace_t *trace;
    uint64_t        size, nchunks;
    uint32_t        nconn;
    bool            read_only, write_behind, barrier_is_flush, caching, closing, stop;
    uint64_t        gen;        /* Current backend session, 0 while there is none */
    int             failed;

    struct chunk   *hash[HASH_SIZE];
    TAILQ_HEAD(, chunk) lru;
    uint32_t        ram_count, ram_max;
    struct buf     *free_bufs;
    uint32_t        nfree_bufs;
    uint64_t        tick, seq, epoch, open_epoch;

    TAILQ_HEAD(, vphone_blkio_req) admit; /* Writes not yet copied into the buffer */
    vphone_blkio_req_t *admitting;        /* The first of them, while its data is being copied */
    bool            admit_busy;
    struct rec_list wqueue;     /* Writes to be sent, in sequence order */
    struct rec_list tqueue;     /* Trims to be sent, in sequence order */
    struct rec_list unacked;    /* Writes queued and in flight, in sequence order */
    struct rec_list acked;      /* Answered, not flushed */
    struct rec_list flushing;   /* Covered by the flush on its way */
    struct rec_list trims[TRIM_BUCKETS]; /* Unanswered trims by where they start, in sequence order */
    uint64_t        nrecs, wb_bytes, wb_limit, acked_bytes;
    uint32_t        wr_ops, trim_ops;
    uint64_t        wr_bytes;

    struct flush_list flushes;
    bool            flush_running, flush_needed, flush_wanted;
    uint64_t        flush_cover, last_write_seq, last_barrier_seq;

    /* What a server refused with a storage error or left unanswered, and none has done since. Only when all of it is done
     * is the storage known to work again: a handshake, or some other request, proves nothing. */
    uint32_t        nrefused;
    bool            flush_refused;       /* Counted too */
    uint64_t        flush_refused_cover; /* A flush proves something only if it covers this much */

    struct load_list rqueue[PRIO_COUNT];
    uint32_t        rd_ops[PRIO_COUNT];
    uint32_t        nloads, nops, njobs, active;

    blkio_cache_t  *cache;
    bool            cache_frozen; /* Writing to it failed, usually for lack of space: add nothing more */
    struct ra_stream ra[RA_STREAMS];
    uint64_t        ra_max, ra_clock;

    uint32_t       *boot_list, boot_count, boot_pos; /* To prefetch */
    char           *boot_path;
    uint64_t        boot_until;
    uint32_t       *rec_list, rec_count, rec_cap;    /* Being recorded */
    uint8_t        *rec_seen;

    struct delay_line delay_rd, delay_wr;
    vphone_blkio_stats_t st;
};

static inline uint32_t min32(uint32_t a, uint32_t b) { return a < b ? a : b; }
static inline uint32_t max32(uint32_t a, uint32_t b) { return a > b ? a : b; }

static inline uint32_t chunk_len(const vphone_blkio_t *e, uint64_t idx) {
    uint64_t left = e->size - (idx << BLKIO_CHUNK_SHIFT);
    return left < BLKIO_CHUNK_SIZE ? (uint32_t)left : BLKIO_CHUNK_SIZE;
}

static inline bool ranges_overlap(uint64_t a, uint64_t alen, uint64_t b, uint64_t blen) {
    return a < b + blen && b < a + alen;
}

static inline struct rec_list *trim_bucket(vphone_blkio_t *e, uint64_t off) {
    return &e->trims[(off >> REQ_MAX_SHIFT) % TRIM_BUCKETS];
}

/* Buffers, chunks, records and reads (vphone_hv_blkio_read.c) */
struct buf *blkio_buf_new(uint32_t cap);
struct buf *blkio_buf_chunk_locked(vphone_blkio_t *e);
struct buf *blkio_buf_ref(struct buf *b);
void blkio_buf_unref_locked(vphone_blkio_t *e, struct buf *b);
struct chunk **blkio_chunk_slot(vphone_blkio_t *e, uint64_t idx);
struct chunk *blkio_chunk_get(vphone_blkio_t *e, uint64_t idx);
void blkio_chunk_put(vphone_blkio_t *e, struct chunk *c);
void blkio_ram_drop(vphone_blkio_t *e, struct chunk *c);
void blkio_rec_overlay(const struct rec *r, struct buf *b, uint32_t lo, uint32_t hi);
void blkio_file_apply_locked(vphone_blkio_t *e, struct chunk *c);
void blkio_file_drop_locked(vphone_blkio_t *e, struct chunk *c);
void blkio_rec_free(vphone_blkio_t *e, struct rec *r);
struct rec *blkio_trim_find_locked(vphone_blkio_t *e, uint64_t off, uint64_t len, uint64_t before);
bool blkio_chunk_release(vphone_blkio_t *e, struct chunk *c);
void blkio_req_finish(vphone_blkio_t *e, vphone_blkio_req_t *req);
bool blkio_req_part_done_locked(vphone_blkio_req_t *req, int error);
void blkio_req_part_done(vphone_blkio_t *e, vphone_blkio_req_t *req, int error);
bool blkio_req_copy(vphone_blkio_req_t *req, uint64_t off, void *host, size_t len, bool to_caller);
void blkio_pieces_deliver(vphone_blkio_t *e, struct piece_list *list, struct buf *b, uint32_t lo, int error);
void blkio_load_free_locked(vphone_blkio_t *e, struct load *l);
void blkio_load_complete(vphone_blkio_t *e, struct load *l, int error);
bool blkio_prefetch_locked(vphone_blkio_t *e, uint64_t idx, uint8_t prio);
void blkio_bootset_finish_locked(vphone_blkio_t *e);
void blkio_read_submit(vphone_blkio_t *e, vphone_blkio_req_t *req);

void blkio_refused_set_locked(vphone_blkio_t *e, bool *flag);
void blkio_refused_clear_locked(vphone_blkio_t *e, bool *flag);

/* Writes, flushes and the exchange with the backend (vphone_hv_blkio_send.c) */
void blkio_pump(vphone_blkio_t *e);
void blkio_op_finish(vphone_blkio_t *e, blkio_op_t *op, int error);
void blkio_admit_run(vphone_blkio_t *e);
void blkio_engine_fail(vphone_blkio_t *e, int error);
