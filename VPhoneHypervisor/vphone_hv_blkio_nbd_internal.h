#pragma once

#include "vphone_hv_blkio_internal.h"

#include <pthread.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/un.h>

#define NBD_MAGIC          0x4e42444d41474943ULL
#define NBD_OPTS_MAGIC     0x49484156454f5054ULL
#define NBD_REP_MAGIC      0x0003e889045565a9ULL
#define NBD_REQUEST_MAGIC          0x25609513U
#define NBD_REPLY_MAGIC            0x67446698U
#define NBD_STRUCTURED_REPLY_MAGIC 0x668e33efU

enum {
    NBD_FLAG_FIXED_NEWSTYLE = 1, NBD_FLAG_NO_ZEROES = 2,
    NBD_OPT_GO = 7, NBD_OPT_STRUCTURED_REPLY = 8,
    NBD_REP_ACK = 1, NBD_REP_INFO = 3, NBD_INFO_EXPORT = 0, NBD_INFO_BLOCK_SIZE = 3,
    NBD_FLAG_HAS_FLAGS = 1, NBD_FLAG_READ_ONLY = 2, NBD_FLAG_SEND_FLUSH = 4, NBD_FLAG_SEND_FUA = 8,
    NBD_FLAG_SEND_TRIM = 32, NBD_FLAG_SEND_WRITE_ZEROES = 64, NBD_FLAG_CAN_MULTI_CONN = 256,
    NBD_CMD_READ = 0, NBD_CMD_WRITE = 1, NBD_CMD_DISC = 2, NBD_CMD_FLUSH = 3, NBD_CMD_TRIM = 4,
    NBD_CMD_WRITE_ZEROES = 6, NBD_CMD_FLAG_FUA = 1,
    NBD_REPLY_FLAG_DONE = 1,
    NBD_REPLY_TYPE_NONE = 0, NBD_REPLY_TYPE_OFFSET_DATA = 1, NBD_REPLY_TYPE_OFFSET_HOLE = 2,
    NBD_REPLY_TYPE_ERR_BIT = 1U << 15, NBD_REPLY_TYPE_ERROR = (1U << 15) | 1U,
    NBD_REPLY_TYPE_ERROR_OFFSET = (1U << 15) | 2U,
    NBD_EPERM = 1, NBD_EIO = 5, NBD_ENOMEM = 12, NBD_EINVAL = 22, NBD_ENOSPC = 28, NBD_ENOTSUP = 95,
    NBD_ESHUTDOWN = 108,
};

#define NBD_MAX_CONNS      8U
#define NBD_MAX_EPS        4U
#define NBD_SLOTS          256U
#define NBD_TX_BATCH       64U
#define NBD_TX_MAX_IOV     128U
#define NBD_TX_COAL_BYTES  (512U * 1024U)
#define NBD_MAX_CHUNKS     4096U

_Static_assert(NBD_TX_MAX_IOV >= BLKIO_OP_PARTS + 1U, "single write op must fit in tx_iov");
#define NBD_RX_BUF         (256U * 1024U)
#define NBD_NAME_MAX       1024U
#define NBD_SOCKBUF        (4 * 1024 * 1024)
#define NBD_STEP_MS        3000  /* One connect attempt or handshake step */
#define NBD_RETIRE_MS      250
#define NBD_EARLY_REPLY_MS 1000U /* How long a sender may take to note that a request has gone out */
#define NS_PER_S           1000000000ULL

struct nbd_ep {
    char host[256], port[16], sock[sizeof(((struct sockaddr_un *)0)->sun_path)], name[NBD_NAME_MAX];
    char label[320];
};

struct nbd_info {
    uint64_t size;
    uint16_t flags;
    uint32_t max_block;
    bool     structured_reply;
};

struct nbd_range {
    uint32_t lo, hi;
};

