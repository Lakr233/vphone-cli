#define _DARWIN_C_SOURCE
#include "vphone_hv_blkio_core.h"

#include <errno.h>
#include <stdlib.h>
#include <string.h>

#define READ_OP_MAX          (256U * 1024U)
#define WRITE_OP_MAX         (512U * 1024U)
/* qemu-nbd works on 16 requests per connection; leave enough of them to guest reads. */
#define WRITE_OPS_PER_CONN   6U
#define WRITE_BYTES_PER_CONN (2U * 1024U * 1024U)
#define TRIM_OPS_PER_CONN    2U
#define AHEAD_OPS_PER_CONN   4U
#define BOOT_OPS_PER_CONN    4U
#define SCAN_LIMIT           512U

/* ---- Writes ---- */

static uint64_t write_cost(const vphone_blkio_req_t *req) {
    uint64_t n = req->op == VPHONE_BLKIO_TRIM ? 1ULL
               : ((req->offset + req->length - 1ULL) >> BLKIO_CHUNK_SHIFT) - (req->offset >> BLKIO_CHUNK_SHIFT) + 1ULL;
    return n * RECORD_OVERHEAD + (req->op == VPHONE_BLKIO_WRITE ? req->length : 0ULL);
}

/* Builds the records of a write, with its data copied out of the caller's memory. */
static int write_build(vphone_blkio_req_t *req, struct rec_list *out) {
    uint64_t pos = req->offset, end = req->offset + req->length;
    while (pos < end) {
        uint64_t n = end - pos, room = BLKIO_CHUNK_SIZE - (pos & (BLKIO_CHUNK_SIZE - 1U));
        if (req->op != VPHONE_BLKIO_TRIM && n > room) n = room;
        struct rec *r = blkio_xcalloc(sizeof(*r));
        *r = (struct rec){ .seq = req->seq, .epoch = req->epoch, .off = pos, .len = n, .op = req->op,
                           .fua = (req->flags & VPHONE_BLKIO_F_FUA) != 0U };
        TAILQ_INSERT_TAIL(out, r, c_link);
        if (req->op == VPHONE_BLKIO_WRITE) {
            r->data = blkio_buf_new((uint32_t)n);
            if (!r->data) return ENOMEM;
            if (!blkio_req_copy(req, pos - req->offset, r->data->data, (size_t)n, false)) return ECANCELED;
        }
        pos += n;
    }
    return 0;
}

static void trim_publish_locked(vphone_blkio_t *e, struct rec *r) {
    TAILQ_INSERT_TAIL(&e->tqueue, r, q_link);
    TAILQ_INSERT_TAIL(trim_bucket(e, r->off), r, c_link);
    if (!e->caching) return;
    /* What a trimmed range reads as is up to the server. Forget our copies so that every later
     * read agrees with it, including those of chunks the range only touches. */
    uint64_t a = r->off >> BLKIO_CHUNK_SHIFT, b = (r->off + r->len - 1ULL) >> BLKIO_CHUNK_SHIFT;
    for (; a <= b; a++) {
        struct chunk *c = *blkio_chunk_slot(e, a);
        if (!c) {
            if (e->cache) blkio_cache_drop(e->cache, a);
            continue;
        }
        struct load *l;
        TAILQ_FOREACH(l, &c->loads, c_link) l->no_insert = true;
        blkio_file_drop_locked(e, c);
        blkio_ram_drop(e, c);
        (void)blkio_chunk_release(e, c);
    }
}

