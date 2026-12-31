/*
 * sftp-server: Minimal, self-contained SSH File Transfer Protocol v3
 * (draft-ietf-secsh-filexfer-02) server for the iOS SSH Ramdisk.
 * Communicates over stdin/stdout with zero fork/vfork.
 */

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define SSH_FXP_INIT           1
#define SSH_FXP_VERSION        2
#define SSH_FXP_OPEN           3
#define SSH_FXP_CLOSE          4
#define SSH_FXP_READ           5
#define SSH_FXP_WRITE          6
#define SSH_FXP_LSTAT          7
#define SSH_FXP_FSTAT          8
#define SSH_FXP_SETSTAT        9
#define SSH_FXP_FSETSTAT       10
#define SSH_FXP_OPENDIR        11
#define SSH_FXP_READDIR        12
#define SSH_FXP_REMOVE         13
#define SSH_FXP_MKDIR          14
#define SSH_FXP_RMDIR          15
#define SSH_FXP_REALPATH       16
#define SSH_FXP_STAT           17
#define SSH_FXP_RENAME         18
#define SSH_FXP_READLINK       19
#define SSH_FXP_SYMLINK        20

#define SSH_FXP_STATUS         101
#define SSH_FXP_HANDLE         102
#define SSH_FXP_DATA           103
#define SSH_FXP_NAME           104
#define SSH_FXP_ATTRS          105

#define SSH_FX_OK                0
#define SSH_FX_EOF               1
#define SSH_FX_NO_SUCH_FILE      2
#define SSH_FX_PERMISSION_DENIED 3
#define SSH_FX_FAILURE           4
#define SSH_FX_BAD_MESSAGE       5
#define SSH_FX_OP_UNSUPPORTED    8

#define SSH_FXF_READ   0x00000001U
#define SSH_FXF_WRITE  0x00000002U
#define SSH_FXF_APPEND 0x00000004U
#define SSH_FXF_CREAT  0x00000008U
#define SSH_FXF_TRUNC  0x00000010U
#define SSH_FXF_EXCL   0x00000020U

#define SSH_FILEXFER_ATTR_SIZE        0x00000001U
#define SSH_FILEXFER_ATTR_UIDGID      0x00000002U
#define SSH_FILEXFER_ATTR_PERMISSIONS 0x00000004U
#define SSH_FILEXFER_ATTR_ACMODTIME   0x00000008U

#define MAX_PACKET_SIZE (512 * 1024)
#define MAX_HANDLES     256

typedef struct {
    int in_use;
    int is_dir;
    int fd;
    DIR *dir;
    char *path;
} sftp_handle_t;

static sftp_handle_t g_handles[MAX_HANDLES];

typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
    size_t pos;
} sbuf_t;

static void sbuf_init(sbuf_t *b, size_t cap) {
    b->data = malloc(cap);
    b->len = 0;
    b->cap = b->data ? cap : 0;
    b->pos = 0;
}

static void sbuf_free(sbuf_t *b) {
    free(b->data);
    b->data = NULL;
    b->len = b->cap = b->pos = 0;
}

static bool sbuf_reserve(sbuf_t *b, size_t extra) {
    if (b->len + extra <= b->cap) {
        return true;
    }
    size_t ncap = b->cap ? b->cap * 2 : 1024;
    while (ncap < b->len + extra) {
        ncap *= 2;
    }
    uint8_t *p = realloc(b->data, ncap);
    if (!p) {
        return false;
    }
    b->data = p;
    b->cap = ncap;
    return true;
}

static void sbuf_put_u8(sbuf_t *b, uint8_t v) {
    if (sbuf_reserve(b, 1)) {
        b->data[b->len++] = v;
    }
}

