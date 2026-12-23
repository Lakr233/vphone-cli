#define _DARWIN_C_SOURCE
#include "vphone_hv_blkio_core.h"

#include <errno.h>
#include <stdlib.h>
#include <string.h>

#define FREE_BUFS_MAX 64U

/* ---- Buffers ---- */

struct buf *blkio_buf_new(uint32_t cap) {
    struct buf *b = malloc(sizeof(*b) + cap);
    if (b) {
        atomic_init(&b->refs, 1U);
        b->cap = cap;
        b->next = NULL;
    }
    return b;
}

struct buf *blkio_buf_chunk_locked(vphone_blkio_t *e) {
    struct buf *b = e->free_bufs;
    if (b) {
        e->free_bufs = b->next;
        e->nfree_bufs--;
        atomic_store_explicit(&b->refs, 1U, memory_order_relaxed);
        b->next = NULL;
        return b;
    }
    b = blkio_buf_new(BLKIO_CHUNK_SIZE);
    if (!b) {
        BLKIO_LOG("out of memory\n");
        abort();
    }
    return b;
}

struct buf *blkio_buf_ref(struct buf *b) {
    atomic_fetch_add_explicit(&b->refs, 1U, memory_order_relaxed);
    return b;
}

void blkio_buf_unref_locked(vphone_blkio_t *e, struct buf *b) {
    if (!b || atomic_fetch_sub_explicit(&b->refs, 1U, memory_order_acq_rel) != 1U) return;
    if (b->cap == BLKIO_CHUNK_SIZE && e->nfree_bufs < FREE_BUFS_MAX) {
        b->next = e->free_bufs;
        e->free_bufs = b;
        e->nfree_bufs++;
    } else {
        free(b);
    }
}

/* ---- Chunks ---- */

struct chunk **blkio_chunk_slot(vphone_blkio_t *e, uint64_t idx) {
    struct chunk **p = &e->hash[(idx * 0x9e3779b97f4a7c15ULL) >> 52];
    while (*p && (*p)->idx != idx) p = &(*p)->h_next;
    return p;
}

struct chunk *blkio_chunk_get(vphone_blkio_t *e, uint64_t idx) {
    struct chunk **p = blkio_chunk_slot(e, idx);
    if (!*p) {
        struct chunk *c = blkio_xcalloc(sizeof(*c));
        c->idx = idx;
        TAILQ_INIT(&c->recs);
        TAILQ_INIT(&c->loads);
        *p = c;
    }
    return *p;
}

void blkio_chunk_put(vphone_blkio_t *e, struct chunk *c) {
    if (!TAILQ_EMPTY(&c->recs) || !TAILQ_EMPTY(&c->loads) || c->ram || c->file_busy) return;
    struct chunk **p = blkio_chunk_slot(e, c->idx);
    *p = c->h_next;
    free(c);
}

void blkio_ram_drop(vphone_blkio_t *e, struct chunk *c) {
    if (!c->ram) return;
    TAILQ_REMOVE(&e->lru, c, lru);
    e->ram_count--;
    blkio_buf_unref_locked(e, c->ram);
    c->ram = NULL;
}

static void ram_trim(vphone_blkio_t *e) {
    struct chunk *c = TAILQ_FIRST(&e->lru), *next;
    for (; c && e->ram_count > e->ram_max; c = next) {
        next = TAILQ_NEXT(c, lru);
        /* While its slot is being filled this is the only copy a read can use. */
        if (c->file_busy) continue;
        blkio_ram_drop(e, c);
        blkio_chunk_put(e, c);
    }
}

/* Copies a record over a buffer holding [lo, hi) of its chunk. */
void blkio_rec_overlay(const struct rec *r, struct buf *b, uint32_t lo, uint32_t hi) {
    uint32_t s = (uint32_t)(r->off - (r->c->idx << BLKIO_CHUNK_SHIFT)), t = s + (uint32_t)r->len;
    uint32_t from = max32(s, lo), to = min32(t, hi);
    if (from >= to) return;
    if (r->data) memcpy(b->data + (from - lo), r->data->data + (from - s), to - from);
    else memset(b->data + (from - lo), 0, to - from);
}

