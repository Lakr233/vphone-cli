#define _DARWIN_C_SOURCE
#include "vphone_hv_blkio_core.h"

#include <errno.h>
#include <stdlib.h>
#include <string.h>

#define POOL_THREADS 4U

/* ---- Injected latency ---- */

static void *delay_main(void *arg) {
    struct delay_line *d = arg;
    vphone_blkio_t *e = d->e;
    pthread_setname_np("vphone-blkio-delay");
    pthread_mutex_lock(&e->lock);
    for (;;) {
        blkio_op_t *op = TAILQ_FIRST(&d->ops);
        if (!op) {
            if (e->stop) break;
            pthread_cond_wait(&d->cond, &e->lock);
            continue;
        }
        TAILQ_REMOVE(&d->ops, op, link);
        pthread_mutex_unlock(&e->lock);
        blkio_precise_sleep(op->due);
        blkio_op_finish(e, op, op->error);
        pthread_mutex_lock(&e->lock);
    }
    pthread_mutex_unlock(&e->lock);
    return NULL;
}

static bool delay_start(vphone_blkio_t *e, struct delay_line *d, uint32_t us) {
    d->e = e;
    d->delay = us * 1000ULL;
    TAILQ_INIT(&d->ops);
    pthread_cond_init(&d->cond, NULL);
    d->running = us > 0U && pthread_create(&d->thread, NULL, delay_main, d) == 0;
    return us == 0U || d->running;
}

static void ev_op_done(void *ctx, blkio_op_t *op, int error) {
    vphone_blkio_t *e = ctx;
    struct delay_line *d = op->kind == VPHONE_BLKIO_READ ? &e->delay_rd : &e->delay_wr;
    if (error == BLKIO_RETRY) {
        /* The session is over even if down() has not arrived yet. Sending more now would only
         * bring it straight back. */
        pthread_mutex_lock(&e->lock);
        if (op->gen == e->gen) e->gen = 0ULL;
        pthread_mutex_unlock(&e->lock);
    }
    if (!d->running || error == BLKIO_RETRY) {
        blkio_op_finish(e, op, error);
        return;
    }
    op->error = error;
    op->due = blkio_now_ns() + d->delay;
    pthread_mutex_lock(&e->lock);
    TAILQ_INSERT_TAIL(&d->ops, op, link);
    pthread_cond_signal(&d->cond);
    pthread_mutex_unlock(&e->lock);
}

/* ---- Backend sessions ---- */

static void ev_up(void *ctx, uint64_t gen) {
    vphone_blkio_t *e = ctx;
    pthread_mutex_lock(&e->lock);
    e->gen = gen;
    e->nconn = e->be->nconn;
    pthread_mutex_unlock(&e->lock);
    blkio_pump(e);
}

static int cmp_rec(const void *a, const void *b) {
    const struct rec *x = *(struct rec *const *)a, *y = *(struct rec *const *)b;
    if (x->seq != y->seq) return x->seq < y->seq ? -1 : 1;
    return x->off < y->off ? -1 : x->off > y->off;
}

static void ev_down(void *ctx) {
    vphone_blkio_t *e = ctx;
    pthread_mutex_lock(&e->lock);
    e->gen = 0ULL;
    e->flush_needed = true;
    /* Answered is not durable: without a flush these writes may have died with the server. */
    TAILQ_CONCAT(&e->acked, &e->flushing, s_link);
    uint32_t n = 0;
    struct rec *r;
    TAILQ_FOREACH(r, &e->acked, s_link) n++;
    TAILQ_FOREACH(r, &e->unacked, s_link) n++;
    struct rec **v = blkio_xcalloc((n + 1U) * sizeof(*v));
    uint32_t k = 0;
    TAILQ_FOREACH(r, &e->unacked, s_link) v[k++] = r;
    TAILQ_FOREACH(r, &e->acked, s_link) {
        r->state = REC_QUEUED;
        v[k++] = r;
        e->st.replayed_writes++;
    }
    qsort(v, k, sizeof(*v), cmp_rec);
    TAILQ_INIT(&e->unacked);
    TAILQ_INIT(&e->acked);
    TAILQ_INIT(&e->wqueue);
    for (uint32_t i = 0; i < k; i++) {
        TAILQ_INSERT_TAIL(&e->unacked, v[i], s_link);
        if (v[i]->state == REC_QUEUED) TAILQ_INSERT_TAIL(&e->wqueue, v[i], q_link);
    }
    e->acked_bytes = 0ULL;
    free(v);
    pthread_mutex_unlock(&e->lock);
}

static void ev_failed(void *ctx, int error) { blkio_engine_fail(ctx, error); }

/* ---- Public interface ---- */

