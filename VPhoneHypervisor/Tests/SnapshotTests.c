#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "../vphone_hv_cssc.h"
#include "../vphone_hv_main_internal.h"
#include "../vphone_hv_pci_internal.h"
#include <sys/socket.h>
#include "../vphone_hv_snap.h"

static void write_bytes(const char *path, const char *data) {
    int fd = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0644);
    assert(fd >= 0);
    size_t len = strlen(data);
    assert(write(fd, data, len) == (ssize_t)len);
    close(fd);
}

static void write_snap_magic_ap(const char *dir) {
    char ap[512];
    snprintf(ap, sizeof(ap), "%s/ap.bin", dir);
    uint64_t magic = VPHONE_SNAP_MAGIC;
    int fd = open(ap, O_CREAT | O_TRUNC | O_WRONLY, 0600);
    assert(fd >= 0);
    assert(write(fd, &magic, sizeof(magic)) == (ssize_t)sizeof(magic));
    close(fd);
}

static void assert_file_equals(const char *path, const char *expected) {
    int fd = open(path, O_RDONLY);
    assert(fd >= 0);
    char buf[256] = {0};
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    assert(n == (ssize_t)strlen(expected));
    assert(memcmp(buf, expected, (size_t)n) == 0);
}

static void test_write_clone_and_permissions(void) {
    char dir[] = "/tmp/vphone-snap-test-XXXXXX";
    assert(mkdtemp(dir) != NULL);

    char src[512], dst[512], sym[512], wfile[512];
    snprintf(src, sizeof(src), "%s/src.bin", dir);
    snprintf(dst, sizeof(dst), "%s/dst.bin", dir);
    snprintf(sym, sizeof(sym), "%s/sym.bin", dir);
    snprintf(wfile, sizeof(wfile), "%s/w0600.bin", dir);

    const char payload[] = "VPSNP001-test-payload";
    assert(vphone_snap_write_file_0600(wfile, payload, sizeof(payload)) == 0);
    struct stat wst;
    assert(lstat(wfile, &wst) == 0);
    assert((wst.st_mode & 0777) == 0600);
    assert(vphone_snap_write_file_0600(wfile, payload, sizeof(payload)) != 0);

    int fd = open(src, O_CREAT | O_TRUNC | O_WRONLY, 0644);
    assert(fd >= 0);
    assert(write(fd, payload, sizeof(payload)) == (ssize_t)sizeof(payload));
    close(fd);

    assert(vphone_snap_clone_or_copy_file(src, dst) == 0);
    struct stat st;
    assert(lstat(dst, &st) == 0);
    assert((st.st_mode & 0777) == 0600);

    assert(symlink(src, sym) == 0);
    char dst2[512];
    snprintf(dst2, sizeof(dst2), "%s/dst2.bin", dir);
    assert(vphone_snap_clone_or_copy_file(sym, dst2) != 0);
    assert(access(dst2, F_OK) != 0);

    assert(vphone_snap_remove_tree(dir) == 0);
    assert(access(dir, F_OK) != 0);
    printf("[PASS] test_write_clone_and_permissions\n");
}

static void test_nbd_rejection(void) {
    const char *prev_disk = vphone_hv_g_disk_path;
    vphone_hv_g_disk_path = "nbd://127.0.0.1:10809/export";
    char err[256] = {0};
    (void)vphone_snap_remove_tree("/tmp/vphone-snap-nbd-should-not-exist");
    int rc = vphone_hv_snapshot_save_impl("/tmp/vphone-snap-nbd-should-not-exist", false, false, err, sizeof(err));
    assert(rc != 0);
    assert(strstr(err, "nbd://") != NULL);
    assert(access("/tmp/vphone-snap-nbd-should-not-exist", F_OK) != 0);
    vphone_hv_g_disk_path = prev_disk;
    vphone_hv_g_virtio_fs_path = "/tmp/shared-fs";
    err[0] = '\0';
    assert(vphone_hv_snapshot_save_impl("/tmp/unused-fs-snap", false, false, err, sizeof(err)) != 0);
    assert(strstr(err, "virtio-fs") != NULL);
    err[0] = '\0';
    assert(vphone_hv_snapshot_preflight("/tmp/unused-fs-snap", err, sizeof(err)) != 0);
    assert(strstr(err, "virtio-fs") != NULL);
    vphone_hv_g_virtio_fs_path = NULL;
    printf("[PASS] test_nbd_and_virtio_fs_rejection (%s)\n", err);
}

typedef struct {
    int     calls;
    uint8_t status;
    uint8_t snap_state;
} custom_restore_log_t;

static uint8_t custom_snap_save(vphone_pci_dev_t *dev, void *ctx) {
    (void)dev;
    return *(const uint8_t *)ctx;
}

static void custom_on_restored(vphone_pci_dev_t *dev, uint8_t status, uint8_t snap_state, void *ctx) {
    (void)dev;
    custom_restore_log_t *log = ctx;
    log->calls++;
    log->status = status;
    log->snap_state = snap_state;
}

/* A custom device (the USB controller) hears about the restore, with the status the guest driver left. */
static void test_custom_device_restore_notification(void) {
    char dir[] = "/tmp/vphone-snap-custom-XXXXXX";
    assert(mkdtemp(dir) != NULL);
    char path[512];
    snprintf(path, sizeof(path), "%s/pci.bin", dir);

    const size_t ram_size = 65536U;
    uint8_t *ram = calloc(1, ram_size);
    assert(ram != NULL);
    const vphone_pci_custom_virtio_desc_t desc = {
        .slot = VPHONE_PCI_SLOT_USB,
        .vendor_id = VPHONE_PCI_VENDOR_APPLE,
        .device_id = VPHONE_PCI_DEV_AVP_USB,
        .num_queues = 2U,
    };
    const uint64_t status_reg = VPHONE_PCIE_MMIO_BASE + (VPHONE_PCI_SLOT_USB - 1U) * 0x20000ULL + 0x14ULL;

    uint8_t state = 1U;
    const vphone_pci_custom_virtio_ops_t save_ops = { .snap_save = custom_snap_save };
    vphone_pci_bus_t *src = vphone_pci_create(ram, VPHONE_DRAM_BASE, ram_size, NULL, NULL);
    assert(src != NULL);
    assert(vphone_pci_attach_custom(src, &desc, &save_ops, &state) != NULL);
    vphone_pci_mmio_write(src, VPHONE_PCIE_ECAM_BASE + ((uint64_t)VPHONE_PCI_SLOT_USB << 15) + 4U, 2U, 0x6U);
    vphone_pci_mmio_write(src, status_reg, 1U, 0x0fU);
    assert(vphone_pci_save_state(src, path) == 0);
    vphone_pci_destroy(src);

    custom_restore_log_t log = {0};
    const vphone_pci_custom_virtio_ops_t load_ops = { .on_restored = custom_on_restored };
    vphone_pci_bus_t *dst = vphone_pci_create(ram, VPHONE_DRAM_BASE, ram_size, NULL, NULL);
    assert(dst != NULL);
    assert(vphone_pci_attach_custom(dst, &desc, &load_ops, &log) != NULL);
    assert(vphone_pci_load_state(dst, path) == 0);
    assert(log.calls == 0); /* The interrupt controller is not restored yet */
    vphone_pci_notify_restored(dst);
    assert(log.calls == 1 && log.status == 0x0fU && log.snap_state == 1U);
    vphone_pci_destroy(dst);

    free(ram);
    assert(vphone_snap_remove_tree(dir) == 0);
    printf("[PASS] test_custom_device_restore_notification\n");
}

/* ram.base is copied into anonymous DRAM: data where the file has it, zeros in its holes. */
static void test_read_ram_base(void) {
    char dir[] = "/tmp/vphone-snap-ram-XXXXXX";
    assert(mkdtemp(dir) != NULL);
    char path[512], link_path[512];
    snprintf(path, sizeof(path), "%s/ram.base", dir);
    snprintf(link_path, sizeof(link_path), "%s/link", dir);

    /* 64 MiB, sparse, with data at the start, across the 8 MiB read size, and in the last page. */
    const uint64_t size = 64ULL << 20;
    const size_t page = 16384U, run = (9U << 20) + page;
    const uint64_t mid = 24ULL << 20;
    uint8_t *want = calloc(1, size), *got = calloc(1, size);
    assert(want != NULL && got != NULL);
    memset(want, 0x11, page);
    for (size_t i = 0; i < run; i++) want[mid + i] = (uint8_t)(i * 31U + (i >> 14) + 1U);
    memset(want + size - page, 0x33, page);
    int fd = open(path, O_CREAT | O_EXCL | O_RDWR, 0600);
    assert(fd >= 0);
    assert(ftruncate(fd, (off_t)size) == 0);
    assert(pwrite(fd, want, page, 0) == (ssize_t)page);
    assert(pwrite(fd, want + mid, run, (off_t)mid) == (ssize_t)run);
    assert(pwrite(fd, want + size - page, page, (off_t)(size - page)) == (ssize_t)page);
    assert(fsync(fd) == 0);

    assert(vphone_hv_snap_read_ram_base(path, got, size) == 0);
    assert(memcmp(want, got, size) == 0);

    /* Multi-hole >= 48 MiB allocated file exercises the parallel worker pread path. */
    const uint64_t p_off1 = 4ULL << 20, p_len1 = 20ULL << 20;
    const uint64_t p_off2 = 32ULL << 20, p_len2 = 24ULL << 20;
    assert(ftruncate(fd, 0) == 0 && ftruncate(fd, (off_t)size) == 0);
    memset(want, 0, size);
    memset(got, 0, size);
    for (size_t i = 0; i < p_len1; i++) want[p_off1 + i] = (uint8_t)((i * 17U + (i >> 12)) ^ 0x5aU);
    for (size_t i = 0; i < p_len2; i++) want[p_off2 + i] = (uint8_t)((i * 29U + (i >> 13)) ^ 0xa5U);
    assert(pwrite(fd, want + p_off1, p_len1, (off_t)p_off1) == (ssize_t)p_len1);
    assert(pwrite(fd, want + p_off2, p_len2, (off_t)p_off2) == (ssize_t)p_len2);
    assert(fsync(fd) == 0);
    /* The caller's thread reads along and goes on to run the VM: it keeps its QoS class. */
    const qos_class_t qos = qos_class_self();
    assert(pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0) == 0);
    assert(vphone_hv_snap_read_ram_base(path, got, size) == 0);
    assert(qos_class_self() == QOS_CLASS_USER_INTERACTIVE);
    if (qos != QOS_CLASS_UNSPECIFIED) assert(pthread_set_qos_class_self_np(qos, 0) == 0);
    assert(memcmp(want, got, size) == 0);

    /* A file with no data at all leaves DRAM zeroed. */
    assert(ftruncate(fd, 0) == 0 && ftruncate(fd, (off_t)size) == 0);
    memset(got, 0, size);
    memset(want, 0, size);
    assert(vphone_hv_snap_read_ram_base(path, got, size) == 0);
    assert(memcmp(want, got, size) == 0);

    /* Any other size, a symlink and a missing file are refused. */
    assert(ftruncate(fd, (off_t)(size - page)) == 0);
    assert(vphone_hv_snap_read_ram_base(path, got, size) == EFTYPE);
    assert(ftruncate(fd, (off_t)(size + page)) == 0);
    assert(vphone_hv_snap_read_ram_base(path, got, size) == EFTYPE);
    assert(ftruncate(fd, (off_t)size) == 0);
    assert(symlink(path, link_path) == 0);
    assert(vphone_hv_snap_read_ram_base(link_path, got, size) == ELOOP);
    assert(unlink(path) == 0);
    assert(vphone_hv_snap_read_ram_base(path, got, size) == ENOENT);

    close(fd);
    free(want);
    free(got);
    assert(vphone_snap_remove_tree(dir) == 0);
    printf("[PASS] test_read_ram_base\n");
}

