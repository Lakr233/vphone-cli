#pragma once

#include "vphone_hv_blkio.h"
#include "vphone_hv_periph.h"
#include "vphone_hv_qos.h"

#include <AudioToolbox/AudioToolbox.h>
#include <dispatch/dispatch.h>
#include <stdatomic.h>

enum {
    MAX_PCI_SLOTS = 32, VIRTIO_PCI_VENDOR = 0x1af4, VIRTIO_PCI_REV = 0x01,
    VIRTIO_DEV_NET = 0x1041, VIRTIO_DEV_BLK = 0x1042, VIRTIO_DEV_RNG = 0x1044,
    VIRTIO_DEV_BALLOON = 0x1045, VIRTIO_DEV_INPUT = 0x1052, VIRTIO_DEV_VSOCK = 0x1053,
    VIRTIO_DEV_SND = 0x1059, VIRTIO_DEV_FS = 0x105a,
    VIRTIO_SUB_NET = 1, VIRTIO_SUB_BLK = 2, VIRTIO_SUB_RNG = 4, VIRTIO_SUB_BALLOON = 5,
    VIRTIO_SUB_INPUT = 18, VIRTIO_SUB_VSOCK = 0x13, VIRTIO_SUB_SND = 25, VIRTIO_SUB_FS = 26,
    VIRTIO_CLASS_NET = 0x020000, VIRTIO_CLASS_BLK = 0x018000, VIRTIO_CLASS_VSOCK = 0x028000,
    VIRTIO_CLASS_RNG = 0x00ff00, VIRTIO_CLASS_BALLOON = 0x050000, VIRTIO_CLASS_FS = 0x018000,
    VIRTIO_CLASS_INPUT_TOUCH = 0x098000,
    VIRTIO_CLASS_INPUT_KBD = 0x090000, VIRTIO_CLASS_SND = 0x040100,
    PCI_CMD_MEMORY = 2, PCI_CMD_BUS_MASTER = 4, PCI_CMD_INTX_DISABLE = 1U << 10,
    PCI_CMD_WRITABLE_MASK = PCI_CMD_MEMORY | PCI_CMD_BUS_MASTER | PCI_CMD_INTX_DISABLE,
    PCI_STATUS_INT_STATUS = 8, PCI_STATUS_CAP_LIST = 16, PCI_CAP_VNDR = 9, PCI_CAP_MSIX = 0x11,
    VIRTIO_PCI_CAP_SHARED_MEMORY_CFG = 8,
    PCI_MSIX_ENABLE = 1U << 15, PCI_MSIX_FUNC_MASK = 1U << 14, NUM_MSIX_VECTORS = 8,
    BAR0_SIZE = 0x10000, BAR1_SIZE = 0x8000, BAR0_STRIDE = 0x4000,
    BAR2_DAX_DEFAULT_BASE = 0x60000000U, BAR2_DAX_SIZE = 0x04000000U,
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
#define VIRTIO_RING_F_INDIRECT_DESC (1ULL << 28)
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
struct virtio_fs_config { char tag[36]; uint32_t num_request_queues; } __attribute__((packed));

struct vphone_pci_fs_state;

enum { VQ_DESC = 0, VQ_DRIVER = 1, VQ_DEVICE = 2 };
typedef enum {
    DEV_KIND_NONE = 0, DEV_KIND_BLK, DEV_KIND_VSOCK, DEV_KIND_NET,
    DEV_KIND_RNG, DEV_KIND_INPUT, DEV_KIND_SND, DEV_KIND_BALLOON, DEV_KIND_FS, DEV_KIND_CUSTOM
} dev_kind_t;
typedef struct { uint16_t size, msix_vector, enable, last_avail_idx; uint64_t ring_addr[3]; } virtq_t;
typedef struct {
    bool active, is_loopback, connecting, pending_shut_wr, credit_pending, credit_requested;
    int fd;
    uint64_t local_cid, peer_cid, connect_ms;
    uint64_t reply_deadline; /* host uptime (ns), never snapshotted */
    uint32_t local_port, peer_port;
    uint32_t rx_cnt, last_cred_rx, tx_cnt, peer_buf_alloc, peer_fwd_cnt, shutdown_flags;
    uint32_t credit_requests, piggyback_updates;
    uint8_t *out_buf;
    uint32_t out_len, out_off, out_cap;
} vsock_conn_t;
typedef struct {
    bool active; uint32_t guest_port; int listen_fd; char *unix_sock_path;
} vsock_listener_t;
typedef struct snd_aq_ctx {
    bool is_input;
    /* Output only: play out what is queued before disposing (guest STOP). */
    bool drain;
    bool enqueued;
    _Atomic uint32_t drain_state;
    _Atomic uint32_t refs;
    uint32_t bytes_per_sec;
    AudioQueueRef aq;
    dispatch_source_t drain_timer;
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
    uint32_t fallback_spi, class_code, bar[3], bar_size[3], device_feature_sel, driver_feature_sel;
    uint16_t vendor_id, device_id, subsystem_vendor_id, subsystem_id, pci_cmd, msix_ctrl, msix_nvec, msix_config_vec, queue_sel, num_queues;
    uint8_t revision_id, cache_line_size, irq_line, device_status, config_generation, isr_status;
    uint64_t msix_pba, device_features, driver_features;
    const void *dev_cfg; uint32_t dev_cfg_len;
    uint32_t msix_table[NUM_MSIX_VECTORS][4]; /* [0]=addr_lo, [1]=addr_hi, [2]=data, [3]=ctrl */
    virtq_t vqs[VIRTIO_MAX_Q];
    pthread_mutex_t lock;
    union {
        struct {
            int fd; bool read_only; uint64_t base_offset, size_bytes; struct virtio_blk_config cfg;
            pthread_cond_t cond; pthread_t thread; bool thread_running;
            _Atomic bool stop; /* Set under the lock; the worker also polls it without */
            _Atomic uint32_t kicked, sleeping;
            void *batch; /* The request queue of a plain image */
            struct vphone_pci_blkio *engine; /* Serves the disk instead of fd when set */
            vphone_blktrace_t *trace; uint32_t inject_read_us, inject_write_us; /* Plain images only */
        } blk;
        struct {
            struct virtio_vsock_config cfg;
            vsock_listener_t listeners[VSOCK_MAX_LISTENERS];
            vsock_conn_t conns[VSOCK_MAX_CONNS];
            int wakeup_pipe[2]; uint32_t next_host_port; pthread_t thread; bool thread_running, stop;
        } vsock;
        struct {
            struct virtio_net_config cfg; uint64_t tx_packets, rx_packets;
            int dgram_fd, polled_fd, wakeup_pipe[2];
            pthread_cond_t fd_cv;
            pthread_t thread; bool thread_running, stop;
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
            uint8_t *cap_ring;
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
            struct virtio_fs_config cfg;
            struct vphone_pci_fs_state *state;
        } fs;
        struct {
            vphone_pci_custom_virtio_ops_t ops;
            void *ctx;
            uint8_t snap_state;
        } custom;
    } u;
};

struct vphone_pci_bus {
    atomic_bool quiesce_req;
    atomic_int  workers_paused;
    pthread_mutex_t quiesce_lock;
    pthread_cond_t  quiesce_cv;
    uint8_t *guest_ram; uint64_t dram_base, dram_size;
    uint8_t *ram_shared;
    vphone_msi_fn msi_cb; void *msi_ctx;
    _Atomic uint64_t r_cnt, w_cnt, msi_cnt, fb_cnt;
    vphone_pci_dev_t slots[MAX_PCI_SLOTS];
};

/* Core IRQ, device init & virtqueue helpers (vphone_hv_pci.c) */
void     vphone_pci_int_dispatch_irqs(vphone_pci_bus_t *bus, const pending_irq_t *irqs, uint32_t n);
void     vphone_pci_int_dev_prepare_irq_locked(vphone_pci_dev_t *dev, uint16_t vec, uint8_t isr_bit, pending_irq_t *out);
void     vphone_pci_int_dev_init_common(vphone_pci_bus_t *bus, uint8_t slot, dev_kind_t kind, uint16_t dev_id,
                                        uint16_t sub_id, uint32_t cls, uint32_t bar0, uint32_t bar1,
                                        uint32_t spi, uint16_t nq, uint64_t features);
bool     vphone_pci_int_vq_has_avail(vphone_pci_bus_t *bus, const virtq_t *vq);
bool     vphone_pci_int_vq_pop(vphone_pci_bus_t *bus, virtq_t *vq, uint16_t *out_head, vq_chain_t *out);
bool     vphone_pci_int_vq_push(vphone_pci_bus_t *bus, virtq_t *vq, uint16_t head, uint32_t wlen, bool *want_irq);
uint32_t vphone_pci_int_iov_copy(const iov_seg_t *segs, uint32_t nseg, uint32_t off,
                                 void *buf, uint32_t len, bool to_iov);

/* VirtIO-blk, VirtIO-rng & VirtIO-balloon backend entrypoints (vphone_hv_pci_blk.c) */
void vphone_pci_int_blk_wakeup_worker(vphone_pci_dev_t *dev);
void vphone_pci_int_blk_on_reset_locked(vphone_pci_dev_t *dev);
const char *vphone_pci_int_blk_id(uint8_t apple_role);
void vphone_pci_int_rng_handle_queue_locked(vphone_pci_dev_t *dev, pending_irq_t *irq);
void vphone_pci_int_balloon_handle_queue_locked(vphone_pci_dev_t *dev, uint16_t qid, pending_irq_t *irq);

/* VirtIO-blk on the asynchronous engine: remote disks (vphone_hv_pci_blkio.c) */
struct vphone_pci_blkio *vphone_pci_int_blkio_open(const char *url, bool read_only, const vphone_blkio_options_t *opts,
                                                   uint64_t *out_bytes);
void  vphone_pci_int_blkio_bind(vphone_pci_dev_t *dev, struct vphone_pci_blkio *b);
void *vphone_pci_int_blkio_worker(void *arg);
void  vphone_pci_int_blkio_on_reset_locked(vphone_pci_dev_t *dev);
void  vphone_pci_int_blkio_wake_locked(vphone_pci_dev_t *dev);
int      vphone_pci_int_blkio_flush(vphone_pci_dev_t *dev);
uint64_t vphone_pci_int_blkio_size(const struct vphone_pci_blkio *b);
void  vphone_pci_int_blkio_close(struct vphone_pci_blkio *b);
void  vphone_pci_int_blk_measure(vphone_pci_dev_t *dev, const vq_chain_t *ch, uint64_t t_pop, uint8_t status, uint32_t depth);

/* VirtIO-vsock & VirtIO-net backend entrypoints (vphone_hv_pci_net.c) */
typedef struct {
    bool requesting;
    uint32_t peer_port, local_port, tx_cnt, peer_fwd_cnt, peer_buf_alloc;
    uint32_t credit_requests, piggyback_updates;
} vsock_credit_log_t;
bool vphone_pci_int_vsock_close_conn_locked(vsock_conn_t *c, vsock_credit_log_t *log_out);
void vphone_pci_int_vsock_log_flush(const vsock_credit_log_t *logs, uint32_t count);
void vphone_pci_int_vsock_wakeup_worker(vphone_pci_dev_t *dev);
void vphone_pci_int_vsock_handle_tx_locked(vphone_pci_dev_t *dev, pending_irq_t *irqs, uint32_t *nirq,
                                           uint32_t max_irqs, vsock_credit_log_t *logs, uint32_t *nlog,
                                           uint32_t max_logs);
void vphone_pci_int_net_wakeup_worker(vphone_pci_dev_t *dev);
void vphone_pci_int_net_handle_tx_locked(vphone_pci_dev_t *dev, pending_irq_t *irq);

/* VirtIO-input & VirtIO-snd backend entrypoints (vphone_hv_pci_media.c) */
void vphone_pci_int_input_cfg_write_locked(vphone_pci_dev_t *dev, uint32_t coff, uint32_t sz, uint64_t val);
void vphone_pci_int_input_drain_events_locked(vphone_pci_dev_t *dev, pending_irq_t *irq);
void vphone_pci_int_input_handle_statusq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq);
void vphone_pci_int_snd_aq_dispose_list(snd_aq_ctx_t *list);
void vphone_pci_int_snd_handle_controlq_locked(vphone_pci_dev_t *dev, pending_irq_t *irqs, uint32_t *nirq,
                                               uint32_t max_irqs, snd_aq_ctx_t **dispose_aq);
