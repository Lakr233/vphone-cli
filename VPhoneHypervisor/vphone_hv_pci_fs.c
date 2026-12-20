#define _DARWIN_C_SOURCE
#include "vphone_hv_pci_internal.h"
#include <Hypervisor/Hypervisor.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <unistd.h>

enum {
    FUSE_KERNEL_VERSION = 7, FUSE_KERNEL_MINOR_VERSION = 31, FUSE_ROOT_ID = 1,
    FUSE_LOOKUP = 1, FUSE_FORGET = 2, FUSE_GETATTR = 3, FUSE_SETATTR = 4, FUSE_READLINK = 5, FUSE_SYMLINK = 6,
    FUSE_MKNOD = 8, FUSE_MKDIR = 9, FUSE_UNLINK = 10, FUSE_RMDIR = 11, FUSE_RENAME = 12, FUSE_LINK = 13,
    FUSE_OPEN = 14, FUSE_READ = 15, FUSE_WRITE = 16, FUSE_STATFS = 17, FUSE_RELEASE = 18, FUSE_FSYNC = 20,
    FUSE_SETXATTR = 21, FUSE_GETXATTR = 22, FUSE_LISTXATTR = 23, FUSE_REMOVEXATTR = 24, FUSE_FLUSH = 25,
    FUSE_INIT = 26, FUSE_OPENDIR = 27, FUSE_READDIR = 28, FUSE_RELEASEDIR = 29, FUSE_FSYNCDIR = 30,
    FUSE_ACCESS = 34, FUSE_CREATE = 35, FUSE_INTERRUPT = 36, FUSE_DESTROY = 38, FUSE_BATCH_FORGET = 42,
    FUSE_FALLOCATE = 43, FUSE_READDIRPLUS = 44, FUSE_RENAME2 = 45, FUSE_COPY_FILE_RANGE = 47,
    FUSE_SETUPMAPPING = 48, FUSE_REMOVEMAPPING = 49,
    FUSE_ERR_ENOENT = 2, FUSE_ERR_EIO = 5, FUSE_ERR_EBADF = 9, FUSE_ERR_EAGAIN = 11, FUSE_ERR_ENOMEM = 12,
    FUSE_ERR_EACCES = 13, FUSE_ERR_EEXIST = 17, FUSE_ERR_ENOTDIR = 20, FUSE_ERR_EISDIR = 21, FUSE_ERR_EINVAL = 22,
    FUSE_ERR_EMFILE = 24, FUSE_ERR_EROFS = 30, FUSE_ERR_ERANGE = 34, FUSE_ERR_ENAMETOOLONG = 36,
    FUSE_ERR_ENOSYS = 38, FUSE_ERR_ENOTEMPTY = 39, FUSE_ERR_ELOOP = 40, FUSE_ERR_ENODATA = 61,
    FUSE_ERR_EOVERFLOW = 75, FUSE_ERR_EOPNOTSUPP = 95,
    FS_MAX_INODES = 8192, FS_INODE_HASH_SZ = 16384, FS_MAX_HANDLES = 512, FS_MAX_IO_SZ = 1048576,
    DAX_MAX_EXTENTS = 64,
};

#define FUSE_INIT_FLAGS_SUP          ((1U << 0) | (1U << 5) | (1U << 13) | (1U << 14) | (1U << 18) | (1U << 22) | (1U << 23))
#define FOPEN_KEEP_CACHE             (1U << 1)
#define FUSE_SETUPMAPPING_FLAG_WRITE (1ULL << 0)

struct fuse_in_header         { uint32_t len, opcode; uint64_t unique, nodeid; uint32_t uid, gid, pid, padding; };
struct fuse_out_header        { uint32_t len; int32_t error; uint64_t unique; };
struct fuse_forget_in         { uint64_t nlookup; };
struct fuse_batch_forget_in   { uint32_t count, dummy; };
struct fuse_forget_one        { uint64_t nodeid, nlookup; };
struct fuse_attr              { uint64_t ino, size, blocks, atime, mtime, ctime; uint32_t atimensec, mtimensec, ctimensec, mode, nlink, uid, gid, rdev, blksize, flags; };
struct fuse_entry_out         { uint64_t nodeid, generation, entry_valid, attr_valid; uint32_t entry_valid_nsec, attr_valid_nsec; struct fuse_attr attr; };
struct fuse_getattr_in        { uint32_t getattr_flags, dummy; uint64_t fh; };
struct fuse_attr_out          { uint64_t attr_valid; uint32_t attr_valid_nsec, dummy; struct fuse_attr attr; };
struct fuse_init_in           { uint32_t major, minor, max_readahead, flags; };
struct fuse_init_out          { uint32_t major, minor, max_readahead, flags; uint16_t max_background, congestion_threshold; uint32_t max_write, time_gran; uint16_t max_pages, map_alignment; uint32_t unused[8]; };
struct fuse_open_in           { uint32_t flags, open_flags; };
struct fuse_open_out          { uint64_t fh; uint32_t open_flags, padding; };
struct fuse_read_in           { uint64_t fh, offset; uint32_t size, read_flags; uint64_t lock_owner; uint32_t flags, padding; };
struct fuse_release_in        { uint64_t fh; uint32_t flags, release_flags; uint64_t lock_owner; };
struct fuse_access_in         { uint32_t mask, padding; };
struct fuse_kstatfs           { uint64_t blocks, bfree, bavail, files, ffree; uint32_t bsize, namelen, frsize, padding, spare[6]; };
struct fuse_dirent            { uint64_t ino, off; uint32_t namelen, type; };
struct fuse_direntplus        { struct fuse_entry_out entry_out; struct fuse_dirent dirent; };
struct fuse_setupmapping_in   { uint64_t fh, foffset, len, flags, moffset; };
struct fuse_removemapping_in  { uint32_t count; };
struct fuse_removemapping_one { uint64_t moffset, len; };

typedef struct { uint64_t nodeid, parent_id, nlookup; dev_t dev; ino_t ino; char *rel_path; int32_t next_free; } fs_inode_t;
typedef struct { bool in_use, is_dir; int fd; uint64_t nodeid; } fs_handle_t;
typedef struct { uint64_t off, len; bool active, mapped; } dax_extent_t;

struct vphone_pci_fs_state {
    vphone_pci_dev_t *dev; int root_fd, free_head;
    pthread_mutex_t fs_lock, dax_lock, wake_lock; pthread_cond_t wake_cv;
    fs_inode_t *inodes; uint32_t inode_cnt, inode_cap;
    int32_t *inode_hash; uint32_t inode_hash_tombstones;
    uint64_t next_nodeid, dax_gpa, ino_salt;
    fs_handle_t handles[FS_MAX_HANDLES]; uint8_t *dax_hva;
    bool dax_mapped, thread_running, stop;
    dax_extent_t dax_exts[DAX_MAX_EXTENTS];
    pthread_t thread; _Atomic uint32_t kicked, sleeping;
};

static inline uint64_t fs_align_page(uint64_t v) { return (v + (VPHONE_PAGE_SZ - 1ULL)) & ~(uint64_t)(VPHONE_PAGE_SZ - 1ULL); }

static int32_t darwin_to_fuse_err(int e) {
    switch (e) {
    case 0: return 0; case ENOENT: return -FUSE_ERR_ENOENT; case EIO: return -FUSE_ERR_EIO;
    case EBADF: return -FUSE_ERR_EBADF; case EAGAIN: return -FUSE_ERR_EAGAIN; case ENOMEM: return -FUSE_ERR_ENOMEM;
    case EACCES: case EPERM: return -FUSE_ERR_EACCES; case EEXIST: return -FUSE_ERR_EEXIST;
    case ENOTDIR: return -FUSE_ERR_ENOTDIR; case EISDIR: return -FUSE_ERR_EISDIR; case EINVAL: return -FUSE_ERR_EINVAL;
    case EMFILE: case ENFILE: return -FUSE_ERR_EMFILE; case EROFS: return -FUSE_ERR_EROFS;
    case ERANGE: return -FUSE_ERR_ERANGE; case ENAMETOOLONG: return -FUSE_ERR_ENAMETOOLONG;
    case ENOSYS: return -FUSE_ERR_ENOSYS; case ENOTEMPTY: return -FUSE_ERR_ENOTEMPTY; case ELOOP: return -FUSE_ERR_ELOOP;
    case ENOATTR: case ENODATA: return -FUSE_ERR_ENODATA; case EOVERFLOW: return -FUSE_ERR_EOVERFLOW;
    case ENOTSUP: return -FUSE_ERR_EOPNOTSUPP;
    default: return (e > 0 && e <= 34) ? -e : -FUSE_ERR_EIO;
    }
}

