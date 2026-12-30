#define _DARWIN_C_SOURCE
#include "vphone_hv_main_internal.h"

#include "vphone_hv_blkio.h"
#include "vphone_hv_embed.h"
#include "vphone_hv_snap.h"

#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static void on_sig(int sig) { (void)sig; atomic_store_explicit(&vphone_hv_g_wd_fired, 1, memory_order_release); }

static void *watchdog(void *arg) {
    (void)arg;
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_AUX_EFFICIENCY);
    struct timespec end_ts = {0};
    bool wd_expired = false;
    if (vphone_hv_g_wd_sec > 0) { clock_gettime(CLOCK_MONOTONIC, &end_ts); end_ts.tv_sec += vphone_hv_g_wd_sec; }
    while (!atomic_load(&vphone_hv_g_clean_exit) && !atomic_load(&vphone_hv_g_wd_fired)) {
        if (vphone_hv_g_wd_sec > 0) {
            struct timespec now; clock_gettime(CLOCK_MONOTONIC, &now);
            if (now.tv_sec > end_ts.tv_sec || (now.tv_sec == end_ts.tv_sec && now.tv_nsec >= end_ts.tv_nsec)) {
                wd_expired = true;
                break;
            }
        }
        usleep(50000);
    }
    int max_ticks = wd_expired ? 40 : 100;
    for (int i = 0; i < max_ticks && !atomic_load(&vphone_hv_g_clean_exit); i++) {
        atomic_store(&vphone_hv_g_wd_fired, 1); if (vphone_hv_g_smp) vphone_smp_kick_all(vphone_hv_g_smp);
        hv_vcpu_t list[VPHONE_MAX_AP_CPUS]; uint32_t n = 0;
        for (uint32_t c = 0; c < VPHONE_MAX_AP_CPUS; c++) if (atomic_load(&vphone_hv_g_ap_active[c])) list[n++] = vphone_hv_g_ap_vcpus[c];
        if (n) hv_vcpus_exit(list, n);
        usleep(50000);
    }
    if (!atomic_load(&vphone_hv_g_clean_exit)) _exit(0);
    return NULL;
}

static void ui_touch_cb(uint16_t abs_x, uint16_t abs_y, bool down, void *ctx) {
    (void)ctx; if (vphone_hv_g_pci) vphone_pci_input_touch(vphone_hv_g_pci, abs_x, abs_y, down);
}

static void ui_key_cb(uint16_t keycode, bool down, void *ctx) {
    (void)ctx; if (vphone_hv_g_pci) vphone_pci_input_key(vphone_hv_g_pci, keycode, down);
}

static void ui_btn_cb(uint8_t pin, bool down, void *ctx) {
    (void)ctx; if (vphone_hv_g_pl061) vphone_pl061_set_pin(vphone_hv_g_pl061, pin, down);
}

static void ui_close_cb(void *ctx) {
    (void)ctx;
    atomic_store_explicit(&vphone_hv_g_wd_fired, 1, memory_order_release);
    vphone_hv_vcpu_wake_waiters();
}

typedef struct {
    vphone_hv_vmm_ctx_t *vctx;
    uint64_t entry_pa;
    uint64_t ba_pa;
    bool stop_ui;
    int rc;
} cpu0_worker_arg_t;

static void *cpu0_worker(void *arg) {
    cpu0_worker_arg_t *c0 = (cpu0_worker_arg_t *)arg;
    hv_vcpu_t cpu0 = 0; hv_vcpu_exit_t *cpu0_ex = NULL;
    if (hv_vcpu_create(&cpu0, &cpu0_ex, NULL) != HV_SUCCESS) {
        vphone_hv_snap_restore_abort();
        c0->rc = 1;
        if (c0->stop_ui) vphone_ui_stop();
        return NULL;
    }
    (void)hv_vcpu_set_vtimer_offset(cpu0, vphone_hv_g_boot_cntvct);
    hv_vcpu_set_sys_reg(cpu0, HV_SYS_REG_MPIDR_EL1, 0x80000000ULL);
    hv_ipa_t rbase = 0; hv_gic_get_redistributor_base(cpu0, &rbase);
    if (vphone_smp_register_cpu0(vphone_hv_g_smp, cpu0, rbase) != 0) {
        hv_vcpu_destroy(cpu0);
        vphone_hv_snap_restore_abort();
        c0->rc = 1;
        if (c0->stop_ui) vphone_ui_stop();
        return NULL;
    }
    hv_vcpu_set_reg(cpu0, HV_REG_PC, c0->entry_pa);
    hv_vcpu_set_reg(cpu0, HV_REG_CPSR, 0x3c5);
    hv_vcpu_set_reg(cpu0, HV_REG_X0, c0->ba_pa);
    vphone_hv_ap_vcpu_run(0, cpu0, cpu0_ex, c0->entry_pa, c0->ba_pa, (void *)c0->vctx);
    vphone_smp_unregister_cpu0(vphone_hv_g_smp);
    hv_vcpu_destroy(cpu0);
    c0->rc = vphone_hv_snapshot_gic_failed() ? 1 : 0;
    if (c0->stop_ui) vphone_ui_stop();
    return NULL;
}

