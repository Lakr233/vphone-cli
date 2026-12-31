/*
 * ramdisk-init: Entrypoint replacing /usr/local/bin/restored_external on
 * an iOS RestoreRamDisk. Brings up loopback lo0 and AppleUSBDeviceMux via
 * IOUSBDeviceController, ensures SSH host keys and permissions, and accepts
 * incoming TCP connections on port 22, spawning Dropbear (-i) per connection
 * using posix_spawn only (zero fork/vfork).
 */

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

extern char **environ;

/* Private IOKit USB device controller symbols exported by IOKit.framework on iOS. */
typedef struct __IOUSBDeviceController *IOUSBDeviceControllerRef;
typedef struct __IOUSBDeviceDescription *IOUSBDeviceDescriptionRef;

extern IOReturn IOUSBDeviceControllerCreateWithService(
    CFAllocatorRef allocator,
    io_service_t service,
    IOUSBDeviceControllerRef *controllerOut);
extern IOReturn IOUSBDeviceControllerSetDescription(
    IOUSBDeviceControllerRef controller,
    IOUSBDeviceDescriptionRef description);
extern IOReturn IOUSBDeviceControllerForceOffBus(
    IOUSBDeviceControllerRef controller,
    int forceOff);
extern IOReturn IOUSBDeviceControllerGoOffAndOnBus(
    IOUSBDeviceControllerRef controller,
    uint32_t msecsDelay);
extern IOUSBDeviceDescriptionRef IOUSBDeviceDescriptionCreateFromDefaultsAndController(
    CFAllocatorRef allocator,
    IOUSBDeviceControllerRef controller);
extern IOUSBDeviceDescriptionRef IOUSBDeviceDescriptionCreateFromDefaults(
    CFAllocatorRef allocator);
extern IOUSBDeviceDescriptionRef IOUSBDeviceDescriptionCreateFromControllerWithType(
    CFAllocatorRef allocator,
    IOUSBDeviceControllerRef controller,
    CFStringRef type);
extern IOUSBDeviceDescriptionRef IOUSBDeviceDescriptionCreateFromController(
    CFAllocatorRef allocator,
    IOUSBDeviceControllerRef controller);
extern int IOUSBDeviceDescriptionAppendConfigurationWithInterface(
    IOUSBDeviceDescriptionRef description,
    CFStringRef interfaceName);
extern void IOUSBDeviceDescriptionSetVendorID(
    IOUSBDeviceDescriptionRef description,
    uint16_t vendorID);
extern void IOUSBDeviceDescriptionSetProductID(
    IOUSBDeviceDescriptionRef description,
    uint16_t productID);
extern void IOUSBDeviceDescriptionSetSerialString(
    IOUSBDeviceDescriptionRef description,
    CFStringRef serial);
extern CFMutableDictionaryRef _IOUSBDeviceDescriptionGetInfo(
    IOUSBDeviceDescriptionRef description);

static int g_console_fd = -1;
static volatile sig_atomic_t g_stop = 0;

static void console_log(const char *fmt, ...) {
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n <= 0) {
        return;
    }
    size_t len = (size_t)n < sizeof(buf) ? (size_t)n : sizeof(buf) - 1;
    int fd = (g_console_fd >= 0) ? g_console_fd : STDERR_FILENO;
    (void)write(fd, buf, len);
}

static void on_sigterm(int sig) {
    (void)sig;
    g_stop = 1;
}

static void on_sigchld(int sig) {
    (void)sig;
}

static void write_file_if_missing(const char *path, const char *content, mode_t mode) {
    struct stat st;
    if (stat(path, &st) == 0) {
        return;
    }
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, mode);
    if (fd < 0) {
        return;
    }
    size_t len = strlen(content);
    (void)write(fd, content, len);
    close(fd);
    (void)chown(path, 0, 0);
    (void)chmod(path, mode);
}