static bool valid_single_name(const char *s) {
    if (!s || !s[0] || (s[0] == '.' && (!s[1] || (s[1] == '.' && !s[2])))) return false;
    return strchr(s, '/') == NULL;
}

static bool symlink_target_in_sandbox(const char *parent_rel, const char *target) {
    if (!target || !target[0] || target[0] == '/') return false;
    char combined[PATH_MAX];
    int cn = (parent_rel && parent_rel[0]) ? snprintf(combined, sizeof(combined), "%s/%s", parent_rel, target)
                                           : snprintf(combined, sizeof(combined), "%s", target);
    if (cn <= 0 || (size_t)cn >= sizeof(combined)) return false;
    int depth = 0; char *save = NULL;
    for (char *tok = strtok_r(combined, "/", &save); tok; tok = strtok_r(NULL, "/", &save)) {
        if (!tok[0] || !strcmp(tok, ".")) continue;
        if (!strcmp(tok, "..")) { if (--depth < 0) return false; } else depth++;
    }
    return true;
}

static bool check_symlink_at(int dir_fd, const char *parent_rel, const char *leaf) {
    char buf[PATH_MAX];
    ssize_t r = readlinkat(dir_fd, leaf, buf, sizeof(buf) - 1U);
    if (r <= 0) return false;
    buf[r] = '\0';
    return symlink_target_in_sandbox(parent_rel, buf);
}

static uint64_t fs_pseudonymize_ino(const struct vphone_pci_fs_state *st, dev_t dev, ino_t ino) {
    uint64_t x = ((uint64_t)ino ^ st->ino_salt) + 0x9e3779b97f4a7c15ULL;
    x ^= ((uint64_t)(uint32_t)dev * 0xbf58476d1ce4e5b9ULL);
    x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9ULL;
    x = (x ^ (x >> 27)) * 0x94d049bb133111ebULL;
    x ^= (x >> 31);
    /* Set bit 62 (non-zero, distinct from guest nodeid space 1..FS_MAX_INODES, bit 63 clear). */
    return (x & 0x3fffffffffffffffULL) | (1ULL << 62);
}

static void fill_fuse_attr(const struct vphone_pci_fs_state *st, const struct stat *s,
                           bool is_root, struct fuse_attr *a) {
    uint32_t perm;
    if (S_ISLNK(s->st_mode)) {
        perm = 0777U;
    } else {
        perm = ((uint32_t)s->st_mode & 0777U) & ~0222U;
        if (perm & 0400U) perm |= 0444U;
        if (perm & 0100U) perm |= 0111U;
    }
    *a = (struct fuse_attr){
        .ino = is_root ? FUSE_ROOT_ID : fs_pseudonymize_ino(st, s->st_dev, s->st_ino),
        .size = (s->st_size > 0) ? (uint64_t)s->st_size : 0ULL,
        .blocks = (s->st_blocks > 0) ? (uint64_t)s->st_blocks : 0ULL,
        .atime = (uint64_t)s->st_atimespec.tv_sec, .mtime = (uint64_t)s->st_mtimespec.tv_sec, .ctime = (uint64_t)s->st_ctimespec.tv_sec,
        .atimensec = (uint32_t)s->st_atimespec.tv_nsec, .mtimensec = (uint32_t)s->st_mtimespec.tv_nsec, .ctimensec = (uint32_t)s->st_ctimespec.tv_nsec,
        .mode = ((uint32_t)s->st_mode & (uint32_t)S_IFMT) | perm,
        .nlink = (uint32_t)s->st_nlink, .uid = 0U, .gid = 0U,
        .rdev = 0U, .blksize = (s->st_blksize > 0) ? (uint32_t)s->st_blksize : 4096U,
    };
}

static inline uint32_t fs_nodeid_hash(uint64_t nodeid) {
    return (uint32_t)(((nodeid * 11400714819323198485ULL) >> 50U) & (FS_INODE_HASH_SZ - 1U));
}

static void fs_inode_hash_rebuild_locked(struct vphone_pci_fs_state *st) {
    if (!st->inode_hash) return;
    for (uint32_t i = 0; i < FS_INODE_HASH_SZ; i++) st->inode_hash[i] = -1;
    st->inode_hash_tombstones = 0U;
    for (uint32_t i = 0; i < st->inode_cnt; i++) {
        uint64_t nid = st->inodes[i].nodeid;
        if (nid == 0ULL) continue;
        uint32_t h = fs_nodeid_hash(nid);
        while (st->inode_hash[h] >= 0) h = (h + 1U) & (FS_INODE_HASH_SZ - 1U);
        st->inode_hash[h] = (int32_t)i;
    }
}

static void fs_inode_hash_insert_locked(struct vphone_pci_fs_state *st, uint64_t nodeid, uint32_t slot) {
    if (!st->inode_hash || nodeid == 0ULL) return;
    if (st->inode_hash_tombstones > FS_INODE_HASH_SZ / 4U) {
        fs_inode_hash_rebuild_locked(st);
    }
    uint32_t h = fs_nodeid_hash(nodeid);
    int32_t first_tomb = -1;
    for (uint32_t probe = 0; probe < FS_INODE_HASH_SZ; probe++) {
        int32_t cur = st->inode_hash[h];
        if (cur == -1) {
            uint32_t dst = (first_tomb >= 0) ? (uint32_t)first_tomb : h;
            if (first_tomb >= 0 && st->inode_hash_tombstones > 0U) st->inode_hash_tombstones--;
            st->inode_hash[dst] = (int32_t)slot;
            return;
        }
        if (cur == -2) {
            if (first_tomb < 0) first_tomb = (int32_t)h;
        } else if (st->inodes[cur].nodeid == nodeid) {
            st->inode_hash[h] = (int32_t)slot;
            return;
        }
        h = (h + 1U) & (FS_INODE_HASH_SZ - 1U);
    }
}

static void fs_inode_hash_remove_locked(struct vphone_pci_fs_state *st, uint64_t nodeid) {
    if (!st->inode_hash || nodeid == 0ULL) return;
    uint32_t h = fs_nodeid_hash(nodeid);
    for (uint32_t probe = 0; probe < FS_INODE_HASH_SZ; probe++) {
        int32_t cur = st->inode_hash[h];
        if (cur == -1) return;
        if (cur >= 0 && st->inodes[cur].nodeid == nodeid) {
            st->inode_hash[h] = -2;
            st->inode_hash_tombstones++;
            return;
        }
        h = (h + 1U) & (FS_INODE_HASH_SZ - 1U);
    }
}

static fs_inode_t *find_inode_locked(struct vphone_pci_fs_state *st, uint64_t nodeid) {
    if (nodeid == 0ULL) return NULL;
    if (st->inode_hash) {
        uint32_t h = fs_nodeid_hash(nodeid);
        for (uint32_t probe = 0; probe < FS_INODE_HASH_SZ; probe++) {
            int32_t cur = st->inode_hash[h];
            if (cur == -1) return NULL;
            if (cur >= 0 && (uint32_t)cur < st->inode_cnt && st->inodes[cur].nodeid == nodeid) {
                return &st->inodes[cur];
            }
            h = (h + 1U) & (FS_INODE_HASH_SZ - 1U);
        }
        return NULL;
    }
    for (uint32_t i = 0; i < st->inode_cnt; i++) if (st->inodes[i].nodeid == nodeid) return &st->inodes[i];
    return NULL;
}

static void forget_inode_locked(struct vphone_pci_fs_state *st, uint64_t nodeid, uint64_t nlookup) {
    if (nodeid <= FUSE_ROOT_ID || nlookup == 0ULL) return;
    fs_inode_t *nd = find_inode_locked(st, nodeid);
    if (!nd) return;
    if (nlookup >= nd->nlookup) {
        uint32_t idx = (uint32_t)(nd - st->inodes);
        fs_inode_hash_remove_locked(st, nodeid);
        free(nd->rel_path); *nd = (fs_inode_t){ .next_free = st->free_head }; st->free_head = (int32_t)idx;
    } else nd->nlookup -= nlookup;
}