bool vphone_blkio_is_url(const char *path) {
    return path && (!strncmp(path, "nbd://", 6) || !strncmp(path, "nbd+unix://", 11) ||
                    !strncmp(path, "file://", 7) || !strcmp(path, "host://root"));
}

uint64_t vphone_blkio_size(const vphone_blkio_t *e) { return e->size; }

void vphone_blkio_submit(vphone_blkio_t *e, vphone_blkio_req_t *req) {
    req->status = 0;
    req->pending = 1U;
    req->hit_bytes = 0ULL;
    req->t_submit = e->trace ? blkio_now_ns() : 0ULL;
    bool write = req->op == VPHONE_BLKIO_WRITE || req->op == VPHONE_BLKIO_TRIM || req->op == VPHONE_BLKIO_WRITE_ZEROES;
    bool barrier = req->op == VPHONE_BLKIO_BARRIER && !e->barrier_is_flush;
    int err = 0;
    if (write || req->op == VPHONE_BLKIO_READ) {
        if (((req->offset | req->length) & (BLKIO_SECTOR - 1U)) || req->length > e->size ||
            req->offset > e->size - req->length || req->length > (1ULL << REQ_MAX_SHIFT)) {
            err = EINVAL;
        }
        if (write && e->read_only) err = EROFS;
    } else if (req->op != VPHONE_BLKIO_FLUSH && req->op != VPHONE_BLKIO_BARRIER) {
        err = ENOTSUP;
    }
    bool drop = !err && ((write && (req->length == 0ULL || (req->op == VPHONE_BLKIO_TRIM && !e->be->can_trim))) ||
                         (!write && req->op != VPHONE_BLKIO_READ && e->read_only));

    pthread_mutex_lock(&e->lock);
    req->depth = ++e->active;
    req->seq = ++e->seq;
    if (!err) err = e->failed;
    switch (req->op) {
    case VPHONE_BLKIO_READ: e->st.reads++; e->st.read_bytes += req->length; break;
    case VPHONE_BLKIO_WRITE: e->st.writes++; e->st.write_bytes += req->length; break;
    case VPHONE_BLKIO_FLUSH: e->st.flushes++; break;
    case VPHONE_BLKIO_BARRIER: e->st.barriers++; break;
    case VPHONE_BLKIO_TRIM: e->st.trims++; break;
    default: break;
    }
    if (!err && !drop && write) {
        req->epoch = e->epoch;
        e->last_write_seq = req->seq;
        TAILQ_INSERT_TAIL(&e->admit, req, link);
        pthread_mutex_unlock(&e->lock);
        blkio_admit_run(e);
        return;
    }
    if (!err && !drop && req->op == VPHONE_BLKIO_READ) {
        pthread_mutex_unlock(&e->lock);
        blkio_read_submit(e, req);
        return;
    }
    if (!err && !drop && !(barrier && e->last_write_seq <= e->last_barrier_seq)) {
        struct flush_entry *f = blkio_xcalloc(sizeof(*f));
        f->seq = req->seq;
        if (barrier) {
            e->last_barrier_seq = req->seq;
            f->epoch = ++e->epoch;
        } else {
            f->req = req;
        }
        TAILQ_INSERT_TAIL(&e->flushes, f, link);
        if (!barrier) {
            pthread_mutex_unlock(&e->lock);
            return;
        }
    }
    pthread_mutex_unlock(&e->lock);
    blkio_req_part_done(e, req, err);
}

void vphone_blkio_kick(vphone_blkio_t *e) { blkio_pump(e); }

void vphone_blkio_get_stats(vphone_blkio_t *e, vphone_blkio_stats_t *out) {
    uint64_t rc = e->be->reconnects(e->be);
    pthread_mutex_lock(&e->lock);
    *out = e->st;
    out->reconnects = rc;
    out->buffered_bytes = e->wb_bytes;
    if (e->cache) {
        out->cache_slots = blkio_cache_slots(e->cache);
        out->cache_used = blkio_cache_used(e->cache);
        out->cache_warm = blkio_cache_is_warm(e->cache);
    }
    pthread_mutex_unlock(&e->lock);
}