/* ---- Cache file jobs ---- */

struct file_job {
    vphone_blkio_t *e;
    struct chunk   *c;
    uint32_t        slot;
    struct buf     *full;  /* Initial fill; NULL when bringing the slot up to date */
    uint64_t        upto;
};


static void job_done_locked(vphone_blkio_t *e) {
    if (--e->njobs == 0U) pthread_cond_broadcast(&e->idle);
}

static bool file_tracks(vphone_blkio_t *e, const struct chunk *c) {
    if (!e->cache) return false;
    return (c->file_busy && !c->file_drop) || blkio_cache_lookup(e->cache, c->idx, false) != BLKIO_NO_SLOT;
}

void blkio_file_drop_locked(vphone_blkio_t *e, struct chunk *c) {
    if (!e->cache) return;
    if (c->file_busy) c->file_drop = true;
    blkio_cache_drop(e->cache, c->idx);
}

static void file_run(void *arg) {
    struct file_job *j = arg;
    vphone_blkio_t *e = j->e;
    struct chunk *c = j->c;
    int err = 0;
    if (j->full) {
        err = blkio_cache_write(e->cache, j->slot, 0, j->full->data, chunk_len(e, c->idx));
        pthread_mutex_lock(&e->lock);
        if (!err && !c->file_drop) blkio_cache_commit(e->cache, c->idx, j->slot);
    } else {
        struct { struct buf *data; uint32_t off, len; } w[32];
        uint32_t n = 0;
        pthread_mutex_lock(&e->lock);
        struct rec *r;
        TAILQ_FOREACH(r, &c->recs, c_link) {
            if (r->in_file) continue;
            if (n == 32U || c->file_drop) break;
            w[n].data = r->data ? blkio_buf_ref(r->data) : NULL;
            w[n].off = (uint32_t)(r->off & (BLKIO_CHUNK_SIZE - 1U));
            w[n++].len = (uint32_t)r->len;
            j->upto = r->seq;
        }
        pthread_mutex_unlock(&e->lock);
        static const uint8_t zeros[BLKIO_CHUNK_SIZE];
        for (uint32_t i = 0; i < n && !err; i++) {
            err = blkio_cache_write(e->cache, j->slot, w[i].off, w[i].data ? w[i].data->data : zeros, w[i].len);
        }
        pthread_mutex_lock(&e->lock);
        for (uint32_t i = 0; i < n; i++) blkio_buf_unref_locked(e, w[i].data);
    }
    bool dropped = c->file_drop;
    c->file_busy = c->file_drop = false;
    if (err) {
        if (!e->cache_frozen) BLKIO_LOG("cache write failed, adding nothing more: %s\n", strerror(err));
        e->cache_frozen = true;
        if (!dropped) blkio_cache_drop(e->cache, c->idx);
    } else if (!dropped) {
        struct rec *r;
        TAILQ_FOREACH(r, &c->recs, c_link) {
            if (r->seq <= j->upto) r->in_file = true;
        }
    }
    blkio_cache_unref(e->cache, j->slot);
    blkio_buf_unref_locked(e, j->full);
    blkio_file_apply_locked(e, c);
    bool freed = blkio_chunk_release(e, c);
    ram_trim(e);
    job_done_locked(e);
    pthread_mutex_unlock(&e->lock);
    free(j);
    if (freed) blkio_pump(e);
}

static void file_post_locked(vphone_blkio_t *e, struct chunk *c, uint32_t slot, struct buf *full) {
    struct file_job *j = blkio_xcalloc(sizeof(*j));
    struct rec *last = TAILQ_LAST(&c->recs, rec_list);
    *j = (struct file_job){ .e = e, .c = c, .slot = slot, .full = full ? blkio_buf_ref(full) : NULL,
                            .upto = full && last ? last->seq : 0ULL };
    c->file_busy = true;
    e->njobs++;
    blkio_pool_post(e->pool, file_run, j);
}

