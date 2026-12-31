#ifndef VPHONE_HV_EMBED_H
#define VPHONE_HV_EMBED_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <CoreGraphics/CGImage.h>
#include <IOSurface/IOSurfaceRef.h>
#include <mach/port.h>

#include "vphone_hv_blkio_options.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct vphone_hv_session vphone_hv_session_t;

typedef void (*vphone_hv_exit_cb)(int exit_code, const char *reason, void *ctx);

typedef struct vphone_hv_config {
    /* Firmware directory containing staged kernelcache, DeviceTree, StaticTrustCache, optional ramdisk/sep-firmware. */
    const char *fw_dir;
    /* Raw guest disk image (Disk.img), remote disk URL (nbd://, nbd+unix://, file://), or host://root with disk_io.host. */
    const char *disk_path;
    /* Optional NVRAM storage path. */
    const char *nvram_path;
    /* Optional SEP ROM path (OpenSEP.bin). */
    const char *sep_rom_path;
    /* Optional SEP storage path (SEPStorage). */
    const char *sep_storage_path;
    /* Unix socket path for guest vsock port 1339 (vphoned HTTP/WebSocket/shell/BT-HCI). */
    const char *vsock_control_sock;
    /* Optional Unix socket path for guest vsock port 1338 (virtual camera). */
    const char *vsock_camera_sock;
    /* Optional MAC address string ("xx:xx:xx:xx:xx:xx"). */
    const char *mac_address;
    /* Optional extra kernel boot-args. */
    const char *boot_args;

    uint64_t ecid;             /* 0 = default deterministic ECID */
    uint32_t cpu_count;        /* 1..8 */
    uint64_t memory_bytes;     /* Guest DRAM size in bytes */
    uint64_t min_memory_bytes; /* 0 = balloon floor disabled; >0 = elastic floor in bytes */
    uint32_t screen_width;
    uint32_t screen_height;
    uint32_t screen_ppi;

    /* Pre-connected SOCK_DGRAM socketpair FD from VPhoneUserspaceNetwork, or -1 if networking is off. */
    int net_fd;
    /* Loopback GDB RSP stub port: 0 = ephemeral bind, >0 = fixed port, <0 = disabled. */
    int gdb_port;

    bool headless;        /* When true: skip live Metal layer presentation and host mic AudioQueue input */
    bool enable_stdin_rx; /* Enable PL011 UART stdin reader */

    vphone_hv_exit_cb on_exit;
    void *on_exit_ctx;

    /* Tier-4 additive options (zero-initialized defaults preserve full ABI/source compatibility) */
    bool disable_balloon;     /* Omit VirtIO-balloon (tvOS, HomePod, HomeView, watchOS, visionOS) */
    bool disable_keyboard;    /* Omit the VirtIO keyboard; a guest with a keyboard hides its on-screen one */
    bool dfu_mode;            /* Boot OpenAVB ROM in DFU mode with dynamic iBEC -> SPTM handoff */
    const char *usb_sock;     /* Optional AF_UNIX socket path for VirtualUSB DFU/Recovery RPC */
    const char *usbmuxd_sock; /* Optional AF_UNIX socket path for user-space usbmuxd bridge */
    const char *rom_path;     /* OpenAVB boot ROM path (required when dfu_mode is true) */
    uint32_t screen_scale;    /* Display backing scale factor (0 = default 2) */
    const char *snapshot_load_dir; /* Optional warm snapshot directory to restore from */
    const char *virtio_fs_tag;  /* Optional VirtIO-fs mount tag (defaults to "shared" when virtio_fs_path is set) */
    const char *virtio_fs_path; /* Optional host directory exported read-only via VirtIO-fs + BAR2 DAX */
    vphone_blkio_options_t disk_io; /* Remote disk tuning, trace and latency injection */
    bool ac_power_only;         /* Present AvpPowerSourceDevice as AC-only (BatteryInstalled = false) */

    /* Optional host-managed guest DRAM backing (0 / NULL = default internal Mach memory entry).
     * - external_ram_entry != MACH_PORT_NULL: session_create retains a send right (+1) and
     *   session_destroy releases it. Passing a MAP_MEM_NAMED_CREATE | MAP_MEM_LEDGER_TAGGED
     *   entry keeps 1x phys_footprint across Stage-2, VirtIO, and --sep-worker. If
     *   external_ram_ptr is also set, AP/hv_vm_map uses external_ram_ptr directly while VirtIO
     *   and --sep-worker map from external_ram_entry; otherwise vphone-hv maps external_ram_entry.
     * - external_ram_ptr != NULL with external_ram_entry == MACH_PORT_NULL: must be 16 KiB-aligned
     *   and >= memory_bytes; wrapped via MAP_MEM_VM_SHARE (note: XNU counts untagged
     *   MAP_MEM_VM_SHARE regions once per mapping in phys_footprint). Caller owns lifetime until
     *   vphone_hv_session_destroy() returns.
     * - external_ram_prepopulated: when true on snapshot restore, skip pread of ram.base into
     *   external DRAM even if ram.base is present in snapshot_load_dir (preserves CoW pages). */
    void       *external_ram_ptr;
    uint64_t    external_ram_size;
    mach_port_t external_ram_entry;
    bool        external_ram_prepopulated;
    /* When true, the embedder snapshots/clones the disk volume externally. If disk_io.cache_path
     * is set, forked or rolled-back volumes must not share the same (cache_path, volume_epoch)
     * pair. Warm snapshot save still flushes VirtIO-blk / NBD (VPHONE_BLKIO_FLUSH), NVRAM,
     * SEPStorage, PCI, PG, and AP state, records the export size in ap.bin, and skips local
     * disk.img clonefile/staging. */
    bool     external_disk_snapshot;
    uint32_t screen_refresh_hz; /* Rate of the display mode, which the guest draws at (0 = 60) */
    const char *shader_cache_path; /* Optional host cache directory for ParavirtualizedGraphics (NULL = disabled) */
    /* The Mac's own port on the guest network (vphone_hv_host_link.h): 0 = none, else the TCP port on
     * 127.0.0.1 a USB/IP client plugs the adapter in from. Addresses in host byte order; macOS gets
     * host_link_mac_address by DHCP, from host_link_server_address (the gateway). Needs net_fd. */
    uint16_t host_link_port;
    uint32_t host_link_mac_address;
    uint32_t host_link_server_address;
    uint8_t  host_link_prefix_length;
    /* Opt-in per-launch physical memory read/write & kernel info over HVC #0
     * (VMAPPLEPHYRW_HOST_PHYS_*). Zero-initialized default false; never persisted. */
    bool     enable_phys_rw;
} vphone_hv_config_t;

