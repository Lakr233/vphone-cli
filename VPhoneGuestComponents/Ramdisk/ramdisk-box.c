/*
 * ramdisk-box: Multi-call utility toolbox for the iOS SSH Ramdisk.
 * Zero fork/vfork (uses posix_spawn where subprocesses are needed).
 *
 * Applets:
 *   Ramdisk management:
 *     mount_filesystems, unmount_filesystems, snaputil, umount
 *   File & POSIX tools:
 *     ls, cp, chmod, chown, stat, df, du, find, grep, head, tail, wc,
 *     cut, sort, uniq, tr, touch, readlink, realpath, basename, dirname,
 *     pwd, id, whoami, uname, env, printenv, sleep, sync, date, clear,
 *     xxd, sha256sum, shasum, which, dd, kill, ps, ifconfig, tar,
 *     gzip, gunzip, zcat
 */

#include <arpa/inet.h>
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <fnmatch.h>
#include <ifaddrs.h>
#include <libgen.h>
#include <limits.h>
#include <net/if.h>
#include <netinet/in.h>
#include <regex.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <sys/snapshot.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>
#include <zlib.h>

#include <CommonCrypto/CommonDigest.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

extern char **environ;

static int spawn_wait(const char *path, char *const argv[]) {
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    pid_t pid = -1;
    int rc = posix_spawn(&pid, path, NULL, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    if (rc != 0) {
        fprintf(stderr, "posix_spawn(%s): %s\n", path, strerror(rc));
        return -1;
    }
    int st = 0;
    while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
    if (WIFEXITED(st)) return WEXITSTATUS(st);
    return 1;
}

/* ---------- mount_filesystems / unmount_filesystems / umount ---------- */

static bool is_mountpoint_active(const char *path) {
    struct statfs *mnts = NULL;
    int n = getmntinfo(&mnts, MNT_NOWAIT);
    for (int i = 0; i < n; i++) {
        if (strcmp(mnts[i].f_mntonname, path) == 0) {
            return true;
        }
    }
    return false;
}

static bool cf_array_has_string(CFTypeRef obj, const char *needle) {
    if (!obj || CFGetTypeID(obj) != CFArrayGetTypeID()) return false;
    CFArrayRef arr = (CFArrayRef)obj;
    CFIndex count = CFArrayGetCount(arr);
    for (CFIndex i = 0; i < count; i++) {
        CFTypeRef item = CFArrayGetValueAtIndex(arr, i);
        if (item && CFGetTypeID(item) == CFStringGetTypeID()) {
            char buf[64];
            if (CFStringGetCString((CFStringRef)item, buf, sizeof(buf), kCFStringEncodingUTF8) &&
                strcasecmp(buf, needle) == 0) {
                return true;
            }
        }
    }
    return false;
}

static bool cf_string_copy(CFTypeRef obj, char *out, size_t out_sz) {
    if (!obj || CFGetTypeID(obj) != CFStringGetTypeID()) return false;
    return CFStringGetCString((CFStringRef)obj, out, (CFIndex)out_sz, kCFStringEncodingUTF8);
}

static uint32_t cf_u32(CFTypeRef obj) {
    if (!obj || CFGetTypeID(obj) != CFNumberGetTypeID()) return 0;
    int64_t v = 0;
    if (!CFNumberGetValue((CFNumberRef)obj, kCFNumberSInt64Type, &v)) return 0;
    return (uint32_t)v;
}

static int mount_apfs_volume(const char *bsd_name, const char *mountpoint, const char *label) {
    char dev[128];
    snprintf(dev, sizeof(dev), "/dev/%s", bsd_name);
    (void)mkdir(mountpoint, 0755);

    if (is_mountpoint_active(mountpoint)) {
        printf("  %-8s %-14s -> %s (already mounted)\n", label, dev, mountpoint);
        return 0;
    }

    char *argv_rw[] = {"mount_apfs", "-o", "rw", dev, (char *)mountpoint, NULL};
    int rc = spawn_wait("/sbin/mount_apfs", argv_rw);
    if (rc == 0) {
        printf("  %-8s %-14s -> %s (rw)\n", label, dev, mountpoint);
        return 0;
    }

    char *argv_plain[] = {"mount_apfs", dev, (char *)mountpoint, NULL};
    rc = spawn_wait("/sbin/mount_apfs", argv_plain);
    if (rc == 0) {
        printf("  %-8s %-14s -> %s (mounted)\n", label, dev, mountpoint);
        return 0;
    }

    char *argv_ro[] = {"mount_apfs", "-o", "rdonly", dev, (char *)mountpoint, NULL};
    rc = spawn_wait("/sbin/mount_apfs", argv_ro);
    if (rc == 0) {
        printf("  %-8s %-14s -> %s (read-only fallback)\n", label, dev, mountpoint);
        return 0;
    }

    fprintf(stderr, "  %-8s %-14s -> %s FAILED (rc=%d)\n", label, dev, mountpoint, rc);
    return 1;
}

static int applet_mount_filesystems(int argc, char **argv) {
    (void)argc; (void)argv;
    char dev_sys[64] = "", dev_data[64] = "", dev_preboot[64] = "", dev_xart[64] = "";

    CFMutableDictionaryRef matching = IOServiceMatching("AppleAPFSVolume");
    io_iterator_t iter = IO_OBJECT_NULL;
    if (matching && IOServiceGetMatchingServices(0, matching, &iter) == kIOReturnSuccess) {
        io_object_t svc;
        while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
            CFTypeRef bsd_ref = IORegistryEntryCreateCFProperty(svc, CFSTR("BSD Name"), kCFAllocatorDefault, 0);
            CFTypeRef role_ref = IORegistryEntryCreateCFProperty(svc, CFSTR("Role"), kCFAllocatorDefault, 0);
            CFTypeRef role_val_ref = IORegistryEntryCreateCFProperty(svc, CFSTR("RoleValue"), kCFAllocatorDefault, 0);
            CFTypeRef name_ref = IORegistryEntryCreateCFProperty(svc, CFSTR("FullName"), kCFAllocatorDefault, 0);

            char bsd[64] = "";
            char vname[128] = "";
            (void)cf_string_copy(bsd_ref, bsd, sizeof(bsd));
            (void)cf_string_copy(name_ref, vname, sizeof(vname));
            uint32_t role_val = cf_u32(role_val_ref);

            if (bsd[0]) {
                if ((role_val == 0x01 || cf_array_has_string(role_ref, "System")) && !dev_sys[0]) {
                    strlcpy(dev_sys, bsd, sizeof(dev_sys));
                } else if ((role_val == 0x40 || cf_array_has_string(role_ref, "Data")) && !dev_data[0]) {
                    strlcpy(dev_data, bsd, sizeof(dev_data));
                } else if ((role_val == 0x10 || cf_array_has_string(role_ref, "Preboot")) && !dev_preboot[0]) {
                    strlcpy(dev_preboot, bsd, sizeof(dev_preboot));
                } else if ((role_val == 0x100 || cf_array_has_string(role_ref, "xART")) && !dev_xart[0]) {
                    strlcpy(dev_xart, bsd, sizeof(dev_xart));
                } else if (!dev_sys[0] && strcasecmp(vname, "System") == 0) {
                    strlcpy(dev_sys, bsd, sizeof(dev_sys));
                } else if (!dev_data[0] && strcasecmp(vname, "Data") == 0) {
                    strlcpy(dev_data, bsd, sizeof(dev_data));
                } else if (!dev_preboot[0] && strcasecmp(vname, "Preboot") == 0) {
                    strlcpy(dev_preboot, bsd, sizeof(dev_preboot));
                } else if (!dev_xart[0] && strcasecmp(vname, "xART") == 0) {
                    strlcpy(dev_xart, bsd, sizeof(dev_xart));
                }
            }

            if (bsd_ref) CFRelease(bsd_ref);
            if (role_ref) CFRelease(role_ref);
            if (role_val_ref) CFRelease(role_val_ref);
            if (name_ref) CFRelease(name_ref);
            IOObjectRelease(svc);
        }
        IOObjectRelease(iter);
    }

    if (!dev_sys[0] && !dev_data[0] && !dev_preboot[0] && !dev_xart[0]) {
        fprintf(stderr, "mount_filesystems: no AppleAPFSVolume services found in IORegistry\n");
        return 1;
    }

    printf("Mounting APFS volumes:\n");
    int errs = 0;
    if (dev_sys[0])     errs += mount_apfs_volume(dev_sys,     "/mnt1", "System");
    if (dev_data[0])    errs += mount_apfs_volume(dev_data,    "/mnt2", "Data");
    if (dev_preboot[0]) errs += mount_apfs_volume(dev_preboot, "/mnt6", "Preboot");
    if (dev_xart[0])    errs += mount_apfs_volume(dev_xart,    "/mnt7", "xART");
    return errs ? 1 : 0;
}

static int applet_unmount_filesystems(int argc, char **argv) {
    int flags = 0;
    if (argc > 1 && strcmp(argv[1], "-f") == 0) flags = MNT_FORCE;
    sync();
    const char *mnts[] = {"/mnt7", "/mnt6", "/mnt2", "/mnt1"};
    int errs = 0;
    for (size_t i = 0; i < 4; i++) {
        if (!is_mountpoint_active(mnts[i])) continue;
        if (unmount(mnts[i], flags) < 0) {
            fprintf(stderr, "unmount %s: %s\n", mnts[i], strerror(errno));
            errs++;
        } else {
            printf("Unmounted %s\n", mnts[i]);
        }
    }
    sync();
    return errs ? 1 : 0;
}

static int applet_umount(int argc, char **argv) {
    int flags = 0;
    int i = 1;
    if (i < argc && strcmp(argv[i], "-f") == 0) { flags = MNT_FORCE; i++; }
    if (i >= argc) {
        fprintf(stderr, "usage: umount [-f] <mountpoint>...\n");
        return 1;
    }
    int errs = 0;
    for (; i < argc; i++) {
        if (unmount(argv[i], flags) < 0) {
            fprintf(stderr, "umount: %s: %s\n", argv[i], strerror(errno));
            errs++;
        }
    }
    return errs ? 1 : 0;
}

/* ---------- snaputil ---------- */