static void write_publish_locked(vphone_blkio_t *e, vphone_blkio_req_t *req, struct rec_list *recs, bool wait_ack) {
    struct rec *r;
    while ((r = TAILQ_FIRST(recs))) {
        TAILQ_REMOVE(recs, r, c_link);
        e->nrecs++;
        if (wait_ack) {
            r->req = req;
            req->pending++;
        }
        r->state = REC_QUEUED;
        if (r->op == VPHONE_BLKIO_TRIM) {
            trim_publish_locked(e, r);
            continue;
        }
        TAILQ_INSERT_TAIL(&e->wqueue, r, q_link);
        TAILQ_INSERT_TAIL(&e->unacked, r, s_link);
        struct chunk *c = blkio_chunk_get(e, r->off >> BLKIO_CHUNK_SHIFT);
        r->c = c;
        TAILQ_INSERT_TAIL(&c->recs, r, c_link);
        if (c->ram) {
            uint32_t clen = chunk_len(e, c->idx);
            if (atomic_load_explicit(&c->ram->refs, memory_order_acquire) != 1U) {
                /* Somebody is reading this copy; give the chunk a new one. */
                struct buf *b = blkio_buf_chunk_locked(e);
                memcpy(b->data, c->ram->data, clen);
                blkio_buf_unref_locked(e, c->ram);
                c->ram = b;
            }
            blkio_rec_overlay(r, c->ram, 0U, clen);
        }
        blkio_file_apply_locked(e, c);
    }
}

/* Moves waiting writes into the buffer, in order, as long as there is room. */
void blkio_admit_run(vphone_blkio_t *e) {
    pthread_mutex_lock(&e->lock);
    if (e->admit_busy) {
        pthread_mutex_unlock(&e->lock);
        return;
    }
    e->admit_busy = true;
    vphone_blkio_req_t *req;
    while (!e->failed && (req = TAILQ_FIRST(&e->admit))) {
        uint64_t cost = write_cost(req);
        if (e->wb_bytes > 0ULL && e->wb_bytes + cost > e->wb_limit) {
            e->st.write_stalls++;
            break;
        }
        e->wb_bytes += cost;
        if (e->wb_bytes > e->st.peak_buffered_bytes) e->st.peak_buffered_bytes = e->wb_bytes;
        e->admitting = req;
        pthread_mutex_unlock(&e->lock);

        struct rec_list recs = TAILQ_HEAD_INITIALIZER(recs);
        int err = write_build(req, &recs);
        bool wait_ack = !e->write_behind || (req->flags & VPHONE_BLKIO_F_FUA);

        pthread_mutex_lock(&e->lock);
        TAILQ_REMOVE(&e->admit, req, link);
        e->admitting = NULL;
        req->pending = 1U;
        if (!err && e->failed) err = e->failed;
        if (!err) {
            write_publish_locked(e, req, &recs, wait_ack);
        } else {
            struct rec *r;
            while ((r = TAILQ_FIRST(&recs))) {
                TAILQ_REMOVE(&recs, r, c_link);
                blkio_buf_unref_locked(e, r->data);
                free(r);
            }
            e->wb_bytes -= cost;
        }
        bool last = blkio_req_part_done_locked(req, err);
        pthread_mutex_unlock(&e->lock);
        if (last) blkio_req_finish(e, req);
        pthread_mutex_lock(&e->lock);
    }
    e->admit_busy = false;
    pthread_mutex_unlock(&e->lock);
}

/* ---- Flushes and barriers ---- */

/* Of writes only: nobody is promised that a trim has been carried out. */
static uint64_t min_unacked_seq_locked(const vphone_blkio_t *e) {
    const struct rec *r = TAILQ_FIRST(&e->unacked);
    const vphone_blkio_req_t *q = TAILQ_FIRST(&e->admit); /* Includes the one being copied */
    while (q && q->op == VPHONE_BLKIO_TRIM) q = TAILQ_NEXT(q, link);
    uint64_t a = r ? r->seq : UINT64_MAX, b = q ? q->seq : UINT64_MAX;
    return a < b ? a : b;
}

