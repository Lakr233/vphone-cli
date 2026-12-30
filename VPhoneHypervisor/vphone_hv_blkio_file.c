#define _DARWIN_C_SOURCE
#include "vphone_hv_blkio_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* ---- Shared helpers ---- */

void blkio_thread_setup(const char *name) {
    pthread_setname_np(name);
    /* Every thread here sits between a guest request and its completion. */
    (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
}

void blkio_precise_sleep(uint64_t due) {
    static __thread mach_timebase_info_data_t tb;
    if (tb.denom == 0U) {
        mach_timebase_info(&tb);
        /* An ordinary thread's timers may be late by more than the latency being injected. */
        uint32_t us = (uint32_t)(1000ULL * tb.denom / tb.numer);
        thread_time_constraint_policy_data_t rt = { .computation = 50U * us, .constraint = 100U * us, .preemptible = 1 };
        (void)thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY,
                                (thread_policy_t)&rt, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    }
    mach_wait_until(due * tb.denom / tb.numer);
}

void *blkio_xcalloc(size_t size) {
    void *p = calloc(1, size);
    if (!p) {
        BLKIO_LOG("out of memory\n");
        abort();
    }
    return p;
}

int blkio_full_pread(int fd, void *buf, size_t len, uint64_t off) {
    for (size_t done = 0; done < len;) {
        ssize_t n = pread(fd, (uint8_t *)buf + done, len - done, (off_t)(off + done));
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) return errno;
        if (n == 0) {
            memset((uint8_t *)buf + done, 0, len - done);
            break;
        }
        done += (size_t)n;
    }
    return 0;
}

int blkio_full_pwrite(int fd, const void *buf, size_t len, uint64_t off) {
    for (size_t done = 0; done < len;) {
        ssize_t n = pwrite(fd, (const uint8_t *)buf + done, len - done, (off_t)(off + done));
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return n < 0 ? errno : EIO;
        done += (size_t)n;
    }
    return 0;
}

/* ---- Worker pool ---- */

struct pool_job {
    STAILQ_ENTRY(pool_job) link;
    void (*fn)(void *arg);
    void *arg;
};

struct blkio_pool {
    pthread_mutex_t lock;
    pthread_cond_t  cond;
    STAILQ_HEAD(, pool_job) jobs;
    bool            stop;
    uint32_t        nthreads;
    pthread_t       threads[16];
};

static void *pool_main(void *arg) {
    blkio_pool_t *p = arg;
    blkio_thread_setup("vphone-blkio-pool");
    pthread_mutex_lock(&p->lock);
    for (;;) {
        struct pool_job *j = STAILQ_FIRST(&p->jobs);
        if (!j) {
            if (p->stop) break;
            pthread_cond_wait(&p->cond, &p->lock);
            continue;
        }
        STAILQ_REMOVE_HEAD(&p->jobs, link);
        pthread_mutex_unlock(&p->lock);
        j->fn(j->arg);
        free(j);
        pthread_mutex_lock(&p->lock);
    }
    pthread_mutex_unlock(&p->lock);
    return NULL;
}

blkio_pool_t *blkio_pool_create(uint32_t threads) {
    blkio_pool_t *p = blkio_xcalloc(sizeof(*p));
    pthread_mutex_init(&p->lock, NULL);
    pthread_cond_init(&p->cond, NULL);
    STAILQ_INIT(&p->jobs);
    if (threads > 16U) threads = 16U;
    for (; p->nthreads < threads; p->nthreads++) {
        if (pthread_create(&p->threads[p->nthreads], NULL, pool_main, p) != 0) break;
    }
    if (p->nthreads == 0U) {
        blkio_pool_destroy(p);
        return NULL;
    }
    return p;
}

void blkio_pool_post(blkio_pool_t *p, void (*fn)(void *arg), void *arg) {
    struct pool_job *j = blkio_xcalloc(sizeof(*j));
    j->fn = fn;
    j->arg = arg;
    pthread_mutex_lock(&p->lock);
    STAILQ_INSERT_TAIL(&p->jobs, j, link);
    pthread_cond_signal(&p->cond);
    pthread_mutex_unlock(&p->lock);
}