static int applet_snaputil(int argc, char **argv) {
    if (argc < 3) {
        fprintf(stderr,
            "usage:\n"
            "  snaputil -l <mountpoint>\n"
            "  snaputil -c <name> <mountpoint>\n"
            "  snaputil -d <name> <mountpoint>\n"
            "  snaputil -n <old> <new> <mountpoint>\n"
            "  snaputil -r <name> <mountpoint>\n"
            "  snaputil -s <name> <mountpoint> <dest>\n");
        return 1;
    }
    const char *op = argv[1];
    if (strcmp(op, "-l") == 0) {
        int fd = open(argv[2], O_RDONLY);
        if (fd < 0) { perror(argv[2]); return 1; }
        struct attrlist alist;
        memset(&alist, 0, sizeof(alist));
        alist.bitmapcount = ATTR_BIT_MAP_COUNT;
        alist.commonattr = ATTR_CMN_NAME;
        char buf[65536];
        int count;
        while ((count = fs_snapshot_list(fd, &alist, buf, sizeof(buf), 0)) > 0) {
            char *p = buf;
            for (int i = 0; i < count; i++) {
                uint32_t rec_len = 0;
                memcpy(&rec_len, p, sizeof(rec_len));
                attrreference_t ref;
                memcpy(&ref, p + sizeof(rec_len), sizeof(ref));
                const char *name = (p + sizeof(rec_len)) + ref.attr_dataoffset;
                printf("%s\n", name);
                p += rec_len;
            }
        }
        int err = count < 0 ? errno : 0;
        close(fd);
        if (err) { fprintf(stderr, "fs_snapshot_list: %s\n", strerror(err)); return 1; }
        return 0;
    }
    if (strcmp(op, "-c") == 0 && argc >= 4) {
        int fd = open(argv[3], O_RDONLY);
        if (fd < 0) { perror(argv[3]); return 1; }
        int rc = fs_snapshot_create(fd, argv[2], 0);
        int err = errno;
        close(fd);
        if (rc < 0) { fprintf(stderr, "fs_snapshot_create: %s\n", strerror(err)); return 1; }
        return 0;
    }
    if (strcmp(op, "-d") == 0 && argc >= 4) {
        int fd = open(argv[3], O_RDONLY);
        if (fd < 0) { perror(argv[3]); return 1; }
        int rc = fs_snapshot_delete(fd, argv[2], 0);
        int err = errno;
        close(fd);
        if (rc < 0) { fprintf(stderr, "fs_snapshot_delete: %s\n", strerror(err)); return 1; }
        return 0;
    }
    if (strcmp(op, "-n") == 0 && argc >= 5) {
        int fd = open(argv[4], O_RDONLY);
        if (fd < 0) { perror(argv[4]); return 1; }
        int rc = fs_snapshot_rename(fd, argv[2], argv[3], 0);
        int err = errno;
        close(fd);
        if (rc < 0) { fprintf(stderr, "fs_snapshot_rename: %s\n", strerror(err)); return 1; }
        return 0;
    }
    if (strcmp(op, "-r") == 0 && argc >= 4) {
        int fd = open(argv[3], O_RDONLY);
        if (fd < 0) { perror(argv[3]); return 1; }
        int rc = fs_snapshot_revert(fd, argv[2], 0);
        int err = errno;
        close(fd);
        if (rc < 0) { fprintf(stderr, "fs_snapshot_revert: %s\n", strerror(err)); return 1; }
        return 0;
    }
    if (strcmp(op, "-s") == 0 && argc >= 5) {
        int fd = open(argv[3], O_RDONLY);
        if (fd < 0) { perror(argv[3]); return 1; }
        (void)mkdir(argv[4], 0755);
        int rc = fs_snapshot_mount(fd, argv[4], argv[2], 0);
        int err = errno;
        close(fd);
        if (rc < 0) { fprintf(stderr, "fs_snapshot_mount: %s\n", strerror(err)); return 1; }
        return 0;
    }
    fprintf(stderr, "snaputil: invalid arguments\n");
    return 1;
}

/* ---------- ls ---------- */

static void fmt_human(uint64_t bytes, char *out, size_t sz) {
    static const char *units[] = {"B", "K", "M", "G", "T"};
    double v = (double)bytes;
    int u = 0;
    while (v >= 1024.0 && u < 4) { v /= 1024.0; u++; }
    if (u == 0) snprintf(out, sz, "%lluB", (unsigned long long)bytes);
    else snprintf(out, sz, "%.1f%s", v, units[u]);
}

static void fmt_mode(mode_t m, char out[11]) {
    strcpy(out, "----------");
    if (S_ISDIR(m)) out[0] = 'd';
    else if (S_ISLNK(m)) out[0] = 'l';
    else if (S_ISCHR(m)) out[0] = 'c';
    else if (S_ISBLK(m)) out[0] = 'b';
    else if (S_ISFIFO(m)) out[0] = 'p';
    else if (S_ISSOCK(m)) out[0] = 's';
    if (m & S_IRUSR) out[1] = 'r';
    if (m & S_IWUSR) out[2] = 'w';
    if (m & S_IXUSR) out[3] = (m & S_ISUID) ? 's' : 'x'; else if (m & S_ISUID) out[3] = 'S';
    if (m & S_IRGRP) out[4] = 'r';
    if (m & S_IWGRP) out[5] = 'w';
    if (m & S_IXGRP) out[6] = (m & S_ISGID) ? 's' : 'x'; else if (m & S_ISGID) out[6] = 'S';
    if (m & S_IROTH) out[7] = 'r';
    if (m & S_IWOTH) out[8] = 'w';
    if (m & S_IXOTH) out[9] = (m & S_ISVTX) ? 't' : 'x'; else if (m & S_ISVTX) out[9] = 'T';
}

static void ls_print_entry(const char *full, const char *display, bool opt_l, bool opt_h) {
    if (!opt_l) {
        printf("%s\n", display);
        return;
    }
    struct stat st;
    if (lstat(full, &st) < 0) {
        fprintf(stderr, "ls: %s: %s\n", full, strerror(errno));
        return;
    }
    char perm[11];
    fmt_mode(st.st_mode, perm);
    char tbuf[32];
    struct tm tm;
    localtime_r(&st.st_mtime, &tm);
    strftime(tbuf, sizeof(tbuf), "%b %e %H:%M", &tm);
    if (opt_h) {
        char sz[16];
        fmt_human((uint64_t)st.st_size, sz, sizeof(sz));
        printf("%s %3u %-5u %-5u %7s %s %s",
            perm, (unsigned)st.st_nlink, (unsigned)st.st_uid, (unsigned)st.st_gid, sz, tbuf, display);
    } else {
        printf("%s %3u %-5u %-5u %10llu %s %s",
            perm, (unsigned)st.st_nlink, (unsigned)st.st_uid, (unsigned)st.st_gid,
            (unsigned long long)st.st_size, tbuf, display);
    }
    if (S_ISLNK(st.st_mode)) {
        char target[PATH_MAX];
        ssize_t n = readlink(full, target, sizeof(target) - 1);
        if (n >= 0) {
            target[n] = '\0';
            printf(" -> %s", target);
        }
    }
    putchar('\n');
}

static int cmp_strp(const void *a, const void *b) {
    return strcmp(*(const char *const *)a, *(const char *const *)b);
}

static int ls_dir(const char *path, bool opt_l, bool opt_a, bool opt_A, bool opt_h, bool opt_R, bool header) {
    DIR *d = opendir(path);
    if (!d) {
        fprintf(stderr, "ls: %s: %s\n", path, strerror(errno));
        return 1;
    }
    if (header) printf("%s:\n", path);
    char **names = NULL;
    size_t n = 0, cap = 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (!opt_a && !opt_A && de->d_name[0] == '.') continue;
        if (opt_A && !opt_a && (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0)) continue;
        if (n == cap) {
            cap = cap ? cap * 2 : 64;
            names = realloc(names, cap * sizeof(char *));
        }
        names[n++] = strdup(de->d_name);
    }
    closedir(d);
    qsort(names, n, sizeof(char *), cmp_strp);
    for (size_t i = 0; i < n; i++) {
        char full[PATH_MAX];
        snprintf(full, sizeof(full), "%s/%s", path, names[i]);
        ls_print_entry(full, names[i], opt_l, opt_h);
    }
    if (opt_R) {
        for (size_t i = 0; i < n; i++) {
            if (strcmp(names[i], ".") == 0 || strcmp(names[i], "..") == 0) continue;
            char full[PATH_MAX];
            snprintf(full, sizeof(full), "%s/%s", path, names[i]);
            struct stat st;
            if (lstat(full, &st) == 0 && S_ISDIR(st.st_mode)) {
                putchar('\n');
                ls_dir(full, opt_l, opt_a, opt_A, opt_h, opt_R, true);
            }
        }
    }
    for (size_t i = 0; i < n; i++) free(names[i]);
    free(names);
    return 0;
}

static int applet_ls(int argc, char **argv) {
    bool opt_l = false, opt_a = false, opt_A = false, opt_h = false, opt_d = false, opt_R = false;
    int i = 1;
    while (i < argc && argv[i][0] == '-' && argv[i][1]) {
        if (strcmp(argv[i], "--") == 0) { i++; break; }
        for (const char *p = argv[i] + 1; *p; p++) {
            if (*p == 'l') opt_l = true;
            else if (*p == 'a') opt_a = true;
            else if (*p == 'A') opt_A = true;
            else if (*p == 'h') opt_h = true;
            else if (*p == 'd') opt_d = true;
            else if (*p == 'R') opt_R = true;
            else if (*p == '1') { /* single column default */ }
        }
        i++;
    }
    if (i == argc) {
        if (opt_d) { ls_print_entry(".", ".", opt_l, opt_h); return 0; }
        return ls_dir(".", opt_l, opt_a, opt_A, opt_h, opt_R, false);
    }
    int errs = 0;
    bool multi = (argc - i) > 1;
    for (int k = i; k < argc; k++) {
        struct stat st;
        if (lstat(argv[k], &st) < 0) {
            fprintf(stderr, "ls: %s: %s\n", argv[k], strerror(errno));
            errs++;
            continue;
        }
        if (S_ISDIR(st.st_mode) && !opt_d) {
            if (k > i) putchar('\n');
            errs += ls_dir(argv[k], opt_l, opt_a, opt_A, opt_h, opt_R, multi || opt_R);
        } else {
            ls_print_entry(argv[k], argv[k], opt_l, opt_h);
        }
    }
    return errs ? 1 : 0;
}

/* ---------- cp (with POSIX mode/uid/gid/xattr/symlink preservation) ---------- */