void vphone_pci_int_snd_handle_txq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq);
void vphone_pci_int_snd_handle_rxq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq);

/* VirtIO-fs + BAR2 DAX backend entrypoints (vphone_hv_pci_fs.c) */
void vphone_pci_int_fs_wakeup_worker(vphone_pci_dev_t *dev);
void vphone_pci_int_fs_on_reset(vphone_pci_dev_t *dev);
void vphone_pci_int_fs_sync_dax(vphone_pci_dev_t *dev);
void vphone_pci_int_fs_destroy(vphone_pci_dev_t *dev);

static inline void vphone_pci_worker_quiesce_point(vphone_pci_bus_t *bus) {
    if (!bus || !atomic_load_explicit(&bus->quiesce_req, memory_order_acquire)) return;
    pthread_mutex_lock(&bus->quiesce_lock);
    atomic_fetch_add_explicit(&bus->workers_paused, 1, memory_order_acq_rel);
    while (atomic_load_explicit(&bus->quiesce_req, memory_order_acquire)) {
        pthread_cond_wait(&bus->quiesce_cv, &bus->quiesce_lock);
    }
    atomic_fetch_sub_explicit(&bus->workers_paused, 1, memory_order_acq_rel);
    pthread_mutex_unlock(&bus->quiesce_lock);
}

void vphone_pci_int_snd_restore_queues(vphone_pci_dev_t *d);

/* Virtqueue & reset helpers (vphone_hv_pci_vq.c) */
void *vphone_pci_int_gpa_to_host(vphone_pci_bus_t *bus, uint64_t gpa, uint64_t len);
void vphone_pci_int_dev_flush_pending_msix_locked(vphone_pci_dev_t *dev, pending_irq_t *out, uint32_t *cnt);
void vphone_pci_int_dev_virtio_reset_locked(vphone_pci_dev_t *dev, snd_aq_ctx_t **dispose_aq);
