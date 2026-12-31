#pragma once

#include "vphone_hv_usb.h"
#include "vphone_hv_qos.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/uio.h>
#include <time.h>

/* ---------- Constants & Wire Structures ---------- */

enum {
    USB_MAX_MEM_REGIONS        = 4,
    USB_MAX_EP_SLOTS           = 32,
    USB_SIMPLE_VQ_CAP          = 64,
    USB_SIMPLE_DESC_NEXT       = 0x0001,
    USB_SIMPLE_DESC_WRITE      = 0x0002,
    USB_SIMPLE_DESC_COMPLETE   = 0x8000,
    USB_APPLE_VID              = 0x05ac,
    USB_PID_WTF                = 0x1222,
    USB_PID_DFU                = 0x1227,
    USB_PID_RECOVERY_1         = 0x1280,
    USB_PID_RECOVERY_2         = 0x1281,
    USB_PID_RECOVERY_3         = 0x1282,
    USB_PID_RECOVERY_4         = 0x1283,
    USB_PID_PORT_DFU           = 0xf014,
    USB_DEFAULT_TIMEOUT_MS     = 5000,
    USB_MAX_ENUM_DESC          = 2048,
    USB_MAX_RPC_CLIENTS        = 32,
    USBMUX_MAX_CLIENTS         = 32,
    USBMUX_MAX_MSG             = 256 * 1024,
    USBMUX_CLIENT_MAX_OUT      = 1024 * 1024,
    USBMUX_HDR_LEN             = 16,
    USBMUX_VERSION_BINARY      = 0,
    USBMUX_VERSION_PLIST       = 1,
    USBMUX_MSG_RESULT          = 1,
    USBMUX_MSG_CONNECT         = 2,
    USBMUX_MSG_LISTEN          = 3,
    USBMUX_MSG_PLIST           = 8,
    USBMUX_RESULT_OK           = 0,
    USBMUX_RESULT_BADCOMMAND   = 1,
    USBMUX_RESULT_BADDEV       = 2,
    USBMUX_RESULT_CONNREFUSED  = 3,
    USBMUX_RESULT_BADVERSION   = 6,
    MUX_PROTO_VERSION          = 0,
    MUX_PROTO_TCP              = 6,
    MUX_TCP_FIN                = 0x01,
    MUX_TCP_SYN                = 0x02,
    MUX_TCP_RST                = 0x04,
    MUX_TCP_PSH                = 0x08,
    MUX_TCP_ACK                = 0x10,
    MUX_MAX_CONNS              = 16,
    MUX_BULK_BUF_SZ            = 65536,
    USB_EVT_POOL_CAP           = 16,
    USB_EVT_INLINE_CAP         = 16384,
};

#define MUX_MAGIC 0xfeedfaceU

typedef enum {
    USB_TRANSPORT_NONE   = 0,
    USB_TRANSPORT_SIMPLE = 1,
    USB_TRANSPORT_PCI    = 2,
} usb_transport_t;

/* Bus reset owed to a guest that was restored from a snapshot. */
typedef enum {
    USB_RESTORE_RESET_NONE    = 0,
    USB_RESTORE_RESET_PENDING = 1,
    USB_RESTORE_RESET_RUNNING = 2,
} usb_restore_reset_t;

typedef struct __attribute__((packed)) {
    uint64_t addr;
    uint32_t len;
    uint16_t count;
    uint16_t flags;
} simple_virtio_desc_t;

typedef struct __attribute__((packed)) {
    uint32_t length;
    uint8_t  endpoint;
    uint8_t  type;
} usb_vq0_evt_hdr_t;

typedef struct __attribute__((packed)) {
    uint8_t type;
    uint8_t endpoint;
} usb_vq1_cmd_hdr_t;

typedef struct __attribute__((packed)) {
    uint8_t  bm_request_type;
    uint8_t  b_request;
    uint16_t w_value;
    uint16_t w_index;
    uint16_t w_length;
} usb_setup_pkt_t;

typedef struct __attribute__((packed)) {
    uint32_t length;
    uint32_t version;
    uint32_t message;
    uint32_t tag;
} usbmuxd_hdr_t;

