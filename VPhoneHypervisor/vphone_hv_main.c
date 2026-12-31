#define _DARWIN_C_SOURCE
#include "vphone_hv_main_internal.h"
#include "vphone_hv_snap.h"
#include "vphone_hv_vm.h"
#include <sys/stat.h>

#include "vphone_hv_blkio.h"

#include <errno.h>
#include <fcntl.h>
#include <mach/mach_error.h>
#include <mach/mach_time.h>
#include <mach/mach_vm.h>
#include <os/object.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

static const uint8_t k_default_bmh[48] = {
    0xFD,0xBD,0xB9,0xFA,0xD5,0x31,0x9F,0x7C,0xE7,0x29,0x2E,0x2C,0x35,0x61,0x94,0x34,0x0F,0x99,0x96,0x29,0x56,0x9C,0xCD,0xB6,
    0x1E,0x66,0xA6,0x7C,0x0E,0x0B,0x9A,0x5D,0x88,0x6E,0x20,0x65,0xB8,0x46,0x70,0x43,0x25,0xCA,0x5E,0x33,0x50,0xEF,0x46,0xFA };

const char *vphone_hv_g_fw_dir = "fw", *vphone_hv_g_disk_path = "virtio_apfs_root.img", *vphone_hv_g_cmdline = NULL, *vphone_hv_g_png_path = NULL,
           *vphone_hv_g_bench_json_path = NULL,
           *vphone_hv_g_vsock_sock = "/tmp/vphone_vsock.sock", *vphone_hv_g_camera_sock = NULL, *vphone_hv_g_usb_sock = NULL, *vphone_hv_g_usbmuxd_sock = NULL,
           *vphone_hv_g_sep_storage_path = NULL, *vphone_hv_g_opensep_path = NULL, *vphone_hv_g_config_path = NULL,
           *vphone_hv_g_rom_path = NULL, *vphone_hv_g_nvram_path = NULL,
           *vphone_hv_g_virtio_fs_tag = NULL, *vphone_hv_g_virtio_fs_path = NULL, *vphone_hv_g_snapshot_load_dir = NULL,
           *vphone_hv_g_shader_cache_path = NULL;
uint8_t vphone_hv_g_mac[6] = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56};
vphone_host_link_config_t vphone_hv_g_host_link;
uint32_t vphone_hv_g_smp_cpus = 2, vphone_hv_g_width = 1488U, vphone_hv_g_height = 2266U, vphone_hv_g_ppi = 326U, vphone_hv_g_scale = 2U, vphone_hv_g_refresh_hz = 60U;
uint64_t vphone_hv_g_dram_base = VPHONE_DRAM_BASE, vphone_hv_g_dram_size = 2048ULL * 1024 * 1024,
         vphone_hv_g_min_dram_size = 0ULL, vphone_hv_g_ecid = 12984840477621954626ULL,
         vphone_hv_g_boot_cntvct = 0ULL;
int vphone_hv_g_wd_sec = 14, vphone_hv_g_net_fd = -1, vphone_hv_g_gdb_port = -1;
mach_port_t vphone_hv_g_ram_entry = MACH_PORT_NULL;
bool vphone_hv_g_boot_disk = false, vphone_hv_g_dfu_mode = false, vphone_hv_g_use_pci = true, vphone_hv_g_use_pg = true, vphone_hv_g_sepos_preboot = false, vphone_hv_g_verbose = false,
     vphone_hv_g_disk_explicit = false, vphone_hv_g_headless = false, vphone_hv_g_enable_stdin_rx = false, vphone_hv_g_close_net_fd = false, vphone_hv_g_disable_balloon = false,
     vphone_hv_g_disable_keyboard = false, vphone_hv_g_ac_power_only = false, vphone_hv_g_snap_restoring = false, vphone_hv_g_no_aot_cache = false, vphone_hv_g_phys_rw = false;
vphone_hv_kernel_info_t vphone_hv_g_kernel_info = {0};
atomic_uint_fast64_t vphone_hv_g_observed_kernel_slide = 0ULL;
atomic_bool vphone_hv_g_has_observed_kernel_slide = false;
bool vphone_hv_g_aot_cache_hit = false;
bool vphone_hv_g_nvram_saved = false;
uint64_t vphone_hv_g_t_boot_start = 0ULL, vphone_hv_g_t_fw_loaded = 0ULL;
atomic_uint_fast64_t vphone_hv_g_t_first_uart = 0ULL, vphone_hv_g_t_mount_root = 0ULL, vphone_hv_g_t_launchd = 0ULL;
const vphone_hv_vmm_ctx_t *vphone_hv_g_active_vctx = NULL;
_Atomic int vphone_hv_g_fast_nopac_armed = 0;
atomic_uint_fast64_t vphone_hv_g_fast_nopac_normal_vbar = 0ULL;
_Atomic uint32_t vphone_hv_g_saved_q0_off = 0U;
bool vphone_hv_g_has_csv2_2 = false, vphone_hv_g_has_dbg45 = false, vphone_hv_g_has_amair = false, vphone_hv_g_has_afsr0 = false, vphone_hv_g_has_afsr1 = false, vphone_hv_g_has_mdccint = false;
/* SCXTNUM_EL0 holds a copy of SPRR_PERM_EL0 that EL1 and EL0 can read.
 * SCXTNUM_EL1 holds SPRR_PERM_EL1 when AMAIR_EL1 is unavailable (M6), or guest TTBR0_EL1 otherwise. */
bool vphone_hv_g_has_scxtnum0 = false;
bool vphone_hv_g_has_scxtnum1 = false;
bool vphone_hv_g_has_host_tlbi = false;
bool vphone_hv_g_host_tlbi_all = false;
bool vphone_hv_g_hw_regs_probed = false;
atomic_int vphone_hv_g_use_sep = 3, vphone_hv_g_wd_fired = 0, vphone_hv_g_clean_exit = 0, vphone_hv_g_reboot_requested = 0, vphone_hv_g_sep_ie_pulsed = 0, vphone_hv_g_sptm_rewritten = 1;
uint8_t vphone_hv_g_bmh[48] = {0};
uint8_t *vphone_hv_g_ram = NULL, *vphone_hv_g_external_ram = NULL, *vphone_hv_g_rom = NULL, vphone_hv_g_sv_buf[0x100000] = {0}, vphone_hv_g_bmeas_buf[0x4000] = {0};
uint64_t vphone_hv_g_external_ram_size = 0ULL;
mach_port_t vphone_hv_g_external_ram_entry = MACH_PORT_NULL;
bool vphone_hv_g_external_ram_prepopulated = false;
bool vphone_hv_g_external_disk_snapshot = false;

vphone_pci_bus_t *vphone_hv_g_pci = NULL;
vphone_pg_bridge_t *vphone_hv_g_pg = NULL;
vphone_sep_t *vphone_hv_g_sep = NULL;
vphone_smp_t *vphone_hv_g_smp = NULL;
vphone_pl011_t *vphone_hv_g_pl011 = NULL;
vphone_pl061_t *vphone_hv_g_pl061 = NULL;
vphone_gdb_t *vphone_hv_g_gdb = NULL;
vphone_usb_t *vphone_hv_g_usb = NULL;
vphone_pci_dev_t *vphone_hv_g_usb_dev = NULL;
vphone_pci_power_t *vphone_hv_g_power = NULL;

hv_vcpu_t vphone_hv_g_ap_vcpus[VPHONE_MAX_AP_CPUS] = {0};
atomic_int vphone_hv_g_ap_active[VPHONE_MAX_AP_CPUS] = {0};
atomic_uint_fast64_t vphone_hv_g_ap_active_l1[VPHONE_MAX_AP_CPUS] = {0};
atomic_uint_fast64_t vphone_hv_g_psci_on_cnt = 0, vphone_hv_g_wfi_cnt = 0, vphone_hv_g_uart_w_cnt = 0, vphone_hv_g_tlbi_cnt = 0, vphone_hv_g_irq_raised_cnt = 0;
uint32_t vphone_hv_g_s3_descs[MAX_S3_DESCS] = {0}, vphone_hv_g_s3_desc_cnt = 0;
vphone_hv_ap_cpu_t vphone_hv_g_cpu_ctxs[VPHONE_MAX_AP_CPUS] = {0};
__thread vphone_hv_ap_cpu_t *vphone_hv_t_cpu = NULL;

static bool g_hv_vm_created = false;
vphone_blkio_options_t vphone_hv_g_disk_io = {0};

void vphone_hv_set_err(char *buf, size_t cap, const char *msg) {
    if (buf && cap > 0) snprintf(buf, cap, "%s", msg ? msg : "unknown error");
}

bool vphone_hv_parse_mac(const char *s, uint8_t out[6]) {
    unsigned b[6];
    if (sscanf(s, "%2x:%2x:%2x:%2x:%2x:%2x", &b[0], &b[1], &b[2], &b[3], &b[4], &b[5]) != 6) return false;
    for (int i = 0; i < 6; i++) { if (b[i] > 0xffU) return false; out[i] = (uint8_t)b[i]; }
    return true;
}

void vphone_hv_snap_restore_abort(void) {
    if (!vphone_hv_g_snap_restoring) return;
    if (vphone_hv_g_pci) vphone_pci_resume_workers(vphone_hv_g_pci);
    vphone_snap_tx_rollback(&vphone_hv_g_snap_tx);
}

static bool vmm_parent_dir(const char *path, char *out, size_t cap) {
    if (!path || !path[0] || !out || cap == 0) return false;
    const char *sl = strrchr(path, '/');
    if (!sl) {
        int n = snprintf(out, cap, ".");
        return n >= 0 && (size_t)n < cap;
    }
    size_t dir_len = (sl == path) ? 1U : (size_t)(sl - path);
    while (dir_len > 1U && path[dir_len - 1U] == '/') dir_len--;
    if (dir_len >= cap) return false;
    memcpy(out, path, dir_len);
    out[dir_len] = '\0';
    return true;
}

static int vmm_open_retry(const char *path, int oflag, mode_t mode) {
    int fd;
    do {
        fd = open(path, oflag, mode);
    } while (fd < 0 && errno == EINTR);
    return fd;
}