/* Ends every flush and barrier whose writes are all durable now. */
static void flushes_complete_locked(vphone_blkio_t *e, uint64_t cover, struct piece_list *done) {
    struct flush_entry *f;
    while ((f = TAILQ_FIRST(&e->flushes)) && f->seq <= cover) {
        TAILQ_REMOVE(&e->flushes, f, link);
        if (f->req) {
            struct piece *p = blkio_xcalloc(sizeof(*p));
            p->req = f->req;
            STAILQ_INSERT_TAIL(done, p, link);
        } else {
            e->open_epoch = f->epoch;
        }
        free(f);
    }
}

static void finish_reqs(vphone_blkio_t *e, struct piece_list *list, int error) {
    struct piece *p;
    while ((p = STAILQ_FIRST(list))) {
        STAILQ_REMOVE_HEAD(list, link);
        blkio_req_part_done(e, p->req, error);
        free(p);
    }
}

/* ---- Failure ---- */

/* Requests of records on their way end with the operation that carries them. */
static void rec_give_up_locked(struct rec *r, struct piece_list *reqs) {
    if (!r->req || r->state != REC_QUEUED) return;
    struct piece *p = blkio_xcalloc(sizeof(*p));
    p->req = r->req;
    r->req = NULL;
    STAILQ_INSERT_TAIL(reqs, p, link);
}

/* From here on nothing reaches the server and every request fails. */
void blkio_engine_fail(vphone_blkio_t *e, int error) {
    struct piece_list reqs = STAILQ_HEAD_INITIALIZER(reqs), waiters = STAILQ_HEAD_INITIALIZER(waiters);
    pthread_mutex_lock(&e->lock);
    if (e->failed) {
        pthread_mutex_unlock(&e->lock);
        return;
    }
    e->failed = error ? error : EIO;
    e->st.failed = e->failed;
    uint64_t lost = 0;
    struct rec_list *lists[] = { &e->unacked, &e->acked, &e->flushing };
    for (uint32_t i = 0; i < 3U; i++) {
        struct rec *r;
        TAILQ_FOREACH(r, lists[i], s_link) {
            if (!r->req) lost += r->len;
            rec_give_up_locked(r, &reqs);
        }
    }
    struct rec *t;
    TAILQ_FOREACH(t, &e->tqueue, q_link) rec_give_up_locked(t, &reqs);
    e->st.lost_bytes = lost;
    vphone_blkio_req_t *q = TAILQ_FIRST(&e->admit), *next;
    for (; q; q = next) {
        next = TAILQ_NEXT(q, link);
        if (q == e->admitting) continue; /* admit_run fails it */
        TAILQ_REMOVE(&e->admit, q, link);
        q->pending = 1U;
        struct piece *p = blkio_xcalloc(sizeof(*p));
        p->req = q;
        STAILQ_INSERT_TAIL(&reqs, p, link);
    }
    struct flush_entry *f;
    while ((f = TAILQ_FIRST(&e->flushes))) {
        TAILQ_REMOVE(&e->flushes, f, link);
        if (f->req) {
            struct piece *p = blkio_xcalloc(sizeof(*p));
            p->req = f->req;
            STAILQ_INSERT_TAIL(&reqs, p, link);
        }
        free(f);
    }
    for (uint32_t i = 0; i < PRIO_COUNT; i++) {
        struct load *l;
        while ((l = TAILQ_FIRST(&e->rqueue[i]))) {
            TAILQ_REMOVE(&e->rqueue[i], l, q_link);
            TAILQ_REMOVE(&l->c->loads, l, c_link);
            STAILQ_CONCAT(&waiters, &l->waiters);
            blkio_chunk_put(e, l->c);
            blkio_load_free_locked(e, l);
        }
    }
    e->boot_pos = e->boot_count;
    pthread_cond_broadcast(&e->idle);
    pthread_mutex_unlock(&e->lock);
    BLKIO_LOG("disk failed: %s; %llu KiB of acknowledged writes may be missing on the server\n", strerror(error),
              (unsigned long long)((lost + 1023ULL) >> 10));
    finish_reqs(e, &reqs, error);
    blkio_pieces_deliver(e, &waiters, NULL, 0U, error);
}

/* ---- Sending ---- */

