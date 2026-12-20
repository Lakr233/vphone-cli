#include "vphone_hv_snap.h"
#include <dirent.h>
#include <fcntl.h>
#include <sys/clonefile.h>
#include <sys/stat.h>
#define _DARWIN_C_SOURCE
#include "vphone_hv_periph.h"
#include "vphone_hv_qos.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* ARM PrimeCell PL011 UART Controller (0x20010000..0x20011000, SPI 32 / DT UART IRQ) */
#define PL011_RX_FIFO_SZ 256U

static const uint8_t k_pl011_id[8] = {
    0x11U, 0x10U, 0x14U, 0x00U, 0x0dU, 0xf0U, 0x05U, 0xb1U,
};

struct vphone_pl011 {
    pthread_mutex_t lock;
    uint32_t        spi_intid;
    vphone_spi_fn   spi_cb;
    void           *spi_ctx;
    uint8_t         rx_fifo[PL011_RX_FIFO_SZ];
    uint32_t        rx_head;
    uint32_t        rx_tail;
    uint32_t        rx_count;
    uint32_t        ibrd;
    uint32_t        fbrd;
    uint32_t        lcr_h;
    uint32_t        cr;
    uint32_t        ifls;
    uint32_t        imsc;
    uint32_t        tx_ris;
    bool            irq_level;
    int             wake_pipe[2];
    pthread_t       rx_thread;
    bool            rx_thread_on;
    volatile bool   stop;
};

static inline uint32_t pl011_raw_ris_locked(const vphone_pl011_t *u) {
    /* Bit 4 = RXRIS, Bit 5 = TXRIS, Bit 6 = RTRIS */
    uint32_t rx_bits = (u->rx_count > 0U) ? 0x50U : 0U;
    return rx_bits | u->tx_ris;
}

static bool pl011_eval_irq_locked(vphone_pl011_t *u, bool *out_level) {
    uint32_t mis = pl011_raw_ris_locked(u) & u->imsc;
    bool new_level = (mis != 0U);
    if (new_level != u->irq_level) {
        u->irq_level = new_level;
        *out_level = new_level;
        return true;
    }
    return false;
}

static void pl011_sync_irq(vphone_pl011_t *u) {
    bool notify = false, level = false;
    vphone_spi_fn cb = NULL;
    void *ctx = NULL;
    uint32_t spi = 0U;
    pthread_mutex_lock(&u->lock);
    notify = pl011_eval_irq_locked(u, &level);
    cb = u->spi_cb;
    ctx = u->spi_ctx;
    spi = u->spi_intid;
    pthread_mutex_unlock(&u->lock);
    if (notify && cb && spi >= 32U && spi < 1020U) cb(spi, level, ctx);
}

static void *pl011_stdin_worker(void *arg) {
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_AUX_EFFICIENCY);
    vphone_pl011_t *u = (vphone_pl011_t *)arg;
    uint8_t buf[64];
    while (!u->stop) {
        struct pollfd pfds[2] = {
            { .fd = u->wake_pipe[0], .events = POLLIN },
            { .fd = STDIN_FILENO,    .events = POLLIN },
        };
        int prc = poll(pfds, 2U, -1);
        if (prc < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (prc == 0) continue;
        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) break;
        if (pfds[1].revents & POLLIN) {
            ssize_t n = read(STDIN_FILENO, buf, sizeof(buf));
            if (n > 0) {
                vphone_pl011_push_rx(u, buf, (size_t)n);
            } else if (n == 0 || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) {
                break;
            }
        } else if (pfds[1].revents & (POLLHUP | POLLERR | POLLNVAL)) {
            break;
        }
    }
    return NULL;
}

vphone_pl011_t *vphone_pl011_create(uint32_t spi_intid, vphone_spi_fn spi_cb, void *spi_ctx,
                                    bool enable_stdin_rx) {
    vphone_pl011_t *u = calloc(1, sizeof(*u));
    if (!u) return NULL;
    pthread_mutex_init(&u->lock, NULL);
    u->spi_intid = spi_intid ? spi_intid : VPHONE_SPI_UART0;
    u->spi_cb = spi_cb;
    u->spi_ctx = spi_ctx;
    u->cr = 0x301U; /* UARTEN | TXE | RXE */
    u->wake_pipe[0] = u->wake_pipe[1] = -1;

    if (enable_stdin_rx && isatty(STDIN_FILENO)) {
        if (pipe(u->wake_pipe) == 0) {
            for (int i = 0; i < 2; i++) {
                int fl = fcntl(u->wake_pipe[i], F_GETFL, 0);
                if (fl >= 0) fcntl(u->wake_pipe[i], F_SETFL, fl | O_NONBLOCK);
            }
            if (pthread_create(&u->rx_thread, NULL, pl011_stdin_worker, u) == 0) {
                u->rx_thread_on = true;
            } else {
                close(u->wake_pipe[0]);
                close(u->wake_pipe[1]);
                u->wake_pipe[0] = u->wake_pipe[1] = -1;
            }
        }
    }
    return u;
}