void *vphone_hv_ram_map(void *addr, size_t len, uint64_t off) {
    if (vphone_hv_g_ram_entry == MACH_PORT_NULL) return MAP_FAILED;
    mach_vm_address_t a = (mach_vm_address_t)(uintptr_t)addr;
    kern_return_t kr = mach_vm_map(mach_task_self(), &a, len, 0, addr ? VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE : VM_FLAGS_ANYWHERE,
                                   vphone_hv_g_ram_entry, off, FALSE, VM_PROT_READ | VM_PROT_WRITE,
                                   VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE);
    return kr == KERN_SUCCESS ? (void *)(uintptr_t)a : MAP_FAILED;
}

static void vmm_drop_ram_handle(void) {
    if (vphone_hv_g_ram_entry == MACH_PORT_NULL) return;
    (void)mach_port_deallocate(mach_task_self(), vphone_hv_g_ram_entry);
    vphone_hv_g_ram_entry = MACH_PORT_NULL;
}

static void vmm_drop_external_ram_state(void) {
    vphone_hv_g_external_ram = NULL;
    vphone_hv_g_external_ram_size = 0ULL;
    if (vphone_hv_g_external_ram_entry != MACH_PORT_NULL) {
        (void)mach_port_deallocate(mach_task_self(), vphone_hv_g_external_ram_entry);
        vphone_hv_g_external_ram_entry = MACH_PORT_NULL;
    }
    vphone_hv_g_external_ram_prepopulated = false;
    vphone_hv_g_external_disk_snapshot = false;
}

typedef struct {
    off_t  off;
    size_t len;
} snap_ram_chunk_t;

typedef struct {
    int                    fd;
    uint8_t               *ram;
    const snap_ram_chunk_t *chunks;
    size_t                 nchunks;
    _Atomic size_t         next_idx;
    _Atomic int            first_err;
} snap_ram_read_ctx_t;

static int snap_read_chunk_all(int fd, uint8_t *ram, off_t off, size_t len) {
    size_t done = 0U;
    while (done < len) {
        ssize_t n = pread(fd, ram + off + done, len - done, off + (off_t)done);
        if (n < 0) {
            if (errno == EINTR) continue;
            return errno;
        }
        if (n == 0) return EIO;
        done += (size_t)n;
    }
    return 0;
}

/* Also runs on the caller's thread, so it must not set a QoS class: the new threads get theirs from their attributes. */
static void *snap_ram_read_worker(void *arg) {
    snap_ram_read_ctx_t *ctx = (snap_ram_read_ctx_t *)arg;
    for (;;) {
        if (atomic_load_explicit(&ctx->first_err, memory_order_acquire) != 0) break;
        size_t idx = atomic_fetch_add_explicit(&ctx->next_idx, 1U, memory_order_relaxed);
        if (idx >= ctx->nchunks) break;
        int rc = snap_read_chunk_all(ctx->fd, ctx->ram, ctx->chunks[idx].off, ctx->chunks[idx].len);
        if (rc != 0) {
            int zero = 0;
            (void)atomic_compare_exchange_strong_explicit(&ctx->first_err, &zero, rc,
                                                          memory_order_acq_rel, memory_order_relaxed);
            break;
        }
    }
    return NULL;
}

int vphone_hv_snap_read_ram_base(const char *path, uint8_t *ram, uint64_t size) {
    int fd = vmm_open_retry(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW, 0);
    if (fd < 0) return errno;
    (void)fcntl(fd, F_NOCACHE, 1);
    struct stat st;
    int err = 0;
    if (fstat(fd, &st) != 0) err = errno;
    else if (!S_ISREG(st.st_mode) || (uint64_t)st.st_size != size) err = EFTYPE;
    const off_t end = (off_t)size;
    const size_t k_chunk_sz = 4U << 20;
    snap_ram_chunk_t *chunks = NULL;
    size_t nchunks = 0U, cap = 0U;
    uint64_t total_data = 0ULL;

    for (off_t pos = 0; err == 0 && pos < end;) {
        off_t data = lseek(fd, pos, SEEK_DATA);
        if (data < 0) { err = (errno == ENXIO) ? 0 : errno; break; }
        off_t hole = lseek(fd, data, SEEK_HOLE);
        if (hole < 0) { err = errno; break; }
        if (hole > end) hole = end;
        while (data < hole) {
            size_t want = (hole - data > (off_t)k_chunk_sz) ? k_chunk_sz : (size_t)(hole - data);
            if (nchunks == cap) {
                size_t ncap = cap ? cap * 2U : 64U;
                snap_ram_chunk_t *nc = realloc(chunks, ncap * sizeof(*nc));
                if (!nc) { err = ENOMEM; break; }
                chunks = nc;
                cap = ncap;
            }
            chunks[nchunks++] = (snap_ram_chunk_t){ .off = data, .len = want };
            total_data += (uint64_t)want;
            data += (off_t)want;
        }
        pos = hole;
    }

    if (err == 0 && nchunks > 0U) {
        if (total_data < (32ULL << 20) || nchunks <= 2U) {
            for (size_t i = 0U; i < nchunks; i++) {
                err = snap_read_chunk_all(fd, ram, chunks[i].off, chunks[i].len);
                if (err != 0) break;
            }
        } else {
            vphone_hv_qos_topology_t topo = vphone_hv_qos_get_topology();
            uint32_t nw = topo.n_super + topo.n_perf;
            if (nw < 2U) nw = 2U;
            if (nw > 8U) nw = 8U;
            if ((size_t)nw > nchunks) nw = (uint32_t)nchunks;

            snap_ram_read_ctx_t ctx = {
                .fd = fd,
                .ram = ram,
                .chunks = chunks,
                .nchunks = nchunks,
            };
            atomic_init(&ctx.next_idx, 0U);
            atomic_init(&ctx.first_err, 0);

            pthread_t ths[8];
            uint32_t spawned = 0U;
            pthread_attr_t attr;
            pthread_attr_init(&attr);
            (void)pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INITIATED, 0);
            for (uint32_t i = 1U; i < nw; i++) {
                if (pthread_create(&ths[spawned], &attr, snap_ram_read_worker, &ctx) == 0) {
                    spawned++;
                }
            }
            pthread_attr_destroy(&attr);
            (void)snap_ram_read_worker(&ctx);
            for (uint32_t i = 0U; i < spawned; i++) {
                (void)pthread_join(ths[i], NULL);
            }
            err = atomic_load_explicit(&ctx.first_err, memory_order_acquire);
        }
    }

    free(chunks);
    close(fd);
    return err;
}

/* Guest DRAM must be anonymous memory. A MAP_SHARED regular file has the vnode pager behind it, so
 * the host writes dirty guest pages back to disk and evicts them ahead of anonymous memory; on a
 * 16 GB Mac that stalls the guest (issue #1178). A POSIX shm object is anonymous too, but
 * phys_footprint counts its pages once per mapping (stage 2, this process, the disk path). A
 * ledger-tagged memory entry is counted once, and is how Virtualization.framework allocates it. */
uint8_t *vphone_hv_alloc_ram(uint64_t size, char *err_buf, size_t err_cap) {
    memory_object_size_t entry_size = size;
    mach_port_t entry = MACH_PORT_NULL;
    char err[1280];
    if (vphone_hv_g_external_ram_entry != MACH_PORT_NULL || vphone_hv_g_external_ram != NULL) {
        uint8_t *ram = NULL;
        if (vphone_hv_g_external_ram != NULL &&
            (((uintptr_t)vphone_hv_g_external_ram & (VPHONE_PAGE_SZ - 1ULL)) != 0ULL ||
             vphone_hv_g_external_ram_size < size)) {
            vphone_hv_set_err(err_buf, err_cap, "external_ram_ptr must be 16 KiB-aligned and >= memory_bytes");
            return NULL;
        }
        if (vphone_hv_g_external_ram_entry != MACH_PORT_NULL) {
            kern_return_t kr = mach_port_mod_refs(mach_task_self(), vphone_hv_g_external_ram_entry,
                                                  MACH_PORT_RIGHT_SEND, 1);
            if (kr != KERN_SUCCESS) {
                snprintf(err, sizeof(err), "failed to retain external_ram_entry send right: %s (%#x)",
                         mach_error_string(kr), kr);
                vphone_hv_set_err(err_buf, err_cap, err);
                return NULL;
            }
            vphone_hv_g_ram_entry = vphone_hv_g_external_ram_entry;
            if (vphone_hv_g_external_ram != NULL) {
                ram = vphone_hv_g_external_ram;
            } else {
                void *p = vphone_hv_ram_map(NULL, (size_t)size, 0);
                if (p == MAP_FAILED) {
                    snprintf(err, sizeof(err), "failed to map %llu MB from external_ram_entry", size >> 20);
                    vphone_hv_set_err(err_buf, err_cap, err);
                    vmm_drop_ram_handle();
                    return NULL;
                }
                ram = p;
            }
        } else {
            kern_return_t kr = mach_make_memory_entry_64(
                mach_task_self(), &entry_size, (memory_object_offset_t)(uintptr_t)vphone_hv_g_external_ram,
                MAP_MEM_VM_SHARE | VM_PROT_READ | VM_PROT_WRITE, &entry, MACH_PORT_NULL);
            if (kr != KERN_SUCCESS || entry_size < size) {
                if (entry != MACH_PORT_NULL) (void)mach_port_deallocate(mach_task_self(), entry);
                snprintf(err, sizeof(err), "failed to wrap external_ram_ptr (%llu MB) in Mach memory entry: %s (%#x)",
                         size >> 20, mach_error_string(kr), kr);
                vphone_hv_set_err(err_buf, err_cap, err);
                return NULL;
            }
            vphone_hv_g_ram_entry = entry;
            ram = vphone_hv_g_external_ram;
        }
        if (!vphone_hv_g_snapshot_load_dir || !vphone_hv_g_snapshot_load_dir[0] ||
            vphone_hv_g_external_ram_prepopulated ||
            vphone_hv_snapshot_has_external_ram_flag(vphone_hv_g_snapshot_load_dir)) {
            return ram;
        }
        char base_path[1024];
        int bn = snprintf(base_path, sizeof(base_path), "%s/ram.base", vphone_hv_g_snapshot_load_dir);
        int rc = (bn >= 0 && (size_t)bn < sizeof(base_path)) ? vphone_hv_snap_read_ram_base(base_path, ram, size) : ENAMETOOLONG;
        if (rc == 0) return ram;
        snprintf(err, sizeof(err), "failed to read guest DRAM from %s: %s", vphone_hv_g_snapshot_load_dir, strerror(rc));
        vphone_hv_set_err(err_buf, err_cap, err);
        if (ram != vphone_hv_g_external_ram) (void)munmap(ram, (size_t)size);
        vmm_drop_ram_handle();
        return NULL;
    }
    kern_return_t kr = mach_make_memory_entry_64(mach_task_self(), &entry_size, 0,
                                                 MAP_MEM_NAMED_CREATE | MAP_MEM_LEDGER_TAGGED | VM_PROT_READ | VM_PROT_WRITE,
                                                 &entry, MACH_PORT_NULL);
    if (kr != KERN_SUCCESS) {
        snprintf(err, sizeof(err), "failed to allocate %llu MB of guest DRAM: %s (%#x)", size >> 20, mach_error_string(kr), kr);
        vphone_hv_set_err(err_buf, err_cap, err);
        return NULL;
    }
    vphone_hv_g_ram_entry = entry;
    void *p = entry_size >= size ? vphone_hv_ram_map(NULL, (size_t)size, 0) : MAP_FAILED;
    if (p == MAP_FAILED) {
        snprintf(err, sizeof(err), "failed to map %llu MB of guest DRAM (memory entry of %llu MB)", size >> 20, entry_size >> 20);
        vphone_hv_set_err(err_buf, err_cap, err);
        vmm_drop_ram_handle();
        return NULL;
    }
    uint8_t *ram = p;
    if (!vphone_hv_g_snapshot_load_dir || !vphone_hv_g_snapshot_load_dir[0]) return ram;
    char base_path[1024];
    int bn = snprintf(base_path, sizeof(base_path), "%s/ram.base", vphone_hv_g_snapshot_load_dir);
    int rc = (bn >= 0 && (size_t)bn < sizeof(base_path)) ? vphone_hv_snap_read_ram_base(base_path, ram, size) : ENAMETOOLONG;
    if (rc == 0) return ram;
    snprintf(err, sizeof(err), "failed to read guest DRAM from %s: %s", vphone_hv_g_snapshot_load_dir, strerror(rc));
    vphone_hv_set_err(err_buf, err_cap, err);
    (void)munmap(ram, (size_t)size);
    vmm_drop_ram_handle();
    return NULL;
}

