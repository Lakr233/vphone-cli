// Root relay: one vmnet bridged interface, frames on a Unix datagram socket.
// vphone-hv stays unprivileged; this process is the only part that needs root.

#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>
#include <vmnet/vmnet.h>
#include <xpc/xpc.h>

enum { kFrameCapacity = 9216, kSocketBufferBytes = 4 << 20 };

static interface_ref g_iface = NULL;
static int g_sock = -1;
static struct sockaddr_un g_client;
static socklen_t g_client_len = 0;
static dispatch_queue_t g_queue;
static const char *g_socket_path = NULL;
static char g_client_path[sizeof(((struct sockaddr_un *)0)->sun_path)];
static bool g_client_seen = false;

static void fail(const char *message) {
    fprintf(stderr, "vphone-vmnet-relay: %s\n", message);
    exit(1);
}

static void usage(void) {
    fprintf(stderr, "usage: vphone-vmnet-relay --interface <name> --socket <path> [--owner-uid <uid>]\n");
    exit(2);
}

static void set_socket_buffers(int fd) {
    int size = kSocketBufferBytes;
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof(size));
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, sizeof(size));
}

static int bind_socket(const char *path, uid_t owner) {
    int fd = socket(AF_UNIX, SOCK_DGRAM, 0);
    if (fd < 0) fail("socket");
    set_socket_buffers(fd);
    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof(addr.sun_path)) fail("socket path is too long");
    strncpy(addr.sun_path, path, sizeof(addr.sun_path) - 1);
    unlink(path);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) fail("bind");
    if (owner != 0) {
        if (chown(path, owner, (gid_t)-1) != 0) fail("chown socket");
    }
    if (chmod(path, 0600) != 0) fail("chmod socket");
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    return fd;
}

static void send_to_client(const uint8_t *frame, size_t length) {
    if (g_client_len == 0 || g_sock < 0 || g_client.sun_path[0] == '\0') return;
    if (sendto(g_sock, frame, length, 0, (struct sockaddr *)&g_client, g_client_len) < 0
        && errno != EAGAIN && errno != EWOULDBLOCK && errno != ENOBUFS) {
        static int warned = 0;
        if (!warned) {
            fprintf(stderr, "vphone-vmnet-relay: sendto client failed: %s\n", strerror(errno));
            warned = 1;
        }
    }
}

static void drain_vmnet(void) {
    uint8_t buffer[kFrameCapacity];
    for (;;) {
        struct vmpktdesc packet;
        memset(&packet, 0, sizeof(packet));
        struct iovec iov = {.iov_base = buffer, .iov_len = sizeof(buffer)};
        packet.vm_pkt_iov = &iov;
        packet.vm_pkt_iovcnt = 1;
        packet.vm_pkt_size = sizeof(buffer);
        int count = 1;
        vmnet_return_t status = vmnet_read(g_iface, &packet, &count);
        if (status != VMNET_SUCCESS || count < 1 || packet.vm_pkt_size == 0) break;
        send_to_client(buffer, packet.vm_pkt_size);
    }
}

static void drain_client(void) {
    uint8_t buffer[kFrameCapacity];
    for (;;) {
        struct sockaddr_un from;
        socklen_t from_len = sizeof(from);
        ssize_t n = recvfrom(g_sock, buffer, sizeof(buffer), 0, (struct sockaddr *)&from, &from_len);
        if (n < 0) break;
        if (n == 0) continue;
        g_client = from;
        g_client_len = from_len;
        g_client_seen = true;
        struct vmpktdesc packet;
        memset(&packet, 0, sizeof(packet));
        struct iovec iov = {.iov_base = buffer, .iov_len = (size_t)n};
        packet.vm_pkt_iov = &iov;
        packet.vm_pkt_iovcnt = 1;
        packet.vm_pkt_size = (size_t)n;
        int count = 1;
        vmnet_write(g_iface, &packet, &count);
    }
}