static void test_normalize_and_overwrite_safety(void) {
    char norm[256];
    assert(vphone_snap_normalize_dir("/tmp/foo/bar///", norm, sizeof(norm)) == 0);
    assert(strcmp(norm, "/tmp/foo/bar") == 0);
    assert(vphone_snap_normalize_dir("/", norm, sizeof(norm)) != 0);
    assert(vphone_snap_normalize_dir("///", norm, sizeof(norm)) != 0);

    char dir[] = "/tmp/vphone-snap-ow-XXXXXX";
    assert(mkdtemp(dir) != NULL);

    /* Non-snapshot directory with test-only.txt must NEVER be deleted even with overwrite=true */
    char non_snap[512], marker[512];
    snprintf(non_snap, sizeof(non_snap), "%s/important-user-dir", dir);
    assert(mkdir(non_snap, 0700) == 0);
    snprintf(marker, sizeof(marker), "%s/test-only.txt", non_snap);
    write_bytes(marker, "DO-NOT-DELETE");

    char err[256] = {0};
    assert(vphone_hv_snapshot_save_impl(non_snap, false, false, err, sizeof(err)) != 0);
    assert_file_equals(marker, "DO-NOT-DELETE");
    assert(vphone_hv_snapshot_save_impl(non_snap, true, false, err, sizeof(err)) != 0);
    assert(strstr(err, "non-snapshot") != NULL);
    assert_file_equals(marker, "DO-NOT-DELETE");

    /* Directory with ap.bin magic PLUS an unknown test-only.txt must ALSO be refused */
    write_snap_magic_ap(non_snap);
    assert(vphone_hv_snapshot_save_impl(non_snap, true, false, err, sizeof(err)) != 0);
    assert(strstr(err, "non-snapshot") != NULL);
    assert_file_equals(marker, "DO-NOT-DELETE");

    /* Existing valid snapshot directory with overwrite=false must be refused */
    char valid_snap[512];
    snprintf(valid_snap, sizeof(valid_snap), "%s/valid-snap", dir);
    assert(mkdir(valid_snap, 0700) == 0);
    write_snap_magic_ap(valid_snap);
    assert(vphone_hv_snapshot_save_impl(valid_snap, false, false, err, sizeof(err)) != 0);
    assert(strstr(err, "overwrite") != NULL);

    char d3[256], ap3[300], sym3[300];
    snprintf(d3, sizeof(d3), "%s/sym-snap", dir);
    assert(mkdir(d3, 0700) == 0);
    snprintf(ap3, sizeof(ap3), "%s/ap.bin", d3);
    uint64_t sym_magic = VPHONE_SNAP_MAGIC;
    assert(vphone_snap_write_file_0600(ap3, &sym_magic, sizeof(sym_magic)) == 0);
    snprintf(sym3, sizeof(sym3), "%s/pg.bin", d3);
    assert(symlink(ap3, sym3) == 0);
    assert(!vphone_snap_is_snapshot_dir(d3));
    assert(vphone_snap_remove_tree(dir) == 0);
    printf("[PASS] test_normalize_and_overwrite_safety\n");
}

static void test_load_validation_rejects_bad_header(void) {
    char dir[] = "/tmp/vphone-snap-bad-XXXXXX";
    assert(mkdtemp(dir) != NULL);

    char ap[512];
    snprintf(ap, sizeof(ap), "%s/ap.bin", dir);
    uint8_t garbage[64];
    memset(garbage, 0xAA, sizeof(garbage));
    assert(vphone_snap_write_file_0600(ap, garbage, sizeof(garbage)) == 0);

    vphone_hv_vmm_ctx_t vctx;
    memset(&vctx, 0, sizeof(vctx));
    assert(vphone_hv_snapshot_load_ap_meta(dir, &vctx) != 0);

    char err[256] = {0};
    assert(vphone_hv_snapshot_preflight(dir, err, sizeof(err)) != 0);

    assert(vphone_snap_remove_tree(dir) == 0);
    printf("[PASS] test_load_validation_rejects_bad_header\n");
}

static void test_truncated_pci_and_sep_validators(void) {
    char dir[] = "/tmp/vphone-snap-trunc-XXXXXX";
    assert(mkdtemp(dir) != NULL);

    char pcip[512], sepp[512];
    snprintf(pcip, sizeof(pcip), "%s/pci.bin", dir);
    snprintf(sepp, sizeof(sepp), "%s/sep.bin", dir);

    write_bytes(pcip, "X");
    write_bytes(sepp, "Y");
    assert(vphone_pci_validate_state_file(pcip) != 0);
    assert(vphone_sep_validate_snapshot_file(sepp) != 0);

    assert(vphone_snap_remove_tree(dir) == 0);
    printf("[PASS] test_truncated_pci_and_sep_validators\n");
}

static void test_preflight_protects_target_files_on_failure(void) {
    char dir[] = "/tmp/vphone-snap-p02-XXXXXX";
    assert(mkdtemp(dir) != NULL);

    char snap[512], target_disk[512], target_nv[512], target_sep[512];
    snprintf(snap, sizeof(snap), "%s/snap", dir);
    assert(mkdir(snap, 0700) == 0);
    snprintf(target_disk, sizeof(target_disk), "%s/Disk.img", dir);
    snprintf(target_nv, sizeof(target_nv), "%s/nvram.bin", dir);
    snprintf(target_sep, sizeof(target_sep), "%s/SEPStorage", dir);

    write_bytes(target_disk, "ORIGINAL-DISK-CONTENT");
    write_bytes(target_nv, "ORIGINAL-NVRAM-CONTENT");
    write_bytes(target_sep, "ORIGINAL-SEP-CONTENT");

    char sd[512], sn[512], ss[512], sap[512], spci[512], ssep[512];
    snprintf(sd, sizeof(sd), "%s/disk.img", snap);
    snprintf(sn, sizeof(sn), "%s/nvram.base", snap);
    snprintf(ss, sizeof(ss), "%s/sep_storage.base", snap);
    snprintf(sap, sizeof(sap), "%s/ap.bin", snap);
    snprintf(spci, sizeof(spci), "%s/pci.bin", snap);
    snprintf(ssep, sizeof(ssep), "%s/sep.bin", snap);
    write_bytes(sd, "X");
    write_bytes(sn, "Y");
    write_bytes(ss, "Z");
    write_bytes(sap, "BAD-AP-HEADER");
    write_bytes(spci, "X");
    write_bytes(ssep, "Y");

    const char *prev_snap = vphone_hv_g_snapshot_load_dir;
    const char *prev_disk = vphone_hv_g_disk_path;
    const char *prev_nv = vphone_hv_g_nvram_path;
    const char *prev_sep = vphone_hv_g_sep_storage_path;

    vphone_hv_g_snapshot_load_dir = snap;
    vphone_hv_g_disk_path = target_disk;
    vphone_hv_g_nvram_path = target_nv;
    vphone_hv_g_sep_storage_path = target_sep;

    vphone_hv_vmm_ctx_t vctx;
    memset(&vctx, 0, sizeof(vctx));
    uint64_t entry = 0, ba = 0;
    char err[256] = {0};
    assert(vphone_hv_init_engine(&vctx, &entry, &ba, err, sizeof(err)) != 0);

    assert_file_equals(target_disk, "ORIGINAL-DISK-CONTENT");
    assert_file_equals(target_nv, "ORIGINAL-NVRAM-CONTENT");
    assert_file_equals(target_sep, "ORIGINAL-SEP-CONTENT");

    vphone_hv_g_snapshot_load_dir = prev_snap;
    vphone_hv_g_disk_path = prev_disk;
    vphone_hv_g_nvram_path = prev_nv;
    vphone_hv_g_sep_storage_path = prev_sep;

    assert(vphone_snap_remove_tree(dir) == 0);
    printf("[PASS] test_preflight_protects_target_files_on_failure (%s)\n", err);
}

static void test_tx_swap_rollback_and_crash_journal_recovery(void) {
    char dir[] = "/tmp/vphone-snap-tx-XXXXXX";
    assert(mkdtemp(dir) != NULL);

    char src_disk[512], src_nv[512], src_sep[512];
    char dst_disk[512], dst_nv[512], dst_sep[512];
    snprintf(src_disk, sizeof(src_disk), "%s/snap-disk.img", dir);
    snprintf(src_nv, sizeof(src_nv), "%s/snap-nvram.base", dir);
    snprintf(src_sep, sizeof(src_sep), "%s/snap-sep.base", dir);
    snprintf(dst_disk, sizeof(dst_disk), "%s/Disk.img", dir);
    snprintf(dst_nv, sizeof(dst_nv), "%s/nvram.bin", dir);
    snprintf(dst_sep, sizeof(dst_sep), "%s/SEPStorage", dir);

    write_bytes(src_disk, "SNAP-DISK-V2");
    write_bytes(src_nv, "SNAP-NVRAM-V2");
    write_bytes(src_sep, "SNAP-SEP-V2");
    write_bytes(dst_disk, "ORIG-DISK-V1");
    write_bytes(dst_nv, "ORIG-NVRAM-V1");
    write_bytes(dst_sep, "ORIG-SEP-V1");

    /* 1. Mid-swap rename failure rolls back item 0 */
    vphone_snap_tx_t tx;
    vphone_snap_tx_init(&tx);
    assert(vphone_snap_tx_stage(&tx, src_disk, dst_disk) == 0);
    assert(vphone_snap_tx_stage(&tx, src_nv, dst_nv) == 0);
    assert(vphone_snap_tx_stage(&tx, src_sep, dst_sep) == 0);
    tx.fail_swap_idx = 1;
    assert(vphone_snap_tx_swap(&tx) != 0);
    assert_file_equals(dst_disk, "ORIG-DISK-V1");
    assert_file_equals(dst_nv, "ORIG-NVRAM-V1");
    assert_file_equals(dst_sep, "ORIG-SEP-V1");

    /* 2. Simulate SIGKILL right after swap (without commit or rollback) -> journal recovers all 3! */
    vphone_snap_tx_init(&tx);
    assert(vphone_snap_tx_stage(&tx, src_disk, dst_disk) == 0);
    assert(vphone_snap_tx_stage(&tx, src_nv, dst_nv) == 0);
    assert(vphone_snap_tx_stage(&tx, src_sep, dst_sep) == 0);
    assert(vphone_snap_tx_swap(&tx) == 0);
    assert_file_equals(dst_disk, "SNAP-DISK-V2");
    /* Abandon tx without commit/rollback (simulating SIGKILL) and invoke startup recovery */
    assert(vphone_snap_tx_recover_journal(dir) == 1);
    assert_file_equals(dst_disk, "ORIG-DISK-V1");
    assert_file_equals(dst_nv, "ORIG-NVRAM-V1");
    assert_file_equals(dst_sep, "ORIG-SEP-V1");
    assert(vphone_snap_tx_recover_journal(dir) == 0);

    /* 3. Normal commit keeps V2, removes .bak and journal, and preserves 0777 mode */
    vphone_snap_tx_init(&tx);
    assert(vphone_snap_tx_stage(&tx, src_disk, dst_disk) == 0);
    assert(vphone_snap_tx_stage(&tx, src_nv, dst_nv) == 0);
    assert(vphone_snap_tx_stage(&tx, src_sep, dst_sep) == 0);
    assert(vphone_snap_tx_swap(&tx) == 0);
    vphone_snap_tx_commit(&tx);
    assert_file_equals(dst_disk, "SNAP-DISK-V2");
    struct stat st;
    assert(lstat(dst_disk, &st) == 0);
    assert((st.st_mode & 0777) == 0777);

    /* 4. Multi-file transaction (>3 items, up to VPHONE_SNAP_TX_MAX_ITEMS = 8) + overflow guard */
    char extra_src[VPHONE_SNAP_TX_MAX_ITEMS][512], extra_dst[VPHONE_SNAP_TX_MAX_ITEMS][512];
    vphone_snap_tx_init(&tx);
    for (int i = 0; i < VPHONE_SNAP_TX_MAX_ITEMS; i++) {
        snprintf(extra_src[i], sizeof(extra_src[i]), "%s/extra_src_%d", dir, i);
        snprintf(extra_dst[i], sizeof(extra_dst[i]), "%s/extra_dst_%d", dir, i);
        write_bytes(extra_src[i], "SNAP-EXTRA-V2");
        write_bytes(extra_dst[i], "ORIG-EXTRA-V1");
        assert(vphone_snap_tx_stage(&tx, extra_src[i], extra_dst[i]) == 0);
    }
    assert(vphone_snap_tx_stage(&tx, src_disk, dst_disk) != 0); /* 9th item rejected */
    assert(vphone_snap_tx_swap(&tx) == 0);
    assert_file_equals(extra_dst[3], "SNAP-EXTRA-V2");
    assert_file_equals(extra_dst[7], "SNAP-EXTRA-V2");
    assert(vphone_snap_tx_recover_journal(dir) == 1);
    assert_file_equals(extra_dst[3], "ORIG-EXTRA-V1");
    assert_file_equals(extra_dst[7], "ORIG-EXTRA-V1");

    assert(vphone_snap_remove_tree(dir) == 0);
    printf("[PASS] test_tx_swap_rollback_and_crash_journal_recovery\n");
}