typedef struct __attribute__((packed)) {
    uint32_t protocol;
    uint32_t length;
    uint32_t magic;
    uint16_t tx_seq;
    uint16_t rx_seq;
} mux_v2_hdr_t;

typedef struct __attribute__((packed)) {
    uint32_t major;
    uint32_t minor;
    uint32_t padding;
} mux_version_body_t;

typedef struct __attribute__((packed)) {
    uint16_t sport;
    uint16_t dport;
    uint32_t seq;
    uint32_t ack;
    uint8_t  off_res;
    uint8_t  flags;
    uint16_t window;
    uint16_t checksum;
    uint16_t urg_ptr;
} mux_tcp_hdr_t;

/* ---------- Internal State ---------- */

typedef struct {
    uint8_t *host_ptr;
    uint64_t ipa_base;
    uint64_t size;
} usb_mem_region_t;

typedef struct usb_pending_evt {
    usb_vq0_evt_hdr_t       hdr;
    bool                    has_setup;
    bool                    from_pool;
    uint8_t                 setup[8];
    uint8_t                *payload;
    uint32_t                payload_len;
    uint32_t                short_retries;
    uint32_t                slot_gen;
    struct usb_pending_evt *next;
    uint8_t                 inline_buf[USB_EVT_INLINE_CAP];
} usb_pending_evt_t;

typedef struct {
    bool           in_flight;
    bool           completed;
    bool           paused;
    bool           pause_pending;
    bool           cancelled;
    uint32_t       generation;
    uint32_t       active_gen;
    int32_t        status;
    uint8_t       *rx_buf;
    uint32_t       rx_len;
    uint32_t       rx_cap;
    pthread_cond_t done_cv;
} usb_ep_slot_t;

typedef enum {
    USBMUX_CLI_CONTROL  = 0,
    USBMUX_CLI_LISTENER = 1,
    USBMUX_CLI_STREAM   = 2,
} usbmux_cli_mode_t;

typedef struct {
    bool              active;
    int               fd;
    usbmux_cli_mode_t mode;
    uint16_t          local_port;
    uint16_t          remote_port;
    uint32_t          tx_seq;
    uint32_t          rx_seq;
    uint32_t          peer_ack;
    uint32_t          peer_wnd;
    uint32_t          connect_tag;
    bool              syn_sent;
    bool              established;
    bool              notified_attached;
    uint8_t          *out_buf;
    size_t            out_len;
    size_t            out_off;
    size_t            out_cap;
    bool              close_after_flush;
    bool              pending_ack;
    bool              rst_after_ack;
    uint64_t          rst_deadline_ns;
} usbmux_client_t;

struct vphone_usb {
    pthread_mutex_t     lock;
    pthread_mutex_t     xfer_lock;
    pthread_mutex_t     vq0_drain_lock;
    pthread_mutex_t     vq1_drain_lock;
    pthread_cond_t      reset_cv;

    /* Guest memory regions for SimpleVirtioDevice DMA */
    uint8_t            *guest_ram;
    uint64_t            dram_base;
    uint64_t            dram_size;
    usb_mem_region_t    mem_regions[USB_MAX_MEM_REGIONS];
    uint32_t            num_mem_regions;

    /* VirtIO-PCI transport callbacks */
    vphone_usb_vq_ops_t vq_ops;
    void               *vq_ctx;
    bool                has_vq_ops;

    /* Active guest transport & enable registers */
    usb_transport_t     transport;
    uint32_t            simple_enable;  /* +0x400 */
    uint32_t            simple_status;  /* +0x404 */
    uint32_t            simple_qsel;    /* +0x410 */
    uint32_t            disabled;       /* +0x420 / PCI dev cfg +0x00 */

    /* SimpleVirtioDevice submitted VQ 0 descriptor GPAs */
    uint64_t            simple_vq0[USB_SIMPLE_VQ_CAP];
    uint32_t            simple_vq0_head;
    uint32_t            simple_vq0_tail;
    uint32_t            simple_vq0_count;

    /* Host -> Guest pending event FIFO & reusable slab free-list */
    usb_pending_evt_t  *evt_head;
    usb_pending_evt_t  *evt_tail;
    usb_pending_evt_t  *evt_pool_head;
    uint32_t            evt_pool_count;

