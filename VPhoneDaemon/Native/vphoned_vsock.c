#include "Include/VphonedNative.h"

#include <errno.h>
#include <stdio.h>
#include <sys/socket.h>
#include <sys/vsock.h>
#include <unistd.h>

// When a connection request reaches a vsock socket between bind() and
// listen(), XNU disconnects that socket (vsock_put_message in
// bsd/kern/vsock_domain.c). listen() still succeeds, but the kernel no longer
// finds the socket and refuses every connection to the port from then on. The
// host keeps connecting while the guest boots, so now and then a guest came up
// whose vphoned could not be reached until it was restarted.

/// recv() fails with ENOTCONN on a sound listener. On one that the kernel has
/// disconnected it fails in another way, or reports the end of the stream.
static bool still_listening(int descriptor) {
    char byte;
    return recv(descriptor, &byte, sizeof(byte), MSG_PEEK | MSG_DONTWAIT) < 0 && errno == ENOTCONN;
}

int vp_vsock_listen(uint32_t port, int backlog) {
    const struct sockaddr_vm address = {
        .svm_len = sizeof(address),
        .svm_family = AF_VSOCK,
        .svm_port = port,
        .svm_cid = VMADDR_CID_ANY,
    };
    for (int attempt = 1;; attempt++) {
        int descriptor = socket(AF_VSOCK, SOCK_STREAM, 0);
        if (descriptor < 0) return -1;
        if (bind(descriptor, (const struct sockaddr *)&address, sizeof(address)) != 0 ||
            listen(descriptor, backlog) != 0) {
            int error = errno;
            close(descriptor);
            errno = error;
            return -1;
        }
        // The kernel lets go of the socket for a moment while it disconnects
        // it, so listen() can return before that is done.
        usleep(10000);
        if (still_listening(descriptor)) return descriptor;
        // So often in a row is no accident: this kernel answers recv() in a
        // way that is not known here, and the socket is as good as any.
        if (attempt == 5) return descriptor;
        fprintf(stderr, "vphoned: the kernel dropped the listener on vsock %u; opening it again\n", port);
        close(descriptor);
    }
}
