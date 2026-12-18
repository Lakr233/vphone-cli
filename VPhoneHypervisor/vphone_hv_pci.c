#define _DARWIN_C_SOURCE
#include "vphone_hv_periph.h"

#include <AudioToolbox/AudioToolbox.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

enum {
    MAX_PCI_SLOTS = 32, VIRTIO_PCI_VENDOR = 0x1af4, VIRTIO_PCI_REV = 0x01,
    VIRTIO_DEV_NET = 0x1041, VIRTIO_DEV_BLK = 0x1042, VIRTIO_DEV_RNG = 0x1044,
    VIRTIO_DEV_BALLOON = 0x1045, VIRTIO_DEV_INPUT = 0x1052, VIRTIO_DEV_VSOCK = 0x1053,
    VIRTIO_DEV_SND = 0x1059,
    VIRTIO_SUB_NET = 1, VIRTIO_SUB_BLK = 2, VIRTIO_SUB_RNG = 4, VIRTIO_SUB_BALLOON = 5,
    VIRTIO_SUB_INPUT = 18, VIRTIO_SUB_VSOCK = 0x13, VIRTIO_SUB_SND = 25,
    VIRTIO_CLASS_NET = 0x020000, VIRTIO_CLASS_BLK = 0x018000, VIRTIO_CLASS_VSOCK = 0x028000,
    VIRTIO_CLASS_RNG = 0x00ff00, VIRTIO_CLASS_BALLOON = 0x050000,
    VIRTIO_CLASS_INPUT_TOUCH = 0x098000,
    VIRTIO_CLASS_INPUT_KBD = 0x090000, VIRTIO_CLASS_SND = 0x040100,
    PCI_CMD_MEMORY = 2, PCI_CMD_BUS_MASTER = 4, PCI_CMD_INTX_DISABLE = 1U << 10,
    PCI_CMD_WRITABLE_MASK = PCI_CMD_MEMORY | PCI_CMD_BUS_MASTER | PCI_CMD_INTX_DISABLE,
    PCI_STATUS_INT_STATUS = 8, PCI_STATUS_CAP_LIST = 16, PCI_CAP_VNDR = 9, PCI_CAP_MSIX = 0x11,
    PCI_MSIX_ENABLE = 1U << 15, PCI_MSIX_FUNC_MASK = 1U << 14, NUM_MSIX_VECTORS = 8,
    BAR0_SIZE = 0x10000, BAR1_SIZE = 0x8000, BAR0_STRIDE = 0x4000,
    BAR0_COMMON = 0, BAR0_NOTIFY = 0x4000, BAR0_ISR = 0x8000, BAR0_DEVICE = 0xc000, BAR1_PBA = 0x4000,
    VIRTIO_MSI_NO_VEC = 0xffff, VIRTIO_MAX_Q = 4, VIRTIO_Q_MAX_SZ = 512, VIRTIO_MAX_IOV = 128,
    VRING_F_NEXT = 1, VRING_F_WRITE = 2, VRING_F_INDIRECT = 4, VRING_AVAIL_NO_INT = 1,
    BLK_T_IN = 0, BLK_T_OUT = 1, BLK_T_FLUSH = 4, BLK_T_GET_ID = 8, BLK_T_DISCARD = 11,
    BLK_T_APPLE_BARRIER = 0x10000,
    BLK_S_OK = 0, BLK_S_IOERR = 1, BLK_S_UNSUPP = 2,
    VSOCK_STREAM = 1, VSOCK_OP_REQ = 1, VSOCK_OP_RESP = 2, VSOCK_OP_RST = 3,
    VSOCK_OP_SHUT = 4, VSOCK_OP_RW = 5, VSOCK_OP_CRED_UPD = 6, VSOCK_OP_CRED_REQ = 7,
    VSOCK_MAX_CONNS = 64, VSOCK_MAX_LISTENERS = 4, VSOCK_BUF_ALLOC = 262144,
    VSOCK_OUT_MAX_CAP = (4 * 1024 * 1024), NET_S_LINK_UP = 1,
    /* VirtIO-input config & evdev codes */
    INPUT_CFG_UNSET = 0x00, INPUT_CFG_ID_NAME = 0x01, INPUT_CFG_ID_SERIAL = 0x02,
    INPUT_CFG_ID_DEVIDS = 0x03, INPUT_CFG_PROP_BITS = 0x10, INPUT_CFG_EV_BITS = 0x11,
    INPUT_CFG_ABS_INFO = 0x12, INPUT_PENDING_MAX = 64,
    EV_SYN = 0x00, EV_KEY = 0x01, EV_ABS = 0x03,
    SYN_REPORT = 0x00, ABS_X = 0x00, ABS_Y = 0x01, BTN_TOUCH = 0x14a,
    INPUT_PROP_DIRECT = 0x01,
    /* VirtIO-snd control & format codes */
    SND_R_JACK_INFO = 0x0001, SND_R_JACK_REMAP = 0x0002,
    SND_R_PCM_INFO = 0x0100, SND_R_PCM_SET_PARAMS = 0x0101,
    SND_R_PCM_PREPARE = 0x0102, SND_R_PCM_RELEASE = 0x0103,
    SND_R_PCM_START = 0x0104, SND_R_PCM_STOP = 0x0105,
    SND_R_CHMAP_INFO = 0x0200,
    SND_S_OK = 0x8000, SND_S_BAD_MSG = 0x8001, SND_S_NOT_SUPP = 0x8002, SND_S_IO_ERR = 0x8003,
    SND_D_OUTPUT = 0, SND_D_INPUT = 1,
    SND_PCM_FMT_S16 = 5, SND_PCM_FMT_S32 = 17, SND_PCM_FMT_FLOAT = 19,
    SND_PCM_RATE_44100 = 6, SND_PCM_RATE_48000 = 7,
    SND_CHMAP_FL = 3, SND_CHMAP_FR = 4,
    SND_AQ_BUFS = 16, SND_AQ_BUF_SZ = 65536,
    SND_CAP_AQ_BUFS = 8, SND_CAP_AQ_BUF_SZ = 4096, SND_CAP_RING_SZ = 65536,
};

#define VIRTIO_F_VERSION_1              (1ULL << 32)
#define VIRTIO_BALLOON_F_MUST_TELL_HOST (1ULL << 0)
#define VIRTIO_BLK_F_SEG_MAX   (1ULL << 2)
#define VIRTIO_BLK_F_RO        (1ULL << 5)
#define VIRTIO_BLK_F_BLK_SIZE  (1ULL << 6)
#define VIRTIO_BLK_F_FLUSH     (1ULL << 9)
#define VIRTIO_BLK_F_DISCARD   (1ULL << 13)
#define VIRTIO_NET_F_MAC       (1ULL << 5)
#define VIRTIO_NET_F_MRG_RXBUF (1ULL << 15)
#define VIRTIO_NET_F_STATUS    (1ULL << 16)

struct vring_desc { uint64_t addr; uint32_t len; uint16_t flags, next; } __attribute__((packed));
struct vring_avail { uint16_t flags, idx, ring[]; } __attribute__((packed));
struct vring_used_elem { uint32_t id, len; } __attribute__((packed));
struct vring_used { uint16_t flags, idx; struct vring_used_elem ring[]; } __attribute__((packed));
struct virtio_blk_req_hdr { uint32_t type, reserved; uint64_t sector; } __attribute__((packed));
struct virtio_blk_config {
    uint64_t capacity; uint32_t size_max, seg_max; uint16_t cylinders; uint8_t heads, sectors;
    uint32_t blk_size; uint8_t physical_block_exp, alignment_offset; uint16_t min_io_size;
    uint32_t opt_io_size; uint8_t writeback, unused0[3];
    uint32_t max_discard_sectors, max_discard_seg, discard_sector_alignment;
    uint32_t max_write_zeroes_sectors, max_write_zeroes_seg; uint8_t write_zeroes_may_unmap, unused1[3];
    uint8_t apple_role, unused2[3];
} __attribute__((packed));
struct virtio_vsock_hdr {
    uint64_t src_cid, dst_cid; uint32_t src_port, dst_port, len;
    uint16_t type, op; uint32_t flags, buf_alloc, fwd_cnt;
} __attribute__((packed));
struct virtio_vsock_config { uint64_t guest_cid; } __attribute__((packed));
struct virtio_net_config { uint8_t mac[6]; uint16_t status, max_virtqueue_pairs, mtu; } __attribute__((packed));
struct virtio_net_hdr_v1 {
    uint8_t flags, gso_type;
    uint16_t hdr_len, gso_size, csum_start, csum_offset, num_buffers;
} __attribute__((packed));
struct virtio_input_absinfo { uint32_t min, max, fuzz, flat, res; } __attribute__((packed));
struct virtio_input_devids { uint16_t bustype, vendor, product, version; } __attribute__((packed));
struct virtio_input_config {
    uint8_t select, subsel, size, reserved[5];
    union {
        char string[128];
        uint8_t bitmap[128];
        struct virtio_input_absinfo abs;
        struct virtio_input_devids ids;
    } u;
} __attribute__((packed));
struct virtio_input_event { uint16_t type, code; uint32_t value; } __attribute__((packed));
struct virtio_snd_config { uint32_t jacks, streams, chmaps; } __attribute__((packed));
struct virtio_snd_hdr { uint32_t code; } __attribute__((packed));
struct virtio_snd_query_info {
    struct virtio_snd_hdr hdr; uint32_t start_id, count, size;
} __attribute__((packed));
struct virtio_snd_jack_info {
    uint32_t hda_fn_nid, features, hda_reg_defconf, hda_reg_caps;
    uint8_t connected, padding[7];
} __attribute__((packed));
struct virtio_snd_pcm_info {
    uint32_t hda_fn_nid, features;
    uint64_t formats, rates;
    uint8_t direction, channels_min, channels_max, padding[5];
} __attribute__((packed));
struct virtio_snd_chmap_info {
    uint32_t hda_fn_nid; uint8_t direction, channels, positions[18];
} __attribute__((packed));
struct virtio_snd_pcm_hdr { struct virtio_snd_hdr hdr; uint32_t stream_id; } __attribute__((packed));
struct virtio_snd_pcm_set_params {
    struct virtio_snd_pcm_hdr hdr;
    uint32_t buffer_bytes, period_bytes, features;
    uint8_t channels, format, rate, padding;
} __attribute__((packed));
struct virtio_snd_pcm_xfer { uint32_t stream_id; } __attribute__((packed));
struct virtio_snd_pcm_status { uint32_t status, latency_bytes; } __attribute__((packed));
struct virtio_balloon_config { uint32_t num_pages, actual; } __attribute__((packed));

enum { VQ_DESC = 0, VQ_DRIVER = 1, VQ_DEVICE = 2 };
typedef enum {
    DEV_KIND_NONE = 0, DEV_KIND_BLK, DEV_KIND_VSOCK, DEV_KIND_NET,
    DEV_KIND_RNG, DEV_KIND_INPUT, DEV_KIND_SND, DEV_KIND_BALLOON, DEV_KIND_CUSTOM
} dev_kind_t;
typedef struct { uint16_t size, msix_vector, enable, last_avail_idx; uint64_t ring_addr[3]; } virtq_t;
typedef struct {
    bool active, is_loopback, connecting, pending_shut_wr;
    int fd;
    uint64_t local_cid, peer_cid, connect_ms;
    uint32_t local_port, peer_port;
    uint32_t rx_cnt, last_cred_rx, tx_cnt, peer_buf_alloc, peer_fwd_cnt, shutdown_flags;
    uint8_t *out_buf;
    uint32_t out_len, out_off, out_cap;
} vsock_conn_t;
typedef struct {
    bool active; uint32_t guest_port; int listen_fd; char *unix_sock_path;
} vsock_listener_t;
typedef struct snd_aq_ctx {
    bool is_input;
    AudioQueueRef aq;
    AudioQueueBufferRef bufs[SND_AQ_BUFS];
    _Atomic uint32_t free_mask;
    pthread_mutex_t *cap_lock;
    uint8_t *cap_ring;
    uint32_t *cap_head, *cap_tail, *cap_count;
    struct snd_aq_ctx *next;
} snd_aq_ctx_t;
typedef struct {
    uint32_t buffer_bytes, period_bytes;
    uint8_t channels, format, rate;
    bool running;
} snd_stream_state_t;
typedef struct { bool fire, is_msi; uint64_t addr; uint32_t data, spi; } pending_irq_t;
typedef vphone_vq_iov_t iov_seg_t;
typedef vphone_vq_chain_t vq_chain_t;

struct vphone_pci_dev {
    vphone_pci_bus_t *bus;
    bool attached;
    dev_kind_t kind;
    uint32_t fallback_spi, class_code, bar[2], bar_size[2], device_feature_sel, driver_feature_sel;
    uint16_t vendor_id, device_id, subsystem_vendor_id, subsystem_id, pci_cmd, msix_ctrl, msix_nvec, msix_config_vec, queue_sel, num_queues;
    uint8_t revision_id, cache_line_size, irq_line, device_status, config_generation, isr_status;
    uint64_t msix_pba, device_features, driver_features;
    const void *dev_cfg; uint32_t dev_cfg_len;
    uint32_t msix_table[NUM_MSIX_VECTORS][4]; /* [0]=addr_lo, [1]=addr_hi, [2]=data, [3]=ctrl */
    virtq_t vqs[VIRTIO_MAX_Q];
    pthread_mutex_t lock;
    union {
        struct {
            int fd; bool read_only; uint64_t size_bytes; struct virtio_blk_config cfg;
            pthread_cond_t cond; pthread_t thread; bool thread_running, stop;
            _Atomic uint32_t kicked, sleeping;
        } blk;
        struct {
            struct virtio_vsock_config cfg;
            vsock_listener_t listeners[VSOCK_MAX_LISTENERS];
            vsock_conn_t conns[VSOCK_MAX_CONNS];
            int wakeup_pipe[2]; uint32_t next_host_port; pthread_t thread; bool thread_running, stop;
        } vsock;
        struct {
            struct virtio_net_config cfg; uint64_t tx_packets, rx_packets;
            int dgram_fd, wakeup_pipe[2]; pthread_t thread; bool thread_running, stop;
        } net;
        struct {
            bool is_touch;
            struct virtio_input_config cfg;
            struct virtio_input_event pending[INPUT_PENDING_MAX];
            uint32_t pending_head, pending_tail;
        } input;
        struct {
            struct virtio_snd_config cfg;
            bool headless;
            snd_stream_state_t streams[2];
            snd_aq_ctx_t *out_aq;
            snd_aq_ctx_t *in_aq;
            pthread_mutex_t cap_lock;
            uint8_t cap_ring[SND_CAP_RING_SZ];
            uint32_t cap_head, cap_tail, cap_count;
            uint64_t cap_last_ns, cap_budget_rem_ns;
            uint64_t cap_budget_bytes;
            pthread_cond_t cap_cv;
            pthread_t cap_thread;
            bool cap_thread_running, stop;
        } snd;
        struct {
            struct virtio_balloon_config cfg;
            uint8_t *subpage_mask;
            uint64_t num_16k_pages;
            uint64_t inflated_4k_pages;
            uint64_t reclaimed_16k_pages;
            uint64_t min_dram_bytes;
            uint64_t target_dram_bytes;
            bool auto_mode;
        } balloon;
        struct {
            vphone_pci_custom_virtio_ops_t ops;
            void *ctx;
        } custom;
    } u;
};

struct vphone_pci_bus {
    uint8_t *guest_ram; uint64_t dram_base, dram_size;
    vphone_msi_fn msi_cb; void *msi_ctx;
    _Atomic uint64_t r_cnt, w_cnt, msi_cnt, fb_cnt;
    vphone_pci_dev_t slots[MAX_PCI_SLOTS];
};

static inline uint64_t mask_for_sz(uint32_t sz) {
    return (sz >= 8U) ? ~0ULL : ((1ULL << (sz * 8U)) - 1ULL);
}

static inline void *gpa_to_host(vphone_pci_bus_t *bus, uint64_t gpa, uint64_t len) {
    if (!bus || !bus->guest_ram || len > bus->dram_size || gpa < bus->dram_base) return NULL;
    uint64_t off = gpa - bus->dram_base;
    return (off <= bus->dram_size - len) ? (bus->guest_ram + off) : NULL;
}

static void dispatch_irqs(vphone_pci_bus_t *bus, const pending_irq_t *irqs, uint32_t n) {
    for (uint32_t i = 0; i < n; i++) {
        if (!irqs[i].fire) continue;
        atomic_fetch_add_explicit(irqs[i].is_msi ? &bus->msi_cnt : &bus->fb_cnt, 1ULL, memory_order_relaxed);
        if (bus->msi_cb) bus->msi_cb(irqs[i].addr, irqs[i].data, irqs[i].spi, bus->msi_ctx);
    }
}

static pending_irq_t msix_irq_for_vec(const vphone_pci_dev_t *dev, uint32_t v) {
    const uint32_t *e = dev->msix_table[v];
    return (pending_irq_t){ true, true, ((uint64_t)e[1] << 32) | e[0], e[2], dev->fallback_spi };
}

static void dev_prepare_irq_locked(vphone_pci_dev_t *dev, uint16_t vec, uint8_t isr_bit, pending_irq_t *out) {
    if (dev->msix_ctrl & PCI_MSIX_ENABLE) {
        if (vec >= dev->msix_nvec) return;
        if ((dev->msix_ctrl & PCI_MSIX_FUNC_MASK) || (dev->msix_table[vec][3] & 1U)) {
            dev->msix_pba |= (1ULL << vec);
            return;
        }
        dev->msix_pba &= ~(1ULL << vec);
        *out = msix_irq_for_vec(dev, vec);
        return;
    }
    dev->isr_status |= isr_bit;
    if (!(dev->pci_cmd & PCI_CMD_INTX_DISABLE)) *out = (pending_irq_t){true, false, 0ULL, 0U, dev->fallback_spi};
}

static void dev_flush_pending_msix_locked(vphone_pci_dev_t *dev, pending_irq_t *out, uint32_t *cnt) {
    *cnt = 0;
    if (!(dev->msix_ctrl & PCI_MSIX_ENABLE) || (dev->msix_ctrl & PCI_MSIX_FUNC_MASK)) return;
    for (uint32_t v = 0; v < dev->msix_nvec; v++) {
        if ((dev->msix_pba & (1ULL << v)) && !(dev->msix_table[v][3] & 1U)) {
            dev->msix_pba &= ~(1ULL << v);
            out[(*cnt)++] = msix_irq_for_vec(dev, v);
        }
    }
}