static void test_publish_dir_atomic_replace_and_rollback(void) {
    char dir[] = "/tmp/vphone-snap-pub-XXXXXX";
    assert(mkdtemp(dir) != NULL);

    char snap[512], tmp1[512], f_old[512], f_new[512];
    snprintf(snap, sizeof(snap), "%s/snap", dir);
    snprintf(tmp1, sizeof(tmp1), "%s/snap.tmp.1", dir);
    assert(mkdir(snap, 0700) == 0);
    write_snap_magic_ap(snap);
    snprintf(f_old, sizeof(f_old), "%s/ram.base", snap);
    write_bytes(f_old, "OLD-SNAPSHOT");

    assert(mkdir(tmp1, 0700) == 0);
    snprintf(f_new, sizeof(f_new), "%s/ram.base", tmp1);
    write_bytes(f_new, "NEW-SNAPSHOT");
    assert(vphone_snap_publish_dir(tmp1, snap, false) != 0);
    assert_file_equals(f_old, "OLD-SNAPSHOT");

    char snap_slash[540];
    snprintf(snap_slash, sizeof(snap_slash), "%s///", snap);
    assert(vphone_snap_publish_dir(tmp1, snap_slash, true) == 0);
    assert_file_equals(f_old, "NEW-SNAPSHOT");
    assert(access(tmp1, F_OK) != 0);

    assert(vphone_snap_remove_tree(dir) == 0);
    printf("[PASS] test_publish_dir_atomic_replace_and_rollback\n");
}

static void test_snapshot_version_and_hw_regs_mask(void) {
    assert(VPHONE_SNAP_VERSION == 11U);
    bool prev_dbg45 = vphone_hv_g_has_dbg45;
    bool prev_csv2_2 = vphone_hv_g_has_csv2_2;
    bool prev_scxtnum0 = vphone_hv_g_has_scxtnum0;
    bool prev_scxtnum1 = vphone_hv_g_has_scxtnum1;
    bool prev_amair = vphone_hv_g_has_amair;
    bool prev_afsr0 = vphone_hv_g_has_afsr0;
    bool prev_afsr1 = vphone_hv_g_has_afsr1;
    bool prev_mdccint = vphone_hv_g_has_mdccint;

    vphone_hv_g_has_dbg45 = vphone_hv_g_has_csv2_2 = vphone_hv_g_has_scxtnum0 = vphone_hv_g_has_scxtnum1 = false;
    vphone_hv_g_has_amair = vphone_hv_g_has_afsr0 = vphone_hv_g_has_afsr1 = vphone_hv_g_has_mdccint = false;
    assert(vphone_hv_snap_current_hw_regs_mask() == 0U);

    vphone_hv_g_has_dbg45 = true;
    assert(vphone_hv_snap_current_hw_regs_mask() == VPHONE_SNAP_HW_DBG45);
    vphone_hv_g_has_csv2_2 = true;
    assert(vphone_hv_snap_current_hw_regs_mask() == (VPHONE_SNAP_HW_DBG45 | VPHONE_SNAP_HW_CSV2_2));
    vphone_hv_g_has_scxtnum0 = true;
    vphone_hv_g_has_scxtnum1 = true;
    vphone_hv_g_has_amair = true;
    vphone_hv_g_has_afsr0 = true;
    vphone_hv_g_has_afsr1 = true;
    vphone_hv_g_has_mdccint = true;
    assert(vphone_hv_snap_current_hw_regs_mask() ==
           (VPHONE_SNAP_HW_DBG45 | VPHONE_SNAP_HW_CSV2_2 | VPHONE_SNAP_HW_SCXTNUM0 |
            VPHONE_SNAP_HW_AMAIR | VPHONE_SNAP_HW_AFSR0 | VPHONE_SNAP_HW_MDCCINT |
            VPHONE_SNAP_HW_SCXTNUM1 | VPHONE_SNAP_HW_AFSR1));

    vphone_hv_g_has_dbg45 = prev_dbg45;
    vphone_hv_g_has_csv2_2 = prev_csv2_2;
    vphone_hv_g_has_scxtnum0 = prev_scxtnum0;
    vphone_hv_g_has_scxtnum1 = prev_scxtnum1;
    vphone_hv_g_has_amair = prev_amair;
    vphone_hv_g_has_afsr0 = prev_afsr0;
    vphone_hv_g_has_afsr1 = prev_afsr1;
    vphone_hv_g_has_mdccint = prev_mdccint;
    printf("[PASS] test_snapshot_version_and_hw_regs_mask\n");
}

static void dummy_msi_cb(uint64_t addr, uint32_t data, uint32_t spi, void *ctx) {
    (void)addr;
    (void)data;
    (void)spi;
    (void)ctx;
}

static void test_pci_quiesce_load_resume_net_worker(void) {
    char dir[] = "/tmp/vphone-snap-pci-wake-XXXXXX";
    assert(mkdtemp(dir) != NULL);
    char pci_path[512];
    snprintf(pci_path, sizeof(pci_path), "%s/pci.bin", dir);

    const size_t ram_sz = 1024U * 1024U;
    uint8_t *ram = calloc(1, ram_sz);
    assert(ram != NULL);

    /* Layout inside guest RAM for VirtIO-net RX queue 0 (size 16):
     *   desc  @ +0x1000 (16 * 16B = 256B)
     *   avail @ +0x2000 (4 + 32B)
     *   used  @ +0x3000 (4 + 128B)
     *   rxbuf @ +0x4000 (2048B) */
    const uint64_t desc_gpa  = VPHONE_DRAM_BASE + 0x1000ULL;
    const uint64_t avail_gpa = VPHONE_DRAM_BASE + 0x2000ULL;
    const uint64_t used_gpa  = VPHONE_DRAM_BASE + 0x3000ULL;
    const uint64_t buf_gpa   = VPHONE_DRAM_BASE + 0x4000ULL;

    struct virtq_desc { uint64_t addr; uint32_t len; uint16_t flags; uint16_t next; };
    struct virtq_desc *desc = (struct virtq_desc *)(ram + 0x1000U);
    desc[0].addr  = buf_gpa;
    desc[0].len   = 2048U;
    desc[0].flags = 2U; /* VIRTQ_DESC_F_WRITE */
    desc[0].next  = 0U;

    uint16_t *avail = (uint16_t *)(ram + 0x2000U);
    avail[0] = 0U; /* flags */
    avail[1] = 1U; /* idx = 1 available descriptor */
    avail[2] = 0U; /* ring[0] = desc 0 */

    volatile uint16_t *used = (volatile uint16_t *)(ram + 0x3000U);
    used[0] = 0U;
    used[1] = 0U; /* used->idx = 0 */

    const uint8_t mac[6] = { 0x02, 0x11, 0x22, 0x33, 0x44, 0x55 };

    /* 1. Create source bus, attach net device, configure active RX queue, and save pci.bin. */
    int sv1[2] = { -1, -1 };
    assert(socketpair(AF_UNIX, SOCK_DGRAM, 0, sv1) == 0);
    vphone_pci_bus_t *bus1 = vphone_pci_create(ram, VPHONE_DRAM_BASE, ram_sz, dummy_msi_cb, NULL);
    assert(bus1 != NULL);
    assert(vphone_pci_attach_net_fd(bus1, mac, sv1[0]) == 0);
    vphone_pci_dev_t *d1 = &bus1->slots[3];
    assert(d1->attached && d1->kind == DEV_KIND_NET);
    pthread_mutex_lock(&d1->lock);
    d1->device_status = 0x07U; /* ACKNOWLEDGE | DRIVER | DRIVER_OK */
    d1->vqs[0].size = 16U;
    d1->vqs[0].ring_addr[0] = desc_gpa;
    d1->vqs[0].ring_addr[1] = avail_gpa;
    d1->vqs[0].ring_addr[2] = used_gpa;
    d1->vqs[0].last_avail_idx = 0U;
    d1->vqs[0].enable = true;
    pthread_mutex_unlock(&d1->lock);
    assert(vphone_pci_save_state(bus1, pci_path) == 0);
    vphone_pci_destroy(bus1);
    close(sv1[1]);

    /* 2. Create destination bus; net_worker_main starts with device_status == 0 and parks in
     *    poll(pfds, 1, -1) watching only wakeup_pipe[0]. */
    int sv2[2] = { -1, -1 };
    assert(socketpair(AF_UNIX, SOCK_DGRAM, 0, sv2) == 0);
    vphone_pci_bus_t *bus2 = vphone_pci_create(ram, VPHONE_DRAM_BASE, ram_sz, dummy_msi_cb, NULL);
    assert(bus2 != NULL);
    assert(vphone_pci_attach_net_fd(bus2, mac, sv2[0]) == 0);
    usleep(20000); /* Let net_worker_main enter poll() before state restore. */

    /* 3. Follow the real VMM restore order: quiesce -> load -> resume (after GIC restore). */
    assert(vphone_pci_quiesce_workers(bus2) == 0);
    assert(vphone_pci_load_state(bus2, pci_path) == 0);
    vphone_pci_resume_workers(bus2);

    uint8_t frame[64];
    for (size_t i = 0; i < sizeof(frame); i++) frame[i] = (uint8_t)(0xa0U + (i & 0x3fU));
    assert(send(sv2[1], frame, sizeof(frame), 0) == (ssize_t)sizeof(frame));

    bool received = false;
    for (int attempt = 0; attempt < 100; attempt++) {
        __atomic_thread_fence(__ATOMIC_ACQUIRE);
        if (used[1] >= 1U) { received = true; break; }
        usleep(5000);
    }
    assert(received);
    /* virtio_net_hdr_v1 is 12 bytes followed by our 64-byte Ethernet frame. */
    assert(memcmp(ram + 0x4000U + 12U, frame, sizeof(frame)) == 0);

    vphone_pci_destroy(bus2);
    close(sv2[1]);
    free(ram);
    assert(vphone_snap_remove_tree(dir) == 0);
    printf("[PASS] test_pci_quiesce_load_resume_net_worker\n");
}