static int32_t open_parent_and_leaf(struct vphone_pci_fs_state *st, uint64_t nodeid, int *out_parent_fd,
                                    char leaf_buf[NAME_MAX + 1], const char **out_leaf, char *parent_rel_out) {
    if (st->root_fd < 0) return -FUSE_ERR_EIO;
    char rel[PATH_MAX];
    pthread_mutex_lock(&st->fs_lock);
    fs_inode_t *nd = find_inode_locked(st, nodeid);
    bool ok = (nd != NULL && nd->rel_path != NULL);
    if (ok) snprintf(rel, sizeof(rel), "%s", nd->rel_path);
    pthread_mutex_unlock(&st->fs_lock);
    if (!ok) return -FUSE_ERR_ENOENT;
    if (!rel[0]) {
        int dfd = fcntl(st->root_fd, F_DUPFD_CLOEXEC, 0);
        if (dfd < 0) return darwin_to_fuse_err(errno);
        *out_parent_fd = dfd; leaf_buf[0] = '\0'; *out_leaf = NULL;
        if (parent_rel_out) parent_rel_out[0] = '\0';
        return 0;
    }
    if (parent_rel_out) {
        snprintf(parent_rel_out, PATH_MAX, "%s", rel);
        char *last_sl = strrchr(parent_rel_out, '/');
        if (last_sl) *last_sl = '\0'; else parent_rel_out[0] = '\0';
    }
    int cur_fd = -1; char *p = rel;
    for (;;) {
        char *sl = strchr(p, '/');
        if (!sl) break;
        *sl = '\0';
        if (!valid_single_name(p)) { if (cur_fd >= 0) close(cur_fd); return -FUSE_ERR_EINVAL; }
        int nfd = openat(cur_fd >= 0 ? cur_fd : st->root_fd, p, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), err = errno;
        if (cur_fd >= 0) close(cur_fd);
        if (nfd < 0) return darwin_to_fuse_err(err);
        cur_fd = nfd; p = sl + 1;
    }
    if (!valid_single_name(p)) { if (cur_fd >= 0) close(cur_fd); return -FUSE_ERR_EINVAL; }
    size_t plen = strlen(p);
    if (plen > NAME_MAX) { if (cur_fd >= 0) close(cur_fd); return -FUSE_ERR_ENAMETOOLONG; }
    if (cur_fd < 0 && (cur_fd = fcntl(st->root_fd, F_DUPFD_CLOEXEC, 0)) < 0) return darwin_to_fuse_err(errno);
    memcpy(leaf_buf, p, plen + 1U);
    *out_parent_fd = cur_fd; *out_leaf = leaf_buf;
    return 0;
}

