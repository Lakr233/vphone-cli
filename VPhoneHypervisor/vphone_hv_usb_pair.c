#define _DARWIN_C_SOURCE
#include "vphone_hv_usb_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* ---------- usbmuxd Pair Records ---------- */

/*
 * Records are kept beside the usbmuxd socket, which is the machine's folder, as PairRecords/<UDID>.plist, and
 * outlive the process. A file is the reply to ReadPairRecord: a plist whose PairRecordData is the record the
 * client saved. Only the usbmuxd server thread comes here.
 *
 * A record holds private keys that the guest, and every copy of it, trusts. So a file is 0600 in a machine folder
 * that is otherwise 0777, and only clients of the same user are answered. The Swift side keeps that mode and leaves
 * the folder out of clones, templates and exports (`VPhoneBundle.pairRecordsDirectoryName`).
 */

static const char k_record_fmt[] =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
    "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
    "<plist version=\"1.0\">\n"
    "<dict>\n"
    "\t<key>PairRecordData</key>\n"
    "\t<data>%.*s</data>\n"
    "</dict>\n"
    "</plist>\n";

/* Copies the PairRecordData of `xml` into a new record. The text is echoed to clients, so only base64 passes. */
static char *create_record(const char *xml) {
    static const char key[] = "<key>PairRecordData</key>";
    const char *p = strstr(xml, key);
    if (!p) return NULL;
    p += sizeof(key) - 1U;
    p += strspn(p, " \t\r\n");
    if (strncmp(p, "<data>", 6) != 0) return NULL;
    p += 6;
    p += strspn(p, " \t\r\n");
    size_t len = strspn(p, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/= \t\r\n");
    if (len == 0 || len > USBMUX_MAX_MSG || strncmp(p + len, "</data>", 7) != 0) return NULL;

    size_t cap = sizeof(k_record_fmt) + len;
    char *record = (char *)malloc(cap);
    if (record) snprintf(record, cap, k_record_fmt, (int)len, p);
    return record;
}

/* The socket is 0777, so any user can reach the guest through it. The records are for this one, and root. */
bool vphone_usb_int_pair_records_allowed(int cfd) {
    uid_t uid;
    gid_t gid;
    return getpeereid(cfd, &uid, &gid) == 0 && (uid == geteuid() || uid == 0);
}

bool vphone_usb_int_pair_record_path(const vphone_usb_t *usb, const char *id, char *out, size_t out_sz) {
    if (!usb->usbmuxd_sock_path) return false;
    /* libusbmuxd puts a hyphen in the UDID that ListDevices reports without one; other clients do not. */
    char udid[64];
    size_t n = 0;
    for (; *id; id++) {
        if (*id == '-') continue;
        bool alnum = (*id >= '0' && *id <= '9') || (*id >= 'A' && *id <= 'Z') || (*id >= 'a' && *id <= 'z');
        if (!alnum || n + 1U >= sizeof(udid)) return false;
        udid[n++] = *id;
    }
    if (n == 0) return false;
    udid[n] = '\0';

    const char *slash = strrchr(usb->usbmuxd_sock_path, '/');
    int folder_len = slash ? (int)(slash - usb->usbmuxd_sock_path) + 1 : 0;
    int len = snprintf(out, out_sz, "%.*sPairRecords/%s.plist", folder_len, usb->usbmuxd_sock_path, udid);
    return len > 0 && (size_t)len < out_sz;
}

/* The caller frees the result. */
char *vphone_usb_int_pair_record_load(const char *path) {
    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return NULL;
    char *record = NULL;
    struct stat st;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_size > 0 && st.st_size <= 2 * USBMUX_MAX_MSG) {
        size_t size = (size_t)st.st_size;
        char *text = (char *)malloc(size + 1U);
        if (text && read(fd, text, size) == (ssize_t)size) {
            text[size] = '\0';
            record = create_record(text);
        }
        free(text);
    }
    close(fd);
    if (!record) fprintf(stderr, "[USB] WARN: ignoring unreadable pair record %s\n", path);
    return record;
}

/* Saves the PairRecordData of a SavePairRecord request, through a rename so a reader never sees half a file. */
bool vphone_usb_int_pair_record_save(const char *path, const char *request) {
    char tmp[PATH_MAX];
    int n = snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    if (n <= 0 || (size_t)n >= sizeof(tmp)) return false;
    char *record = create_record(request);
    if (!record) return false;

    char *slash = strrchr(tmp, '/');
    *slash = '\0';
    /* 0777 whatever the umask: whoever may delete the machine's folder must be able to delete this one with it. */
    if (mkdir(tmp, 0777) == 0) (void)chmod(tmp, 0777);
    *slash = '/';

    (void)unlink(tmp);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    size_t len = strlen(record);
    bool ok = fd >= 0 && write(fd, record, len) == (ssize_t)len;
    if (fd >= 0 && close(fd) != 0) ok = false;
    if (ok) ok = rename(tmp, path) == 0;
    if (!ok) {
        fprintf(stderr, "[USB] WARN: could not save pair record %s: %s\n", path, strerror(errno));
        (void)unlink(tmp);
    }
    free(record);
    return ok;
}

bool vphone_usb_int_pair_record_delete(const char *path) {
    if (unlink(path) == 0 || errno == ENOENT) return true;
    fprintf(stderr, "[USB] WARN: could not delete pair record %s: %s\n", path, strerror(errno));
    return false;
}
