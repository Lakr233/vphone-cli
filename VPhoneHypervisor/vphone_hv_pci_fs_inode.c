#define _DARWIN_C_SOURCE
#include "vphone_hv_pci_fs_internal.h"

#include <Hypervisor/Hypervisor.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

int32_t vphone_fs_darwin_to_fuse_err(int e) {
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

bool vphone_fs_valid_single_name(const char *s) {
    if (!s || !s[0] || (s[0] == '.' && (!s[1] || (s[1] == '.' && !s[2])))) return false;
    return strchr(s, '/') == NULL;
}

bool vphone_fs_symlink_target_in_sandbox(const char *parent_rel, const char *target) {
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

bool vphone_fs_check_symlink_at(int dir_fd, const char *parent_rel, const char *leaf) {
    char buf[PATH_MAX];
    ssize_t r = readlinkat(dir_fd, leaf, buf, sizeof(buf) - 1U);
    if (r <= 0) return false;
    buf[r] = '\0';
    return vphone_fs_symlink_target_in_sandbox(parent_rel, buf);
}

uint64_t vphone_fs_pseudonymize_ino(const struct vphone_pci_fs_state *st, dev_t dev, ino_t ino) {
    uint64_t x = ((uint64_t)ino ^ st->ino_salt) + 0x9e3779b97f4a7c15ULL;
    x ^= ((uint64_t)(uint32_t)dev * 0xbf58476d1ce4e5b9ULL);
    x = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9ULL;
    x = (x ^ (x >> 27)) * 0x94d049bb133111ebULL;
    x ^= (x >> 31);
    /* Set bit 62 (non-zero, distinct from guest nodeid space 1..FS_MAX_INODES, bit 63 clear). */
    return (x & 0x3fffffffffffffffULL) | (1ULL << 62);
}

void vphone_fs_fill_fuse_attr(const struct vphone_pci_fs_state *st, const struct stat *s,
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
        .ino = is_root ? FUSE_ROOT_ID : vphone_fs_pseudonymize_ino(st, s->st_dev, s->st_ino),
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

void vphone_fs_inode_hash_rebuild_locked(struct vphone_pci_fs_state *st) {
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

void vphone_fs_inode_hash_insert_locked(struct vphone_pci_fs_state *st, uint64_t nodeid, uint32_t slot) {
    if (!st->inode_hash || nodeid == 0ULL) return;
    if (st->inode_hash_tombstones > FS_INODE_HASH_SZ / 4U) {
        vphone_fs_inode_hash_rebuild_locked(st);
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

fs_inode_t *vphone_fs_find_inode_locked(struct vphone_pci_fs_state *st, uint64_t nodeid) {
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

void vphone_fs_forget_inode_locked(struct vphone_pci_fs_state *st, uint64_t nodeid, uint64_t nlookup) {
    if (nodeid <= FUSE_ROOT_ID || nlookup == 0ULL) return;
    fs_inode_t *nd = vphone_fs_find_inode_locked(st, nodeid);
    if (!nd) return;
    if (nlookup >= nd->nlookup) {
        uint32_t idx = (uint32_t)(nd - st->inodes);
        fs_inode_hash_remove_locked(st, nodeid);
        free(nd->rel_path); *nd = (fs_inode_t){ .next_free = st->free_head }; st->free_head = (int32_t)idx;
    } else nd->nlookup -= nlookup;
}

int32_t vphone_fs_open_parent_and_leaf(struct vphone_pci_fs_state *st, uint64_t nodeid, int *out_parent_fd,
                                    char leaf_buf[NAME_MAX + 1], const char **out_leaf, char *parent_rel_out) {
    if (st->root_fd < 0) return -FUSE_ERR_EIO;
    char rel[PATH_MAX];
    pthread_mutex_lock(&st->fs_lock);
    fs_inode_t *nd = vphone_fs_find_inode_locked(st, nodeid);
    bool ok = (nd != NULL && nd->rel_path != NULL);
    if (ok) snprintf(rel, sizeof(rel), "%s", nd->rel_path);
    pthread_mutex_unlock(&st->fs_lock);
    if (!ok) return -FUSE_ERR_ENOENT;
    if (!rel[0]) {
        int dfd = fcntl(st->root_fd, F_DUPFD_CLOEXEC, 0);
        if (dfd < 0) return vphone_fs_darwin_to_fuse_err(errno);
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
        if (!vphone_fs_valid_single_name(p)) { if (cur_fd >= 0) close(cur_fd); return -FUSE_ERR_EINVAL; }
        int nfd = openat(cur_fd >= 0 ? cur_fd : st->root_fd, p, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), err = errno;
        if (cur_fd >= 0) close(cur_fd);
        if (nfd < 0) return vphone_fs_darwin_to_fuse_err(err);
        cur_fd = nfd; p = sl + 1;
    }
    if (!vphone_fs_valid_single_name(p)) { if (cur_fd >= 0) close(cur_fd); return -FUSE_ERR_EINVAL; }
    size_t plen = strlen(p);
    if (plen > NAME_MAX) { if (cur_fd >= 0) close(cur_fd); return -FUSE_ERR_ENAMETOOLONG; }
    if (cur_fd < 0 && (cur_fd = fcntl(st->root_fd, F_DUPFD_CLOEXEC, 0)) < 0) return vphone_fs_darwin_to_fuse_err(errno);
    memcpy(leaf_buf, p, plen + 1U);
    *out_parent_fd = cur_fd; *out_leaf = leaf_buf;
    return 0;
}

int vphone_fs_open_node_nofollow_fd(struct vphone_pci_fs_state *st, uint64_t nodeid, int extra_flags, int32_t *out_ferr) {
    int pfd = -1; char leaf_buf[NAME_MAX + 1]; const char *leaf = NULL;
    int32_t rc = vphone_fs_open_parent_and_leaf(st, nodeid, &pfd, leaf_buf, &leaf, NULL);
    if (rc != 0) { *out_ferr = rc; return -1; }
    if (!leaf) {
        if (!(extra_flags & (O_DIRECTORY | O_SYMLINK))) { close(pfd); *out_ferr = -FUSE_ERR_EISDIR; return -1; }
        int fd = openat(pfd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        int err = errno; close(pfd);
        *out_ferr = (fd >= 0) ? 0 : vphone_fs_darwin_to_fuse_err(err);
        return fd;
    }
    int sym_fl = (extra_flags & O_SYMLINK) ? O_SYMLINK : O_NOFOLLOW;
    int fd = openat(pfd, leaf, O_RDONLY | O_NONBLOCK | O_CLOEXEC | sym_fl | (extra_flags & ~O_SYMLINK));
    int err = errno; close(pfd);
    if (fd < 0) { *out_ferr = vphone_fs_darwin_to_fuse_err(err); return -1; }
    if (!(extra_flags & (O_DIRECTORY | O_SYMLINK))) {
        struct stat fst;
        if (fstat(fd, &fst) != 0) { int ferr = errno; close(fd); *out_ferr = vphone_fs_darwin_to_fuse_err(ferr); return -1; }
        if (S_ISDIR(fst.st_mode)) { close(fd); *out_ferr = -FUSE_ERR_EISDIR; return -1; }
    }
    *out_ferr = 0;
    return fd;
}

int32_t vphone_fs_resolve_child_at_dirfd(struct vphone_pci_fs_state *st, uint64_t parent_id, int dir_fd,
                                      const char *parent_rel, const char *name, bool bump_lookup,
                                      uint64_t *out_nodeid, struct stat *out_st) {
    if (!vphone_fs_valid_single_name(name)) return -FUSE_ERR_EINVAL;
    if (strlen(name) > NAME_MAX) return -FUSE_ERR_ENAMETOOLONG;
    char child_rel[PATH_MAX];
    int rn = (parent_rel && parent_rel[0]) ? snprintf(child_rel, sizeof(child_rel), "%s/%s", parent_rel, name)
                                            : snprintf(child_rel, sizeof(child_rel), "%s", name);
    if (rn <= 0 || (size_t)rn >= sizeof(child_rel)) return -FUSE_ERR_ENAMETOOLONG;

    struct stat lst;
    if (fstatat(dir_fd, name, &lst, AT_SYMLINK_NOFOLLOW) != 0) return vphone_fs_darwin_to_fuse_err(errno);
    if (S_ISLNK(lst.st_mode) && !vphone_fs_check_symlink_at(dir_fd, parent_rel, name)) return -FUSE_ERR_EACCES;

    pthread_mutex_lock(&st->fs_lock);
    if (!vphone_fs_find_inode_locked(st, parent_id)) { pthread_mutex_unlock(&st->fs_lock); return -FUSE_ERR_ENOENT; }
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
    vphone_fs_inode_hash_insert_locked(st, nid, slot);
    *out_nodeid = nid; *out_st = lst;
    pthread_mutex_unlock(&st->fs_lock);
    return 0;
}

int32_t vphone_fs_resolve_child(struct vphone_pci_fs_state *st, uint64_t parent_id, const char *name,
                             uint64_t *out_nodeid, struct stat *out_st) {
    if (!vphone_fs_valid_single_name(name)) return -FUSE_ERR_EINVAL;
    char parent_rel[PATH_MAX];
    pthread_mutex_lock(&st->fs_lock);
    fs_inode_t *parent = vphone_fs_find_inode_locked(st, parent_id);
    bool ok = (parent != NULL && parent->rel_path != NULL);
    if (ok) snprintf(parent_rel, sizeof(parent_rel), "%s", parent->rel_path);
    pthread_mutex_unlock(&st->fs_lock);
    if (!ok) return -FUSE_ERR_ENOENT;
    int32_t ferr = 0;
    int dfd = vphone_fs_open_node_nofollow_fd(st, parent_id, O_DIRECTORY, &ferr);
    if (dfd < 0) return ferr;
    int32_t rc = vphone_fs_resolve_child_at_dirfd(st, parent_id, dfd, parent_rel, name, true, out_nodeid, out_st);
    close(dfd);
    return rc;
}

void vphone_fs_clear_handles_and_nonroot_inodes_locked(struct vphone_pci_fs_state *st) {
    for (uint32_t i = 0; i < FS_MAX_HANDLES; i++) {
        if (st->handles[i].in_use && st->handles[i].fd >= 0) close(st->handles[i].fd);
        st->handles[i] = (fs_handle_t){ .fd = -1 };
    }
    for (uint32_t i = 1; i < st->inode_cnt; i++) { free(st->inodes[i].rel_path); st->inodes[i] = (fs_inode_t){0}; }
    if (st->inode_cnt > 1U) st->inode_cnt = 1U;
    st->free_head = -1;
    vphone_fs_inode_hash_rebuild_locked(st);
}

/* ---- Contiguous-Extent BAR2 DAX Stage-2 Management (stays within AppleHV VMA limits) ---- */

int vphone_fs_dax_alloc_ext_slot_locked(struct vphone_pci_fs_state *st) {
    for (uint32_t i = 0; i < DAX_MAX_EXTENTS; i++) {
        if (!st->dax_exts[i].active) return (int)i;
    }
    return -1;
}

void vphone_fs_dax_unmap_all_extents_locked(struct vphone_pci_fs_state *st, bool clear_active) {
    for (uint32_t i = 0; i < DAX_MAX_EXTENTS; i++) {
        if (st->dax_exts[i].active && st->dax_exts[i].mapped) {
            (void)hv_vm_unmap(st->dax_gpa + st->dax_exts[i].off, st->dax_exts[i].len);
            st->dax_exts[i].mapped = false;
        }
        if (clear_active) st->dax_exts[i] = (dax_extent_t){0};
    }
}

bool vphone_fs_dax_clear_range_locked(struct vphone_pci_fs_state *st, uint64_t moffset, uint64_t alen) {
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
            int rs = st->dax_exts[i].active ? vphone_fs_dax_alloc_ext_slot_locked(st) : (int)i;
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
            vphone_fs_dax_unmap_all_extents_locked(st, false);
            st->dax_mapped = false; st->dax_gpa = 0ULL;
        }
        if (valid_ipa && !st->dax_mapped) {
            st->dax_gpa = gpa;
            bool map_ok = true;
            for (uint32_t i = 0; i < DAX_MAX_EXTENTS; i++) {
                if (!st->dax_exts[i].active) continue;
                if (hv_vm_map(st->dax_hva + st->dax_exts[i].off, gpa + st->dax_exts[i].off,
                              st->dax_exts[i].len, HV_MEMORY_READ | HV_MEMORY_EXEC) != HV_SUCCESS) {
                    map_ok = false; vphone_fs_dax_unmap_all_extents_locked(st, false); st->dax_gpa = 0ULL; break;
                }
                st->dax_exts[i].mapped = true;
            }
            if (map_ok) st->dax_mapped = true;
        }
    }
    pthread_mutex_unlock(&st->dax_lock);
}