void vphone_pl011_destroy(vphone_pl011_t *u) {
    if (!u) return;
    u->stop = true;
    if (u->wake_pipe[1] >= 0) {
        uint8_t b = 1U;
        ssize_t ignored = write(u->wake_pipe[1], &b, 1);
        (void)ignored;
    }
    if (u->rx_thread_on) {
        pthread_join(u->rx_thread, NULL);
        u->rx_thread_on = false;
    }
    if (u->wake_pipe[0] >= 0) close(u->wake_pipe[0]);
    if (u->wake_pipe[1] >= 0) close(u->wake_pipe[1]);
    pthread_mutex_destroy(&u->lock);
    free(u);
}

void vphone_pl011_push_rx(vphone_pl011_t *u, const uint8_t *data, size_t len) {
    if (!u || !data || !len) return;
    bool notify = false, level = false;
    vphone_spi_fn cb = NULL;
    void *ctx = NULL;
    uint32_t spi = 0;

    pthread_mutex_lock(&u->lock);
    for (size_t i = 0; i < len; i++) {
        if (u->rx_count >= PL011_RX_FIFO_SZ) {
            /* Drop oldest byte on overflow to keep interactive console responsive */
            u->rx_head = (u->rx_head + 1U) % PL011_RX_FIFO_SZ;
            u->rx_count--;
        }
        u->rx_fifo[u->rx_tail] = data[i];
        u->rx_tail = (u->rx_tail + 1U) % PL011_RX_FIFO_SZ;
        u->rx_count++;
    }
    notify = pl011_eval_irq_locked(u, &level);
    cb = u->spi_cb;
    ctx = u->spi_ctx;
    spi = u->spi_intid;
    pthread_mutex_unlock(&u->lock);

    if (notify && cb && spi >= 32U && spi < 1020U) cb(spi, level, ctx);
}

uint64_t vphone_pl011_read(vphone_pl011_t *u, uint64_t off) {
    if (!u) return 0ULL;
    uint64_t val = 0ULL;
    bool notify = false, level = false;
    vphone_spi_fn cb = NULL;
    void *ctx = NULL;
    uint32_t spi = 0;

    pthread_mutex_lock(&u->lock);
    if (off >= 0xfe0ULL && off < 0x1000ULL && ((off & 3ULL) == 0ULL)) {
        val = k_pl011_id[(off - 0xfe0ULL) >> 2];
    } else {
        switch (off) {
        case 0x00ULL: /* UARTDR */
            if (u->rx_count > 0U) {
                val = u->rx_fifo[u->rx_head];
                u->rx_head = (u->rx_head + 1U) % PL011_RX_FIFO_SZ;
                u->rx_count--;
                notify = pl011_eval_irq_locked(u, &level);
            }
            break;
        case 0x04ULL: /* UARTRSR */
            val = 0ULL;
            break;
        case 0x18ULL: /* UARTFR: TXFE (0x80), RXFF (0x40), RXFE (0x10) */
            val = 0x80ULL |
                  ((u->rx_count == 0U) ? 0x10ULL : 0ULL) |
                  ((u->rx_count >= PL011_RX_FIFO_SZ) ? 0x40ULL : 0ULL);
            break;
        case 0x24ULL: val = u->ibrd; break;
        case 0x28ULL: val = u->fbrd; break;
        case 0x2cULL: val = u->lcr_h; break;
        case 0x30ULL: val = u->cr; break;
        case 0x34ULL: val = u->ifls; break;
        case 0x38ULL: val = u->imsc; break;
        case 0x3cULL: val = pl011_raw_ris_locked(u); break;
        case 0x40ULL: val = pl011_raw_ris_locked(u) & u->imsc; break;
        default:      val = 0ULL; break;
        }
    }
    cb = u->spi_cb;
    ctx = u->spi_ctx;
    spi = u->spi_intid;
    pthread_mutex_unlock(&u->lock);

    if (notify && cb && spi >= 32U && spi < 1020U) cb(spi, level, ctx);
    return val;
}