static void dev_virtio_reset_locked(vphone_pci_dev_t *dev, snd_aq_ctx_t **dispose_aq) {
    dev->driver_features = 0; dev->device_feature_sel = dev->driver_feature_sel = 0;
    dev->msix_config_vec = VIRTIO_MSI_NO_VEC;
    dev->device_status = dev->isr_status = 0; dev->queue_sel = 0; dev->msix_pba = 0;
    for (uint32_t i = 0; i < VIRTIO_MAX_Q; i++) {
        dev->vqs[i] = (virtq_t){ .size = VIRTIO_Q_MAX_SZ, .msix_vector = VIRTIO_MSI_NO_VEC };
    }
    if (dev->kind == DEV_KIND_VSOCK) {
        for (int i = 0; i < VSOCK_MAX_CONNS; i++) {
            vsock_conn_t *c = &dev->u.vsock.conns[i];
            if (c->active) {
                if (c->fd >= 0) { close(c->fd); c->fd = -1; }
                free(c->out_buf);
                c->out_buf = NULL;
                c->out_len = c->out_off = c->out_cap = 0U;
                c->pending_shut_wr = false;
                c->connecting = false;
                c->active = false;
            }
        }
    } else if (dev->kind == DEV_KIND_INPUT) {
        dev->u.input.pending_head = dev->u.input.pending_tail = 0U;
    } else if (dev->kind == DEV_KIND_SND) {
        dev->u.snd.streams[0].running = false;
        dev->u.snd.streams[1].running = false;
        if (dev->u.snd.out_aq) {
            if (dispose_aq) {
                dev->u.snd.out_aq->next = *dispose_aq;
                *dispose_aq = dev->u.snd.out_aq;
            }
            dev->u.snd.out_aq = NULL;
        }
        if (dev->u.snd.in_aq) {
            if (dispose_aq) {
                dev->u.snd.in_aq->next = *dispose_aq;
                *dispose_aq = dev->u.snd.in_aq;
            }
            dev->u.snd.in_aq = NULL;
        }
    } else if (dev->kind == DEV_KIND_BALLOON) {
        dev->u.balloon.cfg.actual = 0U;
        dev->u.balloon.inflated_4k_pages = 0ULL;
        dev->u.balloon.reclaimed_16k_pages = 0ULL;
        if (dev->u.balloon.subpage_mask && dev->u.balloon.num_16k_pages) {
            memset(dev->u.balloon.subpage_mask, 0, (size_t)dev->u.balloon.num_16k_pages);
        }
    }
}

static void dev_init_common(vphone_pci_bus_t *bus, uint8_t slot, dev_kind_t kind, uint16_t dev_id,
                            uint16_t sub_id, uint32_t cls, uint32_t bar0, uint32_t bar1,
                            uint32_t spi, uint16_t nq, uint64_t features) {
    vphone_pci_dev_t *dev = &bus->slots[slot];
    memset(dev, 0, sizeof(*dev));
    pthread_mutex_init(&dev->lock, NULL);
    dev->bus = bus; dev->attached = true; dev->kind = kind; dev->fallback_spi = spi;
    dev->vendor_id = VIRTIO_PCI_VENDOR; dev->subsystem_vendor_id = VIRTIO_PCI_VENDOR;
    dev->device_id = dev_id; dev->subsystem_id = sub_id; dev->class_code = cls;
    dev->revision_id = VIRTIO_PCI_REV;
    dev->bar[0] = bar0; dev->bar[1] = bar1; dev->bar_size[0] = BAR0_SIZE; dev->bar_size[1] = BAR1_SIZE;
    uint16_t nvec = (nq + 1U <= NUM_MSIX_VECTORS) ? (uint16_t)(nq + 1U) : (uint16_t)NUM_MSIX_VECTORS;
    dev->msix_nvec = nvec;
    dev->msix_ctrl = nvec - 1U; dev->num_queues = nq; dev->device_features = features;
    for (uint32_t i = 0; i < NUM_MSIX_VECTORS; i++) dev->msix_table[i][3] = 1U;
    dev_virtio_reset_locked(dev, NULL);
}

static bool vq_has_avail(vphone_pci_bus_t *bus, const virtq_t *vq) {
    if (!vq->enable || !vq->size) return false;
    const struct vring_avail *avail = gpa_to_host(bus, vq->ring_addr[VQ_DRIVER], 6ULL + 2ULL * vq->size);
    if (!avail) return false;
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
    return avail->idx != vq->last_avail_idx;
}

static bool vq_pop(vphone_pci_bus_t *bus, virtq_t *vq, uint16_t *out_head, vq_chain_t *out) {
    if (!vq->enable || !vq->size) return false;
    const struct vring_desc *desc_tbl = gpa_to_host(bus, vq->ring_addr[VQ_DESC], 16ULL * vq->size);
    const struct vring_avail *avail = gpa_to_host(bus, vq->ring_addr[VQ_DRIVER], 6ULL + 2ULL * vq->size);
    if (!desc_tbl || !avail) return false;
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
    if (avail->idx == vq->last_avail_idx) return false;
    uint16_t head = avail->ring[vq->last_avail_idx++ % vq->size];
    if (head >= vq->size) return false;
    memset(out, 0, sizeof(*out));
    uint64_t r_total = 0, w_total = 0;
    uint16_t idx = head, limit = vq->size;
    const struct vring_desc *tbl = desc_tbl;
    for (uint32_t steps = 0; steps < VIRTIO_MAX_IOV; steps++) {
        if (idx >= limit) return false;
        struct vring_desc d = tbl[idx];
        if ((d.flags & VRING_F_INDIRECT) && tbl == desc_tbl) {
            uint32_t cnt = d.len / sizeof(struct vring_desc);
            const struct vring_desc *ind = gpa_to_host(bus, d.addr, d.len);
            if (!ind || !cnt) return false;
            tbl = ind; limit = (uint16_t)(cnt > 0xffffU ? 0xffffU : cnt); idx = 0; continue;
        }
        uint8_t *hptr = gpa_to_host(bus, d.addr, d.len);
        if (!hptr && d.len) return false;
        if (d.flags & VRING_F_WRITE) {
            if (out->nw >= VIRTIO_MAX_IOV || w_total + d.len > UINT32_MAX) return false;
            out->w[out->nw++] = (iov_seg_t){hptr, d.len}; w_total += d.len;
        } else {
            if (out->nr >= VIRTIO_MAX_IOV || r_total + d.len > UINT32_MAX) return false;
            out->r[out->nr++] = (iov_seg_t){hptr, d.len}; r_total += d.len;
        }
        if (!(d.flags & VRING_F_NEXT)) {
            out->r_bytes = (uint32_t)r_total;
            out->w_bytes = (uint32_t)w_total;
            *out_head = head;
            return true;
        }
        idx = d.next;
    }
    return false;
}

static void vq_push(vphone_pci_bus_t *bus, virtq_t *vq, uint16_t head, uint32_t wlen, bool *want_irq) {
    struct vring_used *used = gpa_to_host(bus, vq->ring_addr[VQ_DEVICE], 6ULL + 8ULL * vq->size);
    const struct vring_avail *avail = gpa_to_host(bus, vq->ring_addr[VQ_DRIVER], 6ULL + 2ULL * vq->size);
    if (!used) return;
    uint16_t uidx = used->idx;
    used->ring[uidx % vq->size] = (struct vring_used_elem){head, wlen};
    __atomic_thread_fence(__ATOMIC_RELEASE);
    used->idx = (uint16_t)(uidx + 1U);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    if (want_irq && (!avail || !(avail->flags & VRING_AVAIL_NO_INT))) *want_irq = true;
}

static uint32_t iov_copy(const iov_seg_t *segs, uint32_t nseg, uint32_t off,
                         void *buf, uint32_t len, bool to_iov) {
    uint8_t *p = buf; uint32_t copied = 0; uint64_t pos = 0;
    for (uint32_t i = 0; i < nseg && copied < len; i++) {
        uint32_t slen = segs[i].len;
        if (pos + slen <= (uint64_t)off) { pos += slen; continue; }
        uint32_t s_off = ((uint64_t)off > pos) ? (uint32_t)((uint64_t)off - pos) : 0U, chunk = slen - s_off;
        if (chunk > len - copied) chunk = len - copied;
        if (chunk > 0) {
            memcpy(to_iov ? (segs[i].base + s_off) : (p + copied),
                   to_iov ? (p + copied) : (segs[i].base + s_off), chunk);
            copied += chunk;
        }
        pos += slen;
    }
    return copied;
}

/* ---- VirtIO-blk Backend ---- */
static uint8_t blk_io_exact(int fd, uint8_t *buf, uint32_t len, uint64_t off, bool do_write) {
    for (uint32_t done = 0; done < len;) {
        ssize_t n = do_write ? pwrite(fd, buf + done, len - done, (off_t)(off + done))
                             : pread(fd, buf + done, len - done, (off_t)(off + done));
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) return BLK_S_IOERR;
        if (n == 0) { if (!do_write) memset(buf + done, 0, len - done); break; }
        done += (uint32_t)n;
    }
    return BLK_S_OK;
}

static void blk_exec_chain(
    int fd,
    bool read_only,
    uint64_t blk_size,
    uint8_t apple_role,
    const vq_chain_t *chain,
    uint8_t *out_status,
    uint32_t *out_used_len
) {
    if (chain->r_bytes < sizeof(struct virtio_blk_req_hdr) || chain->w_bytes < 1U) {
        *out_status = BLK_S_IOERR;
        *out_used_len = chain->w_bytes >= 1U ? 1U : 0U;
        return;
    }
    struct virtio_blk_req_hdr hdr;
    iov_copy(chain->r, chain->nr, 0U, &hdr, (uint32_t)sizeof(hdr), false);
    uint8_t status = BLK_S_OK; uint32_t data_w = chain->w_bytes - 1U, used_len = 1U;
    if (hdr.type == BLK_T_IN) {
        if (hdr.sector > blk_size / 512ULL || (uint64_t)data_w > blk_size - hdr.sector * 512ULL) {
            status = BLK_S_IOERR;
        } else {
            uint64_t base_off = hdr.sector * 512ULL;
            for (uint32_t i = 0, woff = 0; i < chain->nw && woff < data_w && status == BLK_S_OK; i++) {
                uint32_t chunk = chain->w[i].len;
                if (chunk > data_w - woff) chunk = data_w - woff;
                status = blk_io_exact(fd, chain->w[i].base, chunk, base_off + woff, false);
                woff += chunk;
            }
            used_len = data_w + 1U;
        }
    } else if (hdr.type == BLK_T_OUT) {
        uint64_t data_r = (uint64_t)chain->r_bytes - sizeof(hdr);
        if (read_only || hdr.sector > blk_size / 512ULL || data_r > blk_size - hdr.sector * 512ULL) {
            status = BLK_S_IOERR;
        } else {
            uint64_t base_off = hdr.sector * 512ULL;
            uint32_t skip = (uint32_t)sizeof(hdr), woff = 0;
            for (uint32_t i = 0; i < chain->nr && status == BLK_S_OK; i++) {
                uint32_t slen = chain->r[i].len;
                if (skip >= slen) { skip -= slen; continue; }
                uint32_t chunk = slen - skip;
                status = blk_io_exact(fd, chain->r[i].base + skip, chunk, base_off + woff, true);
                woff += chunk; skip = 0;
            }
        }
    } else if (hdr.type == BLK_T_FLUSH || hdr.type == BLK_T_APPLE_BARRIER) {
        /* Cached disk mode (matching VZDiskImageCachingMode.cached):
         * writes hit host page cache in queue order; fsync on shutdown. */
        status = BLK_S_OK;
    } else if (hdr.type == BLK_T_DISCARD) {
        if (read_only) {
            status = BLK_S_IOERR;
        } else {
            struct { uint64_t sector; uint32_t num_sectors; uint32_t flags; } __attribute__((packed)) seg;
            uint32_t data_r = (chain->r_bytes > sizeof(hdr)) ? (chain->r_bytes - (uint32_t)sizeof(hdr)) : 0U;
            uint64_t total_sectors = blk_size / 512ULL;
            for (uint32_t off = 0; off + sizeof(seg) <= data_r; off += (uint32_t)sizeof(seg)) {
                iov_copy(chain->r, chain->nr, (uint32_t)sizeof(hdr) + off, &seg, (uint32_t)sizeof(seg), false);
                if (seg.sector <= total_sectors && (uint64_t)seg.num_sectors <= total_sectors - seg.sector) {
                    struct fpunchhole ph = {
                        .fp_flags = 0,
                        .reserved = 0,
                        .fp_offset = (off_t)(seg.sector * 512ULL),
                        .fp_length = (off_t)((uint64_t)seg.num_sectors * 512ULL),
                    };
                    (void)fcntl(fd, F_PUNCHHOLE, &ph);
                }
            }
            status = BLK_S_OK;
        }
    } else if (hdr.type == BLK_T_GET_ID) {
        const char *tag = (apple_role == 1U) ? "root"
                        : (apple_role == 2U) ? "util"
                                             : "vphone-blk0";
        char id[20];
        memset(id, 0, sizeof(id));
        snprintf(id, sizeof(id), "%s", tag);
        uint32_t clen = data_w < sizeof(id) ? data_w : (uint32_t)sizeof(id);
        iov_copy(chain->w, chain->nw, 0U, id, clen, true); used_len = clen + 1U;
    } else status = BLK_S_UNSUPP;
    *out_status = status;
    *out_used_len = used_len;
}

#define BLK_BATCH_MAX 32U
typedef struct { uint16_t head; vq_chain_t chain; uint8_t status; uint32_t used_len; } blk_req_t;

static void *blk_worker_main(void *arg) {
    vphone_pci_dev_t *dev = arg;
    blk_req_t batch[BLK_BATCH_MAX];
    while (1) {
        /* Brief adaptive spin before condvar sleep so queue-depth-1 APFS metadata bursts wake in <1 us. */
        bool got = false;
        for (uint32_t spin = 0; spin < 256U; spin++) {
            if (atomic_load_explicit(&dev->u.blk.kicked, memory_order_acquire)) { got = true; break; }
            __asm__ volatile("yield" ::: "memory");
        }
        pthread_mutex_lock(&dev->lock);
        if (!got) {
            while (!atomic_load_explicit(&dev->u.blk.kicked, memory_order_seq_cst) && !dev->u.blk.stop) {
                atomic_store_explicit(&dev->u.blk.sleeping, 1U, memory_order_seq_cst);
                if (atomic_load_explicit(&dev->u.blk.kicked, memory_order_seq_cst) || dev->u.blk.stop) {
                    atomic_store_explicit(&dev->u.blk.sleeping, 0U, memory_order_seq_cst);
                    break;
                }
                pthread_cond_wait(&dev->u.blk.cond, &dev->lock);
                atomic_store_explicit(&dev->u.blk.sleeping, 0U, memory_order_seq_cst);
            }
        }
        if (dev->u.blk.stop) { pthread_mutex_unlock(&dev->lock); break; }
        while (!dev->u.blk.stop) {
            atomic_store_explicit(&dev->u.blk.kicked, 0U, memory_order_seq_cst);
            virtq_t *vq = &dev->vqs[0];
            uint32_t n = 0;
            while (n < BLK_BATCH_MAX && vq_pop(dev->bus, vq, &batch[n].head, &batch[n].chain)) n++;
            if (!n) break;
            int fd = dev->u.blk.fd;
            bool ro = dev->u.blk.read_only;
            uint64_t bsz = dev->u.blk.size_bytes;
            uint8_t role = dev->u.blk.cfg.apple_role;
            pthread_mutex_unlock(&dev->lock);

            for (uint32_t i = 0; i < n; i++)
                blk_exec_chain(fd, ro, bsz, role, &batch[i].chain, &batch[i].status, &batch[i].used_len);

            pending_irq_t irq = {0};
            pthread_mutex_lock(&dev->lock);
            if (!dev->u.blk.stop && dev->vqs[0].enable) {
                bool notify = false;
                for (uint32_t i = 0; i < n; i++) {
                    if (batch[i].chain.w_bytes >= 1U)
                        iov_copy(batch[i].chain.w, batch[i].chain.nw, batch[i].chain.w_bytes - 1U, &batch[i].status, 1U, true);
                    vq_push(dev->bus, &dev->vqs[0], batch[i].head, batch[i].used_len, &notify);
                }
                if (notify) dev_prepare_irq_locked(dev, dev->vqs[0].msix_vector, 1U, &irq);
            }
            pthread_mutex_unlock(&dev->lock);
            if (irq.fire) dispatch_irqs(dev->bus, &irq, 1U);
            pthread_mutex_lock(&dev->lock);
        }
        pthread_mutex_unlock(&dev->lock);
    }
    return NULL;
}

static void blk_wakeup_worker(vphone_pci_dev_t *dev) {
    atomic_store_explicit(&dev->u.blk.kicked, 1U, memory_order_seq_cst);
    if (atomic_load_explicit(&dev->u.blk.sleeping, memory_order_seq_cst)) {
        pthread_mutex_lock(&dev->lock);
        pthread_cond_signal(&dev->u.blk.cond);
        pthread_mutex_unlock(&dev->lock);
    }
}

/* ---- VirtIO-vsock Backend ---- */
static void vsock_close_conn_locked(vsock_conn_t *c) {
    if (c->active && c->fd >= 0) { close(c->fd); c->fd = -1; }
    free(c->out_buf);
    c->out_buf = NULL;
    c->out_len = c->out_off = c->out_cap = 0U;
    c->pending_shut_wr = false;
    c->active = false;
}

static bool vsock_enqueue_out_locked(vsock_conn_t *c, const uint8_t *data, uint32_t len) {
    if (!len) return true;
    uint32_t pending = c->out_len - c->out_off;
    if (pending == 0U) {
        c->out_off = c->out_len = 0U;
    } else if (c->out_off > 0U && c->out_len + len > c->out_cap) {
        memmove(c->out_buf, c->out_buf + c->out_off, pending);
        c->out_off = 0U;
        c->out_len = pending;
    }
    if (pending + len > VSOCK_OUT_MAX_CAP) return false;
    if (c->out_len + len > c->out_cap) {
        uint32_t ncap = c->out_cap ? c->out_cap * 2U : 16384U;
        while (ncap < c->out_len + len) {
            if (ncap >= VSOCK_OUT_MAX_CAP) { ncap = VSOCK_OUT_MAX_CAP; break; }
            ncap *= 2U;
        }
        if (ncap < c->out_len + len) return false;
        uint8_t *nb = realloc(c->out_buf, ncap);
        if (!nb) return false;
        c->out_buf = nb;
        c->out_cap = ncap;
    }
    memcpy(c->out_buf + c->out_len, data, len);
    c->out_len += len;
    return true;
}

static bool vsock_flush_out_locked(vsock_conn_t *c) {
    while (c->fd >= 0 && c->out_off < c->out_len) {
        ssize_t w = write(c->fd, c->out_buf + c->out_off, c->out_len - c->out_off);
        if (w > 0) {
            c->out_off += (uint32_t)w;
        } else if (w < 0 && errno == EINTR) {
            continue;
        } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            return true;
        } else {
            return false;
        }
    }
    if (c->out_off >= c->out_len) {
        c->out_off = c->out_len = 0U;
        if (c->pending_shut_wr && c->fd >= 0) {
            c->pending_shut_wr = false;
            shutdown(c->fd, SHUT_WR);
        }
    }
    return true;
}