static void copy_xattrs(const char *src, const char *dst, bool nofollow) {
    int opts = nofollow ? XATTR_NOFOLLOW : 0;
    ssize_t list_sz = listxattr(src, NULL, 0, opts);
    if (list_sz <= 0) return;
    char *names = malloc((size_t)list_sz);
    if (!names) return;
    if (listxattr(src, names, (size_t)list_sz, opts) == list_sz) {
        for (char *p = names; p < names + list_sz; p += strlen(p) + 1) {
            ssize_t vsz = getxattr(src, p, NULL, 0, 0, opts);
            if (vsz < 0) continue;
            void *val = vsz > 0 ? malloc((size_t)vsz) : NULL;
            if (vsz == 0 || (val && getxattr(src, p, val, (size_t)vsz, 0, opts) == vsz)) {
                (void)setxattr(dst, p, val ? val : "", (size_t)vsz, 0, opts);
            }
            free(val);
        }
    }
    free(names);
}

static int copy_entry(const char *src, const char *dst, bool recursive, bool preserve, bool force) {
    struct stat st;
    if (lstat(src, &st) < 0) {
        fprintf(stderr, "cp: %s: %s\n", src, strerror(errno));
        return 1;
    }
    if (S_ISLNK(st.st_mode)) {
        char target[PATH_MAX];
        ssize_t n = readlink(src, target, sizeof(target) - 1);
        if (n < 0) { perror(src); return 1; }
        target[n] = '\0';
        if (force) (void)unlink(dst);
        if (symlink(target, dst) < 0) {
            fprintf(stderr, "cp: symlink %s: %s\n", dst, strerror(errno));
            return 1;
        }
        if (preserve) {
            (void)lchown(dst, st.st_uid, st.st_gid);
            copy_xattrs(src, dst, true);
        }
        return 0;
    }
    if (S_ISDIR(st.st_mode)) {
        if (!recursive) {
            fprintf(stderr, "cp: %s is a directory (not copied)\n", src);
            return 1;
        }
        if (mkdir(dst, st.st_mode & 07777) < 0 && errno != EEXIST) {
            fprintf(stderr, "cp: mkdir %s: %s\n", dst, strerror(errno));
            return 1;
        }
        DIR *d = opendir(src);
        if (!d) { perror(src); return 1; }
        int errs = 0;
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
            char ssub[PATH_MAX], dsub[PATH_MAX];
            snprintf(ssub, sizeof(ssub), "%s/%s", src, de->d_name);
            snprintf(dsub, sizeof(dsub), "%s/%s", dst, de->d_name);
            errs += copy_entry(ssub, dsub, recursive, preserve, force);
        }
        closedir(d);
        if (preserve) {
            (void)chown(dst, st.st_uid, st.st_gid);
            (void)chmod(dst, st.st_mode & 07777);
            struct timeval tv[2] = {{st.st_atime, 0}, {st.st_mtime, 0}};
            (void)utimes(dst, tv);
            copy_xattrs(src, dst, false);
        }
        return errs ? 1 : 0;
    }
    if (force) (void)unlink(dst);
    int in = open(src, O_RDONLY);
    if (in < 0) { fprintf(stderr, "cp: %s: %s\n", src, strerror(errno)); return 1; }
    int out = open(dst, O_WRONLY | O_CREAT | O_TRUNC, st.st_mode & 07777);
    if (out < 0) {
        fprintf(stderr, "cp: %s: %s\n", dst, strerror(errno));
        close(in);
        return 1;
    }
    char buf[65536];
    ssize_t r;
    int err = 0;
    while ((r = read(in, buf, sizeof(buf))) > 0) {
        const char *p = buf;
        ssize_t left = r;
        while (left > 0) {
            ssize_t w = write(out, p, (size_t)left);
            if (w < 0) { err = errno; break; }
            p += w;
            left -= w;
        }
        if (err) break;
    }
    if (r < 0) err = errno;
    if (preserve) {
        (void)fchown(out, st.st_uid, st.st_gid);
        (void)fchmod(out, st.st_mode & 07777);
        struct timeval tv[2] = {{st.st_atime, 0}, {st.st_mtime, 0}};
        (void)futimes(out, tv);
    }
    close(in);
    close(out);
    if (preserve) copy_xattrs(src, dst, false);
    if (err) { fprintf(stderr, "cp: %s: %s\n", dst, strerror(err)); return 1; }
    return 0;
}

static int applet_cp(int argc, char **argv) {
    bool rec = false, pres = false, force = false;
    int i = 1;
    while (i < argc && argv[i][0] == '-' && argv[i][1]) {
        if (strcmp(argv[i], "--") == 0) { i++; break; }
        for (const char *p = argv[i] + 1; *p; p++) {
            if (*p == 'r' || *p == 'R') rec = true;
            else if (*p == 'p') pres = true;
            else if (*p == 'a') { rec = true; pres = true; }
            else if (*p == 'f') force = true;
        }
        i++;
    }
    if (argc - i < 2) {
        fprintf(stderr, "usage: cp [-rRpa f] <src>... <dst>\n");
        return 1;
    }
    const char *dst = argv[argc - 1];
    struct stat dst_st;
    bool dst_is_dir = (stat(dst, &dst_st) == 0 && S_ISDIR(dst_st.st_mode));
    if (argc - i > 2 && !dst_is_dir) {
        fprintf(stderr, "cp: target '%s' is not a directory\n", dst);
        return 1;
    }
    int errs = 0;
    for (int k = i; k < argc - 1; k++) {
        char target[PATH_MAX];
        if (dst_is_dir) {
            char tmp[PATH_MAX];
            strlcpy(tmp, argv[k], sizeof(tmp));
            snprintf(target, sizeof(target), "%s/%s", dst, basename(tmp));
        } else {
            strlcpy(target, dst, sizeof(target));
        }
        errs += copy_entry(argv[k], target, rec, pres, force);
    }
    return errs ? 1 : 0;
}

/* ---------- chmod / chown / stat ---------- */

static mode_t parse_symbolic_mode(mode_t cur, const char *spec) {
    if (isdigit((unsigned char)spec[0])) {
        return (mode_t)strtoul(spec, NULL, 8);
    }
    char *copy = strdup(spec);
    char *save = NULL;
    for (char *part = strtok_r(copy, ",", &save); part; part = strtok_r(NULL, ",", &save)) {
        mode_t who = 0;
        const char *p = part;
        while (*p == 'u' || *p == 'g' || *p == 'o' || *p == 'a') {
            if (*p == 'u') who |= 04700;
            else if (*p == 'g') who |= 02070;
            else if (*p == 'o') who |= 01007;
            else if (*p == 'a') who |= 07777;
            p++;
        }
        if (who == 0) who = 07777;
        char op = *p++;
        if (op != '+' && op != '-' && op != '=') continue;
        mode_t bits = 0;
        while (*p) {
            if (*p == 'r') bits |= 0444;
            else if (*p == 'w') bits |= 0222;
            else if (*p == 'x') bits |= 0111;
            else if (*p == 's') bits |= 06000;
            else if (*p == 't') bits |= 01000;
            p++;
        }
        bits &= who;
        if (op == '+') cur |= bits;
        else if (op == '-') cur &= ~bits;
        else cur = (cur & ~who) | bits;
    }
    free(copy);
    return cur;
}

static int chmod_walk(const char *path, const char *spec, bool rec) {
    struct stat st;
    if (lstat(path, &st) < 0) { perror(path); return 1; }
    if (!S_ISLNK(st.st_mode)) {
        mode_t m = parse_symbolic_mode(st.st_mode & 07777, spec);
        if (chmod(path, m) < 0) { perror(path); return 1; }
    }
    if (rec && S_ISDIR(st.st_mode)) {
        DIR *d = opendir(path);
        if (!d) return 1;
        int errs = 0;
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
            char sub[PATH_MAX];
            snprintf(sub, sizeof(sub), "%s/%s", path, de->d_name);
            errs += chmod_walk(sub, spec, true);
        }
        closedir(d);
        return errs ? 1 : 0;
    }
    return 0;
}

static int applet_chmod(int argc, char **argv) {
    bool rec = false;
    int i = 1;
    while (i < argc && strcmp(argv[i], "-R") == 0) { rec = true; i++; }
    if (argc - i < 2) { fprintf(stderr, "usage: chmod [-R] <mode> <path>...\n"); return 1; }
    const char *spec = argv[i++];
    int errs = 0;
    for (; i < argc; i++) errs += chmod_walk(argv[i], spec, rec);
    return errs ? 1 : 0;
}

static uid_t parse_id(const char *s, bool is_group) {
    if (strcmp(s, "root") == 0 || strcmp(s, "wheel") == 0) return 0;
    if (strcmp(s, "mobile") == 0) return 501;
    if (is_group && strcmp(s, "staff") == 0) return 20;
    return (uid_t)strtoul(s, NULL, 10);
}

static int chown_walk(const char *path, uid_t uid, gid_t gid, bool rec, bool nofollow) {
    int rc = nofollow ? lchown(path, uid, gid) : chown(path, uid, gid);
    if (rc < 0) { perror(path); return 1; }
    struct stat st;
    if (rec && lstat(path, &st) == 0 && S_ISDIR(st.st_mode)) {
        DIR *d = opendir(path);
        if (!d) return 1;
        int errs = 0;
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
            char sub[PATH_MAX];
            snprintf(sub, sizeof(sub), "%s/%s", path, de->d_name);
            errs += chown_walk(sub, uid, gid, true, nofollow);
        }
        closedir(d);
        return errs ? 1 : 0;
    }
    return 0;
}

static int applet_chown(int argc, char **argv) {
    bool rec = false, nofollow = false;
    int i = 1;
    while (i < argc && argv[i][0] == '-' && argv[i][1]) {
        for (const char *p = argv[i] + 1; *p; p++) {
            if (*p == 'R') rec = true;
            else if (*p == 'h') nofollow = true;
        }
        i++;
    }
    if (argc - i < 2) { fprintf(stderr, "usage: chown [-Rh] <uid[:gid]> <path>...\n"); return 1; }
    char spec[128];
    strlcpy(spec, argv[i++], sizeof(spec));
    uid_t uid = (uid_t)-1;
    gid_t gid = (gid_t)-1;
    char *colon = strchr(spec, ':');
    if (colon) {
        *colon = '\0';
        if (spec[0]) uid = parse_id(spec, false);
        if (colon[1]) gid = (gid_t)parse_id(colon + 1, true);
    } else if (spec[0]) {
        uid = parse_id(spec, false);
    }
    int errs = 0;
    for (; i < argc; i++) errs += chown_walk(argv[i], uid, gid, rec, nofollow);
    return errs ? 1 : 0;
}