void vphone_pl011_write(vphone_pl011_t *u, uint64_t off, uint64_t val, bool *out_tx_byte) {
    if (out_tx_byte) *out_tx_byte = false;
    if (!u) return;
    if (off == 0x00ULL) {
        putchar((int)(val & 0xffU));
        if (out_tx_byte) *out_tx_byte = true;
        pthread_mutex_lock(&u->lock);
        u->tx_ris |= 0x20U;
        pthread_mutex_unlock(&u->lock);
        pl011_sync_irq(u);
        return;
    }

    bool notify = false, level = false;
    vphone_spi_fn cb = NULL;
    void *ctx = NULL;
    uint32_t spi = 0;

    pthread_mutex_lock(&u->lock);
    switch (off) {
    case 0x24ULL: u->ibrd = (uint32_t)(val & 0xffffU); break;
    case 0x28ULL: u->fbrd = (uint32_t)(val & 0x3fU); break;
    case 0x2cULL:
        if (!(val & 0x10U) && (u->lcr_h & 0x10U)) {
            /* Disabling FEN flushes RX FIFO */
            u->rx_head = u->rx_tail = u->rx_count = 0U;
        }
        u->lcr_h = (uint32_t)(val & 0xffU);
        notify = pl011_eval_irq_locked(u, &level);
        break;
    case 0x30ULL: u->cr = (uint32_t)(val & 0xffffU); break;
    case 0x34ULL: u->ifls = (uint32_t)(val & 0x3fU); break;
    case 0x38ULL:
        u->imsc = (uint32_t)(val & 0x7ffU);
        notify = pl011_eval_irq_locked(u, &level);
        break;
    case 0x44ULL: /* UARTICR */
        u->tx_ris &= ~(uint32_t)(val & 0x20U);
        notify = pl011_eval_irq_locked(u, &level);
        break;
    default:
        break;
    }
    cb = u->spi_cb;
    ctx = u->spi_ctx;
    spi = u->spi_intid;
    pthread_mutex_unlock(&u->lock);

    if (notify && cb && spi >= 32U && spi < 1020U) cb(spi, level, ctx);
}

/* ARM PrimeCell PL061 GPIO Controller (0x20060000..0x20061000, SPI 37) */
static const uint8_t k_pl061_id[8] = {
    0x61U, 0x10U, 0x04U, 0x00U, 0x0dU, 0xf0U, 0x05U, 0xb1U,
};

struct vphone_pl061 {
    pthread_mutex_t lock;
    vphone_spi_fn   spi_cb;
    void           *spi_ctx;
    uint8_t         data;      /* Output data latch */
    uint8_t         in;        /* External input pin state */
    uint8_t         dir;       /* 0 = input, 1 = output */
    uint8_t         is;        /* Interrupt sense: 0 = edge, 1 = level */
    uint8_t         ibe;       /* Interrupt both edges */
    uint8_t         iev;       /* Interrupt event: 0 = falling/low, 1 = rising/high */
    uint8_t         ie;        /* Interrupt mask/enable */
    uint8_t         ris;       /* Raw interrupt status */
    uint8_t         afsel;     /* Alternate function select */
    bool            irq_level; /* Current asserted SPI level */
};

static inline uint8_t pl061_effective_pins_locked(const vphone_pl061_t *g) {
    return (uint8_t)((g->data & g->dir) | (g->in & (uint8_t)~g->dir));
}

static bool pl061_eval_irq_locked(vphone_pl061_t *g, uint8_t prev_eff, bool *out_level) {
    uint8_t cur_eff = pl061_effective_pins_locked(g);
    uint8_t changed = (uint8_t)(prev_eff ^ cur_eff);
    uint8_t rising  = (uint8_t)(changed & cur_eff);
    uint8_t falling = (uint8_t)(changed & prev_eff);

    /* Edge-sensitive bits latch on matching transitions. */
    uint8_t edge_mask = (uint8_t)~g->is;
    uint8_t edge_trig = (uint8_t)(edge_mask &
        ((g->ibe & changed) |
         ((uint8_t)~g->ibe & ((g->iev & rising) | ((uint8_t)~g->iev & falling)))));
    uint8_t edge_ris = (uint8_t)((g->ris & edge_mask) | edge_trig);

    /* Level-sensitive bits continuously track whether pin level matches GPIOIEV. */
    uint8_t level_ris = (uint8_t)(g->is & (uint8_t)~(cur_eff ^ g->iev));
    g->ris = (uint8_t)(edge_ris | level_ris);

    bool new_level = ((g->ris & g->ie) != 0U);
    if (new_level != g->irq_level) {
        g->irq_level = new_level;
        *out_level = new_level;
        return true;
    }
    return false;
}