static void vsock_send_reply_locked(vphone_pci_dev_t *dev, uint64_t sc, uint64_t dc, uint32_t sp,
                                    uint32_t dp, uint16_t op, uint32_t flags, uint32_t fwd,
                                    const void *payload, uint32_t len, pending_irq_t *irqs, uint32_t *nirq,
                                    uint32_t max_irqs) {
    virtq_t *rxq = &dev->vqs[0]; uint16_t head = 0; vq_chain_t chain;
    if (!vq_pop(dev->bus, rxq, &head, &chain)) return;
    struct virtio_vsock_hdr rhdr = { sc, dc, sp, dp, len, VSOCK_STREAM, op, flags, VSOCK_BUF_ALLOC, fwd };
    uint32_t total = (uint32_t)sizeof(rhdr) + len;
    if (chain.w_bytes < total) { vq_push(dev->bus, rxq, head, 0U, NULL); return; }
    iov_copy(chain.w, chain.nw, 0U, &rhdr, (uint32_t)sizeof(rhdr), true);
    if (len > 0 && payload) iov_copy(chain.w, chain.nw, (uint32_t)sizeof(rhdr), (void *)(uintptr_t)payload, len, true);
    bool notify = false;
    vq_push(dev->bus, rxq, head, total, &notify);
    if (notify && *nirq < max_irqs) {
        pending_irq_t irq = {0}; dev_prepare_irq_locked(dev, rxq->msix_vector, 1U, &irq);
        if (irq.fire) irqs[(*nirq)++] = irq;
    }
}

static void vsock_wakeup_worker(vphone_pci_dev_t *dev) {
    if (dev->u.vsock.wakeup_pipe[1] >= 0) {
        uint8_t b = 1; ssize_t ignored = write(dev->u.vsock.wakeup_pipe[1], &b, 1); (void)ignored;
    }
}

static uint64_t vsock_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

static void *vsock_worker_main(void *arg) {
    vphone_pci_dev_t *dev = arg; uint8_t buf[4096];
    while (1) {
        struct pollfd pfds[VSOCK_MAX_CONNS + VSOCK_MAX_LISTENERS + 2];
        int conn_idx[VSOCK_MAX_CONNS + VSOCK_MAX_LISTENERS + 2];
        nfds_t nfds = 0;
        pending_irq_t timeout_irqs[VSOCK_MAX_CONNS]; uint32_t timeout_nirq = 0;
        pthread_mutex_lock(&dev->lock);
        if (dev->u.vsock.stop) { pthread_mutex_unlock(&dev->lock); break; }
        pfds[nfds] = (struct pollfd){ .fd = dev->u.vsock.wakeup_pipe[0], .events = POLLIN }; conn_idx[nfds++] = -1;
        bool rx_ready = (dev->device_status & 0x04U) && dev->vqs[0].enable && dev->vqs[1].enable &&
                        vq_has_avail(dev->bus, &dev->vqs[0]);
        uint64_t now_ms = vsock_now_ms();
        /* Time out stale connecting handshakes so host clients never block for 120s on a dropped early REQ. */
        for (int i = 0; i < VSOCK_MAX_CONNS; i++) {
            vsock_conn_t *c = &dev->u.vsock.conns[i];
            if (c->active && c->connecting && !c->is_loopback &&
                c->connect_ms > 0ULL && now_ms - c->connect_ms >= 2000ULL) {
                if (rx_ready && timeout_nirq < VSOCK_MAX_CONNS) {
                    vsock_send_reply_locked(dev, c->peer_cid, c->local_cid, c->peer_port, c->local_port,
                                            VSOCK_OP_RST, 0U, c->rx_cnt, NULL, 0U,
                                            timeout_irqs, &timeout_nirq, VSOCK_MAX_CONNS);
                }
                vsock_close_conn_locked(c);
            }
        }
        /* Always poll listeners so connections arriving before guest DRIVER_OK get rejected immediately instead of hanging in backlog. */
        for (int li = 0; li < VSOCK_MAX_LISTENERS; li++) {
            if (dev->u.vsock.listeners[li].active && dev->u.vsock.listeners[li].listen_fd >= 0) {
                pfds[nfds] = (struct pollfd){ .fd = dev->u.vsock.listeners[li].listen_fd, .events = POLLIN };
                conn_idx[nfds++] = -2 - li;
            }
        }
        for (int i = 0; i < VSOCK_MAX_CONNS; i++) {
            vsock_conn_t *c = &dev->u.vsock.conns[i];
            if (!c->active || c->is_loopback || c->connecting || c->fd < 0) continue;
            short ev = 0;
            if (rx_ready) {
                bool has_credit = (c->peer_buf_alloc == 0U) ||
                                  ((uint32_t)(c->tx_cnt - c->peer_fwd_cnt) < c->peer_buf_alloc);
                if (has_credit) ev |= POLLIN;
            }
            if (c->out_len > c->out_off) ev |= POLLOUT;
            if (ev) {
                pfds[nfds] = (struct pollfd){ .fd = c->fd, .events = ev };
                conn_idx[nfds++] = i;
            }
        }
        pthread_mutex_unlock(&dev->lock);
        if (timeout_nirq > 0U) dispatch_irqs(dev->bus, timeout_irqs, timeout_nirq);
        if (poll(pfds, nfds, 100) <= 0) continue;
        if (pfds[0].revents & POLLIN) { uint8_t d[32]; while (read(dev->u.vsock.wakeup_pipe[0], d, sizeof(d)) > 0) {} }
        pending_irq_t irqs[VSOCK_MAX_CONNS * 2]; uint32_t nirq = 0;
        const uint32_t max_irqs = VSOCK_MAX_CONNS * 2;
        pthread_mutex_lock(&dev->lock);
        for (nfds_t p = 1; p < nfds; p++) {
            if (!(pfds[p].revents & (POLLIN | POLLOUT | POLLHUP | POLLERR))) continue;
            if (conn_idx[p] <= -2) {
                int li = -(conn_idx[p] + 2);
                if (li < 0 || li >= VSOCK_MAX_LISTENERS) continue;
                vsock_listener_t *ls = &dev->u.vsock.listeners[li];
                if (!ls->active || ls->listen_fd < 0) continue;
                int cfd = accept(ls->listen_fd, NULL, NULL);
                if (cfd >= 0) {
                    uint32_t gport = ls->guest_port;
                    int fl = fcntl(cfd, F_GETFL, 0); if (fl >= 0) fcntl(cfd, F_SETFL, fl | O_NONBLOCK);
                    int nosig = 1; setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
                    if ((dev->device_status & 0x04U) && dev->vqs[0].enable && dev->vqs[1].enable) {
                        for (int wait_ms = 0; wait_ms < 50 && !dev->u.vsock.stop && !vq_has_avail(dev->bus, &dev->vqs[0]); wait_ms += 2) {
                            pthread_mutex_unlock(&dev->lock);
                            usleep(2000);
                            pthread_mutex_lock(&dev->lock);
                        }
                    }
                    vsock_conn_t *nc = NULL;
                    bool guest_ready = !dev->u.vsock.stop && (dev->device_status & 0x04U) &&
                                       dev->vqs[0].enable && dev->vqs[1].enable &&
                                       vq_has_avail(dev->bus, &dev->vqs[0]);
                    if (guest_ready) {
                        for (int i = 0; i < VSOCK_MAX_CONNS; i++) if (!dev->u.vsock.conns[i].active) { nc = &dev->u.vsock.conns[i]; break; }
                    }
                    if (nc) {
                        uint32_t hport = 40000U + (dev->u.vsock.next_host_port++ & 0x3fffU);
                        *nc = (vsock_conn_t){ .active = true, .connecting = true, .fd = cfd,
                                              .local_cid = dev->u.vsock.cfg.guest_cid, .peer_cid = 2ULL,
                                              .connect_ms = vsock_now_ms(),
                                              .local_port = gport, .peer_port = hport };
                        vsock_send_reply_locked(dev, 2ULL, nc->local_cid, hport, nc->local_port,
                                                VSOCK_OP_REQ, 0U, 0U, NULL, 0U, irqs, &nirq, max_irqs);
                    } else close(cfd);
                }
                continue;
            }
            vsock_conn_t *c = &dev->u.vsock.conns[conn_idx[p]];
            if (!c->active || c->connecting || c->fd < 0) continue;
            if ((pfds[p].revents & POLLOUT) && c->out_len > c->out_off) {
                if (!vsock_flush_out_locked(c)) {
                    vsock_send_reply_locked(dev, c->peer_cid, c->local_cid, c->peer_port, c->local_port,
                                            VSOCK_OP_RST, 0U, c->rx_cnt, NULL, 0U, irqs, &nirq, max_irqs);
                    vsock_close_conn_locked(c);
                    continue;
                }
            }
            if ((pfds[p].revents & (POLLIN | POLLHUP | POLLERR)) && vq_has_avail(dev->bus, &dev->vqs[0])) {
                size_t want = sizeof(buf);
                if (c->peer_buf_alloc > 0U) {
                    uint32_t inflight = (uint32_t)(c->tx_cnt - c->peer_fwd_cnt);
                    if (inflight >= c->peer_buf_alloc) continue;
                    uint32_t avail = c->peer_buf_alloc - inflight;
                    if (avail < want) want = avail;
                }
                ssize_t n = read(c->fd, buf, want);
                if (n > 0) {
                    c->tx_cnt += (uint32_t)n;
                    vsock_send_reply_locked(dev, c->peer_cid, c->local_cid, c->peer_port, c->local_port,
                                            VSOCK_OP_RW, 0U, c->rx_cnt, buf, (uint32_t)n, irqs, &nirq, max_irqs);
                } else if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
                    vsock_send_reply_locked(dev, c->peer_cid, c->local_cid, c->peer_port, c->local_port,
                                            (n == 0) ? VSOCK_OP_SHUT : VSOCK_OP_RST, (n == 0) ? 3U : 0U,
                                            c->rx_cnt, NULL, 0U, irqs, &nirq, max_irqs);
                    vsock_close_conn_locked(c);
                }
            }
        }
        pthread_mutex_unlock(&dev->lock);
        dispatch_irqs(dev->bus, irqs, nirq);
    }
    return NULL;
}

static void vsock_handle_tx_locked(vphone_pci_dev_t *dev, pending_irq_t *irqs, uint32_t *nirq, uint32_t max_irqs) {
    virtq_t *txq = &dev->vqs[1]; uint16_t head = 0; vq_chain_t chain; bool notify_tx = false;
    while (vq_pop(dev->bus, txq, &head, &chain)) {
        if (chain.r_bytes < sizeof(struct virtio_vsock_hdr)) { vq_push(dev->bus, txq, head, 0U, &notify_tx); continue; }
        struct virtio_vsock_hdr hdr;
        iov_copy(chain.r, chain.nr, 0U, &hdr, (uint32_t)sizeof(hdr), false);
        uint32_t pavail = chain.r_bytes - (uint32_t)sizeof(hdr), plen = hdr.len < pavail ? hdr.len : pavail;
        vsock_conn_t *c = NULL;
        for (int i = 0; i < VSOCK_MAX_CONNS; i++) {
            vsock_conn_t *it = &dev->u.vsock.conns[i];
            if (it->active && it->local_port == hdr.src_port && it->peer_port == hdr.dst_port) { c = it; break; }
        }
        if (hdr.op == VSOCK_OP_REQ) {
            if (c) vsock_close_conn_locked(c);
            for (int i = 0; i < VSOCK_MAX_CONNS && !c; i++) if (!dev->u.vsock.conns[i].active) c = &dev->u.vsock.conns[i];
            bool ok = false;
            if (c && hdr.dst_cid == hdr.src_cid) {
                *c = (vsock_conn_t){ .active = true, .fd = -1, .is_loopback = true,
                                     .local_cid = hdr.src_cid, .peer_cid = hdr.dst_cid,
                                     .local_port = hdr.src_port, .peer_port = hdr.dst_port,
                                     .peer_buf_alloc = hdr.buf_alloc, .peer_fwd_cnt = hdr.fwd_cnt };
                ok = true;
            }
            vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                    ok ? VSOCK_OP_RESP : VSOCK_OP_RST, 0U, 0U, NULL, 0U, irqs, nirq, max_irqs);
        } else if (hdr.op == VSOCK_OP_RESP && c) {
            c->connecting = false; c->peer_buf_alloc = hdr.buf_alloc; c->peer_fwd_cnt = hdr.fwd_cnt;
            vsock_wakeup_worker(dev);
        } else if (hdr.op == VSOCK_OP_RW && c && plen > 0) {
            if (plen > (1U << 20)) plen = (1U << 20);
            uint8_t sbuf[4096], *tmp = (plen <= sizeof(sbuf)) ? sbuf : malloc(plen);
            if (tmp) {
                iov_copy(chain.r, chain.nr, (uint32_t)sizeof(hdr), tmp, plen, false);
                c->rx_cnt += plen;
                uint32_t cur_rx = c->rx_cnt;
                bool send_cred = false;
                if (!c->is_loopback && cur_rx - c->last_cred_rx >= 32768U) {
                    c->last_cred_rx = cur_rx;
                    send_cred = true;
                }
                if (c->is_loopback) {
                    vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                            VSOCK_OP_RW, 0U, cur_rx, tmp, plen, irqs, nirq, max_irqs);
                } else if (c->fd >= 0) {
                    uint32_t written = 0U;
                    bool fatal = false;
                    if (c->out_len == c->out_off) {
                        while (written < plen) {
                            ssize_t w = write(c->fd, tmp + written, plen - written);
                            if (w > 0) { written += (uint32_t)w; continue; }
                            if (w < 0 && errno == EINTR) continue;
                            if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
                            fatal = true;
                            break;
                        }
                    }
                    if (!fatal && written < plen) {
                        if (!vsock_enqueue_out_locked(c, tmp + written, plen - written)) {
                            fatal = true;
                        } else {
                            vsock_wakeup_worker(dev);
                        }
                    }
                    if (fatal) {
                        vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                                VSOCK_OP_RST, 0U, cur_rx, NULL, 0U, irqs, nirq, max_irqs);
                        vsock_close_conn_locked(c);
                    } else if (send_cred && !dev->u.vsock.stop && dev->vqs[0].enable) {
                        vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                                VSOCK_OP_CRED_UPD, 0U, cur_rx, NULL, 0U, irqs, nirq, max_irqs);
                    }
                }
                if (tmp != sbuf) free(tmp);
            }
        } else if (hdr.op == VSOCK_OP_CRED_UPD && c) {
            c->peer_buf_alloc = hdr.buf_alloc; c->peer_fwd_cnt = hdr.fwd_cnt;
            vsock_wakeup_worker(dev);
        } else if (hdr.op == VSOCK_OP_CRED_REQ && c) {
            vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                    VSOCK_OP_CRED_UPD, 0U, c->rx_cnt, NULL, 0U, irqs, nirq, max_irqs);
        } else if (hdr.op == VSOCK_OP_SHUT && c) {
            c->shutdown_flags |= hdr.flags;
            if (c->fd >= 0 && (hdr.flags & 2U)) {
                if (c->out_len > c->out_off) { c->pending_shut_wr = true; vsock_wakeup_worker(dev); }
                else shutdown(c->fd, SHUT_WR);
            }
            if ((c->shutdown_flags & 3U) == 3U && c->out_len == c->out_off) {
                vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                        VSOCK_OP_RST, 0U, c->rx_cnt, NULL, 0U, irqs, nirq, max_irqs);
                vsock_close_conn_locked(c);
            }
        } else if (hdr.op == VSOCK_OP_RST && c) vsock_close_conn_locked(c);
        if (txq->enable) vq_push(dev->bus, txq, head, 0U, &notify_tx);
    }
    if (notify_tx && *nirq < max_irqs) {
        pending_irq_t irq = {0}; dev_prepare_irq_locked(dev, txq->msix_vector, 1U, &irq);
        if (irq.fire) irqs[(*nirq)++] = irq;
    }
}

/* ---- VirtIO-net Backend ---- */
static void net_wakeup_worker(vphone_pci_dev_t *dev) {
    if (dev->u.net.wakeup_pipe[1] >= 0) {
        uint8_t b = 1; ssize_t ignored = write(dev->u.net.wakeup_pipe[1], &b, 1); (void)ignored;
    }
}