static int applet_stat(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: stat <path>...\n"); return 1; }
    int errs = 0;
    for (int i = 1; i < argc; i++) {
        struct stat st;
        if (lstat(argv[i], &st) < 0) { perror(argv[i]); errs++; continue; }
        char perm[11];
        fmt_mode(st.st_mode, perm);
        printf("  File: %s\n  Size: %-12llu Blocks: %-8lld Mode: %04o/%s\n  Uid: %u  Gid: %u  Links: %u  Inode: %llu\n",
            argv[i], (unsigned long long)st.st_size, (long long)st.st_blocks,
            (unsigned)(st.st_mode & 07777), perm, (unsigned)st.st_uid, (unsigned)st.st_gid,
            (unsigned)st.st_nlink, (unsigned long long)st.st_ino);
    }
    return errs ? 1 : 0;
}

/* ---------- df / du ---------- */

static int applet_df(int argc, char **argv) {
    bool human = false;
    for (int i = 1; i < argc; i++) if (strcmp(argv[i], "-h") == 0) human = true;
    struct statfs *mnts = NULL;
    int n = getmntinfo(&mnts, MNT_NOWAIT);
    printf("%-24s %10s %10s %10s %5s %s\n", "Filesystem", "Size", "Used", "Avail", "Use%", "Mounted on");
    for (int i = 0; i < n; i++) {
        uint64_t bsize = mnts[i].f_bsize;
        uint64_t total = (uint64_t)mnts[i].f_blocks * bsize;
        uint64_t avail = (uint64_t)mnts[i].f_bavail * bsize;
        uint64_t used = total > (uint64_t)mnts[i].f_bfree * bsize ? total - (uint64_t)mnts[i].f_bfree * bsize : 0;
        unsigned pct = total > 0 ? (unsigned)((used * 100ULL) / total) : 0;
        if (human) {
            char stot[16], sused[16], sav[16];
            fmt_human(total, stot, sizeof(stot));
            fmt_human(used, sused, sizeof(sused));
            fmt_human(avail, sav, sizeof(sav));
            printf("%-24s %10s %10s %10s %4u%% %s\n",
                mnts[i].f_mntfromname, stot, sused, sav, pct, mnts[i].f_mntonname);
        } else {
            printf("%-24s %10llu %10llu %10llu %4u%% %s\n",
                mnts[i].f_mntfromname,
                (unsigned long long)(total / 1024),
                (unsigned long long)(used / 1024),
                (unsigned long long)(avail / 1024),
                pct, mnts[i].f_mntonname);
        }
    }
    return 0;
}

static uint64_t du_walk(const char *path, bool summary, bool human, int depth, int max_depth) {
    struct stat st;
    if (lstat(path, &st) < 0) return 0;
    uint64_t total = (uint64_t)st.st_blocks * 512ULL;
    if (S_ISDIR(st.st_mode)) {
        DIR *d = opendir(path);
        if (d) {
            struct dirent *de;
            while ((de = readdir(d)) != NULL) {
                if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
                char sub[PATH_MAX];
                snprintf(sub, sizeof(sub), "%s/%s", path, de->d_name);
                total += du_walk(sub, summary, human, depth + 1, max_depth);
            }
            closedir(d);
        }
    }
    if ((!summary && (max_depth < 0 || depth <= max_depth) && S_ISDIR(st.st_mode)) || depth == 0) {
        if (human) {
            char hb[16];
            fmt_human(total, hb, sizeof(hb));
            printf("%s\t%s\n", hb, path);
        } else {
            printf("%llu\t%s\n", (unsigned long long)(total / 1024), path);
        }
    }
    return total;
}

static int applet_du(int argc, char **argv) {
    bool summary = false, human = false;
    int max_depth = -1;
    int i = 1;
    while (i < argc && argv[i][0] == '-' && argv[i][1]) {
        if (strcmp(argv[i], "-d") == 0 && i + 1 < argc) { max_depth = atoi(argv[++i]); i++; continue; }
        for (const char *p = argv[i] + 1; *p; p++) {
            if (*p == 's') summary = true;
            else if (*p == 'h') human = true;
        }
        i++;
    }
    if (i == argc) { du_walk(".", summary, human, 0, max_depth); return 0; }
    for (; i < argc; i++) du_walk(argv[i], summary, human, 0, max_depth);
    return 0;
}

/* ---------- find / grep ---------- */

static void find_walk(const char *path, int depth, int max_depth, const char *name_pat, bool icase, char type_c) {
    struct stat st;
    if (lstat(path, &st) < 0) return;

    bool match = true;
    if (type_c) {
        if (type_c == 'f' && !S_ISREG(st.st_mode)) match = false;
        else if (type_c == 'd' && !S_ISDIR(st.st_mode)) match = false;
        else if (type_c == 'l' && !S_ISLNK(st.st_mode)) match = false;
    }
    if (match && name_pat) {
        const char *base = strrchr(path, '/');
        base = base ? base + 1 : path;
        int flags = icase ? FNM_CASEFOLD : 0;
        if (fnmatch(name_pat, base, flags) != 0) match = false;
    }
    if (match) printf("%s\n", path);

    if (S_ISDIR(st.st_mode) && (max_depth < 0 || depth < max_depth)) {
        DIR *d = opendir(path);
        if (!d) return;
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
            char sub[PATH_MAX];
            if (strcmp(path, "/") == 0) snprintf(sub, sizeof(sub), "/%s", de->d_name);
            else snprintf(sub, sizeof(sub), "%s/%s", path, de->d_name);
            find_walk(sub, depth + 1, max_depth, name_pat, icase, type_c);
        }
        closedir(d);
    }
}

static int applet_find(int argc, char **argv) {
    const char *root = ".";
    int i = 1;
    if (i < argc && argv[i][0] != '-') root = argv[i++];
    const char *name_pat = NULL;
    bool icase = false;
    char type_c = 0;
    int max_depth = -1;
    while (i < argc) {
        if (strcmp(argv[i], "-name") == 0 && i + 1 < argc) { name_pat = argv[++i]; icase = false; }
        else if (strcmp(argv[i], "-iname") == 0 && i + 1 < argc) { name_pat = argv[++i]; icase = true; }
        else if (strcmp(argv[i], "-type") == 0 && i + 1 < argc) { type_c = argv[++i][0]; }
        else if (strcmp(argv[i], "-maxdepth") == 0 && i + 1 < argc) { max_depth = atoi(argv[++i]); }
        i++;
    }
    find_walk(root, 0, max_depth, name_pat, icase, type_c);
    return 0;
}

typedef struct {
    regex_t re;
    bool opt_n, opt_v, opt_l, opt_c, show_file;
    bool any_match;
} grep_ctx_t;

static void grep_stream(FILE *f, const char *name, grep_ctx_t *ctx) {
    char *line = NULL;
    size_t cap = 0;
    ssize_t len;
    unsigned long lno = 0, matches = 0;
    while ((len = getline(&line, &cap, f)) >= 0) {
        lno++;
        if (len > 0 && line[len - 1] == '\n') line[len - 1] = '\0';
        bool m = (regexec(&ctx->re, line, 0, NULL, 0) == 0);
        if (ctx->opt_v) m = !m;
        if (m) {
            matches++;
            ctx->any_match = true;
            if (ctx->opt_l) { printf("%s\n", name); break; }
            if (!ctx->opt_c) {
                if (ctx->show_file) printf("%s:", name);
                if (ctx->opt_n) printf("%lu:", lno);
                printf("%s\n", line);
            }
        }
    }
    if (ctx->opt_c && !ctx->opt_l) {
        if (ctx->show_file) printf("%s:", name);
        printf("%lu\n", matches);
    }
    free(line);
}

static void grep_path(const char *path, bool rec, grep_ctx_t *ctx) {
    struct stat st;
    if (lstat(path, &st) < 0) { fprintf(stderr, "grep: %s: %s\n", path, strerror(errno)); return; }
    if (S_ISDIR(st.st_mode)) {
        if (!rec) return;
        DIR *d = opendir(path);
        if (!d) return;
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
            char sub[PATH_MAX];
            snprintf(sub, sizeof(sub), "%s/%s", path, de->d_name);
            grep_path(sub, true, ctx);
        }
        closedir(d);
        return;
    }
    if (!S_ISREG(st.st_mode)) return;
    FILE *f = fopen(path, "r");
    if (!f) return;
    grep_stream(f, path, ctx);
    fclose(f);
}

static int applet_grep(int argc, char **argv) {
    int cflags = REG_NOSUB;
    bool rec = false;
    grep_ctx_t ctx;
    memset(&ctx, 0, sizeof(ctx));
    int i = 1;
    while (i < argc && argv[i][0] == '-' && argv[i][1]) {
        if (strcmp(argv[i], "--") == 0) { i++; break; }
        for (const char *p = argv[i] + 1; *p; p++) {
            if (*p == 'i') cflags |= REG_ICASE;
            else if (*p == 'E') cflags |= REG_EXTENDED;
            else if (*p == 'n') ctx.opt_n = true;
            else if (*p == 'v') ctx.opt_v = true;
            else if (*p == 'l') ctx.opt_l = true;
            else if (*p == 'c') ctx.opt_c = true;
            else if (*p == 'r' || *p == 'R') rec = true;
        }
        i++;
    }
    if (i >= argc) { fprintf(stderr, "usage: grep [-iEnvclr] <pattern> [file...]\n"); return 2; }
    if (regcomp(&ctx.re, argv[i++], cflags) != 0) {
        fprintf(stderr, "grep: invalid regex\n");
        return 2;
    }
    if (i == argc) {
        grep_stream(stdin, "(standard input)", &ctx);
    } else {
        ctx.show_file = rec || (argc - i) > 1;
        for (; i < argc; i++) grep_path(argv[i], rec, &ctx);
    }
    regfree(&ctx.re);
    return ctx.any_match ? 0 : 1;
}

/* ---------- head / tail / wc / cut / sort / uniq / tr ---------- */

static int applet_head(int argc, char **argv) {
    long nlines = 10;
    int i = 1;
    if (i < argc && strcmp(argv[i], "-n") == 0 && i + 1 < argc) { nlines = atol(argv[i + 1]); i += 2; }
    else if (i < argc && argv[i][0] == '-' && isdigit((unsigned char)argv[i][1])) { nlines = atol(argv[i] + 1); i++; }
    FILE *f = (i < argc) ? fopen(argv[i], "r") : stdin;
    if (!f) { perror(argv[i]); return 1; }
    char *line = NULL; size_t cap = 0;
    for (long l = 0; l < nlines && getline(&line, &cap, f) >= 0; l++) fputs(line, stdout);
    free(line);
    if (f != stdin) fclose(f);
    return 0;
}