void vphone_hv_reset_globals(void) {
    vphone_hv_g_fw_dir = "fw";
    vphone_hv_g_disk_path = "virtio_apfs_root.img";
    vphone_hv_g_cmdline = NULL;
    vphone_hv_g_png_path = NULL;
    vphone_hv_g_bench_json_path = NULL;
    vphone_hv_g_vsock_sock = "/tmp/vphone_vsock.sock";
    vphone_hv_g_camera_sock = NULL;
    vphone_hv_g_usb_sock = NULL;
    vphone_hv_g_usbmuxd_sock = NULL;
    vphone_hv_g_sep_storage_path = NULL;
    vphone_hv_g_opensep_path = NULL;
    vphone_hv_g_config_path = NULL;
    vphone_hv_g_rom_path = NULL;
    vphone_hv_g_nvram_path = NULL;
    vphone_hv_g_virtio_fs_tag = NULL;
    vphone_hv_g_virtio_fs_path = NULL;
    vphone_hv_g_snapshot_load_dir = NULL;
    vphone_hv_g_shader_cache_path = NULL;
    vphone_hv_g_snap_restoring = false;
    vmm_drop_external_ram_state();
    vphone_hv_g_active_vctx = NULL;
    atomic_store_explicit(&vphone_hv_g_fast_nopac_armed, 0, memory_order_relaxed);
    atomic_store_explicit(&vphone_hv_g_fast_nopac_normal_vbar, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&vphone_hv_g_saved_q0_off, 0U, memory_order_relaxed);
    vmm_drop_ram_handle();
    vphone_hv_boot_reset_ro_cache();
    static const uint8_t def_mac[6] = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56};
    memcpy(vphone_hv_g_mac, def_mac, 6);
    memset(&vphone_hv_g_host_link, 0, sizeof(vphone_hv_g_host_link));
    memcpy(vphone_hv_g_bmh, k_default_bmh, sizeof(vphone_hv_g_bmh));
    memset(&vphone_hv_g_disk_io, 0, sizeof(vphone_hv_g_disk_io));
    vphone_hv_g_smp_cpus = 2;
    vphone_hv_g_width = 1488U;
    vphone_hv_g_height = 2266U;
    vphone_hv_g_ppi = 326U;
    vphone_hv_g_scale = 2U;
    vphone_hv_g_refresh_hz = 60U;
    vphone_hv_g_dram_size = 2048ULL * 1024 * 1024;
    vphone_hv_g_min_dram_size = 0ULL;
    vphone_hv_g_ecid = 12984840477621954626ULL;
    vphone_hv_g_boot_cntvct = 0ULL;
    vphone_hv_g_wd_sec = 14;
    vphone_hv_g_net_fd = -1;
    vphone_hv_g_gdb_port = -1;
    vphone_hv_g_boot_disk = false;
    vphone_hv_g_dfu_mode = false;
    vphone_hv_g_use_pci = true;
    vphone_hv_g_use_pg = true;
    vphone_hv_g_sepos_preboot = false;
    vphone_hv_g_verbose = false;
    vphone_hv_g_disk_explicit = false;
    vphone_hv_g_headless = false;
    vphone_hv_g_enable_stdin_rx = false;
    vphone_hv_g_close_net_fd = false;
    vphone_hv_g_disable_balloon = false;
    vphone_hv_g_disable_keyboard = false;
    vphone_hv_g_ac_power_only = false;
    vphone_hv_g_no_aot_cache = false;
    vphone_hv_g_phys_rw = false;
    memset(&vphone_hv_g_kernel_info, 0, sizeof(vphone_hv_g_kernel_info));
    atomic_store_explicit(&vphone_hv_g_observed_kernel_slide, 0ULL, memory_order_relaxed);
    atomic_store_explicit(&vphone_hv_g_has_observed_kernel_slide, false, memory_order_relaxed);
    vphone_hv_g_aot_cache_hit = false;
    vphone_hv_g_nvram_saved = false;
    vphone_hv_g_t_boot_start = 0ULL;
    vphone_hv_g_t_fw_loaded = 0ULL;
    atomic_store(&vphone_hv_g_t_first_uart, 0ULL);
    atomic_store(&vphone_hv_g_t_mount_root, 0ULL);
    atomic_store(&vphone_hv_g_t_launchd, 0ULL);
    vphone_avp_accel_reset_stats();
    vphone_hv_g_has_csv2_2 = vphone_hv_g_has_dbg45 = vphone_hv_g_has_amair = vphone_hv_g_has_afsr0 = vphone_hv_g_has_afsr1 = vphone_hv_g_has_mdccint = vphone_hv_g_has_scxtnum0 = vphone_hv_g_has_scxtnum1 = vphone_hv_g_has_host_tlbi = vphone_hv_g_host_tlbi_all = false;
    vphone_hv_g_hw_regs_probed = false;
    g_hv_vm_created = false;
    atomic_store(&vphone_hv_g_use_sep, 3);
    atomic_store(&vphone_hv_g_wd_fired, 0);
    atomic_store(&vphone_hv_g_clean_exit, 0);
    atomic_store(&vphone_hv_g_reboot_requested, 0);
    atomic_store(&vphone_hv_g_sep_ie_pulsed, 0);
    atomic_store(&vphone_hv_g_sptm_rewritten, 1);
    vphone_hv_vcpu_reset();
    vphone_hv_g_ram = NULL;
    vphone_hv_g_rom = NULL;
    vphone_hv_g_dram_base = VPHONE_DRAM_BASE;
    vphone_hv_mmio_reset();
    memset(vphone_hv_g_sv_buf, 0, sizeof(vphone_hv_g_sv_buf));
    memset(vphone_hv_g_bmeas_buf, 0, sizeof(vphone_hv_g_bmeas_buf));
    vphone_hv_g_pci = NULL; vphone_hv_g_pg = NULL; vphone_hv_g_sep = NULL; vphone_hv_g_smp = NULL;
    vphone_hv_g_pl011 = NULL; vphone_hv_g_pl061 = NULL; vphone_hv_g_gdb = NULL; vphone_hv_g_usb = NULL; vphone_hv_g_usb_dev = NULL; vphone_hv_g_power = NULL;
    memset(vphone_hv_g_ap_vcpus, 0, sizeof(vphone_hv_g_ap_vcpus));
    for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) {
        atomic_store(&vphone_hv_g_ap_active[c], 0);
        atomic_store(&vphone_hv_g_ap_active_l1[c], 0ULL);
    }
    vphone_hv_mmu_reset();
    atomic_store(&vphone_hv_g_psci_on_cnt, 0ULL);
    atomic_store(&vphone_hv_g_wfi_cnt, 0ULL);
    atomic_store(&vphone_hv_g_uart_w_cnt, 0ULL);
    atomic_store(&vphone_hv_g_tlbi_cnt, 0ULL);
    atomic_store(&vphone_hv_g_irq_raised_cnt, 0ULL);
    memset(vphone_hv_g_s3_descs, 0, sizeof(vphone_hv_g_s3_descs));
    vphone_hv_g_s3_desc_cnt = 0U;
    vphone_hv_trap_reset();
    memset(vphone_hv_g_cpu_ctxs, 0, sizeof(vphone_hv_g_cpu_ctxs));
    vphone_shadow_reset_globals();
}

static double bench_ticks_to_ms(uint64_t t0, uint64_t t1) {
    if (t0 == 0ULL || t1 <= t0) return 0.0;
    mach_timebase_info_data_t tb = {0, 0};
    if (mach_timebase_info(&tb) != KERN_SUCCESS || tb.denom == 0U) { tb.numer = 125U; tb.denom = 3U; }
    double ns = (double)(t1 - t0) * (double)tb.numer / (double)tb.denom;
    return ns / 1e6;
}

static void write_stat_slots(FILE *f, const char *name, const char *key, const uint64_t *v, uint32_t n, bool pt) {
    bool first = true;
    fprintf(f, ", \"%s\": [", name);
    for (uint32_t i = 0; i < n; i++) {
        if (v[i] == 0ULL) continue;
        fprintf(f, "%s{\"%s\": %u", first ? "" : ", ", key, i);
        if (pt) fprintf(f, ", \"page_table\": %s", vphone_hv_is_pt_modifying_sptm_op(i) ? "true" : "false");
        fprintf(f, ", \"hits\": %llu}", (unsigned long long)v[i]);
        first = false;
    }
    fprintf(f, "]");
}