static void *net_worker_main(void *arg) {
    vphone_pci_dev_t *dev = arg;
    uint8_t *rxbuf = malloc(65536U);
    if (!rxbuf) return NULL;
    while (1) {
        struct pollfd pfds[2];
        nfds_t nfds = 0;
        pthread_mutex_lock(&dev->lock);
        if (dev->u.net.stop) { pthread_mutex_unlock(&dev->lock); break; }
        pfds[nfds++] = (struct pollfd){ .fd = dev->u.net.wakeup_pipe[0], .events = POLLIN };
        if (dev->u.net.dgram_fd >= 0 && (dev->device_status & 0x04U) &&
            dev->vqs[0].enable && vq_has_avail(dev->bus, &dev->vqs[0])) {
            pfds[nfds++] = (struct pollfd){ .fd = dev->u.net.dgram_fd, .events = POLLIN };
        }
        pthread_mutex_unlock(&dev->lock);
        if (poll(pfds, nfds, 100) <= 0) continue;
        if (pfds[0].revents & POLLIN) {
            uint8_t drain[32];
            while (read(dev->u.net.wakeup_pipe[0], drain, sizeof(drain)) > 0) {}
        }
        if (nfds > 1 && (pfds[1].revents & POLLIN)) {
            pending_irq_t irq = {0};
            bool notify = false;
            pthread_mutex_lock(&dev->lock);
            while (!dev->u.net.stop && dev->u.net.dgram_fd >= 0 && (dev->device_status & 0x04U) &&
                   dev->vqs[0].enable && vq_has_avail(dev->bus, &dev->vqs[0])) {
                ssize_t n = recv(dev->u.net.dgram_fd, rxbuf, 65536U, MSG_DONTWAIT);
                if (n <= 0) break;
                if (!(dev->u.net.cfg.status & NET_S_LINK_UP)) continue;
                uint32_t flen = (uint32_t)n;
                bool mrg = (dev->driver_features & VIRTIO_NET_F_MRG_RXBUF) != 0ULL;
                uint16_t head = 0; vq_chain_t chain;
                if (!vq_pop(dev->bus, &dev->vqs[0], &head, &chain)) break;
                struct virtio_net_hdr_v1 hdr;
                memset(&hdr, 0, sizeof(hdr));
                uint32_t hlen = (uint32_t)sizeof(hdr);
                if (chain.w_bytes >= hlen + flen) {
                    if (mrg) hdr.num_buffers = 1U;
                    iov_copy(chain.w, chain.nw, 0U, &hdr, hlen, true);
                    iov_copy(chain.w, chain.nw, hlen, rxbuf, flen, true);
                    vq_push(dev->bus, &dev->vqs[0], head, hlen + flen, &notify);
                    dev->u.net.rx_packets++;
                } else if (mrg && chain.w_bytes >= hlen) {
                    uint16_t heads[32]; vq_chain_t chains[32];
                    uint32_t nbuf = 0, cap = 0;
                    heads[nbuf] = head; chains[nbuf] = chain; cap += chain.w_bytes; nbuf++;
                    while (cap < hlen + flen && nbuf < 32U &&
                           vq_pop(dev->bus, &dev->vqs[0], &heads[nbuf], &chains[nbuf])) {
                        cap += chains[nbuf].w_bytes;
                        nbuf++;
                    }
                    if (cap >= hlen + flen) {
                        hdr.num_buffers = (uint16_t)nbuf;
                        iov_copy(chains[0].w, chains[0].nw, 0U, &hdr, hlen, true);
                        uint32_t foff = 0;
                        for (uint32_t b = 0; b < nbuf; b++) {
                            uint32_t boff = (b == 0U) ? hlen : 0U;
                            uint32_t space = chains[b].w_bytes - boff;
                            uint32_t chunk = (flen - foff < space) ? (flen - foff) : space;
                            if (chunk > 0U) {
                                iov_copy(chains[b].w, chains[b].nw, boff, rxbuf + foff, chunk, true);
                                foff += chunk;
                            }
                            vq_push(dev->bus, &dev->vqs[0], heads[b], boff + chunk, &notify);
                        }
                        dev->u.net.rx_packets++;
                    } else {
                        for (uint32_t b = 0; b < nbuf; b++) vq_push(dev->bus, &dev->vqs[0], heads[b], 0U, &notify);
                    }
                } else {
                    vq_push(dev->bus, &dev->vqs[0], head, 0U, &notify);
                }
            }
            if (notify) dev_prepare_irq_locked(dev, dev->vqs[0].msix_vector, 1U, &irq);
            pthread_mutex_unlock(&dev->lock);
            dispatch_irqs(dev->bus, &irq, 1U);
        }
    }
    free(rxbuf);
    return NULL;
}

static void net_handle_tx_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *txq = &dev->vqs[1]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    uint8_t sbuf[4096];
    while (vq_pop(dev->bus, txq, &head, &chain)) {
        dev->u.net.tx_packets++;
        if ((dev->u.net.cfg.status & NET_S_LINK_UP) &&
            dev->u.net.dgram_fd >= 0 && chain.r_bytes > sizeof(struct virtio_net_hdr_v1)) {
            uint32_t flen = chain.r_bytes - (uint32_t)sizeof(struct virtio_net_hdr_v1);
            if (flen <= 65536U) {
                uint8_t *frame = (flen <= sizeof(sbuf)) ? sbuf : malloc(flen);
                if (frame) {
                    iov_copy(chain.r, chain.nr, (uint32_t)sizeof(struct virtio_net_hdr_v1), frame, flen, false);
                    ssize_t ignored = send(dev->u.net.dgram_fd, frame, flen, MSG_DONTWAIT);
                    (void)ignored;
                    if (frame != sbuf) free(frame);
                }
            }
        }
        vq_push(dev->bus, txq, head, 0U, &notify);
    }
    if (notify) dev_prepare_irq_locked(dev, txq->msix_vector, 1U, irq);
}

/* ---- VirtIO-rng Backend ---- */
static void rng_handle_queue_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *vq = &dev->vqs[0]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vq_pop(dev->bus, vq, &head, &chain)) {
        for (uint32_t i = 0; i < chain.nw; i++) {
            if (chain.w[i].base && chain.w[i].len > 0U) arc4random_buf(chain.w[i].base, chain.w[i].len);
        }
        vq_push(dev->bus, vq, head, chain.w_bytes, &notify);
    }
    if (notify) dev_prepare_irq_locked(dev, vq->msix_vector, 1U, irq);
}

/* ---- VirtIO-input Backend (Touch & Keyboard) ---- */
static void input_refresh_cfg_locked(vphone_pci_dev_t *dev) {
    struct virtio_input_config *c = &dev->u.input.cfg;
    bool touch = dev->u.input.is_touch;
    c->size = 0U;
    memset(&c->u, 0, sizeof(c->u));
    switch (c->select) {
    case INPUT_CFG_ID_NAME: {
        const char *name = touch ? "vphone VirtIO Touch" : "vphone VirtIO Keyboard";
        size_t len = strlen(name);
        memcpy(c->u.string, name, len);
        c->size = (uint8_t)len;
        break;
    }
    case INPUT_CFG_ID_SERIAL: {
        const char *ser = touch ? "vphone-touch-0" : "vphone-kbd-0";
        size_t len = strlen(ser);
        memcpy(c->u.string, ser, len);
        c->size = (uint8_t)len;
        break;
    }
    case INPUT_CFG_ID_DEVIDS:
        c->u.ids = (struct virtio_input_devids){ .bustype = 0x06U, .vendor = VIRTIO_PCI_VENDOR,
                                                 .product = touch ? 0x0002U : 0x0001U, .version = 0x0001U };
        c->size = (uint8_t)sizeof(c->u.ids);
        break;
    case INPUT_CFG_PROP_BITS:
        if (touch) {
            c->u.bitmap[0] = (uint8_t)(1U << INPUT_PROP_DIRECT);
            c->size = 1U;
        }
        break;
    case INPUT_CFG_EV_BITS:
        if (c->subsel == EV_SYN) {
            c->u.bitmap[0] = (uint8_t)(1U << SYN_REPORT);
            c->size = 1U;
        } else if (c->subsel == EV_KEY) {
            if (touch) {
                c->u.bitmap[BTN_TOUCH / 8U] = (uint8_t)(1U << (BTN_TOUCH % 8U));
                c->size = (uint8_t)((BTN_TOUCH / 8U) + 1U);
            } else {
                c->u.bitmap[0] = 0xfeU;
                memset(c->u.bitmap + 1, 0xff, 30);
                c->u.bitmap[31] = 0x01U;
                c->size = 32U;
            }
        } else if (c->subsel == EV_ABS && touch) {
            c->u.bitmap[0] = (uint8_t)((1U << ABS_X) | (1U << ABS_Y));
            c->size = 1U;
        }
        break;
    case INPUT_CFG_ABS_INFO:
        if (touch && (c->subsel == ABS_X || c->subsel == ABS_Y)) {
            c->u.abs = (struct virtio_input_absinfo){ .min = 0U, .max = 32767U };
            c->size = (uint8_t)sizeof(c->u.abs);
        }
        break;
    default:
        break;
    }
}

static void input_cfg_write_locked(vphone_pci_dev_t *dev, uint32_t coff, uint32_t sz, uint64_t val) {
    bool changed = false;
    for (uint32_t i = 0; i < sz; i++) {
        uint8_t b = (uint8_t)(val >> (i * 8U));
        if (coff + i == 0U) { dev->u.input.cfg.select = b; changed = true; }
        else if (coff + i == 1U) { dev->u.input.cfg.subsel = b; changed = true; }
    }
    if (changed) input_refresh_cfg_locked(dev);
}

static void input_drain_events_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    if (!(dev->device_status & 0x04U) || !dev->vqs[0].enable) return;
    virtq_t *evq = &dev->vqs[0];
    bool notify = false;
    while (dev->u.input.pending_head != dev->u.input.pending_tail) {
        uint16_t head = 0; vq_chain_t chain;
        if (!vq_pop(dev->bus, evq, &head, &chain)) break;
        struct virtio_input_event ev = dev->u.input.pending[dev->u.input.pending_head % INPUT_PENDING_MAX];
        dev->u.input.pending_head++;
        uint32_t wlen = 0U;
        if (chain.w_bytes >= sizeof(ev)) {
            iov_copy(chain.w, chain.nw, 0U, &ev, (uint32_t)sizeof(ev), true);
            wlen = (uint32_t)sizeof(ev);
        }
        vq_push(dev->bus, evq, head, wlen, &notify);
    }
    if (notify) dev_prepare_irq_locked(dev, evq->msix_vector, 1U, irq);
}

static void input_handle_statusq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *stq = &dev->vqs[1]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vq_pop(dev->bus, stq, &head, &chain)) vq_push(dev->bus, stq, head, 0U, &notify);
    if (notify) dev_prepare_irq_locked(dev, stq->msix_vector, 1U, irq);
}

static void input_push_events(vphone_pci_bus_t *bus, uint8_t slot,
                              const struct virtio_input_event *evs, uint32_t n) {
    if (!bus || slot >= MAX_PCI_SLOTS || !evs || n == 0U) return;
    vphone_pci_dev_t *dev = &bus->slots[slot];
    if (!dev->attached || dev->kind != DEV_KIND_INPUT) return;
    pending_irq_t irq = {0};
    pthread_mutex_lock(&dev->lock);
    for (uint32_t i = 0; i < n; i++) {
        if ((dev->u.input.pending_tail - dev->u.input.pending_head) >= INPUT_PENDING_MAX) {
            dev->u.input.pending_head++;
        }
        dev->u.input.pending[dev->u.input.pending_tail % INPUT_PENDING_MAX] = evs[i];
        dev->u.input.pending_tail++;
    }
    input_drain_events_locked(dev, &irq);
    pthread_mutex_unlock(&dev->lock);
    dispatch_irqs(bus, &irq, 1U);
}

/* ---- VirtIO-snd Backend (AudioToolbox AudioQueue) ---- */
static const double k_snd_rates[14] = {
    5512.0, 8000.0, 11025.0, 16000.0, 22050.0, 32000.0, 44100.0,
    48000.0, 64000.0, 88200.0, 96000.0, 176400.0, 192000.0, 384000.0,
};

static void snd_aq_callback(void *user_data, AudioQueueRef aq, AudioQueueBufferRef buf) {
    (void)aq;
    snd_aq_ctx_t *ctx = user_data;
    uintptr_t idx = (uintptr_t)buf->mUserData;
    if (ctx && idx < SND_AQ_BUFS) {
        atomic_fetch_or_explicit(&ctx->free_mask, (uint32_t)(1U << idx), memory_order_release);
    }
}

static void snd_aq_dispose_list(snd_aq_ctx_t *list) {
    while (list) {
        snd_aq_ctx_t *next = list->next;
        if (list->aq) {
            AudioQueueStop(list->aq, true);
            AudioQueueDispose(list->aq, true);
        }
        free(list);
        list = next;
    }
}

static snd_aq_ctx_t *snd_aq_open(uint8_t format, uint8_t rate_idx, uint8_t channels) {
    double srate = (rate_idx < 14U) ? k_snd_rates[rate_idx] : 48000.0;
    uint32_t ch = (channels >= 1U && channels <= 2U) ? channels : 2U;
    uint32_t bits = 16U;
    bool is_float = false;
    if (format == SND_PCM_FMT_FLOAT) { bits = 32U; is_float = true; }
    else if (format == SND_PCM_FMT_S32) { bits = 32U; }

    AudioStreamBasicDescription desc;
    memset(&desc, 0, sizeof(desc));
    desc.mSampleRate       = srate;
    desc.mFormatID         = kAudioFormatLinearPCM;
    desc.mFormatFlags      = is_float
        ? (kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked)
        : (kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked);
    desc.mBitsPerChannel   = bits;
    desc.mChannelsPerFrame = ch;
    desc.mFramesPerPacket  = 1U;
    desc.mBytesPerFrame    = (bits / 8U) * ch;
    desc.mBytesPerPacket   = desc.mBytesPerFrame;

    snd_aq_ctx_t *ctx = calloc(1, sizeof(*ctx));
    if (!ctx) return NULL;
    if (AudioQueueNewOutput(&desc, snd_aq_callback, ctx, NULL, NULL, 0U, &ctx->aq) != noErr || !ctx->aq) {
        free(ctx);
        return NULL;
    }
    for (uint32_t i = 0; i < SND_AQ_BUFS; i++) {
        if (AudioQueueAllocateBuffer(ctx->aq, SND_AQ_BUF_SZ, &ctx->bufs[i]) != noErr) {
            AudioQueueDispose(ctx->aq, true);
            free(ctx);
            return NULL;
        }
        ctx->bufs[i]->mUserData = (void *)(uintptr_t)i;
    }
    atomic_store_explicit(&ctx->free_mask, (1U << SND_AQ_BUFS) - 1U, memory_order_relaxed);
    if (AudioQueueStart(ctx->aq, NULL) != noErr) {
        AudioQueueDispose(ctx->aq, true);
        free(ctx);
        return NULL;
    }
    return ctx;
}

static void snd_aq_enqueue_chain(snd_aq_ctx_t *ctx, const vq_chain_t *chain, uint32_t start_off, uint32_t pcm_len) {
    if (!ctx || !ctx->aq || pcm_len == 0U) return;
    uint32_t off = 0U;
    while (off < pcm_len) {
        uint32_t mask = atomic_load_explicit(&ctx->free_mask, memory_order_acquire);
        uint32_t idx = 0U;
        bool got = false;
        while (mask != 0U) {
            idx = (uint32_t)__builtin_ctz(mask);
            uint32_t desired = mask & ~(1U << idx);
            if (atomic_compare_exchange_weak_explicit(&ctx->free_mask, &mask, desired,
                                                      memory_order_acq_rel, memory_order_acquire)) {
                got = true;
                break;
            }
        }
        if (!got) break; /* Drop overflow audio gracefully without blocking vCPU */
        uint32_t chunk = (pcm_len - off < SND_AQ_BUF_SZ) ? (pcm_len - off) : SND_AQ_BUF_SZ;
        AudioQueueBufferRef buf = ctx->bufs[idx];
        iov_copy(chain->r, chain->nr, start_off + off, buf->mAudioData, chunk, false);
        buf->mAudioDataByteSize = chunk;
        if (AudioQueueEnqueueBuffer(ctx->aq, buf, 0U, NULL) != noErr) {
            atomic_fetch_or_explicit(&ctx->free_mask, (uint32_t)(1U << idx), memory_order_release);
            break;
        }
        off += chunk;
    }
}

static void snd_aq_in_callback(void *user_data, AudioQueueRef aq, AudioQueueBufferRef buf,
                               const AudioTimeStamp *inStartTime, UInt32 inNumPackets,
                               const AudioStreamPacketDescription *inPacketDesc) {
    (void)inStartTime; (void)inNumPackets; (void)inPacketDesc;
    snd_aq_ctx_t *ctx = user_data;
    if (!ctx || !buf) return;
    uint32_t n = buf->mAudioDataByteSize;
    if (n > 0U && ctx->cap_lock && ctx->cap_ring && ctx->cap_head && ctx->cap_tail && ctx->cap_count) {
        const uint8_t *src = (const uint8_t *)buf->mAudioData;
        pthread_mutex_lock(ctx->cap_lock);
        for (uint32_t i = 0; i < n; i++) {
            if (*ctx->cap_count >= SND_CAP_RING_SZ) {
                *ctx->cap_head = (*ctx->cap_head + 1U) % SND_CAP_RING_SZ;
                (*ctx->cap_count)--;
            }
            ctx->cap_ring[*ctx->cap_tail] = src[i];
            *ctx->cap_tail = (*ctx->cap_tail + 1U) % SND_CAP_RING_SZ;
            (*ctx->cap_count)++;
        }
        pthread_mutex_unlock(ctx->cap_lock);
    }
    AudioQueueEnqueueBuffer(aq, buf, 0U, NULL);
}

static snd_aq_ctx_t *snd_aq_open_input(uint8_t format, uint8_t rate_idx, uint8_t channels, vphone_pci_dev_t *dev) {
    double srate = (rate_idx < 14U) ? k_snd_rates[rate_idx] : 48000.0;
    uint32_t ch = (channels >= 1U && channels <= 2U) ? channels : 2U;
    uint32_t bits = 16U;
    bool is_float = false;
    if (format == SND_PCM_FMT_FLOAT) { bits = 32U; is_float = true; }
    else if (format == SND_PCM_FMT_S32) { bits = 32U; }

    AudioStreamBasicDescription desc;
    memset(&desc, 0, sizeof(desc));
    desc.mSampleRate       = srate;
    desc.mFormatID         = kAudioFormatLinearPCM;
    desc.mFormatFlags      = is_float
        ? (kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked)
        : (kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked);
    desc.mBitsPerChannel   = bits;
    desc.mChannelsPerFrame = ch;
    desc.mFramesPerPacket  = 1U;
    desc.mBytesPerFrame    = (bits / 8U) * ch;
    desc.mBytesPerPacket   = desc.mBytesPerFrame;

    snd_aq_ctx_t *ctx = calloc(1, sizeof(*ctx));
    if (!ctx) return NULL;
    ctx->is_input  = true;
    ctx->cap_lock  = &dev->u.snd.cap_lock;
    ctx->cap_ring  = dev->u.snd.cap_ring;
    ctx->cap_head  = &dev->u.snd.cap_head;
    ctx->cap_tail  = &dev->u.snd.cap_tail;
    ctx->cap_count = &dev->u.snd.cap_count;

    if (AudioQueueNewInput(&desc, snd_aq_in_callback, ctx, NULL, NULL, 0U, &ctx->aq) != noErr || !ctx->aq) {
        free(ctx);
        return NULL;
    }
    for (uint32_t i = 0; i < SND_CAP_AQ_BUFS; i++) {
        if (AudioQueueAllocateBuffer(ctx->aq, SND_CAP_AQ_BUF_SZ, &ctx->bufs[i]) != noErr) {
            AudioQueueDispose(ctx->aq, true);
            free(ctx);
            return NULL;
        }
        AudioQueueEnqueueBuffer(ctx->aq, ctx->bufs[i], 0U, NULL);
    }
    if (AudioQueueStart(ctx->aq, NULL) != noErr) {
        AudioQueueDispose(ctx->aq, true);
        free(ctx);
        return NULL;
    }
    return ctx;
}

static uint64_t snd_mono_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static uint32_t snd_stream_bytes_per_sec(const snd_stream_state_t *st) {
    double srate = (st->rate < 14U) ? k_snd_rates[st->rate] : 48000.0;
    uint32_t ch = (st->channels >= 1U && st->channels <= 2U) ? st->channels : 2U;
    uint32_t bps = (st->format == SND_PCM_FMT_S32 || st->format == SND_PCM_FMT_FLOAT) ? 4U : 2U;
    return (uint32_t)(srate * (double)(ch * bps));
}