static int open_node_nofollow_fd(struct vphone_pci_fs_state *st, uint64_t nodeid, int extra_flags, int32_t *out_ferr) {
    int pfd = -1; char leaf_buf[NAME_MAX + 1]; const char *leaf = NULL;
    int32_t rc = open_parent_and_leaf(st, nodeid, &pfd, leaf_buf, &leaf, NULL);
    if (rc != 0) { *out_ferr = rc; return -1; }
    if (!leaf) {
        if (!(extra_flags & (O_DIRECTORY | O_SYMLINK))) { close(pfd); *out_ferr = -FUSE_ERR_EISDIR; return -1; }
        int fd = openat(pfd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        int err = errno; close(pfd);
        *out_ferr = (fd >= 0) ? 0 : darwin_to_fuse_err(err);
        return fd;
    }
    int sym_fl = (extra_flags & O_SYMLINK) ? O_SYMLINK : O_NOFOLLOW;
    int fd = openat(pfd, leaf, O_RDONLY | O_NONBLOCK | O_CLOEXEC | sym_fl | (extra_flags & ~O_SYMLINK));
    int err = errno; close(pfd);
    if (fd < 0) { *out_ferr = darwin_to_fuse_err(err); return -1; }
    if (!(extra_flags & (O_DIRECTORY | O_SYMLINK))) {
        struct stat fst;
        if (fstat(fd, &fst) != 0) { int ferr = errno; close(fd); *out_ferr = darwin_to_fuse_err(ferr); return -1; }
        if (S_ISDIR(fst.st_mode)) { close(fd); *out_ferr = -FUSE_ERR_EISDIR; return -1; }
    }
    *out_ferr = 0;
    return fd;
}

static int32_t resolve_child_at_dirfd(struct vphone_pci_fs_state *st, uint64_t parent_id, int dir_fd,
                                      const char *parent_rel, const char *name, bool bump_lookup,
                                      uint64_t *out_nodeid, struct stat *out_st) {
    if (!valid_single_name(name)) return -FUSE_ERR_EINVAL;
    if (strlen(name) > NAME_MAX) return -FUSE_ERR_ENAMETOOLONG;
    char child_rel[PATH_MAX];
    int rn = (parent_rel && parent_rel[0]) ? snprintf(child_rel, sizeof(child_rel), "%s/%s", parent_rel, name)
                                            : snprintf(child_rel, sizeof(child_rel), "%s", name);
    if (rn <= 0 || (size_t)rn >= sizeof(child_rel)) return -FUSE_ERR_ENAMETOOLONG;

    struct stat lst;
    if (fstatat(dir_fd, name, &lst, AT_SYMLINK_NOFOLLOW) != 0) return darwin_to_fuse_err(errno);
    if (S_ISLNK(lst.st_mode) && !check_symlink_at(dir_fd, parent_rel, name)) return -FUSE_ERR_EACCES;

    pthread_mutex_lock(&st->fs_lock);
    if (!find_inode_locked(st, parent_id)) { pthread_mutex_unlock(&st->fs_lock); return -FUSE_ERR_ENOENT; }
    for (uint32_t i = 0; i < st->inode_cnt; i++) {
        fs_inode_t *nd = &st->inodes[i];
        if (nd->nodeid != 0ULL && nd->dev == lst.st_dev && nd->ino == lst.st_ino &&
            nd->rel_path && strcmp(nd->rel_path, child_rel) == 0) {
            if (bump_lookup) nd->nlookup++;
            *out_nodeid = nd->nodeid; *out_st = lst;
            pthread_mutex_unlock(&st->fs_lock);
            return 0;
        }
    }
    if (!bump_lookup) { *out_nodeid = 0ULL; *out_st = lst; pthread_mutex_unlock(&st->fs_lock); return 0; }

    uint32_t slot = 0U;
    if (st->free_head >= 0) { slot = (uint32_t)st->free_head; st->free_head = st->inodes[slot].next_free; }
    else {
        if (st->inode_cnt >= FS_MAX_INODES) { pthread_mutex_unlock(&st->fs_lock); return -FUSE_ERR_ENOMEM; }
        if (st->inode_cnt == st->inode_cap) {
            uint32_t ncap = st->inode_cap ? (st->inode_cap * 2U) : 256U;
            if (ncap > FS_MAX_INODES) ncap = FS_MAX_INODES;
            fs_inode_t *ni = realloc(st->inodes, (size_t)ncap * sizeof(*ni));
            if (!ni) { pthread_mutex_unlock(&st->fs_lock); return -FUSE_ERR_ENOMEM; }
            st->inodes = ni; st->inode_cap = ncap;
        }
        slot = st->inode_cnt++;
    }
    char *dup_rel = strdup(child_rel);
    if (!dup_rel) {
        st->inodes[slot] = (fs_inode_t){ .next_free = st->free_head }; st->free_head = (int32_t)slot;
        pthread_mutex_unlock(&st->fs_lock); return -FUSE_ERR_ENOMEM;
    }
    uint64_t nid = st->next_nodeid++;
    st->inodes[slot] = (fs_inode_t){ nid, parent_id, 1ULL, lst.st_dev, lst.st_ino, dup_rel, -1 };
    fs_inode_hash_insert_locked(st, nid, slot);
    *out_nodeid = nid; *out_st = lst;
    pthread_mutex_unlock(&st->fs_lock);
    return 0;
}

static int32_t resolve_child(struct vphone_pci_fs_state *st, uint64_t parent_id, const char *name,
                             uint64_t *out_nodeid, struct stat *out_st) {
    if (!valid_single_name(name)) return -FUSE_ERR_EINVAL;
    char parent_rel[PATH_MAX];
    pthread_mutex_lock(&st->fs_lock);
    fs_inode_t *parent = find_inode_locked(st, parent_id);
    bool ok = (parent != NULL && parent->rel_path != NULL);
    if (ok) snprintf(parent_rel, sizeof(parent_rel), "%s", parent->rel_path);
    pthread_mutex_unlock(&st->fs_lock);
    if (!ok) return -FUSE_ERR_ENOENT;
    int32_t ferr = 0;
    int dfd = open_node_nofollow_fd(st, parent_id, O_DIRECTORY, &ferr);
    if (dfd < 0) return ferr;
    int32_t rc = resolve_child_at_dirfd(st, parent_id, dfd, parent_rel, name, true, out_nodeid, out_st);
    close(dfd);
    return rc;
}

static void fs_clear_handles_and_nonroot_inodes_locked(struct vphone_pci_fs_state *st) {
    for (uint32_t i = 0; i < FS_MAX_HANDLES; i++) {
        if (st->handles[i].in_use && st->handles[i].fd >= 0) close(st->handles[i].fd);
        st->handles[i] = (fs_handle_t){ .fd = -1 };
    }
    for (uint32_t i = 1; i < st->inode_cnt; i++) { free(st->inodes[i].rel_path); st->inodes[i] = (fs_inode_t){0}; }
    if (st->inode_cnt > 1U) st->inode_cnt = 1U;
    st->free_head = -1;
    fs_inode_hash_rebuild_locked(st);
}

/* ---- Contiguous-Extent BAR2 DAX Stage-2 Management (stays within AppleHV VMA limits) ---- */

static int dax_alloc_ext_slot_locked(struct vphone_pci_fs_state *st) {
    for (uint32_t i = 0; i < DAX_MAX_EXTENTS; i++) {
        if (!st->dax_exts[i].active) return (int)i;
    }
    return -1;
}

static void dax_unmap_all_extents_locked(struct vphone_pci_fs_state *st, bool clear_active) {
    for (uint32_t i = 0; i < DAX_MAX_EXTENTS; i++) {
        if (st->dax_exts[i].active && st->dax_exts[i].mapped) {
            (void)hv_vm_unmap(st->dax_gpa + st->dax_exts[i].off, st->dax_exts[i].len);
            st->dax_exts[i].mapped = false;
        }
        if (clear_active) st->dax_exts[i] = (dax_extent_t){0};
    }
}

static bool dax_clear_range_locked(struct vphone_pci_fs_state *st, uint64_t moffset, uint64_t alen) {
    if (!st->dax_hva || !alen) return true;
    uint64_t cend = moffset + alen;
    bool ok = true;
    /* Always hv_vm_unmap exact contiguous extents BEFORE mmap(MAP_FIXED) replacement. */
    for (uint32_t i = 0; i < DAX_MAX_EXTENTS; i++) {
        dax_extent_t e = st->dax_exts[i];
        if (!e.active) continue;
        uint64_t eend = e.off + e.len;
        if (cend <= e.off || moffset >= eend) continue;
        if (e.mapped) {
            if (hv_vm_unmap(st->dax_gpa + e.off, e.len) != HV_SUCCESS) ok = false;
        }
        st->dax_exts[i] = (dax_extent_t){0};
        if (e.off < moffset) {
            uint64_t llen = moffset - e.off;
            bool lm = false;
            if (st->dax_mapped) {
                lm = (hv_vm_map(st->dax_hva + e.off, st->dax_gpa + e.off, llen,
                                HV_MEMORY_READ | HV_MEMORY_EXEC) == HV_SUCCESS);
                if (!lm) ok = false;
            }
            st->dax_exts[i] = (dax_extent_t){ e.off, llen, true, lm };
        }
        if (eend > cend) {
            int rs = st->dax_exts[i].active ? dax_alloc_ext_slot_locked(st) : (int)i;
            uint64_t roff = cend, rlen = eend - cend;
            if (rs >= 0) {
                bool rm = false;
                if (st->dax_mapped) {
                    rm = (hv_vm_map(st->dax_hva + roff, st->dax_gpa + roff, rlen,
                                    HV_MEMORY_READ | HV_MEMORY_EXEC) == HV_SUCCESS);
                    if (!rm) ok = false;
                }
                st->dax_exts[rs] = (dax_extent_t){ roff, rlen, true, rm };
            } else {
                (void)mmap(st->dax_hva + roff, (size_t)rlen, PROT_READ, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0);
                ok = false;
            }
        }
    }
    if (mmap(st->dax_hva + moffset, (size_t)alen, PROT_READ, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0) == MAP_FAILED)
        ok = false;
    return ok;
}

void vphone_pci_int_fs_sync_dax(vphone_pci_dev_t *dev) {
    if (!dev || dev->kind != DEV_KIND_FS || !dev->u.fs.state) return;
    struct vphone_pci_fs_state *st = dev->u.fs.state;
    pthread_mutex_lock(&dev->lock);
    bool mem_en = (dev->pci_cmd & PCI_CMD_MEMORY) != 0U;
    uint64_t gpa = (uint64_t)(dev->bar[2] & ~0xfU), bsz = (uint64_t)dev->bar_size[2];
    pthread_mutex_unlock(&dev->lock);

    bool valid_ipa = mem_en && bsz == BAR2_DAX_SIZE && !(gpa & (VPHONE_PAGE_SZ - 1ULL)) &&
                     gpa >= VPHONE_PCIE_MMIO_BASE && gpa <= (VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE) - BAR2_DAX_SIZE;
    if (valid_ipa && dev->bus) {
        uint64_t dax_end = gpa + BAR2_DAX_SIZE;
        for (uint32_t s = 0; s < MAX_PCI_SLOTS && valid_ipa; s++) {
            vphone_pci_dev_t *sd = &dev->bus->slots[s];
            if (!sd->attached) continue;
            pthread_mutex_lock(&sd->lock);
            uint64_t b0 = (uint64_t)(sd->bar[0] & ~0xfU), s0 = sd->bar_size[0] ? (uint64_t)sd->bar_size[0] : (uint64_t)BAR0_SIZE;
            uint64_t b1 = (uint64_t)(sd->bar[1] & ~0xfU), s1 = sd->bar_size[1] ? (uint64_t)sd->bar_size[1] : (uint64_t)BAR1_SIZE;
            pthread_mutex_unlock(&sd->lock);
            if ((b0 < dax_end && gpa < b0 + s0) || (b1 < dax_end && gpa < b1 + s1)) valid_ipa = false;
        }
    }

    pthread_mutex_lock(&st->dax_lock);
    if (st->dax_hva) {
        if (st->dax_mapped && (!valid_ipa || st->dax_gpa != gpa)) {
            dax_unmap_all_extents_locked(st, false);
            st->dax_mapped = false; st->dax_gpa = 0ULL;
        }
        if (valid_ipa && !st->dax_mapped) {
            st->dax_gpa = gpa;
            bool map_ok = true;
            for (uint32_t i = 0; i < DAX_MAX_EXTENTS; i++) {
                if (!st->dax_exts[i].active) continue;
                if (hv_vm_map(st->dax_hva + st->dax_exts[i].off, gpa + st->dax_exts[i].off,
                              st->dax_exts[i].len, HV_MEMORY_READ | HV_MEMORY_EXEC) != HV_SUCCESS) {
                    map_ok = false; dax_unmap_all_extents_locked(st, false); st->dax_gpa = 0ULL; break;
                }
                st->dax_exts[i].mapped = true;
            }
            if (map_ok) st->dax_mapped = true;
        }
    }
    pthread_mutex_unlock(&st->dax_lock);
}

/* ---- FUSE Protocol Helpers & Handlers ---- */

static uint32_t write_fuse_reply(const vq_chain_t *ch, uint64_t unique, int32_t err, const void *payload, uint32_t plen) {
    uint32_t body = (err == 0 && payload) ? plen : 0U;
    struct fuse_out_header oh = { (uint32_t)sizeof(oh) + body, err, unique };
    uint32_t w = vphone_pci_int_iov_copy(ch->w, ch->nw, 0U, &oh, (uint32_t)sizeof(oh), true);
    if (body > 0U) w += vphone_pci_int_iov_copy(ch->w, ch->nw, (uint32_t)sizeof(oh), (void *)(uintptr_t)payload, body, true);
    return w;
}

static bool vq_read_arg(const vq_chain_t *ch, void *dst, uint32_t sz) {
    if (ch->r_bytes < (uint32_t)sizeof(struct fuse_in_header) + sz) return false;
    vphone_pci_int_iov_copy(ch->r, ch->nr, (uint32_t)sizeof(struct fuse_in_header), dst, sz, false);
    return true;
}

static int dup_handle_fd(struct vphone_pci_fs_state *st, uint64_t fh, bool expect_dir, int32_t *out_err) {
    int fd = -1;
    pthread_mutex_lock(&st->fs_lock);
    if (fh >= 1ULL && fh <= FS_MAX_HANDLES && st->handles[fh - 1ULL].in_use &&
        st->handles[fh - 1ULL].fd >= 0 && st->handles[fh - 1ULL].is_dir == expect_dir) {
        fd = fcntl(st->handles[fh - 1ULL].fd, F_DUPFD_CLOEXEC, 0);
    }
    pthread_mutex_unlock(&st->fs_lock);
    *out_err = (fd >= 0) ? 0 : -FUSE_ERR_EBADF;
    return fd;
}

static uint32_t handle_readdir_common(struct vphone_pci_fs_state *st, const struct fuse_in_header *hdr,
                                      const vq_chain_t *ch, bool plus) {
    struct fuse_read_in rin = {0};
    if (!vq_read_arg(ch, &rin, (uint32_t)sizeof(rin)) || ch->w_bytes <= sizeof(struct fuse_out_header))
        return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_EINVAL, NULL, 0U);
    int32_t ferr = 0; int dfd = dup_handle_fd(st, rin.fh, true, &ferr);
    if (dfd < 0) return write_fuse_reply(ch, hdr->unique, ferr, NULL, 0U);

    char dir_rel[PATH_MAX];
    uint64_t self_ino = FUSE_ROOT_ID, parent_ino = FUSE_ROOT_ID;
    bool need_parent_stat = false;
    pthread_mutex_lock(&st->fs_lock);
    fs_inode_t *dir_nd = find_inode_locked(st, hdr->nodeid);
    if (dir_nd && dir_nd->rel_path) {
        snprintf(dir_rel, sizeof(dir_rel), "%s", dir_nd->rel_path);
        uint64_t parent_id = dir_nd->parent_id ? dir_nd->parent_id : FUSE_ROOT_ID;
        self_ino = (hdr->nodeid == FUSE_ROOT_ID) ? FUSE_ROOT_ID : fs_pseudonymize_ino(st, dir_nd->dev, dir_nd->ino);
        if (parent_id != FUSE_ROOT_ID) {
            fs_inode_t *parent_nd = find_inode_locked(st, parent_id);
            if (parent_nd) parent_ino = fs_pseudonymize_ino(st, parent_nd->dev, parent_nd->ino);
            else need_parent_stat = true;
        }
    } else dir_rel[0] = '\0';
    pthread_mutex_unlock(&st->fs_lock);
    if (need_parent_stat) {
        struct stat pst;
        if (fstatat(dfd, "..", &pst, AT_SYMLINK_NOFOLLOW) == 0) {
            parent_ino = fs_pseudonymize_ino(st, pst.st_dev, pst.st_ino);
        }
    }

    DIR *dirp = fdopendir(dfd);
    if (!dirp) { int err = errno; close(dfd); return write_fuse_reply(ch, hdr->unique, darwin_to_fuse_err(err), NULL, 0U); }
    rewinddir(dirp);
    uint32_t max_out = rin.size, cap = ch->w_bytes - (uint32_t)sizeof(struct fuse_out_header);
    if (max_out > cap) max_out = cap;
    if (max_out > FS_MAX_IO_SZ) max_out = FS_MAX_IO_SZ;
    uint8_t *buf = (max_out > 0U) ? calloc(1U, max_out) : NULL;
    if (max_out > 0U && !buf) { closedir(dirp); return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_ENOMEM, NULL, 0U); }

    int iter_dfd = dirfd(dirp);
    uint32_t used = 0U; uint64_t idx = 0ULL; struct dirent *de = NULL;
    while ((de = readdir(dirp)) != NULL) {
        uint64_t cur_idx = idx++;
        if (cur_idx < rin.offset) continue;
        size_t nlen = strlen(de->d_name), hdr_sz = plus ? sizeof(struct fuse_direntplus) : sizeof(struct fuse_dirent), rec_sz = (hdr_sz + nlen + 7U) & ~7U;
        if (used + rec_sz > max_out) break;
        struct fuse_entry_out eout = {0};
        uint64_t ino_val = 0ULL; uint32_t dtype = (uint32_t)de->d_type;
        if (!strcmp(de->d_name, ".") || !strcmp(de->d_name, "..")) {
            if (dtype == DT_UNKNOWN) dtype = DT_DIR;
            ino_val = (!strcmp(de->d_name, ".")) ? self_ino : parent_ino;
        } else {
            uint64_t cnid = 0ULL; struct stat cst;
            if (resolve_child_at_dirfd(st, hdr->nodeid, iter_dfd, dir_rel, de->d_name, plus, &cnid, &cst) != 0) continue;
            ino_val = fs_pseudonymize_ino(st, cst.st_dev, cst.st_ino);
            if (dtype == DT_UNKNOWN) dtype = (uint32_t)IFTODT(cst.st_mode);
            if (plus) { eout.nodeid = cnid; eout.entry_valid = 60ULL; eout.attr_valid = 60ULL; fill_fuse_attr(st, &cst, false, &eout.attr); }
        }
        struct fuse_dirent dhdr = { ino_val, cur_idx + 1ULL, (uint32_t)nlen, dtype };
        if (plus) { memcpy(buf + used, &eout, sizeof(eout)); memcpy(buf + used + sizeof(eout), &dhdr, sizeof(dhdr)); }
        else memcpy(buf + used, &dhdr, sizeof(dhdr));
        memcpy(buf + used + hdr_sz, de->d_name, nlen);
        used += (uint32_t)rec_sz;
    }
    closedir(dirp);
    uint32_t w = write_fuse_reply(ch, hdr->unique, 0, buf, used);
    free(buf); return w;
}