void blkio_pool_destroy(blkio_pool_t *p) {
    if (!p) return;
    pthread_mutex_lock(&p->lock);
    p->stop = true;
    pthread_cond_broadcast(&p->cond);
    pthread_mutex_unlock(&p->lock);
    for (uint32_t i = 0; i < p->nthreads; i++) pthread_join(p->threads[i], NULL);
    pthread_cond_destroy(&p->cond);
    pthread_mutex_destroy(&p->lock);
    free(p);
}

/* ---- Local file backend (file://) ----
 * A baseline for the engine itself: the same scheduling without a network. */

struct file_backend {
    blkio_backend_t base;
    blkio_events_t  ev;
    blkio_pool_t   *pool;
    int             fd;
    vphone_blkio_host_t host;
};

struct file_job {
    struct file_backend *f;
    blkio_op_t          *op;
};

static int file_io_vec(int fd, const blkio_op_t *op, bool do_write) {
    uint64_t off = op->offset;
    for (uint32_t i = 0; i < op->iovcnt; i++) {
        int e = do_write ? blkio_full_pwrite(fd, op->iov[i].iov_base, op->iov[i].iov_len, off)
                         : blkio_full_pread(fd, op->iov[i].iov_base, op->iov[i].iov_len, off);
        if (e) return e;
        off += op->iov[i].iov_len;
    }
    return 0;
}

/* Keep scheduling, write visibility, FUA and the flush barrier in the same
 * engine as file and NBD. A single chunk can use the engine's private buffer.
 * Coalesce longer operations to avoid a storage transaction per chunk. */
static int host_call(const vphone_blkio_host_t *h, uint8_t op, uint64_t off, void *buf, uint32_t len) {
    int err = h->transfer(h->ctx, op, off, buf, len);
    return err < 0 ? EIO : err; /* -1 is BLKIO_RETRY inside the engine */
}

static int host_run(const vphone_blkio_host_t *h, const blkio_op_t *op) {
    if (op->offset > h->size || op->length > h->size - op->offset) return EINVAL;
    bool read = op->kind == VPHONE_BLKIO_READ;
    void *data = NULL;
    bool gather = false;
    if (read || op->kind == VPHONE_BLKIO_WRITE) {
        uint64_t total = 0;
        for (uint32_t i = 0; i < op->iovcnt; i++) total += op->iov[i].iov_len;
        if (!total || total != op->length) return EINVAL;
        gather = op->iovcnt > 1U;
        data = gather ? malloc(op->length) : op->iov[0].iov_base;
        if (!data) return ENOMEM;
        if (gather && !read) {
            uint8_t *p = data;
            for (uint32_t i = 0; i < op->iovcnt; i++) {
                memcpy(p, op->iov[i].iov_base, op->iov[i].iov_len);
                p += op->iov[i].iov_len;
            }
        }
    }
    int err = host_call(h, op->kind, op->offset, data, op->length);
    if (gather) {
        if (read && !err) {
            uint8_t *p = data;
            for (uint32_t i = 0; i < op->iovcnt; i++) {
                memcpy(op->iov[i].iov_base, p, op->iov[i].iov_len);
                p += op->iov[i].iov_len;
            }
        }
        free(data);
    }
    if (!err && op->fua && !read && op->kind != VPHONE_BLKIO_FLUSH)
        err = host_call(h, VPHONE_BLKIO_FLUSH, 0, NULL, 0);
    return err;
}

