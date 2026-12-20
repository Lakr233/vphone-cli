#include "../Native/Include/VphonedNative.h"

#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/vsock.h>

// A Mac has no vsock of its own, so the calls go to a small stand-in for the
// kernel: the runner renames them (-Dsocket=fake_socket and so on).

enum { SOUND, DROPPED, ENDED };
static int kinds[16], opened, closed, last_closed, bind_error, listen_error, socket_error;
static struct sockaddr_vm bound;
static int backlog_seen;

int fake_socket(int domain, int type, int protocol) {
    if (socket_error) { errno = socket_error; return -1; }
    return domain == AF_VSOCK && type == SOCK_STREAM && protocol == 0 ? 100 + opened++ : -1;
}
int fake_bind(int descriptor, const struct sockaddr *address, socklen_t length) {
    (void)descriptor;
    if (bind_error) { errno = bind_error; return -1; }
    memcpy(&bound, address, length < sizeof(bound) ? length : sizeof(bound));
    return 0;
}
int fake_listen(int descriptor, int backlog) {
    (void)descriptor;
    backlog_seen = backlog;
    if (listen_error) { errno = listen_error; return -1; }
    return 0;
}
ssize_t fake_recv(int descriptor, void *buffer, size_t length, int flags) {
    (void)buffer; (void)length; (void)flags;
    int kind = kinds[descriptor - 100];
    if (kind == ENDED) return 0;
    errno = kind == SOUND ? ENOTCONN : EINVAL;
    return -1;
}
int fake_close(int descriptor) {
    closed++;
    last_closed = descriptor;
    errno = EIO; // close() may change errno
    return 0;
}
int fake_usleep(useconds_t microseconds) { (void)microseconds; return 0; }

static int checks, failures;
static void check(bool condition, const char *message) {
    checks++;
    if (!condition) { failures++; printf("FAIL: %s\n", message); }
}
static void reset(void) {
    memset(kinds, 0, sizeof(kinds));
    memset(&bound, 0, sizeof(bound));
    opened = closed = last_closed = bind_error = listen_error = socket_error = backlog_seen = 0;
}

int main(void) {
    reset();
    check(vp_vsock_listen(1339, 128) == 100 && opened == 1 && closed == 0, "a sound listener is used as it is");
    check(bound.svm_family == AF_VSOCK && bound.svm_port == 1339 && bound.svm_cid == VMADDR_CID_ANY &&
              bound.svm_len == sizeof(bound) && backlog_seen == 128,
          "it listens on the given port, for any context");

    reset();
    kinds[0] = DROPPED;
    check(vp_vsock_listen(1339, 128) == 101 && closed == 1 && last_closed == 100, "a dropped listener is replaced");

    reset();
    kinds[0] = ENDED; kinds[1] = DROPPED;
    check(vp_vsock_listen(1338, 2) == 102 && closed == 2, "so is one that reports the end of the stream, and the next");

    reset();
    for (int i = 0; i < 16; i++) kinds[i] = DROPPED;
    check(vp_vsock_listen(1339, 128) == 104 && opened == 5 && closed == 4, "it does not try forever, and keeps the last one open");

    reset();
    bind_error = EADDRINUSE;
    check(vp_vsock_listen(1339, 128) == -1 && errno == EADDRINUSE && closed == 1, "a failed bind is reported and leaves nothing open");

    reset();
    listen_error = EPERM;
    check(vp_vsock_listen(1339, 128) == -1 && errno == EPERM && closed == 1, "so is a failed listen");

    reset();
    socket_error = ENODEV;
    check(vp_vsock_listen(1339, 128) == -1 && errno == ENODEV && closed == 0, "and a Mac without vsock");

    printf("%d checks, %d failures\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