static blkio_op_t *op_new(uint8_t kind, uint64_t off) {
    blkio_op_t *op = blkio_xcalloc(sizeof(*op));
    op->kind = kind;
    op->offset = off;
    return op;
}

static void op_add(blkio_op_t *op, void *part, void *data, uint32_t len) {
    if (data) op->iov[op->iovcnt++] = (struct iovec){ data, len };
    if (part) op->parts[op->nparts++] = part;
    op->length += len;
}

static uint32_t op_limit(const vphone_blkio_t *e, uint32_t want) { return min32(want, e->be->max_io); }

static blkio_op_t *read_op_locked(vphone_blkio_t *e, uint8_t prio) {
    struct load *l = TAILQ_FIRST(&e->rqueue[prio]);
    blkio_op_t *op = op_new(VPHONE_BLKIO_READ, (l->c->idx << BLKIO_CHUNK_SHIFT) + l->lo);
    op->prio = prio;
    uint64_t tick = ++e->tick;
    while (l) {
        struct load *next = TAILQ_NEXT(l, q_link);
        TAILQ_REMOVE(&e->rqueue[prio], l, q_link);
        l->state = LOAD_RUNNING;
        l->tick = tick;
        if (!l->buf) l->buf = blkio_buf_chunk_locked(e);
        op_add(op, l, l->buf->data, l->hi - l->lo);
        if (!next || (next->c->idx << BLKIO_CHUNK_SHIFT) + next->lo != op->offset + op->length ||
            op->length + (next->hi - next->lo) > op_limit(e, READ_OP_MAX) || op->nparts == BLKIO_OP_PARTS) {
            break;
        }
        l = next;
    }
    e->rd_ops[prio]++;
    e->st.backend_reads++;
    e->st.backend_read_bytes += op->length;
    return op;
}

/* Nothing older that overlaps may still be on its way to, or waiting for, the server. These two
 * look for such writes and for such trims. */
static bool behind_write_locked(vphone_blkio_t *e, const struct rec *r) {
    const struct rec *o;
    if (r->op == VPHONE_BLKIO_TRIM) {
        TAILQ_FOREACH(o, &e->unacked, s_link) {
            if (o->seq >= r->seq) break;
            if (ranges_overlap(o->off, o->len, r->off, r->len)) return true;
        }
        return false;
    }
    TAILQ_FOREACH(o, &r->c->recs, c_link) {
        if (o == r) break;
        if (o->state == REC_DURABLE || !ranges_overlap(o->off, o->len, r->off, r->len)) continue;
        if (o->state <= REC_INFLIGHT) return true;
        if (r->fua) {
            /* A FUA write is durable at once and never sent again. If an older write below it were,
             * after a reconnect, the old data would win. So flush the older one first. */
            if (o->state == REC_ACKED) e->flush_wanted = true;
            return true;
        }
    }
    return false;
}

/* The trim a write has to wait for, if any. Remembered, so that waiting costs no further search. */
static struct rec *behind_trim_locked(vphone_blkio_t *e, struct rec *r) {
    if (!r->behind) {
        r->behind = blkio_trim_find_locked(e, r->off, r->len, r->seq);
        if (r->behind) r->behind->holds++;
    }
    return r->behind;
}

static bool trim_sendable_locked(vphone_blkio_t *e, const struct rec *r) {
    return !behind_write_locked(e, r) && !blkio_trim_find_locked(e, r->off, r->len, r->seq);
}