static uint32_t handle_setupmapping(struct vphone_pci_fs_state *st, const struct fuse_in_header *hdr, const vq_chain_t *ch) {
    struct fuse_setupmapping_in sin = {0};
    if (!vq_read_arg(ch, &sin, (uint32_t)sizeof(sin))) return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_EINVAL, NULL, 0U);
    if (sin.flags & FUSE_SETUPMAPPING_FLAG_WRITE) return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_EROFS, NULL, 0U);
    uint64_t aligned_len = fs_align_page(sin.len);
    if (!sin.len || (sin.moffset & (VPHONE_PAGE_SZ - 1ULL)) || (sin.foffset & (VPHONE_PAGE_SZ - 1ULL)) ||
        sin.foffset > (uint64_t)INT64_MAX || aligned_len < sin.len ||
        sin.moffset > BAR2_DAX_SIZE || aligned_len > BAR2_DAX_SIZE - sin.moffset) {
        return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_EINVAL, NULL, 0U);
    }

    int32_t ferr = 0; int fd = -1;
    if (sin.fh != 0ULL && sin.fh != ~0ULL) {
        fd = dup_handle_fd(st, sin.fh, false, &ferr);
        if (fd < 0) return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_EBADF, NULL, 0U);
    } else {
        fd = open_node_nofollow_fd(st, hdr->nodeid, 0, &ferr);
        if (fd < 0) return write_fuse_reply(ch, hdr->unique, ferr, NULL, 0U);
    }
    struct stat fst;
    if (fstat(fd, &fst) != 0) { int32_t e = darwin_to_fuse_err(errno); close(fd); return write_fuse_reply(ch, hdr->unique, e, NULL, 0U); }
    if (!S_ISREG(fst.st_mode)) { close(fd); return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_EINVAL, NULL, 0U); }

    uint64_t fsize = (fst.st_size > 0) ? (uint64_t)fst.st_size : 0ULL, file_map_len = 0ULL;
    if (sin.foffset < fsize) {
        uint64_t avail = fs_align_page(fsize - sin.foffset);
        file_map_len = (avail < aligned_len) ? avail : aligned_len;
    }
    if (file_map_len > (uint64_t)INT64_MAX - sin.foffset) { close(fd); return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_EINVAL, NULL, 0U); }

    pthread_mutex_lock(&st->dax_lock);
    if (!st->dax_hva || !dax_clear_range_locked(st, sin.moffset, aligned_len)) {
        pthread_mutex_unlock(&st->dax_lock); close(fd);
        return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_EIO, NULL, 0U);
    }
    int eslot = dax_alloc_ext_slot_locked(st);
    if (eslot < 0) {
        pthread_mutex_unlock(&st->dax_lock); close(fd);
        return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_ENOMEM, NULL, 0U);
    }
    bool mmap_ok = (!file_map_len || mmap(st->dax_hva + sin.moffset, (size_t)file_map_len, PROT_READ, MAP_FIXED | MAP_PRIVATE, fd, (off_t)sin.foffset) != MAP_FAILED) &&
                   (file_map_len >= aligned_len || mmap(st->dax_hva + sin.moffset + file_map_len, (size_t)(aligned_len - file_map_len), PROT_READ, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0) != MAP_FAILED);
    if (!mmap_ok) {
        (void)dax_clear_range_locked(st, sin.moffset, aligned_len);
        pthread_mutex_unlock(&st->dax_lock); close(fd);
        return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_EIO, NULL, 0U);
    }
    bool stage2_mapped = false;
    if (st->dax_mapped) {
        if (hv_vm_map(st->dax_hva + sin.moffset, st->dax_gpa + sin.moffset, aligned_len,
                      HV_MEMORY_READ | HV_MEMORY_EXEC) != HV_SUCCESS) {
            (void)dax_clear_range_locked(st, sin.moffset, aligned_len);
            pthread_mutex_unlock(&st->dax_lock); close(fd);
            return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_EIO, NULL, 0U);
        }
        stage2_mapped = true;
    }
    st->dax_exts[eslot] = (dax_extent_t){ sin.moffset, aligned_len, true, stage2_mapped };
    pthread_mutex_unlock(&st->dax_lock); close(fd);
    return write_fuse_reply(ch, hdr->unique, 0, NULL, 0U);
}