vphone_pl061_t *vphone_pl061_create(vphone_spi_fn spi_cb, void *spi_ctx) {
    vphone_pl061_t *g = calloc(1, sizeof(*g));
    if (!g) return NULL;
    pthread_mutex_init(&g->lock, NULL);
    g->spi_cb = spi_cb;
    g->spi_ctx = spi_ctx;
    return g;
}

void vphone_pl061_destroy(vphone_pl061_t *g) {
    if (!g) return;
    pthread_mutex_destroy(&g->lock);
    free(g);
}

uint64_t vphone_pl061_read(vphone_pl061_t *g, uint64_t off) {
    if (!g) return 0ULL;
    uint64_t val = 0ULL;
    pthread_mutex_lock(&g->lock);
    if (off < 0x400ULL) {
        uint8_t mask = (uint8_t)((off >> 2) & 0xffU);
        val = (uint64_t)(pl061_effective_pins_locked(g) & mask);
    } else if (off >= 0xfe0ULL && off < 0x1000ULL && ((off & 3ULL) == 0ULL)) {
        val = k_pl061_id[(off - 0xfe0ULL) >> 2];
    } else {
        switch (off) {
        case 0x400ULL: val = g->dir; break;
        case 0x404ULL: val = g->is; break;
        case 0x408ULL: val = g->ibe; break;
        case 0x40cULL: val = g->iev; break;
        case 0x410ULL: val = g->ie; break;
        case 0x414ULL: val = g->ris; break;
        case 0x418ULL: val = (uint8_t)(g->ris & g->ie); break;
        case 0x420ULL: val = g->afsel; break;
        default:       val = 0ULL; break;
        }
    }
    pthread_mutex_unlock(&g->lock);
    return val;
}

void vphone_pl061_write(vphone_pl061_t *g, uint64_t off, uint64_t val) {
    if (!g) return;
    bool notify = false, level = false;
    vphone_spi_fn cb = NULL;
    void *ctx = NULL;
    uint8_t v8 = (uint8_t)(val & 0xffU);

    pthread_mutex_lock(&g->lock);
    uint8_t prev_eff = pl061_effective_pins_locked(g);
    if (off < 0x400ULL) {
        uint8_t mask = (uint8_t)((off >> 2) & 0xffU);
        g->data = (uint8_t)((g->data & (uint8_t)~mask) | (v8 & mask));
        notify = pl061_eval_irq_locked(g, prev_eff, &level);
    } else {
        switch (off) {
        case 0x400ULL:
            g->dir = v8;
            notify = pl061_eval_irq_locked(g, prev_eff, &level);
            break;
        case 0x404ULL:
            g->is = v8;
            notify = pl061_eval_irq_locked(g, prev_eff, &level);
            break;
        case 0x408ULL:
            g->ibe = v8;
            notify = pl061_eval_irq_locked(g, prev_eff, &level);
            break;
        case 0x40cULL:
            g->iev = v8;
            notify = pl061_eval_irq_locked(g, prev_eff, &level);
            break;
        case 0x410ULL:
            g->ie = v8;
            notify = pl061_eval_irq_locked(g, prev_eff, &level);
            break;
        case 0x41cULL: /* GPIOIC: clear edge-triggered raw interrupt bits */
            g->ris &= (uint8_t)~(v8 & (uint8_t)~g->is);
            notify = pl061_eval_irq_locked(g, prev_eff, &level);
            break;
        case 0x420ULL:
            g->afsel = v8;
            break;
        default:
            break;
        }
    }
    cb = g->spi_cb;
    ctx = g->spi_ctx;
    pthread_mutex_unlock(&g->lock);

    if (notify && cb) cb(VPHONE_SPI_PL061, level, ctx);
}

void vphone_pl061_set_pin(vphone_pl061_t *g, uint8_t pin, bool high) {
    if (!g || pin >= 8U) return;
    bool notify = false, level = false;
    vphone_spi_fn cb = NULL;
    void *ctx = NULL;

    pthread_mutex_lock(&g->lock);
    uint8_t prev_eff = pl061_effective_pins_locked(g);
    uint8_t bit = (uint8_t)(1U << pin);
    if (high) g->in |= bit;
    else      g->in &= (uint8_t)~bit;
    notify = pl061_eval_irq_locked(g, prev_eff, &level);
    cb = g->spi_cb;
    ctx = g->spi_ctx;
    pthread_mutex_unlock(&g->lock);

    if (notify && cb) cb(VPHONE_SPI_PL061, level, ctx);
}