/* ==================== Standalone CLI Entry (vphone_hv_cli_main) ==================== */

static void print_usage(const char *prog) {
    printf("Usage: %s [options]\n"
           "  --fw-dir <dir>              Firmware directory (default: fw)\n"
           "  --dfu                       Boot OpenAVB ROM in DFU mode with dynamic iBEC -> SPTM handoff\n"
           "  --rom <path>                OpenAVB boot ROM image path (required with --dfu)\n"
           "  --nvram <path>              Optional NVRAM storage path (SimpleVirtioBlock 0x30010000)\n"
           "  --smp <1..%u>                Number of AP vCPUs (default: 2)\n"
           "  --dram-mb <MB>              Guest DRAM in MiB, >=512 (default: 2048)\n"
           "  --min-dram-mb <MB>          VirtIO balloon elastic floor in MiB (default: 0=off)\n"
           "  --boot-disk                 Boot directly from VirtIO-blk (rd=disk0s1)\n"
           "  --disk <path|url>           VirtIO-blk image or remote disk, see below (default: virtio_apfs_root.img)\n"
           "  --cmdline <str>             Override Darwin boot-args\n"
           "  --boot-manifest-hash <hex>  96-hex-char /chosen/boot-manifest-hash\n"
           "  --sepos-preboot             Boot real Apple SEPOS in TZ0 (relocates AP GIC)\n"
           "  --no-sep | --sep-early | --sep-lazy   OpenSEP startup mode (default: lazy)\n"
           "  --no-pci | --no-pg          Disable VirtIO-PCI or ParavirtualizedGraphics\n"
           "  --no-balloon                Disable VirtIO memory balloon device\n"
           "  --ac-only                   Present power source as AC-only (no internal battery)\n"
           "  --headless                  Run without an interactive GUI window\n"
           "  --stdin-rx                  Enable PL011 UART stdin reader\n"
           "  --gdb-port <port>           Enable loopback GDB RSP stub (0=ephemeral, >0=fixed)\n"
           "  --width <W> --height <H>    PGDisplay dimensions (default: 1488x2266)\n"
           "  --png <path>                Export rendered PGDisplay frame to PNG on exit\n"
           "  --shader-cache <dir>        Host cache directory for ParavirtualizedGraphics\n"
           "  --bench-json <path>         Write structured VMM telemetry JSON on exit\n"
           "  --no-aot-cache              Disable persistent AOT firmware translation cache\n"
           "  --vsock-sock <path>         Host Unix socket bridged to guest CID 3:1339 (default: /tmp/vphone_vsock.sock)\n"
           "  --camera-sock <path>        Optional host Unix socket bridged to guest CID 3:1338\n"
           "  --usb-sock <path>           Optional AF_UNIX socket for VirtualUSB DFU/Recovery RPC\n"
           "  --usbmuxd-sock <path>       Optional AF_UNIX socket for user-space usbmuxd\n"
           "  --virtio-fs <tag>:<dir>     Export read-only host directory via VirtIO-fs + DAX\n"
           "  --mac <xx:xx:xx:xx:xx:xx>   VirtIO-net MAC address (default: 52:54:00:12:34:56)\n"
           "  --net-fd <fd>               Inherited SOCK_DGRAM fd for VirtIO-net userspace bridge\n"
           "  --ecid <uint64>             Override /chosen/unique-chip-id\n"
           "  --sep-storage <path>        Override SEPStorage path (default: <fw-dir>/sep_storage.bin)\n"
           "  --opensep, --sep-rom <path> Override OpenSEP.bin path (default: <fw-dir>/OpenSEP.bin)\n"
           "  --config <path>             Machine config.plist path tag (for vphone-cli process tracking)\n"
           "  --enable-feature <names>    Enable opt-in feature(s) for this boot (comma-separated; available: phyrw)\n"
           "  --wd <sec>                  Bounded watchdog seconds, 0 disables (default: 14)\n"
           "  -v, --verbose               Verbose VMM exit diagnostics\n"
           "  -h, --help                  Show this help\n%s", prog, VPHONE_MAX_AP_CPUS, vphone_blkio_options_help());
}

