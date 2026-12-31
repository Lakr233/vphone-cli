#define _DARWIN_C_SOURCE
#include "vphone_hv_main_internal.h"
#include "vphone_hv_snap.h"
#include "vphone_hv_qos.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <mach/mach.h>
#include <string.h>

struct vphone_hv_session {
    vphone_hv_vmm_ctx_t vctx;
    uint64_t            sptm_entry_pa;
    uint64_t            ba_pa;
    pthread_t           cpu0_th;
    bool                cpu0_started;
    bool                cpu0_joined;
    atomic_int          running;
    atomic_int          exit_notified;
    vphone_hv_exit_cb   on_exit;
    void               *on_exit_ctx;
    int                 exit_code;
    char                exit_reason[128];
    char               *fw_dir_owned;
    char               *disk_path_owned;
    char               *rom_path_owned;
    char               *nvram_path_owned;
    char               *sep_rom_owned;
    char               *sep_storage_owned;
    char               *vsock_sock_owned;
    char               *camera_sock_owned;
    char               *usb_sock_owned;
    char               *usbmuxd_sock_owned;
    char               *cmdline_owned;
    char               *virtio_fs_tag_owned;
    char               *virtio_fs_path_owned;
    char               *disk_io_owned[4];
    char               *snapshot_load_dir_owned;
    char               *shader_cache_path_owned;
};

static vphone_hv_session_t *g_active_session = NULL;
static pthread_mutex_t g_session_lock = PTHREAD_MUTEX_INITIALIZER;

/* ==================== Embeddable Session API (vphone_hv_embed.h) ==================== */

static void *session_cpu0_worker(void *arg) {
    vphone_hv_session_t *s = (vphone_hv_session_t *)arg;
    hv_vcpu_t cpu0 = 0; hv_vcpu_exit_t *cpu0_ex = NULL;
    int rc = 0;
    const char *reason = "guest_exit";
    if (hv_vcpu_create(&cpu0, &cpu0_ex, NULL) != HV_SUCCESS) {
        vphone_hv_snap_restore_abort();
        rc = 1;
        reason = "hv_vcpu_create_failed";
    } else {
        (void)hv_vcpu_set_vtimer_offset(cpu0, vphone_hv_g_boot_cntvct);
        hv_vcpu_set_sys_reg(cpu0, HV_SYS_REG_MPIDR_EL1, 0x80000000ULL);
        hv_ipa_t rbase = 0; hv_gic_get_redistributor_base(cpu0, &rbase);
        if (vphone_smp_register_cpu0(vphone_hv_g_smp, cpu0, rbase) != 0) {
            hv_vcpu_destroy(cpu0);
            vphone_hv_snap_restore_abort();
            rc = 1;
            reason = "smp_secondary_create_failed";
        } else {
            hv_vcpu_set_reg(cpu0, HV_REG_PC, s->sptm_entry_pa);
            hv_vcpu_set_reg(cpu0, HV_REG_CPSR, 0x3c5);
            hv_vcpu_set_reg(cpu0, HV_REG_X0, s->ba_pa);
            vphone_hv_ap_vcpu_run(0, cpu0, cpu0_ex, s->sptm_entry_pa, s->ba_pa, &s->vctx);
            vphone_smp_unregister_cpu0(vphone_hv_g_smp);
            hv_vcpu_destroy(cpu0);
            if (vphone_hv_snapshot_gic_failed()) {
                rc = 1;
                reason = "gic_restore_failed";
            } else if (atomic_load_explicit(&vphone_hv_g_reboot_requested, memory_order_acquire)) {
                reason = "reboot";
            } else if (atomic_load_explicit(&vphone_hv_g_clean_exit, memory_order_acquire)) {
                reason = "stopped";
            }
        }
    }
    atomic_store_explicit(&vphone_hv_g_wd_fired, 1, memory_order_release);
    vphone_hv_kick_all_ap();
    s->exit_code = rc;
    snprintf(s->exit_reason, sizeof(s->exit_reason), "%s", reason);
    atomic_store_explicit(&s->running, 0, memory_order_release);
    vphone_hv_set_process_activity(false);
    if (s->on_exit && atomic_exchange_explicit(&s->exit_notified, 1, memory_order_acq_rel) == 0) {
        s->on_exit(s->exit_code, s->exit_reason, s->on_exit_ctx);
    }
    return NULL;
}

