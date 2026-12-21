#define _DARWIN_C_SOURCE
#include "vphone_hv_pci_fs_internal.h"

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
    fs_inode_t *dir_nd = vphone_fs_find_inode_locked(st, hdr->nodeid);
    if (dir_nd && dir_nd->rel_path) {
        snprintf(dir_rel, sizeof(dir_rel), "%s", dir_nd->rel_path);
        uint64_t parent_id = dir_nd->parent_id ? dir_nd->parent_id : FUSE_ROOT_ID;
        self_ino = (hdr->nodeid == FUSE_ROOT_ID) ? FUSE_ROOT_ID : vphone_fs_pseudonymize_ino(st, dir_nd->dev, dir_nd->ino);
        if (parent_id != FUSE_ROOT_ID) {
            fs_inode_t *parent_nd = vphone_fs_find_inode_locked(st, parent_id);
            if (parent_nd) parent_ino = vphone_fs_pseudonymize_ino(st, parent_nd->dev, parent_nd->ino);
            else need_parent_stat = true;
        }
    } else dir_rel[0] = '\0';
    pthread_mutex_unlock(&st->fs_lock);
    if (need_parent_stat) {
        struct stat pst;
        if (fstatat(dfd, "..", &pst, AT_SYMLINK_NOFOLLOW) == 0) {
            parent_ino = vphone_fs_pseudonymize_ino(st, pst.st_dev, pst.st_ino);
        }
    }

    DIR *dirp = fdopendir(dfd);
    if (!dirp) { int err = errno; close(dfd); return write_fuse_reply(ch, hdr->unique, vphone_fs_darwin_to_fuse_err(err), NULL, 0U); }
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
            if (vphone_fs_resolve_child_at_dirfd(st, hdr->nodeid, iter_dfd, dir_rel, de->d_name, plus, &cnid, &cst) != 0) continue;
            ino_val = vphone_fs_pseudonymize_ino(st, cst.st_dev, cst.st_ino);
            if (dtype == DT_UNKNOWN) dtype = (uint32_t)IFTODT(cst.st_mode);
            if (plus) { eout.nodeid = cnid; eout.entry_valid = 60ULL; eout.attr_valid = 60ULL; vphone_fs_fill_fuse_attr(st, &cst, false, &eout.attr); }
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
        fd = vphone_fs_open_node_nofollow_fd(st, hdr->nodeid, 0, &ferr);
        if (fd < 0) return write_fuse_reply(ch, hdr->unique, ferr, NULL, 0U);
    }
    struct stat fst;
    if (fstat(fd, &fst) != 0) { int32_t e = vphone_fs_darwin_to_fuse_err(errno); close(fd); return write_fuse_reply(ch, hdr->unique, e, NULL, 0U); }
    if (!S_ISREG(fst.st_mode)) { close(fd); return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_EINVAL, NULL, 0U); }

    uint64_t fsize = (fst.st_size > 0) ? (uint64_t)fst.st_size : 0ULL, file_map_len = 0ULL;
    if (sin.foffset < fsize) {
        uint64_t avail = fs_align_page(fsize - sin.foffset);
        file_map_len = (avail < aligned_len) ? avail : aligned_len;
    }
    if (file_map_len > (uint64_t)INT64_MAX - sin.foffset) { close(fd); return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_EINVAL, NULL, 0U); }

    pthread_mutex_lock(&st->dax_lock);
    if (!st->dax_hva || !vphone_fs_dax_clear_range_locked(st, sin.moffset, aligned_len)) {
        pthread_mutex_unlock(&st->dax_lock); close(fd);
        return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_EIO, NULL, 0U);
    }
    int eslot = vphone_fs_dax_alloc_ext_slot_locked(st);
    if (eslot < 0) {
        pthread_mutex_unlock(&st->dax_lock); close(fd);
        return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_ENOMEM, NULL, 0U);
    }
    bool mmap_ok = (!file_map_len || mmap(st->dax_hva + sin.moffset, (size_t)file_map_len, PROT_READ, MAP_FIXED | MAP_PRIVATE, fd, (off_t)sin.foffset) != MAP_FAILED) &&
                   (file_map_len >= aligned_len || mmap(st->dax_hva + sin.moffset + file_map_len, (size_t)(aligned_len - file_map_len), PROT_READ, MAP_ANON | MAP_PRIVATE | MAP_FIXED, -1, 0) != MAP_FAILED);
    if (!mmap_ok) {
        (void)vphone_fs_dax_clear_range_locked(st, sin.moffset, aligned_len);
        pthread_mutex_unlock(&st->dax_lock); close(fd);
        return write_fuse_reply(ch, hdr->unique, -FUSE_ERR_EIO, NULL, 0U);
    }
    bool stage2_mapped = false;
    if (st->dax_mapped) {
        if (hv_vm_map(st->dax_hva + sin.moffset, st->dax_gpa + sin.moffset, aligned_len,
                      HV_MEMORY_READ | HV_MEMORY_EXEC) != HV_SUCCESS) {
            (void)vphone_fs_dax_clear_range_locked(st, sin.moffset, aligned_len);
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
        if (!vphone_fs_dax_clear_range_locked(st, one.moffset, alen)) err = -FUSE_ERR_EIO;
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
            pthread_mutex_lock(&st->fs_lock); vphone_fs_forget_inode_locked(st, hdr.nodeid, fin.nlookup); pthread_mutex_unlock(&st->fs_lock);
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
                vphone_fs_forget_inode_locked(st, one.nodeid, one.nlookup);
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
        int32_t rc = vphone_fs_resolve_child(st, hdr.nodeid, name, &nid, &lst);
        if (rc != 0) { *out_wlen = write_fuse_reply(ch, hdr.unique, rc, NULL, 0U); return true; }
        struct fuse_entry_out eo = { .nodeid = nid, .entry_valid = 60ULL, .attr_valid = 60ULL };
        vphone_fs_fill_fuse_attr(st, &lst, false, &eo.attr);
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
            int32_t prc = vphone_fs_open_parent_and_leaf(st, hdr.nodeid, &pfd, leaf_buf, &leaf, NULL);
            if (prc != 0) { *out_wlen = write_fuse_reply(ch, hdr.unique, prc, NULL, 0U); return true; }
            int src = leaf ? fstatat(pfd, leaf, &lst, AT_SYMLINK_NOFOLLOW) : fstat(pfd, &lst);
            int serr = errno; close(pfd);
            if (src != 0) { *out_wlen = write_fuse_reply(ch, hdr.unique, vphone_fs_darwin_to_fuse_err(serr), NULL, 0U); return true; }
        }
        struct fuse_attr_out ao = { .attr_valid = 60ULL };
        vphone_fs_fill_fuse_attr(st, &lst, hdr.nodeid == FUSE_ROOT_ID, &ao.attr);
        *out_wlen = write_fuse_reply(ch, hdr.unique, 0, &ao, (uint32_t)sizeof(ao)); return true;
    }
    case FUSE_READLINK: {
        int pfd = -1; char leaf_buf[NAME_MAX + 1], parent_rel[PATH_MAX], target[PATH_MAX]; const char *leaf = NULL;
        int32_t prc = vphone_fs_open_parent_and_leaf(st, hdr.nodeid, &pfd, leaf_buf, &leaf, parent_rel);
        if (prc != 0) { *out_wlen = write_fuse_reply(ch, hdr.unique, prc, NULL, 0U); return true; }
        if (!leaf) { close(pfd); *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_EINVAL, NULL, 0U); return true; }
        ssize_t r = readlinkat(pfd, leaf, target, sizeof(target) - 1U);
        int rerr = errno; close(pfd);
        if (r < 0) { *out_wlen = write_fuse_reply(ch, hdr.unique, vphone_fs_darwin_to_fuse_err(rerr), NULL, 0U); return true; }
        target[r] = '\0';
        if (!vphone_fs_symlink_target_in_sandbox(parent_rel, target)) { *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_EACCES, NULL, 0U); return true; }
        *out_wlen = write_fuse_reply(ch, hdr.unique, 0, target, (uint32_t)r); return true;
    }
    case FUSE_OPEN: case FUSE_OPENDIR: {
        bool is_dir = (hdr.opcode == FUSE_OPENDIR);
        struct fuse_open_in oin = {0}; (void)vq_read_arg(ch, &oin, (uint32_t)sizeof(oin));
        const uint32_t wr_mask = 3U | 0x40U | 0x200U | 0x400U | (uint32_t)O_CREAT | (uint32_t)O_TRUNC | (uint32_t)O_APPEND;
        if (oin.flags & wr_mask) { *out_wlen = write_fuse_reply(ch, hdr.unique, -FUSE_ERR_EROFS, NULL, 0U); return true; }
        int32_t ferr = 0; int fd = vphone_fs_open_node_nofollow_fd(st, hdr.nodeid, is_dir ? O_DIRECTORY : 0, &ferr);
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
            *out_wlen = write_fuse_reply(ch, hdr.unique, vphone_fs_darwin_to_fuse_err(read_err), NULL, 0U);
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
        int32_t prc = vphone_fs_open_parent_and_leaf(st, hdr.nodeid, &pfd, leaf_buf, &leaf, NULL);
        if (prc != 0) { *out_wlen = write_fuse_reply(ch, hdr.unique, prc, NULL, 0U); return true; }
        int rc = faccessat(pfd, leaf ? leaf : ".", F_OK | ((ain.mask & 4U) ? R_OK : 0) | ((ain.mask & 1U) ? X_OK : 0), AT_SYMLINK_NOFOLLOW);
        int err = errno; close(pfd);
        *out_wlen = write_fuse_reply(ch, hdr.unique, (rc == 0) ? 0 : vphone_fs_darwin_to_fuse_err(err), NULL, 0U); return true;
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
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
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
    pthread_mutex_lock(&st->fs_lock); vphone_fs_clear_handles_and_nonroot_inodes_locked(st); pthread_mutex_unlock(&st->fs_lock);
    pthread_mutex_lock(&st->dax_lock); (void)vphone_fs_dax_clear_range_locked(st, 0ULL, BAR2_DAX_SIZE); pthread_mutex_unlock(&st->dax_lock);
}

void vphone_pci_int_fs_destroy(vphone_pci_dev_t *dev) {
    if (!dev || dev->kind != DEV_KIND_FS || !dev->u.fs.state) return;
    struct vphone_pci_fs_state *st = dev->u.fs.state; dev->u.fs.state = NULL;
    pthread_mutex_lock(&st->wake_lock); st->stop = true; pthread_cond_broadcast(&st->wake_cv); pthread_mutex_unlock(&st->wake_lock);
    if (st->thread_running) pthread_join(st->thread, NULL);
    pthread_mutex_lock(&st->fs_lock);
    vphone_fs_clear_handles_and_nonroot_inodes_locked(st);
    if (st->inode_cnt > 0U) free(st->inodes[0].rel_path);
    free(st->inodes); st->inodes = NULL; st->inode_cnt = st->inode_cap = 0U;
    free(st->inode_hash); st->inode_hash = NULL;
    if (st->root_fd >= 0) { close(st->root_fd); st->root_fd = -1; }
    pthread_mutex_unlock(&st->fs_lock);
    pthread_mutex_lock(&st->dax_lock);
    vphone_fs_dax_unmap_all_extents_locked(st, true);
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
    vphone_fs_inode_hash_rebuild_locked(st);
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