/* pvpanic MMIO device (0x20070000..0x20070010) */
uint64_t vphone_pvpanic_read(uint64_t off) {
    return (off == 0ULL) ? 0x1ULL : 0ULL;
}

void vphone_pvpanic_write(uint64_t off, uint64_t val) {
    if (off != 0ULL || (val & 1ULL) == 0ULL) return;
    fprintf(stderr, "[VMM] pvpanic event: 0x%llx\n", (unsigned long long)val);
    fflush(stderr);
}

typedef struct {
    uint32_t ibrd, fbrd, lcr_h, cr, ifls, imsc, tx_ris;
} pl011_snap_t;

int vphone_pl011_save_state(const struct vphone_pl011 *u, void *buf, size_t *io_len) {
    if (!u || !io_len) return -1;
    if (!buf || *io_len < sizeof(pl011_snap_t)) { *io_len = sizeof(pl011_snap_t); return -1; }
    pl011_snap_t st;
    pthread_mutex_lock((pthread_mutex_t *)&u->lock);
    st.ibrd = u->ibrd; st.fbrd = u->fbrd; st.lcr_h = u->lcr_h;
    st.cr = u->cr; st.ifls = u->ifls; st.imsc = u->imsc; st.tx_ris = u->tx_ris;
    pthread_mutex_unlock((pthread_mutex_t *)&u->lock);
    memcpy(buf, &st, sizeof(st));
    *io_len = sizeof(st);
    return 0;
}

int vphone_pl011_load_state(struct vphone_pl011 *u, const void *buf, size_t len) {
    if (!u || !buf || len < sizeof(pl011_snap_t)) return -1;
    pl011_snap_t st;
    memcpy(&st, buf, sizeof(st));
    pthread_mutex_lock(&u->lock);
    u->ibrd = st.ibrd; u->fbrd = st.fbrd; u->lcr_h = st.lcr_h;
    u->cr = st.cr; u->ifls = st.ifls; u->imsc = st.imsc; u->tx_ris = st.tx_ris;
    pthread_mutex_unlock(&u->lock);
    return 0;
}

typedef struct {
    uint8_t data, in, dir, is, ibe, iev, ie, ris, afsel, irq_level;
} pl061_snap_t;

int vphone_pl061_save_state(const struct vphone_pl061 *g, void *buf, size_t *io_len) {
    if (!g || !io_len) return -1;
    if (!buf || *io_len < sizeof(pl061_snap_t)) { *io_len = sizeof(pl061_snap_t); return -1; }
    pl061_snap_t st;
    pthread_mutex_lock((pthread_mutex_t *)&g->lock);
    st.data = g->data; st.in = g->in; st.dir = g->dir;
    st.is = g->is; st.ibe = g->ibe; st.iev = g->iev;
    st.ie = g->ie; st.ris = g->ris; st.afsel = g->afsel;
    st.irq_level = g->irq_level ? 1U : 0U;
    pthread_mutex_unlock((pthread_mutex_t *)&g->lock);
    memcpy(buf, &st, sizeof(st));
    *io_len = sizeof(st);
    return 0;
}

int vphone_pl061_load_state(struct vphone_pl061 *g, const void *buf, size_t len) {
    if (!g || !buf || len < sizeof(pl061_snap_t)) return -1;
    pl061_snap_t st;
    memcpy(&st, buf, sizeof(st));
    pthread_mutex_lock(&g->lock);
    g->data = st.data; g->in = st.in; g->dir = st.dir;
    g->is = st.is; g->ibe = st.ibe; g->iev = st.iev;
    g->ie = st.ie; g->ris = st.ris; g->afsel = st.afsel;
    g->irq_level = (st.irq_level != 0U);
    pthread_mutex_unlock(&g->lock);
    return 0;
}

int vphone_snap_write_file_0600(const char *path, const void *data, size_t len) {
    if (!path || (!data && len > 0)) return -1;
    int fd = open(path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0600);
    if (fd < 0) return -1;
    const uint8_t *p = (const uint8_t *)data;
    size_t off = 0;
    int rc = 0;
    while (off < len) {
        ssize_t w = write(fd, p + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            rc = -1;
            break;
        }
        if (w == 0) { rc = -1; break; }
        off += (size_t)w;
    }
    if (rc == 0 && fsync(fd) != 0) rc = -1;
    if (close(fd) != 0) rc = -1;
    if (rc != 0) (void)unlink(path);
    return rc;
}

