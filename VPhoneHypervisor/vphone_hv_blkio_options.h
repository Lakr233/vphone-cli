#ifndef VPHONE_HV_BLKIO_OPTIONS_H
#define VPHONE_HV_BLKIO_OPTIONS_H

#include <stdbool.h>
#include <stdint.h>

typedef enum {
    VPHONE_BLKIO_READ = 0,
    VPHONE_BLKIO_WRITE = 1,
    VPHONE_BLKIO_FLUSH = 2,
    VPHONE_BLKIO_BARRIER = 3,
    VPHONE_BLKIO_TRIM = 4,
    VPHONE_BLKIO_WRITE_ZEROES = 5,
} vphone_blkio_op_t;

/* An embedder may supply a synchronous backend for host://root. The context is
 * borrowed until session destruction. transfer() runs concurrently on the I/O
 * workers, receives a vphone_blkio_op_t value (BARRIER is handled by the engine
 * and never passed), returns 0 or a positive errno (negative values are mapped
 * to EIO), and must not retain the engine's buffer. The buffer is only non-NULL
 * for READ and WRITE. The engine orders flushes. Any error returned for WRITE,
 * WRITE_ZEROES or FLUSH after the guest was told a write succeeded fails the
 * disk for good; TRIM errors are logged and ignored. */
#define VPHONE_BLKIO_HOST_API 1
typedef struct {
    void *ctx;
    uint64_t size;
    int (*transfer)(void *ctx, uint8_t op, uint64_t offset, void *buf, uint32_t len);
} vphone_blkio_host_t;

/* Zero means "default" for every field, so a zeroed struct is a valid configuration. */
typedef struct vphone_blkio_options {
    /* Network (nbd:// only) */
    uint32_t nbd_connections;     /* 0 = 1. More than one needs a server advertising CAN_MULTI_CONN. */
    uint32_t connect_timeout_s;   /* 0 = 10. Time allowed for the first connection. */
    uint32_t reconnect_timeout_s; /* 0 = 120, UINT32_MAX = keep trying for ever. */
    uint32_t io_timeout_s;        /* 0 = 30. No reply for this long counts as a lost connection. */

    /* Write-behind */
    bool     no_write_behind;     /* Complete a write only when the server answered it. */
    bool     barrier_is_flush;    /* Treat the Apple barrier as a full FLUSH. */
    uint32_t write_buffer_kb;     /* 0 = 65536 */

    /* Read cache. The memory tier holds recent fills and read-ahead; the file tier needs cache_path. */
    bool        no_memory_cache;
    uint32_t    memory_cache_kb;  /* 0 = 16384 */
    const char *cache_path;       /* NULL = no file tier */
    uint32_t    cache_mb;         /* 0 = 4096 */
    const char *volume_epoch;     /* NULL or "" = never reuse cache contents from an earlier run */

    /* Read-ahead and boot-set prefetch */
    bool        no_read_ahead;
    uint32_t    read_ahead_kb;    /* 0 = 1024 */
    const char *boot_set_path;    /* NULL = neither record nor prefetch */
    uint32_t    boot_set_seconds; /* 0 = 60 */
    bool        no_boot_prefetch; /* Record the boot set but do not prefetch it. */

    /* Measurement; these also apply to a plain local image. */
    const char *trace_path;
    uint32_t    inject_read_us;
    uint32_t    inject_write_us;  /* Writes, trims and flushes */
    vphone_blkio_host_t host;
} vphone_blkio_options_t;

#endif /* VPHONE_HV_BLKIO_OPTIONS_H */