static uint32_t handle_removemapping(struct vphone_pci_fs_state *st, const struct fuse_in_header *hdr, const vq_chain_t *ch) {
    struct fuse_removemapping_in rmin = {0};
    uint32_t off = (uint32_t)(sizeof(*hdr) + sizeof(rmin));
    if (!vq_read_arg(ch, &rmin, (uint32_t)sizeof(rmin)) || rmin.count > 4096U ||
        ch->r_bytes < off + rmin.count * (uint32_t)sizeof(struct fuse_removemapping_one)) {
        return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_EINVAL, NULL, 0U);
    }
    int32_t err = 0;
    for (uint32_t i = 0; i < rmin.count; i++) {
        struct fuse_removemapping_one one = {0};
        vphone_pci_int_iov_copy(ch->r, ch->nr, off + i * (uint32_t)sizeof(one), &one, (uint32_t)sizeof(one), false);
        if (!one.len || (one.moffset & (VPHONE_PAGE_SZ - 1ULL)) || one.moffset >= BAR2_DAX_SIZE) continue;
        uint64_t alen = fs_align_page(one.len);
        if (alen < one.len || alen > BAR2_DAX_SIZE - one.moffset) alen = BAR2_DAX_SIZE - one.moffset;
        pthread_mutex_lock(&st->dax_lock);
        if (!dax_clear_range_locked(st, one.moffset, alen)) err = -FUSE_ERR_EIO;
        pthread_mutex_unlock(&st->dax_lock);
    }
    return write_fuse_reply(ch, hdr->unique, err, NULL, 0U);
}