static void snd_drain_rxq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *rxq = &dev->vqs[3];
    if (!rxq->enable) return;
    uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vq_pop(dev->bus, rxq, &head, &chain)) {
        struct virtio_snd_pcm_status st = { .status = SND_S_OK, .latency_bytes = 0U };
        uint32_t wlen = 0U;
        if (chain.w_bytes >= sizeof(st)) {
            uint32_t pcm_len = chain.w_bytes - (uint32_t)sizeof(st);
            if (pcm_len > 0U) {
                uint8_t zbuf[512];
                memset(zbuf, 0, sizeof(zbuf));
                for (uint32_t off = 0; off < pcm_len;) {
                    uint32_t chunk = (pcm_len - off < sizeof(zbuf)) ? (pcm_len - off) : (uint32_t)sizeof(zbuf);
                    iov_copy(chain.w, chain.nw, off, zbuf, chunk, true);
                    off += chunk;
                }
            }
            iov_copy(chain.w, chain.nw, pcm_len, &st, (uint32_t)sizeof(st), true);
            wlen = pcm_len + (uint32_t)sizeof(st);
        }
        vq_push(dev->bus, rxq, head, wlen, &notify);
    }
    if (notify) dev_prepare_irq_locked(dev, rxq->msix_vector, 1U, irq);
}

static void *snd_cap_worker_main(void *arg) {
    vphone_pci_dev_t *dev = arg;
    uint8_t pbuf[4096];
    while (1) {
        pending_irq_t irq = {0};
        pthread_mutex_lock(&dev->lock);
        while (!dev->u.snd.stop &&
               (!dev->u.snd.streams[1].running || !dev->vqs[3].enable || !vq_has_avail(dev->bus, &dev->vqs[3]))) {
            struct timespec ts;
            clock_gettime(CLOCK_REALTIME, &ts);
            ts.tv_nsec += 50000000L;
            if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
            pthread_cond_timedwait(&dev->u.snd.cap_cv, &dev->lock, &ts);
        }
        if (dev->u.snd.stop) { pthread_mutex_unlock(&dev->lock); break; }

        uint64_t now = snd_mono_ns();
        uint32_t bps = snd_stream_bytes_per_sec(&dev->u.snd.streams[1]);
        if (bps == 0U) bps = 192000U;
        if (dev->u.snd.cap_last_ns == 0ULL || now < dev->u.snd.cap_last_ns) {
            dev->u.snd.cap_last_ns = now;
            dev->u.snd.cap_budget_rem_ns = 0ULL;
        } else {
            uint64_t delta = now - dev->u.snd.cap_last_ns;
            if (delta > 100000000ULL) delta = 100000000ULL;
            dev->u.snd.cap_last_ns = now;
            uint64_t num = delta * (uint64_t)bps + dev->u.snd.cap_budget_rem_ns;
            dev->u.snd.cap_budget_bytes += num / 1000000000ULL;
            dev->u.snd.cap_budget_rem_ns = num % 1000000000ULL;
            if (dev->u.snd.cap_budget_bytes > SND_CAP_RING_SZ) dev->u.snd.cap_budget_bytes = SND_CAP_RING_SZ;
        }

        virtq_t *rxq = &dev->vqs[3];
        bool notify = false;
        while (!dev->u.snd.stop && dev->u.snd.streams[1].running && rxq->enable && vq_has_avail(dev->bus, rxq)) {
            uint32_t period = dev->u.snd.streams[1].period_bytes ? dev->u.snd.streams[1].period_bytes : 4096U;
            if (dev->u.snd.cap_budget_bytes < period) break;
            uint16_t head = 0; vq_chain_t chain;
            if (!vq_pop(dev->bus, rxq, &head, &chain)) break;
            struct virtio_snd_pcm_status st = { .status = SND_S_BAD_MSG, .latency_bytes = 0U };
            uint32_t wlen = 0U;
            if (chain.r_bytes >= sizeof(struct virtio_snd_pcm_xfer) && chain.w_bytes >= sizeof(st)) {
                struct virtio_snd_pcm_xfer xfer;
                iov_copy(chain.r, chain.nr, 0U, &xfer, (uint32_t)sizeof(xfer), false);
                uint32_t pcm_len = chain.w_bytes - (uint32_t)sizeof(st);
                if (xfer.stream_id == 1U) {
                    if (dev->u.snd.cap_budget_bytes >= pcm_len) dev->u.snd.cap_budget_bytes -= pcm_len;
                    else dev->u.snd.cap_budget_bytes = 0ULL;
                    for (uint32_t off = 0; off < pcm_len;) {
                        uint32_t chunk = (pcm_len - off < sizeof(pbuf)) ? (pcm_len - off) : (uint32_t)sizeof(pbuf);
                        pthread_mutex_lock(&dev->u.snd.cap_lock);
                        uint32_t got = 0U;
                        while (got < chunk && dev->u.snd.cap_count > 0U) {
                            pbuf[got++] = dev->u.snd.cap_ring[dev->u.snd.cap_head];
                            dev->u.snd.cap_head = (dev->u.snd.cap_head + 1U) % SND_CAP_RING_SZ;
                            dev->u.snd.cap_count--;
                        }
                        pthread_mutex_unlock(&dev->u.snd.cap_lock);
                        if (got < chunk) memset(pbuf + got, 0, chunk - got);
                        iov_copy(chain.w, chain.nw, off, pbuf, chunk, true);
                        off += chunk;
                    }
                    st.status = SND_S_OK;
                    wlen = pcm_len + (uint32_t)sizeof(st);
                } else {
                    st.status = SND_S_BAD_MSG;
                    wlen = (uint32_t)sizeof(st);
                }
                iov_copy(chain.w, chain.nw, pcm_len, &st, (uint32_t)sizeof(st), true);
            }
            vq_push(dev->bus, rxq, head, wlen, &notify);
        }
        if (notify) dev_prepare_irq_locked(dev, rxq->msix_vector, 1U, &irq);
        pthread_mutex_unlock(&dev->lock);
        dispatch_irqs(dev->bus, &irq, 1U);
        usleep(5000);
    }
    return NULL;
}

static void snd_handle_controlq_locked(vphone_pci_dev_t *dev, pending_irq_t *irqs, uint32_t *nirq,
                                       uint32_t max_irqs, snd_aq_ctx_t **dispose_aq) {
    virtq_t *cq = &dev->vqs[0]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vq_pop(dev->bus, cq, &head, &chain)) {
        uint32_t wlen = 0U;
        struct virtio_snd_hdr resp = { .code = SND_S_BAD_MSG };
        if (chain.r_bytes >= sizeof(struct virtio_snd_hdr) && chain.w_bytes >= sizeof(resp)) {
            struct virtio_snd_hdr req;
            iov_copy(chain.r, chain.nr, 0U, &req, (uint32_t)sizeof(req), false);
            wlen = (uint32_t)sizeof(resp);
            switch (req.code) {
            case SND_R_JACK_INFO:
            case SND_R_PCM_INFO:
            case SND_R_CHMAP_INFO: {
                if (chain.r_bytes < sizeof(struct virtio_snd_query_info)) break;
                struct virtio_snd_query_info q;
                iov_copy(chain.r, chain.nr, 0U, &q, (uint32_t)sizeof(q), false);
                uint32_t elem_sz = (req.code == SND_R_PCM_INFO) ? (uint32_t)sizeof(struct virtio_snd_pcm_info)
                                 : (req.code == SND_R_JACK_INFO) ? (uint32_t)sizeof(struct virtio_snd_jack_info)
                                 : (uint32_t)sizeof(struct virtio_snd_chmap_info);
                uint32_t total_items = (req.code == SND_R_PCM_INFO) ? dev->u.snd.cfg.streams
                                     : (req.code == SND_R_JACK_INFO) ? dev->u.snd.cfg.jacks
                                     : dev->u.snd.cfg.chmaps;
                if (q.count == 0U || q.start_id > total_items || q.count > total_items - q.start_id ||
                    q.size < elem_sz || chain.w_bytes < sizeof(resp) + (uint64_t)q.count * q.size) break;
                resp.code = SND_S_OK;
                iov_copy(chain.w, chain.nw, 0U, &resp, (uint32_t)sizeof(resp), true);
                for (uint32_t i = 0; i < q.count; i++) {
                    uint32_t id = q.start_id + i;
                    uint32_t woff = (uint32_t)sizeof(resp) + i * q.size;
                    if (req.code == SND_R_JACK_INFO) {
                        struct virtio_snd_jack_info ji;
                        memset(&ji, 0, sizeof(ji));
                        ji.hda_fn_nid = id;
                        ji.connected = 1U;
                        iov_copy(chain.w, chain.nw, woff, &ji, (uint32_t)sizeof(ji), true);
                    } else if (req.code == SND_R_PCM_INFO) {
                        struct virtio_snd_pcm_info pi;
                        memset(&pi, 0, sizeof(pi));
                        pi.hda_fn_nid = id;
                        pi.formats      = (1ULL << SND_PCM_FMT_S16);
                        pi.rates        = (1ULL << SND_PCM_RATE_48000);
                        pi.direction    = (id == 0U) ? SND_D_OUTPUT : SND_D_INPUT;
                        pi.channels_min = (id == 0U) ? 2U : 1U;
                        pi.channels_max = 2U;
                        iov_copy(chain.w, chain.nw, woff, &pi, (uint32_t)sizeof(pi), true);
                    } else {
                        struct virtio_snd_chmap_info ci;
                        memset(&ci, 0, sizeof(ci));
                        ci.hda_fn_nid = id;
                        ci.direction    = (id == 0U) ? SND_D_OUTPUT : SND_D_INPUT;
                        ci.channels     = 2U;
                        ci.positions[0] = SND_CHMAP_FL;
                        ci.positions[1] = SND_CHMAP_FR;
                        iov_copy(chain.w, chain.nw, woff, &ci, (uint32_t)sizeof(ci), true);
                    }
                }
                wlen = (uint32_t)sizeof(resp) + q.count * q.size;
                goto push_done;
            }
            case SND_R_PCM_SET_PARAMS: {
                if (chain.r_bytes < sizeof(struct virtio_snd_pcm_set_params)) break;
                struct virtio_snd_pcm_set_params p;
                iov_copy(chain.r, chain.nr, 0U, &p, (uint32_t)sizeof(p), false);
                if (p.hdr.stream_id >= dev->u.snd.cfg.streams) break;
                snd_stream_state_t *st = &dev->u.snd.streams[p.hdr.stream_id];
                st->buffer_bytes = p.buffer_bytes;
                st->period_bytes = p.period_bytes;
                st->channels     = p.channels ? p.channels : 2U;
                st->format       = p.format;
                st->rate         = p.rate;
                resp.code = SND_S_OK;
                break;
            }
            case SND_R_PCM_PREPARE: {
                if (chain.r_bytes < sizeof(struct virtio_snd_pcm_hdr)) break;
                struct virtio_snd_pcm_hdr ph;
                iov_copy(chain.r, chain.nr, 0U, &ph, (uint32_t)sizeof(ph), false);
                if (ph.stream_id < dev->u.snd.cfg.streams) resp.code = SND_S_OK;
                break;
            }
            case SND_R_PCM_START: {
                if (chain.r_bytes < sizeof(struct virtio_snd_pcm_hdr)) break;
                struct virtio_snd_pcm_hdr ph;
                iov_copy(chain.r, chain.nr, 0U, &ph, (uint32_t)sizeof(ph), false);
                if (ph.stream_id == 0U) {
                    snd_stream_state_t *st = &dev->u.snd.streams[0];
                    if (!dev->u.snd.out_aq) {
                        dev->u.snd.out_aq = snd_aq_open(st->format, st->rate, st->channels);
                    }
                    st->running = true;
                    resp.code = SND_S_OK;
                } else if (ph.stream_id == 1U && dev->u.snd.cfg.streams > 1U) {
                    snd_stream_state_t *st = &dev->u.snd.streams[1];
                    pthread_mutex_lock(&dev->u.snd.cap_lock);
                    dev->u.snd.cap_head = dev->u.snd.cap_tail = dev->u.snd.cap_count = 0U;
                    pthread_mutex_unlock(&dev->u.snd.cap_lock);
                    dev->u.snd.cap_last_ns = snd_mono_ns();
                    dev->u.snd.cap_budget_rem_ns = 0ULL;
                    dev->u.snd.cap_budget_bytes = 0ULL;
                    if (!dev->u.snd.headless && !dev->u.snd.in_aq) {
                        dev->u.snd.in_aq = snd_aq_open_input(st->format, st->rate, st->channels, dev);
                    }
                    st->running = true;
                    pthread_cond_signal(&dev->u.snd.cap_cv);
                    resp.code = SND_S_OK;
                }
                break;
            }
            case SND_R_PCM_STOP:
            case SND_R_PCM_RELEASE: {
                if (chain.r_bytes < sizeof(struct virtio_snd_pcm_hdr)) break;
                struct virtio_snd_pcm_hdr ph;
                iov_copy(chain.r, chain.nr, 0U, &ph, (uint32_t)sizeof(ph), false);
                if (ph.stream_id == 0U) {
                    dev->u.snd.streams[0].running = false;
                    if (dev->u.snd.out_aq) {
                        dev->u.snd.out_aq->next = *dispose_aq;
                        *dispose_aq = dev->u.snd.out_aq;
                        dev->u.snd.out_aq = NULL;
                    }
                    resp.code = SND_S_OK;
                } else if (ph.stream_id == 1U && dev->u.snd.cfg.streams > 1U) {
                    dev->u.snd.streams[1].running = false;
                    if (dev->u.snd.in_aq) {
                        dev->u.snd.in_aq->next = *dispose_aq;
                        *dispose_aq = dev->u.snd.in_aq;
                        dev->u.snd.in_aq = NULL;
                    }
                    pending_irq_t rx_irq = {0};
                    snd_drain_rxq_locked(dev, &rx_irq);
                    if (rx_irq.fire && *nirq < max_irqs) irqs[(*nirq)++] = rx_irq;
                    pthread_cond_signal(&dev->u.snd.cap_cv);
                    resp.code = SND_S_OK;
                }
                break;
            }
            default:
                resp.code = SND_S_NOT_SUPP;
                break;
            }
            iov_copy(chain.w, chain.nw, 0U, &resp, (uint32_t)sizeof(resp), true);
        }
push_done:
        vq_push(dev->bus, cq, head, wlen, &notify);
    }
    if (notify && *nirq < max_irqs) {
        pending_irq_t cq_irq = {0};
        dev_prepare_irq_locked(dev, cq->msix_vector, 1U, &cq_irq);
        if (cq_irq.fire) irqs[(*nirq)++] = cq_irq;
    }
}

static void snd_handle_txq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *txq = &dev->vqs[2]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vq_pop(dev->bus, txq, &head, &chain)) {
        struct virtio_snd_pcm_status st = { .status = SND_S_BAD_MSG, .latency_bytes = 0U };
        uint32_t wlen = 0U;
        if (chain.r_bytes >= sizeof(struct virtio_snd_pcm_xfer) && chain.w_bytes >= sizeof(st)) {
            struct virtio_snd_pcm_xfer xfer;
            iov_copy(chain.r, chain.nr, 0U, &xfer, (uint32_t)sizeof(xfer), false);
            if (xfer.stream_id == 0U) {
                uint32_t pcm_len = chain.r_bytes - (uint32_t)sizeof(xfer);
                if (pcm_len > 0U && dev->u.snd.out_aq) {
                    snd_aq_enqueue_chain(dev->u.snd.out_aq, &chain, (uint32_t)sizeof(xfer), pcm_len);
                }
                st.status = SND_S_OK;
            }
            iov_copy(chain.w, chain.nw, 0U, &st, (uint32_t)sizeof(st), true);
            wlen = (uint32_t)sizeof(st);
        }
        vq_push(dev->bus, txq, head, wlen, &notify);
    }
    if (notify) dev_prepare_irq_locked(dev, txq->msix_vector, 1U, irq);
}

static void snd_handle_rxq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    (void)irq;
    if (dev->u.snd.streams[1].running) {
        pthread_cond_signal(&dev->u.snd.cap_cv);
    }
}

/* ---- VirtIO-balloon Backend (00:08.0, 4KB PFN -> 16KB MADV_FREE) ---- */
static void balloon_handle_queue_locked(vphone_pci_dev_t *dev, uint16_t qid, pending_irq_t *irq) {
    if (qid > 1U) return;
    virtq_t *vq = &dev->vqs[qid];
    uint16_t head = 0; vq_chain_t chain; bool notify = false;
    bool is_inflate = (qid == 0U);
    uint32_t pfns[256];
    while (vq_pop(dev->bus, vq, &head, &chain)) {
        uint32_t total = chain.r_bytes & ~3U;
        for (uint32_t off = 0; off < total;) {
            uint32_t chunk = (total - off < sizeof(pfns)) ? (total - off) : (uint32_t)sizeof(pfns);
            iov_copy(chain.r, chain.nr, off, pfns, chunk, false);
            uint32_t cnt = chunk / 4U;
            for (uint32_t i = 0; i < cnt; i++) {
                uint64_t gpa = (uint64_t)pfns[i] << 12;
                if (gpa < dev->bus->dram_base || gpa + 4096ULL > dev->bus->dram_base + dev->bus->dram_size) continue;
                uint64_t rel = gpa - dev->bus->dram_base;
                uint64_t p16 = rel >> 14;
                uint8_t bit = (uint8_t)(1U << ((rel >> 12) & 3ULL));
                if (!dev->u.balloon.subpage_mask || p16 >= dev->u.balloon.num_16k_pages) continue;
                uint8_t cur = dev->u.balloon.subpage_mask[p16];
                if (is_inflate) {
                    if (!(cur & bit)) {
                        uint8_t next = (uint8_t)(cur | bit);
                        dev->u.balloon.subpage_mask[p16] = next;
                        dev->u.balloon.inflated_4k_pages++;
                        if (next == 0x0fU && dev->bus->guest_ram) {
                            (void)madvise(dev->bus->guest_ram + (p16 << 14), VPHONE_PAGE_SZ, MADV_FREE);
                            dev->u.balloon.reclaimed_16k_pages++;
                        }
                    }
                } else {
                    if (cur & bit) {
                        uint8_t next = (uint8_t)(cur & ~bit);
                        dev->u.balloon.subpage_mask[p16] = next;
                        if (dev->u.balloon.inflated_4k_pages > 0ULL) dev->u.balloon.inflated_4k_pages--;
                        if (cur == 0x0fU && dev->u.balloon.reclaimed_16k_pages > 0ULL) dev->u.balloon.reclaimed_16k_pages--;
                    }
                }
            }
            off += chunk;
        }
        vq_push(dev->bus, vq, head, 0U, &notify);
    }
    if (notify) dev_prepare_irq_locked(dev, vq->msix_vector, 1U, irq);
}