/* Capture a vCPU with SME state, then restore it into a new vCPU, as a snapshot load does. */
static void test_vcpu_sme_state_round_trip(void) {
    size_t svl = 0;
    if (hv_sme_config_get_max_svl_bytes(&svl) != HV_SUCCESS || svl > 64U) {
        printf("[SKIP] test_vcpu_sme_state_round_trip: this Mac has no usable SME\n");
        return;
    }
    hv_return_t vm = hv_vm_create(NULL);
    if (vm != HV_SUCCESS) {
        printf("[SKIP] test_vcpu_sme_state_round_trip: hv_vm_create returned 0x%x\n", (unsigned)vm);
        return;
    }
    /* EZT0 (bit 30), FA64 (bit 31) and LEN = 512 bits. */
    const uint64_t smcr = 0xc0000003ULL, tpidr2 = 0x1122334455667788ULL;
    uint8_t za[4096], got_za[4096];
    memset(za, 0xa5, sizeof(za));
    hv_sme_zt0_uchar64_t zt0, got_zt0;
    memset(&zt0, 0x5a, sizeof(zt0));
    hv_vcpu_sme_state_t st = {.streaming_sve_mode_enabled = false, .za_storage_enabled = true};

    hv_vcpu_t v;
    hv_vcpu_exit_t *ex;
    assert(hv_vcpu_create(&v, &ex, NULL) == HV_SUCCESS);
    assert(hv_vcpu_set_sys_reg(v, HV_SYS_REG_SMCR_EL1, smcr) == HV_SUCCESS);
    assert(hv_vcpu_set_sys_reg(v, HV_SYS_REG_TPIDR2_EL0, tpidr2) == HV_SUCCESS);
    assert(hv_vcpu_set_sme_state(v, &st) == HV_SUCCESS);
    assert(hv_vcpu_set_sme_za_reg(v, za, svl * svl) == HV_SUCCESS);
    assert(hv_vcpu_set_sme_zt0_reg(v, &zt0) == HV_SUCCESS);
    vphone_hv_vcpu_arch_snap_t *snap = calloc(1, sizeof(*snap));
    assert(snap != NULL);
    vphone_hv_snap_capture_vcpu_arch(v, snap);
    assert(hv_vcpu_destroy(v) == HV_SUCCESS);

    assert(hv_vcpu_create(&v, &ex, NULL) == HV_SUCCESS);
    uint64_t val = 0;
    assert(hv_vcpu_get_sys_reg(v, HV_SYS_REG_SMCR_EL1, &val) == HV_SUCCESS && val != smcr);
    vphone_hv_snap_restore_vcpu_arch(v, snap);
    assert(hv_vcpu_get_sys_reg(v, HV_SYS_REG_SMCR_EL1, &val) == HV_SUCCESS);
    assert(val == smcr);
    assert(hv_vcpu_get_sys_reg(v, HV_SYS_REG_TPIDR2_EL0, &val) == HV_SUCCESS);
    assert(val == tpidr2);
    st.za_storage_enabled = false;
    assert(hv_vcpu_get_sme_state(v, &st) == HV_SUCCESS);
    assert(st.za_storage_enabled && !st.streaming_sve_mode_enabled);
    assert(hv_vcpu_get_sme_za_reg(v, got_za, svl * svl) == HV_SUCCESS);
    assert(memcmp(za, got_za, svl * svl) == 0);
    assert(hv_vcpu_get_sme_zt0_reg(v, &got_zt0) == HV_SUCCESS);
    assert(memcmp(&zt0, &got_zt0, sizeof(zt0)) == 0);
    assert(hv_vcpu_destroy(v) == HV_SUCCESS);
    assert(hv_vm_destroy() == HV_SUCCESS);
    free(snap);
    printf("[PASS] test_vcpu_sme_state_round_trip\n");
}

static void test_fast_vcpu_state_sprr1_layout(void) {
    assert(sizeof(vphone_hv_fast_vcpu_t) == 64U);
    assert(offsetof(vphone_hv_fast_vcpu_t, cur_sprr0) == 0x00U);
    assert(offsetof(vphone_hv_fast_vcpu_t, normal_sprr0) == 0x08U);
    assert(offsetof(vphone_hv_fast_vcpu_t, guest_ttbr0) == 0x10U);
    assert(offsetof(vphone_hv_fast_vcpu_t, s3_c15_c3_0) == 0x18U);
    assert(offsetof(vphone_hv_fast_vcpu_t, cur_sprr1) == 0x20U);
    assert(offsetof(vphone_hv_fast_vcpu_t, sctlr_bic) == 0x28U);
    assert(offsetof(vphone_hv_fast_vcpu_t, sctlr_orr) == 0x30U);

    uint8_t *ram = calloc(1, 0x20000U);
    assert(ram != NULL);
    vphone_hv_vmm_ctx_t vctx;
    memset(&vctx, 0, sizeof(vctx));
    vctx.kc_fast_state_pa = VPHONE_DRAM_BASE + 0x4000ULL;
    vctx.sptm_fast_state_pa = VPHONE_DRAM_BASE + 0x8000ULL;

    uint8_t *prev_ram = vphone_hv_g_ram;
    uint64_t prev_base = vphone_hv_g_dram_base;
    uint64_t prev_sz = vphone_hv_g_dram_size;
    const vphone_hv_vmm_ctx_t *prev_vctx = vphone_hv_g_active_vctx;
    vphone_hv_g_ram = ram;
    vphone_hv_g_dram_base = VPHONE_DRAM_BASE;
    vphone_hv_g_dram_size = 0x20000ULL;
    vphone_hv_g_active_vctx = &vctx;

    vphone_hv_gxf_state_t gxf;
    memset(&gxf, 0, sizeof(gxf));
    gxf.normal_sprr_perm_el1 = 0x1122334455667788ULL;
    gxf.sprr_perm_el1 = 0x8877665544332211ULL;
    gxf.guarded = false;
    vphone_hv_sync_fast_vcpu_state(2U, &gxf);

    const vphone_hv_fast_vcpu_t *kslot =
        (const vphone_hv_fast_vcpu_t *)(ram + 0x4000U + 2U * 64U);
    const vphone_hv_fast_vcpu_t *sslot =
        (const vphone_hv_fast_vcpu_t *)(ram + 0x8000U + 2U * 64U);
    assert(kslot->cur_sprr1 == 0x1122334455667788ULL);
    assert(sslot->cur_sprr1 == 0x1122334455667788ULL);

    gxf.guarded = true;
    vphone_hv_sync_fast_vcpu_state(2U, &gxf);
    assert(kslot->cur_sprr1 == 0x8877665544332211ULL);
    assert(sslot->cur_sprr1 == 0x8877665544332211ULL);

    vphone_hv_g_ram = prev_ram;
    vphone_hv_g_dram_base = prev_base;
    vphone_hv_g_dram_size = prev_sz;
    vphone_hv_g_active_vctx = prev_vctx;
    free(ram);
    printf("[PASS] test_fast_vcpu_state_sprr1_layout\n");
}

static void test_sptm_msr_elide_and_kc_cave_fallback(void) {
    vphone_hv_reset_globals();
    /* Simulate M2/M3 host where neither AMAIR nor SCXTNUM1 backs SPRR_PERM_EL1:
     * has_amair = true, has_afsr0 = false, has_mdccint = false -> AMAIR backs ASPSR_GL1. */
    vphone_hv_g_has_amair = true;
    vphone_hv_g_has_afsr0 = false;
    vphone_hv_g_has_mdccint = false;
    vphone_hv_g_has_dbg45 = false;
    vphone_hv_g_has_scxtnum0 = true;
    vphone_hv_g_has_scxtnum1 = false;
    assert(vphone_hv_amair_backs_aspsr());
    assert(!vphone_hv_amair_backs_sprr1());

    const size_t dram_sz = 0x40000U;
    uint8_t *ram = calloc(1U, dram_sz);
    assert(ram != NULL);
    vphone_hv_g_ram = ram;
    vphone_hv_g_dram_base = VPHONE_DRAM_BASE;
    vphone_hv_g_dram_size = dram_sz;

    /* Layout synthetic sptm_rx [0x4000..0xc000) and constrained kc_rx [0x10000..0x20000). */
    const uint64_t srx_pa = VPHONE_DRAM_BASE + 0x4000ULL;
    const uint64_t srx_sz = 0x8000ULL;
    uint8_t *srx = ram + 0x4000U;

    /* Leaf 1 at +0x100: BTI C; MRS X0, SPRR_PERM_EL1 (0xd53ef1c0); RET
     * Leaf 2 at +0x110: BTI C; MSR S3_6_c15_c3_0, X0 (0xd51ef300); RET
     * Guest watchpoint access at +0x120: MSR DBGWVR1_EL1, X3 (0xd51001c3) -> must stay untouched! */
    const uint32_t sptm_code[] = {
        0xd503245fU, 0xd53ef1c0U, 0xd65f03c0U, 0xd503201fU,
        0xd503245fU, 0xd51ef300U, 0xd65f03c0U, 0xd503201fU,
        0xd51001c3U, 0xd53001c4U,
    };
    memcpy(srx + 0x100U, sptm_code, sizeof(sptm_code));

    /* Constrained kc_rx: 32 MRS X8, SPRR_PERM_EL1 sites (followed by MOV X9, #0 so X9 is dead
     * scratch), with non-zero filler leaving only 4096 + 384 bytes of trailing zeros (enough for
     * 16 stubs + 4 KiB table, forcing the 32 -> 16 progressive cave fallback). */
    const uint64_t krx_pa = VPHONE_DRAM_BASE + 0x10000ULL;
    const uint64_t krx_sz = 0x8000ULL;
    uint8_t *krx = ram + 0x10000U;
    for (uint32_t i = 0; i < 32U; i++) {
        uint32_t seq[3] = {
            0xd53ef1c8U, /* mrs x8, S3_6_c15_c1_6 */
            0xd2800009U, /* mov x9, #0 (marks x9 dead scratch) */
            0xd65f03c0U, /* ret */
        };
        memcpy(krx + 0x100U + i * 16U, seq, sizeof(seq));
    }
    /* Leave exactly VPHONE_FAST_STATE_SZ (512 B) + 384 B (16 * 24 B) = 896 B of trailing zeros. */
    memset(krx + 0x4000U, 0xaa, (size_t)krx_sz - 0x4000U - (VPHONE_FAST_STATE_SZ + 384U));

    vphone_hv_vmm_ctx_t vctx;
    vphone_hv_patch_loaded_images(
        &vctx, VPHONE_DRAM_BASE + dram_sz, 0xfffffe0000000000ULL,
        ~0ULL, srx_pa, srx_sz, ~0ULL, 0ULL, ~0ULL, 0ULL,
        krx_pa, krx_sz, ~0ULL, 0ULL, 0xfffffe0007000000ULL
    );

    assert(vctx.sptm_fast_state_pa != 0ULL);
    assert(vctx.kc_fast_state_pa != 0ULL);

    /* Guest watchpoint slot 1 instructions (DBGWVR1_EL1) must NOT be rewritten or NOPed. */
    uint32_t wvr_wr = 0U, wvr_rd = 0U;
    memcpy(&wvr_wr, srx + 0x120U, 4);
    memcpy(&wvr_rd, srx + 0x124U, 4);
    assert(wvr_wr == 0xd51001c3U);
    assert(wvr_rd == 0xd53001c4U);

    /* Verify MSR S3_6_c15_c3_0, X0 at srx + 0x114 was patched to a B into the 10-insn elision stub. */
    uint32_t br_msr = 0U;
    memcpy(&br_msr, srx + 0x114U, 4);
    assert((br_msr >> 26) == 0x05U);
    int64_t rel = ((int64_t)((int32_t)(br_msr << 6) >> 6)) * 4;
    size_t stub_off = (size_t)((int64_t)0x114U + rel);
    assert(stub_off + 40U <= (size_t)srx_sz);
    uint32_t stub[10] = {0};
    memcpy(stub, srx + stub_off, sizeof(stub));
    assert(stub[0] == 0xd53800a1U); /* mrs  x1, mpidr_el1 */
    assert(stub[1] == 0x92401421U); /* and  x1, x1, #0x3f */
    assert(stub[3] == 0x8b011842U); /* add  x2, x2, x1, lsl #6 */
    assert(stub[4] == 0xf9400c41U); /* ldr  x1, [x2, #0x18] */
    assert(stub[5] == 0xca010001U); /* eor  x1, x0, x1 */
    assert(stub[6] == 0xb5000041U); /* cbnz x1, +8 */
    assert(stub[7] == 0xd65f03c0U); /* ret */
    assert((stub[8] & 0xffe0001fU) == 0xd4000002U); /* hvc #0x8000|... */
    assert(stub[9] == 0xd65f03c0U); /* ret */

    /* Verify kc_rx progressive fallback patched the first 16 sites to B and left the remaining 16 as HVC. */
    uint32_t kc_b_cnt = 0U, kc_hvc_cnt = 0U;
    for (uint32_t i = 0; i < 32U; i++) {
        uint32_t iw = 0U;
        memcpy(&iw, krx + 0x100U + i * 16U, 4);
        if ((iw >> 26) == 0x05U) kc_b_cnt++;
        else if ((iw & 0xffe0001fU) == 0xd4000002U) kc_hvc_cnt++;
    }
    assert(kc_b_cnt == 16U && kc_hvc_cnt == 16U);

    free(ram);
    vphone_hv_reset_globals();
    printf("[PASS] test_sptm_msr_elide_and_kc_cave_fallback\n");
}