static bool dispatch_fuse_request(struct vphone_pci_fs_state *st, const vq_chain_t *ch, uint32_t *out_wlen) {
    *out_wlen = 0U;
    struct fuse_in_header hdr = {0};
    if (ch->r_bytes < sizeof(hdr)) return false;
    vphone_pci_int_iov_copy(ch->r, ch->nr, 0U, &hdr, (uint32_t)sizeof(hdr), false);
    if (hdr.opcode == FUSE_FORGET) {
        struct fuse_forget_in fin = {0};
        if (vq_read_arg(ch, &fin, (uint32_t)sizeof(fin))) {
            pthread_mutex_lock(&st->fs_lock); forget_inode_locked(st, hdr.nodeid, fin.nlookup); pthread_mutex_unlock(&st->fs_lock);
        }
        return true;
    }
    if (hdr.opcode == FUSE_BATCH_FORGET) {
        struct fuse_batch_forget_in bfin = {0};
        uint32_t off = (uint32_t)(sizeof(hdr) + sizeof(bfin));
        if (vq_read_arg(ch, &bfin, (uint32_t)sizeof(bfin)) && bfin.count <= (ch->r_bytes - off) / (uint32_t)sizeof(struct fuse_forget_one)) {
            pthread_mutex_lock(&st->fs_lock);
            for (uint32_t i = 0; i < bfin.count; i++) {
                struct fuse_forget_one one = {0};
                vphone_pci_int_iov_copy(ch->r, ch->nr, off + i * (uint32_t)sizeof(one), &one, (uint32_t)sizeof(one), false);
                forget_inode_locked(st, one.nodeid, one.nlookup);
            }
            pthread_mutex_unlock(&st->fs_lock);
        }
        return true;
    }
    if (ch->w_bytes < sizeof(struct fuse_out_header)) return false;

    switch (hdr.opcode) {
    case FUSE_SETATTR: case FUSE_SYMLINK: case FUSE_MKNOD: case FUSE_MKDIR: case FUSE_UNLINK:
    case FUSE_RMDIR: case FUSE_RENAME: case FUSE_LINK: case FUSE_WRITE: case FUSE_SETXATTR:
    case FUSE_REMOVEXATTR: case FUSE_CREATE: case FUSE_FALLOCATE: case FUSE_RENAME2: case FUSE_COPY_FILE_RANGE:
        *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_EROFS, NULL, 0U); return true;
    case FUSE_INIT: {
        struct fuse_init_in iin = {0};
        if (!vq_read_arg(ch, &iin, (uint32_t)sizeof(iin))) { *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_EINVAL, NULL, 0U); return true; }
        if (iin.major < 7U) { *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_EIO, NULL, 0U); return true; }
        struct fuse_init_out iout = {
            FUSE_KERNEL_VERSION, FUSE_KERNEL_MINOR_VERSION,
            (iin.max_readahead < FS_MAX_IO_SZ) ? iin.max_readahead : FS_MAX_IO_SZ,
            iin.flags & FUSE_INIT_FLAGS_SUP, 16U, 12U, FS_MAX_IO_SZ, 1U, 256U, 14U, {0}
        };
        *out_wlen = write_fuse_reply(ch, hdr.unique, 0, &iout, (uint32_t)sizeof(iout)); return true;
    }
    case FUSE_DESTROY:
        vphone_pci_int_fs_on_reset(st->dev); *out_wlen = write_fuse_reply(ch, hdr.unique, 0, NULL, 0U); return true;
    case FUSE_LOOKUP: {
        uint32_t nbytes = ch->r_bytes - (uint32_t)sizeof(hdr);
        if (!nbytes || nbytes >= PATH_MAX) { *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_ENAMETOOLONG, NULL, 0U); return true; }
        char name[PATH_MAX]; vphone_pci_int_iov_copy(ch->r, ch->nr, (uint32_t)sizeof(hdr), name, nbytes, false); name[nbytes] = '\0';
        size_t slen = strlen(name);
        if (slen != nbytes && slen + 1U != nbytes) { *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_EINVAL, NULL, 0U); return true; }
        uint64_t nid = 0ULL; struct stat lst;
        int32_t rc = resolve_child(st, hdr.nodeid, name, &nid, &lst);
        if (rc != 0) { *out_wlen = write_fuse_reply(ch, hdr.unique, rc, NULL, 0U); return true; }
        struct fuse_entry_out eo = { .nodeid = nid, .entry_valid = 60ULL, .attr_valid = 60ULL };
        fill_fuse_attr(st, &lst, false, &eo.attr);
        *out_wlen = write_fuse_reply(ch, hdr.unique, 0, &eo, (uint32_t)sizeof(eo)); return true;
    }
    case FUSE_GETATTR: {
        struct fuse_getattr_in gin = {0}; (void)vq_read_arg(ch, &gin, (uint32_t)sizeof(gin));
        struct stat lst; bool have_st = false;
        if ((gin.getattr_flags & 1U) && gin.fh >= 1ULL && gin.fh <= FS_MAX_HANDLES) {
            pthread_mutex_lock(&st->fs_lock);
            fs_handle_t *h = &st->handles[gin.fh - 1ULL];
            if (h->in_use && h->fd >= 0 && fstat(h->fd, &lst) == 0) have_st = true;
            pthread_mutex_unlock(&st->fs_lock);
        }
        if (!have_st) {
            int pfd = -1; char leaf_buf[NAME_MAX + 1]; const char *leaf = NULL;
            int32_t prc = open_parent_and_leaf(st, hdr.nodeid, &pfd, leaf_buf, &leaf, NULL);
            if (prc != 0) { *out_wlen = write_fuse_reply(ch, hdr.unique, prc, NULL, 0U); return true; }
            int src = leaf ? fstatat(pfd, leaf, &lst, AT_SYMLINK_NOFOLLOW) : fstat(pfd, &lst);
            int serr = errno; close(pfd);
            if (src != 0) { *out_wlen = write_fuse_reply(ch, hdr.unique, darwin_to_fuse_err(serr), NULL, 0U); return true; }
        }
        struct fuse_attr_out ao = { .attr_valid = 60ULL };
        fill_fuse_attr(st, &lst, hdr.nodeid == FUSE_ROOT_ID, &ao.attr);
        *out_wlen = write_fuse_reply(ch, hdr.unique, 0, &ao, (uint32_t)sizeof(ao)); return true;
    }
    case FUSE_READLINK: {
        int pfd = -1; char leaf_buf[NAME_MAX + 1], parent_rel[PATH_MAX], target[PATH_MAX]; const char *leaf = NULL;
        int32_t prc = open_parent_and_leaf(st, hdr.nodeid, &pfd, leaf_buf, &leaf, parent_rel);
        if (prc != 0) { *out_wlen = write_fuse_reply(ch, hdr.unique, prc, NULL, 0U); return true; }
        if (!leaf) { close(pfd); *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_EINVAL, NULL, 0U); return true; }
        ssize_t r = readlinkat(pfd, leaf, target, sizeof(target) - 1U);
        int rerr = errno; close(pfd);
        if (r < 0) { *out_wlen = write_fuse_reply(ch, hdr.unique, darwin_to_fuse_err(rerr), NULL, 0U); return true; }
        target[r] = '\0';
        if (!symlink_target_in_sandbox(parent_rel, target)) { *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_EACCES, NULL, 0U); return true; }
        *out_wlen = write_fuse_reply(ch, hdr.unique, 0, target, (uint32_t)r); return true;
    }
    case FUSE_OPEN: case FUSE_OPENDIR: {
        bool is_dir = (hdr.opcode == FUSE_OPENDIR);
        struct fuse_open_in oin = {0}; (void)vq_read_arg(ch, &oin, (uint32_t)sizeof(oin));
        const uint32_t wr_mask = 3U | 0x40U | 0x200U | 0x400U | (uint32_t)O_CREAT | (uint32_t)O_TRUNC | (uint32_t)O_APPEND;
        if (oin.flags & wr_mask) { *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_EROFS, NULL, 0U); return true; }
        int32_t ferr = 0; int fd = open_node_nofollow_fd(st, hdr.nodeid, is_dir ? O_DIRECTORY : 0, &ferr);
        if (fd < 0) { *out_wlen = write_fuse_reply(ch, hdr.unique, ferr, NULL, 0U); return true; }
        uint64_t fh = 0ULL;
        pthread_mutex_lock(&st->fs_lock);
        for (uint32_t i = 0; i < FS_MAX_HANDLES; i++) if (!st->handles[i].in_use) { st->handles[i] = (fs_handle_t){ true, is_dir, fd, hdr.nodeid }; fh = (uint64_t)i + 1ULL; break; }
        pthread_mutex_unlock(&st->fs_lock);
        if (!fh) { close(fd); *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_EMFILE, NULL, 0U); return true; }
        struct fuse_open_out oout = { fh, is_dir ? 0U : FOPEN_KEEP_CACHE, 0U };
        *out_wlen = write_fuse_reply(ch, hdr.unique, 0, &oout, (uint32_t)sizeof(oout)); return true;
    }
    case FUSE_READ: {
        struct fuse_read_in rin = {0};
        if (!vq_read_arg(ch, &rin, (uint32_t)sizeof(rin)) || rin.offset > (uint64_t)INT64_MAX) {
            *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_EINVAL, NULL, 0U); return true;
        }
        int32_t ferr = 0; int fd = dup_handle_fd(st, rin.fh, false, &ferr);
        if (fd < 0) { *out_wlen = write_fuse_reply(ch, hdr.unique, ferr, NULL, 0U); return true; }
        uint32_t hdr_sz = (uint32_t)sizeof(struct fuse_out_header);
        uint32_t want = rin.size, cap = ch->w_bytes - hdr_sz;
        if (want > cap) want = cap;
        if (want > FS_MAX_IO_SZ) want = FS_MAX_IO_SZ;
        if ((uint64_t)want > (uint64_t)INT64_MAX - rin.offset) want = (uint32_t)((uint64_t)INT64_MAX - rin.offset);
        struct iovec iovs[VIRTIO_MAX_IOV];
        int niov = 0;
        uint32_t skip = hdr_sz, rem = want;
        for (uint32_t i = 0; i < ch->nw && rem > 0U && niov < VIRTIO_MAX_IOV; i++) {
            uint32_t slen = ch->w[i].len;
            if (skip >= slen) { skip -= slen; continue; }
            uint32_t take = slen - skip;
            if (take > rem) take = rem;
            iovs[niov].iov_base = ch->w[i].base + skip;
            iovs[niov].iov_len = take;
            niov++;
            rem -= take;
            skip = 0U;
        }
        size_t got = 0U; int read_err = 0;
        int cur_iov = 0;
        while (cur_iov < niov) {
            ssize_t r = preadv(fd, iovs + cur_iov, niov - cur_iov, (off_t)(rin.offset + got));
            if (r < 0) { if (errno == EINTR) continue; read_err = errno; break; }
            if (r == 0) break;
            size_t adv = (size_t)r;
            got += adv;
            while (cur_iov < niov && adv > 0U) {
                if (adv >= iovs[cur_iov].iov_len) {
                    adv -= iovs[cur_iov].iov_len;
                    cur_iov++;
                } else {
                    iovs[cur_iov].iov_base = (uint8_t *)iovs[cur_iov].iov_base + adv;
                    iovs[cur_iov].iov_len -= adv;
                    adv = 0U;
                }
            }
        }
        close(fd);
        if (read_err) {
            *out_wlen = write_fuse_reply(ch, hdr.unique, darwin_to_fuse_err(read_err), NULL, 0U);
        } else {
            struct fuse_out_header oh = { hdr_sz + (uint32_t)got, 0, hdr.unique };
            (void)vphone_pci_int_iov_copy(ch->w, ch->nw, 0U, &oh, hdr_sz, true);
            *out_wlen = hdr_sz + (uint32_t)got;
        }
        return true;
    }
    case FUSE_READDIR:     *out_wlen = handle_readdir_common(st, &hdr, ch, false); return true;
    case FUSE_READDIRPLUS: *out_wlen = handle_readdir_common(st, &hdr, ch, true);  return true;
    case FUSE_RELEASE: case FUSE_RELEASEDIR: {
        bool want_dir = (hdr.opcode == FUSE_RELEASEDIR);
        struct fuse_release_in relin = {0};
        if (!vq_read_arg(ch, &relin, (uint32_t)sizeof(relin))) { *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_EINVAL, NULL, 0U); return true; }
        int close_fd = -1; int32_t rerr = -FUSE_ERR_EBADF;
        pthread_mutex_lock(&st->fs_lock);
        if (relin.fh >= 1ULL && relin.fh <= FS_MAX_HANDLES) {
            fs_handle_t *h = &st->handles[relin.fh - 1ULL];
            if (h->in_use && h->is_dir == want_dir) { close_fd = h->fd; *h = (fs_handle_t){ .fd = -1 }; rerr = 0; }
        }
        pthread_mutex_unlock(&st->fs_lock);
        if (close_fd >= 0) close(close_fd);
        *out_wlen = write_fuse_reply(ch, hdr.unique, rerr, NULL, 0U); return true;
    }
    case FUSE_FLUSH: case FUSE_FSYNC: case FUSE_FSYNCDIR: case FUSE_INTERRUPT:
        *out_wlen = write_fuse_reply(ch, hdr.unique, 0, NULL, 0U); return true;
    case FUSE_STATFS: {
        if (st->root_fd < 0) {
            *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_EIO, NULL, 0U);
            return true;
        }
        /* Return neutral read-only virtual share stats; never expose host volume size or inode count. */
        struct fuse_kstatfs ks = {
            .blocks = 0ULL, .bfree = 0ULL, .bavail = 0ULL,
            .files = 0ULL, .ffree = 0ULL,
            .bsize = 4096U, .namelen = 255U, .frsize = 4096U,
        };
        *out_wlen = write_fuse_reply(ch, hdr.unique, 0, &ks, (uint32_t)sizeof(ks)); return true;
    }
    case FUSE_ACCESS: {
        struct fuse_access_in ain = {0}; (void)vq_read_arg(ch, &ain, (uint32_t)sizeof(ain));
        if (ain.mask & 2U) { *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_EROFS, NULL, 0U); return true; }
        int pfd = -1; char leaf_buf[NAME_MAX + 1]; const char *leaf = NULL;
        int32_t prc = open_parent_and_leaf(st, hdr.nodeid, &pfd, leaf_buf, &leaf, NULL);
        if (prc != 0) { *out_wlen = write_fuse_reply(ch, hdr.unique, prc, NULL, 0U); return true; }
        int rc = faccessat(pfd, leaf ? leaf : ".", F_OK | ((ain.mask & 4U) ? R_OK : 0) | ((ain.mask & 1U) ? X_OK : 0), AT_SYMLINK_NOFOLLOW);
        int err = errno; close(pfd);
        *out_wlen = write_fuse_reply(ch, hdr.unique, (rc == 0) ? 0 : darwin_to_fuse_err(err), NULL, 0U); return true;
    }
    case FUSE_GETXATTR: case FUSE_LISTXATTR:
        /* Disable host xattr passthrough (no_xattr) to block macOS download/quarantine/provenance leaks. */
        *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_ENOSYS, NULL, 0U); return true;
    case FUSE_SETUPMAPPING:  *out_wlen = handle_setupmapping(st, &hdr, ch);  return true;
    case FUSE_REMOVEMAPPING: *out_wlen = handle_removemapping(st, &hdr, ch); return true;
    default: *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_ENOSYS, NULL, 0U); return true;
    }
}