static void file_run(void *arg) {
    struct file_job j = *(struct file_job *)arg;
    free(arg);
    int fd = j.f->fd, err = 0;
    if (j.f->host.transfer) {
        err = host_run(&j.f->host, j.op);
        j.f->ev.op_done(j.f->ev.ctx, j.op, err);
        return;
    }
    switch (j.op->kind) {
    case VPHONE_BLKIO_READ:
        err = file_io_vec(fd, j.op, false);
        break;
    case VPHONE_BLKIO_WRITE:
        err = file_io_vec(fd, j.op, true);
        if (!err && j.op->fua && fsync(fd) != 0) err = errno;
        break;
    case VPHONE_BLKIO_FLUSH:
        if (fsync(fd) != 0) err = errno;
        break;
    case VPHONE_BLKIO_TRIM:
    case VPHONE_BLKIO_WRITE_ZEROES: {
        struct fpunchhole ph = { .fp_offset = (off_t)j.op->offset, .fp_length = (off_t)j.op->length };
        if (fcntl(fd, F_PUNCHHOLE, &ph) != 0) err = errno;
        if (err && j.op->kind == VPHONE_BLKIO_WRITE_ZEROES) {
            static const uint8_t zeros[BLKIO_CHUNK_SIZE];
            err = 0;
            for (uint64_t done = 0; !err && done < j.op->length;) {
                uint64_t n = j.op->length - done;
                if (n > sizeof(zeros)) n = sizeof(zeros);
                err = blkio_full_pwrite(fd, zeros, (size_t)n, j.op->offset + done);
                done += n;
            }
        }
        if (!err && j.op->fua && fsync(fd) != 0) err = errno;
        break;
    }
    default:
        err = ENOTSUP;
    }
    j.f->ev.op_done(j.f->ev.ctx, j.op, err);
}

static void file_submit(blkio_backend_t *be, blkio_op_t *op) {
    struct file_backend *f = (struct file_backend *)be;
    struct file_job *j = blkio_xcalloc(sizeof(*j));
    *j = (struct file_job){ f, op };
    blkio_pool_post(f->pool, file_run, j);
}

static void file_start(blkio_backend_t *be, const blkio_events_t *ev) {
    struct file_backend *f = (struct file_backend *)be;
    f->ev = *ev;
    ev->up(ev->ctx, 1ULL);
}

static void file_closing(blkio_backend_t *be) { (void)be; }
static uint64_t file_reconnects(blkio_backend_t *be) { (void)be; return 0ULL; }

static void file_destroy(blkio_backend_t *be) {
    struct file_backend *f = (struct file_backend *)be;
    blkio_pool_destroy(f->pool);
    if (f->fd >= 0) close(f->fd);
    free(f);
}

static blkio_backend_t *local_open(int fd, uint64_t size, vphone_blkio_host_t host,
                                   bool read_only, char *err, size_t err_cap) {
    struct file_backend *f = blkio_xcalloc(sizeof(*f));
    f->fd = fd;
    f->host = host;
    f->pool = blkio_pool_create(8U);
    if (!f->pool) {
        snprintf(err, err_cap, "cannot start I/O threads");
        if (fd >= 0) close(fd);
        free(f);
        return NULL;
    }
    f->base = (blkio_backend_t){
        .submit = file_submit, .start = file_start, .closing = file_closing,
        .reconnects = file_reconnects, .destroy = file_destroy,
        .size = size, .max_io = 32U << 20, .nconn = 1U, .read_only = read_only,
        .can_flush = true, .can_fua = true, .can_trim = true, .can_zero = true,
    };
    return &f->base;
}

blkio_backend_t *blkio_file_open(const char *path, bool read_only, char *err, size_t err_cap) {
    int fd = open(path, (read_only ? O_RDONLY : O_RDWR) | O_CLOEXEC);
    struct stat st;
    if (fd < 0 || fstat(fd, &st) != 0) {
        snprintf(err, err_cap, "%s: %s", path, strerror(errno));
        if (fd >= 0) close(fd);
        return NULL;
    }
    return local_open(fd, (uint64_t)st.st_size, (vphone_blkio_host_t){0}, read_only, err, err_cap);
}

blkio_backend_t *blkio_host_open(vphone_blkio_host_t host, bool read_only, char *err, size_t err_cap) {
    if (!host.transfer || !host.size || host.size % 512U) {
        snprintf(err, err_cap, "missing host disk or invalid disk size");
        return NULL;
    }
    return local_open(-1, host.size, host, read_only, err, err_cap);
}