static int applet_tail(int argc, char **argv) {
    long nlines = 10;
    long nbytes = -1;
    int i = 1;
    while (i < argc && argv[i][0] == '-' && argv[i][1]) {
        if (strcmp(argv[i], "-n") == 0 && i + 1 < argc) { nlines = atol(argv[i + 1]); i += 2; }
        else if (strcmp(argv[i], "-c") == 0 && i + 1 < argc) { nbytes = atol(argv[i + 1]); i += 2; }
        else if (isdigit((unsigned char)argv[i][1])) { nlines = atol(argv[i] + 1); i++; }
        else break;
    }
    FILE *f = (i < argc) ? fopen(argv[i], "r") : stdin;
    if (!f) { perror(argv[i]); return 1; }
    if (nbytes >= 0) {
        size_t cap = 4096, len = 0;
        char *buf = malloc(cap);
        size_t r;
        while ((r = fread(buf + len, 1, cap - len, f)) > 0) {
            len += r;
            if (len == cap) { cap *= 2; buf = realloc(buf, cap); }
        }
        size_t start = (size_t)nbytes < len ? len - (size_t)nbytes : 0;
        fwrite(buf + start, 1, len - start, stdout);
        free(buf);
    } else if (nlines > 0) {
        char **ring = calloc((size_t)nlines, sizeof(char *));
        size_t idx = 0, total = 0;
        char *line = NULL; size_t cap = 0;
        while (getline(&line, &cap, f) >= 0) {
            free(ring[idx]);
            ring[idx] = strdup(line);
            idx = (idx + 1) % (size_t)nlines;
            total++;
        }
        free(line);
        size_t count = total < (size_t)nlines ? total : (size_t)nlines;
        size_t start = total < (size_t)nlines ? 0 : idx;
        for (size_t k = 0; k < count; k++) {
            char *s = ring[(start + k) % (size_t)nlines];
            if (s) fputs(s, stdout);
        }
        for (long k = 0; k < nlines; k++) free(ring[k]);
        free(ring);
    }
    if (f != stdin) fclose(f);
    return 0;
}

static int applet_wc(int argc, char **argv) {
    bool fl = false, fw = false, fc = false;
    int i = 1;
    while (i < argc && argv[i][0] == '-' && argv[i][1]) {
        for (const char *p = argv[i] + 1; *p; p++) {
            if (*p == 'l') fl = true;
            else if (*p == 'w') fw = true;
            else if (*p == 'c') fc = true;
        }
        i++;
    }
    if (!fl && !fw && !fc) fl = fw = fc = true;
    int nfiles = argc - i;
    for (int k = 0; k < (nfiles ? nfiles : 1); k++) {
        const char *name = nfiles ? argv[i + k] : NULL;
        FILE *f = name ? fopen(name, "r") : stdin;
        if (!f) { perror(name); continue; }
        unsigned long lines = 0, words = 0, bytes = 0;
        int c, inw = 0;
        while ((c = fgetc(f)) != EOF) {
            bytes++;
            if (c == '\n') lines++;
            if (isspace(c)) inw = 0;
            else if (!inw) { inw = 1; words++; }
        }
        if (f != stdin) fclose(f);
        if (fl) printf("%8lu", lines);
        if (fw) printf("%8lu", words);
        if (fc) printf("%8lu", bytes);
        if (name) printf(" %s", name);
        putchar('\n');
    }
    return 0;
}

static int applet_cut(int argc, char **argv) {
    char delim = '\t';
    int field = 1;
    int i = 1;
    while (i < argc && argv[i][0] == '-' && argv[i][1]) {
        if (strcmp(argv[i], "-d") == 0 && i + 1 < argc) { delim = argv[++i][0]; }
        else if (strncmp(argv[i], "-d", 2) == 0 && argv[i][2]) { delim = argv[i][2]; }
        else if (strcmp(argv[i], "-f") == 0 && i + 1 < argc) { field = atoi(argv[++i]); }
        else if (strncmp(argv[i], "-f", 2) == 0 && argv[i][2]) { field = atoi(argv[i] + 2); }
        i++;
    }
    FILE *f = (i < argc) ? fopen(argv[i], "r") : stdin;
    if (!f) { perror(argv[i]); return 1; }
    char *line = NULL; size_t cap = 0; ssize_t len;
    while ((len = getline(&line, &cap, f)) >= 0) {
        if (len > 0 && line[len - 1] == '\n') line[len - 1] = '\0';
        int cur = 1;
        char *p = line;
        while (p && cur < field) {
            char *next = strchr(p, delim);
            if (!next) { p = NULL; break; }
            p = next + 1;
            cur++;
        }
        if (p) {
            char *end = strchr(p, delim);
            if (end) *end = '\0';
            puts(p);
        } else {
            putchar('\n');
        }
    }
    free(line);
    if (f != stdin) fclose(f);
    return 0;
}

static bool g_sort_rev = false;
static bool g_sort_num = false;
static int cmp_sort(const void *a, const void *b) {
    const char *sa = *(const char *const *)a;
    const char *sb = *(const char *const *)b;
    int r = g_sort_num ? (strtod(sa, NULL) > strtod(sb, NULL) ? 1 : (strtod(sa, NULL) < strtod(sb, NULL) ? -1 : 0))
                       : strcmp(sa, sb);
    return g_sort_rev ? -r : r;
}

static int applet_sort(int argc, char **argv) {
    bool uniq = false;
    g_sort_rev = false; g_sort_num = false;
    int i = 1;
    while (i < argc && argv[i][0] == '-' && argv[i][1]) {
        for (const char *p = argv[i] + 1; *p; p++) {
            if (*p == 'r') g_sort_rev = true;
            else if (*p == 'u') uniq = true;
            else if (*p == 'n') g_sort_num = true;
        }
        i++;
    }
    FILE *f = (i < argc) ? fopen(argv[i], "r") : stdin;
    if (!f) { perror(argv[i]); return 1; }
    char **lines = NULL; size_t n = 0, cap = 0;
    char *line = NULL; size_t lcap = 0;
    while (getline(&line, &lcap, f) >= 0) {
        if (n == cap) { cap = cap ? cap * 2 : 64; lines = realloc(lines, cap * sizeof(char *)); }
        lines[n++] = strdup(line);
    }
    free(line);
    if (f != stdin) fclose(f);
    qsort(lines, n, sizeof(char *), cmp_sort);
    for (size_t k = 0; k < n; k++) {
        if (uniq && k > 0 && strcmp(lines[k], lines[k - 1]) == 0) continue;
        fputs(lines[k], stdout);
    }
    for (size_t k = 0; k < n; k++) free(lines[k]);
    free(lines);
    return 0;
}

static int applet_uniq(int argc, char **argv) {
    bool opt_c = false;
    int i = 1;
    if (i < argc && strcmp(argv[i], "-c") == 0) { opt_c = true; i++; }
    FILE *f = (i < argc) ? fopen(argv[i], "r") : stdin;
    if (!f) { perror(argv[i]); return 1; }
    char *prev = NULL, *line = NULL;
    size_t cap = 0;
    unsigned long cnt = 0;
    while (getline(&line, &cap, f) >= 0) {
        if (prev && strcmp(prev, line) == 0) {
            cnt++;
        } else {
            if (prev) {
                if (opt_c) printf("%7lu %s", cnt, prev);
                else fputs(prev, stdout);
                free(prev);
            }
            prev = strdup(line);
            cnt = 1;
        }
    }
    if (prev) {
        if (opt_c) printf("%7lu %s", cnt, prev);
        else fputs(prev, stdout);
        free(prev);
    }
    free(line);
    if (f != stdin) fclose(f);
    return 0;
}

static int applet_tr(int argc, char **argv) {
    bool del = false;
    int i = 1;
    if (i < argc && strcmp(argv[i], "-d") == 0) { del = true; i++; }
    if (i >= argc || (!del && i + 1 >= argc)) { fprintf(stderr, "usage: tr [-d] set1 [set2]\n"); return 1; }
    const char *s1 = argv[i];
    const char *s2 = del ? "" : argv[i + 1];
    size_t l1 = strlen(s1), l2 = strlen(s2);
    int c;
    while ((c = getchar()) != EOF) {
        const char *pos = strchr(s1, c);
        if (pos) {
            if (del) continue;
            size_t idx = (size_t)(pos - s1);
            if (l2 > 0) c = (unsigned char)s2[idx < l2 ? idx : l2 - 1];
        }
        (void)l1;
        putchar(c);
    }
    return 0;
}

/* ---------- Small POSIX helpers ---------- */

static int applet_touch(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        int fd = open(argv[i], O_WRONLY | O_CREAT, 0666);
        if (fd < 0) { perror(argv[i]); return 1; }
        close(fd);
        (void)utimes(argv[i], NULL);
    }
    return 0;
}

static int applet_readlink(int argc, char **argv) {
    bool canon = false;
    int i = 1;
    if (i < argc && strcmp(argv[i], "-f") == 0) { canon = true; i++; }
    if (i >= argc) return 1;
    char buf[PATH_MAX];
    if (canon) {
        if (!realpath(argv[i], buf)) { perror(argv[i]); return 1; }
        puts(buf);
        return 0;
    }
    ssize_t n = readlink(argv[i], buf, sizeof(buf) - 1);
    if (n < 0) return 1;
    buf[n] = '\0';
    puts(buf);
    return 0;
}

static int applet_realpath(int argc, char **argv) {
    if (argc < 2) return 1;
    char buf[PATH_MAX];
    if (!realpath(argv[1], buf)) { perror(argv[1]); return 1; }
    puts(buf);
    return 0;
}

static int applet_basename(int argc, char **argv) {
    if (argc < 2) return 1;
    char tmp[PATH_MAX];
    strlcpy(tmp, argv[1], sizeof(tmp));
    char *b = basename(tmp);
    if (argc >= 3) {
        size_t bl = strlen(b), sl = strlen(argv[2]);
        if (bl > sl && strcmp(b + bl - sl, argv[2]) == 0) b[bl - sl] = '\0';
    }
    puts(b);
    return 0;
}

static int applet_dirname(int argc, char **argv) {
    if (argc < 2) return 1;
    char tmp[PATH_MAX];
    strlcpy(tmp, argv[1], sizeof(tmp));
    puts(dirname(tmp));
    return 0;
}

static int applet_pwd(int argc, char **argv) {
    (void)argc; (void)argv;
    char cwd[PATH_MAX];
    if (!getcwd(cwd, sizeof(cwd))) { perror("pwd"); return 1; }
    puts(cwd);
    return 0;
}

