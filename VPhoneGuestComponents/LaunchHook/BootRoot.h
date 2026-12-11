#pragma once

#include <fcntl.h>
#include <limits.h>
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
    if (xpc_get_type(plist) == XPC_TYPE_DICTIONARY) {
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
static int vpFindBootRoot(const char *record, const char *rootless, const char *roothide,
                          char root[PATH_MAX]) {
    const char *recorded = vpRecordedBootRoot(record, rootless, roothide);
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