vphone_blkio_t *vphone_blkio_open(const char *url, bool read_only, const vphone_blkio_options_t *opts,
                                  char *err, size_t err_cap) {
    static const vphone_blkio_options_t k_defaults;
    const vphone_blkio_options_t *o = opts ? opts : &k_defaults;
    char msg[512] = { 0 };
    blkio_backend_t *be;
    if (!strcmp(url, "host://root")) be = blkio_host_open(o->host, read_only, msg, sizeof(msg));
    else if (!strncmp(url, "file://", 7)) be = blkio_file_open(url + 7, read_only, msg, sizeof(msg));
    else be = blkio_nbd_open(url, read_only, o, msg, sizeof(msg));
    if (!be) {
        if (err) snprintf(err, err_cap, "%s", msg);
        return NULL;
    }
    vphone_blkio_t *e = blkio_xcalloc(sizeof(*e));
    e->be = be;
    e->size = be->size & ~(uint64_t)(BLKIO_SECTOR - 1U);
    e->nchunks = (e->size + BLKIO_CHUNK_SIZE - 1ULL) >> BLKIO_CHUNK_SHIFT;
    e->nconn = 1U;
    e->read_only = read_only;
    e->write_behind = !o->no_write_behind;
    e->barrier_is_flush = o->barrier_is_flush;
    if (!be->can_flush && !read_only) {
        BLKIO_LOG("server offers no FLUSH: write-behind is off and durability is up to the server\n");
        e->write_behind = false;
    }
    e->wb_limit = (uint64_t)(o->write_buffer_kb ? o->write_buffer_kb : 65536U) << 10;
    e->ram_max = o->no_memory_cache ? 0U : (o->memory_cache_kb ? o->memory_cache_kb : 16384U) >> 6;
    e->flush_needed = true; /* Whoever wrote to the volume before us may not have flushed */
    pthread_mutex_init(&e->lock, NULL);
    pthread_cond_init(&e->idle, NULL);
    TAILQ_INIT(&e->lru);
    TAILQ_INIT(&e->admit);
    TAILQ_INIT(&e->wqueue);
    TAILQ_INIT(&e->tqueue);
    TAILQ_INIT(&e->unacked);
    TAILQ_INIT(&e->acked);
    TAILQ_INIT(&e->flushing);
    for (uint32_t i = 0; i < TRIM_BUCKETS; i++) TAILQ_INIT(&e->trims[i]);
    TAILQ_INIT(&e->flushes);
    for (uint32_t i = 0; i < PRIO_COUNT; i++) TAILQ_INIT(&e->rqueue[i]);

    bool ok = true;
    if (o->cache_path && o->cache_path[0]) {
        bool fatal = false;
        uint64_t bytes = (uint64_t)(o->cache_mb ? o->cache_mb : 4096U) << 20;
        e->cache = blkio_cache_open(o->cache_path, bytes, e->size, o->volume_epoch, &fatal, msg, sizeof(msg));
        if (!e->cache && !fatal) {
            BLKIO_LOG("running without a cache file: %s\n", msg);
            /* This run may write to the volume without the file being marked dirty. Left behind clean, a
             * later run under the same epoch would trust blocks from before these writes. */
            fatal = !blkio_cache_discard(o->cache_path);
            if (fatal) snprintf(msg, sizeof(msg), "%s can neither be used nor removed", o->cache_path);
        }
        ok = !fatal;
    }
    e->caching = e->cache || e->ram_max > 0U;
    if (e->caching && !o->no_read_ahead) {
        e->ra_max = (uint64_t)(o->read_ahead_kb ? o->read_ahead_kb : 1024U) << 10;
        /* Read-ahead that does not fit would push itself out before it is used. */
        if (!e->cache && e->ra_max > (uint64_t)e->ram_max * BLKIO_CHUNK_SIZE / 2ULL) {
            e->ra_max = (uint64_t)e->ram_max * BLKIO_CHUNK_SIZE / 2ULL;
        }
    }
    if (ok && o->boot_set_path && o->boot_set_path[0]) {
        e->boot_path = strdup(o->boot_set_path);
        e->rec_seen = calloc(1, (size_t)(e->nchunks / 8ULL + 1ULL));
        e->boot_until = blkio_now_ns() + (o->boot_set_seconds ? o->boot_set_seconds : 60U) * 1000000000ULL;
        if (!e->boot_path || !e->rec_seen) ok = false;
        if (ok && !o->no_boot_prefetch && e->cache) {
            e->boot_list = blkio_bootset_load(o->boot_set_path, e->size, &e->boot_count);
            uint32_t most = blkio_cache_slots(e->cache) / 5U * 4U;
            if (e->boot_count > most) e->boot_count = most;
        } else if (ok && !o->no_boot_prefetch) {
            BLKIO_LOG("no cache file: the boot set is recorded but not prefetched\n");
        }
    }
    /* Only the optional cache file and boot-set recorder post jobs here.
     * Disk transfers already run on the backend's own workers. */
    if (ok && (e->cache || e->boot_path)) {
        e->pool = blkio_pool_create(POOL_THREADS);
        if (!e->pool) ok = false;
    }
    bool delays = delay_start(e, &e->delay_rd, o->inject_read_us);
    if (!delay_start(e, &e->delay_wr, o->inject_write_us)) delays = false;
    if (o->trace_path && o->trace_path[0]) e->trace = vphone_blktrace_open(o->trace_path, e->size);
    if (!ok || !delays) {
        if (err) snprintf(err, err_cap, "%s", msg[0] ? msg : "out of resources");
        e->failed = ECANCELED; /* Nothing was started; skip the write-back */
        (void)vphone_blkio_close(e);
        return NULL;
    }
    static const blkio_events_t k_events = { .up = ev_up, .down = ev_down, .op_done = ev_op_done, .failed = ev_failed };
    blkio_events_t ev = k_events;
    ev.ctx = e;
    be->start(be, &ev);
    return e;
}