int vphone_snap_clone_file_mode(const char *src, const char *dst, unsigned int mode) {
    if (!src || !dst) return -1;
    struct stat st;
    if (lstat(src, &st) != 0 || !S_ISREG(st.st_mode)) return -1;
    (void)unlink(dst);
    if (clonefile(src, dst, CLONE_NOFOLLOW) == 0) {
        if (fchmodat(AT_FDCWD, dst, (mode_t)mode, AT_SYMLINK_NOFOLLOW) != 0) {
            (void)unlink(dst);
            return -1;
        }
        int cfd = open(dst, O_RDONLY | O_NOFOLLOW);
        if (cfd >= 0) {
            (void)fsync(cfd);
            close(cfd);
        }
        return 0;
    }
    /* Fail fast on cross-device or non-APFS filesystems rather than expanding 64 GB sparse disks */
    if (errno == EXDEV || errno == ENOTSUP || errno == EOPNOTSUPP) {
        return -1;
    }
    return -1;
}

int vphone_snap_clone_or_copy_file(const char *src, const char *dst) {
    return vphone_snap_clone_file_mode(src, dst, 0600U);
}

int vphone_snap_normalize_dir(const char *in, char *out, size_t cap) {
    if (!in || !in[0] || !out || cap < 2) return -1;
    size_t len = strlen(in);
    while (len > 1 && in[len - 1] == '/') len--;
    if (len == 1 && in[0] == '/') return -1; /* refuse root "/" */
    if (len >= cap) return -1;
    memcpy(out, in, len);
    out[len] = '\0';
    return 0;
}

static bool snap_is_allowed_entry(const char *name) {
    static const char *const k_allowed[] = {
        ".", "..", "ap.bin", "pci.bin", "pg.bin", "iosfc.bin",
        "ram.base", "disk.img", "nvram.base", "sep.bin", "sep_storage.base"
    };
    for (size_t i = 0; i < sizeof(k_allowed) / sizeof(k_allowed[0]); i++) {
        if (strcmp(name, k_allowed[i]) == 0) return true;
    }
    return false;
}

int vphone_snap_is_snapshot_dir(const char *dir) {
    if (!dir || !dir[0]) return 0;
    struct stat dst;
    if (lstat(dir, &dst) != 0 || !S_ISDIR(dst.st_mode)) return 0;
    char ap[1280];
    snprintf(ap, sizeof(ap), "%s/ap.bin", dir);
    struct stat ast;
    if (lstat(ap, &ast) != 0 || !S_ISREG(ast.st_mode) || ast.st_size < 8) return 0;
    int fd = open(ap, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return 0;
    uint64_t magic = 0ULL;
    ssize_t n = read(fd, &magic, sizeof(magic));
    close(fd);
    if (n != (ssize_t)sizeof(magic) || magic != VPHONE_SNAP_MAGIC) return 0;
    DIR *d = opendir(dir);
    if (!d) return 0;
    struct dirent *ent;
    bool all_known = true;
    while ((ent = readdir(d)) != NULL) {
        if (!snap_is_allowed_entry(ent->d_name)) { all_known = false; break; }
        if (strcmp(ent->d_name, ".") != 0 && strcmp(ent->d_name, "..") != 0) {
            char child[1280];
            snprintf(child, sizeof(child), "%s/%s", dir, ent->d_name);
            struct stat cst;
            if (lstat(child, &cst) != 0 || !S_ISREG(cst.st_mode)) { all_known = false; break; }
        }
    }
    closedir(d);
    return all_known ? 1 : 0;
}

static void vphone_snap_fsync_parent_dir(const char *path) {
    char parent[1280];
    snprintf(parent, sizeof(parent), "%s", path);
    char *slash = strrchr(parent, '/');
    if (!slash) {
        (void)vphone_snap_fsync_dir(".");
    } else if (slash == parent) {
        (void)vphone_snap_fsync_dir("/");
    } else {
        *slash = '\0';
        (void)vphone_snap_fsync_dir(parent);
    }
}

int vphone_snap_publish_dir(const char *tmp_dir, const char *snap_dir, bool overwrite) {
    if (!tmp_dir || !tmp_dir[0] || !snap_dir || !snap_dir[0]) return -1;
    char norm[1152];
    if (vphone_snap_normalize_dir(snap_dir, norm, sizeof(norm)) != 0) return -1;
    if (vphone_snap_fsync_dir(tmp_dir) != 0) return -1;
    struct stat st;
    if (lstat(norm, &st) != 0) {
        if (errno != ENOENT) return -1;
        if (rename(tmp_dir, norm) != 0) return -1;
        vphone_snap_fsync_parent_dir(norm);
        return 0;
    }
    if (!overwrite || !vphone_snap_is_snapshot_dir(norm)) return -1;
    char old_dir[1280];
    snprintf(old_dir, sizeof(old_dir), "%s.old.%d", norm, (int)getpid());
    (void)vphone_snap_remove_tree(old_dir);
    if (rename(norm, old_dir) != 0) return -1;
    if (rename(tmp_dir, norm) != 0) {
        (void)rename(old_dir, norm);
        return -1;
    }
    vphone_snap_fsync_parent_dir(norm);
    (void)vphone_snap_remove_tree(old_dir);
    return 0;
}

int vphone_snap_fsync_dir(const char *dir_path) {
    if (!dir_path || !dir_path[0]) return -1;
    int fd = open(dir_path, O_RDONLY | O_DIRECTORY);
    if (fd < 0) return -1;
    int rc = fsync(fd);
    close(fd);
    return rc;
}

int vphone_snap_remove_tree(const char *path) {
    if (!path || !path[0]) return -1;
    DIR *d = opendir(path);
    if (!d) return (unlink(path) == 0 || errno == ENOENT) ? 0 : -1;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        char child[1280];
        snprintf(child, sizeof(child), "%s/%s", path, ent->d_name);
        struct stat st;
        if (lstat(child, &st) == 0 && S_ISDIR(st.st_mode)) {
            (void)vphone_snap_remove_tree(child);
        } else {
            (void)unlink(child);
        }
    }
    closedir(d);
    return rmdir(path);
}