static void run_helper(const char *path, char *const argv[]) {
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&actions);
    posix_spawnattr_init(&attr);
    if (g_console_fd >= 0) {
        posix_spawn_file_actions_adddup2(&actions, g_console_fd, STDOUT_FILENO);
        posix_spawn_file_actions_adddup2(&actions, g_console_fd, STDERR_FILENO);
    }
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);

    pid_t pid = -1;
    int rc = posix_spawn(&pid, path, &actions, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0) {
        console_log("[ramdisk-init] spawn %s failed: %s\n", path, strerror(rc));
        return;
    }
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    console_log("[ramdisk-init] %s exited status=%d\n", path,
        WIFEXITED(status) ? WEXITSTATUS(status) : status);
}

static void remount_root_rw(void) {
    char *mount_argv[] = { "/sbin/mount", "-u", "-w", "/", NULL };
    run_helper("/sbin/mount", mount_argv);
    if (access("/etc", W_OK) != 0) {
        char *apfs_argv[] = { "/sbin/mount_apfs", "-u", "/", NULL };
        run_helper("/sbin/mount_apfs", apfs_argv);
    }
    console_log("[ramdisk-init] root rw check: /etc W_OK=%d\n", access("/etc", W_OK) == 0 ? 1 : 0);
}

static void prepare_filesystem(void) {
    remount_root_rw();
    const char *dirs[] = {
        "/tmp", "/var", "/var/tmp", "/var/run", "/var/root",
        "/var/root/.ssh", "/etc", "/etc/dropbear",
        "/mnt1", "/mnt2", "/mnt6", "/mnt7",
    };
    for (size_t i = 0; i < sizeof(dirs) / sizeof(dirs[0]); i++) {
        (void)mkdir(dirs[i], 0755);
        (void)chown(dirs[i], 0, 0);
    }
    (void)chmod("/tmp", 01777);
    (void)chmod("/var/tmp", 01777);
    (void)chmod("/var/root", 0700);
    (void)chmod("/var/root/.ssh", 0700);
    (void)chmod("/etc/dropbear", 0700);

    (void)chown("/var/root/.ssh/authorized_keys", 0, 0);
    (void)chmod("/var/root/.ssh/authorized_keys", 0600);
    (void)chown("/etc/dropbear/dropbear_ed25519_host_key", 0, 0);
    (void)chmod("/etc/dropbear/dropbear_ed25519_host_key", 0600);
    (void)chown("/etc/ramdisk_passwd", 0, 0);
    (void)chmod("/etc/ramdisk_passwd", 0600);

    write_file_if_missing(
        "/etc/passwd",
        "root:*:0:0:System Administrator:/var/root:/bin/sh\n"
        "mobile:*:501:501:Mobile User:/var/mobile:/bin/sh\n",
        0644);
    write_file_if_missing(
        "/etc/group",
        "wheel:*:0:root\n"
        "mobile:*:501:mobile\n",
        0644);
    write_file_if_missing("/etc/shells", "/bin/sh\n", 0644);
    write_file_if_missing(
        "/etc/motd",
        "\n"
        "====================================================\n"
        " iOS SSH Ramdisk\n"
        "  Run 'mount_filesystems'   to mount /mnt1 /mnt2 /mnt6 /mnt7\n"
        "  Run 'unmount_filesystems' before shutting down\n"
        "  Run 'snaputil -l /mnt1'   to inspect APFS snapshots\n"
        "====================================================\n\n",
        0644);
}

static void configure_loopback(void) {
    int sock = socket(AF_INET, SOCK_DGRAM, 0);
    if (sock < 0) {
        console_log("[ramdisk-init] socket(AF_INET) for lo0 failed: %s\n", strerror(errno));
        return;
    }

    struct ifaliasreq ifra;
    memset(&ifra, 0, sizeof(ifra));
    strlcpy(ifra.ifra_name, "lo0", sizeof(ifra.ifra_name));

    struct sockaddr_in *addr = (struct sockaddr_in *)&ifra.ifra_addr;
    addr->sin_len = sizeof(struct sockaddr_in);
    addr->sin_family = AF_INET;
    addr->sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    struct sockaddr_in *mask = (struct sockaddr_in *)&ifra.ifra_mask;
    mask->sin_len = sizeof(struct sockaddr_in);
    mask->sin_family = AF_INET;
    mask->sin_addr.s_addr = htonl(0xff000000U);

    if (ioctl(sock, SIOCAIFADDR, &ifra) < 0 && errno != EEXIST) {
        console_log("[ramdisk-init] lo0 SIOCAIFADDR failed: %s\n", strerror(errno));
    }

    struct ifreq ifr;
    memset(&ifr, 0, sizeof(ifr));
    strlcpy(ifr.ifr_name, "lo0", sizeof(ifr.ifr_name));
    if (ioctl(sock, SIOCGIFFLAGS, &ifr) == 0) {
        ifr.ifr_flags |= (IFF_UP | IFF_RUNNING);
        if (ioctl(sock, SIOCSIFFLAGS, &ifr) < 0) {
            console_log("[ramdisk-init] lo0 SIOCSIFFLAGS failed: %s\n", strerror(errno));
        }
    }
    close(sock);
    console_log("[ramdisk-init] lo0 127.0.0.1/8 up\n");
}