void vphone_hv_write_call_stats(FILE *f, const vphone_hv_ap_cpu_t *cpus, uint32_t cpu_cnt) {
    vphone_hv_call_stats_t t;
    memset(&t, 0, sizeof(t));
    uint64_t *sum = (uint64_t *)&t;
    for (uint32_t c = 0; c < cpu_cnt; c++) {
        const uint64_t *v = (const uint64_t *)&cpus[c].calls;
        for (size_t i = 0; i < sizeof(t) / sizeof(*sum); i++) sum[i] += v[i];
    }
    uint64_t pt = 0, not_pt = 0, vec[4] = {0};
    for (uint32_t i = 0; i < VPHONE_SPTM_OP_STATS; i++) {
        if (vphone_hv_is_pt_modifying_sptm_op(i)) pt += t.op[i];
        else not_pt += t.op[i];
    }
    for (uint32_t i = 0; i < 16U; i++) vec[i & 3U] += t.vector[i];
    fprintf(f, "  \"sptm_calls\": {\"page_table\": %llu, \"no_page_table\": %llu", (unsigned long long)pt, (unsigned long long)not_pt);
    write_stat_slots(f, "ops", "op", t.op, VPHONE_SPTM_OP_STATS, true);
    write_stat_slots(f, "tables", "table", t.table, VPHONE_SPTM_GROUP_STATS, false);
    write_stat_slots(f, "domains", "domain", t.domain, VPHONE_SPTM_GROUP_STATS, false);
    write_stat_slots(f, "entries", "type", t.entry, VPHONE_SPTM_GROUP_STATS, false);
    write_stat_slots(f, "genter_imm", "imm", t.imm, 32U, false);
    fprintf(f, "},\n  \"gxf_exceptions\": {\"sync\": %llu, \"irq\": %llu, \"fiq\": %llu, \"serror\": %llu",
            (unsigned long long)vec[0], (unsigned long long)vec[1], (unsigned long long)vec[2], (unsigned long long)vec[3]);
    write_stat_slots(f, "slots", "slot", t.vector, 16U, false);
    fprintf(f, "},\n  \"interrupts\": {\"in_gxf\": %llu, \"raised_by_devices\": %llu},\n",
            (unsigned long long)(vec[1] + vec[2]),
            (unsigned long long)atomic_load_explicit(&vphone_hv_g_irq_raised_cnt, memory_order_relaxed));
}

static void write_bench_json_file(
    const char *path,
    uint64_t t_end,
    uint32_t roots, uint64_t pgs, uint64_t full, uint64_t va, uint64_t ptes, uint64_t tlbis, uint32_t copies,
    uint64_t pg_gr, uint64_t pg_gw, uint64_t pg_ir, uint64_t pg_iw, uint64_t pg_s48, uint64_t pg_s49, uint64_t pg_fr, uint64_t pg_t_fr,
    uint64_t pci_r, uint64_t pci_w, uint64_t pci_msi, uint64_t pci_fb,
    uint64_t sep_r, uint64_t sep_w, uint64_t sep_isv0, uint64_t sep_msgs, bool sep_tz0
) {
    if (!path || !path[0]) return;
    FILE *f = fopen(path, "w");
    if (!f) return;
    uint64_t hvc=0, ge=0, gx=0, er=0, vb=0, mm=0, t0w=0, t0r=0, sw=0, sr=0, exr=0, pan=0, svc=0, uputc=0, tstub=0, ec0=0, nopac=0, s3h=0, x1c=0, gfnic=0;
    uint64_t s3_tot[MAX_S3_DESCS];
    memset(s3_tot, 0, sizeof(s3_tot));
    for (uint32_t c = 0; c < vphone_hv_g_smp_cpus; c++) {
        const vphone_hv_ap_cpu_t *cc = &vphone_hv_g_cpu_ctxs[c];
        hvc += cc->hvc_cnt; ge += cc->genter_cnt; gx += cc->gexit_cnt; er += cc->eret_cnt; vb += cc->vbar_cnt;
        mm += cc->mmio_cnt; t0w += cc->ttbr0_wr_cnt; t0r += cc->ttbr0_rd_cnt;
        sw += cc->sctlr_wr_cnt; sr += cc->sctlr_rd_cnt; exr += cc->exc_reg_cnt; pan += cc->pan_cnt;
        svc += cc->txm_svc_cnt; uputc += cc->uart_putc_cnt; tstub += cc->tlbi_stub_cnt; ec0 += cc->el0_ec0_cnt;
        nopac += cc->nopac_cnt; s3h += cc->s3_hvc_cnt; x1c += cc->el0_x1_cnt; gfnic += cc->el0_gfni_cnt;
        for (uint32_t i = 0; i < vphone_hv_g_s3_desc_cnt && i < MAX_S3_DESCS; i++) s3_tot[i] += cc->s3_desc_hits[i];
    }
    uint32_t top_idx[12];
    uint32_t top_n = 0;
    bool used[MAX_S3_DESCS];
    memset(used, 0, sizeof(used));
    for (uint32_t k = 0; k < 12U; k++) {
        uint64_t best = 0; uint32_t bi = 0; bool found = false;
        for (uint32_t i = 0; i < vphone_hv_g_s3_desc_cnt && i < MAX_S3_DESCS; i++) {
            if (!used[i] && s3_tot[i] > best) { best = s3_tot[i]; bi = i; found = true; }
        }
        if (!found) break;
        used[bi] = true;
        top_idx[top_n++] = bi;
    }
    uint64_t t0 = vphone_hv_g_t_boot_start;
    char qos_sum[64] = {0};
    vphone_hv_qos_summary(qos_sum, sizeof(qos_sum));
    fprintf(f, "{\n");
    fprintf(f, "  \"smp\": %u,\n", vphone_hv_g_smp_cpus);
    fprintf(f, "  \"dram_mb\": %llu,\n", (unsigned long long)(vphone_hv_g_dram_size >> 20));
    fprintf(f, "  \"aot_cache_hit\": %s,\n", vphone_hv_g_aot_cache_hit ? "true" : "false");
    fprintf(f, "  \"qos_policy\": \"%s\",\n", qos_sum);
    fprintf(f, "  \"hw_regs\": {\"dbg45\": %d, \"csv2_2\": %d, \"amair\": %d, \"afsr0\": %d, \"afsr1\": %d, \"mdccint\": %d, \"scxtnum0\": %d, \"scxtnum1\": %d, \"host_tlbi\": %d},\n",
            vphone_hv_g_has_dbg45 ? 1 : 0, vphone_hv_g_has_csv2_2 ? 1 : 0, vphone_hv_g_has_amair ? 1 : 0,
            vphone_hv_g_has_afsr0 ? 1 : 0, vphone_hv_g_has_afsr1 ? 1 : 0, vphone_hv_g_has_mdccint ? 1 : 0, vphone_hv_g_has_scxtnum0 ? 1 : 0,
            vphone_hv_g_has_scxtnum1 ? 1 : 0, vphone_hv_g_has_host_tlbi ? 1 : 0);
    fprintf(f, "  \"timings_ms\": {\"fw_load\": %.2f, \"first_uart\": %.2f, \"mount_root\": %.2f, \"launchd\": %.2f, \"first_frame\": %.2f, \"total\": %.2f},\n",
            bench_ticks_to_ms(t0, vphone_hv_g_t_fw_loaded),
            bench_ticks_to_ms(t0, atomic_load_explicit(&vphone_hv_g_t_first_uart, memory_order_acquire)),
            bench_ticks_to_ms(t0, atomic_load_explicit(&vphone_hv_g_t_mount_root, memory_order_acquire)),
            bench_ticks_to_ms(t0, atomic_load_explicit(&vphone_hv_g_t_launchd, memory_order_acquire)),
            bench_ticks_to_ms(t0, pg_t_fr),
            bench_ticks_to_ms(t0, t_end));
    fprintf(f, "  \"hvc\": {\"total\": %llu, \"genter\": %llu, \"gexit\": %llu, \"eret\": %llu, \"vbar\": %llu, \"ttbr0_rd\": %llu, \"ttbr0_wr\": %llu, \"sctlr_wr\": %llu, \"sctlr_rd\": %llu, \"exc_reg\": %llu, \"pan\": %llu, \"txm_svc\": %llu, \"uart_putc\": %llu, \"tlbi_stub\": %llu, \"el0_ec0\": %llu, \"el0_x1\": %llu, \"el0_gfni\": %llu, \"nopac\": %llu, \"s3_hvc\": %llu},\n",
            (unsigned long long)hvc, (unsigned long long)ge, (unsigned long long)gx, (unsigned long long)er,
            (unsigned long long)vb, (unsigned long long)t0r, (unsigned long long)t0w, (unsigned long long)sw,
            (unsigned long long)sr, (unsigned long long)exr, (unsigned long long)pan, (unsigned long long)svc,
            (unsigned long long)uputc, (unsigned long long)tstub, (unsigned long long)ec0, (unsigned long long)x1c,
            (unsigned long long)gfnic, (unsigned long long)nopac, (unsigned long long)s3h);
    fprintf(f, "  \"top_s3\": [");
    for (uint32_t k = 0; k < top_n; k++) {
        uint32_t idx = top_idx[k], ow = vphone_hv_g_s3_descs[idx];
        uint32_t is_r = (ow >> 21) & 1U, op1 = (ow >> 16) & 7U, crn = (ow >> 12) & 0xfU, crm = (ow >> 8) & 0xfU, op2 = (ow >> 5) & 7U;
        fprintf(f, "%s{\"key\": \"0x%08x\", \"op\": \"%s\", \"reg\": \"S3_%u_c%u_c%u_%u\", \"hits\": %llu}",
                k ? ", " : "", ow, is_r ? "MRS" : "MSR", op1, crn, crm, op2, (unsigned long long)s3_tot[idx]);
    }
    fprintf(f, "],\n");
    vphone_hv_write_call_stats(f, vphone_hv_g_cpu_ctxs, vphone_hv_g_smp_cpus);
    fprintf(f, "  \"shadow\": {\"roots\": %u, \"pages\": %llu, \"full\": %llu, \"va\": %llu, \"ptes\": %llu, \"tlbis\": %llu, \"stub_tlbi\": %llu, \"code_copies\": %u},\n",
            roots, (unsigned long long)pgs, (unsigned long long)full, (unsigned long long)va,
            (unsigned long long)ptes, (unsigned long long)tlbis,
            (unsigned long long)atomic_load(&vphone_hv_g_tlbi_cnt), copies);
    fprintf(f, "  \"subsystems\": {\"mmio\": %llu, \"wfi\": %llu, \"psci_on\": %llu, \"pg\": {\"gfx_r\": %llu, \"gfx_w\": %llu, \"iosfc_r\": %llu, \"iosfc_w\": %llu, \"spi48\": %llu, \"spi49\": %llu, \"frames\": %llu}, \"pci\": {\"mmio_r\": %llu, \"mmio_w\": %llu, \"msi\": %llu, \"fb\": %llu}, \"sep\": {\"mmio_r\": %llu, \"mmio_w\": %llu, \"isv0\": %llu, \"msgs\": %llu, \"tz0\": %d}}\n",
            (unsigned long long)mm, (unsigned long long)atomic_load(&vphone_hv_g_wfi_cnt),
            (unsigned long long)atomic_load(&vphone_hv_g_psci_on_cnt),
            (unsigned long long)pg_gr, (unsigned long long)pg_gw, (unsigned long long)pg_ir, (unsigned long long)pg_iw,
            (unsigned long long)pg_s48, (unsigned long long)pg_s49, (unsigned long long)pg_fr,
            (unsigned long long)pci_r, (unsigned long long)pci_w, (unsigned long long)pci_msi, (unsigned long long)pci_fb,
            (unsigned long long)sep_r, (unsigned long long)sep_w, (unsigned long long)sep_isv0,
            (unsigned long long)sep_msgs, sep_tz0 ? 1 : 0);
    fprintf(f, "}\n");
    fclose(f);
}