static void test_afsr1_aspsr_and_sctlr_leaf_caves(void) {
    vphone_hv_reset_globals();
    /* 1. Verify per-silicon register assignment matrix when AFSR1_EL1 backs ASPSR_GL1. */
    vphone_hv_g_has_dbg45 = true;
    vphone_hv_g_has_afsr0 = false;
    vphone_hv_g_has_mdccint = false;
    vphone_hv_g_has_afsr1 = true;

    /* M3: amair=1, scxt0=0, scxt1=0 -> AMAIR freed back to SPRR_PERM_EL1. */
    vphone_hv_g_has_amair = true;
    vphone_hv_g_has_scxtnum0 = false;
    vphone_hv_g_has_scxtnum1 = false;
    assert(vphone_hv_afsr1_backs_aspsr());
    assert(!vphone_hv_amair_backs_aspsr());
    assert(vphone_hv_amair_backs_sprr1());
    assert(!vphone_hv_scxt1_backs_sprr1());
    assert(!vphone_hv_scxt1_backs_ttbr0());

    /* M4 / M5: amair=1, scxt0=1, scxt1=1 -> AMAIR backs SPRR_PERM_EL1 AND SCXTNUM1 backs TTBR0_EL1. */
    vphone_hv_g_has_scxtnum0 = true;
    vphone_hv_g_has_scxtnum1 = true;
    assert(vphone_hv_afsr1_backs_aspsr());
    assert(vphone_hv_amair_backs_sprr1());
    assert(!vphone_hv_scxt1_backs_sprr1());
    assert(vphone_hv_scxt1_backs_ttbr0());

    /* M6: amair=0, scxt0=1, scxt1=1 -> SCXTNUM1 backs SPRR_PERM_EL1, AFSR1 backs ASPSR_GL1. */
    vphone_hv_g_has_amair = false;
    assert(vphone_hv_afsr1_backs_aspsr());
    assert(!vphone_hv_amair_backs_sprr1());
    assert(vphone_hv_scxt1_backs_sprr1());
    assert(!vphone_hv_scxt1_backs_ttbr0());

    /* 2. Verify sptm_rx cave patching for all ASPSR_GL1 patterns, GXF_STATUS, and SCTLR_EL1 leaf. */
    const size_t dram_sz = 0x40000U;
    uint8_t *ram = calloc(1U, dram_sz);
    assert(ram != NULL);
    vphone_hv_g_ram = ram;
    vphone_hv_g_dram_base = VPHONE_DRAM_BASE;
    vphone_hv_g_dram_size = dram_sz;

    const uint64_t srx_pa = VPHONE_DRAM_BASE + 0x4000ULL;
    const uint64_t srx_sz = 0x8000ULL;
    uint8_t *srx = ram + 0x4000U;
    const uint32_t code[] = {
        /* +0x100: BTI C; MRS X0, SCTLR_EL1; RET */
        0xd503245fU, 0xd5381000U, 0xd65f03c0U, 0xd503201fU,
        /* +0x110: Fused MRS X9, ASPSR_GL1; AND X9, X9, #~0x3; MSR ASPSR_GL1, X9 */
        0xd53efa89U, 0x927ff929U, 0xd51efa89U, 0xd503201fU,
        /* +0x120: MOV X4, #0; MSR ASPSR_GL1, X4 */
        0xd2800004U, 0xd51efa84U, 0xd503201fU, 0xd503201fU,
        /* +0x130: General MSR ASPSR_GL1, X5 followed by MOV X6, #0 (dead scratch X6) */
        0xd51efa85U, 0xd2800006U, 0xd503201fU, 0xd503201fU,
        /* +0x140: Standalone MRS X1, ASPSR_GL1 */
        0xd53efa81U, 0xd503201fU,
        /* +0x148: MRS X8, GXF_STATUS */
        0xd53ef808U, 0xd503201fU,
    };
    memcpy(srx + 0x100U, code, sizeof(code));

    vphone_hv_vmm_ctx_t vctx;
    vphone_hv_patch_loaded_images(
        &vctx, VPHONE_DRAM_BASE + dram_sz, 0xfffffe0000000000ULL,
        ~0ULL, srx_pa, srx_sz, ~0ULL, 0ULL, ~0ULL, 0ULL,
        ~0ULL, 0ULL, ~0ULL, 0ULL, 0xfffffe0007000000ULL
    );
    assert(vctx.sptm_fast_state_pa != 0ULL);

    /* Every patched site must now be an unconditional B into the zero-exit cave, with fused +4/+8 NOPed. */
    const size_t branch_offs[] = { 0x104U, 0x110U, 0x124U, 0x130U, 0x140U, 0x148U };
    for (size_t i = 0; i < sizeof(branch_offs) / sizeof(branch_offs[0]); i++) {
        uint32_t iw = 0U;
        memcpy(&iw, srx + branch_offs[i], 4);
        assert((iw >> 26) == 0x05U);
    }
    uint32_t n1 = 0U, n2 = 0U;
    memcpy(&n1, srx + 0x114U, 4);
    memcpy(&n2, srx + 0x118U, 4);
    assert(n1 == 0xd503201fU && n2 == 0xd503201fU);

    free(ram);
    vphone_hv_reset_globals();
    printf("[PASS] test_afsr1_aspsr_and_sctlr_leaf_caves\n");
}

static void test_external_disk_snapshot_opt_in_and_blkio_flush(void) {
    char dir[] = "/tmp/vphone-snap-ext-disk-XXXXXX";
    assert(mkdtemp(dir) != NULL);

    const char *prev_disk = vphone_hv_g_disk_path;
    bool prev_ext = vphone_hv_g_external_disk_snapshot;
    char err[256] = {0};

    /* 1. Default (external_disk_snapshot == false) rejects nbd:// warm snapshots. */
    vphone_hv_g_disk_path = "nbd://127.0.0.1:10809/root";
    vphone_hv_g_external_disk_snapshot = false;
    assert(vphone_hv_snapshot_save_impl(dir, true, false, err, sizeof(err)) != 0);
    assert(strstr(err, "nbd://") != NULL);

    /* 2. Opt-in (external_disk_snapshot == true) bypasses URL guard and proceeds to staging safety checks. */
    vphone_hv_g_external_disk_snapshot = true;
    err[0] = '\0';
    assert(vphone_hv_snapshot_save_impl_ex(dir, true, false, true, err, sizeof(err)) != 0);
    assert(strstr(err, "nbd://") == NULL);
    assert(strstr(err, "non-snapshot") != NULL);

    /* 3. vphone_pci_int_blkio_flush returns -1 cleanly when no blkio engine is attached. */
    vphone_pci_dev_t dummy_dev;
    memset(&dummy_dev, 0, sizeof(dummy_dev));
    pthread_mutex_init(&dummy_dev.lock, NULL);
    assert(vphone_pci_int_blkio_flush(&dummy_dev) == -1);
    pthread_mutex_destroy(&dummy_dev.lock);

    /* 4. vphone_pci_quiesce_workers clears quiesce_req if vphone_pci_flush_blk fails. */
    {
        uint8_t *fake_ram = calloc(1, 65536);
        assert(fake_ram != NULL);
        vphone_pci_bus_t *bus = vphone_pci_create(fake_ram, 0x800000000ULL, 65536ULL, NULL, NULL);
        assert(bus != NULL);
        bus->slots[VPHONE_PCI_SLOT_BLK].attached = true;
        bus->slots[VPHONE_PCI_SLOT_BLK].kind = DEV_KIND_BLK;
        bus->slots[VPHONE_PCI_SLOT_BLK].u.blk.fd = -1;
        pthread_mutex_init(&bus->slots[VPHONE_PCI_SLOT_BLK].lock, NULL);
        assert(vphone_pci_quiesce_workers(bus) != 0);
        assert(!atomic_load(&bus->quiesce_req));
        bus->slots[VPHONE_PCI_SLOT_BLK].attached = false;
        pthread_mutex_destroy(&bus->slots[VPHONE_PCI_SLOT_BLK].lock);
        vphone_pci_destroy(bus);
        free(fake_ram);
    }

    vphone_hv_g_disk_path = prev_disk;
    vphone_hv_g_external_disk_snapshot = prev_ext;
    assert(vphone_snap_remove_tree(dir) == 0);
    printf("[PASS] test_external_disk_snapshot_opt_in_and_blkio_flush\n");
}

