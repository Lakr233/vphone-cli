#pragma once

#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>

/*
 * An NBD server inside the test process, made to misbehave.
 *
 * The store models a disk with a volatile cache: writes land in `vol`, FLUSH (or FUA) moves them to
 * `stable`, and a crash throws away an arbitrary part of what was not flushed. It also checks the
 * client: two writes that overlap must never be in flight together.
 */

typedef struct {
    pthread_mutex_t lock;
    uint8_t  *vol, *stable, *dirty; /* dirty: one byte per sector */
    uint64_t  size;
    /* Called with the lock held, when data reaches vol, on a trim, and after a flush. */
    void    (*on_write)(void *ctx, uint64_t off, uint32_t len, const uint8_t *data);
    void    (*on_trim)(void *ctx, uint64_t off, uint32_t len);
    void    (*on_flush)(void *ctx);
    void     *ctx;
    uint64_t  overlaps, reads, writes, flushes, trims, read_bytes, write_bytes;
    struct { uint64_t off, len; bool used; } busy[512];
    uint64_t  rng;
} fake_store_t;

enum {
    FAKE_OK = 0,
    /* Replies */
    FAKE_BAD_MAGIC, FAKE_BAD_SERIAL, FAKE_BAD_SLOT, FAKE_DUPLICATE, FAKE_STRUCTURED, FAKE_GARBAGE,
    FAKE_TRUNCATED, FAKE_SHUTDOWN_ERROR, FAKE_HANG,
    FAKE_SR_TRUNCATED_COVER, FAKE_SR_OVERLAP, FAKE_SR_OUT_OF_BOUNDS,
    /* Handshake */
    FAKE_HS_BAD_MAGIC, FAKE_HS_HUGE_REPLY, FAKE_HS_NO_EXPORT, FAKE_HS_REFUSED, FAKE_HS_TINY, FAKE_HS_OTHER_SIZE,
    FAKE_HS_ENDLESS, FAKE_HS_BLOCK_4K, FAKE_HS_CLOSE, FAKE_HS_NO_FLUSH, FAKE_HS_BAD_INFO,
    FAKE_MODES
};

typedef struct fake_server fake_server_t;
struct fake_server {
    fake_store_t   *store;
    char            url[256];
    char            sock[104];
    int             lfd;
    uint16_t        flags;     /* Transmission flags to advertise */
    uint32_t        delay_us;  /* Upper bound of the random delays around each operation */
    _Atomic bool    structured_reply, sr_reverse_chunks;
    _Atomic uint64_t hole_chunks, data_chunks, wire_read_bytes;
    _Atomic int     mode;      /* FAKE_*; applies to every connection until changed */
    _Atomic int     mode_once; /* Same, but reset to FAKE_OK after one use */
    _Atomic int     fail_read, fail_write, fail_flush, fail_trim; /* NBD error for the next operation, one shot */
    /* Storage that is gone while the server lives on: the error for every such operation until reset. A
     * refused write leaves half of its data behind. A refused flush throws unflushed data away, so the
     * next one has nothing to do and succeeds, while reads still return the lost data: a page cache. */
    _Atomic int     bad_read, bad_write, bad_flush, bad_trim;
    _Atomic uint32_t refused; /* Answers with such an error */
    /* Kinds of operation (1 read, 2 write, 4 flush, 8 trim) that are never carried out nor answered; those
     * of a client that left are forgotten. */
    _Atomic uint32_t stall;
    _Atomic uint32_t slow_flush_ms;
    /* Decides the order of answers: an operation waits for as long as this returns true. session
     * counts from 1. Called repeatedly, from any thread. */
    bool          (*_Atomic hold)(void *ctx, uint32_t session, uint16_t type, uint64_t off);
    void           *hold_ctx;
    _Atomic bool    hold_trims; /* Trims are neither carried out nor answered while this is set */
    _Atomic bool    stop, paused;
    _Atomic uint32_t accepted, recv_calls, max_recv_bytes;
    pthread_t       thread;
    pthread_mutex_t lock;
    pthread_cond_t  cond;
    struct fake_conn *conns;
};

#define FAKE_FLAGS_ALL (1U | 4U | 8U | 32U | 64U | 256U)

void           fake_store_init(fake_store_t *s, uint64_t size);
void           fake_store_free(fake_store_t *s);
fake_server_t *fake_server_start(fake_store_t *store, const char *sock, uint16_t flags, uint32_t delay_us);
/* Drops every connection. With lose, the store then forgets a random part of its unflushed writes,
 * as a machine crash would. The server accepts again afterwards unless stay_down is set. */
void           fake_server_kill(fake_server_t *s, bool lose, bool stay_down);
void           fake_server_revive(fake_server_t *s);
void           fake_server_stop(fake_server_t *s);