static blkio_op_t *write_op_locked(vphone_blkio_t *e, struct rec *r, struct rec **next_out) {
    blkio_op_t *op = op_new(r->op, r->off);
    op->fua = r->fua && e->be->can_fua;
    uint32_t limit = op_limit(e, WRITE_OP_MAX);
    for (;;) {
        struct rec *next = TAILQ_NEXT(r, q_link);
        TAILQ_REMOVE(&e->wqueue, r, q_link);
        r->state = REC_INFLIGHT;
        op_add(op, r, r->data ? r->data->data : NULL, (uint32_t)r->len);
        *next_out = next;
        if (!next || next->op != r->op || next->epoch != r->epoch || next->fua != r->fua ||
            next->off != op->offset + op->length || op->length + next->len > limit || op->nparts == BLKIO_OP_PARTS ||
            behind_write_locked(e, next) || behind_trim_locked(e, next)) {
            break;
        }
        r = next;
    }
    if (op->kind == VPHONE_BLKIO_WRITE_ZEROES && !e->be->can_zero) {
        static uint8_t zeros[BLKIO_CHUNK_SIZE];
        op->kind = VPHONE_BLKIO_WRITE;
        for (uint32_t left = op->length; left > 0U;) {
            uint32_t k = min32(left, BLKIO_CHUNK_SIZE);
            op->iov[op->iovcnt++] = (struct iovec){ zeros, k };
            left -= k;
        }
    }
    e->wr_ops++;
    e->wr_bytes += op->iovcnt ? op->length : 0U;
    e->st.backend_writes++;
    e->st.backend_write_bytes += op->length;
    return op;
}

static blkio_op_t *trim_op_locked(vphone_blkio_t *e, struct rec *r) {
    blkio_op_t *op = op_new(VPHONE_BLKIO_TRIM, r->off);
    op->fua = r->fua && e->be->can_fua;
    TAILQ_REMOVE(&e->tqueue, r, q_link);
    r->state = REC_INFLIGHT;
    op_add(op, r, NULL, (uint32_t)r->len);
    e->trim_ops++;
    e->st.backend_trims++;
    return op;
}

static void flush_op_locked(vphone_blkio_t *e, bool admit_stuck, blkio_op_list_t *ops) {
    if (e->flush_running) return;
    uint64_t min = min_unacked_seq_locked(e);
    struct flush_entry *f = TAILQ_FIRST(&e->flushes);
    /* Records are only let go once flushed, so a filling buffer needs flushes of its own. */
    bool internal = !TAILQ_EMPTY(&e->acked) && (admit_stuck || e->flush_wanted || e->acked_bytes > e->wb_limit / 2ULL);
    /* A refused flush is repeated once the writes it covered were answered again. */
    if (e->flush_refused && min > e->flush_refused_cover) internal = true;
    if (!(f && f->seq < min) && !internal) return;
    e->flush_running = true;
    e->flush_needed = e->flush_wanted = false;
    /* Never past what was submitted by now: later flushes need a round trip of their own. */
    e->flush_cover = min <= e->seq ? min - 1ULL : e->seq;
    struct rec *r;
    TAILQ_FOREACH(r, &e->acked, s_link) r->state = REC_FLUSHING;
    TAILQ_CONCAT(&e->flushing, &e->acked, s_link);
    e->acked_bytes = 0ULL;
    e->st.backend_flushes++;
    blkio_op_t *op = op_new(VPHONE_BLKIO_FLUSH, 0ULL);
    TAILQ_INSERT_TAIL(ops, op, link);
}