static int applet_id(int argc, char **argv) {
    (void)argc; (void)argv;
    printf("uid=%u(%s) gid=%u(%s)\n",
        (unsigned)getuid(), getuid() == 0 ? "root" : "user",
        (unsigned)getgid(), getgid() == 0 ? "wheel" : "group");
    return 0;
}

static int applet_whoami(int argc, char **argv) {
    (void)argc; (void)argv;
    puts(getuid() == 0 ? "root" : "user");
    return 0;
}

static int applet_uname(int argc, char **argv) {
    struct utsname u;
    if (uname(&u) < 0) { perror("uname"); return 1; }
    bool s = false, n = false, r = false, v = false, m = false;
    if (argc == 1) s = true;
    for (int i = 1; i < argc; i++) {
        if (argv[i][0] != '-') continue;
        for (const char *p = argv[i] + 1; *p; p++) {
            if (*p == 'a') s = n = r = v = m = true;
            else if (*p == 's') s = true;
            else if (*p == 'n') n = true;
            else if (*p == 'r') r = true;
            else if (*p == 'v') v = true;
            else if (*p == 'm' || *p == 'p') m = true;
        }
    }
    bool first = true;
    if (s) { printf("%s%s", first ? "" : " ", u.sysname); first = false; }
    if (n) { printf("%s%s", first ? "" : " ", u.nodename); first = false; }
    if (r) { printf("%s%s", first ? "" : " ", u.release); first = false; }
    if (v) { printf("%s%s", first ? "" : " ", u.version); first = false; }
    if (m) { printf("%s%s", first ? "" : " ", u.machine); }
    putchar('\n');
    return 0;
}

static int applet_env(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[0], "printenv") == 0) {
        const char *v = getenv(argv[1]);
        if (!v) return 1;
        puts(v);
        return 0;
    }
    for (char **e = environ; e && *e; e++) puts(*e);
    return 0;
}

static int applet_sleep(int argc, char **argv) {
    if (argc < 2) return 1;
    double secs = strtod(argv[1], NULL);
    if (secs > 0) usleep((useconds_t)(secs * 1000000.0));
    return 0;
}

static int applet_sync(int argc, char **argv) {
    (void)argc; (void)argv;
    sync();
    return 0;
}

static int applet_date(int argc, char **argv) {
    (void)argc; (void)argv;
    time_t now = time(NULL);
    char buf[64];
    ctime_r(&now, buf);
    fputs(buf, stdout);
    return 0;
}

static int applet_clear(int argc, char **argv) {
    (void)argc; (void)argv;
    fputs("\033[2J\033[H", stdout);
    return 0;
}

static int applet_xxd(int argc, char **argv) {
    FILE *f = (argc > 1) ? fopen(argv[1], "rb") : stdin;
    if (!f) { perror(argv[1]); return 1; }
    uint8_t buf[16];
    size_t off = 0, r;
    while ((r = fread(buf, 1, 16, f)) > 0) {
        printf("%08zx: ", off);
        for (size_t i = 0; i < 16; i++) {
            if (i < r) printf("%02x", buf[i]);
            else fputs("  ", stdout);
            if (i % 2 == 1) putchar(' ');
        }
        putchar(' ');
        for (size_t i = 0; i < r; i++) putchar(isprint(buf[i]) ? buf[i] : '.');
        putchar('\n');
        off += r;
    }
    if (f != stdin) fclose(f);
    return 0;
}

static int applet_sha256sum(int argc, char **argv) {
    int i = 1;
    if (i < argc && strcmp(argv[i], "-a") == 0 && i + 1 < argc) i += 2;
    int nfiles = argc - i;
    for (int k = 0; k < (nfiles ? nfiles : 1); k++) {
        const char *name = nfiles ? argv[i + k] : "-";
        FILE *f = (strcmp(name, "-") == 0) ? stdin : fopen(name, "rb");
        if (!f) { perror(name); return 1; }
        CC_SHA256_CTX ctx;
        CC_SHA256_Init(&ctx);
        uint8_t buf[65536];
        size_t r;
        while ((r = fread(buf, 1, sizeof(buf), f)) > 0) {
            CC_SHA256_Update(&ctx, buf, (CC_LONG)r);
        }
        uint8_t dig[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(dig, &ctx);
        if (f != stdin) fclose(f);
        for (int b = 0; b < CC_SHA256_DIGEST_LENGTH; b++) printf("%02x", dig[b]);
        printf("  %s\n", name);
    }
    return 0;
}

static int applet_which(int argc, char **argv) {
    const char *path = getenv("PATH");
    if (!path) path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
    int rc = 0;
    for (int i = 1; i < argc; i++) {
        bool found = false;
        if (strchr(argv[i], '/')) {
            if (access(argv[i], X_OK) == 0) { puts(argv[i]); found = true; }
        } else {
            char *copy = strdup(path);
            char *save = NULL;
            for (char *dir = strtok_r(copy, ":", &save); dir; dir = strtok_r(NULL, ":", &save)) {
                char cand[PATH_MAX];
                snprintf(cand, sizeof(cand), "%s/%s", dir, argv[i]);
                struct stat st;
                if (stat(cand, &st) == 0 && !S_ISDIR(st.st_mode) && access(cand, X_OK) == 0) {
                    puts(cand);
                    found = true;
                    break;
                }
            }
            free(copy);
        }
        if (!found) rc = 1;
    }
    return rc;
}

static int applet_dd(int argc, char **argv) {
    const char *ifp = NULL, *ofp = NULL;
    size_t bs = 512;
    long count = -1, skip = 0;
    for (int i = 1; i < argc; i++) {
        if (strncmp(argv[i], "if=", 3) == 0) ifp = argv[i] + 3;
        else if (strncmp(argv[i], "of=", 3) == 0) ofp = argv[i] + 3;
        else if (strncmp(argv[i], "bs=", 3) == 0) {
            char *end = NULL;
            bs = (size_t)strtoull(argv[i] + 3, &end, 10);
            if (*end == 'k' || *end == 'K') bs *= 1024;
            else if (*end == 'm' || *end == 'M') bs *= 1024 * 1024;
        }
        else if (strncmp(argv[i], "count=", 6) == 0) count = atol(argv[i] + 6);
        else if (strncmp(argv[i], "skip=", 5) == 0) skip = atol(argv[i] + 5);
    }
    int in = ifp ? open(ifp, O_RDONLY) : STDIN_FILENO;
    if (in < 0) { perror(ifp); return 1; }
    int out = ofp ? open(ofp, O_WRONLY | O_CREAT | O_TRUNC, 0666) : STDOUT_FILENO;
    if (out < 0) { perror(ofp); if (ifp) close(in); return 1; }
    if (skip > 0) (void)lseek(in, (off_t)skip * (off_t)bs, SEEK_SET);
    uint8_t *buf = malloc(bs ? bs : 512);
    size_t total = 0;
    long blocks = 0;
    while (count < 0 || blocks < count) {
        ssize_t r = read(in, buf, bs);
        if (r <= 0) break;
        ssize_t w = write(out, buf, (size_t)r);
        if (w < 0) { perror("write"); break; }
        total += (size_t)w;
        blocks++;
    }
    free(buf);
    if (ifp) close(in);
    if (ofp) close(out);
    fprintf(stderr, "%ld records copied (%zu bytes)\n", blocks, total);
    return 0;
}

static int applet_kill(int argc, char **argv) {
    int sig = SIGTERM;
    int i = 1;
    if (i < argc && argv[i][0] == '-') {
        if (strcmp(argv[i], "-9") == 0 || strcmp(argv[i], "-KILL") == 0) sig = SIGKILL;
        else if (strcmp(argv[i], "-TERM") == 0) sig = SIGTERM;
        else if (strcmp(argv[i], "-HUP") == 0) sig = SIGHUP;
        else if (strcmp(argv[i], "-INT") == 0) sig = SIGINT;
        else sig = atoi(argv[i] + 1);
        i++;
    }
    int errs = 0;
    for (; i < argc; i++) {
        if (kill((pid_t)atoi(argv[i]), sig) < 0) { perror(argv[i]); errs++; }
    }
    return errs ? 1 : 0;
}

static int applet_ps(int argc, char **argv) {
    (void)argc; (void)argv;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t sz = 0;
    if (sysctl(mib, 4, NULL, &sz, NULL, 0) < 0) { perror("sysctl"); return 1; }
    struct kinfo_proc *procs = malloc(sz);
    if (!procs) return 1;
    if (sysctl(mib, 4, procs, &sz, NULL, 0) < 0) { free(procs); perror("sysctl"); return 1; }
    size_t count = sz / sizeof(struct kinfo_proc);
    printf("%6s %6s %5s %s\n", "PID", "PPID", "UID", "COMM");
    for (size_t i = 0; i < count; i++) {
        printf("%6d %6d %5u %s\n",
            (int)procs[i].kp_proc.p_pid,
            (int)procs[i].kp_eproc.e_ppid,
            (unsigned)procs[i].kp_eproc.e_ucred.cr_uid,
            procs[i].kp_proc.p_comm);
    }
    free(procs);
    return 0;
}

static int applet_ifconfig(int argc, char **argv) {
    (void)argc; (void)argv;
    struct ifaddrs *ifas = NULL;
    if (getifaddrs(&ifas) < 0) { perror("getifaddrs"); return 1; }
    for (struct ifaddrs *p = ifas; p; p = p->ifa_next) {
        if (!p->ifa_addr) continue;
        if (p->ifa_addr->sa_family == AF_INET) {
            char ip[INET_ADDRSTRLEN];
            inet_ntop(AF_INET, &((struct sockaddr_in *)p->ifa_addr)->sin_addr, ip, sizeof(ip));
            printf("%-10s flags=0x%x inet %s\n", p->ifa_name, p->ifa_flags, ip);
        } else if (p->ifa_addr->sa_family == AF_INET6) {
            char ip[INET6_ADDRSTRLEN];
            inet_ntop(AF_INET6, &((struct sockaddr_in6 *)p->ifa_addr)->sin6_addr, ip, sizeof(ip));
            printf("%-10s flags=0x%x inet6 %s\n", p->ifa_name, p->ifa_flags, ip);
        }
    }
    freeifaddrs(ifas);
    return 0;
}

/* ---------- gzip / gunzip / zcat ---------- */

static int applet_gzip(int argc, char **argv, bool decompress, bool to_stdout) {
    int i = 1;
    while (i < argc && argv[i][0] == '-' && argv[i][1]) {
        for (const char *p = argv[i] + 1; *p; p++) {
            if (*p == 'd') decompress = true;
            else if (*p == 'c') to_stdout = true;
        }
        i++;
    }
    if (i == argc) to_stdout = true;

    if (to_stdout) {
        int in_fd = (i < argc && strcmp(argv[i], "-") != 0) ? open(argv[i], O_RDONLY) : STDIN_FILENO;
        if (in_fd < 0) { perror(argv[i]); return 1; }
        if (decompress) {
            gzFile gz = gzdopen(in_fd, "rb");
            if (!gz) { if (in_fd != STDIN_FILENO) close(in_fd); return 1; }
            char buf[32768];
            int r;
            while ((r = gzread(gz, buf, sizeof(buf))) > 0) (void)write(STDOUT_FILENO, buf, (size_t)r);
            gzclose(gz);
        } else {
            gzFile gz = gzdopen(dup(STDOUT_FILENO), "wb");
            if (!gz) { if (in_fd != STDIN_FILENO) close(in_fd); return 1; }
            char buf[32768];
            ssize_t r;
            while ((r = read(in_fd, buf, sizeof(buf))) > 0) (void)gzwrite(gz, buf, (unsigned)r);
            gzclose(gz);
            if (in_fd != STDIN_FILENO) close(in_fd);
        }
        return 0;
    }

    for (; i < argc; i++) {
        char outp[PATH_MAX];
        if (decompress) {
            strlcpy(outp, argv[i], sizeof(outp));
            size_t l = strlen(outp);
            if (l > 3 && strcmp(outp + l - 3, ".gz") == 0) outp[l - 3] = '\0';
            else strcat(outp, ".out");
            gzFile gz = gzopen(argv[i], "rb");
            if (!gz) { perror(argv[i]); return 1; }
            int out = open(outp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
            if (out < 0) { gzclose(gz); perror(outp); return 1; }
            char buf[32768]; int r;
            while ((r = gzread(gz, buf, sizeof(buf))) > 0) (void)write(out, buf, (size_t)r);
            close(out); gzclose(gz); unlink(argv[i]);
        } else {
            snprintf(outp, sizeof(outp), "%s.gz", argv[i]);
            int in = open(argv[i], O_RDONLY);
            if (in < 0) { perror(argv[i]); return 1; }
            gzFile gz = gzopen(outp, "wb");
            if (!gz) { close(in); perror(outp); return 1; }
            char buf[32768]; ssize_t r;
            while ((r = read(in, buf, sizeof(buf))) > 0) (void)gzwrite(gz, buf, (unsigned)r);
            gzclose(gz); close(in); unlink(argv[i]);
        }
    }
    return 0;
}

/* ---------- tar (ustar + optional -z gzip, preserving mode/uid/gid/symlinks) ---------- */

typedef struct {
    char name[100];
    char mode[8];
    char uid[8];
    char gid[8];
    char size[12];
    char mtime[12];
    char chksum[8];
    char typeflag;
    char linkname[100];
    char magic[6];
    char version[2];
    char uname[32];
    char gname[32];
    char devmajor[8];
    char devminor[8];
    char prefix[155];
    char pad[12];
} tar_hdr_t;

typedef struct {
    bool use_gz;
    int fd;
    gzFile gz;
} tar_io_t;

static ssize_t tar_read_exact(tar_io_t *io, void *buf, size_t n) {
    uint8_t *p = buf;
    size_t got = 0;
    while (got < n) {
        ssize_t r = io->use_gz ? gzread(io->gz, p + got, (unsigned)(n - got))
                               : read(io->fd, p + got, n - got);
        if (r <= 0) return (ssize_t)got;
        got += (size_t)r;
    }
    return (ssize_t)got;
}

static bool tar_write_all(tar_io_t *io, const void *buf, size_t n) {
    const uint8_t *p = buf;
    size_t sent = 0;
    while (sent < n) {
        ssize_t w = io->use_gz ? gzwrite(io->gz, p + sent, (unsigned)(n - sent))
                               : write(io->fd, p + sent, n - sent);
        if (w <= 0) return false;
        sent += (size_t)w;
    }
    return true;
}

static uint64_t tar_parse_oct(const char *s, size_t n) {
    uint64_t v = 0;
    for (size_t i = 0; i < n && s[i]; i++) {
        if (s[i] >= '0' && s[i] <= '7') v = (v << 3) | (uint64_t)(s[i] - '0');
    }
    return v;
}

static void mkdirs_parent(const char *path) {
    char tmp[PATH_MAX];
    strlcpy(tmp, path, sizeof(tmp));
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            (void)mkdir(tmp, 0755);
            *p = '/';
        }
    }
}