/* Lifecycle */
vphone_hv_session_t *vphone_hv_session_create(const vphone_hv_config_t *cfg, char *err_buf, size_t err_cap);
int                  vphone_hv_session_start(vphone_hv_session_t *s);
void                 vphone_hv_session_stop(vphone_hv_session_t *s);
void                 vphone_hv_session_destroy(vphone_hv_session_t *s);
void                 vphone_hv_session_destroy_for_exit(vphone_hv_session_t *s);
bool                 vphone_hv_session_is_running(vphone_hv_session_t *s);

/* Pause / Resume (synchronously parks all AP vCPUs + pauses SEP) */
int                  vphone_hv_session_pause(vphone_hv_session_t *s);
int                  vphone_hv_session_resume(vphone_hv_session_t *s);
bool                 vphone_hv_session_is_paused(vphone_hv_session_t *s);
int                  vphone_hv_session_snapshot_save(vphone_hv_session_t *s, const char *snap_dir, bool overwrite, bool keep_paused_for_exit, char *err_buf, size_t err_cap);
/* Extended warm snapshot save: when skip_ram_dump is true, writes platform state without ram.base
 * so an external_ram_ptr embedder can snapshot or COW-clone guest RAM directly. */
int                  vphone_hv_session_snapshot_save_ex(vphone_hv_session_t *s, const char *snap_dir, bool overwrite, bool keep_paused_for_exit, bool skip_ram_dump, char *err_buf, size_t err_cap);
/* Callback invoked while AP vCPUs, SEP, PCI VirtIO workers, and USB are all quiesced so an
 * external_ram_ptr / external_ram_entry embedder can export or diff guest RAM without concurrent
 * DMA. Always sets VPHONE_SNAP_FLAG_EXTERNAL_RAM in ap.bin (so vphone-hv skips reading ram.base
 * on restore). Artifacts staged in staging_dir for atomic publish alongside ap.bin must be
 * regular files named "ram.<ext>" (other than ram.base, e.g. ram.diff / ram.zst / ram.meta) so
 * subsequent overwrite=true saves recognize the snapshot directory. ram_cb must be non-NULL;
 * returning non-zero aborts the snapshot save cleanly without touching snap_dir. */