/* Hands the backend everything that may be sent now. */
void blkio_pump(vphone_blkio_t *e) {
    blkio_op_list_t ops = TAILQ_HEAD_INITIALIZER(ops);
    struct piece_list flushed = STAILQ_HEAD_INITIALIZER(flushed);
    bool admit;
    blkio_op_t *op;
again:
    admit = false;
    pthread_mutex_lock(&e->lock);
    if (e->failed) {
        pthread_mutex_unlock(&e->lock);
        return;
    }
    if (!e->admit_busy && !TAILQ_EMPTY(&e->admit)) {
        uint64_t cost = write_cost(TAILQ_FIRST(&e->admit));
        admit = e->wb_bytes == 0ULL || e->wb_bytes + cost <= e->wb_limit;
    }
    uint64_t gen = e->gen;
    /* Flushes that need no round trip: everything before them is durable already. */
    if (!e->flush_running && !e->flush_needed && TAILQ_EMPTY(&e->acked)) {
        flushes_complete_locked(e, min_unacked_seq_locked(e) - 1ULL, &flushed);
    }
    if (gen) {
        while (!TAILQ_EMPTY(&e->rqueue[PRIO_DEMAND])) {
            op = read_op_locked(e, PRIO_DEMAND);
            TAILQ_INSERT_TAIL(&ops, op, link);
        }
        bool admit_stuck = !e->admit_busy && !TAILQ_EMPTY(&e->admit) && !admit;
        flush_op_locked(e, admit_stuck, &ops);
        /* Trims can wait as long as nobody waits for them, or for the room they take up. */
        bool hurry = admit_stuck || e->closing || !e->write_behind;
        uint32_t trim_max = (hurry ? WRITE_OPS_PER_CONN : TRIM_OPS_PER_CONN) * e->nconn;
        struct rec *r = TAILQ_FIRST(&e->wqueue), *next, *trim;
        for (uint32_t scanned = 0; r && scanned < SCAN_LIMIT; r = next, scanned++) {
            next = TAILQ_NEXT(r, q_link);
            if (r->epoch > e->open_epoch) break;
            if (e->wr_ops >= WRITE_OPS_PER_CONN * e->nconn ||
                (e->wr_ops && e->wr_bytes >= (uint64_t)WRITE_BYTES_PER_CONN * e->nconn)) {
                break;
            }
            if (behind_write_locked(e, r)) continue;
            if (!(trim = behind_trim_locked(e, r))) {
                op = write_op_locked(e, r, &next);
            } else if (trim->state == REC_QUEUED && e->trim_ops < trim_max && trim_sendable_locked(e, trim)) {
                op = trim_op_locked(e, trim); /* Ahead of the other trims: this write needs it done */
            } else {
                continue;
            }
            TAILQ_INSERT_TAIL(&ops, op, link);
        }
        while ((r = TAILQ_FIRST(&e->tqueue)) && r->epoch <= e->open_epoch && e->trim_ops < trim_max &&
               trim_sendable_locked(e, r)) {
            op = trim_op_locked(e, r);
            TAILQ_INSERT_TAIL(&ops, op, link);
        }
        if (e->flush_wanted) flush_op_locked(e, false, &ops);
        while (!TAILQ_EMPTY(&e->rqueue[PRIO_AHEAD]) && e->rd_ops[PRIO_AHEAD] < AHEAD_OPS_PER_CONN * e->nconn) {
            op = read_op_locked(e, PRIO_AHEAD);
            TAILQ_INSERT_TAIL(&ops, op, link);
        }
        /* The boot set yields to the guest: one request at a time while the guest itself waits. */
        uint32_t boot_max = e->rd_ops[PRIO_DEMAND] ? 1U : BOOT_OPS_PER_CONN * e->nconn;
        while (!e->closing && e->rd_ops[PRIO_BOOT] < boot_max) {
            for (uint32_t k = 0; TAILQ_EMPTY(&e->rqueue[PRIO_BOOT]) && k < 256U && e->boot_pos < e->boot_count; k++) {
                /* The longest ascending run, so that it becomes one large request. */
                uint32_t first = e->boot_list[e->boot_pos];
                for (uint32_t i = 0; i < READ_OP_MAX / BLKIO_CHUNK_SIZE && e->boot_pos < e->boot_count &&
                                     e->boot_list[e->boot_pos] == first + i; i++) {
                    if (blkio_prefetch_locked(e, e->boot_list[e->boot_pos++], PRIO_BOOT)) e->st.boot_prefetch_chunks++;
                }
            }
            if (TAILQ_EMPTY(&e->rqueue[PRIO_BOOT])) break;
            op = read_op_locked(e, PRIO_BOOT);
            TAILQ_INSERT_TAIL(&ops, op, link);
        }
    }
    TAILQ_FOREACH(op, &ops, link) {
        op->gen = gen;
        e->nops++;
    }
    pthread_mutex_unlock(&e->lock);

    bool submitted = !TAILQ_EMPTY(&ops);
    while ((op = TAILQ_FIRST(&ops))) {
        TAILQ_REMOVE(&ops, op, link);
        e->be->submit(e->be, op);
    }
    if (submitted && e->be->kick) e->be->kick(e->be);
    finish_reqs(e, &flushed, 0);
    if (admit) {
        blkio_admit_run(e);
        goto again;
    }
}

