#include "vphone_hv_unix.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

typedef int (*unix_address_call_t)(int, const struct sockaddr *, socklen_t);

static int unix_address_call(int fd, const char *path, unix_address_call_t call) {
    if (!path || path[0] == '\0') {
        errno = EINVAL;
        return -1;
    }
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    size_t length = strlen(path);
    if (length < sizeof(sa.sun_path)) {
        memcpy(sa.sun_path, path, length + 1U);
        return call(fd, (const struct sockaddr *)&sa, (socklen_t)sizeof(sa));
    }

    // Long path: a short link to the socket's folder stands in for it.
    const char *slash = strrchr(path, '/');
    if (!slash || slash == path || slash[1] == '\0') {
        errno = ENAMETOOLONG;
        return -1;
    }
    char *folder_path = strndup(path, (size_t)(slash - path));
    if (!folder_path) {
        errno = ENOMEM;
        return -1;
    }
    char scratch[] = "/tmp/vphone.XXXXXX";
    int rc = -1;
    int saved = ENAMETOOLONG;
    if (mkdtemp(scratch)) {
        char link[sizeof(scratch) + 2U];
        snprintf(link, sizeof(link), "%s/d", scratch);
        if (symlink(folder_path, link) == 0) {
            int n = snprintf(sa.sun_path, sizeof(sa.sun_path), "%s%s", link, slash);
            if (n > 0 && (size_t)n < sizeof(sa.sun_path)) {
                rc = call(fd, (const struct sockaddr *)&sa, (socklen_t)sizeof(sa));
                saved = (rc == 0) ? 0 : errno;
            }
            unlink(link);
        } else {
            saved = errno;
        }
        rmdir(scratch);
    } else {
        saved = errno;
    }
    free(folder_path);
    if (rc != 0) errno = saved;
    return rc;
}

int vphone_hv_unix_bind(int fd, const char *path) {
    return unix_address_call(fd, path, bind);
}

int vphone_hv_unix_connect(int fd, const char *path) {
    return unix_address_call(fd, path, connect);
}