/* Writes records the chunk's slot does not have yet. */
void blkio_file_apply_locked(vphone_blkio_t *e, struct chunk *c) {
    if (!e->cache || c->file_busy) return;
    uint32_t slot = blkio_cache_lookup(e->cache, c->idx, false);
    if (slot == BLKIO_NO_SLOT) return;
    struct rec *r;
    TAILQ_FOREACH(r, &c->recs, c_link) {
        if (!r->in_file) {
            blkio_cache_ref(e->cache, slot);
            file_post_locked(e, c, slot, NULL);
            return;
        }
    }
}

/* Puts a complete, current copy of a chunk into the cache file. */
static void file_insert_locked(vphone_blkio_t *e, struct chunk *c, struct buf *full) {
    if (!e->cache || e->cache_frozen || c->file_busy || e->closing) return;
    if (blkio_cache_lookup(e->cache, c->idx, false) != BLKIO_NO_SLOT) return;
    uint64_t evicted;
    uint32_t slot = blkio_cache_take(e->cache, &evicted);
    if (slot == BLKIO_NO_SLOT) return;
    if (evicted != UINT64_MAX) {
        struct chunk *old = *blkio_chunk_slot(e, evicted);
        if (old) (void)blkio_chunk_release(e, old);
    }
    struct rec *r;
    TAILQ_FOREACH(r, &c->recs, c_link) r->in_file = false;
    file_post_locked(e, c, slot, full);
}

/* ---- Refused operations ---- */

void blkio_refused_set_locked(vphone_blkio_t *e, bool *flag) {
    if (*flag) return;
    *flag = true;
    e->nrefused++;
}

void blkio_refused_clear_locked(vphone_blkio_t *e, bool *flag) {
    if (!*flag) return;
    *flag = false;
    if (--e->nrefused == 0U && e->be->recovered) e->be->recovered(e->be);
}

/* ---- Records ---- */

void blkio_rec_free(vphone_blkio_t *e, struct rec *r) {
    e->wb_bytes -= RECORD_OVERHEAD + (r->data ? r->len : 0ULL);
    e->nrecs--;
    blkio_refused_clear_locked(e, &r->refused);
    blkio_buf_unref_locked(e, r->data);
    free(r);
    if (e->nrecs == 0ULL) pthread_cond_broadcast(&e->idle);
}

/* An unanswered trim that overlaps the range and is older than `before`, or NULL. */
struct rec *blkio_trim_find_locked(vphone_blkio_t *e, uint64_t off, uint64_t len, uint64_t before) {
    /* A trim is no longer than a bucket's span, so one that starts two spans earlier cannot reach us. */
    uint64_t k = off >> REQ_MAX_SHIFT, last = (off + len - 1ULL) >> REQ_MAX_SHIFT;
    for (k = k ? k - 1ULL : 0ULL; k <= last; k++) {
        struct rec *t;
        TAILQ_FOREACH(t, trim_bucket(e, k << REQ_MAX_SHIFT), c_link) {
            if (t->seq >= before) break;
            if (ranges_overlap(t->off, t->len, off, len)) return t;
        }
    }
    return NULL;
}

/* Drops records nothing needs any more; see the rules at the top. May free the chunk. */
bool blkio_chunk_release(vphone_blkio_t *e, struct chunk *c) {
    bool freed = false, tracked = file_tracks(e, c);
    struct rec *r;
    while ((r = TAILQ_FIRST(&c->recs))) {
        if (r->state != REC_DURABLE || (tracked && !r->in_file)) {
            r->stable_tick = 0ULL;
            break;
        }
        if (r->stable_tick == 0ULL) r->stable_tick = ++e->tick;
        bool pinned = false;
        struct load *l;
        TAILQ_FOREACH(l, &c->loads, c_link) {
            if (l->state == LOAD_RUNNING && l->tick < r->stable_tick) { pinned = true; break; }
        }
        if (pinned) break;
        TAILQ_REMOVE(&c->recs, r, c_link);
        blkio_rec_free(e, r);
        freed = true;
    }
    blkio_chunk_put(e, c);
    return freed;
}