vphone_snap_tx_t vphone_hv_g_snap_tx;

#define VPHONE_TX_JOURNAL_MAGIC 0x565054584A524E31ULL /* "VPTXJRN1" */
#define VPHONE_TX_JOURNAL_NAME  ".vphone_restore_tx.journal"

typedef struct {
    uint64_t magic;
    int32_t  count;
    int32_t  _pad;
    struct {
        char target[1024];
        char tmp[1152];
        char bak[1152];
        uint8_t had_orig;
        uint8_t _pad2[7];
    } items[3];
} vphone_tx_journal_t;

void vphone_snap_tx_init(vphone_snap_tx_t *tx) {
    if (!tx) return;
    memset(tx, 0, sizeof(*tx));
    tx->fail_swap_idx = -1;
}

int vphone_snap_tx_stage(vphone_snap_tx_t *tx, const char *src, const char *target) {
    if (!tx || !src || !src[0] || !target || !target[0] || tx->count >= 3) return -1;
    vphone_snap_tx_item_t *it = &tx->items[tx->count];
    memset(it, 0, sizeof(*it));
    snprintf(it->target, sizeof(it->target), "%s", target);
    snprintf(it->tmp, sizeof(it->tmp), "%s.restore.tmp.%d", target, (int)getpid());
    snprintf(it->bak, sizeof(it->bak), "%s.restore.bak.%d", target, (int)getpid());
    if (vphone_snap_clone_file_mode(src, it->tmp, 0777U) != 0) {
        (void)unlink(it->tmp);
        return -1;
    }
    if (!tx->journal_path[0]) {
        char dir[1024];
        snprintf(dir, sizeof(dir), "%s", target);
        char *sl = strrchr(dir, '/');
        if (sl) { if (sl == dir) sl[1] = '\0'; else *sl = '\0'; }
        else snprintf(dir, sizeof(dir), ".");
        snprintf(tx->journal_path, sizeof(tx->journal_path), "%s/%s", dir, VPHONE_TX_JOURNAL_NAME);
    }
    it->active = true;
    tx->count++;
    return 0;
}

static int tx_write_journal(const vphone_snap_tx_t *tx) {
    if (!tx || !tx->journal_path[0]) return 0;
    vphone_tx_journal_t *j = calloc(1, sizeof(*j));
    if (!j) return -1;
    j->magic = VPHONE_TX_JOURNAL_MAGIC;
    j->count = tx->count;
    for (int i = 0; i < tx->count && i < 3; i++) {
        snprintf(j->items[i].target, sizeof(j->items[i].target), "%s", tx->items[i].target);
        snprintf(j->items[i].tmp, sizeof(j->items[i].tmp), "%s", tx->items[i].tmp);
        snprintf(j->items[i].bak, sizeof(j->items[i].bak), "%s", tx->items[i].bak);
        j->items[i].had_orig = tx->items[i].had_orig ? 1U : 0U;
    }
    (void)unlink(tx->journal_path);
    int rc = vphone_snap_write_file_0600(tx->journal_path, j, sizeof(*j));
    free(j);
    if (rc == 0) vphone_snap_fsync_parent_dir(tx->journal_path);
    return rc;
}