struct sync_wait { pthread_mutex_t lock; pthread_cond_t cond; bool done; int status; };

static void sync_done(vphone_blkio_req_t *req, int status) {
    struct sync_wait *w = req->user;
    pthread_mutex_lock(&w->lock);
    w->done = true;
    w->status = status;
    pthread_cond_signal(&w->cond);
    pthread_mutex_unlock(&w->lock);
}

static void delay_stop(struct delay_line *d) {
    if (d->running) pthread_join(d->thread, NULL);
    pthread_cond_destroy(&d->cond);
}

int vphone_blkio_close(vphone_blkio_t *e) {
    if (!e) return 0;
    e->be->closing(e->be);
    pthread_mutex_lock(&e->lock);
    while (e->active > 0U) pthread_cond_wait(&e->idle, &e->lock);
    vphone_blktrace_close(e->trace); /* Our own last flush is not a request */
    e->trace = NULL;
    e->closing = true;
    if (e->rec_seen && !e->failed) blkio_bootset_finish_locked(e);
    for (uint32_t i = PRIO_AHEAD; i < PRIO_COUNT; i++) {
        struct load *l;
        while ((l = TAILQ_FIRST(&e->rqueue[i]))) {
            TAILQ_REMOVE(&e->rqueue[i], l, q_link);
            TAILQ_REMOVE(&l->c->loads, l, c_link);
            blkio_chunk_put(e, l->c);
            blkio_load_free_locked(e, l);
        }
    }
    bool started = !e->failed;
    pthread_mutex_unlock(&e->lock);

    int status = 0;
    bool flushed = false;
    /* Both outlive the wait below, which ends after the engine's last access to them. */
    struct sync_wait w = { .lock = PTHREAD_MUTEX_INITIALIZER, .cond = PTHREAD_COND_INITIALIZER };
    vphone_blkio_req_t req = { .op = VPHONE_BLKIO_FLUSH, .done = sync_done, .user = &w };
    if (started && !e->read_only) {
        vphone_blkio_submit(e, &req);
        vphone_blkio_kick(e);
        pthread_mutex_lock(&w.lock);
        while (!w.done) pthread_cond_wait(&w.cond, &w.lock);
        pthread_mutex_unlock(&w.lock);
        status = w.status;
        flushed = status == 0;
    }
    pthread_mutex_lock(&e->lock);
    while (e->active > 0U || e->nloads > 0U || e->njobs > 0U || e->nops > 0U || (!e->failed && e->nrecs > 0ULL)) {
        pthread_cond_wait(&e->idle, &e->lock);
    }
    /* With the last flush done only trims can be left, and losing those loses no data. */
    if (e->failed && !status && !flushed) status = e->failed;
    e->stop = true;
    pthread_cond_broadcast(&e->delay_rd.cond);
    pthread_cond_broadcast(&e->delay_wr.cond);
    pthread_mutex_unlock(&e->lock);

    e->be->destroy(e->be); /* Joins the backend's threads */
    delay_stop(&e->delay_rd);
    delay_stop(&e->delay_wr);
    blkio_pool_destroy(e->pool);
    blkio_cache_close(e->cache, status == 0);

    for (uint32_t i = 0; i < HASH_SIZE; i++) {
        struct chunk *c;
        while ((c = e->hash[i])) {
            e->hash[i] = c->h_next;
            struct rec *r;
            while ((r = TAILQ_FIRST(&c->recs))) {
                TAILQ_REMOVE(&c->recs, r, c_link);
                blkio_buf_unref_locked(e, r->data);
                free(r);
            }
            blkio_buf_unref_locked(e, c->ram);
            free(c);
        }
    }
    for (uint32_t i = 0; i < TRIM_BUCKETS; i++) {
        struct rec *t;
        while ((t = TAILQ_FIRST(&e->trims[i]))) {
            TAILQ_REMOVE(&e->trims[i], t, c_link);
            free(t);
        }
    }
    while (e->free_bufs) {
        struct buf *b = e->free_bufs;
        e->free_bufs = b->next;
        free(b);
    }
    free(e->boot_list);
    free(e->boot_path);
    free(e->rec_list);
    free(e->rec_seen);
    pthread_cond_destroy(&e->idle);
    pthread_mutex_destroy(&e->lock);
    free(e);
    return status;
}