/* ---- VirtIO BAR0 / BAR1 MMIO & ECAM ---- */
static uint64_t read_u32_window(uint32_t (*rd)(const vphone_pci_dev_t *, uint32_t),
                                const vphone_pci_dev_t *dev, uint32_t off, uint32_t sz) {
    uint64_t res = 0;
    for (uint32_t i = 0; i < sz; i++) {
        uint32_t a = off + i;
        res |= ((uint64_t)(uint8_t)(rd(dev, a & ~3U) >> ((a & 3U) * 8U)) << (i * 8U));
    }
    return res;
}

static uint32_t common_cfg_read32_locked(const vphone_pci_dev_t *dev, uint32_t aligned) {
    uint16_t qsel = dev->queue_sel;
    const virtq_t *vq = (qsel < dev->num_queues) ? &dev->vqs[qsel] : NULL;
    if (aligned >= 0x20U && aligned <= 0x34U) {
        return vq ? (uint32_t)(vq->ring_addr[(aligned - 0x20U) / 8U] >> (((aligned - 0x20U) & 4U) * 8U)) : 0U;
    }
    switch (aligned) {
    case 0x00U: return dev->device_feature_sel;
    case 0x04U: return (dev->device_feature_sel < 2U) ? (uint32_t)(dev->device_features >> (dev->device_feature_sel * 32U)) : 0U;
    case 0x08U: return dev->driver_feature_sel;
    case 0x0cU: return (dev->driver_feature_sel < 2U) ? (uint32_t)(dev->driver_features >> (dev->driver_feature_sel * 32U)) : 0U;
    case 0x10U: return ((uint32_t)dev->num_queues << 16U) | dev->msix_config_vec;
    case 0x14U: return ((uint32_t)qsel << 16U) | ((uint32_t)dev->config_generation << 8U) | dev->device_status;
    case 0x18U: return ((uint32_t)(vq ? vq->msix_vector : VIRTIO_MSI_NO_VEC) << 16U) | (vq ? vq->size : 0U);
    case 0x1cU: return ((uint32_t)(vq ? qsel : 0U) << 16U) | (vq ? vq->enable : 0U);
    default:    return 0U;
    }
}

static void common_cfg_write_locked(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, uint64_t val,
                                    snd_aq_ctx_t **dispose_aq, bool *out_reset,
                                    bool *out_status_changed, uint8_t *out_status) {
    if ((sz == 8U || sz == 4U) && off >= 0x20U && off <= 0x34U) {
        if (dev->queue_sel >= dev->num_queues) return;
        uint64_t *p = &dev->vqs[dev->queue_sel].ring_addr[(off - 0x20U) / 8U];
        if (sz == 8U && ((off - 0x20U) & 7U) == 0U) *p = val;
        else if (sz == 4U) {
            uint32_t sh = ((off - 0x20U) & 4U) * 8U;
            *p = (*p & ~(0xffffffffULL << sh)) | ((uint64_t)(uint32_t)val << sh);
        }
        return;
    }
    if (sz == 4U && off == 0x00U) { dev->device_feature_sel = (uint32_t)val; return; }
    if (sz == 4U && off == 0x08U) { dev->driver_feature_sel = (uint32_t)val; return; }
    if (sz == 4U && off == 0x0cU) {
        if (dev->driver_feature_sel < 2U) {
            uint32_t sh = dev->driver_feature_sel * 32U, allowed = (uint32_t)(dev->device_features >> sh);
            dev->driver_features = (dev->driver_features & ~(0xffffffffULL << sh)) | ((uint64_t)((uint32_t)val & allowed) << sh);
        }
        return;
    }
    for (uint32_t cur = 0; cur < sz;) {
        uint32_t a = off + cur, rem = sz - cur; uint16_t v16 = (uint16_t)(val >> (cur * 8U));
        virtq_t *vq = (dev->queue_sel < dev->num_queues) ? &dev->vqs[dev->queue_sel] : NULL;
        if (a == 0x10U && rem >= 2U) { dev->msix_config_vec = (v16 < dev->msix_nvec) ? v16 : VIRTIO_MSI_NO_VEC; cur += 2U; }
        else if (a == 0x14U) {
            uint8_t v8 = (uint8_t)(val >> (cur * 8U));
            if (!v8) {
                dev_virtio_reset_locked(dev, dispose_aq);
                if (out_reset) *out_reset = true;
            } else {
                dev->device_status = v8;
                if (out_status_changed) *out_status_changed = true;
                if (out_status) *out_status = v8;
                if (v8 & 0x04U) {
                    if (dev->kind == DEV_KIND_VSOCK) vsock_wakeup_worker(dev);
                    else if (dev->kind == DEV_KIND_NET) net_wakeup_worker(dev);
                }
            }
            cur++;
        }
        else if (a == 0x16U && rem >= 2U) { dev->queue_sel = v16; cur += 2U; }
        else if (a == 0x18U && rem >= 2U) { if (vq && v16 > 0U && v16 <= VIRTIO_Q_MAX_SZ) vq->size = v16; cur += 2U; }
        else if (a == 0x1aU && rem >= 2U) { if (vq) vq->msix_vector = (v16 < dev->msix_nvec) ? v16 : VIRTIO_MSI_NO_VEC; cur += 2U; }
        else if (a == 0x1cU && rem >= 2U) { if (vq) { if (v16 && !vq->enable) vq->last_avail_idx = 0; vq->enable = v16 ? 1U : 0U; } cur += 2U; }
        else cur++;
    }
}

static uint64_t bar0_read(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz) {
    uint64_t res = 0;
    pthread_mutex_lock(&dev->lock);
    if (off < BAR0_NOTIFY) res = read_u32_window(common_cfg_read32_locked, dev, off, sz);
    else if (off == BAR0_ISR) { res = dev->isr_status; dev->isr_status = 0U; }
    else if (off >= BAR0_DEVICE && off < BAR0_SIZE) {
        if (dev->kind == DEV_KIND_CUSTOM && dev->u.custom.ops.cfg_read) {
            uint64_t (*fn)(vphone_pci_dev_t *, uint32_t, uint32_t, void *) = dev->u.custom.ops.cfg_read;
            void *ctx = dev->u.custom.ctx;
            pthread_mutex_unlock(&dev->lock);
            return fn(dev, off - BAR0_DEVICE, sz, ctx);
        }
        if (dev->dev_cfg) {
            for (uint32_t i = 0, coff = off - BAR0_DEVICE; i < sz && coff + i < dev->dev_cfg_len; i++) {
                res |= ((uint64_t)((const uint8_t *)dev->dev_cfg)[coff + i] << (i * 8U));
            }
        }
    }
    pthread_mutex_unlock(&dev->lock);
    return res;
}

static void bar0_write(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, uint64_t val) {
    if (dev->kind == DEV_KIND_BLK && off >= BAR0_NOTIFY && off < BAR0_NOTIFY + 4U) {
        blk_wakeup_worker(dev);
        return;
    }
    pending_irq_t irqs[VSOCK_MAX_CONNS * 2]; uint32_t nirq = 0;
    const uint32_t max_irqs = VSOCK_MAX_CONNS * 2;
    snd_aq_ctx_t *dispose_aq = NULL;
    bool custom_reset = false, custom_status_changed = false;
    uint8_t custom_status = 0U;
    void (*custom_notify_fn)(vphone_pci_dev_t *, uint16_t, void *) = NULL;
    uint16_t custom_notify_qid = 0U;
    void (*custom_cfg_wr_fn)(vphone_pci_dev_t *, uint32_t, uint32_t, uint64_t, void *) = NULL;
    void (*custom_reset_fn)(vphone_pci_dev_t *, void *) = NULL;
    void (*custom_status_fn)(vphone_pci_dev_t *, uint8_t, void *) = NULL;
    void *custom_ctx = NULL;

    pthread_mutex_lock(&dev->lock);
    if (off < BAR0_NOTIFY) {
        common_cfg_write_locked(dev, off, sz, val, &dispose_aq,
                                &custom_reset, &custom_status_changed, &custom_status);
        if (dev->kind == DEV_KIND_CUSTOM) {
            custom_reset_fn = dev->u.custom.ops.on_reset;
            custom_status_fn = dev->u.custom.ops.on_status_change;
            custom_ctx = dev->u.custom.ctx;
        }
    } else if (off >= BAR0_NOTIFY && off < BAR0_ISR) {
        uint16_t qid = (uint16_t)((off - BAR0_NOTIFY) / 4U);
        if (qid < dev->num_queues) {
            if (dev->kind == DEV_KIND_CUSTOM) {
                custom_notify_fn = dev->u.custom.ops.on_queue_notify;
                custom_notify_qid = qid;
                custom_ctx = dev->u.custom.ctx;
            } else {
                pending_irq_t irq = {0};
                if (dev->kind == DEV_KIND_VSOCK && qid == 0U) vsock_wakeup_worker(dev);
                else if (dev->kind == DEV_KIND_VSOCK && qid == 1U) vsock_handle_tx_locked(dev, irqs, &nirq, max_irqs);
                else if (dev->kind == DEV_KIND_NET && qid == 0U) net_wakeup_worker(dev);
                else if (dev->kind == DEV_KIND_NET && qid == 1U) net_handle_tx_locked(dev, &irq);
                else if (dev->kind == DEV_KIND_RNG && qid == 0U) rng_handle_queue_locked(dev, &irq);
                else if (dev->kind == DEV_KIND_INPUT && qid == 0U) input_drain_events_locked(dev, &irq);
                else if (dev->kind == DEV_KIND_INPUT && qid == 1U) input_handle_statusq_locked(dev, &irq);
                else if (dev->kind == DEV_KIND_SND && qid == 0U) snd_handle_controlq_locked(dev, irqs, &nirq, max_irqs, &dispose_aq);
                else if (dev->kind == DEV_KIND_SND && qid == 2U) snd_handle_txq_locked(dev, &irq);
                else if (dev->kind == DEV_KIND_SND && qid == 3U) snd_handle_rxq_locked(dev, &irq);
                else if (dev->kind == DEV_KIND_BALLOON && qid <= 1U) balloon_handle_queue_locked(dev, qid, &irq);
                if (irq.fire && nirq < max_irqs) irqs[nirq++] = irq;
            }
        }
    } else if (off >= BAR0_DEVICE && off < BAR0_SIZE) {
        if (dev->kind == DEV_KIND_CUSTOM) {
            custom_cfg_wr_fn = dev->u.custom.ops.cfg_write;
            custom_ctx = dev->u.custom.ctx;
        } else if (dev->kind == DEV_KIND_INPUT) {
            input_cfg_write_locked(dev, off - BAR0_DEVICE, sz, val);
        } else if (dev->kind == DEV_KIND_BALLOON) {
            uint32_t coff = off - BAR0_DEVICE;
            for (uint32_t i = 0; i < sz; i++) {
                uint32_t a = coff + i;
                if (a >= 4U && a < 8U) {
                    uint32_t sh = (a - 4U) * 8U;
                    dev->u.balloon.cfg.actual = (dev->u.balloon.cfg.actual & ~(0xffU << sh)) |
                                                ((uint32_t)((uint8_t)(val >> (i * 8U))) << sh);
                }
            }
        }
    }
    pthread_mutex_unlock(&dev->lock);
    if (dispose_aq) snd_aq_dispose_list(dispose_aq);
    dispatch_irqs(dev->bus, irqs, nirq);
    if (custom_reset && custom_reset_fn) custom_reset_fn(dev, custom_ctx);
    if (custom_status_changed && custom_status_fn) custom_status_fn(dev, custom_status, custom_ctx);
    if (custom_notify_fn) custom_notify_fn(dev, custom_notify_qid, custom_ctx);
    if (custom_cfg_wr_fn) custom_cfg_wr_fn(dev, off - BAR0_DEVICE, sz, val, custom_ctx);
}

static uint32_t msix_table_read32_locked(const vphone_pci_dev_t *dev, uint32_t aligned) {
    uint32_t vec = aligned >> 4U, fld = (aligned >> 2U) & 3U;
    return (vec < dev->msix_nvec) ? dev->msix_table[vec][fld] : 0U;
}

static uint64_t bar1_read(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz) {
    uint64_t res = 0;
    pthread_mutex_lock(&dev->lock);
    if (off < (uint32_t)dev->msix_nvec * 16U) res = read_u32_window(msix_table_read32_locked, dev, off, sz);
    else if (off >= BAR1_PBA && off < BAR1_PBA + 8U) {
        for (uint32_t i = 0, r = off - BAR1_PBA; i < sz && r + i < 8U; i++) {
            res |= ((uint64_t)(uint8_t)(dev->msix_pba >> ((r + i) * 8U)) << (i * 8U));
        }
    }
    pthread_mutex_unlock(&dev->lock);
    return res;
}

static void bar1_write(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, uint64_t val) {
    pending_irq_t irqs[NUM_MSIX_VECTORS]; uint32_t nirq = 0;
    pthread_mutex_lock(&dev->lock);
    if (off < (uint32_t)dev->msix_nvec * 16U) {
        for (uint32_t i = 0; i < sz; i++) {
            uint32_t a = off + i, vec = a >> 4U, w = (a >> 2U) & 3U, sh = (a & 3U) * 8U;
            if (vec >= dev->msix_nvec) continue;
            uint8_t b = (uint8_t)(val >> (i * 8U));
            if (w < 3U) dev->msix_table[vec][w] = (dev->msix_table[vec][w] & ~(0xffU << sh)) | ((uint32_t)b << sh);
            else if (sh == 0U) dev->msix_table[vec][3] = b & 1U;
        }
        dev_flush_pending_msix_locked(dev, irqs, &nirq);
    }
    pthread_mutex_unlock(&dev->lock);
    dispatch_irqs(dev->bus, irqs, nirq);
}

static const uint32_t k_virtio_caps[17] = {
    (1U << 24) | (16U << 16) | (0x60U << 8) | PCI_CAP_VNDR, 0U, BAR0_COMMON, BAR0_STRIDE,
    (2U << 24) | (20U << 16) | (0x74U << 8) | PCI_CAP_VNDR, 0U, BAR0_NOTIFY, BAR0_STRIDE, 4U,
    (3U << 24) | (16U << 16) | (0x84U << 8) | PCI_CAP_VNDR, 0U, BAR0_ISR,    BAR0_STRIDE,
    (4U << 24) | (16U << 16) | (0x00U << 8) | PCI_CAP_VNDR, 0U, BAR0_DEVICE, BAR0_STRIDE,
};

static uint32_t pci_cfg_read32_locked(const vphone_pci_dev_t *dev, uint32_t a) {
    if (a >= 0x50U && a <= 0x90U) return k_virtio_caps[(a - 0x50U) / 4U];
    switch (a) {
    case 0x00U: return ((uint32_t)dev->device_id << 16U) | dev->vendor_id;
    case 0x04U: return (((uint32_t)(PCI_STATUS_CAP_LIST |
                        ((dev->isr_status && !(dev->pci_cmd & PCI_CMD_INTX_DISABLE)) ? PCI_STATUS_INT_STATUS : 0U))) << 16U) | dev->pci_cmd;
    case 0x08U: return (dev->class_code << 8U) | dev->revision_id;
    case 0x0cU: return dev->cache_line_size;
    case 0x10U: case 0x14U: return dev->bar[(a - 0x10U) >> 2U];
    case 0x2cU: return ((uint32_t)dev->subsystem_id << 16U) | dev->subsystem_vendor_id;
    case 0x34U: return 0x40U;
    case 0x3cU: return (1U << 8U) | dev->irq_line;
    case 0x40U: return ((uint32_t)dev->msix_ctrl << 16U) | (0x50U << 8U) | PCI_CAP_MSIX;
    case 0x44U: return 0x00000001U;
    case 0x48U: return 0x00004001U;
    default:    return 0U;
    }
}

static void pci_cfg_write32_locked(vphone_pci_dev_t *dev, uint32_t aligned, uint32_t val,
                                   uint8_t be, pending_irq_t *irqs, uint32_t *nirq) {
    uint32_t mask = 0;
    for (uint32_t b = 0; b < 4U; b++) if (be & (1U << b)) mask |= (0xffU << (b * 8U));
    if (aligned == 0x04U) dev->pci_cmd = (uint16_t)(((dev->pci_cmd & ~mask) | (val & mask)) & PCI_CMD_WRITABLE_MASK);
    else if (aligned == 0x0cU && (be & 1U)) dev->cache_line_size = (uint8_t)val;
    else if (aligned == 0x10U || aligned == 0x14U) {
        uint32_t bidx = (aligned == 0x10U) ? 0U : 1U;
        dev->bar[bidx] = ((dev->bar[bidx] & ~mask) | (val & mask)) & ~(dev->bar_size[bidx] - 1U);
    } else if (aligned == 0x3cU && (be & 1U)) dev->irq_line = (uint8_t)val;
    else if (aligned == 0x40U && (mask >> 16U)) {
        uint16_t m_hi = (uint16_t)(mask >> 16U), v_hi = (uint16_t)(val >> 16U);
        dev->msix_ctrl = (((dev->msix_ctrl & ~m_hi) | (v_hi & m_hi)) &
                          (PCI_MSIX_ENABLE | PCI_MSIX_FUNC_MASK)) | (dev->msix_nvec - 1U);
        dev_flush_pending_msix_locked(dev, irqs, nirq);
    }
}

static vphone_pci_dev_t *ecam_slot(vphone_pci_bus_t *bus, uint64_t off, uint32_t *out_reg) {
    uint32_t b = (uint32_t)((off >> 20U) & 0xffU), d = (uint32_t)((off >> 15U) & 0x1fU), f = (uint32_t)((off >> 12U) & 0x7U);
    if (b || f || d >= MAX_PCI_SLOTS || !bus->slots[d].attached) return NULL;
    *out_reg = (uint32_t)(off & 0xfffU);
    return &bus->slots[d];
}

static vphone_pci_dev_t *find_bar_dev(vphone_pci_bus_t *bus, uint64_t ipa, uint32_t *ob, uint32_t *oo) {
    for (uint32_t s = 0; s < MAX_PCI_SLOTS; s++) {
        vphone_pci_dev_t *dev = &bus->slots[s];
        if (!dev->attached || !(dev->pci_cmd & PCI_CMD_MEMORY)) continue;
        for (uint32_t b = 0; b < 2U; b++) {
            uint64_t base = dev->bar[b], sz = dev->bar_size[b];
            if (base >= VPHONE_PCIE_MMIO_BASE && base + sz <= VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE &&
                ipa >= base && ipa < base + sz) {
                *ob = b; *oo = (uint32_t)(ipa - base);
                return dev;
            }
        }
    }
    return NULL;
}

/* ---- Public API ---- */
vphone_pci_bus_t *vphone_pci_create(uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
                                    vphone_msi_fn msi_cb, void *msi_ctx) {
    vphone_pci_bus_t *bus = calloc(1, sizeof(*bus));
    if (!bus) return NULL;
    bus->guest_ram = ram; bus->dram_base = dram_base; bus->dram_size = dram_size;
    bus->msi_cb = msi_cb; bus->msi_ctx = msi_ctx;
    return bus;
}