static void sbuf_put_u32(sbuf_t *b, uint32_t v) {
    if (sbuf_reserve(b, 4)) {
        b->data[b->len++] = (uint8_t)((v >> 24) & 0xff);
        b->data[b->len++] = (uint8_t)((v >> 16) & 0xff);
        b->data[b->len++] = (uint8_t)((v >> 8) & 0xff);
        b->data[b->len++] = (uint8_t)(v & 0xff);
    }
}

static void sbuf_put_u64(sbuf_t *b, uint64_t v) {
    sbuf_put_u32(b, (uint32_t)(v >> 32));
    sbuf_put_u32(b, (uint32_t)(v & 0xffffffffU));
}

static void sbuf_put_bytes(sbuf_t *b, const void *p, size_t n) {
    if (n > 0 && sbuf_reserve(b, n)) {
        memcpy(b->data + b->len, p, n);
        b->len += n;
    }
}

static void sbuf_put_str(sbuf_t *b, const char *s) {
    size_t n = strlen(s);
    sbuf_put_u32(b, (uint32_t)n);
    sbuf_put_bytes(b, s, n);
}

static bool sbuf_get_u8(sbuf_t *b, uint8_t *out) {
    if (b->pos + 1 > b->len) return false;
    *out = b->data[b->pos++];
    return true;
}

static bool sbuf_get_u32(sbuf_t *b, uint32_t *out) {
    if (b->pos + 4 > b->len) return false;
    const uint8_t *p = b->data + b->pos;
    *out = ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
    b->pos += 4;
    return true;
}

static bool sbuf_get_u64(sbuf_t *b, uint64_t *out) {
    uint32_t hi, lo;
    if (!sbuf_get_u32(b, &hi) || !sbuf_get_u32(b, &lo)) return false;
    *out = ((uint64_t)hi << 32) | lo;
    return true;
}

static char *sbuf_get_str(sbuf_t *b, uint32_t *out_len) {
    uint32_t n = 0;
    if (!sbuf_get_u32(b, &n) || b->pos + n > b->len) return NULL;
    char *s = malloc((size_t)n + 1);
    if (!s) return NULL;
    if (n > 0) memcpy(s, b->data + b->pos, n);
    s[n] = '\0';
    b->pos += n;
    if (out_len) *out_len = n;
    return s;
}