static void tar_write_entry(tar_io_t *io, const char *path, bool verbose) {
    struct stat st;
    if (lstat(path, &st) < 0) { perror(path); return; }
    if (verbose) fprintf(stderr, "%s\n", path);

    tar_hdr_t h;
    memset(&h, 0, sizeof(h));
    const char *rel = path;
    while (rel[0] == '.' && rel[1] == '/') rel += 2;
    while (*rel == '/') rel++;
    if (!*rel) rel = ".";

    size_t rlen = strlen(rel);
    if (rlen <= 100) {
        memcpy(h.name, rel, rlen);
    } else {
        const char *slash = strrchr(rel, '/');
        if (slash && (size_t)(slash - rel) <= 155 && strlen(slash + 1) <= 100) {
            memcpy(h.prefix, rel, (size_t)(slash - rel));
            memcpy(h.name, slash + 1, strlen(slash + 1));
        } else {
            strncpy(h.name, rel, sizeof(h.name));
        }
    }
    snprintf(h.mode, sizeof(h.mode), "%07o", (unsigned)(st.st_mode & 07777));
    snprintf(h.uid, sizeof(h.uid), "%07o", (unsigned)st.st_uid);
    snprintf(h.gid, sizeof(h.gid), "%07o", (unsigned)st.st_gid);
    snprintf(h.mtime, sizeof(h.mtime), "%011llo", (unsigned long long)st.st_mtime);
    memcpy(h.magic, "ustar", 6);
    memcpy(h.version, "00", 2);

    uint64_t fsize = 0;
    if (S_ISDIR(st.st_mode)) {
        h.typeflag = '5';
    } else if (S_ISLNK(st.st_mode)) {
        h.typeflag = '2';
        ssize_t n = readlink(path, h.linkname, sizeof(h.linkname) - 1);
        if (n > 0) h.linkname[n] = '\0';
    } else if (S_ISREG(st.st_mode)) {
        h.typeflag = '0';
        fsize = (uint64_t)st.st_size;
    } else {
        return;
    }
    snprintf(h.size, sizeof(h.size), "%011llo", (unsigned long long)fsize);
    memset(h.chksum, ' ', sizeof(h.chksum));
    unsigned sum = 0;
    const uint8_t *raw = (const uint8_t *)&h;
    for (size_t i = 0; i < 512; i++) sum += raw[i];
    snprintf(h.chksum, sizeof(h.chksum), "%06o", sum);
    h.chksum[6] = '\0';
    h.chksum[7] = ' ';
    (void)tar_write_all(io, &h, 512);

    if (S_ISREG(st.st_mode) && fsize > 0) {
        int fd = open(path, O_RDONLY);
        if (fd >= 0) {
            uint8_t buf[32768];
            uint64_t left = fsize;
            while (left > 0) {
                size_t want = left > sizeof(buf) ? sizeof(buf) : (size_t)left;
                ssize_t r = read(fd, buf, want);
                if (r <= 0) break;
                (void)tar_write_all(io, buf, (size_t)r);
                left -= (uint64_t)r;
            }
            close(fd);
        }
        size_t rem = (size_t)(fsize % 512);
        if (rem) {
            uint8_t zeros[512];
            memset(zeros, 0, sizeof(zeros));
            (void)tar_write_all(io, zeros, 512 - rem);
        }
    }

    if (S_ISDIR(st.st_mode)) {
        DIR *d = opendir(path);
        if (!d) return;
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
            char sub[PATH_MAX];
            snprintf(sub, sizeof(sub), "%s/%s", path, de->d_name);
            tar_write_entry(io, sub, verbose);
        }
        closedir(d);
    }
}