typedef int (*vphone_hv_snap_ram_cb)(const void *ram_ptr, uint64_t ram_size, const char *staging_dir, void *ctx);
int                  vphone_hv_session_snapshot_save_with_ram_cb(vphone_hv_session_t *s, const char *snap_dir, bool overwrite, bool keep_paused_for_exit, vphone_hv_snap_ram_cb ram_cb, void *ram_cb_ctx, char *err_buf, size_t err_cap);

/* errno of the last session whose remote disk could not write everything back, or 0. Valid after
 * vphone_hv_session_destroy; a value means writes the guest saw succeed are missing on the server. */
int                  vphone_hv_last_disk_error(void);

/* Network link */
/* Offers the guest's USB device to one USB/IP client on this Mac; see vphone_usb_export_start(). */
bool                 vphone_hv_session_usb_ip_start(vphone_hv_session_t *s, char *err_buf, size_t err_cap);
void                 vphone_hv_session_usb_ip_stop(vphone_hv_session_t *s);
void                 vphone_hv_session_usb_ip_status(vphone_hv_session_t *s, bool *out_ready, bool *out_listening,
                                                     bool *out_attached, uint16_t *out_port);
int                  vphone_hv_session_set_net_link(vphone_hv_session_t *s, bool up);
bool                 vphone_hv_session_get_net_link(vphone_hv_session_t *s);
int                  vphone_hv_session_set_net_fd(vphone_hv_session_t *s, int fd);
/* The host link vphone_hv_session_set_net_fd puts between its socket and the NIC from now on, as in
 * vphone_hv_config_t (port 0: none). The link keeps the port it first listened on. */
void                 vphone_hv_session_set_host_link(vphone_hv_session_t *s, uint16_t port, uint32_t mac_address,
                                                     uint32_t server_address, uint8_t prefix_length);
/* The port on 127.0.0.1 the host link listens on, 0 while it listens on none (no link, or the port
 * was taken). Start a USB/IP client for the adapter on this port only. */
uint16_t             vphone_hv_session_host_link_port(vphone_hv_session_t *s);

/* Synthetic battery / power source (AvpPowerSourceDevice 0x106b:0x1a07) */
void                 vphone_hv_session_set_battery(
                         vphone_hv_session_t *s,
                         double charge,
                         bool external_power,
                         bool is_charging);

/* VirtIO memory balloon */
void                 vphone_hv_session_balloon_query(
                         vphone_hv_session_t *s,
                         uint64_t *out_current_mb,
                         uint64_t *out_target_mb,
                         uint64_t *out_min_mb,
                         uint64_t *out_inflated_pages,
                         uint64_t *out_reclaimed_16k,
                         bool *out_auto);
int                  vphone_hv_session_balloon_configure(
                         vphone_hv_session_t *s,
                         int64_t target_mb,
                         int64_t min_mb,
                         int auto_mode);

/* Kernel GDB debug stub & direct physical RAM access (Full-SIP memory/process dump) */
int                  vphone_hv_session_get_gdb_port(vphone_hv_session_t *s);
/* A debug stub on a free loopback port, for a session started without one. NULL unless the guest is
 * paused; close it before resuming, or a client still attached keeps the vCPUs halted. */
typedef struct vphone_gdb vphone_hv_debug_stub_t;
vphone_hv_debug_stub_t *vphone_hv_session_open_debug_stub(vphone_hv_session_t *s, int *out_port);
void                 vphone_hv_debug_stub_close(vphone_hv_debug_stub_t *stub);
bool                 vphone_hv_session_get_ram_view(
                         vphone_hv_session_t *s,
                         uint64_t *out_dram_base,
                         const void **out_ram_ptr,
                         uint64_t *out_ram_size);