    /* Per-endpoint synchronous transaction state */
    usb_ep_slot_t       eps[USB_MAX_EP_SLOTS];
    bool                reset_in_flight;
    bool                reset_completed;
    usb_restore_reset_t restore_reset;

    /* Enumerated USB device identity */
    bool                guest_present;
    bool                enumerated;
    bool                connected;
    uint32_t            generation;
    uint64_t            fallback_ecid;
    uint64_t            ecid;
    uint16_t            vid;
    uint16_t            pid;
    uint16_t            bcd_device;
    uint8_t             cur_config;
    uint8_t             cur_interface;
    uint8_t             cur_alt_setting;
    uint8_t             mux_config_val;
    uint8_t             mux_ep_in;
    uint8_t             mux_ep_out;
    char                serial_string[256];
    char                product_string[128];
    char                buid[64];

    /* While a USB/IP client has the device, only its transfers reach the guest. */
    bool                exported;
    struct vphone_usb_export *usb_export;
    bool                guest_paused;
    uint64_t            guest_resumed_ns;
    pthread_mutex_t     export_lock; /* one start or stop at a time */

    /* DFU/Recovery Unix RPC server */
    char               *usb_sock_path;
    int                 usb_listen_fd;
    int                 usb_wakeup_pipe[2];
    pthread_t           usb_thread;
    bool                usb_thread_running;
    int                 rpc_client_fds[USB_MAX_RPC_CLIENTS];
    uint32_t            active_rpc_workers;
    pthread_cond_t      rpc_workers_cv;

    /* User-space usbmuxd Unix server */
    char               *usbmuxd_sock_path;
    int                 usbmuxd_listen_fd;
    int                 usbmuxd_wakeup_pipe[2];
    pthread_t           usbmuxd_thread;
    bool                usbmuxd_thread_running;
    usbmux_client_t     usbmux_clients[USBMUX_MAX_CLIENTS];
    uint16_t            next_mux_sport;
    pthread_mutex_t     mux_tx_lock;
    uint16_t            mux_tx_pkt_seq;
    uint16_t            mux_rx_pkt_seq;
    bool                mux_version_negotiated;
    pthread_cond_t      mux_rx_cv;
    pthread_t           mux_rx_thread;
    bool                mux_rx_thread_running;

    _Atomic bool        stop;

    /* Diagnostics */
    _Atomic uint64_t    stat_ctrl;
    _Atomic uint64_t    stat_bulk;
    _Atomic uint64_t    stat_resets;
    _Atomic uint64_t    stat_vq0;
    _Atomic uint64_t    stat_vq1;
    _Atomic uint64_t    stat_usbmux;
};

/* ---------- Inline Helpers ---------- */

static inline uint32_t vphone_usb_int_ep_to_slot(uint8_t ep) {
    return (uint32_t)(ep & 0x0fU) | ((ep & 0x80U) ? 16U : 0U);
}

/* ---------- Cross-TU Internal Functions ---------- */

/* vphone_hv_usb.c */
void vphone_usb_int_set_nosigpipe(int fd);
void vphone_usb_int_set_nonblock(int fd);
void vphone_usb_int_wakeup_pipe_signal(int wfd);
void vphone_usb_int_wakeup_pipe_drain(int rfd);
bool vphone_usb_int_fd_read_exact(int fd, void *buf, size_t len, uint32_t timeout_ms);
bool vphone_usb_int_fd_write_exact(int fd, const void *buf, size_t len, uint32_t timeout_ms);
bool vphone_usb_int_fd_writev_exact(int fd, struct iovec *iov, int iovcnt, uint32_t timeout_ms);
usb_pending_evt_t *vphone_usb_int_evt_alloc_locked(vphone_usb_t *usb);
void vphone_usb_int_evt_free_locked(vphone_usb_t *usb, usb_pending_evt_t *ev);
void vphone_usb_int_evt_free(vphone_usb_t *usb, usb_pending_evt_t *ev);
uint64_t vphone_usb_int_monotonic_deadline_ns(uint32_t timeout_ms);
/* True if the other end of the TCP connection `fd` is a socket of a process that runs as this user. */
bool     vphone_usb_int_is_own_client(int fd);
int vphone_usb_int_cond_timedwait_until(pthread_cond_t *cv,
                                        pthread_mutex_t *mtx,
                                        uint64_t deadline_ns);