/* ---- Requests ---- */

void blkio_req_finish(vphone_blkio_t *e, vphone_blkio_req_t *req) {
    if (e->trace) {
        uint8_t fl = (uint8_t)((req->hit_bytes && req->hit_bytes == req->length ? VPHONE_BLKTRACE_F_HIT : 0U) |
                               (req->status ? VPHONE_BLKTRACE_F_ERROR : 0U) |
                               ((req->flags & VPHONE_BLKIO_F_FUA) ? VPHONE_BLKTRACE_F_FUA : 0U));
        vphone_blktrace_add(e->trace, req->t_submit, blkio_now_ns(), req->op, fl, req->offset, req->length, req->depth);
    }
    int status = req->status;
    req->done(req, status);
    pthread_mutex_lock(&e->lock);
    if (--e->active == 0U) pthread_cond_broadcast(&e->idle);
    pthread_mutex_unlock(&e->lock);
}

bool blkio_req_part_done_locked(vphone_blkio_req_t *req, int error) {
    if (error && !req->status) req->status = error;
    return --req->pending == 0U;
}

/* Finishes n parts of a request; the caller holds no lock. */
void blkio_req_part_done(vphone_blkio_t *e, vphone_blkio_req_t *req, int error) {
    pthread_mutex_lock(&e->lock);
    bool last = blkio_req_part_done_locked(req, error);
    pthread_mutex_unlock(&e->lock);
    if (last) blkio_req_finish(e, req);
}

bool blkio_req_copy(vphone_blkio_req_t *req, uint64_t off, void *host, size_t len, bool to_caller) {
    if (req->copy) return req->copy(req, off, host, len, to_caller);
    uint8_t *h = host;
    for (uint32_t i = 0; i < req->iovcnt && len > 0U; i++) {
        if (off >= req->iov[i].iov_len) { off -= req->iov[i].iov_len; continue; }
        size_t k = req->iov[i].iov_len - (size_t)off;
        if (k > len) k = len;
        uint8_t *g = (uint8_t *)req->iov[i].iov_base + off;
        memcpy(to_caller ? g : h, to_caller ? h : g, k);
        h += k;
        len -= k;
        off = 0ULL;
    }
    return len == 0U;
}

void blkio_pieces_deliver(vphone_blkio_t *e, struct piece_list *list, struct buf *b, uint32_t lo, int error) {
    struct piece *p;
    while ((p = STAILQ_FIRST(list))) {
        STAILQ_REMOVE_HEAD(list, link);
        struct buf *src = b ? b : p->buf;
        uint32_t base = b ? lo : p->buf_lo;
        int err = error;
        if (!err && !blkio_req_copy(p->req, p->req_off, src->data + (p->c_off - base), p->len, true)) err = ECANCELED;
        pthread_mutex_lock(&e->lock);
        blkio_buf_unref_locked(e, p->buf);
        bool last = blkio_req_part_done_locked(p->req, err);
        pthread_mutex_unlock(&e->lock);
        if (last) blkio_req_finish(e, p->req);
        free(p);
    }
}

/* ---- Loads ---- */

void blkio_load_free_locked(vphone_blkio_t *e, struct load *l) {
    blkio_refused_clear_locked(e, &l->refused);
    blkio_buf_unref_locked(e, l->buf);
    free(l);
    if (--e->nloads == 0U) pthread_cond_broadcast(&e->idle);
}

static struct load *load_new_locked(vphone_blkio_t *e, struct chunk *c, uint32_t lo, uint32_t hi, uint8_t prio) {
    struct load *l = blkio_xcalloc(sizeof(*l));
    l->e = e;
    l->c = c;
    l->lo = lo;
    l->hi = hi;
    l->prio = prio;
    l->slot = BLKIO_NO_SLOT;
    STAILQ_INIT(&l->waiters);
    TAILQ_INSERT_TAIL(&c->loads, l, c_link);
    e->nloads++;
    return l;
}