static void *pci_destroy_worker(void *arg) {
    vphone_pci_bus_t *pci = (vphone_pci_bus_t *)arg;
    vphone_pci_destroy_ex(pci, true);
    vphone_host_link_detach();
    return NULL;
}

void vphone_hv_teardown_engine(bool print_stats) {
    vphone_hv_teardown_engine_ex(print_stats, false);
}

void vphone_hv_teardown_engine_ex(bool print_stats, bool for_process_exit) {
    uint64_t t_end = mach_absolute_time();
    atomic_store_explicit(&vphone_hv_g_wd_fired, 1, memory_order_release);
    atomic_store_explicit(&vphone_hv_g_clean_exit, 1, memory_order_release);
    vphone_hv_vcpu_clear_pause_and_wake();
    vphone_hv_uart_flush();

    if (vphone_hv_g_gdb) { vphone_gdb_destroy(vphone_hv_g_gdb); vphone_hv_g_gdb = NULL; }
    if (vphone_hv_g_smp) { vphone_smp_destroy(vphone_hv_g_smp); vphone_hv_g_smp = NULL; }

    pthread_t pci_th;
    bool pci_async = false;
    uint64_t pgs=0, full=0, va=0, ptes=0, tlbis=0;
    uint32_t roots = 0, copies = 0;
    if (vphone_hv_g_cpu_ctxs[0].shadow) {
        vphone_shadow_get_stats(vphone_hv_g_cpu_ctxs[0].shadow, &roots, &pgs, &full, &va, &ptes, &tlbis, &copies);
    }
    if (print_stats) {
        uint64_t hvc=0, ge=0, gx=0, er=0, vb=0, mm=0, t0w=0;
        for (uint32_t c = 0; c < vphone_hv_g_smp_cpus; c++) {
            vphone_hv_ap_cpu_t *cc = &vphone_hv_g_cpu_ctxs[c];
            hvc+=cc->hvc_cnt; ge+=cc->genter_cnt; gx+=cc->gexit_cnt; er+=cc->eret_cnt; vb+=cc->vbar_cnt; mm+=cc->mmio_cnt; t0w+=cc->ttbr0_wr_cnt;
        }
        printf("[STATS] smp=%u psci_on=%llu wfi=%llu uart=%llu hvc=%llu (ge=%llu gx=%llu er=%llu vbar=%llu) mmio=%llu ttbr0_w=%llu\n",
               vphone_hv_g_smp_cpus,(unsigned long long)atomic_load(&vphone_hv_g_psci_on_cnt),(unsigned long long)atomic_load(&vphone_hv_g_wfi_cnt),(unsigned long long)atomic_load(&vphone_hv_g_uart_w_cnt),hvc,ge,gx,er,vb,mm,t0w);
        printf("[SHADOW] roots=%u pages=%llu full=%llu va=%llu ptes=%llu tlbis=%llu stub_tlbi=%llu code_copies=%u\n", roots, pgs, full, va, ptes, tlbis, (unsigned long long)atomic_load(&vphone_hv_g_tlbi_cnt), copies);
    }
    uint64_t pg_gr=0, pg_gw=0, pg_ir=0, pg_iw=0, pg_s48=0, pg_s49=0, pg_fr=0, pg_t_fr=0;
    uint64_t pci_r=0, pci_w=0, pci_msi=0, pci_fb=0;
    uint64_t sep_r=0, sep_w=0, sep_isv0=0, sep_msgs=0, sep_pc=0; bool sep_tz0 = false;
    if (vphone_hv_g_pg) {
        pg_fr = vphone_pg_frame_count(vphone_hv_g_pg);
        pg_t_fr = vphone_pg_first_frame_ticks(vphone_hv_g_pg);
        vphone_pg_get_stats(vphone_hv_g_pg,&pg_gr,&pg_gw,&pg_ir,&pg_iw,&pg_s48,&pg_s49);
        if (print_stats) {
            int prc = vphone_hv_g_png_path ? vphone_pg_save_png(vphone_hv_g_pg, vphone_hv_g_png_path) : -1;
            printf("[PG] gfx=(%llu/%llu) iosfc=(%llu/%llu) spi48=%llu spi49=%llu frames=%llu png_rc=%d\n",pg_gr,pg_gw,pg_ir,pg_iw,pg_s48,pg_s49,pg_fr,prc);
        }
    }
    if (vphone_hv_g_usb) {
        if (print_stats) {
            vphone_usb_stats_t us = {0};
            vphone_usb_get_stats(vphone_hv_g_usb, &us);
            printf("[USB] conn=%d vid=0x%04x pid=0x%04x ctrl=%llu bulk=%llu rst=%llu vq0=%llu vq1=%llu mux=%llu\n",
                   us.connected ? 1 : 0, us.vid, us.pid, us.ctrl_transfers, us.bulk_transfers,
                   us.resets, us.vq0_events, us.vq1_responses, us.usbmux_requests);
        }
        vphone_usb_destroy(vphone_hv_g_usb);
        vphone_hv_g_usb = NULL;
    }
    vphone_hv_g_usb_dev = NULL;
    if (for_process_exit && !print_stats && vphone_hv_g_pci) {
        vphone_pci_bus_t *pci_to_destroy = vphone_hv_g_pci;
        vphone_hv_g_pci = NULL;
        if (pthread_create(&pci_th, NULL, pci_destroy_worker, pci_to_destroy) == 0) {
            pci_async = true;
        } else {
            vphone_pci_destroy_ex(pci_to_destroy, true);
            vphone_host_link_detach();
        }
    }
    if (vphone_hv_g_pci) {
        vphone_pci_get_stats(vphone_hv_g_pci,&pci_r,&pci_w,&pci_msi,&pci_fb);
        if (print_stats) {
            printf("[PCI] mmio=(%llu/%llu) msi=%llu fb=%llu\n",pci_r,pci_w,pci_msi,pci_fb);
            vphone_avp_accel_stats_t as = {0};
            vphone_avp_accel_get_stats(&as);
            printf("[AVP] vt=(req=%llu notif=%llu subs=%llu err=%llu) scaler=(op1=%llu op2=%llu err=%llu)\n",
                   as.vt_reqs, as.vt_notifs, as.vt_subs, as.vt_errs,
                   as.scaler_op1, as.scaler_op2, as.scaler_errs);
        }
        vphone_pci_destroy(vphone_hv_g_pci); vphone_hv_g_pci = NULL;
        vphone_host_link_detach();
    }
    if (vphone_hv_g_power) {
        vphone_pci_power_destroy(vphone_hv_g_power);
        vphone_hv_g_power = NULL;
    }
    vphone_hv_pg_wrlock();
    vphone_pg_bridge_t *pg_to_destroy = vphone_hv_g_pg;
    vphone_hv_g_pg = NULL;
    vphone_hv_pg_unlock();
    if (pg_to_destroy && !(for_process_exit && vphone_hv_g_dfu_mode)) {
        vphone_pg_destroy(pg_to_destroy);
    }
    if (vphone_hv_g_sep) {
        vphone_sep_get_stats(vphone_hv_g_sep,&sep_r,&sep_w,&sep_isv0,&sep_msgs,&sep_tz0,&sep_pc);
        if (print_stats) {
            printf("[SEP] mmio=(%llu/%llu isv0=%llu) msgs=%llu tz0=%d pc=0x%llx\n",sep_r,sep_w,sep_isv0,sep_msgs,sep_tz0?1:0,sep_pc);
        }
        vphone_sep_stop(vphone_hv_g_sep);
        vphone_hv_mmio_join_sep_boot();
        if (!for_process_exit) {
            vphone_sep_destroy(vphone_hv_g_sep);
        }
        vphone_hv_g_sep = NULL;
    } else {
        vphone_hv_mmio_join_sep_boot();
    }
    if (print_stats && vphone_hv_g_bench_json_path) {
        write_bench_json_file(vphone_hv_g_bench_json_path, t_end,
                              roots, pgs, full, va, ptes, tlbis, copies,
                              pg_gr, pg_gw, pg_ir, pg_iw, pg_s48, pg_s49, pg_fr, pg_t_fr,
                              pci_r, pci_w, pci_msi, pci_fb,
                              sep_r, sep_w, sep_isv0, sep_msgs, sep_tz0);
    }
    if (vphone_hv_g_pl011) { vphone_pl011_destroy(vphone_hv_g_pl011); vphone_hv_g_pl011 = NULL; }
    if (vphone_hv_g_pl061) { vphone_pl061_destroy(vphone_hv_g_pl061); vphone_hv_g_pl061 = NULL; }
    if (pci_async) pthread_join(pci_th, NULL);
    vphone_hv_mmio_destroy_blks();
    if (for_process_exit) {
        vphone_snap_tx_rollback(&vphone_hv_g_snap_tx);
        return;
    }
    {
        vphone_shadow_t *shared_sh = NULL;
        for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) {
            if (!shared_sh && vphone_hv_g_cpu_ctxs[c].shadow) shared_sh = vphone_hv_g_cpu_ctxs[c].shadow;
            vphone_hv_g_cpu_ctxs[c].shadow = NULL;
        }
        if (shared_sh) vphone_shadow_destroy(shared_sh);
    }
    if (g_hv_vm_created) { hv_vm_destroy(); g_hv_vm_created = false; }
    if (vphone_hv_g_rom)  { munmap(vphone_hv_g_rom, VPHONE_ROM_SIZE); vphone_hv_g_rom = NULL; }
    if (vphone_hv_g_ram)  { if (vphone_hv_g_ram != vphone_hv_g_external_ram) munmap(vphone_hv_g_ram, (size_t)vphone_hv_g_dram_size); vphone_hv_g_ram = NULL; }
    vmm_drop_ram_handle();
    vmm_drop_external_ram_state();
    vphone_snap_tx_rollback(&vphone_hv_g_snap_tx);
    vphone_hv_vcpu_reset();
    vphone_hv_boot_reset_ro_cache();
    vphone_hv_g_boot_cntvct = 0ULL;
}