/* Verify runtime VirtIO-net backend fd replacement: attaching with no fd starts link-down,
 * swapping in a socketpair delivers RX frames, and rapid swaps while the worker is parked
 * in poll() wait safely before closing retired fds without hanging or losing subsequent RX. */
static void test_pci_net_set_fd_runtime_swap(void) {
    const size_t ram_sz = 16U * 1024U * 1024U;
    uint8_t *ram = calloc(1, ram_sz);
    assert(ram != NULL);

    const uint64_t desc_gpa  = VPHONE_DRAM_BASE + 0x1000U;
    const uint64_t avail_gpa = VPHONE_DRAM_BASE + 0x2000U;
    const uint64_t used_gpa  = VPHONE_DRAM_BASE + 0x3000U;
    const uint64_t buf_gpa   = VPHONE_DRAM_BASE + 0x4000U;

    struct vring_desc *desc = (struct vring_desc *)(ram + 0x1000U);
    for (uint16_t i = 0; i < 4U; i++) {
        desc[i].addr = buf_gpa + (uint64_t)i * 2048U;
        desc[i].len = 2048U;
        desc[i].flags = VRING_F_WRITE;
        desc[i].next = 0U;
    }

    volatile uint16_t *avail = (volatile uint16_t *)(ram + 0x2000U);
    avail[0] = 0U;
    avail[1] = 4U;
    for (uint16_t i = 0; i < 4U; i++) avail[2U + i] = i;

    volatile uint16_t *used = (volatile uint16_t *)(ram + 0x3000U);
    used[0] = 0U;
    used[1] = 0U;

    const uint8_t mac[6] = { 0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0xee };
    vphone_pci_bus_t *bus = vphone_pci_create(ram, VPHONE_DRAM_BASE, ram_sz, dummy_msi_cb, NULL);
    assert(bus != NULL);

    /* 1. Mode none starts with the NIC attached, link down, and worker running. */
    assert(vphone_pci_attach_net(bus, mac) == 0);
    assert(!vphone_pci_net_get_link(bus));
    vphone_pci_dev_t *dev = &bus->slots[3];
    assert(dev->attached && dev->kind == DEV_KIND_NET && dev->u.net.thread_running);

    pthread_mutex_lock(&dev->lock);
    dev->device_status = 0x07U; /* ACKNOWLEDGE | DRIVER | DRIVER_OK */
    dev->vqs[0].size = 16U;
    dev->vqs[0].ring_addr[0] = desc_gpa;
    dev->vqs[0].ring_addr[1] = avail_gpa;
    dev->vqs[0].ring_addr[2] = used_gpa;
    dev->vqs[0].last_avail_idx = 0U;
    dev->vqs[0].enable = true;
    pthread_mutex_unlock(&dev->lock);

    /* 2. Attach first socketpair and bring link up; verify RX delivery. */
    int sv1[2] = { -1, -1 }, sv2[2] = { -1, -1 }, sv3[2] = { -1, -1 };
    assert(socketpair(AF_UNIX, SOCK_DGRAM, 0, sv1) == 0);
    assert(socketpair(AF_UNIX, SOCK_DGRAM, 0, sv2) == 0);
    assert(socketpair(AF_UNIX, SOCK_DGRAM, 0, sv3) == 0);
    assert(vphone_pci_net_set_fd(bus, sv1[0]) == 0);
    assert(vphone_pci_net_set_link(bus, true) == 0);
    assert(vphone_pci_net_get_link(bus));

    uint8_t f1[64], f3[64];
    for (size_t i = 0; i < sizeof(f1); i++) {
        f1[i] = (uint8_t)(0x10U + i);
        f3[i] = (uint8_t)(0x80U + i);
    }
    assert(send(sv1[1], f1, sizeof(f1), 0) == (ssize_t)sizeof(f1));
    bool got1 = false;
    for (int attempt = 0; attempt < 100; attempt++) {
        __atomic_thread_fence(__ATOMIC_ACQUIRE);
        if (used[1] >= 1U) { got1 = true; break; }
        usleep(5000);
    }
    assert(got1);
    assert(memcmp(ram + 0x4000U + 12U, f1, sizeof(f1)) == 0);

    /* 3. Let worker re-enter poll(wakeup, sv1_dup), then rapidly swap sv1 -> sv2 -> -1 -> sv3. */
    usleep(10000);
    assert(vphone_pci_net_set_fd(bus, sv2[0]) == 0);
    usleep(10000);
    assert(vphone_pci_net_set_fd(bus, -1) == 0);
    assert(vphone_pci_net_set_link(bus, false) == 0);
    assert(!vphone_pci_net_get_link(bus));
    usleep(10000);
    assert(vphone_pci_net_set_fd(bus, sv3[0]) == 0);
    assert(vphone_pci_net_set_link(bus, true) == 0);
    assert(vphone_pci_net_get_link(bus));

    /* 4. Frame sent on sv3 reaches the next RX descriptor cleanly. */
    assert(send(sv3[1], f3, sizeof(f3), 0) == (ssize_t)sizeof(f3));
    bool got3 = false;
    for (int attempt = 0; attempt < 100; attempt++) {
        __atomic_thread_fence(__ATOMIC_ACQUIRE);
        if (used[1] >= 2U) { got3 = true; break; }
        usleep(5000);
    }
    assert(got3);
    assert(memcmp(ram + 0x4000U + 2048U + 12U, f3, sizeof(f3)) == 0);

    vphone_pci_destroy(bus);
    close(sv1[0]); close(sv1[1]);
    close(sv2[0]); close(sv2[1]);
    close(sv3[0]); close(sv3[1]);
    free(ram);
    printf("[PASS] test_pci_net_set_fd_runtime_swap\n");
}

struct ram_cb_test_ctx {
    int calls;
    const void *seen_ptr;
    uint64_t seen_size;
    int ret_val;
    bool pci_was_quiesced;
    vphone_pci_bus_t *bus;
};

static int test_ram_cb_fn(const void *ram_ptr, uint64_t ram_size, const char *staging_dir, void *ctx) {
    struct ram_cb_test_ctx *t = ctx;
    t->calls++;
    t->seen_ptr = ram_ptr;
    t->seen_size = ram_size;
    assert(staging_dir && staging_dir[0]);
    if (t->bus) t->pci_was_quiesced = atomic_load(&t->bus->quiesce_req);
    if (t->ret_val == 0) {
        char diffp[512];
        snprintf(diffp, sizeof(diffp), "%s/ram.diff", staging_dir);
        int fd = open(diffp, O_CREAT | O_EXCL | O_WRONLY, 0600);
        if (fd < 0) return -1;
        char marker[16];
        int n = snprintf(marker, sizeof(marker), "gen-%d", t->calls);
        if (write(fd, marker, (size_t)n) != n) { close(fd); return -1; }
        close(fd);
    }
    return t->ret_val;
}

static void test_snapshot_quiesced_ram_cb(void) {
    char parent[] = "/tmp/vphone-snap-ramcb-XXXXXX";
    assert(mkdtemp(parent) != NULL);
    char target[256];
    snprintf(target, sizeof(target), "%s/snap1", parent);

    uint8_t *prev_ram = vphone_hv_g_ram;
    uint64_t prev_sz = vphone_hv_g_dram_size;
    const char *prev_disk = vphone_hv_g_disk_path;
    const char *prev_nvram = vphone_hv_g_nvram_path;
    vphone_pci_bus_t *prev_pci = vphone_hv_g_pci;
    int prev_sep = atomic_load(&vphone_hv_g_use_sep);

    char tmp_disk[256];
    snprintf(tmp_disk, sizeof(tmp_disk), "%s/disk.img", parent);
    int dfd = open(tmp_disk, O_CREAT | O_RDWR, 0600);
    assert(dfd >= 0 && ftruncate(dfd, 4096) == 0);
    close(dfd);

    uint8_t *fake_ram = calloc(1, 65536);
    assert(fake_ram != NULL);
    vphone_pci_bus_t *bus = vphone_pci_create(fake_ram, 0x800000000ULL, 65536ULL, NULL, NULL);
    assert(bus != NULL);
    assert(vphone_pci_attach_blk(bus, tmp_disk, false) == 0);

    vphone_hv_g_ram = fake_ram;
    vphone_hv_g_dram_size = 65536ULL;
    vphone_hv_g_disk_path = NULL;
    vphone_hv_g_nvram_path = NULL;
    vphone_hv_g_pci = bus;
    atomic_store(&vphone_hv_g_use_sep, 0);

    /* Callback returning non-zero runs while real PCI VirtIO-blk worker is quiesced, aborts snapshot cleanly, and resumes PCI. */
    struct ram_cb_test_ctx ctx = { .ret_val = -1, .bus = bus };
    char err[256] = {0};
    int rc = vphone_hv_snapshot_save_impl_with_ram_cb(target, false, false, true, test_ram_cb_fn, &ctx, err, sizeof(err));
    assert(rc != 0);
    assert(ctx.calls == 1);
    assert(ctx.seen_ptr == fake_ram);
    assert(ctx.seen_size == 65536ULL);
    assert(ctx.pci_was_quiesced);
    assert(!atomic_load(&bus->quiesce_req));
    assert(strstr(err, "callback") != NULL);
    assert(access(target, F_OK) != 0);

    /* Create a minimal HV VM + GIC (snapshot_tests is signed with com.apple.security.hypervisor)
     * so Step 5 GIC state capture & atomic publish succeed end-to-end. */
    bool created_vm = false;
    if (hv_vm_create(NULL) == HV_SUCCESS) {
        created_vm = true;
        hv_gic_config_t gcfg = hv_gic_config_create();
        hv_gic_config_set_distributor_base(gcfg, VPHONE_GICD_BASE);
        hv_gic_config_set_redistributor_base(gcfg, VPHONE_GICR_BASE);
        hv_gic_config_set_msi_region_base(gcfg, VPHONE_GICM_BASE);
        hv_gic_config_set_msi_interrupt_range(gcfg, VPHONE_GICM_SPI_BASE, VPHONE_GICM_SPI_COUNT);
        assert(hv_gic_create(gcfg) == HV_SUCCESS);
        os_release(gcfg);
    }

    /* Success path (ret_val = 0): stages ram.diff, publishes atomically with EXTERNAL_RAM flag and no ram.base. */
    ctx.ret_val = 0;
    ctx.pci_was_quiesced = false;
    err[0] = '\0';
    rc = vphone_hv_snapshot_save_impl_with_ram_cb(target, false, false, true, test_ram_cb_fn, &ctx, err, sizeof(err));
    assert(rc == 0);
    assert(ctx.calls == 2);
    assert(ctx.pci_was_quiesced);
    assert(!atomic_load(&bus->quiesce_req));
    assert(vphone_hv_snapshot_has_external_ram_flag(target));
    char checkp[512];
    snprintf(checkp, sizeof(checkp), "%s/ram.base", target);
    assert(access(checkp, F_OK) != 0);
    snprintf(checkp, sizeof(checkp), "%s/ram.diff", target);
    assert(access(checkp, R_OK) == 0);

    /* Second save to same directory with overwrite = true succeeds despite custom ram.diff artifact. */
    ctx.pci_was_quiesced = false;
    err[0] = '\0';
    rc = vphone_hv_snapshot_save_impl_with_ram_cb(target, true, false, true, test_ram_cb_fn, &ctx, err, sizeof(err));
    assert(rc == 0);
    assert(ctx.calls == 3);
    assert(ctx.pci_was_quiesced);
    assert(!atomic_load(&bus->quiesce_req));
    int rfd = open(checkp, O_RDONLY);
    assert(rfd >= 0);
    char buf[16] = {0};
    assert(read(rfd, buf, sizeof(buf) - 1) > 0);
    close(rfd);
    assert(strcmp(buf, "gen-3") == 0);
    if (created_vm) hv_vm_destroy();

    vphone_hv_g_ram = prev_ram;
    vphone_hv_g_dram_size = prev_sz;
    vphone_hv_g_disk_path = prev_disk;
    vphone_hv_g_nvram_path = prev_nvram;
    vphone_hv_g_pci = prev_pci;
    atomic_store(&vphone_hv_g_use_sep, prev_sep);
    vphone_pci_destroy(bus);
    free(fake_ram);
    assert(vphone_snap_remove_tree(parent) == 0);
    printf("[PASS] test_snapshot_quiesced_ram_cb\n");
}