static void load_queue_locked(vphone_blkio_t *e, struct load *l, bool front) {
    l->state = LOAD_QUEUED;
    l->from_file = false;
    if (front) TAILQ_INSERT_HEAD(&e->rqueue[l->prio], l, q_link);
    else TAILQ_INSERT_TAIL(&e->rqueue[l->prio], l, q_link);
}

/* The data of a load arrived (or not). Takes ownership of the load. */
void blkio_load_complete(vphone_blkio_t *e, struct load *l, int error) {
    struct chunk *c = l->c;
    struct piece_list waiters = STAILQ_HEAD_INITIALIZER(waiters);
    pthread_mutex_lock(&e->lock);
    if (l->from_file) {
        blkio_cache_unref(e->cache, l->slot);
        l->slot = BLKIO_NO_SLOT;
        if (error) {
            BLKIO_LOG("cache read failed: %s\n", strerror(error));
            blkio_file_drop_locked(e, c);
            error = BLKIO_RETRY;
        }
    }
    if (error == BLKIO_RETRY && !e->failed) {
        load_queue_locked(e, l, true);
        pthread_mutex_unlock(&e->lock);
        return;
    }
    if (error == BLKIO_RETRY) error = e->failed;
    if (!error) {
        struct rec *r;
        TAILQ_FOREACH(r, &c->recs, c_link) blkio_rec_overlay(r, l->buf, l->lo, l->hi);
        uint32_t clen = chunk_len(e, c->idx);
        if (!l->from_file && e->caching && l->lo == 0U && l->hi == clen && !l->no_insert && !c->ram &&
            !blkio_trim_find_locked(e, c->idx << BLKIO_CHUNK_SHIFT, clen, UINT64_MAX)) {
            c->ram = blkio_buf_ref(l->buf);
            TAILQ_INSERT_TAIL(&e->lru, c, lru);
            e->ram_count++;
            file_insert_locked(e, c, l->buf);
        }
    }
    TAILQ_REMOVE(&c->loads, l, c_link);
    STAILQ_CONCAT(&waiters, &l->waiters);
    struct buf *b = blkio_buf_ref(l->buf);
    uint32_t lo = l->lo;
    blkio_load_free_locked(e, l);
    (void)blkio_chunk_release(e, c);
    ram_trim(e);
    pthread_mutex_unlock(&e->lock);
    blkio_pieces_deliver(e, &waiters, b, lo, error);
    pthread_mutex_lock(&e->lock);
    blkio_buf_unref_locked(e, b);
    pthread_mutex_unlock(&e->lock);
}

static void file_load_run(void *arg) {
    struct load *l = arg;
    vphone_blkio_t *e = l->e;
    int err = blkio_cache_read(e->cache, l->slot, l->lo, l->buf->data, l->hi - l->lo);
    blkio_load_complete(e, l, err);
    blkio_pump(e);
    pthread_mutex_lock(&e->lock);
    job_done_locked(e);
    pthread_mutex_unlock(&e->lock);
}

/* ---- Reads ---- */

/* True when records alone hold all of [lo, hi). Everything is a multiple of a sector. */
static bool recs_cover(const struct chunk *c, uint32_t lo, uint32_t hi) {
    if (TAILQ_EMPTY(&c->recs)) return false;
    uint64_t map[2] = { 0 };
    const struct rec *r;
    TAILQ_FOREACH(r, &c->recs, c_link) {
        uint32_t s = (uint32_t)(r->off & (BLKIO_CHUNK_SIZE - 1U)) / BLKIO_SECTOR;
        for (uint32_t k = s; k < s + (uint32_t)r->len / BLKIO_SECTOR; k++) map[k >> 6] |= 1ULL << (k & 63U);
    }
    for (uint32_t k = lo / BLKIO_SECTOR; k < hi / BLKIO_SECTOR; k++) {
        if (!(map[k >> 6] & (1ULL << (k & 63U)))) return false;
    }
    return true;
}