void vphone_pci_destroy(vphone_pci_bus_t *bus) {
    if (!bus) return;
    for (uint32_t s = 0; s < MAX_PCI_SLOTS; s++) {
        vphone_pci_dev_t *dev = &bus->slots[s];
        if (!dev->attached) continue;
        if (dev->kind == DEV_KIND_VSOCK) {
            pthread_mutex_lock(&dev->lock);
            dev->u.vsock.stop = true; vsock_wakeup_worker(dev);
            pthread_mutex_unlock(&dev->lock);
            if (dev->u.vsock.thread_running) pthread_join(dev->u.vsock.thread, NULL);
            for (int i = 0; i < VSOCK_MAX_CONNS; i++) vsock_close_conn_locked(&dev->u.vsock.conns[i]);
            for (int li = 0; li < VSOCK_MAX_LISTENERS; li++) {
                if (dev->u.vsock.listeners[li].listen_fd >= 0) close(dev->u.vsock.listeners[li].listen_fd);
                if (dev->u.vsock.listeners[li].unix_sock_path) {
                    unlink(dev->u.vsock.listeners[li].unix_sock_path);
                    free(dev->u.vsock.listeners[li].unix_sock_path);
                }
            }
            if (dev->u.vsock.wakeup_pipe[0] >= 0) close(dev->u.vsock.wakeup_pipe[0]);
            if (dev->u.vsock.wakeup_pipe[1] >= 0) close(dev->u.vsock.wakeup_pipe[1]);
        } else if (dev->kind == DEV_KIND_NET) {
            pthread_mutex_lock(&dev->lock);
            dev->u.net.stop = true; net_wakeup_worker(dev);
            pthread_mutex_unlock(&dev->lock);
            if (dev->u.net.thread_running) pthread_join(dev->u.net.thread, NULL);
            if (dev->u.net.dgram_fd >= 0) close(dev->u.net.dgram_fd);
            if (dev->u.net.wakeup_pipe[0] >= 0) close(dev->u.net.wakeup_pipe[0]);
            if (dev->u.net.wakeup_pipe[1] >= 0) close(dev->u.net.wakeup_pipe[1]);
        } else if (dev->kind == DEV_KIND_SND) {
            pthread_mutex_lock(&dev->lock);
            dev->u.snd.stop = true;
            dev->u.snd.streams[0].running = false;
            dev->u.snd.streams[1].running = false;
            pthread_cond_broadcast(&dev->u.snd.cap_cv);
            snd_aq_ctx_t *out_aq = dev->u.snd.out_aq; dev->u.snd.out_aq = NULL;
            snd_aq_ctx_t *in_aq  = dev->u.snd.in_aq;  dev->u.snd.in_aq  = NULL;
            pthread_mutex_unlock(&dev->lock);
            if (dev->u.snd.cap_thread_running) pthread_join(dev->u.snd.cap_thread, NULL);
            if (out_aq) snd_aq_dispose_list(out_aq);
            if (in_aq) snd_aq_dispose_list(in_aq);
            pthread_cond_destroy(&dev->u.snd.cap_cv);
            pthread_mutex_destroy(&dev->u.snd.cap_lock);
        } else if (dev->kind == DEV_KIND_BALLOON) {
            free(dev->u.balloon.subpage_mask);
            dev->u.balloon.subpage_mask = NULL;
        } else if (dev->kind == DEV_KIND_BLK) {
            pthread_mutex_lock(&dev->lock);
            dev->u.blk.stop = true;
            pthread_cond_signal(&dev->u.blk.cond);
            pthread_mutex_unlock(&dev->lock);
            if (dev->u.blk.thread_running) pthread_join(dev->u.blk.thread, NULL);
            pthread_cond_destroy(&dev->u.blk.cond);
            if (dev->u.blk.fd >= 0) {
                if (!dev->u.blk.read_only) fsync(dev->u.blk.fd);
                close(dev->u.blk.fd);
            }
        } else if (dev->kind == DEV_KIND_CUSTOM) {
            if (dev->u.custom.ops.on_destroy) {
                dev->u.custom.ops.on_destroy(dev, dev->u.custom.ctx);
            }
        }
        dev->attached = false;
        pthread_mutex_destroy(&dev->lock);
    }
    free(bus);
}

int vphone_pci_attach_blk_ex(
    vphone_pci_bus_t *bus,
    uint8_t slot,
    const char *img_path,
    bool read_only,
    uint8_t apple_role
) {
    if (!bus || !img_path || slot == 0U || slot >= MAX_PCI_SLOTS || bus->slots[slot].attached) return -1;
    int fd = open(img_path, read_only ? O_RDONLY : O_RDWR);
    if (fd < 0) return -1;
    struct stat st; off_t end = 0;
    uint64_t bytes = (fstat(fd, &st) == 0 && st.st_size > 0) ? (uint64_t)st.st_size
                   : ((end = lseek(fd, 0, SEEK_END)) > 0 ? (uint64_t)end : 0ULL);
    uint64_t feats = VIRTIO_F_VERSION_1 | VIRTIO_BLK_F_SEG_MAX |
                     VIRTIO_BLK_F_BLK_SIZE | VIRTIO_BLK_F_FLUSH |
                     (apple_role ? VIRTIO_BLK_F_DISCARD : 0ULL) |
                     (read_only ? VIRTIO_BLK_F_RO : 0ULL);
    uint64_t bar0_64 = VPHONE_PCIE_MMIO_BASE + (uint64_t)(slot - 1U) * 0x20000ULL;
    uint64_t bar1_64 = bar0_64 + 0x10000ULL;
    uint32_t spi = VPHONE_GICM_SPI_BASE + (uint32_t)(slot - 1U);
    uint16_t dev_id = apple_role ? 0x1a00U : VIRTIO_DEV_BLK;
    uint16_t sub_id = apple_role ? 0x1a00U : VIRTIO_SUB_BLK;
    dev_init_common(
        bus,
        slot,
        DEV_KIND_BLK,
        dev_id,
        sub_id,
        VIRTIO_CLASS_BLK,
        (uint32_t)bar0_64,
        (uint32_t)bar1_64,
        spi,
        1U,
        feats
    );
    vphone_pci_dev_t *dev = &bus->slots[slot];
    if (apple_role) {
        dev->vendor_id = 0x106bU;
        dev->subsystem_vendor_id = 0x106bU;
        dev->revision_id = 1U;
    }
    dev->u.blk.fd = fd; dev->u.blk.read_only = read_only;
    dev->u.blk.cfg.capacity = bytes / 512ULL; dev->u.blk.size_bytes = dev->u.blk.cfg.capacity * 512ULL;
    dev->u.blk.cfg.seg_max = VIRTIO_MAX_IOV - 2U;
    dev->u.blk.cfg.blk_size = 512U; dev->u.blk.cfg.writeback = 1U;
    if (apple_role) {
        dev->u.blk.cfg.max_discard_sectors = 0x100000U;
        dev->u.blk.cfg.max_discard_seg = 16U;
        dev->u.blk.cfg.discard_sector_alignment = 1U;
    }
    dev->u.blk.cfg.apple_role = apple_role;
    dev->dev_cfg = &dev->u.blk.cfg; dev->dev_cfg_len = sizeof(dev->u.blk.cfg);
    pthread_cond_init(&dev->u.blk.cond, NULL);
    if (pthread_create(&dev->u.blk.thread, NULL, blk_worker_main, dev) != 0) {
        pthread_cond_destroy(&dev->u.blk.cond);
        close(fd);
        dev->attached = false; pthread_mutex_destroy(&dev->lock);
        return -1;
    }
    dev->u.blk.thread_running = true;
    return 0;
}

int vphone_pci_attach_blk(vphone_pci_bus_t *bus, const char *img_path, bool read_only) {
    return vphone_pci_attach_blk_ex(bus, VPHONE_PCI_SLOT_BLK, img_path, read_only, 0U);
}

static int vsock_bind_unix(const char *unix_sock) {
    int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (lfd < 0) return -1;
    struct sockaddr_un sa = { .sun_family = AF_UNIX };
    snprintf(sa.sun_path, sizeof(sa.sun_path), "%s", unix_sock);
    unlink(unix_sock);
    if (bind(lfd, (struct sockaddr *)&sa, sizeof(sa)) == 0 && listen(lfd, 32) == 0) {
        int fl = fcntl(lfd, F_GETFL, 0);
        if (fl >= 0) fcntl(lfd, F_SETFL, fl | O_NONBLOCK);
        return lfd;
    }
    close(lfd);
    return -1;
}

int vphone_pci_attach_vsock(vphone_pci_bus_t *bus, uint64_t guest_cid, const char *unix_sock) {
    if (!bus || guest_cid < 3ULL) return -1;
    dev_init_common(bus, 2U, DEV_KIND_VSOCK, VIRTIO_DEV_VSOCK, VIRTIO_SUB_VSOCK, VIRTIO_CLASS_VSOCK,
                    0x50020000U, 0x50030000U, VPHONE_GICM_SPI_BASE + 1U, 3U, VIRTIO_F_VERSION_1);
    vphone_pci_dev_t *dev = &bus->slots[2];
    dev->u.vsock.cfg.guest_cid = guest_cid;
    dev->dev_cfg = &dev->u.vsock.cfg; dev->dev_cfg_len = sizeof(dev->u.vsock.cfg);
    dev->u.vsock.wakeup_pipe[0] = dev->u.vsock.wakeup_pipe[1] = -1;
    for (int li = 0; li < VSOCK_MAX_LISTENERS; li++) dev->u.vsock.listeners[li].listen_fd = -1;
    if (unix_sock) {
        char *dup_path = strdup(unix_sock);
        if (!dup_path) goto fail;
        int lfd = vsock_bind_unix(unix_sock);
        if (lfd < 0) {
            fprintf(stderr, "[PCI] vsock failed to bind Unix socket %s: %s\n", unix_sock, strerror(errno));
            free(dup_path);
            goto fail;
        }
        dev->u.vsock.listeners[0].active = true;
        dev->u.vsock.listeners[0].guest_port = 1339U;
        dev->u.vsock.listeners[0].unix_sock_path = dup_path;
        dev->u.vsock.listeners[0].listen_fd = lfd;
    }
    if (pipe(dev->u.vsock.wakeup_pipe) < 0) goto fail;
    for (int i = 0; i < 2; i++) {
        int fl = fcntl(dev->u.vsock.wakeup_pipe[i], F_GETFL, 0);
        if (fl >= 0) fcntl(dev->u.vsock.wakeup_pipe[i], F_SETFL, fl | O_NONBLOCK);
    }
    if (pthread_create(&dev->u.vsock.thread, NULL, vsock_worker_main, dev) != 0) goto fail;
    dev->u.vsock.thread_running = true;
    return 0;
fail:
    if (dev->u.vsock.listeners[0].listen_fd >= 0) close(dev->u.vsock.listeners[0].listen_fd);
    if (dev->u.vsock.listeners[0].unix_sock_path) {
        unlink(dev->u.vsock.listeners[0].unix_sock_path);
        free(dev->u.vsock.listeners[0].unix_sock_path);
        dev->u.vsock.listeners[0].unix_sock_path = NULL;
    }
    if (dev->u.vsock.wakeup_pipe[0] >= 0) close(dev->u.vsock.wakeup_pipe[0]);
    if (dev->u.vsock.wakeup_pipe[1] >= 0) close(dev->u.vsock.wakeup_pipe[1]);
    dev->attached = false; pthread_mutex_destroy(&dev->lock);
    return -1;
}

int vphone_pci_vsock_add_port(vphone_pci_bus_t *bus, uint32_t guest_port, const char *unix_sock) {
    if (!bus || guest_port == 0U || !unix_sock) return -1;
    vphone_pci_dev_t *dev = &bus->slots[2];
    if (!dev->attached || dev->kind != DEV_KIND_VSOCK) return -1;
    char *dup_path = strdup(unix_sock);
    if (!dup_path) return -1;
    int lfd = vsock_bind_unix(unix_sock);
    if (lfd < 0) {
        fprintf(stderr, "[PCI] vsock failed to bind Unix socket %s (port %u): %s\n", unix_sock, guest_port, strerror(errno));
        free(dup_path);
        return -1;
    }

    pthread_mutex_lock(&dev->lock);
    int slot = -1;
    for (int li = 0; li < VSOCK_MAX_LISTENERS; li++) {
        if (dev->u.vsock.listeners[li].active && dev->u.vsock.listeners[li].guest_port == guest_port) {
            slot = li;
            break;
        }
        if (!dev->u.vsock.listeners[li].active && slot < 0) slot = li;
    }
    if (slot < 0) {
        pthread_mutex_unlock(&dev->lock);
        close(lfd); unlink(dup_path); free(dup_path);
        return -1;
    }
    vsock_listener_t *ls = &dev->u.vsock.listeners[slot];
    if (ls->listen_fd >= 0) close(ls->listen_fd);
    if (ls->unix_sock_path) {
        if (strcmp(ls->unix_sock_path, dup_path) != 0) unlink(ls->unix_sock_path);
        free(ls->unix_sock_path);
    }
    ls->active = true;
    ls->guest_port = guest_port;
    ls->listen_fd = lfd;
    ls->unix_sock_path = dup_path;
    vsock_wakeup_worker(dev);
    pthread_mutex_unlock(&dev->lock);
    return 0;
}

int vphone_pci_attach_net_fd(vphone_pci_bus_t *bus, const uint8_t mac[6], int dgram_fd) {
    if (!bus) return -1;
    dev_init_common(bus, 3U, DEV_KIND_NET, VIRTIO_DEV_NET, VIRTIO_SUB_NET, VIRTIO_CLASS_NET,
                    0x50040000U, 0x50050000U, VPHONE_GICM_SPI_BASE + 2U, 2U,
                    VIRTIO_F_VERSION_1 | VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS | VIRTIO_NET_F_MRG_RXBUF);
    vphone_pci_dev_t *dev = &bus->slots[3];
    static const uint8_t def_mac[6] = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56};
    memcpy(dev->u.net.cfg.mac, mac ? mac : def_mac, 6);
    dev->u.net.cfg.status = NET_S_LINK_UP;
    dev->u.net.cfg.max_virtqueue_pairs = 1U; dev->u.net.cfg.mtu = 1500U;
    dev->dev_cfg = &dev->u.net.cfg; dev->dev_cfg_len = sizeof(dev->u.net.cfg);
    dev->u.net.dgram_fd = -1;
    dev->u.net.wakeup_pipe[0] = dev->u.net.wakeup_pipe[1] = -1;
    if (dgram_fd >= 0) {
        int dfd = dup(dgram_fd);
        if (dfd < 0) goto fail;
        dev->u.net.dgram_fd = dfd;
        if (pipe(dev->u.net.wakeup_pipe) < 0) goto fail;
        for (int i = 0; i < 2; i++) {
            int fl = fcntl(dev->u.net.wakeup_pipe[i], F_GETFL, 0);
            if (fl >= 0) fcntl(dev->u.net.wakeup_pipe[i], F_SETFL, fl | O_NONBLOCK);
        }
        if (pthread_create(&dev->u.net.thread, NULL, net_worker_main, dev) != 0) goto fail;
        dev->u.net.thread_running = true;
    }
    return 0;
fail:
    if (dev->u.net.dgram_fd >= 0) close(dev->u.net.dgram_fd);
    if (dev->u.net.wakeup_pipe[0] >= 0) close(dev->u.net.wakeup_pipe[0]);
    if (dev->u.net.wakeup_pipe[1] >= 0) close(dev->u.net.wakeup_pipe[1]);
    dev->attached = false; pthread_mutex_destroy(&dev->lock);
    return -1;
}

int vphone_pci_attach_net(vphone_pci_bus_t *bus, const uint8_t mac[6]) {
    return vphone_pci_attach_net_fd(bus, mac, -1);
}

int vphone_pci_net_set_link(vphone_pci_bus_t *bus, bool up) {
    if (!bus) return -1;
    vphone_pci_dev_t *dev = &bus->slots[3];
    if (!dev->attached || dev->kind != DEV_KIND_NET) return -1;
    pending_irq_t irq = {0};
    pthread_mutex_lock(&dev->lock);
    uint16_t ns = up ? (uint16_t)(dev->u.net.cfg.status | NET_S_LINK_UP)
                     : (uint16_t)(dev->u.net.cfg.status & ~NET_S_LINK_UP);
    if (ns != dev->u.net.cfg.status) {
        dev->u.net.cfg.status = ns;
        dev->config_generation++;
        dev_prepare_irq_locked(dev, dev->msix_config_vec, 2U, &irq);
        net_wakeup_worker(dev);
    }
    pthread_mutex_unlock(&dev->lock);
    dispatch_irqs(bus, &irq, 1U);
    return 0;
}

bool vphone_pci_net_get_link(vphone_pci_bus_t *bus) {
    if (!bus) return false;
    vphone_pci_dev_t *dev = &bus->slots[3];
    if (!dev->attached || dev->kind != DEV_KIND_NET) return false;
    pthread_mutex_lock(&dev->lock);
    bool up = (dev->u.net.cfg.status & NET_S_LINK_UP) != 0U;
    pthread_mutex_unlock(&dev->lock);
    return up;
}

int vphone_pci_attach_rng(vphone_pci_bus_t *bus) {
    if (!bus) return -1;
    dev_init_common(bus, 4U, DEV_KIND_RNG, VIRTIO_DEV_RNG, VIRTIO_SUB_RNG, VIRTIO_CLASS_RNG,
                    0x50060000U, 0x50070000U, VPHONE_GICM_SPI_BASE + 3U, 1U, VIRTIO_F_VERSION_1);
    return 0;
}

static int pci_attach_input_common(vphone_pci_bus_t *bus, uint8_t slot, bool is_touch,
                                   uint32_t cls, uint32_t bar0, uint32_t bar1, uint32_t spi) {
    if (!bus) return -1;
    dev_init_common(bus, slot, DEV_KIND_INPUT, VIRTIO_DEV_INPUT, VIRTIO_SUB_INPUT, cls,
                    bar0, bar1, spi, 2U, VIRTIO_F_VERSION_1);
    vphone_pci_dev_t *dev = &bus->slots[slot];
    dev->u.input.is_touch = is_touch;
    dev->dev_cfg = &dev->u.input.cfg;
    dev->dev_cfg_len = sizeof(dev->u.input.cfg);
    input_refresh_cfg_locked(dev);
    return 0;
}

int vphone_pci_attach_input_touch(vphone_pci_bus_t *bus) {
    return pci_attach_input_common(bus, 5U, true, VIRTIO_CLASS_INPUT_TOUCH,
                                   0x50080000U, 0x50090000U, VPHONE_GICM_SPI_BASE + 4U);
}

