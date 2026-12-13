#pragma once

#include <fcntl.h>
#include <limits.h>
#include <os/lock.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <xpc/xpc.h>

// vphoned installs RootHide under this one name (`roothideRoot`).
#define VP_ROOTHIDE_ROOT "/private/var/containers/Bundle/Application/.jbroot-000114514191980C"
#define VP_ROOTLESS_ROOT "/var/jb"
#define VP_BOOTSTRAP_RECORD "/private/var/db/vphoned/bootstrap.plist"

// libxpc exports this without declaring it in the SDK.
xpc_object_t xpc_create_from_plist(const void *data, size_t length);

// The root of the layout vphoned recorded, or NULL without a usable record.
static const char *vpRecordedBootRoot(const char *record, const char *rootless, const char *roothide) {
    char data[4096];
    int fd = open(record, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return NULL;
    ssize_t length = read(fd, data, sizeof(data));
    close(fd);
    // A file that fills the buffer may be cut short.
    if (length <= 0 || (size_t)length == sizeof(data))
        return NULL;
    xpc_object_t plist = xpc_create_from_plist(data, (size_t)length);
    if (!plist)
        return NULL;
    const char *root = NULL;
    // A tombstone (`installed` false) is no record even if it keeps a layout.
    if (xpc_get_type(plist) == XPC_TYPE_DICTIONARY &&
        xpc_dictionary_get_value(plist, "installed") != XPC_BOOL_FALSE) {
        const char *layout = xpc_dictionary_get_string(plist, "layout");
        if (layout && strcmp(layout, "rootless") == 0)
            root = rootless;
        else if (layout && strcmp(layout, "roothide") == 0)
            root = roothide;
    }
    xpc_release(plist);
    return root;
}

static int vpResolveBootRoot(const char *candidate, char root[PATH_MAX]) {
    char library[PATH_MAX];
    struct stat info;
    snprintf(library, sizeof(library), "%s/usr/lib", candidate);
    return stat(library, &info) == 0 && S_ISDIR(info.st_mode) && realpath(candidate, root);
}

// A guest may hold both roots, so the record decides. Without one, a root is
// chosen only when there is no other directory it could be.
// `*fromRecord` (when given) tells whether the record, not the probe, decided.
static int vpFindBootRoot(const char *record, const char *rootless, const char *roothide,
                          char root[PATH_MAX], int *fromRecord) {
    const char *recorded = vpRecordedBootRoot(record, rootless, roothide);
    if (fromRecord)
        *fromRecord = recorded != NULL;
    if (recorded) {
        if (vpResolveBootRoot(recorded, root))
            return 1;
    } else {
        char other[PATH_MAX];
        int hasRootless = vpResolveBootRoot(rootless, root);
        if (!vpResolveBootRoot(roothide, other)) {
            if (hasRootless)
                return 1;
        } else if (!hasRootless || strcmp(root, other) == 0) {
            strlcpy(root, other, PATH_MAX);
            return 1;
        }
    }
    root[0] = '\0';
    return 0;
}

// launchd spawns from several queues at once, and a spawn must not parse the
// record again when it has not changed. The resolved root is kept under the
// record's identity (device, inode, size, mtime), so an install or uninstall
// is seen on the next spawn. A root the record did not decide is never kept,
// and a kept root is used only while its `usr/lib` is still a directory.
static os_unfair_lock vpBootRootLock = OS_UNFAIR_LOCK_INIT;
static struct {
    int valid;
    char record[PATH_MAX];
    struct stat identity;
    char root[PATH_MAX];
    char logged[PATH_MAX];
} vpBootRootState;

static int vpSameRecord(const struct stat *left, const struct stat *right) {
    return left->st_dev == right->st_dev && left->st_ino == right->st_ino &&
           left->st_size == right->st_size &&
           left->st_mtimespec.tv_sec == right->st_mtimespec.tv_sec &&
           left->st_mtimespec.tv_nsec == right->st_mtimespec.tv_nsec;
}

// As vpFindBootRoot. `*isNew` is set when the root is not the one last
// reported through it, for the caller to log; no root neither sets it nor
// resets the last one reported.
static int vpCurrentBootRoot(const char *record, const char *rootless, const char *roothide,
                             char root[PATH_MAX], int *isNew) {
    struct stat identity, library;
    char probe[PATH_MAX];
    int cached = 0;
    int haveRecord = stat(record, &identity) == 0 && S_ISREG(identity.st_mode);
    if (haveRecord) {
        os_unfair_lock_lock(&vpBootRootLock);
        if (vpBootRootState.valid && strcmp(vpBootRootState.record, record) == 0 &&
            vpSameRecord(&vpBootRootState.identity, &identity)) {
            strlcpy(root, vpBootRootState.root, PATH_MAX);
            cached = 1;
        }
        os_unfair_lock_unlock(&vpBootRootLock);
        if (cached) {
            snprintf(probe, sizeof(probe), "%s/usr/lib", root);
            cached = stat(probe, &library) == 0 && S_ISDIR(library.st_mode);
        }
    }
    int fromRecord = 0;
    int found = cached || vpFindBootRoot(record, rootless, roothide, root, &fromRecord);
    os_unfair_lock_lock(&vpBootRootLock);
    if (!cached) {
        // `identity` was read before the record, so a later rewrite misses.
        vpBootRootState.valid = haveRecord && found && fromRecord;
        if (vpBootRootState.valid) {
            strlcpy(vpBootRootState.record, record, sizeof(vpBootRootState.record));
            vpBootRootState.identity = identity;
            strlcpy(vpBootRootState.root, root, sizeof(vpBootRootState.root));
        }
    }
    if (isNew)
        *isNew = found && strcmp(root, vpBootRootState.logged) != 0;
    if (found)
        strlcpy(vpBootRootState.logged, root, sizeof(vpBootRootState.logged));
    os_unfair_lock_unlock(&vpBootRootLock);
    return found;
}

// A program under the bootstrap root. `/var/jb` is the rootless root's usual
// name, so it matches only when the chosen root is not RootHide's: a stray
// `/var/jb` on a RootHide guest is not the bootstrap.
static int vpIsBootstrapProgram(const char *path, const char *root) {
    if (!path)
        return 0;
    if (root[0] && strcmp(root, VP_ROOTHIDE_ROOT) != 0 && strncmp(path, "/var/jb/", 8) == 0)
        return 1;
    if (strncmp(root, "/private/var/", 13) == 0 && strncmp(path, "/var/", 5) == 0) {
        root += 8; // /private/var/... and /var/... name the same directory.
    }
    size_t length = strlen(root);
    return length && strncmp(path, root, length) == 0 && path[length] == '/';
}