static int applet_tar(int argc, char **argv) {
    char mode = 0;
    bool verbose = false, use_gz = false, preserve = false;
    const char *file = "-";
    const char *chdir_to = NULL;
    int i = 1;
    if (i < argc && argv[i][0] != '-') {
        /* Legacy tar flags without leading dash (e.g. tar xzf -) */
        for (const char *p = argv[i]; *p; p++) {
            if (*p == 'c' || *p == 'x' || *p == 't') mode = *p;
            else if (*p == 'v') verbose = true;
            else if (*p == 'z') use_gz = true;
            else if (*p == 'p') preserve = true;
            else if (*p == 'f' && i + 1 < argc) file = argv[++i];
        }
        i++;
    }
    while (i < argc && argv[i][0] == '-' && argv[i][1]) {
        if (strcmp(argv[i], "-C") == 0 && i + 1 < argc) { chdir_to = argv[++i]; i++; continue; }
        if (strcmp(argv[i], "-f") == 0 && i + 1 < argc) { file = argv[++i]; i++; continue; }
        for (const char *p = argv[i] + 1; *p; p++) {
            if (*p == 'c' || *p == 'x' || *p == 't') mode = *p;
            else if (*p == 'v') verbose = true;
            else if (*p == 'z') use_gz = true;
            else if (*p == 'p') preserve = true;
            else if (*p == 'f') {
                if (p[1]) { file = p + 1; break; }
                else if (i + 1 < argc) file = argv[++i];
            } else if (*p == 'C') {
                if (p[1]) { chdir_to = p + 1; break; }
                else if (i + 1 < argc) chdir_to = argv[++i];
            }
        }
        i++;
    }
    if (!mode) { fprintf(stderr, "usage: tar -[cxt][zvp] [-f archive] [-C dir] [files...]\n"); return 1; }
    if (chdir_to && chdir(chdir_to) < 0) { perror(chdir_to); return 1; }

    tar_io_t io = { .use_gz = use_gz, .fd = -1, .gz = NULL };
    if (mode == 'c') {
        if (strcmp(file, "-") == 0) {
            io.fd = STDOUT_FILENO;
            if (use_gz) io.gz = gzdopen(dup(STDOUT_FILENO), "wb");
        } else if (use_gz) {
            io.gz = gzopen(file, "wb");
        } else {
            io.fd = open(file, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        }
        if ((use_gz && !io.gz) || (!use_gz && io.fd < 0)) { perror(file); return 1; }
        for (; i < argc; i++) tar_write_entry(&io, argv[i], verbose);
        uint8_t zeros[1024];
        memset(zeros, 0, sizeof(zeros));
        (void)tar_write_all(&io, zeros, sizeof(zeros));
        if (use_gz) gzclose(io.gz);
        else if (io.fd != STDOUT_FILENO) close(io.fd);
        return 0;
    }

    if (strcmp(file, "-") == 0) {
        io.fd = STDIN_FILENO;
        if (use_gz) io.gz = gzdopen(dup(STDIN_FILENO), "rb");
    } else if (use_gz) {
        io.gz = gzopen(file, "rb");
    } else {
        io.fd = open(file, O_RDONLY);
    }
    if ((use_gz && !io.gz) || (!use_gz && io.fd < 0)) { perror(file); return 1; }

    char long_name[PATH_MAX] = "";
    char long_link[PATH_MAX] = "";
    tar_hdr_t h;
    while (tar_read_exact(&io, &h, 512) == 512) {
        bool all_zero = true;
        const uint8_t *raw = (const uint8_t *)&h;
        for (size_t k = 0; k < 512; k++) if (raw[k] != 0) { all_zero = false; break; }
        if (all_zero) break;

        uint64_t fsize = tar_parse_oct(h.size, sizeof(h.size));
        mode_t fmode = (mode_t)tar_parse_oct(h.mode, sizeof(h.mode));
        uid_t fuid = (uid_t)tar_parse_oct(h.uid, sizeof(h.uid));
        gid_t fgid = (gid_t)tar_parse_oct(h.gid, sizeof(h.gid));
        time_t fmtime = (time_t)tar_parse_oct(h.mtime, sizeof(h.mtime));

        char name[PATH_MAX];
        if (long_name[0]) {
            strlcpy(name, long_name, sizeof(name));
            long_name[0] = '\0';
        } else if (h.prefix[0]) {
            snprintf(name, sizeof(name), "%.155s/%.100s", h.prefix, h.name);
        } else {
            snprintf(name, sizeof(name), "%.100s", h.name);
        }

        char linkt[PATH_MAX];
        if (long_link[0]) {
            strlcpy(linkt, long_link, sizeof(linkt));
            long_link[0] = '\0';
        } else {
            snprintf(linkt, sizeof(linkt), "%.100s", h.linkname);
        }

        if (h.typeflag == 'L' || h.typeflag == 'K') {
            char *dst = (h.typeflag == 'L') ? long_name : long_link;
            size_t to_read = fsize < PATH_MAX - 1 ? (size_t)fsize : PATH_MAX - 1;
            (void)tar_read_exact(&io, dst, to_read);
            dst[to_read] = '\0';
            uint64_t skip_rem = ((fsize + 511) & ~511ULL) - to_read;
            uint8_t sink[512];
            while (skip_rem > 0) {
                size_t chunk = skip_rem > 512 ? 512 : (size_t)skip_rem;
                (void)tar_read_exact(&io, sink, chunk);
                skip_rem -= chunk;
            }
            continue;
        }

        if (mode == 't') {
            puts(name);
            uint64_t skip_bytes = (fsize + 511) & ~511ULL;
            uint8_t sink[4096];
            while (skip_bytes > 0) {
                size_t chunk = skip_bytes > sizeof(sink) ? sizeof(sink) : (size_t)skip_bytes;
                if (tar_read_exact(&io, sink, chunk) <= 0) break;
                skip_bytes -= chunk;
            }
            continue;
        }

        if (verbose) puts(name);
        /* Strip leading slashes for safe extraction relative to -C / cwd */
        const char *out_path = name;
        while (*out_path == '/') out_path++;
        if (!*out_path) out_path = ".";

        if (h.typeflag == '5') {
            mkdirs_parent(out_path);
            (void)mkdir(out_path, fmode ? fmode : 0755);
            if (preserve) { (void)chown(out_path, fuid, fgid); (void)chmod(out_path, fmode); }
        } else if (h.typeflag == '2') {
            mkdirs_parent(out_path);
            (void)unlink(out_path);
            (void)symlink(linkt, out_path);
            if (preserve) (void)lchown(out_path, fuid, fgid);
        } else if (h.typeflag == '1') {
            mkdirs_parent(out_path);
            (void)unlink(out_path);
            (void)link(linkt, out_path);
        } else if (h.typeflag == '0' || h.typeflag == '\0') {
            mkdirs_parent(out_path);
            (void)unlink(out_path);
            int fd = open(out_path, O_WRONLY | O_CREAT | O_TRUNC, fmode ? fmode : 0644);
            uint64_t left = fsize;
            uint8_t buf[32768];
            while (left > 0) {
                size_t want = left > sizeof(buf) ? sizeof(buf) : (size_t)left;
                ssize_t r = tar_read_exact(&io, buf, want);
                if (r <= 0) break;
                if (fd >= 0) (void)write(fd, buf, (size_t)r);
                left -= (uint64_t)r;
            }
            if (fd >= 0) {
                if (preserve) {
                    (void)fchown(fd, fuid, fgid);
                    (void)fchmod(fd, fmode);
                } else if (fmode) {
                    (void)fchmod(fd, fmode);
                }
                struct timeval tv[2] = {{fmtime, 0}, {fmtime, 0}};
                (void)futimes(fd, tv);
                close(fd);
            }
            size_t pad = (size_t)((512 - (fsize % 512)) % 512);
            if (pad) { uint8_t sink[512]; (void)tar_read_exact(&io, sink, pad); }
            continue;
        }
        uint64_t skip_bytes = (fsize + 511) & ~511ULL;
        uint8_t sink[4096];
        while (skip_bytes > 0) {
            size_t chunk = skip_bytes > sizeof(sink) ? sizeof(sink) : (size_t)skip_bytes;
            if (tar_read_exact(&io, sink, chunk) <= 0) break;
            skip_bytes -= chunk;
        }
    }

    if (use_gz) gzclose(io.gz);
    else if (io.fd != STDIN_FILENO) close(io.fd);
    return 0;
}

/* ---------- Dispatcher ---------- */

static int dispatch_applet(const char *name, int argc, char **argv) {
    if (strcmp(name, "mount_filesystems") == 0)   return applet_mount_filesystems(argc, argv);
    if (strcmp(name, "unmount_filesystems") == 0) return applet_unmount_filesystems(argc, argv);
    if (strcmp(name, "snaputil") == 0)            return applet_snaputil(argc, argv);
    if (strcmp(name, "umount") == 0)              return applet_umount(argc, argv);
    if (strcmp(name, "ls") == 0)                  return applet_ls(argc, argv);
    if (strcmp(name, "cp") == 0)                  return applet_cp(argc, argv);
    if (strcmp(name, "chmod") == 0)               return applet_chmod(argc, argv);
    if (strcmp(name, "chown") == 0)               return applet_chown(argc, argv);
    if (strcmp(name, "stat") == 0)                return applet_stat(argc, argv);
    if (strcmp(name, "df") == 0)                  return applet_df(argc, argv);
    if (strcmp(name, "du") == 0)                  return applet_du(argc, argv);
    if (strcmp(name, "find") == 0)                return applet_find(argc, argv);
    if (strcmp(name, "grep") == 0)                return applet_grep(argc, argv);
    if (strcmp(name, "head") == 0)                return applet_head(argc, argv);
    if (strcmp(name, "tail") == 0)                return applet_tail(argc, argv);
    if (strcmp(name, "wc") == 0)                  return applet_wc(argc, argv);
    if (strcmp(name, "cut") == 0)                 return applet_cut(argc, argv);
    if (strcmp(name, "sort") == 0)                return applet_sort(argc, argv);
    if (strcmp(name, "uniq") == 0)                return applet_uniq(argc, argv);
    if (strcmp(name, "tr") == 0)                  return applet_tr(argc, argv);
    if (strcmp(name, "touch") == 0)               return applet_touch(argc, argv);
    if (strcmp(name, "readlink") == 0)            return applet_readlink(argc, argv);
    if (strcmp(name, "realpath") == 0)            return applet_realpath(argc, argv);
    if (strcmp(name, "basename") == 0)            return applet_basename(argc, argv);
    if (strcmp(name, "dirname") == 0)             return applet_dirname(argc, argv);
    if (strcmp(name, "pwd") == 0)                 return applet_pwd(argc, argv);
    if (strcmp(name, "id") == 0)                  return applet_id(argc, argv);
    if (strcmp(name, "whoami") == 0)              return applet_whoami(argc, argv);
    if (strcmp(name, "uname") == 0)               return applet_uname(argc, argv);
    if (strcmp(name, "env") == 0 || strcmp(name, "printenv") == 0) return applet_env(argc, argv);
    if (strcmp(name, "sleep") == 0)               return applet_sleep(argc, argv);
    if (strcmp(name, "sync") == 0)                return applet_sync(argc, argv);
    if (strcmp(name, "date") == 0)                return applet_date(argc, argv);
    if (strcmp(name, "clear") == 0)               return applet_clear(argc, argv);
    if (strcmp(name, "xxd") == 0 || strcmp(name, "hexdump") == 0) return applet_xxd(argc, argv);
    if (strcmp(name, "sha256sum") == 0 || strcmp(name, "shasum") == 0) return applet_sha256sum(argc, argv);
    if (strcmp(name, "which") == 0)               return applet_which(argc, argv);
    if (strcmp(name, "dd") == 0)                  return applet_dd(argc, argv);
    if (strcmp(name, "kill") == 0)                return applet_kill(argc, argv);
    if (strcmp(name, "ps") == 0)                  return applet_ps(argc, argv);
    if (strcmp(name, "ifconfig") == 0)            return applet_ifconfig(argc, argv);
    if (strcmp(name, "tar") == 0)                 return applet_tar(argc, argv);
    if (strcmp(name, "gzip") == 0)                return applet_gzip(argc, argv, false, false);
    if (strcmp(name, "gunzip") == 0)              return applet_gzip(argc, argv, true, false);
    if (strcmp(name, "zcat") == 0)                return applet_gzip(argc, argv, true, true);
    return -1;
}

int main(int argc, char **argv) {
    char tmp[PATH_MAX];
    strlcpy(tmp, argc > 0 ? argv[0] : "ramdisk-box", sizeof(tmp));
    const char *prog = basename(tmp);
    int rc = dispatch_applet(prog, argc, argv);
    if (rc != -1) return rc;
    if (argc > 1) {
        rc = dispatch_applet(argv[1], argc - 1, argv + 1);
        if (rc != -1) return rc;
    }
    fprintf(stderr, "ramdisk-box: unknown applet '%s'\n", argc > 1 ? argv[1] : prog);
    return 127;
}