int vphone_pci_attach_input_kbd(vphone_pci_bus_t *bus) {
    return pci_attach_input_common(bus, 6U, false, VIRTIO_CLASS_INPUT_KBD,
                                   0x500a0000U, 0x500b0000U, VPHONE_GICM_SPI_BASE + 5U);
}

void vphone_pci_input_touch(vphone_pci_bus_t *bus, uint16_t abs_x, uint16_t abs_y, bool down) {
    struct virtio_input_event evs[4] = {
        { .type = EV_ABS, .code = ABS_X,      .value = abs_x },
        { .type = EV_ABS, .code = ABS_Y,      .value = abs_y },
        { .type = EV_KEY, .code = BTN_TOUCH,  .value = down ? 1U : 0U },
        { .type = EV_SYN, .code = SYN_REPORT, .value = 0U },
    };
    input_push_events(bus, 5U, evs, 4U);
}

void vphone_pci_input_key(vphone_pci_bus_t *bus, uint16_t keycode, bool down) {
    struct virtio_input_event evs[2] = {
        { .type = EV_KEY, .code = keycode,    .value = down ? 1U : 0U },
        { .type = EV_SYN, .code = SYN_REPORT, .value = 0U },
    };
    input_push_events(bus, 6U, evs, 2U);
}

int vphone_pci_attach_snd_ex(vphone_pci_bus_t *bus, bool headless) {
    if (!bus) return -1;
    dev_init_common(bus, 7U, DEV_KIND_SND, VIRTIO_DEV_SND, VIRTIO_SUB_SND, VIRTIO_CLASS_SND,
                    0x500c0000U, 0x500d0000U, VPHONE_GICM_SPI_BASE + 6U, 4U, VIRTIO_F_VERSION_1);
    vphone_pci_dev_t *dev = &bus->slots[7];
    dev->u.snd.headless = headless;
    dev->u.snd.cfg.jacks   = 2U;
    dev->u.snd.cfg.streams = 2U;
    dev->u.snd.cfg.chmaps  = 2U;
    for (int i = 0; i < 2; i++) {
        dev->u.snd.streams[i].channels     = 2U;
        dev->u.snd.streams[i].format       = SND_PCM_FMT_S16;
        dev->u.snd.streams[i].rate         = SND_PCM_RATE_48000;
        dev->u.snd.streams[i].period_bytes = 4096U;
        dev->u.snd.streams[i].buffer_bytes = 16384U;
    }
    dev->dev_cfg     = &dev->u.snd.cfg;
    dev->dev_cfg_len = sizeof(dev->u.snd.cfg);
    pthread_mutex_init(&dev->u.snd.cap_lock, NULL);
    pthread_cond_init(&dev->u.snd.cap_cv, NULL);
    if (pthread_create(&dev->u.snd.cap_thread, NULL, snd_cap_worker_main, dev) == 0) {
        dev->u.snd.cap_thread_running = true;
    }
    return 0;
}

int vphone_pci_attach_snd(vphone_pci_bus_t *bus) {
    return vphone_pci_attach_snd_ex(bus, false);
}

int vphone_pci_attach_balloon(vphone_pci_bus_t *bus, uint64_t min_dram_bytes) {
    if (!bus || bus->dram_size < VPHONE_PAGE_SZ) return -1;
    uint64_t n16k = bus->dram_size / VPHONE_PAGE_SZ;
    uint8_t *mask = calloc((size_t)n16k, 1U);
    if (!mask) return -1;
    dev_init_common(bus, 8U, DEV_KIND_BALLOON, VIRTIO_DEV_BALLOON, VIRTIO_SUB_BALLOON, VIRTIO_CLASS_BALLOON,
                    0x500e0000U, 0x500f0000U, VPHONE_GICM_SPI_BASE + 7U, 2U,
                    VIRTIO_F_VERSION_1 | VIRTIO_BALLOON_F_MUST_TELL_HOST);
    vphone_pci_dev_t *dev = &bus->slots[8];
    dev->u.balloon.subpage_mask      = mask;
    dev->u.balloon.num_16k_pages     = n16k;
    dev->u.balloon.min_dram_bytes    = (min_dram_bytes <= bus->dram_size) ? min_dram_bytes : bus->dram_size;
    dev->u.balloon.target_dram_bytes = bus->dram_size;
    dev->u.balloon.auto_mode         = (min_dram_bytes > 0ULL && min_dram_bytes < bus->dram_size);
    dev->dev_cfg                     = &dev->u.balloon.cfg;
    dev->dev_cfg_len                 = sizeof(dev->u.balloon.cfg);
    return 0;
}

void vphone_pci_balloon_query(vphone_pci_bus_t *bus, uint64_t *out_current_mb,
                              uint64_t *out_target_mb, uint64_t *out_min_mb,
                              uint64_t *out_inflated_pages, uint64_t *out_reclaimed_16k,
                              bool *out_auto) {
    uint64_t cur_mb = 0, tgt_mb = 0, min_mb = 0, inf_pg = 0, rec16 = 0;
    bool auto_m = false;
    if (bus) {
        vphone_pci_dev_t *dev = &bus->slots[8];
        if (dev->attached && dev->kind == DEV_KIND_BALLOON) {
            pthread_mutex_lock(&dev->lock);
            uint64_t inf_bytes = dev->u.balloon.inflated_4k_pages * 4096ULL;
            uint64_t cur_bytes = (bus->dram_size > inf_bytes) ? (bus->dram_size - inf_bytes) : 0ULL;
            cur_mb = cur_bytes >> 20;
            tgt_mb = dev->u.balloon.target_dram_bytes >> 20;
            min_mb = dev->u.balloon.min_dram_bytes >> 20;
            inf_pg = dev->u.balloon.inflated_4k_pages;
            rec16  = dev->u.balloon.reclaimed_16k_pages;
            auto_m = dev->u.balloon.auto_mode;
            pthread_mutex_unlock(&dev->lock);
        } else {
            cur_mb = tgt_mb = bus->dram_size >> 20;
        }
    }
    if (out_current_mb)     *out_current_mb     = cur_mb;
    if (out_target_mb)      *out_target_mb      = tgt_mb;
    if (out_min_mb)         *out_min_mb         = min_mb;
    if (out_inflated_pages) *out_inflated_pages = inf_pg;
    if (out_reclaimed_16k)  *out_reclaimed_16k  = rec16;
    if (out_auto)           *out_auto           = auto_m;
}

int vphone_pci_balloon_configure(vphone_pci_bus_t *bus, int64_t target_mb,
                                 int64_t min_mb, int auto_mode) {
    if (!bus) return -1;
    vphone_pci_dev_t *dev = &bus->slots[8];
    if (!dev->attached || dev->kind != DEV_KIND_BALLOON) return -1;
    pending_irq_t irq = {0};
    pthread_mutex_lock(&dev->lock);
    if (min_mb >= 0) {
        uint64_t nb = (uint64_t)min_mb << 20;
        if (nb > bus->dram_size) nb = bus->dram_size;
        dev->u.balloon.min_dram_bytes = nb;
    }
    if (auto_mode == 0) dev->u.balloon.auto_mode = false;
    else if (auto_mode > 0) dev->u.balloon.auto_mode = true;
    if (target_mb >= 0) {
        uint64_t tb = (uint64_t)target_mb << 20;
        if (tb > bus->dram_size) tb = bus->dram_size;
        if (dev->u.balloon.min_dram_bytes > 0ULL && tb < dev->u.balloon.min_dram_bytes)
            tb = dev->u.balloon.min_dram_bytes;
        dev->u.balloon.target_dram_bytes = tb;
    } else if (dev->u.balloon.min_dram_bytes > 0ULL &&
               dev->u.balloon.target_dram_bytes < dev->u.balloon.min_dram_bytes) {
        dev->u.balloon.target_dram_bytes = dev->u.balloon.min_dram_bytes;
    }
    uint32_t want_pages = (uint32_t)((bus->dram_size - dev->u.balloon.target_dram_bytes) >> 12);
    if (want_pages != dev->u.balloon.cfg.num_pages) {
        dev->u.balloon.cfg.num_pages = want_pages;
        dev->config_generation++;
        dev_prepare_irq_locked(dev, dev->msix_config_vec, 2U, &irq);
    }
    pthread_mutex_unlock(&dev->lock);
    dispatch_irqs(bus, &irq, 1U);
    return 0;
}

bool vphone_pci_handles_ipa(const vphone_pci_bus_t *bus, uint64_t ipa) {
    return bus && ((ipa >= VPHONE_PCIE_ECAM_BASE && ipa < VPHONE_PCIE_ECAM_BASE + VPHONE_PCIE_ECAM_SIZE) ||
                   (ipa >= VPHONE_PCIE_MMIO_BASE && ipa < VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE));
}

uint64_t vphone_pci_mmio_read(vphone_pci_bus_t *bus, uint64_t ipa, uint32_t sz) {
    if (!bus || (sz != 1U && sz != 2U && sz != 4U && sz != 8U)) return mask_for_sz(sz);
    if (ipa >= VPHONE_PCIE_ECAM_BASE && ipa < VPHONE_PCIE_ECAM_BASE + VPHONE_PCIE_ECAM_SIZE) {
        atomic_fetch_add_explicit(&bus->r_cnt, 1ULL, memory_order_relaxed);
        uint32_t reg = 0; vphone_pci_dev_t *dev = ecam_slot(bus, ipa - VPHONE_PCIE_ECAM_BASE, &reg);
        if (!dev) return mask_for_sz(sz);
        pthread_mutex_lock(&dev->lock);
        uint64_t res = read_u32_window(pci_cfg_read32_locked, dev, reg, sz) & mask_for_sz(sz);
        pthread_mutex_unlock(&dev->lock);
        return res;
    }
    if (ipa >= VPHONE_PCIE_MMIO_BASE && ipa < VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE) {
        atomic_fetch_add_explicit(&bus->r_cnt, 1ULL, memory_order_relaxed);
        uint32_t b = 0, off = 0; vphone_pci_dev_t *dev = find_bar_dev(bus, ipa, &b, &off);
        return dev ? ((b == 0U) ? bar0_read(dev, off, sz) : bar1_read(dev, off, sz)) : mask_for_sz(sz);
    }
    return mask_for_sz(sz);
}

void vphone_pci_mmio_write(vphone_pci_bus_t *bus, uint64_t ipa, uint32_t sz, uint64_t val) {
    if (!bus || (sz != 1U && sz != 2U && sz != 4U && sz != 8U)) return;
    if (ipa >= VPHONE_PCIE_ECAM_BASE && ipa < VPHONE_PCIE_ECAM_BASE + VPHONE_PCIE_ECAM_SIZE) {
        atomic_fetch_add_explicit(&bus->w_cnt, 1ULL, memory_order_relaxed);
        uint32_t reg = 0; vphone_pci_dev_t *dev = ecam_slot(bus, ipa - VPHONE_PCIE_ECAM_BASE, &reg);
        if (!dev) return;
        pending_irq_t irqs[NUM_MSIX_VECTORS]; uint32_t nirq = 0;
        pthread_mutex_lock(&dev->lock);
        for (uint32_t cur = 0; cur < sz;) {
            uint32_t aligned = (reg + cur) & ~3U, dw = 0; uint8_t be = 0;
            for (; cur < sz && ((reg + cur) & ~3U) == aligned; cur++) {
                uint32_t boff = (reg + cur) & 3U;
                dw |= ((uint32_t)(uint8_t)(val >> (cur * 8U)) << (boff * 8U));
                be |= (uint8_t)(1U << boff);
            }
            pci_cfg_write32_locked(dev, aligned, dw, be, irqs, &nirq);
        }
        pthread_mutex_unlock(&dev->lock);
        dispatch_irqs(bus, irqs, nirq);
    } else if (ipa >= VPHONE_PCIE_MMIO_BASE && ipa < VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE) {
        atomic_fetch_add_explicit(&bus->w_cnt, 1ULL, memory_order_relaxed);
        uint32_t b = 0, off = 0; vphone_pci_dev_t *dev = find_bar_dev(bus, ipa, &b, &off);
        if (dev) { if (b == 0U) bar0_write(dev, off, sz, val); else bar1_write(dev, off, sz, val); }
    }
}

void vphone_pci_get_stats(const vphone_pci_bus_t *bus, uint64_t *r_cnt, uint64_t *w_cnt,
                          uint64_t *msi_cnt, uint64_t *fb_cnt) {
    if (r_cnt)   *r_cnt   = bus ? atomic_load_explicit(&bus->r_cnt, memory_order_relaxed) : 0ULL;
    if (w_cnt)   *w_cnt   = bus ? atomic_load_explicit(&bus->w_cnt, memory_order_relaxed) : 0ULL;
    if (msi_cnt) *msi_cnt = bus ? atomic_load_explicit(&bus->msi_cnt, memory_order_relaxed) : 0ULL;
    if (fb_cnt)  *fb_cnt  = bus ? atomic_load_explicit(&bus->fb_cnt, memory_order_relaxed) : 0ULL;
}

/* ---- Generic Apple (0x106b) / Custom VirtIO-PCI Device Transport API ---- */
vphone_pci_dev_t *vphone_pci_attach_custom(vphone_pci_bus_t *bus,
                                           const vphone_pci_custom_virtio_desc_t *desc,
                                           const vphone_pci_custom_virtio_ops_t *ops,
                                           void *ctx) {
    if (!bus || !desc || desc->num_queues == 0U || desc->num_queues > VIRTIO_MAX_Q) return NULL;
    uint8_t slot = desc->slot;
    if (slot == 0U) {
        for (uint8_t s = VPHONE_PCI_SLOT_VT; s < MAX_PCI_SLOTS; s++) {
            if (!bus->slots[s].attached) { slot = s; break; }
        }
    }
    if (slot == 0U || slot >= MAX_PCI_SLOTS || bus->slots[slot].attached) return NULL;

    uint64_t bar0_64 = VPHONE_PCIE_MMIO_BASE + (uint64_t)(slot - 1U) * 0x20000ULL;
    uint64_t bar1_64 = bar0_64 + 0x10000ULL;
    if (bar1_64 + BAR1_SIZE > VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE) return NULL;

    uint16_t vendor_id = desc->vendor_id ? desc->vendor_id : VIRTIO_PCI_VENDOR;
    uint16_t sub_vendor = desc->subsystem_vendor_id ? desc->subsystem_vendor_id : vendor_id;
    uint16_t sub_id = desc->subsystem_id ? desc->subsystem_id : desc->device_id;
    uint8_t rev_id = desc->revision_id ? desc->revision_id : VIRTIO_PCI_REV;
    uint64_t feats = desc->device_features ? desc->device_features : VIRTIO_F_VERSION_1;
    uint32_t spi = VPHONE_GICM_SPI_BASE + (uint32_t)(slot - 1U);

    dev_init_common(bus, slot, DEV_KIND_CUSTOM, desc->device_id, sub_id, desc->class_code,
                    (uint32_t)bar0_64, (uint32_t)bar1_64, spi, desc->num_queues, feats);
    vphone_pci_dev_t *dev = &bus->slots[slot];
    dev->vendor_id = vendor_id;
    dev->subsystem_vendor_id = sub_vendor;
    dev->revision_id = rev_id;
    dev->dev_cfg = desc->dev_cfg;
    dev->dev_cfg_len = desc->dev_cfg ? desc->dev_cfg_len : 0U;
    if (ops) dev->u.custom.ops = *ops;
    dev->u.custom.ctx = ctx;
    return dev;
}

bool vphone_vq_has_avail(vphone_pci_dev_t *dev, uint16_t qid) {
    if (!dev || !dev->attached || !dev->bus) return false;
    pthread_mutex_lock(&dev->lock);
    bool avail = (qid < dev->num_queues) ? vq_has_avail(dev->bus, &dev->vqs[qid]) : false;
    pthread_mutex_unlock(&dev->lock);
    return avail;
}

bool vphone_vq_pop(vphone_pci_dev_t *dev, uint16_t qid, uint16_t *out_head, vphone_vq_chain_t *out_chain) {
    if (!dev || !dev->attached || !dev->bus || !out_head || !out_chain) return false;
    pthread_mutex_lock(&dev->lock);
    bool ok = (qid < dev->num_queues) ? vq_pop(dev->bus, &dev->vqs[qid], out_head, out_chain) : false;
    pthread_mutex_unlock(&dev->lock);
    return ok;
}

uint32_t vphone_vq_read_chain(const vphone_vq_chain_t *chain, uint32_t off, void *dst, uint32_t len) {
    if (!chain || !dst || len == 0U) return 0U;
    return iov_copy(chain->r, chain->nr, off, dst, len, false);
}

uint32_t vphone_vq_write_chain(const vphone_vq_chain_t *chain, uint32_t off, const void *src, uint32_t len) {
    if (!chain || !src || len == 0U) return 0U;
    return iov_copy(chain->w, chain->nw, off, (void *)(uintptr_t)src, len, true);
}

void vphone_vq_complete(vphone_pci_dev_t *dev, uint16_t qid, uint16_t head, uint32_t used_len) {
    if (!dev || !dev->attached || !dev->bus) return;
    pending_irq_t irq = {0};
    pthread_mutex_lock(&dev->lock);
    if (qid < dev->num_queues && dev->vqs[qid].enable) {
        bool notify = false;
        vq_push(dev->bus, &dev->vqs[qid], head, used_len, &notify);
        if (notify) dev_prepare_irq_locked(dev, dev->vqs[qid].msix_vector, 1U, &irq);
    }
    pthread_mutex_unlock(&dev->lock);
    if (irq.fire) dispatch_irqs(dev->bus, &irq, 1U);
}

void vphone_pci_dev_notify_config(vphone_pci_dev_t *dev) {
    if (!dev || !dev->attached || !dev->bus) return;
    pending_irq_t irq = {0};
    pthread_mutex_lock(&dev->lock);
    dev->config_generation++;
    dev_prepare_irq_locked(dev, dev->msix_config_vec, 2U, &irq);
    pthread_mutex_unlock(&dev->lock);
    if (irq.fire) dispatch_irqs(dev->bus, &irq, 1U);
}

uint64_t vphone_pci_dev_driver_features(vphone_pci_dev_t *dev) {
    if (!dev || !dev->attached) return 0ULL;
    pthread_mutex_lock(&dev->lock);
    uint64_t f = dev->driver_features;
    pthread_mutex_unlock(&dev->lock);
    return f;
}

uint8_t vphone_pci_dev_status(vphone_pci_dev_t *dev) {
    if (!dev || !dev->attached) return 0U;
    pthread_mutex_lock(&dev->lock);
    uint8_t st = dev->device_status;
    pthread_mutex_unlock(&dev->lock);
    return st;
}

void *vphone_pci_gpa_to_hva(vphone_pci_dev_t *dev, uint64_t gpa, uint64_t len) {
    if (!dev || !dev->bus) return NULL;
    return gpa_to_host(dev->bus, gpa, len);
}