/* ---- Completions ---- */

static void requeue_sorted(struct rec_list *q, struct rec *r) {
    struct rec *o;
    TAILQ_FOREACH_REVERSE(o, q, rec_list, q_link) {
        if (o->seq < r->seq || (o->seq == r->seq && o->off < r->off)) {
            TAILQ_INSERT_AFTER(q, o, r, q_link);
            return;
        }
    }
    TAILQ_INSERT_HEAD(q, r, q_link);
}

static void write_finish(vphone_blkio_t *e, blkio_op_t *op, int error) {
    struct piece_list done = STAILQ_HEAD_INITIALIZER(done);
    int fatal = 0;
    pthread_mutex_lock(&e->lock);
    /* An answer counts only while its session lasts: the next server may not have the data. */
    if (!error && op->gen != e->gen) error = BLKIO_RETRY;
    bool trim = op->kind == VPHONE_BLKIO_TRIM;
    if (trim && error && error != BLKIO_RETRY) {
        BLKIO_LOG("trim refused: %s\n", strerror(error)); /* Space stays allocated; no data at stake */
        error = 0;
    }
    if (error == BLKIO_RETRY && e->failed) error = e->failed;
    if (trim) {
        e->trim_ops--;
    } else {
        e->wr_ops--;
        e->wr_bytes -= op->iovcnt ? op->length : 0U;
    }
    struct rec_list *queue = trim ? &e->tqueue : &e->wqueue;
    for (uint32_t i = 0; i < op->nparts; i++) {
        struct rec *r = op->parts[i];
        if (error == BLKIO_RETRY) {
            r->state = REC_QUEUED;
            requeue_sorted(queue, r);
            e->st.replayed_writes++;
            if (op->refused) blkio_refused_set_locked(e, &r->refused);
            continue;
        }
        if (error && !r->req) {
            /* The guest believes this is written. Keep the record; engine_fail counts it. */
            fatal = error;
            r->state = REC_QUEUED;
            requeue_sorted(queue, r);
            continue;
        }
        if (!trim) TAILQ_REMOVE(&e->unacked, r, s_link);
        bool wait_flush = r->req && r->fua && !e->be->can_fua && !trim && !error;
        if (r->req && !wait_flush) {
            struct piece *p = blkio_xcalloc(sizeof(*p));
            p->req = r->req;
            r->req = NULL;
            STAILQ_INSERT_TAIL(&done, p, link);
        }
        if (trim) {
            /* Reads that overlapped the trim on the server may have seen either state. */
            uint64_t a = r->off >> BLKIO_CHUNK_SHIFT, b = (r->off + r->len - 1ULL) >> BLKIO_CHUNK_SHIFT;
            for (; e->caching && a <= b; a++) {
                struct chunk *c = *blkio_chunk_slot(e, a);
                struct load *l;
                if (c) TAILQ_FOREACH(l, &c->loads, c_link) l->no_insert = true;
            }
            for (struct rec *w = TAILQ_FIRST(&e->wqueue); w && r->holds; w = TAILQ_NEXT(w, q_link)) {
                if (w->behind != r) continue;
                w->behind = NULL;
                r->holds--;
            }
            TAILQ_REMOVE(trim_bucket(e, r->off), r, c_link);
            blkio_rec_free(e, r);
            continue;
        }
        struct chunk *c = r->c;
        if (error) {
            /* Refused before the guest was told anything: the chunk's content is unknown now. */
            struct load *l;
            TAILQ_FOREACH(l, &c->loads, c_link) l->no_insert = true;
            blkio_file_drop_locked(e, c);
            blkio_ram_drop(e, c);
            TAILQ_REMOVE(&c->recs, r, c_link);
            blkio_rec_free(e, r);
            (void)blkio_chunk_release(e, c);
            continue;
        }
        blkio_refused_clear_locked(e, &r->refused);
        if (op->fua) {
            r->state = REC_DURABLE;
            (void)blkio_chunk_release(e, c);
        } else {
            r->state = REC_ACKED;
            e->acked_bytes += r->len + RECORD_OVERHEAD;
            TAILQ_INSERT_TAIL(&e->acked, r, s_link);
            if (wait_flush) {
                /* No FUA on this server: a flush behind the write does the same. */
                struct flush_entry *f = blkio_xcalloc(sizeof(*f)), *o;
                f->seq = r->seq;
                f->req = r->req;
                r->req = NULL;
                TAILQ_FOREACH_REVERSE(o, &e->flushes, flush_list, link) {
                    if (o->seq <= f->seq) break;
                }
                if (o) TAILQ_INSERT_AFTER(&e->flushes, o, f, link);
                else TAILQ_INSERT_HEAD(&e->flushes, f, link);
            }
        }
    }
    pthread_mutex_unlock(&e->lock);
    if (fatal) blkio_engine_fail(e, fatal);
    finish_reqs(e, &done, error);
}