static void test_vsock_restore_port_counter(void) {
    char dir[] = "/tmp/vphone-snap-vsock-XXXXXX";
    assert(mkdtemp(dir) != NULL);
    char path[512];
    snprintf(path, sizeof(path), "%s/pci.bin", dir);
    uint8_t *ram = calloc(1, 65536U);
    assert(ram != NULL);
    vphone_pci_bus_t *bus = vphone_pci_create(ram, VPHONE_DRAM_BASE, 65536U, NULL, NULL);
    assert(bus != NULL && vphone_pci_attach_vsock(bus, 3ULL, NULL) == 0);
    vphone_pci_dev_t *dev = &bus->slots[VPHONE_PCI_SLOT_VSOCK];
    assert(vphone_pci_quiesce_workers(bus) == 0);
    const uint32_t counters[] = {0U, 10U, 9999U, 10000U, 16385U};
    for (size_t i = 0; i < sizeof(counters) / sizeof(counters[0]); ++i) {
        dev->u.vsock.next_host_port = counters[i];
        assert(vphone_pci_save_state(bus, path) == 0);
        dev->u.vsock.next_host_port = 42U;
        assert(vphone_pci_load_state(bus, path) == 0);
        assert(dev->u.vsock.next_host_port == counters[i]);
        assert(unlink(path) == 0);
    }
    vphone_pci_resume_workers(bus);
    vphone_pci_destroy(bus);
    free(ram);
    assert(vphone_snap_remove_tree(dir) == 0);
    printf("[PASS] test_vsock_restore_port_counter\n");
}

static void test_read_fresh_ram(void) {
    const size_t page = 16384;
    const size_t size = 9 * page + 21;
    uint8_t *src = calloc(1, size), *dst = calloc(1, size + 1);
    FILE *f = tmpfile();
    assert(f && src && dst);
    src[page - 1] = 1;
    src[4 * page] = 2;
    src[size - 1] = 3;
    assert(fputc('x', f) != EOF);
    assert(fwrite(src, 1, size, f) == size);
    rewind(f);
    assert(fgetc(f) == 'x');
    assert(vphone_snap_read_fresh_ram(f, dst, 0));
    assert(vphone_snap_read_fresh_ram(f, dst, size));
    assert(memcmp(src, dst, size) == 0);
    rewind(f);
    assert(fgetc(f) == 'x');
    memset(dst, 0, size);
    assert(!vphone_snap_read_fresh_ram(f, dst, size + 1));
    fclose(f);
    free(src);
    free(dst);
    printf("[PASS] test_read_fresh_ram\n");
}

static void test_write_sparse_ram(void) {
    const size_t page = 16384;
    const size_t size = 2 * 1024 * 1024 + 7 * page + 93;
    uint8_t *src = calloc(1, size);
    uint8_t *dst = malloc(size);
    assert(src && dst);
    for (int kind = 0; kind < 3; ++kind) {
        if (kind == 1) {
            src[page] = 1;
            src[3 * page - 1] = 2;
            src[size - 1] = 3;
        }
        if (kind == 2) {
            memset(src, 0x92, size);
            memset(src + 2 * 1024 * 1024, 0, page);
        }
        FILE *file = tmpfile();
        assert(file);
        int fd = fileno(file);
        /* SEP state follows an unaligned header, main RAM starts at 0. */
        uint64_t at = kind == 2 ? 0 : 1656;
        if (at) assert(pwrite(fd, "prefix", 6, 0) == 6);
        assert(ftruncate(fd, (off_t)(at + size)) == 0);
        assert(vphone_snap_write_sparse_ram(fd, at, src, size));
        if (kind == 0) {
            struct stat st;
            assert(fsync(fd) == 0 && fstat(fd, &st) == 0);
            assert((uint64_t)st.st_blocks * 512 < size / 2);
        }
        assert(lseek(fd, 0, SEEK_END) == (off_t)(at + size));
        assert(pread(fd, dst, size, (off_t)at) == (ssize_t)size);
        assert(memcmp(src, dst, size) == 0);
        if (at) assert(pread(fd, dst, 6, 0) == 6 && !memcmp(dst, "prefix", 6));
        memset(dst, 0, size);
        assert(fseeko(file, (off_t)at, SEEK_SET) == 0);
        assert(vphone_snap_read_fresh_ram(file, dst, size));
        assert(memcmp(src, dst, size) == 0);
        fclose(file);
    }
    /* Real-TZ0-shaped test: 64 MiB at unaligned header offset with non-zero
     * pages near both ends and zeros in between. F_PUNCHHOLE must keep the
     * interior hole unallocated on APFS even after fsync(). */
    {
        const size_t tz0_sz = 64ULL * 1024 * 1024;
        const uint64_t tz0_at = 1387496ULL;
        uint8_t *tz0 = calloc(1, tz0_sz);
        assert(tz0);
        memset(tz0, 0x5A, 64 * 1024);
        memset(tz0 + 32ULL * 1024 * 1024, 0xA5, 64 * 1024);
        tz0[tz0_sz - 1] = 0x3C;
        FILE *f = tmpfile();
        assert(f);
        int fd = fileno(f);
        assert(pwrite(fd, "prefix", 6, 0) == 6);
        assert(ftruncate(fd, (off_t)(tz0_at + tz0_sz)) == 0);
        assert(vphone_snap_write_sparse_ram(fd, tz0_at, tz0, tz0_sz));
        struct stat st;
        assert(fsync(fd) == 0 && fstat(fd, &st) == 0);
        assert(st.st_size == (off_t)(tz0_at + tz0_sz));
        assert((uint64_t)st.st_blocks * 512 < tz0_sz / 4);
        uint8_t check[64 * 1024];
        assert(pread(fd, check, sizeof(check), (off_t)tz0_at) == (ssize_t)sizeof(check));
        assert(memcmp(check, tz0, sizeof(check)) == 0);
        assert(pread(fd, check, sizeof(check), (off_t)(tz0_at + 32ULL * 1024 * 1024)) == (ssize_t)sizeof(check));
        assert(memcmp(check, tz0 + 32ULL * 1024 * 1024, sizeof(check)) == 0);
        uint8_t tail = 0;
        assert(pread(fd, &tail, 1, (off_t)(tz0_at + tz0_sz - 1)) == 1 && tail == 0x3C);
        fclose(f);
        free(tz0);
    }
    int ro = open("/dev/null", O_RDONLY);
    assert(ro >= 0);
    assert(!vphone_snap_write_sparse_ram(ro, 0, src, size));
    assert(!vphone_snap_write_sparse_ram(ro, 0, NULL, size));
    assert(!vphone_snap_write_sparse_ram(ro, UINT64_MAX, src, 1));
    close(ro);
    free(src);
    free(dst);
    printf("[PASS] test_write_sparse_ram\n");
}

static void test_nopac_vbar_reserved_before_sptm_trampolines(void) {
    vphone_hv_reset_globals();
    vphone_hv_g_has_dbg45 = true;
    vphone_hv_g_has_amair = true;
    vphone_hv_g_has_afsr1 = true;
    vphone_hv_g_has_scxtnum0 = true;
    vphone_hv_g_has_scxtnum1 = true;

    const size_t dram_sz = 0x80000U;
    uint8_t *ram = calloc(1U, dram_sz);
    assert(ram != NULL);
    vphone_hv_g_ram = ram;
    vphone_hv_g_dram_base = VPHONE_DRAM_BASE;
    vphone_hv_g_dram_size = dram_sz;

    /* Model cloudOS 26.1 SPTM-rx: 0x38000 bytes with code ending at 0x37370, leaving only one
     * 2 KiB-aligned zero block (0x37800..0x38000) and 0x490 bytes ahead of it for stramp,
     * tlbi_stub, and sptm_fast_state. */
    const uint64_t srx_pa = VPHONE_DRAM_BASE + 0x4000ULL;
    const uint64_t srx_sz = 0x38000ULL;
    uint8_t *srx = ram + 0x4000U;
    const uint32_t nop_w = 0xd503201fU;
    for (size_t o = 0; o < 0x37370U; o += 4U) memcpy(srx + o, &nop_w, 4);

    const uint32_t eret_pair[2] = { 0xa9400400U, 0xd69f03e0U }; /* ldp x0, x1, [x0]; eret */
    memcpy(srx + 0x100U, eret_pair, sizeof(eret_pair));
    const uint32_t sctlr_leaf[3] = { 0xd503245fU, 0xd5381000U, 0xd65f03c0U }; /* bti c; mrs x0, sctlr_el1; ret */
    memcpy(srx + 0x110U, sctlr_leaf, sizeof(sctlr_leaf));

    vphone_hv_vmm_ctx_t vctx;
    vphone_hv_patch_loaded_images(
        &vctx, VPHONE_DRAM_BASE + dram_sz, 0xfffffe0000000000ULL,
        ~0ULL, srx_pa, srx_sz, ~0ULL, 0ULL, ~0ULL, 0ULL,
        ~0ULL, 0ULL, ~0ULL, 0ULL, 0xfffffe0007000000ULL
    );

    assert(vctx.nopac_vbar_pa == srx_pa + 0x37800ULL);
    assert(vctx.nopac_vbar_va == 0xfffffe0000000000ULL + (vctx.nopac_vbar_pa - VPHONE_DRAM_BASE));
    for (uint32_t s = 0; s < 16U; s++) {
        uint32_t w = 0U;
        memcpy(&w, srx + 0x37800U + s * 0x80U, 4);
        assert(w == (0xd4000002U | ((0x5060U + s) << 5)));
    }

    assert(vctx.tlbi_stub_pa != 0ULL);
    assert(vctx.tlbi_stub_pa + VPHONE_TLBI_STUB_SZ <= srx_pa + 0x37800ULL);
    assert(vctx.sptm_fast_state_pa != 0ULL);
    assert(vctx.sptm_fast_state_pa + VPHONE_FAST_STATE_SZ <= srx_pa + 0x37800ULL);

    uint32_t br_eret = 0U;
    memcpy(&br_eret, srx + 0x100U, 4);
    assert((br_eret >> 26) == 0x05U);
    int64_t rel = ((int64_t)((int32_t)(br_eret << 6) >> 6)) * 4;
    size_t stramp_off = (size_t)((int64_t)0x100U + rel);
    assert(stramp_off >= 0x37370U && stramp_off + 21U * 4U <= 0x37800U);

    free(ram);
    vphone_hv_reset_globals();
    printf("[PASS] test_nopac_vbar_reserved_before_sptm_trampolines\n");
}