static bool read_chosen_bytes(io_registry_entry_t chosen, CFStringRef key, void *out, size_t size) {
    CFTypeRef val = IORegistryEntryCreateCFProperty(chosen, key, kCFAllocatorDefault, 0);
    bool ok = val != NULL && CFGetTypeID(val) == CFDataGetTypeID()
        && (size_t)CFDataGetLength((CFDataRef)val) >= size;
    if (ok) {
        CFDataGetBytes((CFDataRef)val, CFRangeMake(0, (CFIndex)size), (UInt8 *)out);
    }
    if (val != NULL) {
        CFRelease(val);
    }
    return ok;
}

static CFStringRef copy_own_usb_serial(void) {
    io_registry_entry_t chosen = IORegistryEntryFromPath(0, "IODeviceTree:/chosen");
    if (chosen == IO_OBJECT_NULL) {
        return NULL;
    }
    uint32_t chip_id = 0;
    uint64_t ecid = 0;
    bool ok = read_chosen_bytes(chosen, CFSTR("chip-id"), &chip_id, sizeof(chip_id))
        && read_chosen_bytes(chosen, CFSTR("unique-chip-id"), &ecid, sizeof(ecid));
    IOObjectRelease(chosen);
    if (!ok) {
        return NULL;
    }
    return CFStringCreateWithFormat(kCFAllocatorDefault, NULL, CFSTR("%08X%016llX"), chip_id, ecid);
}

static void configure_usb_mux(void) {
    io_service_t service = IO_OBJECT_NULL;
    for (int attempt = 0; attempt < 50; attempt++) {
        CFMutableDictionaryRef matching = IOServiceMatching("IOUSBDeviceController");
        if (matching != NULL) {
            service = IOServiceGetMatchingService(0, matching);
        }
        if (service != IO_OBJECT_NULL) {
            break;
        }
        usleep(100000);
    }

    if (service == IO_OBJECT_NULL) {
        console_log("[ramdisk-init] IOUSBDeviceController service not found (USB mux unavailable)\n");
        return;
    }

    IOUSBDeviceControllerRef controller = NULL;
    IOReturn kr = IOUSBDeviceControllerCreateWithService(kCFAllocatorDefault, service, &controller);
    IOObjectRelease(service);
    if (kr != kIOReturnSuccess || controller == NULL) {
        console_log("[ramdisk-init] IOUSBDeviceControllerCreateWithService failed: 0x%x\n", (unsigned)kr);
        return;
    }

    bool from_controller_defaults = true;
    IOUSBDeviceDescriptionRef desc = IOUSBDeviceDescriptionCreateFromDefaultsAndController(
        kCFAllocatorDefault, controller);
    if (desc == NULL) {
        from_controller_defaults = false;
        desc = IOUSBDeviceDescriptionCreateFromDefaults(kCFAllocatorDefault);
    }
    if (desc == NULL) {
        desc = IOUSBDeviceDescriptionCreateFromControllerWithType(
            kCFAllocatorDefault, controller, CFSTR("standard"));
    }
    if (desc == NULL) {
        desc = IOUSBDeviceDescriptionCreateFromController(kCFAllocatorDefault, controller);
    }
    if (desc == NULL) {
        console_log("[ramdisk-init] failed to create IOUSBDeviceDescription\n");
        CFRelease(controller);
        return;
    }

    /* Present standard Apple usbmux VID/PID and the machine's 24-hex-char UDID serial. */
    IOUSBDeviceDescriptionSetVendorID(desc, 0x05ac);
    IOUSBDeviceDescriptionSetProductID(desc, 0x12a8);
    CFStringRef serial = copy_own_usb_serial();
    if (serial != NULL) {
        IOUSBDeviceDescriptionSetSerialString(desc, serial);
        CFRelease(serial);
    }
    CFMutableDictionaryRef info = _IOUSBDeviceDescriptionGetInfo(desc);
    if (info != NULL) {
        CFDictionarySetValue(info, CFSTR("AllowMultipleCreates"), kCFBooleanTrue);
    }

    /* Only append USBMux explicitly if we had to fall back away from the
     * controller defaults (which already include AppleUSBMux in config 1). */
    if (!from_controller_defaults) {
        (void)IOUSBDeviceDescriptionAppendConfigurationWithInterface(desc, CFSTR("USBMux"));
    }

    kr = IOUSBDeviceControllerSetDescription(controller, desc);
    console_log("[ramdisk-init] IOUSBDeviceControllerSetDescription -> 0x%x\n", (unsigned)kr);
    kr = IOUSBDeviceControllerForceOffBus(controller, 0);
    console_log("[ramdisk-init] IOUSBDeviceControllerForceOffBus(0) -> 0x%x\n", (unsigned)kr);
    kr = IOUSBDeviceControllerGoOffAndOnBus(controller, 250);
    console_log("[ramdisk-init] IOUSBDeviceControllerGoOffAndOnBus(250) -> 0x%x\n", (unsigned)kr);

    CFRelease(desc);
    /* Intentionally keep controller retained for the lifetime of ramdisk-init
     * so USB enumeration remains active. */
}

