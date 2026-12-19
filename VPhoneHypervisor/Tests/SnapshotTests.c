#define _DARWIN_C_SOURCE
#include "../vphone_hv_snap.h"
#include "../vphone_hv_main_internal.h"

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static void test_clone_and_permissions(void) {
    char dir[] = "/tmp/vphone-snap-test-XXXXXX";
    assert(mkdtemp(dir) != NULL);
    assert(chmod(dir, 0700) == 0);

    char src[256], dst[256], sym[256];
    snprintf(src, sizeof(src), "%s/src.bin", dir);
    snprintf(dst, sizeof(dst), "%s/dst.bin", dir);
    snprintf(sym, sizeof(sym), "%s/sym.bin", dir);

    int fd = open(src, O_CREAT | O_EXCL | O_WRONLY, 0644);
    assert(fd >= 0);
    const char payload[] = "VPSNP001-trio-consistency-payload";
    assert(write(fd, payload, sizeof(payload)) == (ssize_t)sizeof(payload));
    close(fd);

    assert(vphone_snap_clone_or_copy_file(src, dst) == 0);
    struct stat st;
    assert(stat(dst, &st) == 0);
    assert((st.st_mode & 0777) == 0600);
    assert(st.st_size == (off_t)sizeof(payload));

    char buf[64] = {0};
    int rfd = open(dst, O_RDONLY);
    assert(rfd >= 0);
    assert(read(rfd, buf, sizeof(payload)) == (ssize_t)sizeof(payload));
    close(rfd);
    assert(memcmp(buf, payload, sizeof(payload)) == 0);

    /* Symlink source must be rejected (CLONE_NOFOLLOW / O_NOFOLLOW) */
    assert(symlink(src, sym) == 0);
    char dst2[256];
    snprintf(dst2, sizeof(dst2), "%s/dst2.bin", dir);
    assert(vphone_snap_clone_or_copy_file(sym, dst2) != 0);

    assert(vphone_snap_fsync_dir(dir) == 0);
    assert(vphone_snap_remove_tree(dir) == 0);
    assert(access(dir, F_OK) != 0);
    printf("[PASS] test_clone_and_permissions\n");
}

static void test_nbd_rejection(void) {
    vphone_hv_reset_globals();
    vphone_hv_g_disk_path = "nbd://127.0.0.1:10809/export";
    char err[256] = {0};
    int rc = vphone_hv_snapshot_save_impl("/tmp/vphone-snap-nbd-should-not-exist", err, sizeof(err));
    assert(rc != 0);
    assert(strstr(err, "nbd://") != NULL);
    assert(access("/tmp/vphone-snap-nbd-should-not-exist", F_OK) != 0);
    vphone_hv_reset_globals();
    printf("[PASS] test_nbd_rejection (%s)\n", err);
}

static void test_load_validation_rejects_bad_header(void) {
    char dir[] = "/tmp/vphone-snap-bad-XXXXXX";
    assert(mkdtemp(dir) != NULL);
    char ap[256];
    snprintf(ap, sizeof(ap), "%s/ap.bin", dir);
    int fd = open(ap, O_CREAT | O_EXCL | O_WRONLY, 0600);
    assert(fd >= 0);
    uint64_t bad_magic = 0xDEADBEEFCAFEBABEULL;
    assert(write(fd, &bad_magic, sizeof(bad_magic)) == (ssize_t)sizeof(bad_magic));
    close(fd);

    vphone_hv_vmm_ctx_t vctx;
    memset(&vctx, 0, sizeof(vctx));
    assert(vphone_hv_snapshot_load_ap_meta(dir, &vctx) != 0);
    assert(vphone_snap_remove_tree(dir) == 0);
    printf("[PASS] test_load_validation_rejects_bad_header\n");
}

int main(void) {
    test_clone_and_permissions();
    test_nbd_rejection();
    test_load_validation_rejects_bad_header();
    printf("ALL SNAPSHOT TESTS PASSED\n");
    return 0;
}