/* Starts fetching a whole chunk nobody asked for yet. Returns false when there is nothing to do. */
bool blkio_prefetch_locked(vphone_blkio_t *e, uint64_t idx, uint8_t prio) {
    if (idx >= e->nchunks) return false;
    if (e->cache && blkio_cache_lookup(e->cache, idx, false) != BLKIO_NO_SLOT) return false;
    struct chunk *c = blkio_chunk_get(e, idx);
    if (c->ram || !TAILQ_EMPTY(&c->loads)) {
        blkio_chunk_put(e, c);
        return false;
    }
    struct load *l = load_new_locked(e, c, 0U, chunk_len(e, idx), prio);
    load_queue_locked(e, l, false);
    return true;
}

static void read_ahead_locked(vphone_blkio_t *e, uint64_t off, uint64_t len) {
    struct ra_stream *s = NULL, *old = &e->ra[0];
    uint64_t end = off + len;
    for (uint32_t i = 0; i < RA_STREAMS && !s; i++) {
        struct ra_stream *c = &e->ra[i];
        /* Requests of one stream may arrive slightly out of order. */
        if (c->hits && off + BLKIO_CHUNK_SIZE >= c->next && off <= c->next + BLKIO_CHUNK_SIZE) s = c;
        if (c->used < old->used) old = c;
    }
    if (!s) {
        *old = (struct ra_stream){ .next = end, .used = ++e->ra_clock, .hits = 1U };
        return;
    }
    s->used = ++e->ra_clock;
    if (end <= s->next) return;
    s->next = end;
    if (++s->hits < 3U) return;
    uint64_t w = s->window ? 2ULL * s->window : 2ULL * BLKIO_CHUNK_SIZE;
    if (w < len) w = len;
    if (w > e->ra_max) w = e->ra_max;
    s->window = (uint32_t)w;
    uint64_t from = (end + BLKIO_CHUNK_SIZE - 1ULL) >> BLKIO_CHUNK_SHIFT, to = (end + w) >> BLKIO_CHUNK_SHIFT;
    if (from < s->end) from = s->end;
    for (; from <= to && from < e->nchunks; from++) {
        if (blkio_prefetch_locked(e, from, PRIO_AHEAD)) e->st.read_ahead_chunks++;
    }
    if (from > s->end) s->end = from;
}

static void bootset_note_locked(vphone_blkio_t *e, uint64_t idx) {
    if (e->rec_seen[idx >> 3] & (1U << (idx & 7U))) return;
    if (e->rec_count == e->rec_cap) {
        uint32_t cap = e->rec_cap ? e->rec_cap * 2U : 4096U;
        uint32_t *v = realloc(e->rec_list, cap * sizeof(*v));
        if (!v) return;
        e->rec_list = v;
        e->rec_cap = cap;
    }
    e->rec_seen[idx >> 3] |= (uint8_t)(1U << (idx & 7U));
    e->rec_list[e->rec_count++] = (uint32_t)idx;
}

struct bootset_job { vphone_blkio_t *e; uint32_t *list, count; };

static void bootset_run(void *arg) {
    struct bootset_job *j = arg;
    int err = blkio_bootset_save(j->e->boot_path, j->e->size, j->list, j->count);
    if (err) BLKIO_LOG("boot set not saved: %s\n", strerror(err));
    pthread_mutex_lock(&j->e->lock);
    job_done_locked(j->e);
    pthread_mutex_unlock(&j->e->lock);
    free(j->list);
    free(j);
}

void blkio_bootset_finish_locked(vphone_blkio_t *e) {
    struct bootset_job *j = blkio_xcalloc(sizeof(*j));
    *j = (struct bootset_job){ e, e->rec_list, e->rec_count };
    free(e->rec_seen);
    e->rec_seen = NULL;
    e->rec_list = NULL;
    e->njobs++;
    blkio_pool_post(e->pool, bootset_run, j);
}