static void ensure_host_key(void) {
    const char *key_path = "/etc/dropbear/dropbear_ed25519_host_key";
    struct stat st;
    if (stat(key_path, &st) == 0 && st.st_size > 0) {
        return;
    }

    console_log("[ramdisk-init] generating ed25519 host key...\n");
    char *argv[] = {
        "dropbearkey", "-t", "ed25519", "-f", (char *)key_path, NULL,
    };
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&actions);
    posix_spawnattr_init(&attr);
    if (g_console_fd >= 0) {
        posix_spawn_file_actions_adddup2(&actions, g_console_fd, STDOUT_FILENO);
        posix_spawn_file_actions_adddup2(&actions, g_console_fd, STDERR_FILENO);
    }
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);

    pid_t pid = -1;
    int rc = posix_spawn(&pid, "/usr/libexec/ramdisk-dropbear", &actions, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    if (rc != 0) {
        console_log("[ramdisk-init] dropbearkey spawn failed: %s\n", strerror(rc));
        return;
    }
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    (void)chmod(key_path, 0600);
    console_log("[ramdisk-init] host key generated (status=%d)\n", status);
}

static int listen_ssh_v4(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);

    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_len = sizeof(sin);
    sin.sin_family = AF_INET;
    sin.sin_addr.s_addr = htonl(INADDR_ANY);
    sin.sin_port = htons(port);

    if (bind(fd, (struct sockaddr *)&sin, sizeof(sin)) < 0) {
        console_log("[ramdisk-init] bind 0.0.0.0:%u failed: %s\n", (unsigned)port, strerror(errno));
        close(fd);
        return -1;
    }
    if (listen(fd, 32) < 0) {
        console_log("[ramdisk-init] listen v4 failed: %s\n", strerror(errno));
        close(fd);
        return -1;
    }
    return fd;
}