static bool read_exact(int fd, void *buf, size_t n) {
    uint8_t *p = buf;
    while (n > 0) {
        ssize_t r = read(fd, p, n);
        if (r < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (r == 0) return false;
        p += r;
        n -= (size_t)r;
    }
    return true;
}

static bool write_exact(int fd, const void *buf, size_t n) {
    const uint8_t *p = buf;
    while (n > 0) {
        ssize_t w = write(fd, p, n);
        if (w < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        p += w;
        n -= (size_t)w;
    }
    return true;
}

static void send_packet(const sbuf_t *b) {
    uint8_t hdr[4];
    uint32_t len = (uint32_t)b->len;
    hdr[0] = (uint8_t)((len >> 24) & 0xff);
    hdr[1] = (uint8_t)((len >> 16) & 0xff);
    hdr[2] = (uint8_t)((len >> 8) & 0xff);
    hdr[3] = (uint8_t)(len & 0xff);
    (void)write_exact(STDOUT_FILENO, hdr, 4);
    (void)write_exact(STDOUT_FILENO, b->data, b->len);
}

static uint32_t errno_to_sftp(int err) {
    switch (err) {
        case 0: return SSH_FX_OK;
        case ENOENT:
        case ENOTDIR:
            return SSH_FX_NO_SUCH_FILE;
        case EACCES:
        case EPERM:
        case EROFS:
            return SSH_FX_PERMISSION_DENIED;
        case EOPNOTSUPP:
        case ENOSYS:
            return SSH_FX_OP_UNSUPPORTED;
        default:
            return SSH_FX_FAILURE;
    }
}

static void send_status(uint32_t id, uint32_t code, const char *msg) {
    sbuf_t out;
    sbuf_init(&out, 128);
    sbuf_put_u8(&out, SSH_FXP_STATUS);
    sbuf_put_u32(&out, id);
    sbuf_put_u32(&out, code);
    sbuf_put_str(&out, msg ? msg : "");
    sbuf_put_str(&out, "");
    send_packet(&out);
    sbuf_free(&out);
}

static void put_attrs_from_stat(sbuf_t *out, const struct stat *st) {
    uint32_t flags = SSH_FILEXFER_ATTR_SIZE | SSH_FILEXFER_ATTR_UIDGID |
                     SSH_FILEXFER_ATTR_PERMISSIONS | SSH_FILEXFER_ATTR_ACMODTIME;
    sbuf_put_u32(out, flags);
    sbuf_put_u64(out, (uint64_t)st->st_size);
    sbuf_put_u32(out, (uint32_t)st->st_uid);
    sbuf_put_u32(out, (uint32_t)st->st_gid);
    sbuf_put_u32(out, (uint32_t)st->st_mode);
    sbuf_put_u32(out, (uint32_t)st->st_atime);
    sbuf_put_u32(out, (uint32_t)st->st_mtime);
}

typedef struct {
    uint32_t flags;
    uint64_t size;
    uint32_t uid;
    uint32_t gid;
    uint32_t perm;
    uint32_t atime;
    uint32_t mtime;
} sftp_attrs_t;

static bool parse_attrs(sbuf_t *in, sftp_attrs_t *a) {
    memset(a, 0, sizeof(*a));
    if (!sbuf_get_u32(in, &a->flags)) return false;
    if (a->flags & SSH_FILEXFER_ATTR_SIZE) {
        if (!sbuf_get_u64(in, &a->size)) return false;
    }
    if (a->flags & SSH_FILEXFER_ATTR_UIDGID) {
        if (!sbuf_get_u32(in, &a->uid) || !sbuf_get_u32(in, &a->gid)) return false;
    }
    if (a->flags & SSH_FILEXFER_ATTR_PERMISSIONS) {
        if (!sbuf_get_u32(in, &a->perm)) return false;
    }
    if (a->flags & SSH_FILEXFER_ATTR_ACMODTIME) {
        if (!sbuf_get_u32(in, &a->atime) || !sbuf_get_u32(in, &a->mtime)) return false;
    }
    return true;
}

static int apply_attrs_path(const char *path, const sftp_attrs_t *a) {
    if (a->flags & SSH_FILEXFER_ATTR_SIZE) {
        if (truncate(path, (off_t)a->size) < 0) return errno;
    }
    if (a->flags & SSH_FILEXFER_ATTR_UIDGID) {
        if (chown(path, (uid_t)a->uid, (gid_t)a->gid) < 0) return errno;
    }
    if (a->flags & SSH_FILEXFER_ATTR_PERMISSIONS) {
        if (chmod(path, (mode_t)(a->perm & 07777)) < 0) return errno;
    }
    if (a->flags & SSH_FILEXFER_ATTR_ACMODTIME) {
        struct timeval tv[2];
        tv[0].tv_sec = (time_t)a->atime;
        tv[0].tv_usec = 0;
        tv[1].tv_sec = (time_t)a->mtime;
        tv[1].tv_usec = 0;
        if (utimes(path, tv) < 0) return errno;
    }
    return 0;
}

static int apply_attrs_fd(int fd, const sftp_attrs_t *a) {
    if (a->flags & SSH_FILEXFER_ATTR_SIZE) {
        if (ftruncate(fd, (off_t)a->size) < 0) return errno;
    }
    if (a->flags & SSH_FILEXFER_ATTR_UIDGID) {
        if (fchown(fd, (uid_t)a->uid, (gid_t)a->gid) < 0) return errno;
    }
    if (a->flags & SSH_FILEXFER_ATTR_PERMISSIONS) {
        if (fchmod(fd, (mode_t)(a->perm & 07777)) < 0) return errno;
    }
    if (a->flags & SSH_FILEXFER_ATTR_ACMODTIME) {
        struct timeval tv[2];
        tv[0].tv_sec = (time_t)a->atime;
        tv[0].tv_usec = 0;
        tv[1].tv_sec = (time_t)a->mtime;
        tv[1].tv_usec = 0;
        if (futimes(fd, tv) < 0) return errno;
    }
    return 0;
}

static int alloc_handle(void) {
    for (int i = 0; i < MAX_HANDLES; i++) {
        if (!g_handles[i].in_use) {
            memset(&g_handles[i], 0, sizeof(g_handles[i]));
            g_handles[i].in_use = 1;
            g_handles[i].fd = -1;
            return i;
        }
    }
    return -1;
}

static int lookup_handle(sbuf_t *in) {
    uint32_t len = 0;
    char *s = sbuf_get_str(in, &len);
    if (!s) return -1;
    int idx = -1;
    if (len == 4) {
        uint32_t v = ((uint32_t)(uint8_t)s[0] << 24) | ((uint32_t)(uint8_t)s[1] << 16) |
                     ((uint32_t)(uint8_t)s[2] << 8) | (uint8_t)s[3];
        if (v < MAX_HANDLES && g_handles[v].in_use) {
            idx = (int)v;
        }
    }
    free(s);
    return idx;
}

static void send_handle(uint32_t id, int h) {
    sbuf_t out;
    sbuf_init(&out, 32);
    sbuf_put_u8(&out, SSH_FXP_HANDLE);
    sbuf_put_u32(&out, id);
    sbuf_put_u32(&out, 4);
    uint8_t raw[4] = {
        (uint8_t)((h >> 24) & 0xff),
        (uint8_t)((h >> 16) & 0xff),
        (uint8_t)((h >> 8) & 0xff),
        (uint8_t)(h & 0xff),
    };
    sbuf_put_bytes(&out, raw, 4);
    send_packet(&out);
    sbuf_free(&out);
}

static void format_longname(char *dst, size_t dst_sz, const char *name, const struct stat *st) {
    char perm[11] = "----------";
    if (S_ISDIR(st->st_mode)) perm[0] = 'd';
    else if (S_ISLNK(st->st_mode)) perm[0] = 'l';
    else if (S_ISCHR(st->st_mode)) perm[0] = 'c';
    else if (S_ISBLK(st->st_mode)) perm[0] = 'b';
    else if (S_ISFIFO(st->st_mode)) perm[0] = 'p';
    else if (S_ISSOCK(st->st_mode)) perm[0] = 's';
    if (st->st_mode & S_IRUSR) perm[1] = 'r';
    if (st->st_mode & S_IWUSR) perm[2] = 'w';
    if (st->st_mode & S_IXUSR) perm[3] = 'x';
    if (st->st_mode & S_IRGRP) perm[4] = 'r';
    if (st->st_mode & S_IWGRP) perm[5] = 'w';
    if (st->st_mode & S_IXGRP) perm[6] = 'x';
    if (st->st_mode & S_IROTH) perm[7] = 'r';
    if (st->st_mode & S_IWOTH) perm[8] = 'w';
    if (st->st_mode & S_IXOTH) perm[9] = 'x';
    snprintf(dst, dst_sz, "%s %3u %-5u %-5u %10llu %s",
        perm, (unsigned)st->st_nlink, (unsigned)st->st_uid, (unsigned)st->st_gid,
        (unsigned long long)st->st_size, name);
}

static void handle_packet(sbuf_t *in) {
    uint8_t type = 0;
    if (!sbuf_get_u8(in, &type)) return;

    if (type == SSH_FXP_INIT) {
        sbuf_t out;
        sbuf_init(&out, 16);
        sbuf_put_u8(&out, SSH_FXP_VERSION);
        sbuf_put_u32(&out, 3);
        send_packet(&out);
        sbuf_free(&out);
        return;
    }

    uint32_t id = 0;
    if (!sbuf_get_u32(in, &id)) return;

    switch (type) {
        case SSH_FXP_OPEN: {
            char *path = sbuf_get_str(in, NULL);
            uint32_t pflags = 0;
            sftp_attrs_t attrs;
            if (!path || !sbuf_get_u32(in, &pflags) || !parse_attrs(in, &attrs)) {
                free(path);
                send_status(id, SSH_FX_BAD_MESSAGE, "bad open");
                return;
            }
            int flags = 0;
            if ((pflags & SSH_FXF_READ) && (pflags & SSH_FXF_WRITE)) flags = O_RDWR;
            else if (pflags & SSH_FXF_WRITE) flags = O_WRONLY;
            else flags = O_RDONLY;
            if (pflags & SSH_FXF_CREAT) flags |= O_CREAT;
            if (pflags & SSH_FXF_TRUNC) flags |= O_TRUNC;
            if (pflags & SSH_FXF_EXCL) flags |= O_EXCL;
            if (pflags & SSH_FXF_APPEND) flags |= O_APPEND;

            mode_t mode = (attrs.flags & SSH_FILEXFER_ATTR_PERMISSIONS) ? (mode_t)(attrs.perm & 07777) : 0644;
            int fd = open(path, flags, mode);
            if (fd < 0) {
                int err = errno;
                free(path);
                send_status(id, errno_to_sftp(err), strerror(err));
                return;
            }
            int h = alloc_handle();
            if (h < 0) {
                close(fd);
                free(path);
                send_status(id, SSH_FX_FAILURE, "too many handles");
                return;
            }
            g_handles[h].fd = fd;
            g_handles[h].path = path;
            send_handle(id, h);
            return;
        }
        case SSH_FXP_CLOSE: {
            int h = lookup_handle(in);
            if (h < 0) {
                send_status(id, SSH_FX_FAILURE, "invalid handle");
                return;
            }
            if (g_handles[h].is_dir && g_handles[h].dir) closedir(g_handles[h].dir);
            if (!g_handles[h].is_dir && g_handles[h].fd >= 0) close(g_handles[h].fd);
            free(g_handles[h].path);
            g_handles[h].in_use = 0;
            send_status(id, SSH_FX_OK, "ok");
            return;
        }
        case SSH_FXP_READ: {
            int h = lookup_handle(in);
            uint64_t off = 0;
            uint32_t len = 0;
            if (h < 0 || g_handles[h].is_dir || !sbuf_get_u64(in, &off) || !sbuf_get_u32(in, &len)) {
                send_status(id, SSH_FX_FAILURE, "bad read");
                return;
            }
            if (len > 65536) len = 65536;
            uint8_t *buf = malloc(len ? len : 1);
            if (!buf) {
                send_status(id, SSH_FX_FAILURE, "oom");
                return;
            }
            ssize_t r = pread(g_handles[h].fd, buf, len, (off_t)off);
            if (r < 0) {
                int err = errno;
                free(buf);
                send_status(id, errno_to_sftp(err), strerror(err));
                return;
            }
            if (r == 0) {
                free(buf);
                send_status(id, SSH_FX_EOF, "eof");
                return;
            }
            sbuf_t out;
            sbuf_init(&out, (size_t)r + 16);
            sbuf_put_u8(&out, SSH_FXP_DATA);
            sbuf_put_u32(&out, id);
            sbuf_put_u32(&out, (uint32_t)r);
            sbuf_put_bytes(&out, buf, (size_t)r);
            send_packet(&out);
            sbuf_free(&out);
            free(buf);
            return;
        }
        case SSH_FXP_WRITE: {
            int h = lookup_handle(in);
            uint64_t off = 0;
            uint32_t len = 0;
            if (h < 0 || g_handles[h].is_dir || !sbuf_get_u64(in, &off) || !sbuf_get_u32(in, &len) ||
                in->pos + len > in->len) {
                send_status(id, SSH_FX_FAILURE, "bad write");
                return;
            }
            const uint8_t *p = in->data + in->pos;
            size_t left = len;
            off_t cur = (off_t)off;
            while (left > 0) {
                ssize_t w = pwrite(g_handles[h].fd, p, left, cur);
                if (w < 0) {
                    if (errno == EINTR) continue;
                    send_status(id, errno_to_sftp(errno), strerror(errno));
                    return;
                }
                p += w;
                left -= (size_t)w;
                cur += w;
            }
            send_status(id, SSH_FX_OK, "ok");
            return;
        }
        case SSH_FXP_LSTAT:
        case SSH_FXP_STAT: {
            char *path = sbuf_get_str(in, NULL);
            if (!path) {
                send_status(id, SSH_FX_BAD_MESSAGE, "bad stat");
                return;
            }
            struct stat st;
            int rc = (type == SSH_FXP_LSTAT) ? lstat(path, &st) : stat(path, &st);
            int err = errno;
            free(path);
            if (rc < 0) {
                send_status(id, errno_to_sftp(err), strerror(err));
                return;
            }
            sbuf_t out;
            sbuf_init(&out, 64);
            sbuf_put_u8(&out, SSH_FXP_ATTRS);
            sbuf_put_u32(&out, id);
            put_attrs_from_stat(&out, &st);
            send_packet(&out);
            sbuf_free(&out);
            return;
        }
        case SSH_FXP_FSTAT: {
            int h = lookup_handle(in);
            if (h < 0 || g_handles[h].is_dir) {
                send_status(id, SSH_FX_FAILURE, "bad fstat");
                return;
            }
            struct stat st;
            if (fstat(g_handles[h].fd, &st) < 0) {
                send_status(id, errno_to_sftp(errno), strerror(errno));
                return;
            }
            sbuf_t out;
            sbuf_init(&out, 64);
            sbuf_put_u8(&out, SSH_FXP_ATTRS);
            sbuf_put_u32(&out, id);
            put_attrs_from_stat(&out, &st);
            send_packet(&out);
            sbuf_free(&out);
            return;
        }
        case SSH_FXP_SETSTAT: {
            char *path = sbuf_get_str(in, NULL);
            sftp_attrs_t attrs;
            if (!path || !parse_attrs(in, &attrs)) {
                free(path);
                send_status(id, SSH_FX_BAD_MESSAGE, "bad setstat");
                return;
            }
            int err = apply_attrs_path(path, &attrs);
            free(path);
            send_status(id, errno_to_sftp(err), err ? strerror(err) : "ok");
            return;
        }
        case SSH_FXP_FSETSTAT: {
            int h = lookup_handle(in);
            sftp_attrs_t attrs;
            if (h < 0 || g_handles[h].is_dir || !parse_attrs(in, &attrs)) {
                send_status(id, SSH_FX_BAD_MESSAGE, "bad fsetstat");
                return;
            }
            int err = apply_attrs_fd(g_handles[h].fd, &attrs);
            send_status(id, errno_to_sftp(err), err ? strerror(err) : "ok");
            return;
        }
        case SSH_FXP_OPENDIR: {
            char *path = sbuf_get_str(in, NULL);
            if (!path) {
                send_status(id, SSH_FX_BAD_MESSAGE, "bad opendir");
                return;
            }
            DIR *d = opendir(path[0] ? path : ".");
            if (!d) {
                int err = errno;
                free(path);
                send_status(id, errno_to_sftp(err), strerror(err));
                return;
            }
            int h = alloc_handle();
            if (h < 0) {
                closedir(d);
                free(path);
                send_status(id, SSH_FX_FAILURE, "too many handles");
                return;
            }
            g_handles[h].is_dir = 1;
            g_handles[h].dir = d;
            g_handles[h].path = path;
            send_handle(id, h);
            return;
        }
        case SSH_FXP_READDIR: {
            int h = lookup_handle(in);
            if (h < 0 || !g_handles[h].is_dir || !g_handles[h].dir) {
                send_status(id, SSH_FX_FAILURE, "bad readdir");
                return;
            }
            sbuf_t out;
            sbuf_init(&out, 4096);
            sbuf_put_u8(&out, SSH_FXP_NAME);
            sbuf_put_u32(&out, id);
            size_t count_pos = out.len;
            sbuf_put_u32(&out, 0);

            uint32_t count = 0;
            struct dirent *de;
            while (count < 64 && (de = readdir(g_handles[h].dir)) != NULL) {
                char full[PATH_MAX];
                snprintf(full, sizeof(full), "%s/%s",
                    g_handles[h].path[0] ? g_handles[h].path : ".", de->d_name);
                struct stat st;
                if (lstat(full, &st) < 0) {
                    memset(&st, 0, sizeof(st));
                }
                char longname[PATH_MAX + 64];
                format_longname(longname, sizeof(longname), de->d_name, &st);
                sbuf_put_str(&out, de->d_name);
                sbuf_put_str(&out, longname);
                put_attrs_from_stat(&out, &st);
                count++;
            }
            if (count == 0) {
                sbuf_free(&out);
                send_status(id, SSH_FX_EOF, "eof");
                return;
            }
            out.data[count_pos] = (uint8_t)((count >> 24) & 0xff);
            out.data[count_pos + 1] = (uint8_t)((count >> 16) & 0xff);
            out.data[count_pos + 2] = (uint8_t)((count >> 8) & 0xff);
            out.data[count_pos + 3] = (uint8_t)(count & 0xff);
            send_packet(&out);
            sbuf_free(&out);
            return;
        }
        case SSH_FXP_REMOVE: {
            char *path = sbuf_get_str(in, NULL);
            if (!path) {
                send_status(id, SSH_FX_BAD_MESSAGE, "bad remove");
                return;
            }
            int rc = unlink(path);
            int err = rc < 0 ? errno : 0;
            free(path);
            send_status(id, errno_to_sftp(err), err ? strerror(err) : "ok");
            return;
        }
        case SSH_FXP_MKDIR: {
            char *path = sbuf_get_str(in, NULL);
            sftp_attrs_t attrs;
            if (!path || !parse_attrs(in, &attrs)) {
                free(path);
                send_status(id, SSH_FX_BAD_MESSAGE, "bad mkdir");
                return;
            }
            mode_t mode = (attrs.flags & SSH_FILEXFER_ATTR_PERMISSIONS) ? (mode_t)(attrs.perm & 07777) : 0755;
            int rc = mkdir(path, mode);
            int err = rc < 0 ? errno : 0;
            free(path);
            send_status(id, errno_to_sftp(err), err ? strerror(err) : "ok");
            return;
        }
        case SSH_FXP_RMDIR: {
            char *path = sbuf_get_str(in, NULL);
            if (!path) {
                send_status(id, SSH_FX_BAD_MESSAGE, "bad rmdir");
                return;
            }
            int rc = rmdir(path);
            int err = rc < 0 ? errno : 0;
            free(path);
            send_status(id, errno_to_sftp(err), err ? strerror(err) : "ok");
            return;
        }
        case SSH_FXP_REALPATH: {
            char *path = sbuf_get_str(in, NULL);
            if (!path) {
                send_status(id, SSH_FX_BAD_MESSAGE, "bad realpath");
                return;
            }
            const char *target = (path[0] == '\0' || strcmp(path, ".") == 0) ? "/var/root" : path;
            char resolved[PATH_MAX];
            const char *res = realpath(target, resolved);
            if (!res) {
                if (target[0] == '/') {
                    strlcpy(resolved, target, sizeof(resolved));
                    res = resolved;
                } else {
                    res = "/";
                }
            }
            sbuf_t out;
            sbuf_init(&out, 256);
            sbuf_put_u8(&out, SSH_FXP_NAME);
            sbuf_put_u32(&out, id);
            sbuf_put_u32(&out, 1);
            sbuf_put_str(&out, res);
            sbuf_put_str(&out, res);
            struct stat st;
            if (lstat(res, &st) < 0) memset(&st, 0, sizeof(st));
            put_attrs_from_stat(&out, &st);
            send_packet(&out);
            sbuf_free(&out);
            free(path);
            return;
        }
        case SSH_FXP_RENAME: {
            char *oldp = sbuf_get_str(in, NULL);
            char *newp = sbuf_get_str(in, NULL);
            if (!oldp || !newp) {
                free(oldp);
                free(newp);
                send_status(id, SSH_FX_BAD_MESSAGE, "bad rename");
                return;
            }
            int rc = rename(oldp, newp);
            int err = rc < 0 ? errno : 0;
            free(oldp);
            free(newp);
            send_status(id, errno_to_sftp(err), err ? strerror(err) : "ok");
            return;
        }
        case SSH_FXP_READLINK: {
            char *path = sbuf_get_str(in, NULL);
            if (!path) {
                send_status(id, SSH_FX_BAD_MESSAGE, "bad readlink");
                return;
            }
            char target[PATH_MAX];
            ssize_t n = readlink(path, target, sizeof(target) - 1);
            int err = errno;
            free(path);
            if (n < 0) {
                send_status(id, errno_to_sftp(err), strerror(err));
                return;
            }
            target[n] = '\0';
            sbuf_t out;
            sbuf_init(&out, 256);
            sbuf_put_u8(&out, SSH_FXP_NAME);
            sbuf_put_u32(&out, id);
            sbuf_put_u32(&out, 1);
            sbuf_put_str(&out, target);
            sbuf_put_str(&out, target);
            sbuf_put_u32(&out, 0);
            send_packet(&out);
            sbuf_free(&out);
            return;
        }
        case SSH_FXP_SYMLINK: {
            char *linkpath = sbuf_get_str(in, NULL);
            char *targetpath = sbuf_get_str(in, NULL);
            if (!linkpath || !targetpath) {
                free(linkpath);
                free(targetpath);
                send_status(id, SSH_FX_BAD_MESSAGE, "bad symlink");
                return;
            }
            int rc = symlink(targetpath, linkpath);
            int err = rc < 0 ? errno : 0;
            free(linkpath);
            free(targetpath);
            send_status(id, errno_to_sftp(err), err ? strerror(err) : "ok");
            return;
        }
        default:
            send_status(id, SSH_FX_OP_UNSUPPORTED, "unsupported");
            return;
    }
}

int main(void) {
    uint8_t hdr[4];
    while (read_exact(STDIN_FILENO, hdr, 4)) {
        uint32_t len = ((uint32_t)hdr[0] << 24) | ((uint32_t)hdr[1] << 16) |
                       ((uint32_t)hdr[2] << 8) | hdr[3];
        if (len == 0 || len > MAX_PACKET_SIZE) {
            break;
        }
        sbuf_t in;
        sbuf_init(&in, len);
        if (!in.data || !read_exact(STDIN_FILENO, in.data, len)) {
            sbuf_free(&in);
            break;
        }
        in.len = len;
        handle_packet(&in);
        sbuf_free(&in);
    }
    for (int i = 0; i < MAX_HANDLES; i++) {
        if (!g_handles[i].in_use) continue;
        if (g_handles[i].is_dir && g_handles[i].dir) closedir(g_handles[i].dir);
        if (!g_handles[i].is_dir && g_handles[i].fd >= 0) close(g_handles[i].fd);
        free(g_handles[i].path);
    }
    return 0;
}