/* ---- Worker Thread & Lifecycle ---- */

static void *fs_worker_main(void *arg) {
    struct vphone_pci_fs_state *st = (struct vphone_pci_fs_state *)arg;
    for (;;) {
        vphone_pci_worker_quiesce_point(st->dev->bus);
        bool did_work = false;
        for (uint16_t qid = 0U; qid < 2U; qid++) {
            uint16_t head = 0U; vphone_vq_chain_t ch;
            while (vphone_vq_pop(st->dev, qid, &head, &ch)) {
                did_work = true; uint32_t wlen = 0U;
                (void)dispatch_fuse_request(st, &ch, &wlen);
                vphone_vq_complete(st->dev, qid, head, wlen);
            }
        }
        if (did_work) continue;
        pthread_mutex_lock(&st->wake_lock);
        atomic_store_explicit(&st->sleeping, 1U, memory_order_seq_cst);
        while (!st->stop && !atomic_exchange_explicit(&st->kicked, 0U, memory_order_seq_cst) &&
               !vphone_vq_has_avail(st->dev, 0U) && !vphone_vq_has_avail(st->dev, 1U))
            pthread_cond_wait(&st->wake_cv, &st->wake_lock);
        atomic_store_explicit(&st->sleeping, 0U, memory_order_seq_cst);
        bool stop = st->stop;
        pthread_mutex_unlock(&st->wake_lock);
        if (stop) break;
    }
    return NULL;
}

void vphone_pci_int_fs_wakeup_worker(vphone_pci_dev_t *dev) {
    if (!dev || dev->kind != DEV_KIND_FS || !dev->u.fs.state) return;
    struct vphone_pci_fs_state *st = dev->u.fs.state;
    atomic_store_explicit(&st->kicked, 1U, memory_order_seq_cst);
    if (atomic_load_explicit(&st->sleeping, memory_order_seq_cst)) {
        pthread_mutex_lock(&st->wake_lock); pthread_cond_signal(&st->wake_cv); pthread_mutex_unlock(&st->wake_lock);
    }
}

void vphone_pci_int_fs_on_reset(vphone_pci_dev_t *dev) {
    if (!dev || dev->kind != DEV_KIND_FS || !dev->u.fs.state) return;
    struct vphone_pci_fs_state *st = dev->u.fs.state;
    pthread_mutex_lock(&st->fs_lock); fs_clear_handles_and_nonroot_inodes_locked(st); pthread_mutex_unlock(&st->fs_lock);
    pthread_mutex_lock(&st->dax_lock); (void)dax_clear_range_locked(st, 0ULL, BAR2_DAX_SIZE); pthread_mutex_unlock(&st->dax_lock);
}

void vphone_pci_int_fs_destroy(vphone_pci_dev_t *dev) {
    if (!dev || dev->kind != DEV_KIND_FS || !dev->u.fs.state) return;
    struct vphone_pci_fs_state *st = dev->u.fs.state; dev->u.fs.state = NULL;
    pthread_mutex_lock(&st->wake_lock); st->stop = true; pthread_cond_broadcast(&st->wake_cv); pthread_mutex_unlock(&st->wake_lock);
    if (st->thread_running) pthread_join(st->thread, NULL);
    pthread_mutex_lock(&st->fs_lock);
    fs_clear_handles_and_nonroot_inodes_locked(st);
    if (st->inode_cnt > 0U) free(st->inodes[0].rel_path);
    free(st->inodes); st->inodes = NULL; st->inode_cnt = st->inode_cap = 0U;
    free(st->inode_hash); st->inode_hash = NULL;
    if (st->root_fd >= 0) { close(st->root_fd); st->root_fd = -1; }
    pthread_mutex_unlock(&st->fs_lock);
    pthread_mutex_lock(&st->dax_lock);
    dax_unmap_all_extents_locked(st, true);
    st->dax_mapped = false; st->dax_gpa = 0ULL;
    if (st->dax_hva) { munmap(st->dax_hva, BAR2_DAX_SIZE); st->dax_hva = NULL; }
    pthread_mutex_unlock(&st->dax_lock);
    pthread_cond_destroy(&st->wake_cv); pthread_mutex_destroy(&st->wake_lock);
    pthread_mutex_destroy(&st->dax_lock); pthread_mutex_destroy(&st->fs_lock);
    free(st);
}

int vphone_pci_attach_fs(vphone_pci_bus_t *bus, const char *tag, const char *root_path) {
    if (!bus || !root_path || !root_path[0]) return -1;
    const uint8_t slot = VPHONE_PCI_SLOT_FS;
    if (slot >= MAX_PCI_SLOTS || bus->slots[slot].attached) return -1;
    char real_root[PATH_MAX];
    if (realpath(root_path, real_root) == NULL) {
        fprintf(stderr, "[PCI-FS] Invalid VirtIO-fs host directory: %s\n", root_path); return -1;
    }
    int root_fd = open(real_root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    struct stat root_st;
    if (root_fd < 0 || fstat(root_fd, &root_st) != 0 || !S_ISDIR(root_st.st_mode)) {
        if (root_fd >= 0) close(root_fd);
        fprintf(stderr, "[PCI-FS] Invalid VirtIO-fs host directory: %s\n", root_path); return -1;
    }
    struct vphone_pci_fs_state *st = calloc(1U, sizeof(*st));
    if (!st) { close(root_fd); return -1; }
    st->root_fd = root_fd; st->free_head = -1;
    arc4random_buf(&st->ino_salt, sizeof(st->ino_salt));
    pthread_mutex_init(&st->fs_lock, NULL); pthread_mutex_init(&st->dax_lock, NULL);
    pthread_mutex_init(&st->wake_lock, NULL); pthread_cond_init(&st->wake_cv, NULL);
    for (uint32_t i = 0; i < FS_MAX_HANDLES; i++) st->handles[i].fd = -1;
    st->inodes = calloc(256U, sizeof(*st->inodes));
    st->inode_hash = malloc(FS_INODE_HASH_SZ * sizeof(*st->inode_hash));
    char *root_rel = strdup("");
    void *dax = mmap(NULL, BAR2_DAX_SIZE, PROT_READ, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (!st->inodes || !st->inode_hash || !root_rel || dax == MAP_FAILED) {
        if (dax != MAP_FAILED) munmap(dax, BAR2_DAX_SIZE);
        free(root_rel); free(st->inode_hash); free(st->inodes); close(st->root_fd);
        pthread_cond_destroy(&st->wake_cv); pthread_mutex_destroy(&st->wake_lock);
        pthread_mutex_destroy(&st->dax_lock); pthread_mutex_destroy(&st->fs_lock);
        free(st); return -1;
    }
    st->inode_cap = 256U; st->inode_cnt = 1U; st->next_nodeid = 2ULL;
    st->inodes[0] = (fs_inode_t){ FUSE_ROOT_ID, FUSE_ROOT_ID, 1ULL, root_st.st_dev, root_st.st_ino, root_rel, -1 };
    fs_inode_hash_rebuild_locked(st);
    st->dax_hva = (uint8_t *)dax;
    uint32_t bar0 = (uint32_t)(VPHONE_PCIE_MMIO_BASE + (uint64_t)(slot - 1U) * 0x20000ULL);
    vphone_pci_int_dev_init_common(bus, slot, DEV_KIND_FS, VIRTIO_DEV_FS, VIRTIO_SUB_FS, VIRTIO_CLASS_FS,
                                   bar0, bar0 + 0x10000U, VPHONE_GICM_SPI_BASE + (uint32_t)(slot - 1U), 2U, VIRTIO_F_VERSION_1);
    vphone_pci_dev_t *dev = &bus->slots[slot];
    dev->bar[2] = BAR2_DAX_DEFAULT_BASE; dev->bar_size[2] = BAR2_DAX_SIZE;
    const char *use_tag = (tag && tag[0]) ? tag : "shared";
    size_t tlen = strlen(use_tag); if (tlen > sizeof(dev->u.fs.cfg.tag)) tlen = sizeof(dev->u.fs.cfg.tag);
    memcpy(dev->u.fs.cfg.tag, use_tag, tlen); dev->u.fs.cfg.num_request_queues = 1U;
    dev->dev_cfg = &dev->u.fs.cfg; dev->dev_cfg_len = (uint32_t)sizeof(dev->u.fs.cfg);
    st->dev = dev; dev->u.fs.state = st;
    if (pthread_create(&st->thread, NULL, fs_worker_main, st) != 0) {
        vphone_pci_int_fs_destroy(dev); dev->attached = false; pthread_mutex_destroy(&dev->lock); return -1;
    }
    st->thread_running = true;
    return 0;
}