static int listen_ssh_v6(uint16_t port) {
    int fd = socket(AF_INET6, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    (void)setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, sizeof(one));
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);

    struct sockaddr_in6 sin6;
    memset(&sin6, 0, sizeof(sin6));
    sin6.sin6_len = sizeof(sin6);
    sin6.sin6_family = AF_INET6;
    sin6.sin6_addr = in6addr_any;
    sin6.sin6_port = htons(port);

    if (bind(fd, (struct sockaddr *)&sin6, sizeof(sin6)) < 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, 32) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static void spawn_dropbear_session(int client_fd) {
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    sigset_t defsigs, emptymask;

    posix_spawn_file_actions_init(&actions);
    posix_spawnattr_init(&attr);

    posix_spawn_file_actions_adddup2(&actions, client_fd, STDIN_FILENO);
    posix_spawn_file_actions_adddup2(&actions, client_fd, STDOUT_FILENO);
    if (g_console_fd >= 0) {
        posix_spawn_file_actions_adddup2(&actions, g_console_fd, STDERR_FILENO);
    } else {
        posix_spawn_file_actions_adddup2(&actions, STDERR_FILENO, STDERR_FILENO);
    }

    sigemptyset(&emptymask);
    sigemptyset(&defsigs);
    sigaddset(&defsigs, SIGPIPE);
    sigaddset(&defsigs, SIGCHLD);
    sigaddset(&defsigs, SIGTERM);
    sigaddset(&defsigs, SIGINT);

    posix_spawnattr_setflags(&attr,
        POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);
    posix_spawnattr_setsigdefault(&attr, &defsigs);
    posix_spawnattr_setsigmask(&attr, &emptymask);

    char *argv[] = {
        "dropbear",
        "-i",
        "-r",
        "/etc/dropbear/dropbear_ed25519_host_key",
        NULL,
    };

    pid_t pid = -1;
    int rc = posix_spawn(&pid, "/usr/libexec/ramdisk-dropbear", &actions, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);

    if (rc != 0) {
        console_log("[ramdisk-init] posix_spawn(dropbear) failed: %s\n", strerror(rc));
    } else {
        console_log("[ramdisk-init] spawned dropbear session pid=%d\n", (int)pid);
    }
}

int main(int argc, char **argv) {
    (void)argc;
    (void)argv;

    g_console_fd = open("/dev/console", O_RDWR | O_CLOEXEC);
    if (g_console_fd >= 0) {
        (void)dup2(g_console_fd, STDOUT_FILENO);
        (void)dup2(g_console_fd, STDERR_FILENO);
    }

    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_sigterm;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);

    struct sigaction sa_chld;
    memset(&sa_chld, 0, sizeof(sa_chld));
    sa_chld.sa_handler = on_sigchld;
    sa_chld.sa_flags = SA_NOCLDSTOP;
    sigaction(SIGCHLD, &sa_chld, NULL);

    console_log("\n[ramdisk-init] iOS SSH Ramdisk starting (pid=%d, uid=%u)\n",
        (int)getpid(), (unsigned)getuid());

    prepare_filesystem();
    configure_loopback();
    configure_usb_mux();
    ensure_host_key();

    int fd4 = listen_ssh_v4(22);
    int fd6 = listen_ssh_v6(22);
    if (fd4 < 0 && fd6 < 0) {
        console_log("[ramdisk-init] FATAL: could not listen on TCP port 22\n");
        while (!g_stop) {
            sleep(5);
        }
        return 1;
    }

    console_log("[ramdisk-init] SSH ready on port 22 (v4=%d, v6=%d)\n", fd4, fd6);

    while (!g_stop) {
        while (waitpid(-1, NULL, WNOHANG) > 0) {}

        struct pollfd pfds[2];
        nfds_t nfds = 0;
        if (fd4 >= 0) {
            pfds[nfds].fd = fd4;
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            nfds++;
        }
        if (fd6 >= 0) {
            pfds[nfds].fd = fd6;
            pfds[nfds].events = POLLIN;
            pfds[nfds].revents = 0;
            nfds++;
        }

        int pr = poll(pfds, nfds, 1000);
        if (pr <= 0) {
            continue;
        }
        for (nfds_t i = 0; i < nfds; i++) {
            if (!(pfds[i].revents & POLLIN)) {
                continue;
            }
            struct sockaddr_storage ss;
            socklen_t slen = sizeof(ss);
            int cfd = accept(pfds[i].fd, (struct sockaddr *)&ss, &slen);
            if (cfd < 0) {
                continue;
            }
            (void)fcntl(cfd, F_SETFD, FD_CLOEXEC);
            spawn_dropbear_session(cfd);
            close(cfd);
        }
    }

    if (fd4 >= 0) close(fd4);
    if (fd6 >= 0) close(fd6);
    if (g_console_fd >= 0) close(g_console_fd);
    return 0;
}