static bool usb_vq_pop_cb(void *ctx, uint16_t qidx, uint16_t *out_head,
                          vphone_usb_iov_t *r, uint32_t *nr,
                          vphone_usb_iov_t *w, uint32_t *nw) {
    vphone_pci_dev_t *dev = (vphone_pci_dev_t *)ctx;
    if (!dev || !out_head || !nr || !nw) return false;
    vphone_vq_chain_t chain;
    if (!vphone_vq_pop(dev, qidx, out_head, &chain)) return false;
    uint32_t r_cnt = chain.nr < VPHONE_USB_MAX_IOV ? chain.nr : VPHONE_USB_MAX_IOV;
    uint32_t w_cnt = chain.nw < VPHONE_USB_MAX_IOV ? chain.nw : VPHONE_USB_MAX_IOV;
    for (uint32_t i = 0; i < r_cnt; i++) { r[i].base = chain.r[i].base; r[i].len = chain.r[i].len; }
    for (uint32_t i = 0; i < w_cnt; i++) { w[i].base = chain.w[i].base; w[i].len = chain.w[i].len; }
    *nr = r_cnt;
    *nw = w_cnt;
    return true;
}

static void usb_vq_push_cb(void *ctx, uint16_t qidx, uint16_t head, uint32_t used_len) {
    vphone_pci_dev_t *dev = (vphone_pci_dev_t *)ctx;
    if (dev) vphone_vq_complete(dev, qidx, head, used_len);
}

static void usb_vq_irq_cfg_cb(void *ctx) {
    vphone_pci_dev_t *dev = (vphone_pci_dev_t *)ctx;
    if (dev) vphone_pci_dev_notify_config(dev);
}

static void usb_pci_on_queue_notify(vphone_pci_dev_t *dev, uint16_t qid, void *ctx) {
    (void)dev; (void)ctx;
    if (vphone_hv_g_usb) vphone_usb_vq_notify(vphone_hv_g_usb, qid);
}

static void usb_pci_on_reset(vphone_pci_dev_t *dev, void *ctx) {
    (void)dev; (void)ctx;
    if (vphone_hv_g_usb) vphone_usb_reset(vphone_hv_g_usb);
}

static void usb_pci_on_status_change(vphone_pci_dev_t *dev, uint8_t status, void *ctx) {
    (void)dev; (void)ctx;
    if (vphone_hv_g_usb) vphone_usb_pci_status_change(vphone_hv_g_usb, status);
}

static uint64_t usb_pci_cfg_read(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, void *ctx) {
    (void)dev; (void)ctx;
    return vphone_hv_g_usb ? (uint64_t)vphone_usb_pci_cfg_read(vphone_hv_g_usb, off, sz) : 0ULL;
}

static void usb_pci_cfg_write(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, uint64_t val, void *ctx) {
    (void)dev; (void)ctx;
    if (vphone_hv_g_usb) vphone_usb_pci_cfg_write(vphone_hv_g_usb, off, sz, (uint32_t)val);
}

static uint8_t usb_pci_snap_save(vphone_pci_dev_t *dev, void *ctx) {
    (void)dev; (void)ctx;
    return vphone_usb_quiesced_disabled(vphone_hv_g_usb) ? 1U : 0U;
}

static void usb_pci_on_restored(vphone_pci_dev_t *dev, uint8_t status, uint8_t snap_state, void *ctx) {
    (void)dev; (void)ctx;
    if (vphone_hv_g_usb) vphone_usb_restore_attach(vphone_hv_g_usb, status, snap_state != 0U);
}