void blkio_read_submit(vphone_blkio_t *e, vphone_blkio_req_t *req) {
    struct piece_list ready = STAILQ_HEAD_INITIALIZER(ready);
    struct load *inline_load = NULL;
    pthread_mutex_lock(&e->lock);
    if (e->failed) {
        int err = e->failed;
        pthread_mutex_unlock(&e->lock);
        blkio_req_part_done(e, req, err);
        return;
    }
    req->pending = 1U;
    uint64_t pos = req->offset, end = req->offset + req->length;
    while (pos < end) {
        uint64_t idx = pos >> BLKIO_CHUNK_SHIFT;
        uint32_t lo = (uint32_t)(pos & (BLKIO_CHUNK_SIZE - 1U));
        uint32_t hi = end - pos < BLKIO_CHUNK_SIZE - lo ? lo + (uint32_t)(end - pos) : BLKIO_CHUNK_SIZE;
        struct piece *p = blkio_xcalloc(sizeof(*p));
        *p = (struct piece){ .req = req, .req_off = pos - req->offset, .c_off = lo, .len = hi - lo };
        req->pending++;
        pos += hi - lo;
        if (e->rec_seen) bootset_note_locked(e, idx);

        struct chunk *c = blkio_chunk_get(e, idx);
        if (c->ram) {
            TAILQ_REMOVE(&e->lru, c, lru);
            TAILQ_INSERT_TAIL(&e->lru, c, lru);
            p->buf = blkio_buf_ref(c->ram);
            req->hit_bytes += p->len;
            STAILQ_INSERT_TAIL(&ready, p, link);
            if (e->cache) (void)blkio_cache_lookup(e->cache, idx, true);
            continue;
        }
        if (recs_cover(c, lo, hi)) {
            p->buf = blkio_buf_chunk_locked(e);
            p->buf_lo = lo;
            struct rec *r;
            TAILQ_FOREACH(r, &c->recs, c_link) blkio_rec_overlay(r, p->buf, lo, hi);
            req->hit_bytes += p->len;
            STAILQ_INSERT_TAIL(&ready, p, link);
            continue;
        }
        uint32_t slot = e->cache ? blkio_cache_lookup(e->cache, idx, true) : BLKIO_NO_SLOT;
        if (slot != BLKIO_NO_SLOT) {
            struct load *l = load_new_locked(e, c, lo, hi, PRIO_DEMAND);
            l->from_file = true;
            l->slot = slot;
            l->state = LOAD_RUNNING;
            l->tick = ++e->tick;
            l->buf = blkio_buf_chunk_locked(e);
            STAILQ_INSERT_TAIL(&l->waiters, p, link);
            blkio_cache_ref(e->cache, slot);
            req->hit_bytes += p->len;
            e->njobs++;
            /* A lone request is served right here; with more around, other threads help. */
            if (!inline_load && e->active == 1U && pos >= end) inline_load = l;
            else blkio_pool_post(e->pool, file_load_run, l);
            continue;
        }
        struct load *l;
        TAILQ_FOREACH(l, &c->loads, c_link) {
            if (!l->from_file && l->lo <= lo && l->hi >= hi) break;
        }
        if (!l) {
            uint32_t llo = e->caching ? 0U : lo, lhi = e->caching ? chunk_len(e, idx) : hi;
            l = load_new_locked(e, c, llo, lhi, PRIO_DEMAND);
            load_queue_locked(e, l, false);
        } else if (l->state == LOAD_QUEUED && l->prio != PRIO_DEMAND) {
            TAILQ_REMOVE(&e->rqueue[l->prio], l, q_link);
            l->prio = PRIO_DEMAND;
            load_queue_locked(e, l, false);
        }
        STAILQ_INSERT_TAIL(&l->waiters, p, link);
    }
    e->st.read_hit_bytes += req->hit_bytes;
    if (e->ra_max && !e->closing) read_ahead_locked(e, req->offset, req->length);
    if (e->rec_seen && blkio_now_ns() > e->boot_until) blkio_bootset_finish_locked(e);
    pthread_mutex_unlock(&e->lock);
    blkio_pieces_deliver(e, &ready, NULL, 0U, 0);
    if (inline_load) file_load_run(inline_load);
    blkio_req_part_done(e, req, 0);
}

