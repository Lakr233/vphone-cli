#ifndef VPHONE_HV_PCI_FS_INTERNAL_H
#define VPHONE_HV_PCI_FS_INTERNAL_H

#include "vphone_hv_pci_internal.h"

#include <limits.h>
#include <sys/stat.h>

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


int32_t vphone_fs_darwin_to_fuse_err(int e);
bool vphone_fs_valid_single_name(const char *s);
bool vphone_fs_symlink_target_in_sandbox(const char *parent_rel, const char *target);
bool vphone_fs_check_symlink_at(int dir_fd, const char *parent_rel, const char *leaf);
uint64_t vphone_fs_pseudonymize_ino(const struct vphone_pci_fs_state *st, dev_t dev, ino_t ino);
void vphone_fs_fill_fuse_attr(const struct vphone_pci_fs_state *st, const struct stat *s,
                              bool is_root, struct fuse_attr *a);
void vphone_fs_inode_hash_rebuild_locked(struct vphone_pci_fs_state *st);
void vphone_fs_inode_hash_insert_locked(struct vphone_pci_fs_state *st, uint64_t nodeid, uint32_t slot);
fs_inode_t *vphone_fs_find_inode_locked(struct vphone_pci_fs_state *st, uint64_t nodeid);
void vphone_fs_forget_inode_locked(struct vphone_pci_fs_state *st, uint64_t nodeid, uint64_t nlookup);
int32_t vphone_fs_open_parent_and_leaf(struct vphone_pci_fs_state *st, uint64_t nodeid, int *out_parent_fd,
                                       char leaf_buf[NAME_MAX + 1], const char **out_leaf,
                                       char *parent_rel_out);
int vphone_fs_open_node_nofollow_fd(struct vphone_pci_fs_state *st, uint64_t nodeid,
                                    int extra_flags, int32_t *out_ferr);
int32_t vphone_fs_resolve_child_at_dirfd(struct vphone_pci_fs_state *st, uint64_t parent_id, int dir_fd,
                                         const char *parent_rel, const char *name, bool bump_lookup,
                                         uint64_t *out_nodeid, struct stat *out_st);
int32_t vphone_fs_resolve_child(struct vphone_pci_fs_state *st, uint64_t parent_id, const char *name,
                                uint64_t *out_nodeid, struct stat *out_st);
void vphone_fs_clear_handles_and_nonroot_inodes_locked(struct vphone_pci_fs_state *st);
int vphone_fs_dax_alloc_ext_slot_locked(struct vphone_pci_fs_state *st);
void vphone_fs_dax_unmap_all_extents_locked(struct vphone_pci_fs_state *st, bool clear_active);
bool vphone_fs_dax_clear_range_locked(struct vphone_pci_fs_state *st, uint64_t moffset, uint64_t alen);

#endif
