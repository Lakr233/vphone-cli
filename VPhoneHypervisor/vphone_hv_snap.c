#define _DARWIN_C_SOURCE
#include "vphone_hv_snap.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/stat.h>
#include <unistd.h>

static const uint8_t zero_page[16384] = {0};

static void snap_punch_hole(int fd, uint64_t from, uint64_t to, uint64_t blk) {
    if (blk == 0 || to <= from) return;
    uint64_t aligned_from = (from + blk - 1ULL) & ~(blk - 1ULL);
    uint64_t aligned_to = to & ~(blk - 1ULL);
    if (aligned_to <= aligned_from) return;
    fpunchhole_t hole = {
        .fp_offset = (off_t)aligned_from,
        .fp_length = (off_t)(aligned_to - aligned_from),
    };
    (void)fcntl(fd, F_PUNCHHOLE, &hole);
}

/* Dump only nonzero 16 KiB pages. Consecutive non-zero pages share a
 * bounded write (up to 1 MiB) so multi-megabyte snapshot regions such as
 * the 64 MiB SEP TZ0 region do not issue a syscall for every page.
 * Explicitly punch skipped zero runs with F_PUNCHHOLE (rounded inward to
 * filesystem block boundaries) so APFS keeps interior holes unallocated. */
bool vphone_snap_write_sparse_ram(int fd, uint64_t at, const uint8_t *src, size_t len) {
    if (fd < 0 || (!src && len) || at > INT64_MAX || len > INT64_MAX - at) return false;
    struct stat st;
    uint64_t blk = 4096ULL;
    if (fstat(fd, &st) == 0 && st.st_blksize > 0 && (st.st_blksize & (st.st_blksize - 1)) == 0)
        blk = (uint64_t)st.st_blksize;
    size_t start = 0;
    size_t hole_start = 0;
    bool in_hole = false;
    for (size_t off = 0; off < len; off += sizeof(zero_page)) {
        size_t page = len - off;
        if (page > sizeof(zero_page)) page = sizeof(zero_page);
        bool hole = memcmp(src + off, zero_page, page) == 0;
        size_t end = off + page;
        if (hole) {
            if (!in_hole) {
                while (start < off) {
                    ssize_t n = pwrite(fd, src + start, off - start, (off_t)(at + start));
                    if (n < 0 && errno == EINTR) continue;
                    if (n <= 0) return false;
                    start += (size_t)n;
                }
                hole_start = off;
                in_hole = true;
            }
            start = end;
            continue;
        }
        if (in_hole) {
            snap_punch_hole(fd, at + hole_start, at + off, blk);
            in_hole = false;
        }
        if (end < len && end - start < 1024 * 1024) continue;
        while (start < end) {
            ssize_t n = pwrite(fd, src + start, end - start, (off_t)(at + start));
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) return false;
            start += (size_t)n;
        }
    }
    if (in_hole) snap_punch_hole(fd, at + hole_start, at + len, blk);
    return true;
}

bool vphone_snap_read_fresh_ram(FILE *file, uint8_t *dst, size_t len) {
    /* A single nonzero byte requires a private page. Keep zero pages untouched
     * so the host can leave their backing storage unallocated. */
    uint8_t buffer[4 * sizeof(zero_page)];
    while (len) {
        size_t bytes = len < sizeof(buffer) ? len : sizeof(buffer);
        if (fread(buffer, 1, bytes, file) != bytes) return false;
        for (size_t offset = 0; offset < bytes; offset += sizeof(zero_page)) {
            size_t size = bytes - offset;
            if (size > sizeof(zero_page)) size = sizeof(zero_page);
            if (memcmp(buffer + offset, zero_page, size) != 0)
                memcpy(dst + offset, buffer + offset, size);
        }
        dst += bytes;
        len -= bytes;
    }
    return true;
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
        "ram.base", "disk.img", "nvram.base", "sep.bin", "sep_storage.base",
        "kernel_info.bin"
    };
    for (size_t i = 0; i < sizeof(k_allowed) / sizeof(k_allowed[0]); i++) {
        if (strcmp(name, k_allowed[i]) == 0) return true;
    }
    /* Allow embedder-staged external RAM artifacts (e.g. ram.diff, ram.zst, ram.meta) */
    if (strncmp(name, "ram.", 4) == 0 && name[4] != '\0') return true;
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

#define VPHONE_TX_JOURNAL_MAGIC 0x565054584A524E32ULL /* "VPTXJRN2" */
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
    } items[VPHONE_SNAP_TX_MAX_ITEMS];
} vphone_tx_journal_t;

void vphone_snap_tx_init(vphone_snap_tx_t *tx) {
    if (!tx) return;
    memset(tx, 0, sizeof(*tx));
    tx->fail_swap_idx = -1;
}

int vphone_snap_tx_stage(vphone_snap_tx_t *tx, const char *src, const char *target) {
    if (!tx || !src || !src[0] || !target || !target[0] || tx->count >= VPHONE_SNAP_TX_MAX_ITEMS) return -1;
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
    for (int i = 0; i < tx->count && i < VPHONE_SNAP_TX_MAX_ITEMS; i++) {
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
    if (n != (ssize_t)sizeof(*j) || j->magic != VPHONE_TX_JOURNAL_MAGIC || j->count < 0 || j->count > VPHONE_SNAP_TX_MAX_ITEMS) {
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