int vphone_hv_init_engine(vphone_hv_vmm_ctx_t *vctx, uint64_t *out_entry_pa, uint64_t *out_ba_pa,
                          char *err_buf, size_t err_cap) {
    vphone_hv_qos_init_process();
    vphone_snap_tx_init(&vphone_hv_g_snap_tx);
    if (vphone_hv_g_disk_path && vphone_hv_g_disk_path[0] && !vphone_blkio_is_url(vphone_hv_g_disk_path)) {
        char vm_dir[1024];
        if (vmm_parent_dir(vphone_hv_g_disk_path, vm_dir, sizeof(vm_dir))) {
            (void)vphone_snap_tx_recover_journal(vm_dir);
        }
    }
    if (vphone_hv_g_dfu_mode && vphone_hv_g_disk_explicit && vphone_blkio_is_url(vphone_hv_g_disk_path)) {
        /* The boot ROM's SimpleVirtioBlock reads the image as a file. */
        vphone_hv_set_err(err_buf, err_cap, "DFU mode needs a local disk image");
        goto fail;
    }
    vphone_hv_g_boot_cntvct = mach_absolute_time();
    vphone_hv_g_t_boot_start = vphone_hv_g_boot_cntvct;
    vphone_hv_g_dram_base = vphone_hv_g_dfu_mode ? VPHONE_SRAM_BASE : VPHONE_DRAM_BASE;
    vphone_hv_g_snap_restoring = false;
    char snap_sstor_target[1024] = {0};
    if (atomic_load(&vphone_hv_g_use_sep)) {
        if (vphone_hv_g_sep_storage_path && vphone_hv_g_sep_storage_path[0])
            snprintf(snap_sstor_target, sizeof(snap_sstor_target), "%s", vphone_hv_g_sep_storage_path);
        else if (vphone_hv_g_fw_dir && vphone_hv_g_fw_dir[0])
            snprintf(snap_sstor_target, sizeof(snap_sstor_target), "%s/sep_storage.bin", vphone_hv_g_fw_dir);
    }
    if (vphone_hv_g_snapshot_load_dir && vphone_hv_g_snapshot_load_dir[0]) {
        if (vphone_hv_snapshot_preflight(vphone_hv_g_snapshot_load_dir, err_buf, err_cap) != 0) {
            goto fail;
        }
        if (!vphone_hv_g_external_disk_snapshot && vphone_hv_g_disk_path && vphone_hv_g_disk_path[0]) {
            char rdisk[1024];
            snprintf(rdisk, sizeof(rdisk), "%s/disk.img", vphone_hv_g_snapshot_load_dir);
            if (vphone_snap_tx_stage(&vphone_hv_g_snap_tx, rdisk, vphone_hv_g_disk_path) != 0) {
                vphone_hv_set_err(err_buf, err_cap, "failed to stage disk.img from snapshot");
                goto fail;
            }
        }
        if (vphone_hv_g_nvram_path && vphone_hv_g_nvram_path[0]) {
            char rnv[1024];
            snprintf(rnv, sizeof(rnv), "%s/nvram.base", vphone_hv_g_snapshot_load_dir);
            if (vphone_snap_tx_stage(&vphone_hv_g_snap_tx, rnv, vphone_hv_g_nvram_path) != 0) {
                vphone_hv_set_err(err_buf, err_cap, "failed to stage nvram.bin from snapshot");
                goto fail;
            }
        }
        if (snap_sstor_target[0]) {
            char sbase[1024];
            snprintf(sbase, sizeof(sbase), "%s/sep_storage.base", vphone_hv_g_snapshot_load_dir);
            if (access(sbase, R_OK) == 0 && vphone_snap_tx_stage(&vphone_hv_g_snap_tx, sbase, snap_sstor_target) != 0) {
                vphone_hv_set_err(err_buf, err_cap, "failed to stage SEPStorage from snapshot");
                goto fail;
            }
        }
        if (vphone_snap_tx_swap(&vphone_hv_g_snap_tx) != 0) {
            vphone_hv_set_err(err_buf, err_cap, "failed to transactionally replace persistent files from snapshot");
            goto fail;
        }
        vphone_hv_g_snap_restoring = true;
    }
    if (!(vphone_hv_g_ram = vphone_hv_alloc_ram(vphone_hv_g_dram_size, err_buf, err_cap))) goto fail;
    if (atomic_load(&vphone_hv_g_use_sep)) {
        char osep[1024], sfw[1024], sstor[1024];
        osep[0] = sfw[0] = sstor[0] = '\0';
        if (vphone_hv_g_opensep_path && vphone_hv_g_opensep_path[0]) snprintf(osep, sizeof(osep), "%s", vphone_hv_g_opensep_path);
        else if (vphone_hv_g_fw_dir && vphone_hv_g_fw_dir[0]) snprintf(osep, sizeof(osep), "%s/OpenSEP.bin", vphone_hv_g_fw_dir);
        if (snap_sstor_target[0]) snprintf(sstor, sizeof(sstor), "%s", snap_sstor_target);
        if (!vphone_hv_g_dfu_mode && !vphone_hv_g_snap_restoring && vphone_hv_g_fw_dir && vphone_hv_g_fw_dir[0]) {
            snprintf(sfw, sizeof(sfw), "%s/sep-firmware.img4", vphone_hv_g_fw_dir);
            if (access(sfw, R_OK) != 0) snprintf(sfw, sizeof(sfw), "%s/sep-firmware.im4p", vphone_hv_g_fw_dir);
        }
        if (osep[0] && access(osep, R_OK) == 0) {
            vphone_hv_g_sep = vphone_sep_create(
                vphone_hv_g_ram,
                vphone_hv_g_dram_base,
                vphone_hv_g_dram_size,
                osep,
                (sfw[0] && access(sfw, R_OK) == 0) ? sfw : NULL,
                sstor[0] ? sstor : NULL,
                vphone_hv_spi_cb,
                NULL
            );
            if (vphone_hv_g_sep) vphone_sep_set_ecid(vphone_hv_g_sep, vphone_hv_g_ecid);
        }
    }

    hv_return_t vm_rc = vphone_hv_create_initial_vm(hv_vm_create, vphone_hv_sep_park_enabled());
    if (vm_rc != HV_SUCCESS) {
        char detail[160];
        snprintf(detail, sizeof(detail), "hv_vm_create failed: 0x%x%s", (unsigned)vm_rc,
                 vm_rc == HV_NO_RESOURCES ? " (HV_NO_RESOURCES, check kern.hv.max_address_spaces)" : "");
        vphone_hv_set_err(err_buf, err_cap, detail);
        goto fail;
    }
    g_hv_vm_created = true;
    if (__builtin_available(macOS 15.2, *)) {
        hv_vcpu_config_t vcfg = hv_vcpu_config_create();
        uint64_t pfr0 = 0, dfr0 = 0;
        if (vcfg) {
            if (hv_vcpu_config_get_feature_reg(vcfg, HV_FEATURE_REG_ID_AA64PFR0_EL1, &pfr0) == HV_SUCCESS)
                vphone_hv_g_has_csv2_2 = (((pfr0 >> 56) & 0xfU) >= 2U);
            if (hv_vcpu_config_get_feature_reg(vcfg, HV_FEATURE_REG_ID_AA64DFR0_EL1, &dfr0) == HV_SUCCESS)
                vphone_hv_g_has_dbg45 = ((((dfr0 >> 12) & 0xfU) + 1U) >= 6U && (((dfr0 >> 28) & 0xfU) + 1U) >= 2U);
            os_release(vcfg);
        }
    }
    hv_gic_config_t gcfg = hv_gic_config_create();
    hv_gic_config_set_distributor_base(gcfg, VPHONE_GICD_BASE); hv_gic_config_set_redistributor_base(gcfg, VPHONE_GICR_BASE);
    hv_gic_config_set_msi_region_base(gcfg, VPHONE_GICM_BASE); hv_gic_config_set_msi_interrupt_range(gcfg, VPHONE_GICM_SPI_BASE, VPHONE_GICM_SPI_COUNT);
    hv_return_t gic_rc = hv_gic_create(gcfg);
    os_release(gcfg);
    if (gic_rc != HV_SUCCESS) { vphone_hv_set_err(err_buf, err_cap, "hv_gic_create failed"); goto fail; }
    /* Probe with the GIC in place: creating it changes which EL1 registers trap. On M2,
     * MDCCINT_EL1 keeps its value without a GIC but traps (EC 0x18) once one exists. */
    vphone_hv_probe_hw_scratch_regs();
    if (vphone_hv_g_snap_restoring && vphone_hv_g_snapshot_load_dir &&
        vphone_hv_snapshot_preflight(vphone_hv_g_snapshot_load_dir, err_buf, err_cap) != 0) {
        goto fail;
    }
    {
        uint64_t shadow_ipa = vphone_hv_g_dram_base + vphone_hv_g_dram_size;
        vphone_shadow_t *sh = vphone_shadow_create(
            vphone_hv_g_ram, vphone_hv_g_dram_base, vphone_hv_g_dram_size, shadow_ipa);
        if (!sh) {
            vphone_hv_set_err(err_buf, err_cap, "vphone_shadow_create failed");
            goto fail;
        }
        for (uint32_t c = 0; c < vphone_hv_g_smp_cpus; c++) {
            vphone_hv_g_cpu_ctxs[c].shadow = sh;
        }
    }

    uint64_t entry_pa = 0, ba_pa = 0, sep_stage = 0;

    vphone_hv_g_active_vctx = vctx;
    if (vphone_hv_g_snap_restoring) {
        /* Guest RAM was read from ram.base when it was allocated; vctx is restored from ap.bin below. */
    } else if (vphone_hv_g_dfu_mode) {
        if (!vphone_hv_boot_load_dfu_rom(vctx, &entry_pa, &ba_pa, err_buf, err_cap)) goto fail;
    } else {
        if (!vphone_hv_boot_load_direct_fw(vctx, &entry_pa, &ba_pa, &sep_stage, err_buf, err_cap)) goto fail;
    }

    if (vphone_hv_g_dfu_mode) {
        const uint64_t dfu_exec_win = 0x00a00000ULL;
        hv_return_t rc_exec = hv_vm_map(
            vphone_hv_g_ram,
            vphone_hv_g_dram_base,
            dfu_exec_win,
            HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC
        );
        hv_return_t rc_rest = (rc_exec == HV_SUCCESS)
            ? hv_vm_map(
                vphone_hv_g_ram + dfu_exec_win,
                vphone_hv_g_dram_base + dfu_exec_win,
                vphone_hv_g_dram_size - dfu_exec_win,
                HV_MEMORY_READ | HV_MEMORY_WRITE
            )
            : rc_exec;
        if (rc_rest != HV_SUCCESS) {
            vphone_hv_set_err(err_buf, err_cap, "hv_vm_map(DRAM) failed");
            goto fail;
        }
    } else if (!vphone_hv_boot_map_dram()) {
        vphone_hv_set_err(err_buf, err_cap, "hv_vm_map(DRAM) failed");
        goto fail;
    }
    if (!vphone_hv_g_dfu_mode && !vphone_hv_g_snap_restoring) {
        vphone_hv_fast_vcpu_t def_slot = {
            .cur_sprr0    = 0x2010002030100000ULL,
            .normal_sprr0 = 0x2010002030100000ULL,
            .guest_ttbr0  = 0ULL,
            .s3_c15_c3_0  = 0ULL,
            .cur_sprr1    = 0x2020a52a302abaf5ULL,
            .sctlr_bic    = vphone_hv_g_has_scxtnum0 ? (1ULL << 20) : 0ULL,
            .sctlr_orr    = 0ULL,
        };
        if (vctx->kc_fast_state_pa && vphone_hv_boot_ensure_ram_writable(vctx->kc_fast_state_pa, VPHONE_FAST_STATE_SZ)) {
            for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) {
                memcpy(vphone_hv_g_ram + ((vctx->kc_fast_state_pa - vphone_hv_g_dram_base) + (uint64_t)c * sizeof(def_slot)),
                       &def_slot, sizeof(def_slot));
            }
        }
        if (vctx->sptm_fast_state_pa && vphone_hv_boot_ensure_ram_writable(vctx->sptm_fast_state_pa, VPHONE_FAST_STATE_SZ)) {
            for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) {
                memcpy(vphone_hv_g_ram + ((vctx->sptm_fast_state_pa - vphone_hv_g_dram_base) + (uint64_t)c * sizeof(def_slot)),
                       &def_slot, sizeof(def_slot));
            }
        }
    }
    if (!(vphone_hv_g_smp = vphone_smp_create(vphone_hv_g_smp_cpus, vphone_hv_ap_vcpu_run, vctx))) {
        vphone_hv_set_err(err_buf, err_cap, "vphone_smp_create failed");
        goto fail;
    }
    vphone_hv_g_pl011 = vphone_pl011_create(VPHONE_SPI_UART0, vphone_hv_spi_cb, NULL, vphone_hv_g_enable_stdin_rx);
    vphone_hv_g_pl061 = vphone_pl061_create(vphone_hv_spi_cb, NULL);
    if (vphone_hv_g_use_pci) {
        if (vphone_hv_g_vsock_sock && vphone_hv_g_vsock_sock[0]) unlink(vphone_hv_g_vsock_sock);
        if (!(vphone_hv_g_pci = vphone_pci_create(vphone_hv_g_ram, vphone_hv_g_dram_base, vphone_hv_g_dram_size, vphone_hv_pci_msi_cb, NULL))) {
            vphone_hv_set_err(err_buf, err_cap, "vphone_pci_create failed");
            goto fail;
        }
        if (vphone_hv_g_pci && !vphone_hv_g_snap_restoring &&
            (vphone_hv_g_external_ram == NULL || vphone_hv_g_external_ram_entry != MACH_PORT_NULL)) {
            void *shared = vphone_hv_ram_map(NULL, (size_t)vphone_hv_g_dram_size, 0);
            if (shared == MAP_FAILED || !vphone_pci_set_ram_shared(vphone_hv_g_pci, shared))
                fprintf(stderr, "[PCI] second DRAM mapping failed; disk I/O uses the first\n");
        }
        bool attach_root = vphone_hv_g_boot_disk || vphone_hv_g_disk_explicit || (vphone_hv_g_disk_path && access(vphone_hv_g_disk_path, R_OK) == 0);
        if (vphone_hv_g_dfu_mode) {
            if (attach_root &&
                vphone_pci_attach_blk_opts(vphone_hv_g_pci, VPHONE_PCI_SLOT_BLK, vphone_hv_g_disk_path, false, 1U, &vphone_hv_g_disk_io) != 0) {
                vphone_hv_set_err(err_buf, err_cap, "vphone_pci_attach_blk(root) failed");
                goto fail;
            }
        } else if (attach_root && vphone_pci_attach_blk_opts(vphone_hv_g_pci, VPHONE_PCI_SLOT_BLK, vphone_hv_g_disk_path, false, 0U, &vphone_hv_g_disk_io) != 0) {
            vphone_hv_set_err(err_buf, err_cap, "vphone_pci_attach_blk failed");
            goto fail;
        }
        if (attach_root && vphone_hv_g_snap_restoring && vphone_hv_g_external_disk_snapshot &&
            vphone_hv_g_snapshot_load_dir &&
            vphone_hv_snapshot_validate_blk_size(vphone_hv_g_snapshot_load_dir,
                                                 vphone_pci_get_blk_size(vphone_hv_g_pci),
                                                 err_buf, err_cap) != 0) {
            goto fail;
        }
        /* The util disk: the boot firmware and the NVRAM. A guest from a warm snapshot
         * that was saved without it has looked for its disks before and leaves it alone. */
        if ((vphone_hv_g_dfu_mode || vphone_hv_g_snap_restoring || vphone_hv_g_nvram_saved) &&
            vphone_hv_g_nvram_path && vphone_hv_g_nvram_path[0] && access(vphone_hv_g_nvram_path, R_OK) == 0 &&
            vphone_pci_attach_blk_ex(vphone_hv_g_pci, VPHONE_PCI_SLOT_UTIL_BLK, vphone_hv_g_nvram_path, false, 2U) != 0) {
            printf("[nvram] the util disk cannot be attached, what the guest saves is not kept\n");
        }
        vphone_pci_attach_vsock(vphone_hv_g_pci, 3ULL, (vphone_hv_g_vsock_sock && vphone_hv_g_vsock_sock[0]) ? vphone_hv_g_vsock_sock : NULL);
        if (vphone_hv_g_camera_sock && vphone_hv_g_camera_sock[0]) vphone_pci_vsock_add_port(vphone_hv_g_pci, 1338U, vphone_hv_g_camera_sock);
        if (vphone_hv_g_net_fd >= 0) {
            /* With a host link, virtio-net talks to its switch instead. */
            int link_fd = vphone_host_link_attach(vphone_hv_g_net_fd, vphone_hv_g_mac, &vphone_hv_g_host_link);
            if (vphone_pci_attach_net_fd(vphone_hv_g_pci, vphone_hv_g_mac, link_fd >= 0 ? link_fd : vphone_hv_g_net_fd) == 0 &&
                vphone_hv_g_close_net_fd) {
                close(vphone_hv_g_net_fd);
                vphone_hv_g_net_fd = -1;
            }
            if (link_fd >= 0) close(link_fd); /* virtio-net has its own copy */
        } else {
            vphone_pci_attach_net(vphone_hv_g_pci, vphone_hv_g_mac);
        }
        vphone_pci_attach_rng(vphone_hv_g_pci);
        vphone_pci_attach_input_touch(vphone_hv_g_pci);
        if (!vphone_hv_g_disable_keyboard) vphone_pci_attach_input_kbd(vphone_hv_g_pci);
        vphone_pci_attach_snd_ex(vphone_hv_g_pci, vphone_hv_g_headless);
        if (!vphone_hv_g_disable_balloon) {
            vphone_pci_attach_balloon(vphone_hv_g_pci, vphone_hv_g_min_dram_size);
        }
        if (!vphone_hv_g_dfu_mode) {
            vphone_hv_g_power = vphone_pci_power_attach_ex(vphone_hv_g_pci, vphone_hv_g_ac_power_only);
        }
        if (!vphone_hv_g_dfu_mode && vphone_hv_g_virtio_fs_path && vphone_hv_g_virtio_fs_path[0]) {
            const char *fs_tag = (vphone_hv_g_virtio_fs_tag && vphone_hv_g_virtio_fs_tag[0])
                ? vphone_hv_g_virtio_fs_tag : "shared";
            if (vphone_pci_attach_fs(vphone_hv_g_pci, fs_tag, vphone_hv_g_virtio_fs_path) != 0) {
                vphone_hv_set_err(err_buf, err_cap, "vphone_pci_attach_fs failed");
                goto fail;
            }
        }
    }
    /* Preflight already checked the SEP configuration. Command L restores the
     * worker's private state and leaves its vCPU paused. Overlap this I/O with
     * display setup, keeping event delivery and the completion check after AP
     * restore. The common failure path stops and joins the worker. */
    if (vphone_hv_g_snap_restoring && vphone_hv_g_sep && atomic_load(&vphone_hv_g_use_sep) &&
        vphone_sep_begin_load_snapshot(vphone_hv_g_sep, vphone_hv_g_snapshot_load_dir) != 0) {
        vphone_hv_set_err(err_buf, err_cap, "vphone_sep_begin_load_snapshot failed");
        goto fail;
    }
    if (vphone_hv_g_use_pg) {
        if (vphone_hv_g_snap_restoring) {
            char pgp[1024], iop[1024];
            snprintf(pgp, sizeof(pgp), "%s/pg.bin", vphone_hv_g_snapshot_load_dir);
            snprintf(iop, sizeof(iop), "%s/iosfc.bin", vphone_hv_g_snapshot_load_dir);
            vphone_hv_g_pg = vphone_pg_create_restore(vphone_hv_g_ram, vphone_hv_g_dram_base, vphone_hv_g_dram_size, vphone_hv_g_width, vphone_hv_g_height, vphone_hv_g_ppi, vphone_hv_g_scale, vphone_hv_g_refresh_hz, vphone_hv_g_shader_cache_path, vphone_hv_spi_cb, NULL, pgp, iop);
            if (!vphone_hv_g_pg) {
                vphone_hv_set_err(err_buf, err_cap, "vphone_pg_create_restore failed");
                goto fail;
            }
        } else {
            vphone_hv_g_pg = vphone_pg_create_ex(vphone_hv_g_ram, vphone_hv_g_dram_base, vphone_hv_g_dram_size, vphone_hv_g_width, vphone_hv_g_height, vphone_hv_g_ppi, vphone_hv_g_scale, vphone_hv_g_refresh_hz, vphone_hv_g_shader_cache_path, vphone_hv_spi_cb, NULL);
        }
        if (vphone_hv_g_pg && vphone_hv_g_pci) {
            (void)vphone_pci_attach_avp_videotoolbox(vphone_hv_g_pci, vphone_hv_g_pg);
            (void)vphone_pci_attach_avp_scaler(vphone_hv_g_pci, vphone_hv_g_pg);
        }
    }
    if (vphone_hv_g_pci) {
        static const vphone_pci_custom_virtio_ops_t k_usb_pci_ops = {
            .on_queue_notify = usb_pci_on_queue_notify,
            .on_reset = usb_pci_on_reset,
            .on_status_change = usb_pci_on_status_change,
            .cfg_read = usb_pci_cfg_read,
            .cfg_write = usb_pci_cfg_write,
            .snap_save = usb_pci_snap_save,
            .on_restored = usb_pci_on_restored,
        };
        static const vphone_usb_vq_ops_t k_usb_vq_ops = {
            .pop_vq = usb_vq_pop_cb,
            .push_vq = usb_vq_push_cb,
            .irq_config = usb_vq_irq_cfg_cb,
        };
        static const uint32_t k_usb_cfg_init = 0U;
        vphone_pci_custom_virtio_desc_t usb_desc = {
            .slot = VPHONE_PCI_SLOT_USB,
            .vendor_id = VPHONE_USB_PCI_VENDOR_ID,
            .device_id = VPHONE_USB_PCI_DEVICE_ID,
            .subsystem_vendor_id = VPHONE_USB_PCI_VENDOR_ID,
            .subsystem_id = VPHONE_USB_PCI_SUBSYSTEM_ID,
            .class_code = VPHONE_USB_PCI_CLASS_CODE,
            .revision_id = 1U,
            .num_queues = VPHONE_USB_NUM_QUEUES,
            .device_features = 0ULL,
            .dev_cfg = &k_usb_cfg_init,
            .dev_cfg_len = (uint32_t)sizeof(k_usb_cfg_init),
        };
        vphone_hv_g_usb_dev = vphone_pci_attach_custom(vphone_hv_g_pci, &usb_desc, &k_usb_pci_ops, NULL);
        if (vphone_hv_g_usb_dev) {
            vphone_hv_g_usb = vphone_usb_create(vphone_hv_g_usb_sock, vphone_hv_g_usbmuxd_sock, vphone_hv_g_ecid, &k_usb_vq_ops, vphone_hv_g_usb_dev);
        }
    } else if (vphone_hv_g_dfu_mode) {
        vphone_hv_g_usb = vphone_usb_create(vphone_hv_g_usb_sock, vphone_hv_g_usbmuxd_sock, vphone_hv_g_ecid, NULL, NULL);
    }
    if (vphone_hv_g_usb) {
        vphone_usb_set_guest_ram(vphone_hv_g_usb, vphone_hv_g_ram, vphone_hv_g_dram_base, vphone_hv_g_dram_size);
    }
    if (vphone_hv_g_gdb_port >= 0) {
        vphone_hv_g_gdb = vphone_gdb_create(vphone_hv_g_gdb_port, vphone_hv_vcpu_get_gdb_ops(), NULL);
        if (!vphone_hv_g_gdb) fprintf(stderr, "[VMM] WARN: failed to bind GDB stub on port %d\n", vphone_hv_g_gdb_port);
    }
    if (vphone_hv_g_snap_restoring && vphone_hv_g_pci) {
        /* Hold PCI background workers quiesced until CPU0 finishes hv_gic_set_state */
        if (vphone_pci_quiesce_workers(vphone_hv_g_pci) != 0) {
            vphone_hv_set_err(err_buf, err_cap, "vphone_pci_quiesce_workers failed");
            goto fail;
        }
        char pcip[1024];
        snprintf(pcip, sizeof(pcip), "%s/pci.bin", vphone_hv_g_snapshot_load_dir);
        if (vphone_pci_load_state(vphone_hv_g_pci, pcip) != 0) {
            vphone_hv_set_err(err_buf, err_cap, "vphone_pci_load_state failed");
            goto fail;
        }
    }
    if (vphone_hv_g_snap_restoring && vphone_hv_g_snapshot_load_dir) {
        vphone_hv_populate_platform_cfg();
        if (vphone_hv_snapshot_load_ap_meta(vphone_hv_g_snapshot_load_dir, vctx) != 0) {
            vphone_hv_set_err(err_buf, err_cap, "vphone_hv_snapshot_load_ap_meta failed");
            goto fail;
        }
        if (vphone_hv_g_sep && atomic_load(&vphone_hv_g_use_sep) != 0) {
            atomic_store(&vphone_hv_g_use_sep, 1);
            if (vphone_sep_finish_load_snapshot(vphone_hv_g_sep) != 0) {
                vphone_hv_set_err(err_buf, err_cap, "vphone_sep_load_snapshot failed");
                goto fail;
            }
        }
    } else if (vphone_hv_g_sep && (vphone_hv_g_dfu_mode || atomic_load(&vphone_hv_g_use_sep) == 1)) {
        atomic_store(&vphone_hv_g_use_sep, 1);
        if (vphone_hv_g_sepos_preboot && !vphone_hv_g_dfu_mode) vphone_sep_bootstrap_sepos(vphone_hv_g_sep, sep_stage);
        else vphone_sep_start(vphone_hv_g_sep);
    }
    vphone_hv_g_t_fw_loaded = mach_absolute_time();
    *out_entry_pa = entry_pa;
    *out_ba_pa = ba_pa;
    return 0;

fail:
    vphone_hv_teardown_engine(false);
    vphone_snap_tx_rollback(&vphone_hv_g_snap_tx);
    return -1;
}