static void flush_finish(vphone_blkio_t *e, blkio_op_t *op, int error) {
    struct piece_list done = STAILQ_HEAD_INITIALIZER(done);
    pthread_mutex_lock(&e->lock);
    if (!error && op->gen != e->gen) error = BLKIO_RETRY;
    e->flush_running = false;
    if (error) {
        e->flush_needed = true;
        if (error == BLKIO_RETRY && op->refused) {
            blkio_refused_set_locked(e, &e->flush_refused);
            if (e->flush_cover > e->flush_refused_cover) e->flush_refused_cover = e->flush_cover;
        }
        pthread_mutex_unlock(&e->lock);
        /* After a failed flush nobody knows which answered writes survived. */
        if (error != BLKIO_RETRY) blkio_engine_fail(e, error);
        return;
    }
    struct rec *r;
    while ((r = TAILQ_FIRST(&e->flushing))) {
        TAILQ_REMOVE(&e->flushing, r, s_link);
        r->state = REC_DURABLE;
        (void)blkio_chunk_release(e, r->c);
    }
    flushes_complete_locked(e, e->flush_cover, &done);
    if (e->flush_cover >= e->flush_refused_cover) blkio_refused_clear_locked(e, &e->flush_refused);
    pthread_mutex_unlock(&e->lock);
    finish_reqs(e, &done, 0);
}

void blkio_op_finish(vphone_blkio_t *e, blkio_op_t *op, int error) {
    switch (op->kind) {
    case VPHONE_BLKIO_READ:
        pthread_mutex_lock(&e->lock);
        e->rd_ops[op->prio]--;
        for (uint32_t i = 0; op->refused && i < op->nparts; i++) {
            blkio_refused_set_locked(e, &((struct load *)op->parts[i])->refused);
        }
        pthread_mutex_unlock(&e->lock);
        /* Backwards, so that loads put back at the head of their queue keep their order. */
        for (uint32_t i = op->nparts; i-- > 0U;) blkio_load_complete(e, op->parts[i], error);
        break;
    case VPHONE_BLKIO_FLUSH:
        flush_finish(e, op, error);
        break;
    default:
        write_finish(e, op, error);
        break;
    }
    free(op);
    blkio_pump(e);
    pthread_mutex_lock(&e->lock);
    if (--e->nops == 0U) pthread_cond_broadcast(&e->idle);
    pthread_mutex_unlock(&e->lock);
}