static void test_nopac_vbar_falls_back_to_kc_rx(void) {
    vphone_hv_reset_globals();
    const size_t dram_sz = 0x80000U;
    uint8_t *ram = calloc(1U, dram_sz);
    assert(ram != NULL);
    vphone_hv_g_ram = ram;
    vphone_hv_g_dram_base = VPHONE_DRAM_BASE;
    vphone_hv_g_dram_size = dram_sz;

    /* SPTM-rx with < 2 KiB trailing zeros (code ends at 0x37900 of 0x38000): must fall back to BootKC-rx. */
    const uint64_t srx_pa = VPHONE_DRAM_BASE + 0x4000ULL;
    const uint64_t srx_sz = 0x38000ULL;
    uint8_t *srx = ram + 0x4000U;
    const uint32_t nop_w = 0xd503201fU;
    for (size_t o = 0; o < 0x37900U; o += 4U) memcpy(srx + o, &nop_w, 4);

    const uint64_t krx_pa = VPHONE_DRAM_BASE + 0x40000ULL;
    const uint64_t krx_sz = 0x10000ULL;
    const uint64_t kc_rx_va = 0xfffffe0007ab4000ULL;
    uint8_t *krx = ram + 0x40000U;
    for (size_t o = 0; o < 0xc000U; o += 4U) memcpy(krx + o, &nop_w, 4);
    const uint32_t krx_eret[2] = { 0xa9408400U, 0xd69f03e0U }; /* ldp x0, x1, [x0, #0x100]; eret */
    memcpy(krx + 0x100U, krx_eret, sizeof(krx_eret));

    vphone_hv_vmm_ctx_t vctx;
    vphone_hv_patch_loaded_images(
        &vctx, VPHONE_DRAM_BASE + dram_sz, 0xfffffe0000000000ULL,
        ~0ULL, srx_pa, srx_sz, ~0ULL, 0ULL, ~0ULL, 0ULL,
        krx_pa, krx_sz, ~0ULL, 0ULL, kc_rx_va
    );

    assert(vctx.nopac_vbar_pa >= krx_pa + 0xc000ULL && vctx.nopac_vbar_pa < krx_pa + krx_sz);
    assert((vctx.nopac_vbar_pa & 0x7ffULL) == 0ULL);
    assert(vctx.nopac_vbar_va == kc_rx_va + (vctx.nopac_vbar_pa - krx_pa));
    uint8_t *vbar = krx + (vctx.nopac_vbar_pa - krx_pa);
    for (uint32_t s = 0; s < 16U; s++) {
        uint32_t w = 0U;
        memcpy(&w, vbar + s * 0x80U, 4);
        assert(w == (0xd4000002U | ((0x5060U + s) << 5)));
    }
    assert(vphone_hv_cssc_has_nopac(vbar));

    uint32_t br_eret = 0U;
    memcpy(&br_eret, krx + 0x100U, 4);
    assert((br_eret >> 26) == 0x05U);

    free(ram);
    vphone_hv_reset_globals();
    printf("[PASS] test_nopac_vbar_falls_back_to_kc_rx\n");
}

static void test_nopac_vbar_prefers_full_cssc_in_kc_rx_over_bare_sptm_rx(void) {
    vphone_hv_reset_globals();
    vphone_hv_g_has_dbg45 = true;
    vphone_hv_g_has_amair = true;
    vphone_hv_g_has_afsr1 = true;
    vphone_hv_g_has_scxtnum0 = true;
    vphone_hv_g_has_scxtnum1 = true;

    const size_t dram_sz = 0x80000U;
    uint8_t *ram = calloc(1U, dram_sz);
    assert(ram != NULL);
    vphone_hv_g_ram = ram;
    vphone_hv_g_dram_base = VPHONE_DRAM_BASE;
    vphone_hv_g_dram_size = dram_sz;

    /* Model cloudOS 26.1 SPTM-rx (0x38000 bytes, code ending at 0x37370: fits bare 0x800 only,
     * not 0x800 + CSSC) alongside iOS 18.6.2 BootKC-rx tail geometry (0x1a10 trailing zeros).
     * 72 SPTM fast-state sites (8 SCTLR leaves + 64 GXF_STATUS reads = 1,568 B with table) must
     * all fit without reduction because nopac_vbar + CSSC moves to BootKC-rx. */
    const uint64_t srx_pa = VPHONE_DRAM_BASE + 0x4000ULL;
    const uint64_t srx_sz = 0x38000ULL;
    uint8_t *srx = ram + 0x4000U;
    const uint32_t nop_w = 0xd503201fU;
    for (size_t o = 0; o < 0x37370U; o += 4U) memcpy(srx + o, &nop_w, 4);

    const uint32_t eret_pair[2] = { 0xa9400400U, 0xd69f03e0U }; /* ldp x0, x1, [x0]; eret */
    memcpy(srx + 0x100U, eret_pair, sizeof(eret_pair));
    const uint32_t sctlr_leaf[3] = { 0xd503245fU, 0xd5381000U, 0xd65f03c0U }; /* bti c; mrs x0, sctlr_el1; ret */
    for (size_t i = 0; i < 8U; i++) {
        memcpy(srx + 0x200U + i * 16U, sctlr_leaf, sizeof(sctlr_leaf));
    }
    const uint32_t gxf_status_rd = 0xd53ef800U; /* mrs x0, gxf_status_el1 */
    for (size_t i = 0; i < 64U; i++) {
        memcpy(srx + 0x300U + i * 8U, &gxf_status_rd, 4);
    }

    const uint64_t krx_pa = VPHONE_DRAM_BASE + 0x40000ULL;
    const uint64_t krx_sz = 0x10000ULL;
    const uint64_t kc_rx_va = 0xfffffe0007ab4000ULL;
    uint8_t *krx = ram + 0x40000U;
    for (size_t o = 0; o < 0xe5f0U; o += 4U) memcpy(krx + o, &nop_w, 4);
    const uint32_t krx_eret[2] = { 0xa9408400U, 0xd69f03e0U }; /* ldp x0, x1, [x0, #0x100]; eret */
    memcpy(krx + 0x100U, krx_eret, sizeof(krx_eret));

    vphone_hv_vmm_ctx_t vctx;
    vphone_hv_patch_loaded_images(
        &vctx, VPHONE_DRAM_BASE + dram_sz, 0xfffffe0000000000ULL,
        ~0ULL, srx_pa, srx_sz, ~0ULL, 0ULL, ~0ULL, 0ULL,
        krx_pa, krx_sz, ~0ULL, 0ULL, kc_rx_va
    );

    assert(vctx.nopac_vbar_pa >= krx_pa + 0xe5f0ULL && vctx.nopac_vbar_pa < krx_pa + krx_sz);
    assert((vctx.nopac_vbar_pa & 0x7ffULL) == 0ULL);
    assert(vctx.nopac_vbar_va == kc_rx_va + (vctx.nopac_vbar_pa - krx_pa));
    uint8_t *vbar = krx + (vctx.nopac_vbar_pa - krx_pa);
    for (uint32_t s = 0; s < 16U; s++) {
        uint32_t w = 0U;
        memcpy(&w, vbar + s * 0x80U, 4);
        assert(w == (0xd4000002U | ((0x5060U + s) << 5)));
    }
    assert(vphone_hv_cssc_has_nopac(vbar));

    assert(vctx.tlbi_stub_pa != 0ULL);
    assert(vctx.sptm_fast_state_pa != 0ULL);
    for (size_t i = 0; i < 8U; i++) {
        uint32_t w = 0U;
        memcpy(&w, srx + 0x200U + i * 16U + 4U, 4);
        assert((w >> 26) == 0x05U);
    }
    for (size_t i = 0; i < 64U; i++) {
        uint32_t w = 0U;
        memcpy(&w, srx + 0x300U + i * 8U, 4);
        assert((w >> 26) == 0x05U);
    }

    /* Verify krx_tramp loads nopac_vbar_va via PC-relative ADRP + ADD so any 16 KiB-aligned
     * runtime KASLR slide computes the exact slid VBAR_EL1 value. */
    uint32_t br_eret = 0U;
    memcpy(&br_eret, krx + 0x100U, 4);
    assert((br_eret >> 26) == 0x05U);
    int64_t rel = ((int64_t)((int32_t)(br_eret << 6) >> 6)) * 4;
    size_t tramp_off = (size_t)((int64_t)0x100U + rel);
    uint32_t adrp_w = 0U, add_w = 0U;
    memcpy(&adrp_w, krx + tramp_off + 7U * 4U, 4);
    memcpy(&add_w,  krx + tramp_off + 8U * 4U, 4);
    assert((adrp_w & 0x9f00001fU) == 0x90000001U); /* adrp x1, ... */
    assert((add_w  & 0xffc003ffU) == 0x91000021U); /* add  x1, x1, #imm12 */
    uint32_t u21 = (((adrp_w >> 5) & 0x7ffffU) << 2) | ((adrp_w >> 29) & 3U);
    int64_t imm21 = (int64_t)((int32_t)(u21 << 11) >> 11);
    uint64_t imm12 = (add_w >> 10) & 0xfffU;
    const uint64_t slide = 0x1f71a000ULL;
    uint64_t slid_pc = kc_rx_va + slide + tramp_off + 7U * 4U;
    uint64_t slid_x1 = (uint64_t)((int64_t)(slid_pc & ~0xfffULL) + (imm21 << 12)) + imm12;
    assert(slid_x1 == vctx.nopac_vbar_va + slide);

    free(ram);
    vphone_hv_reset_globals();
    printf("[PASS] test_nopac_vbar_prefers_full_cssc_in_kc_rx_over_bare_sptm_rx\n");
}

int main(void) {
    test_write_sparse_ram();
    test_read_fresh_ram();
    test_vsock_restore_port_counter();
    test_write_clone_and_permissions();
    test_nbd_rejection();
    test_custom_device_restore_notification();
    test_read_ram_base();
    test_normalize_and_overwrite_safety();
    test_load_validation_rejects_bad_header();
    test_truncated_pci_and_sep_validators();
    test_preflight_protects_target_files_on_failure();
    test_tx_swap_rollback_and_crash_journal_recovery();
    test_publish_dir_atomic_replace_and_rollback();
    test_snapshot_version_and_hw_regs_mask();
    test_pci_quiesce_load_resume_net_worker();
    test_pci_net_set_fd_runtime_swap();
    test_vcpu_sme_state_round_trip();
    test_fast_vcpu_state_sprr1_layout();
    test_sptm_msr_elide_and_kc_cave_fallback();
    test_afsr1_aspsr_and_sctlr_leaf_caves();
    test_nopac_vbar_reserved_before_sptm_trampolines();
    test_nopac_vbar_falls_back_to_kc_rx();
    test_nopac_vbar_prefers_full_cssc_in_kc_rx_over_bare_sptm_rx();
    test_external_disk_snapshot_opt_in_and_blkio_flush();
    test_snapshot_quiesced_ram_cb();
    printf("ALL SNAPSHOT TESTS PASSED\n");
    return 0;
}