struct nbd_slot {
    blkio_op_t       *op;
    uint32_t          serial, covered, chunks, err_code;
    struct nbd_range *ranges;
    uint32_t          nranges, rcap;
    bool              sending; /* Part of the active writev() batch */
    bool              sent;    /* Every byte of the request was handed to the kernel */
};

struct nbd_tx_item {
    uint16_t slot;
    size_t   end_off;
};

struct nbd;
struct nbd_conn {
    struct nbd         *n;
    int                 fd, wake[2];
    pthread_t           rx, tx;
    pthread_cond_t      cond;
    struct nbd_slot     slots[NBD_SLOTS];
    uint16_t            free_slots[NBD_SLOTS];
    uint32_t            nfree, serial;
    blkio_op_list_t     queue[2]; /* [0]: requests without payload, [1]: writes */
    uint8_t             tx_hdrs[NBD_TX_BATCH][28];
    struct iovec        tx_iov[NBD_TX_MAX_IOV];
    struct nbd_tx_item  tx_items[NBD_TX_BATCH];
    uint32_t            tx_nitems, tx_done_items, tx_niov, tx_iov_idx, rx_waiting;
    size_t              tx_sent, tx_total;
    bool                tx_busy, tx_stalled, structured_reply;
    uint32_t            outstanding;
    uint64_t            busy_since, last_reply;
    uint8_t            *rxbuf;
    uint32_t            rx_head, rx_tail;
};

struct nbd {
    blkio_backend_t base;
    blkio_events_t  ev;
    pthread_mutex_t lock;
    pthread_cond_t  mgr_cond;
    pthread_t       mgr;
    bool            mgr_running, stopping, closing, up, broken;
    uint64_t        gen, outage_start, closing_at, session_start, session_replies, reconnects;
    uint64_t        connect_timeout_ns, reconnect_timeout_ns, io_timeout_ns;
    /* Storage errors and stalled requests, with several endpoints only. The first one starts the clock of the reconnect
     * timeout, which runs on until the engine reports that everything refused has been done. */
    uint64_t        fault_since, refused_at; /* refused_at: by the current session, else 0 */
    int             fault_err;
    uint32_t        fault_sessions, stalls, trim_refusals;
    uint16_t        need_flags;
    uint32_t        want_conns, kick_mask;
    struct nbd_ep   eps[NBD_MAX_EPS];
    uint32_t        neps, cur_ep;
    struct nbd_conn conns[NBD_MAX_CONNS];
    uint32_t        nconns;
};

static inline void blkio_nbd_put16(uint8_t *p, uint16_t v) { p[0] = (uint8_t)(v >> 8); p[1] = (uint8_t)v; }
static inline void blkio_nbd_put32(uint8_t *p, uint32_t v) {
    blkio_nbd_put16(p, (uint16_t)(v >> 16));
    blkio_nbd_put16(p + 2, (uint16_t)v);
}
static inline void blkio_nbd_put64(uint8_t *p, uint64_t v) {
    blkio_nbd_put32(p, (uint32_t)(v >> 32));
    blkio_nbd_put32(p + 4, (uint32_t)v);
}
static inline uint16_t blkio_nbd_get16(const uint8_t *p) { return (uint16_t)((p[0] << 8) | p[1]); }
static inline uint32_t blkio_nbd_get32(const uint8_t *p) {
    return ((uint32_t)blkio_nbd_get16(p) << 16) | blkio_nbd_get16(p + 2);
}
static inline uint64_t blkio_nbd_get64(const uint8_t *p) {
    return ((uint64_t)blkio_nbd_get32(p) << 32) | blkio_nbd_get32(p + 4);
}

bool blkio_nbd_parse_endpoint(const char *s, size_t len, struct nbd_ep *ep);
int  blkio_nbd_wait_fd(int fd, short events, uint64_t deadline);
int  blkio_nbd_open_conn(const struct nbd_ep *ep, struct nbd_info *info, uint64_t step_ms, int *out_fd);