/* Display & Input */
void                 vphone_hv_session_set_metal_layer(vphone_hv_session_t *s, void *ca_metal_layer_or_null);
void                 vphone_hv_session_set_ui_visible(vphone_hv_session_t *s, bool visible);
void                 vphone_hv_session_present_existing_frame(vphone_hv_session_t *s);
CGImageRef           vphone_hv_session_copy_cgimage(vphone_hv_session_t *s);
/* Renders the current frame if dirty, GPU-blits it into an isolated 64-byte row-aligned BGRA IOSurface,
 * waits for GPU completion, and returns a +1 retained IOSurfaceRef (caller calls CFRelease), or NULL. */
IOSurfaceRef         vphone_hv_session_copy_iosurface(vphone_hv_session_t *s);
/* Optional event-driven frame notification fired synchronously on PGDisplay's internal serial
 * queue (com.vphone.pg.display) outside internal display locks. Allows headless embedders to
 * wake a consumer thread and pull frames via copy_iosurface() only when a new frame arrives.
 * Callers must not invoke vphone_hv_session_destroy() from inside cb (which would deadlock on
 * the display queue) and should avoid blocking cb for long periods. Passing cb == NULL
 * unregisters the callback and drains any in-flight invocation before returning (unless called
 * from inside cb itself), making subsequent teardown of ctx safe. Preserved across live warm
 * snapshot saves. */
typedef void (*vphone_hv_frame_cb)(uint64_t frame_count, uint32_t width, uint32_t height, void *ctx);
void                 vphone_hv_session_set_frame_callback(vphone_hv_session_t *s, vphone_hv_frame_cb cb, void *ctx);

/* Headless-only (returns false when a CAMetalLayer is attached): the caller
 * lends a matching-dimension, non-planar BGRA IOSurface whose bytesPerRow meets
 * Metal's linear texture alignment (minimumLinearTextureAlignmentForPixelFormat:
 * MTLPixelFormatBGRA8Unorm, typically 64 bytes) for exclusive writing until this
 * returns. Publish it only on success, after GPU completion. */
#define VPHONE_RENDER_IOSURFACE_API 1
bool                 vphone_hv_session_render_iosurface(vphone_hv_session_t *s, IOSurfaceRef dst);

/* Same contract as vphone_hv_session_render_iosurface, with one caller-owned
 * MTLTexture cache slot per IOSurface. The caller must serialize accesses to
 * *slot, pass a zero-initialized CFTypeRef or the value from a previous call,
 * and CFRelease(*slot) if non-NULL when retiring the surface. Passing slot ==
 * NULL disables texture reuse. */
#define VPHONE_RENDER_SLOT_API 1
bool                 vphone_hv_session_render_slot(vphone_hv_session_t *s, IOSurfaceRef dst, CFTypeRef *slot);
void                 vphone_hv_session_get_display_size(vphone_hv_session_t *s, uint32_t *out_w, uint32_t *out_h);
uint64_t             vphone_hv_session_get_frame_count(vphone_hv_session_t *s);
void                 vphone_hv_session_send_touch(vphone_hv_session_t *s, uint16_t abs_x, uint16_t abs_y, bool down);
void                 vphone_hv_session_send_key(vphone_hv_session_t *s, uint16_t evdev_code, bool down);
/* Drives a PL061 GPIO button pin (0..7); ignored while a warm snapshot save has input blocked. */
void                 vphone_hv_session_send_button(vphone_hv_session_t *s, uint32_t pin, bool down);

/* Pre-AppKit entry hooks for vphone-hv binary:
 * - --sep-worker ... -> vphone_hv_sep_worker_main(argc, argv)
 * - standalone C CLI (--fw-dir ...) -> vphone_hv_cli_main(argc, argv)
 */
int                  vphone_hv_sep_worker_main(int argc, char **argv);
int                  vphone_hv_cli_main(int argc, char **argv);

#ifdef __cplusplus
}
#endif

#endif /* VPHONE_HV_EMBED_H */