int vphone_hv_cli_main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
    signal(SIGINT, on_sig); signal(SIGTERM, on_sig); signal(SIGPIPE, SIG_IGN);
    vphone_hv_reset_globals();
    vphone_hv_g_close_net_fd = true;
    static char s_cli_fs_tag[64];
    const char *env_fs = getenv("VPHONE_VIRTIO_FS");
    if (env_fs && env_fs[0]) {
        const char *colon = strchr(env_fs, ':');
        if (colon && colon > env_fs && colon[1] && (size_t)(colon - env_fs) < sizeof(s_cli_fs_tag)) {
            memcpy(s_cli_fs_tag, env_fs, (size_t)(colon - env_fs));
            s_cli_fs_tag[colon - env_fs] = '\0';
            vphone_hv_g_virtio_fs_tag = s_cli_fs_tag;
            vphone_hv_g_virtio_fs_path = colon + 1;
        }
    }

    for (int i = 1; i < argc; i++) {
        const char *a = argv[i], *v = (i + 1 < argc) ? argv[i + 1] : NULL;
        int used = vphone_blkio_parse_option(&vphone_hv_g_disk_io, a, v);
        if (used < 0) { fprintf(stderr, "[VMM] Invalid value for %s\n", a); return 1; }
        if (used > 0) { i += used - 1; continue; }
        if (!strcmp(a, "--disk-trace-summary") && v) return vphone_blktrace_summarize(v);
        if (!strncmp(a, "--disk-", 7)) { fprintf(stderr, "[VMM] Unknown option %s\n", a); return 1; }
        if (!strcmp(a, "-h") || !strcmp(a, "--help")) { print_usage(argv[0]); return 0; }
        else if (!strcmp(a, "--dfu")) vphone_hv_g_dfu_mode = true;
        else if (!strcmp(a, "--boot-disk")) vphone_hv_g_boot_disk = true;
        else if (!strcmp(a, "--sepos-preboot")) { vphone_hv_g_sepos_preboot = true; if (atomic_load(&vphone_hv_g_use_sep) == 3) atomic_store(&vphone_hv_g_use_sep, 1); }
        else if (!strcmp(a, "--no-sep")) atomic_store(&vphone_hv_g_use_sep, 0);
        else if (!strcmp(a, "--sep-early")) atomic_store(&vphone_hv_g_use_sep, 1);
        else if (!strcmp(a, "--sep-lazy")) atomic_store(&vphone_hv_g_use_sep, 3);
        else if (!strcmp(a, "--no-pci")) vphone_hv_g_use_pci = false;
        else if (!strcmp(a, "--no-pg")) vphone_hv_g_use_pg = false;
        else if (!strcmp(a, "--no-balloon")) vphone_hv_g_disable_balloon = true;
        else if (!strcmp(a, "--ac-only")) vphone_hv_g_ac_power_only = true;
        else if (!strcmp(a, "--headless")) vphone_hv_g_headless = true;
        else if (!strcmp(a, "--no-aot-cache")) vphone_hv_g_no_aot_cache = true;
        else if (!strcmp(a, "--snapshot-load") && v) vphone_hv_g_snapshot_load_dir = argv[++i];
        else if (!strcmp(a, "--stdin-rx")) vphone_hv_g_enable_stdin_rx = true;
        else if (!strcmp(a, "-v") || !strcmp(a, "--verbose")) vphone_hv_g_verbose = true;
        else if (!strcmp(a, "--enable-feature") && !v) {
            fprintf(stderr, "[VMM] --enable-feature requires a feature name (available: phyrw)\n");
            return 1;
        }
        else if (!v) continue;
        else if (!strcmp(a, "--fw-dir")) vphone_hv_g_fw_dir = argv[++i];
        else if (!strcmp(a, "--rom")) vphone_hv_g_rom_path = argv[++i];
        else if (!strcmp(a, "--nvram")) vphone_hv_g_nvram_path = argv[++i];
        else if (!strcmp(a, "--cmdline")) vphone_hv_g_cmdline = argv[++i];
        else if (!strcmp(a, "--png")) vphone_hv_g_png_path = argv[++i];
        else if (!strcmp(a, "--shader-cache")) vphone_hv_g_shader_cache_path = argv[++i];
        else if (!strcmp(a, "--bench-json")) vphone_hv_g_bench_json_path = argv[++i];
        else if (!strcmp(a, "--disk")) { vphone_hv_g_disk_path = argv[++i]; vphone_hv_g_disk_explicit = true; }
        else if (!strcmp(a, "--vsock-sock")) vphone_hv_g_vsock_sock = argv[++i];
        else if (!strcmp(a, "--camera-sock")) vphone_hv_g_camera_sock = argv[++i];
        else if (!strcmp(a, "--usb-sock")) vphone_hv_g_usb_sock = argv[++i];
        else if (!strcmp(a, "--usbmuxd-sock")) vphone_hv_g_usbmuxd_sock = argv[++i];
        else if (!strcmp(a, "--virtio-fs")) {
            const char *spec = argv[++i];
            const char *colon = strchr(spec, ':');
            if (!colon || colon == spec || !colon[1] || (size_t)(colon - spec) >= sizeof(s_cli_fs_tag)) {
                fprintf(stderr, "[VMM] Invalid --virtio-fs '%s' (expected <tag>:<host_dir>)\n", spec);
                return 1;
            }
            memcpy(s_cli_fs_tag, spec, (size_t)(colon - spec));
            s_cli_fs_tag[colon - spec] = '\0';
            vphone_hv_g_virtio_fs_tag = s_cli_fs_tag;
            vphone_hv_g_virtio_fs_path = colon + 1;
        }
        else if (!strcmp(a, "--mac")) { if (!vphone_hv_parse_mac(argv[++i], vphone_hv_g_mac)) return 1; }
        else if (!strcmp(a, "--net-fd")) vphone_hv_g_net_fd = atoi(argv[++i]);
        else if (!strcmp(a, "--gdb-port")) vphone_hv_g_gdb_port = atoi(argv[++i]);
        else if (!strcmp(a, "--ecid")) vphone_hv_g_ecid = strtoull(argv[++i], NULL, 0);
        else if (!strcmp(a, "--sep-storage")) vphone_hv_g_sep_storage_path = argv[++i];
        else if (!strcmp(a, "--opensep") || !strcmp(a, "--sep-rom")) vphone_hv_g_opensep_path = argv[++i];
        else if (!strcmp(a, "--config")) { vphone_hv_g_config_path = argv[++i]; (void)vphone_hv_g_config_path; }
        else if (!strcmp(a, "--enable-feature")) {
            const char *p = argv[++i];
            if (!p || !p[0]) {
                fprintf(stderr, "[VMM] --enable-feature requires a feature name (available: phyrw)\n");
                return 1;
            }
            while (*p) {
                const char *comma = strchr(p, ',');
                size_t tok_len = comma ? (size_t)(comma - p) : strlen(p);
                if (tok_len == 5U && memcmp(p, "phyrw", 5U) == 0) {
                    vphone_hv_g_phys_rw = true;
                } else {
                    fprintf(stderr, "[VMM] Unknown feature '%.*s' (available: phyrw)\n", (int)tok_len, p);
                    return 1;
                }
                if (!comma) break;
                p = comma + 1;
                if (!*p) {
                    fprintf(stderr, "[VMM] Empty feature name in --enable-feature (available: phyrw)\n");
                    return 1;
                }
            }
        }
        else if (!strcmp(a, "--wd")) vphone_hv_g_wd_sec = atoi(argv[++i]);
        else if (!strcmp(a, "--width")) vphone_hv_g_width = (uint32_t)atoi(argv[++i]);
        else if (!strcmp(a, "--height")) vphone_hv_g_height = (uint32_t)atoi(argv[++i]);
        else if (!strcmp(a, "--scale")) { int sc = atoi(argv[++i]); if (sc >= 1 && sc <= 4) vphone_hv_g_scale = (uint32_t)sc; }
        else if (!strcmp(a, "--dram-mb")) { uint64_t mb = strtoull(argv[++i], NULL, 0); if (mb >= 512) vphone_hv_g_dram_size = mb << 20; }
        else if (!strcmp(a, "--min-dram-mb")) { uint64_t mb = strtoull(argv[++i], NULL, 0); vphone_hv_g_min_dram_size = mb << 20; }
        else if (!strcmp(a, "--smp")) { int n = atoi(argv[++i]); vphone_hv_g_smp_cpus = (uint32_t)(n < 1 ? 1 : n > (int)VPHONE_MAX_AP_CPUS ? (int)VPHONE_MAX_AP_CPUS : n); }
        else if (!strcmp(a, "--boot-manifest-hash") && strlen(v) == 96) {
            for (int k = 0; k < 48; k++) { unsigned b = 0; if (sscanf(v + k * 2, "%2x", &b) != 1) return 1; vphone_hv_g_bmh[k] = (uint8_t)b; }
            i++;
        } else if (!strcmp(a, "--boot-manifest-hash")) return 1;
    }
    if (vphone_hv_g_dfu_mode && vphone_hv_g_phys_rw) {
        fprintf(stderr, "[VMM] --enable-feature phyrw is unavailable with --dfu\n");
        return 1;
    }

    int orig_net_fd = vphone_hv_g_net_fd;
    vphone_hv_vmm_ctx_t vctx;
    uint64_t sptm_entry_pa = 0, ba_pa = 0;
    char err_buf[256] = {0};
    if (vphone_hv_init_engine(&vctx, &sptm_entry_pa, &ba_pa, err_buf, sizeof(err_buf)) != 0) {
        if (err_buf[0]) fprintf(stderr, "[VMM] Init failed: %s\n", err_buf);
        return 1;
    }

    bool run_gui = !vphone_hv_g_headless && vphone_hv_g_use_pg && vphone_hv_g_pg != NULL && vphone_hv_g_wd_sec == 0 && vphone_hv_g_png_path == NULL;
    char qos_sum[64] = {0};
    vphone_hv_qos_summary(qos_sum, sizeof(qos_sum));
    printf("[VMM] smp=%u dram=%lluMB entry=0x%llx ec0=0x%llx sign=0x%llx ret=0x%llx wd=%ds gui=%d net_fd=%d gdb_port=%d qos=%s hw_regs=dbg45:%d,csv2_2:%d,amair:%d,afsr0:%d,mdccint:%d,scxtnum0:%d,scxtnum1:%d\n",
           vphone_hv_g_smp_cpus, vphone_hv_g_dram_size >> 20, sptm_entry_pa, vctx.hooks.el0_ec0_hook_va, vctx.hooks.ml_sign_state_va, vctx.hooks.el0_ec0_ret_va, vphone_hv_g_wd_sec, run_gui ? 1 : 0, orig_net_fd,
           vphone_hv_g_gdb ? vphone_gdb_get_port(vphone_hv_g_gdb) : -1, qos_sum,
           vphone_hv_g_has_dbg45 ? 1 : 0, vphone_hv_g_has_csv2_2 ? 1 : 0, vphone_hv_g_has_amair ? 1 : 0, vphone_hv_g_has_afsr0 ? 1 : 0, vphone_hv_g_has_mdccint ? 1 : 0, vphone_hv_g_has_scxtnum0 ? 1 : 0, vphone_hv_g_has_scxtnum1 ? 1 : 0);

    pthread_t wd_th; pthread_create(&wd_th, NULL, watchdog, NULL);
    cpu0_worker_arg_t c0 = { .vctx = &vctx, .entry_pa = sptm_entry_pa, .ba_pa = ba_pa, .stop_ui = run_gui, .rc = 0 };
    vphone_hv_set_process_activity(true);
    if (run_gui) {
        pthread_t c0_th;
        if (pthread_create(&c0_th, NULL, cpu0_worker, &c0) != 0) {
            vphone_hv_set_process_activity(false);
            atomic_store(&vphone_hv_g_clean_exit, 1); atomic_store(&vphone_hv_g_wd_fired, 1);
            pthread_join(wd_th, NULL);
            vphone_hv_teardown_engine(false);
            return 1;
        }
        vphone_ui_run_window(vphone_hv_g_pg, "vphone-hv", ui_touch_cb, ui_key_cb, ui_btn_cb, ui_close_cb, NULL);
        atomic_store(&vphone_hv_g_clean_exit, 1); atomic_store(&vphone_hv_g_wd_fired, 1);
        vphone_hv_vcpu_wake_waiters();
        pthread_join(c0_th, NULL);
    } else {
        cpu0_worker(&c0);
        atomic_store(&vphone_hv_g_clean_exit, 1); atomic_store(&vphone_hv_g_wd_fired, 1);
        vphone_hv_vcpu_wake_waiters();
    }
    vphone_hv_set_process_activity(false);
    pthread_join(wd_th, NULL);
    vphone_hv_teardown_engine(true);
    if (c0.rc == 0 && vphone_hv_last_disk_error() != 0) return 3; /* Acknowledged writes were lost */
    return c0.rc;
}