static void stop_relay(void) {
    dispatch_semaphore_t stopped = dispatch_semaphore_create(0);
    vmnet_stop_interface(g_iface, g_queue, ^(vmnet_return_t status) {
        (void)status;
        dispatch_semaphore_signal(stopped);
    });
    dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    close(g_sock);
    if (g_socket_path != NULL) unlink(g_socket_path);
    exit(0);
}

int main(int argc, char **argv) {
    const char *interface = NULL;
    const char *socket_path = NULL;
    uid_t owner = 0;

    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--interface") && i + 1 < argc) interface = argv[++i];
        else if (!strcmp(argv[i], "--socket") && i + 1 < argc) socket_path = argv[++i];
        else if (!strcmp(argv[i], "--owner-uid") && i + 1 < argc) owner = (uid_t)atoi(argv[++i]);
        else usage();
    }
    if (interface == NULL || socket_path == NULL) usage();
    if (geteuid() != 0) fail("must run as root");

    g_socket_path = socket_path;
    g_sock = bind_socket(socket_path, owner);
    {
        const char *slash = strrchr(socket_path, '/');
        if (slash == NULL) fail("socket path has no directory");
        size_t dir_len = (size_t)(slash - socket_path);
        const char *client_name = "/vphone-vmnet-client.sock";
        if (dir_len + strlen(client_name) >= sizeof(g_client_path)) fail("client socket path is too long");
        memcpy(g_client_path, socket_path, dir_len);
        memcpy(g_client_path + dir_len, client_name, strlen(client_name) + 1);
    }
    g_queue = dispatch_queue_create("com.vphone.vmnet-relay", DISPATCH_QUEUE_SERIAL);

    xpc_object_t desc = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_uint64(desc, vmnet_operation_mode_key, VMNET_BRIDGED_MODE);
    xpc_dictionary_set_string(desc, vmnet_shared_interface_name_key, interface);

    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    __block vmnet_return_t start_status = VMNET_FAILURE;
    g_iface = vmnet_start_interface(desc, g_queue, ^(vmnet_return_t status, xpc_object_t param) {
        (void)param;
        start_status = status;
        dispatch_semaphore_signal(started);
    });
    if (g_iface == NULL) fail("vmnet_start_interface returned null");
    if (dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) != 0) {
        fail("vmnet_start_interface timed out");
    }
    if (start_status != VMNET_SUCCESS) {
        fprintf(stderr, "vphone-vmnet-relay: vmnet start failed (%u)\n", start_status);
        return 1;
    }

    vmnet_interface_set_event_callback(g_iface, VMNET_INTERFACE_PACKETS_AVAILABLE, g_queue,
                                       ^(interface_event_t event, xpc_object_t event_desc) {
                                           (void)event;
                                           (void)event_desc;
                                           drain_vmnet();
                                       });

    dispatch_source_t reader = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)g_sock, 0, g_queue);
    dispatch_source_set_event_handler(reader, ^{ drain_client(); });
    dispatch_resume(reader);

    signal(SIGINT, SIG_IGN);
    signal(SIGTERM, SIG_IGN);
    dispatch_source_t interrupt = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, g_queue);
    dispatch_source_t terminate = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, g_queue);
    dispatch_source_set_event_handler(interrupt, ^{ stop_relay(); });
    dispatch_source_set_event_handler(terminate, ^{ stop_relay(); });
    dispatch_resume(interrupt);
    dispatch_resume(terminate);

    dispatch_source_t idle = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, g_queue);
    dispatch_source_set_timer(idle, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 5);
    dispatch_source_set_event_handler(idle, ^{
        if (g_client_seen && access(g_client_path, F_OK) != 0) stop_relay();
    });
    dispatch_resume(idle);

    fprintf(stderr, "vphone-vmnet-relay: ready %s on %s\n", socket_path, interface);
    dispatch_main();
}