bool vphone_usb_int_is_boot_mode_pid(uint16_t pid);
bool vphone_usb_int_is_usbmux_device_locked(const vphone_usb_t *usb);
void vphone_usb_int_disconnect_locked(vphone_usb_t *usb);

/* vphone_hv_usb_transport.c */
void vphone_usb_int_drain_vq0(vphone_usb_t *usb);

/* vphone_hv_usb_xfer.c */
int32_t vphone_usb_int_do_control_transfer(vphone_usb_t *usb,
                                           uint8_t bm_request_type, uint8_t b_request,
                                           uint16_t w_value, uint16_t w_index,
                                           uint8_t *data, uint16_t w_length,
                                           uint32_t timeout_ms, uint32_t *out_transferred);
int32_t vphone_usb_int_do_bulk_transfer(vphone_usb_t *usb,
                                        uint8_t endpoint, uint8_t *data,
                                        uint32_t length, uint32_t timeout_ms,
                                        uint32_t *out_transferred);
int32_t vphone_usb_int_do_bus_reset(vphone_usb_t *usb, uint32_t timeout_ms);
/* The same for the USB/IP client, which has the device to itself. */
int32_t vphone_usb_int_export_control_transfer(vphone_usb_t *usb, const uint8_t setup[8], uint8_t *data,
                                               uint32_t timeout_ms, uint32_t *out_transferred);
int32_t vphone_usb_int_export_bulk_transfer(vphone_usb_t *usb, uint8_t endpoint, uint8_t *data,
                                            uint32_t length, uint32_t *out_transferred);
int32_t vphone_usb_int_export_bus_reset(vphone_usb_t *usb, uint32_t timeout_ms);
/* Ends every bulk transfer soon. Those that move data at this moment may lose it. */
void vphone_usb_int_cancel_bulk_transfers_locked(vphone_usb_t *usb, bool writes_too);
bool vphone_usb_int_bulk_idle_locked(const vphone_usb_t *usb);
bool vphone_usb_int_ensure_enumerated(vphone_usb_t *usb);

/* vphone_hv_usb_export.c */
void vphone_usb_int_export_device_gone_locked(vphone_usb_t *usb);
void vphone_usb_int_export_destroy(vphone_usb_t *usb);

/* vphone_hv_usb_rpc.c */
void *vphone_usb_int_rpc_server_main(void *arg);

/* vphone_hv_usb_mux_plist.c */
bool vphone_usb_int_usbmux_client_queue_bytes_locked(usbmux_client_t *cli,
                                                     const void *data, size_t len);
/* Pair records (vphone_hv_usb_pair.c). The path is where the record of `id`, a UDID, is kept. */
bool  vphone_usb_int_pair_records_allowed(int cfd);
bool  vphone_usb_int_pair_record_path(const vphone_usb_t *usb, const char *id, char *out, size_t out_sz);
char *vphone_usb_int_pair_record_load(const char *path);
bool  vphone_usb_int_pair_record_save(const char *path, const char *request);
bool  vphone_usb_int_pair_record_delete(const char *path);

void vphone_usb_int_usbmux_client_queue_result_locked(usbmux_client_t *cli,
                                                      uint32_t tag, int number);
void vphone_usb_int_usbmux_handle_plist_request(vphone_usb_t *usb, usbmux_client_t *cli,
                                                int cfd, uint32_t tag, const char *xml);
void vphone_usb_int_usbmux_broadcast_device_state(vphone_usb_t *usb);

/* vphone_hv_usb_mux.c */
bool vphone_usb_int_mux_send_version_packet(vphone_usb_t *usb, uint8_t ep_out);
int32_t vphone_usb_int_mux_send_tcp_packet(
    vphone_usb_t *usb,
    uint8_t ep_out,
    usbmux_client_t *cli,
    int expected_fd,
    uint16_t sport,
    uint16_t dport,
    uint8_t flags,
    const uint8_t *payload,
    uint32_t payload_len
);
void *vphone_usb_int_mux_rx_worker_main(void *arg);
void *vphone_usb_int_usbmuxd_server_main(void *arg);