int vphone_snap_tx_recover_journal(const char *vm_dir) {
    if (!vm_dir || !vm_dir[0]) return 0;
    char jpath[1152];
    snprintf(jpath, sizeof(jpath), "%s/%s", vm_dir, VPHONE_TX_JOURNAL_NAME);
    struct stat jst;
    if (lstat(jpath, &jst) != 0) return (errno == ENOENT) ? 0 : -1;
    if (!S_ISREG(jst.st_mode) || (size_t)jst.st_size != sizeof(vphone_tx_journal_t)) {
        (void)unlink(jpath);
        return -1;
    }
    int fd = open(jpath, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return -1;
    vphone_tx_journal_t *j = calloc(1, sizeof(*j));
    if (!j) { close(fd); return -1; }
    ssize_t n = read(fd, j, sizeof(*j));
    close(fd);
    if (n != (ssize_t)sizeof(*j) || j->magic != VPHONE_TX_JOURNAL_MAGIC || j->count < 0 || j->count > 3) {
        free(j);
        (void)unlink(jpath);
        return -1;
    }
    for (int i = j->count - 1; i >= 0; i--) {
        struct stat bst;
        if (j->items[i].had_orig && j->items[i].bak[0] && lstat(j->items[i].bak, &bst) == 0) {
            (void)rename(j->items[i].bak, j->items[i].target);
        } else if (!j->items[i].had_orig && j->items[i].target[0]) {
            (void)unlink(j->items[i].target);
        }
        if (j->items[i].tmp[0]) (void)unlink(j->items[i].tmp);
    }
    free(j);
    (void)unlink(jpath);
    vphone_snap_fsync_parent_dir(jpath);
    return 1; /* recovered stale journal */
}

void vphone_snap_tx_rollback(vphone_snap_tx_t *tx) {
    if (!tx) return;
    for (int i = tx->count - 1; i >= 0; i--) {
        vphone_snap_tx_item_t *it = &tx->items[i];
        if (!it->active) continue;
        if (it->swapped) {
            if (it->had_orig) (void)rename(it->bak, it->target);
            else (void)unlink(it->target);
            it->swapped = false;
        } else if (it->had_orig) {
            struct stat bst;
            if (lstat(it->bak, &bst) == 0) (void)rename(it->bak, it->target);
        }
        if (it->tmp[0]) (void)unlink(it->tmp);
        it->active = false;
    }
    if (tx->journal_path[0]) {
        (void)unlink(tx->journal_path);
        tx->journal_path[0] = '\0';
    }
    tx->count = 0;
}

int vphone_snap_tx_swap(vphone_snap_tx_t *tx) {
    if (!tx) return -1;
    /* Probe original file presence and persist crash-recovery journal BEFORE first rename */
    for (int i = 0; i < tx->count; i++) {
        vphone_snap_tx_item_t *it = &tx->items[i];
        if (!it->active) continue;
        struct stat st;
        if (lstat(it->target, &st) == 0) it->had_orig = true;
        else if (errno == ENOENT) it->had_orig = false;
        else { vphone_snap_tx_rollback(tx); return -1; }
    }
    if (tx_write_journal(tx) != 0) {
        vphone_snap_tx_rollback(tx);
        return -1;
    }
    for (int i = 0; i < tx->count; i++) {
        vphone_snap_tx_item_t *it = &tx->items[i];
        if (!it->active) continue;
        if (it->had_orig) {
            (void)unlink(it->bak);
            if (rename(it->target, it->bak) != 0) {
                vphone_snap_tx_rollback(tx);
                return -1;
            }
        }
        if (tx->fail_swap_idx == i || rename(it->tmp, it->target) != 0) {
            vphone_snap_tx_rollback(tx);
            return -1;
        }
        it->swapped = true;
    }
    return 0;
}

void vphone_snap_tx_commit(vphone_snap_tx_t *tx) {
    if (!tx) return;
    for (int i = 0; i < tx->count; i++) {
        vphone_snap_tx_item_t *it = &tx->items[i];
        if (!it->active) continue;
        if (it->had_orig && it->bak[0]) (void)unlink(it->bak);
        if (it->tmp[0]) (void)unlink(it->tmp);
        it->active = false;
    }
    if (tx->journal_path[0]) {
        (void)unlink(tx->journal_path);
        tx->journal_path[0] = '\0';
    }
    tx->count = 0;
}