static void session_load_optional_bmh(const char *fw_dir) {
    char p[1024];
    static const char *const k_hex_files[] = { "boot-manifest-hash.txt", "boot-manifest-hash.hex", NULL };
    for (int fi = 0; k_hex_files[fi] != NULL; fi++) {
        snprintf(p, sizeof(p), "%s/%s", fw_dir, k_hex_files[fi]);
        FILE *f = fopen(p, "rb");
        if (!f) continue;
        char raw[256] = {0};
        size_t n = fread(raw, 1, sizeof(raw) - 1, f);
        fclose(f);
        const char *s = raw;
        while (n > 0 && (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n')) { s++; n--; }
        if (n >= 96) {
            uint8_t tmp[48];
            bool ok = true;
            for (int k = 0; k < 48; k++) {
                unsigned b = 0;
                if (sscanf(s + k * 2, "%2x", &b) != 1) { ok = false; break; }
                tmp[k] = (uint8_t)b;
            }
            if (ok) { memcpy(vphone_hv_g_bmh, tmp, 48); return; }
        }
    }
    snprintf(p, sizeof(p), "%s/boot-manifest-hash.bin", fw_dir);
    FILE *f = fopen(p, "rb");
    if (f) {
        uint8_t tmp[48];
        if (fread(tmp, 1, 48, f) == 48) memcpy(vphone_hv_g_bmh, tmp, 48);
        fclose(f);
    }
}

static void session_free_owned_strings(vphone_hv_session_t *s) {
    free(s->fw_dir_owned);      s->fw_dir_owned = NULL;
    free(s->disk_path_owned);   s->disk_path_owned = NULL;
    free(s->rom_path_owned);    s->rom_path_owned = NULL;
    free(s->nvram_path_owned);  s->nvram_path_owned = NULL;
    free(s->sep_rom_owned);     s->sep_rom_owned = NULL;
    free(s->sep_storage_owned); s->sep_storage_owned = NULL;
    free(s->vsock_sock_owned);  s->vsock_sock_owned = NULL;
    free(s->camera_sock_owned); s->camera_sock_owned = NULL;
    free(s->usb_sock_owned);    s->usb_sock_owned = NULL;
    free(s->usbmuxd_sock_owned); s->usbmuxd_sock_owned = NULL;
    free(s->cmdline_owned);     s->cmdline_owned = NULL;
    free(s->virtio_fs_tag_owned);  s->virtio_fs_tag_owned = NULL;
    free(s->virtio_fs_path_owned); s->virtio_fs_path_owned = NULL;
    free(s->snapshot_load_dir_owned); s->snapshot_load_dir_owned = NULL;
    free(s->shader_cache_path_owned); s->shader_cache_path_owned = NULL;
    for (size_t i = 0; i < sizeof(s->disk_io_owned) / sizeof(s->disk_io_owned[0]); i++) {
        free(s->disk_io_owned[i]); s->disk_io_owned[i] = NULL;
    }
}

static bool session_dup_str(const char *src, char **owned_out, const char **global_out,
                            char *err_buf, size_t err_cap) {
    char *dup = strdup(src);
    if (!dup) {
        vphone_hv_set_err(err_buf, err_cap, "out of memory");
        return false;
    }
    *owned_out = dup;
    if (global_out) *global_out = dup;
    return true;
}

vphone_hv_session_t *vphone_hv_session_create(const vphone_hv_config_t *cfg, char *err_buf, size_t err_cap) {
    if (!cfg) {
        vphone_hv_set_err(err_buf, err_cap, "vphone_hv_config_t is required");
        return NULL;
    }
    if (cfg->dfu_mode) {
        if (!cfg->rom_path || !cfg->rom_path[0]) {
            vphone_hv_set_err(err_buf, err_cap, "vphone_hv_config_t.rom_path is required when dfu_mode is true");
            return NULL;
        }
    } else if (!cfg->fw_dir || !cfg->fw_dir[0]) {
        vphone_hv_set_err(err_buf, err_cap, "vphone_hv_config_t.fw_dir is required");
        return NULL;
    }
    pthread_mutex_lock(&g_session_lock);
    if (g_active_session != NULL) {
        pthread_mutex_unlock(&g_session_lock);
        vphone_hv_set_err(err_buf, err_cap, "a Hypervisor VM session is already active in this process");
        return NULL;
    }
    vphone_hv_session_t *s = calloc(1, sizeof(*s));
    if (!s) {
        pthread_mutex_unlock(&g_session_lock);
        vphone_hv_set_err(err_buf, err_cap, "out of memory");
        return NULL;
    }
    g_active_session = s;
    pthread_mutex_unlock(&g_session_lock);

    vphone_hv_reset_globals();
    s->on_exit = cfg->on_exit;
    s->on_exit_ctx = cfg->on_exit_ctx;

    vphone_hv_g_dfu_mode = cfg->dfu_mode;
    if (cfg->fw_dir && cfg->fw_dir[0]) {
        if (!session_dup_str(cfg->fw_dir, &s->fw_dir_owned, &vphone_hv_g_fw_dir, err_buf, err_cap)) goto fail;
    } else {
        vphone_hv_g_fw_dir = NULL;
    }
    if (cfg->rom_path && cfg->rom_path[0]) {
        if (!session_dup_str(cfg->rom_path, &s->rom_path_owned, &vphone_hv_g_rom_path, err_buf, err_cap)) goto fail;
    }
    if (cfg->nvram_path && cfg->nvram_path[0]) {
        if (!session_dup_str(cfg->nvram_path, &s->nvram_path_owned, &vphone_hv_g_nvram_path, err_buf, err_cap)) goto fail;
    }
    if (cfg->disk_path && cfg->disk_path[0]) {
        if (!session_dup_str(cfg->disk_path, &s->disk_path_owned, &vphone_hv_g_disk_path, err_buf, err_cap)) goto fail;
        vphone_hv_g_disk_explicit = true;
        vphone_hv_g_boot_disk = (!cfg->boot_args || !strstr(cfg->boot_args, "rd=md0"));
    } else {
        vphone_hv_g_disk_path = NULL;
        vphone_hv_g_disk_explicit = false;
        vphone_hv_g_boot_disk = false;
    }
    vphone_hv_g_disk_io = cfg->disk_io;
    const char **disk_io_strs[] = {
        &vphone_hv_g_disk_io.cache_path, &vphone_hv_g_disk_io.volume_epoch,
        &vphone_hv_g_disk_io.boot_set_path, &vphone_hv_g_disk_io.trace_path,
    };
    for (size_t i = 0; i < sizeof(disk_io_strs) / sizeof(disk_io_strs[0]); i++) {
        if (*disk_io_strs[i] && !session_dup_str(*disk_io_strs[i], &s->disk_io_owned[i], disk_io_strs[i], err_buf, err_cap)) goto fail;
    }
    if (cfg->sep_rom_path && cfg->sep_rom_path[0]) {
        if (!session_dup_str(cfg->sep_rom_path, &s->sep_rom_owned, &vphone_hv_g_opensep_path, err_buf, err_cap)) goto fail;
    }
    if (cfg->sep_storage_path && cfg->sep_storage_path[0]) {
        if (!session_dup_str(cfg->sep_storage_path, &s->sep_storage_owned, &vphone_hv_g_sep_storage_path, err_buf, err_cap)) goto fail;
    }
    if (cfg->vsock_control_sock && cfg->vsock_control_sock[0]) {
        if (!session_dup_str(cfg->vsock_control_sock, &s->vsock_sock_owned, &vphone_hv_g_vsock_sock, err_buf, err_cap)) goto fail;
    } else {
        vphone_hv_g_vsock_sock = NULL;
    }
    if (cfg->vsock_camera_sock && cfg->vsock_camera_sock[0]) {
        if (!session_dup_str(cfg->vsock_camera_sock, &s->camera_sock_owned, &vphone_hv_g_camera_sock, err_buf, err_cap)) goto fail;
    }
    if (cfg->usb_sock && cfg->usb_sock[0]) {
        if (!session_dup_str(cfg->usb_sock, &s->usb_sock_owned, &vphone_hv_g_usb_sock, err_buf, err_cap)) goto fail;
    }
    if (cfg->usbmuxd_sock && cfg->usbmuxd_sock[0]) {
        if (!session_dup_str(cfg->usbmuxd_sock, &s->usbmuxd_sock_owned, &vphone_hv_g_usbmuxd_sock, err_buf, err_cap)) goto fail;
    }
    if (cfg->virtio_fs_path && cfg->virtio_fs_path[0]) {
        const char *tag_src = (cfg->virtio_fs_tag && cfg->virtio_fs_tag[0]) ? cfg->virtio_fs_tag : "shared";
        if (!session_dup_str(cfg->virtio_fs_path, &s->virtio_fs_path_owned, &vphone_hv_g_virtio_fs_path, err_buf, err_cap) ||
            !session_dup_str(tag_src, &s->virtio_fs_tag_owned, &vphone_hv_g_virtio_fs_tag, err_buf, err_cap)) {
            goto fail;
        }
    } else {
        const char *env_fs = getenv("VPHONE_VIRTIO_FS");
        if (env_fs && env_fs[0]) {
            const char *colon = strchr(env_fs, ':');
            if (colon && colon > env_fs && colon[1]) {
                s->virtio_fs_tag_owned = strndup(env_fs, (size_t)(colon - env_fs));
                s->virtio_fs_path_owned = strdup(colon + 1);
                if (!s->virtio_fs_tag_owned || !s->virtio_fs_path_owned) {
                    vphone_hv_set_err(err_buf, err_cap, "out of memory");
                    goto fail;
                }
                vphone_hv_g_virtio_fs_tag = s->virtio_fs_tag_owned;
                vphone_hv_g_virtio_fs_path = s->virtio_fs_path_owned;
            }
        }
    }
    if (cfg->mac_address && cfg->mac_address[0]) {
        if (!vphone_hv_parse_mac(cfg->mac_address, vphone_hv_g_mac)) {
            vphone_hv_set_err(err_buf, err_cap, "invalid mac_address format");
            goto fail;
        }
    }
    if (cfg->boot_args && cfg->boot_args[0]) {
        char buf[1024];
        const char *base = vphone_hv_g_boot_disk
            ? "rd=disk0s1 serial=3 debug=0x14e -v keepsyms=1"
            : "rd=md0 serial=3 debug=0x14e -v keepsyms=1";
        if (strstr(cfg->boot_args, "rd=")) {
            snprintf(buf, sizeof(buf), "%s", cfg->boot_args);
        } else {
            snprintf(buf, sizeof(buf), "%s %s", base, cfg->boot_args);
        }
        if (!session_dup_str(buf, &s->cmdline_owned, &vphone_hv_g_cmdline, err_buf, err_cap)) goto fail;
    }
    if (cfg->ecid) vphone_hv_g_ecid = cfg->ecid;
    uint32_t cpus = cfg->cpu_count ? cfg->cpu_count : 2U;
    if (cpus > VPHONE_MAX_AP_CPUS) cpus = VPHONE_MAX_AP_CPUS;
    vphone_hv_g_smp_cpus = cpus;
    uint64_t mem = cfg->memory_bytes;
    if (mem < (512ULL << 20)) mem = 2048ULL << 20;
    vphone_hv_g_dram_size = VPHONE_ALIGN16K(mem);
    vphone_hv_g_min_dram_size = (cfg->min_memory_bytes <= vphone_hv_g_dram_size) ? cfg->min_memory_bytes : vphone_hv_g_dram_size;
    vphone_hv_g_width = cfg->screen_width ? cfg->screen_width : 1488U;
    vphone_hv_g_height = cfg->screen_height ? cfg->screen_height : 2266U;
    vphone_hv_g_ppi = cfg->screen_ppi ? cfg->screen_ppi : 326U;
    vphone_hv_g_scale = (cfg->screen_scale >= 1U && cfg->screen_scale <= 4U) ? cfg->screen_scale : 2U;
    vphone_hv_g_refresh_hz = (cfg->screen_refresh_hz >= 1U && cfg->screen_refresh_hz <= 240U) ? cfg->screen_refresh_hz : 60U;
    if (cfg->snapshot_load_dir && cfg->snapshot_load_dir[0]) {
        if (!session_dup_str(cfg->snapshot_load_dir, &s->snapshot_load_dir_owned, &vphone_hv_g_snapshot_load_dir, err_buf, err_cap)) goto fail;
    }
    if (cfg->shader_cache_path && cfg->shader_cache_path[0]) {
        if (!session_dup_str(cfg->shader_cache_path, &s->shader_cache_path_owned, &vphone_hv_g_shader_cache_path, err_buf, err_cap)) goto fail;
    }
    vphone_hv_g_net_fd = cfg->net_fd;
    vphone_hv_g_close_net_fd = false; /* Caller retains ownership of cfg->net_fd */
    vphone_hv_g_host_link = (vphone_host_link_config_t){
        .port = cfg->host_link_port,
        .mac_address = cfg->host_link_mac_address,
        .server_address = cfg->host_link_server_address,
        .prefix_length = cfg->host_link_prefix_length,
    };
    vphone_hv_g_gdb_port = cfg->gdb_port;
    vphone_hv_g_headless = cfg->headless;
    vphone_hv_g_enable_stdin_rx = cfg->enable_stdin_rx;
    vphone_hv_g_disable_balloon = cfg->disable_balloon;
    vphone_hv_g_disable_keyboard = cfg->disable_keyboard;
    vphone_hv_g_ac_power_only = cfg->ac_power_only;
    vphone_hv_g_phys_rw = cfg->enable_phys_rw && !cfg->dfu_mode;
    if (vphone_hv_g_phys_rw) {
        fprintf(stderr, "[VMM] phyrw: enabled for this launch (guest may read and write all physical memory via HVC #0)\n");
    }
    vphone_hv_g_external_ram = (uint8_t *)cfg->external_ram_ptr;
    vphone_hv_g_external_ram_size = cfg->external_ram_size;
    if (cfg->external_ram_entry != MACH_PORT_NULL) {
        kern_return_t kr = mach_port_mod_refs(mach_task_self(), cfg->external_ram_entry,
                                              MACH_PORT_RIGHT_SEND, 1);
        if (kr != KERN_SUCCESS) {
            vphone_hv_set_err(err_buf, err_cap, "failed to retain external_ram_entry send right");
            goto fail;
        }
        vphone_hv_g_external_ram_entry = cfg->external_ram_entry;
    }
    vphone_hv_g_external_ram_prepopulated = cfg->external_ram_prepopulated;
    vphone_hv_g_external_disk_snapshot = cfg->external_disk_snapshot;
    vphone_hv_g_wd_sec = 0;
    if (vphone_hv_g_fw_dir && vphone_hv_g_fw_dir[0]) session_load_optional_bmh(vphone_hv_g_fw_dir);

    if (vphone_hv_init_engine(&s->vctx, &s->sptm_entry_pa, &s->ba_pa, err_buf, err_cap) != 0) {
        goto fail;
    }
    return s;

fail:
    vphone_hv_reset_globals();
    session_free_owned_strings(s);
    pthread_mutex_lock(&g_session_lock);
    if (g_active_session == s) g_active_session = NULL;
    pthread_mutex_unlock(&g_session_lock);
    free(s);
    return NULL;
}

int vphone_hv_session_start(vphone_hv_session_t *s) {
    if (!s || s->cpu0_started) return -1;
    atomic_store_explicit(&s->running, 1, memory_order_release);
    vphone_hv_set_process_activity(true);
    if (pthread_create(&s->cpu0_th, NULL, session_cpu0_worker, s) != 0) {
        vphone_hv_set_process_activity(false);
        atomic_store_explicit(&s->running, 0, memory_order_release);
        return -1;
    }
    s->cpu0_started = true;
    return 0;
}

void vphone_hv_session_stop(vphone_hv_session_t *s) {
    if (!s) return;
    atomic_store_explicit(&vphone_hv_g_clean_exit, 1, memory_order_release);
    atomic_store_explicit(&vphone_hv_g_wd_fired, 1, memory_order_release);
    vphone_hv_vcpu_clear_pause_and_wake();
    if (vphone_hv_g_sep) vphone_sep_stop(vphone_hv_g_sep);
    if (s->cpu0_started && !s->cpu0_joined) {
        pthread_join(s->cpu0_th, NULL);
        s->cpu0_joined = true;
    }
    atomic_store_explicit(&s->running, 0, memory_order_release);
    vphone_hv_set_process_activity(false);
}

void vphone_hv_session_destroy(vphone_hv_session_t *s) {
    if (!s) return;
    vphone_hv_session_stop(s);
    vphone_hv_teardown_engine(false);
    session_free_owned_strings(s);
    pthread_mutex_lock(&g_session_lock);
    if (g_active_session == s) g_active_session = NULL;
    pthread_mutex_unlock(&g_session_lock);
    free(s);
}

void vphone_hv_session_destroy_for_exit(vphone_hv_session_t *s) {
    if (!s) return;
    vphone_hv_session_stop(s);
    vphone_hv_teardown_engine_ex(false, true);
    pthread_mutex_lock(&g_session_lock);
    if (g_active_session == s) g_active_session = NULL;
    pthread_mutex_unlock(&g_session_lock);
}

bool vphone_hv_session_is_running(vphone_hv_session_t *s) {
    return s && atomic_load_explicit(&s->running, memory_order_acquire) != 0;
}

int vphone_hv_session_pause(vphone_hv_session_t *s) {
    if (!s) return -1;
    vphone_usb_set_guest_paused(vphone_hv_g_usb, true);
    vphone_hv_vcpu_pause_user();
    if (vphone_hv_g_sep) (void)vphone_sep_pause(vphone_hv_g_sep);
    vphone_hv_set_process_activity(false);
    return 0;
}

int vphone_hv_session_resume(vphone_hv_session_t *s) {
    if (!s) return -1;
    if (atomic_load_explicit(&s->running, memory_order_acquire) != 0) {
        vphone_hv_set_process_activity(true);
    }
    if (vphone_hv_g_sep) (void)vphone_sep_resume(vphone_hv_g_sep);
    vphone_hv_vcpu_resume_user();
    vphone_usb_set_guest_paused(vphone_hv_g_usb, false);
    return 0;
}

bool vphone_hv_session_is_paused(vphone_hv_session_t *s) {
    if (!s) return false;
    return vphone_hv_vcpu_is_user_paused();
}

bool vphone_hv_session_usb_ip_start(vphone_hv_session_t *s, char *err_buf, size_t err_cap) {
    return vphone_usb_export_start(s ? vphone_hv_g_usb : NULL, err_buf, err_cap);
}

void vphone_hv_session_usb_ip_stop(vphone_hv_session_t *s) {
    if (s) vphone_usb_export_stop(vphone_hv_g_usb);
}

void vphone_hv_session_usb_ip_status(vphone_hv_session_t *s, bool *out_ready, bool *out_listening,
                                     bool *out_attached, uint16_t *out_port) {
    vphone_usb_export_status_t status;
    vphone_usb_export_status(s ? vphone_hv_g_usb : NULL, &status);
    *out_ready = status.ready;
    *out_listening = status.listening;
    *out_attached = status.attached;
    *out_port = status.port;
}

int vphone_hv_session_set_net_link(vphone_hv_session_t *s, bool up) {
    return (s && vphone_hv_g_pci) ? vphone_pci_net_set_link(vphone_hv_g_pci, up) : -1;
}

bool vphone_hv_session_get_net_link(vphone_hv_session_t *s) {
    return (s && vphone_hv_g_pci) ? vphone_pci_net_get_link(vphone_hv_g_pci) : false;
}

int vphone_hv_session_set_net_fd(vphone_hv_session_t *s, int fd) {
    if (!s || !vphone_hv_g_pci) return -1;
    /* With a host link the NIC talks to its switch, as at launch (vphone_hv_init_engine); with no
     * network the switch lets go of both ends and the adapter stays plugged in. */
    int link_fd = fd >= 0 ? vphone_host_link_attach(fd, vphone_hv_g_mac, &vphone_hv_g_host_link) : -1;
    if (link_fd < 0) vphone_host_link_detach();
    int rc = vphone_pci_net_set_fd(vphone_hv_g_pci, link_fd >= 0 ? link_fd : fd);
    if (link_fd >= 0) close(link_fd); /* the NIC has its own copy */
    return rc;
}

void vphone_hv_session_set_host_link(vphone_hv_session_t *s, uint16_t port, uint32_t mac_address,
                                     uint32_t server_address, uint8_t prefix_length) {
    if (!s) return;
    vphone_hv_g_host_link = (vphone_host_link_config_t){
        .port = port,
        .mac_address = mac_address,
        .server_address = server_address,
        .prefix_length = prefix_length,
    };
}

uint16_t vphone_hv_session_host_link_port(vphone_hv_session_t *s) {
    return s ? vphone_host_link_port() : 0;
}

void vphone_hv_session_set_battery(vphone_hv_session_t *s, double charge,
                                   bool external_power, bool is_charging) {
    if (s && vphone_hv_g_power) {
        vphone_pci_power_set(vphone_hv_g_power, charge, external_power, is_charging);
    }
}

void vphone_hv_session_balloon_query(vphone_hv_session_t *s, uint64_t *out_current_mb,
                                     uint64_t *out_target_mb, uint64_t *out_min_mb,
                                     uint64_t *out_inflated_pages, uint64_t *out_reclaimed_16k,
                                     bool *out_auto) {
    if (s && vphone_hv_g_pci) {
        vphone_pci_balloon_query(vphone_hv_g_pci, out_current_mb, out_target_mb, out_min_mb,
                                 out_inflated_pages, out_reclaimed_16k, out_auto);
    } else {
        if (out_current_mb)     *out_current_mb     = 0ULL;
        if (out_target_mb)      *out_target_mb      = 0ULL;
        if (out_min_mb)         *out_min_mb         = 0ULL;
        if (out_inflated_pages) *out_inflated_pages = 0ULL;
        if (out_reclaimed_16k)  *out_reclaimed_16k  = 0ULL;
        if (out_auto)           *out_auto           = false;
    }
}

int vphone_hv_session_balloon_configure(vphone_hv_session_t *s, int64_t target_mb,
                                        int64_t min_mb, int auto_mode) {
    return (s && vphone_hv_g_pci) ? vphone_pci_balloon_configure(vphone_hv_g_pci, target_mb, min_mb, auto_mode) : -1;
}

int vphone_hv_session_get_gdb_port(vphone_hv_session_t *s) {
    return (s && vphone_hv_g_gdb) ? vphone_gdb_get_port(vphone_hv_g_gdb) : -1;
}

vphone_hv_debug_stub_t *vphone_hv_session_open_debug_stub(vphone_hv_session_t *s, int *out_port) {
    if (!s || !out_port || !vphone_hv_session_is_paused(s)) return NULL;
    vphone_gdb_t *stub = vphone_gdb_create(0, vphone_hv_vcpu_get_gdb_ops(), NULL);
    if (stub) *out_port = vphone_gdb_get_port(stub);
    return stub;
}

void vphone_hv_debug_stub_close(vphone_hv_debug_stub_t *stub) {
    vphone_gdb_destroy(stub);
}

bool vphone_hv_session_get_ram_view(vphone_hv_session_t *s, uint64_t *out_dram_base,
                                    const void **out_ram_ptr, uint64_t *out_ram_size) {
    if (!s || !vphone_hv_g_ram || vphone_hv_g_dram_size == 0ULL) return false;
    if (out_dram_base) *out_dram_base = vphone_hv_g_dram_base;
    if (out_ram_ptr)   *out_ram_ptr   = vphone_hv_g_ram;
    if (out_ram_size)  *out_ram_size  = vphone_hv_g_dram_size;
    return true;
}

static pthread_rwlock_t g_pg_lock = PTHREAD_RWLOCK_INITIALIZER;

void vphone_hv_pg_rdlock(void) { pthread_rwlock_rdlock(&g_pg_lock); }
void vphone_hv_pg_wrlock(void) { pthread_rwlock_wrlock(&g_pg_lock); }
void vphone_hv_pg_unlock(void) { pthread_rwlock_unlock(&g_pg_lock); }

void *vphone_hv_copy_current_iosurface_host_device(void) {
    pthread_rwlock_rdlock(&g_pg_lock);
    void *dev = vphone_hv_g_pg ? vphone_pg_get_iosurface_host_device(vphone_hv_g_pg) : NULL;
    if (dev) CFRetain((CFTypeRef)dev);
    pthread_rwlock_unlock(&g_pg_lock);
    return dev;
}

void vphone_hv_session_set_metal_layer(vphone_hv_session_t *s, void *ca_metal_layer_or_null) {
    pthread_rwlock_rdlock(&g_pg_lock);
    if (s && vphone_hv_g_pg) vphone_pg_set_metal_layer(vphone_hv_g_pg, ca_metal_layer_or_null);
    pthread_rwlock_unlock(&g_pg_lock);
}

void vphone_hv_session_set_ui_visible(vphone_hv_session_t *s, bool visible) {
    pthread_rwlock_rdlock(&g_pg_lock);
    if (s && vphone_hv_g_pg) vphone_pg_set_ui_visible(vphone_hv_g_pg, visible);
    pthread_rwlock_unlock(&g_pg_lock);
}

void vphone_hv_session_present_existing_frame(vphone_hv_session_t *s) {
    pthread_rwlock_rdlock(&g_pg_lock);
    if (s && vphone_hv_g_pg) vphone_pg_present_existing_frame(vphone_hv_g_pg);
    pthread_rwlock_unlock(&g_pg_lock);
}

CGImageRef vphone_hv_session_copy_cgimage(vphone_hv_session_t *s) {
    pthread_rwlock_rdlock(&g_pg_lock);
    vphone_pg_bridge_t *pg = (s && vphone_hv_g_pg) ? vphone_pg_retain(vphone_hv_g_pg) : NULL;
    pthread_rwlock_unlock(&g_pg_lock);
    if (!pg) return NULL;
    CGImageRef img = vphone_pg_copy_cgimage(pg);
    vphone_pg_release(pg);
    return img;
}

void vphone_hv_session_set_frame_callback(vphone_hv_session_t *s, vphone_hv_frame_cb cb, void *ctx) {
    pthread_rwlock_rdlock(&g_pg_lock);
    vphone_pg_bridge_t *pg = (s && vphone_hv_g_pg) ? vphone_pg_retain(vphone_hv_g_pg) : NULL;
    pthread_rwlock_unlock(&g_pg_lock);
    if (!pg) return;
    vphone_pg_set_frame_callback(pg, cb, ctx);
    vphone_pg_release(pg);
}

bool vphone_hv_session_render_iosurface(vphone_hv_session_t *s, IOSurfaceRef dst) {
    return vphone_hv_session_render_slot(s, dst, NULL);
}

bool vphone_hv_session_render_slot(vphone_hv_session_t *s, IOSurfaceRef dst, CFTypeRef *slot) {
    pthread_rwlock_rdlock(&g_pg_lock);
    vphone_pg_bridge_t *pg = (s && vphone_hv_g_pg) ? vphone_pg_retain(vphone_hv_g_pg) : NULL;
    pthread_rwlock_unlock(&g_pg_lock);
    if (!pg) return false;
    bool ok = vphone_pg_render_slot(pg, dst, slot);
    vphone_pg_release(pg);
    if (ok) vphone_hv_qos_note_preview();
    return ok;
}

IOSurfaceRef vphone_hv_session_copy_iosurface(vphone_hv_session_t *s) {
    pthread_rwlock_rdlock(&g_pg_lock);
    vphone_pg_bridge_t *pg = (s && vphone_hv_g_pg) ? vphone_pg_retain(vphone_hv_g_pg) : NULL;
    pthread_rwlock_unlock(&g_pg_lock);
    if (!pg) return NULL;
    IOSurfaceRef surf = vphone_pg_copy_iosurface(pg);
    vphone_pg_release(pg);
    if (surf) vphone_hv_qos_note_preview();
    return surf;
}

void vphone_hv_session_get_display_size(vphone_hv_session_t *s, uint32_t *out_w, uint32_t *out_h) {
    pthread_rwlock_rdlock(&g_pg_lock);
    if (s && vphone_hv_g_pg) {
        vphone_pg_get_display_size(vphone_hv_g_pg, out_w, out_h);
    } else {
        if (out_w) *out_w = vphone_hv_g_width;
        if (out_h) *out_h = vphone_hv_g_height;
    }
    pthread_rwlock_unlock(&g_pg_lock);
}

uint64_t vphone_hv_session_get_frame_count(vphone_hv_session_t *s) {
    pthread_rwlock_rdlock(&g_pg_lock);
    uint64_t fc = (s && vphone_hv_g_pg) ? vphone_pg_frame_count(vphone_hv_g_pg) : 0ULL;
    pthread_rwlock_unlock(&g_pg_lock);
    return fc;
}

void vphone_hv_session_send_touch(vphone_hv_session_t *s, uint16_t abs_x, uint16_t abs_y, bool down) {
    if (atomic_load_explicit(&vphone_hv_g_snap_input_blocked, memory_order_acquire)) return;
    if (s && vphone_hv_g_pci) vphone_pci_input_touch(vphone_hv_g_pci, abs_x, abs_y, down);
}

void vphone_hv_session_send_key(vphone_hv_session_t *s, uint16_t evdev_code, bool down) {
    if (atomic_load_explicit(&vphone_hv_g_snap_input_blocked, memory_order_acquire)) return;
    if (s && vphone_hv_g_pci) vphone_pci_input_key(vphone_hv_g_pci, evdev_code, down);
}

void vphone_hv_session_send_button(vphone_hv_session_t *s, uint32_t pin, bool down) {
    if (atomic_load_explicit(&vphone_hv_g_snap_input_blocked, memory_order_acquire)) return;
    if (s && vphone_hv_g_pl061 && pin <= 7U) vphone_pl061_set_pin(vphone_hv_g_pl061, (uint8_t)pin, down);
}

int vphone_hv_session_snapshot_save_with_ram_cb(vphone_hv_session_t *s, const char *snap_dir, bool overwrite, bool keep_paused_for_exit, vphone_hv_snap_ram_cb ram_cb, void *ram_cb_ctx, char *err_buf, size_t err_cap) {
    if (!s || !snap_dir || !ram_cb) {
        vphone_hv_set_err(err_buf, err_cap, "invalid arguments: session, snap_dir, and ram_cb are required");
        return -1;
    }
    return vphone_hv_snapshot_save_impl_with_ram_cb(snap_dir, overwrite, keep_paused_for_exit, true, ram_cb, ram_cb_ctx, err_buf, err_cap);
}

int vphone_hv_session_snapshot_save_ex(vphone_hv_session_t *s, const char *snap_dir, bool overwrite, bool keep_paused_for_exit, bool skip_ram_dump, char *err_buf, size_t err_cap) {
    if (!s || !snap_dir) return -1;
    return vphone_hv_snapshot_save_impl_ex(snap_dir, overwrite, keep_paused_for_exit, skip_ram_dump, err_buf, err_cap);
}

int vphone_hv_session_snapshot_save(vphone_hv_session_t *s, const char *snap_dir, bool overwrite, bool keep_paused_for_exit, char *err_buf, size_t err_cap) {
    return vphone_hv_session_snapshot_save_ex(s, snap_dir, overwrite, keep_paused_for_exit, false, err_buf, err_cap);
}
