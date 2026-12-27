// Raw-HCI transport for bluetoothd. Fills the five BTVirtual transport callback slots, which
// bluetoothd only fills on a chipset with a virtual controller, with a transport that carries H4
// packets to the host: it listens on the UNIX socket /private/var/mobile/vphone-bthci.sock and
// vphoned bridges the connection. The code locations come from VPhoneBTHCILocate; when they do not
// match exactly once, the library does nothing.
#include <dlfcn.h>
#include <errno.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <os/log.h>
#include <pthread.h>
#include <ptrauth.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/ucred.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#include "VPhoneBTHCILocator.h"
#include "VPhoneBTHCIQueue.h"

#define VPHONE_BTHCI_TYPES 8

typedef void (^VPhoneBTHCIBlock)(int status, void *buffer, unsigned length);

typedef struct {
    int type;
    void *statusBlock;  // cfg+0x10; stored and never called
    void *readBlock;    // cfg+0x30
    void *writeBlock;   // cfg+0x38
} VPhoneBTHCITransport;

typedef ssize_t (*VPhoneBTHCIWriter)(int, const void *, size_t);

static os_log_t vphoneLogHandle = OS_LOG_DEFAULT;
static pthread_mutex_t vphoneLock = PTHREAD_MUTEX_INITIALIZER;
static VPhoneBTHCITransport *vphoneTransports[VPHONE_BTHCI_TYPES];  // guarded by vphoneLock
static VPhoneBTHCIQueue vphoneQueue;                                // guarded by vphoneLock
static int vphoneSocket = -1;                                       // guarded by vphoneLock
static const char *vphoneSocketPath = "/private/var/mobile/vphone-bthci.sock";
static uid_t vphoneRequiredPeerUID = 0;  // the only peer uid allowed; tests set their own
static void (*vphoneStackLock)(void);
static void (*vphoneStackUnlock)(void);
static int (*vphoneOrigVirtualSend)(uint32_t packetType, uint32_t hdrWord0, uint32_t payloadLen);
static void (*vphoneCopyPayload)(uint8_t *dst);
static void (*vphoneHandleRead)(uint32_t type, uint32_t status, uint8_t *buffer, unsigned length);
static int vphoneLoggedSCOTx;
static int vphoneLoggedSCORx;
static int vphoneLoggedSCODrop;

__attribute__((format(printf, 1, 2))) static void vphoneLog(const char *format, ...) {
    char line[256];
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(line, sizeof(line), format, arguments);
    va_end(arguments);
    os_log(vphoneLogHandle, "%{public}s", line);
}

// MARK: - Socket

static int vphoneSetSendTimeout(int fd, time_t sec, suseconds_t usec) {
    struct timeval timeout = {.tv_sec = sec, .tv_usec = usec};
    return setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
}

static int vphoneConfigureSocket(int fd) {
    int on = 1;
    if (vphoneSetSendTimeout(fd, 1, 0) != 0)
        return -1;
    return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
}

/// 1 when the connected peer's uid is vphoneRequiredPeerUID; 0 (logged) otherwise, or when the
/// peer's credentials cannot be read.
static int vphonePeerAllowed(int fd) {
    struct xucred cred;
    socklen_t size = sizeof cred;
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &size) != 0) {
        vphoneLog("peer check failed: %s", strerror(errno));
        return 0;
    }
    if (cred.cr_version != XUCRED_VERSION) {
        vphoneLog("peer check failed: bad xucred version");
        return 0;
    }
    if (cred.cr_uid != vphoneRequiredPeerUID) {
        vphoneLog("rejected peer uid %u", (unsigned)cred.cr_uid);
        return 0;
    }
    return 1;
}

/// Writes all of `bytes`. The 1 s send timeout restarts after every partial write, so the whole
/// write is also bounded by one second: a peer that stops reading fails the write after about 1 s.
static int vphoneWriteFully(VPhoneBTHCIWriter writer, int fd, const uint8_t *bytes, size_t length) {
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 1000000000ull;
    while (length > 0) {
        ssize_t written = writer(fd, bytes, length);
        if (written < 0 && errno == EINTR)
            continue;
        if (written <= 0)
            return -1;
        bytes += written;
        length -= (size_t)written;
        if (length > 0 && clock_gettime_nsec_np(CLOCK_MONOTONIC) >= deadline)
            return -1;
    }
    return 0;
}

static int vphoneReadFully(int fd, uint8_t *bytes, size_t length) {
    while (length > 0) {
        ssize_t count = read(fd, bytes, length);
        if (count < 0 && errno == EINTR)
            continue;
        if (count <= 0)
            return -1;
        bytes += count;
        length -= (size_t)count;
    }
    return 0;
}

// MARK: - Sending

/// Length of the H4 packet at the front of `bytes`, or 0 when it is not a whole command, ACL or SCO packet.
static size_t vphonePacketLength(const uint8_t *bytes, size_t available) {
    if (available >= 4 && bytes[0] == 0x01)
        return 1 + 3 + (size_t)bytes[3];
    if (available >= 5 && bytes[0] == 0x02)
        return 1 + 4 + ((size_t)bytes[3] | (size_t)bytes[4] << 8);
    if (available >= 4 && bytes[0] == 0x03)
        return 1 + 3 + (size_t)bytes[3];
    return 0;
}

/// Returns NULL on a complete write, otherwise the reason the frame was dropped.
static const char *vphoneSendSCOLocked(const uint8_t *bytes, size_t length) {
    if (vphoneSocket < 0)
        return "disconnected";
    if (vphoneQueue.length)
        return "queue-pending";
    // bluetoothd's iOS sandbox denies poll(2) with EPERM, and Darwin AF_UNIX ignores
    // MSG_DONTWAIT on a blocking socket. A 1 us SO_SNDTIMEO bounds write(2) without
    // toggling O_NONBLOCK, which would also affect vphoneReadPacket. Under backpressure,
    // frames within SO_SNDLOWAT (2048 B on Darwin AF_UNIX, at most 259 B per SCO frame)
    // write in full or return EAGAIN. Shut down the stream on any positive short write
    // so a committed H4 prefix cannot corrupt subsequent frames.
    if (vphoneSetSendTimeout(vphoneSocket, 0, 1) != 0)
        return "disconnected";
    ssize_t n = write(vphoneSocket, bytes, length);
    int error = errno;
    if (vphoneSetSendTimeout(vphoneSocket, 1, 0) != 0)
        shutdown(vphoneSocket, SHUT_RDWR);
    if (n == (ssize_t)length)
        return NULL;
    if (n < 0 && (error == EAGAIN || error == EWOULDBLOCK || error == EINTR))
        return "congested";
    if (n < 0 && (error == EPIPE || error == ENOTCONN || error == ECONNRESET || error == EBADF))
        return "disconnected";
    if (n > 0)
        shutdown(vphoneSocket, SHUT_RDWR);  // A committed H4 prefix cannot be dropped.
    return "short-write";
}

/// Sends one SCO H4 packet directly without queuing it behind boot commands. 1 when sent, 0 otherwise.
static int vphoneSendSCO(const uint8_t *bytes, size_t length) {
    // A command write or boot flush may hold this lock for a full send timeout.
    const char *reason = "lock-busy";
    if (pthread_mutex_trylock(&vphoneLock) == 0) {
        reason = vphoneSendSCOLocked(bytes, length);
        pthread_mutex_unlock(&vphoneLock);
    }
    if (reason && !__sync_lock_test_and_set(&vphoneLoggedSCODrop, 1))
        vphoneLog("SCO TX dropped: %s", reason);
    return reason == NULL;
}

/// Sends one H4 packet or queues it while disconnected. 1 when sent or queued, 0 when dropped.
static int vphoneSend(const uint8_t *bytes, size_t length) {
    int result = 1;
    pthread_mutex_lock(&vphoneLock);
    if (vphoneSocket >= 0 && vphoneQueue.length == 0) {
        if (vphoneWriteFully(write, vphoneSocket, bytes, length) == 0) {
            pthread_mutex_unlock(&vphoneLock);
            return 1;
        }
        shutdown(vphoneSocket, SHUT_RDWR);
    }
    if (!VPhoneBTHCIQueueAppend(&vphoneQueue, bytes, length)) {
        vphoneLog("queue full; dropped %zu bytes", length);
        result = 0;
    }
    pthread_mutex_unlock(&vphoneLock);
    return result;
}

/// Writes the queue packet by packet. A failed packet and all later ones stay queued, in order.
static void vphoneFlush(VPhoneBTHCIWriter writer) {
    pthread_mutex_lock(&vphoneLock);
    size_t offset = 0;
    while (offset < vphoneQueue.length) {
        size_t length = vphonePacketLength(vphoneQueue.bytes + offset, vphoneQueue.length - offset);
        if (length == 0 || length > vphoneQueue.length - offset) {
            offset = vphoneQueue.length;  // not a packet this shim queued; drop the rest
            break;
        }
        if (vphoneWriteFully(writer, vphoneSocket, vphoneQueue.bytes + offset, length) != 0) {
            shutdown(vphoneSocket, SHUT_RDWR);
            break;
        }
        offset += length;
    }
    vphoneQueue.length -= offset;
    memmove(vphoneQueue.bytes, vphoneQueue.bytes + offset, vphoneQueue.length);
    pthread_mutex_unlock(&vphoneLock);
}

// MARK: - Callbacks

static void vphoneCfgInit(void *cfg) { (void)cfg; }

static int vphoneCreate(void *cfg, void **handle) {
    int type = *(int *)cfg;
    VPhoneBTHCITransport *transport = calloc(1, sizeof(*transport));
    if (!transport)
        return 0;
    transport->type = type;
    transport->statusBlock = *(void **)((char *)cfg + 0x10);
    transport->readBlock = *(void **)((char *)cfg + 0x30);
    transport->writeBlock = *(void **)((char *)cfg + 0x38);
    if (type >= 0 && type < VPHONE_BTHCI_TYPES) {
        pthread_mutex_lock(&vphoneLock);
        vphoneTransports[type] = transport;
        pthread_mutex_unlock(&vphoneLock);
    }
    *handle = transport;
    return 1;
}

static int vphoneDestroy(void **handle) {
    VPhoneBTHCITransport *transport = handle ? *handle : NULL;
    if (!transport)
        return 1;
    pthread_mutex_lock(&vphoneLock);
    if (transport->type >= 0 && transport->type < VPHONE_BTHCI_TYPES &&
        vphoneTransports[transport->type] == transport)
        vphoneTransports[transport->type] = NULL;
    pthread_mutex_unlock(&vphoneLock);
    free(transport);
    *handle = NULL;
    return 1;
}

static int vphoneWrite(void *handle, uint8_t *buffer, unsigned length, unsigned *written, int timeout,
                       void (*completion)(void *)) {
    (void)timeout;
    VPhoneBTHCITransport *transport = handle;
    uint8_t indicator = transport->type == 2 ? 0x01 : transport->type == 3 ? 0x02 : 0;
    int status = 0;
    if (indicator) {
        uint8_t *packet = malloc((size_t)length + 1);
        if (!packet) {
            status = -1;
        } else {
            packet[0] = indicator;
            memcpy(packet + 1, buffer, length);
            status = vphoneSend(packet, (size_t)length + 1) ? 0 : -1;
            free(packet);
        }
    }
    if (written)
        *written = length;
    if (transport->writeBlock)
        ((VPhoneBTHCIBlock)transport->writeBlock)(status, buffer, length);
    if (completion)
        completion(buffer);
    return 1;
}

static int vphoneVirtualSend(uint32_t packetType, uint32_t hdrWord0, uint32_t payloadLen) {
    if (packetType != 3)
        return vphoneOrigVirtualSend(packetType, hdrWord0, payloadLen);
    if (payloadLen == 0 || payloadLen > 255 || !vphoneCopyPayload)
        return 101;
    // The first chunk of a split SCO send carries a private 0x4000 marker.
    uint32_t handle = hdrWord0 & 0x0fffu;
    uint8_t packet[4 + 255];
    packet[0] = 0x03;
    packet[1] = (uint8_t)handle;
    packet[2] = (uint8_t)(handle >> 8);
    packet[3] = (uint8_t)payloadLen;
    vphoneCopyPayload(packet + 4);
    if (!vphoneSendSCO(packet, 4 + (size_t)payloadLen))
        return 101;
    if (!__sync_lock_test_and_set(&vphoneLoggedSCOTx, 1))
        vphoneLog("SCO TX active (first packet %u bytes)", payloadLen);
    return 0x271;  // matches BTVirtual_send accepted/queued status for command and ACL
}

static int vphoneIsValid(void *handle) {
    int valid = 0;
    pthread_mutex_lock(&vphoneLock);
    for (int i = 0; i < VPHONE_BTHCI_TYPES; i++)
        if (handle && vphoneTransports[i] == handle)
            valid = 1;
    pthread_mutex_unlock(&vphoneLock);
    return valid;
}

// MARK: - Receiving

/// Hands `packet` (malloc'd, without the H4 indicator) to the transport for `type`, which frees it.
static void vphoneDeliver(int type, uint8_t *packet, unsigned length) {
    pthread_mutex_lock(&vphoneLock);
    VPhoneBTHCITransport *transport = vphoneTransports[type];
    void *readBlock = transport ? transport->readBlock : NULL;
    pthread_mutex_unlock(&vphoneLock);
    if (!readBlock) {
        vphoneLog("no transport %d; dropped", type);
        free(packet);
        return;
    }
    vphoneStackLock();
    ((VPhoneBTHCIBlock)readBlock)(0, packet, length);
    vphoneStackUnlock();
}

/// Reads one host packet and delivers it. 0 to continue; -1 on end of file, error or a bad indicator.
static int vphoneReadPacket(int fd) {
    uint8_t indicator;
    if (vphoneReadFully(fd, &indicator, 1) != 0)
        return -1;
    size_t headerLength, payloadLength;
    int type;
    uint8_t header[4];
    if (indicator == 0x04) {
        headerLength = 2;
        type = 2;
    } else if (indicator == 0x02) {
        headerLength = 4;
        type = 3;
    } else if (indicator == 0x03) {
        headerLength = 3;
        type = 3;
    } else {
        return -1;
    }
    if (vphoneReadFully(fd, header, headerLength) != 0)
        return -1;
    payloadLength = indicator == 0x02 ? ((size_t)header[2] | (size_t)header[3] << 8)
                    : indicator == 0x04 ? header[1]
                                        : header[2];
    uint8_t *packet = malloc(headerLength + payloadLength);
    if (!packet)
        return -1;
    memcpy(packet, header, headerLength);
    if (vphoneReadFully(fd, packet + headerLength, payloadLength) != 0) {
        free(packet);
        return -1;
    }
    if (indicator == 0x03) {
        if (!vphoneHandleRead) {
            free(packet);
            return 0;
        }
        if (!__sync_lock_test_and_set(&vphoneLoggedSCORx, 1))
            vphoneLog("SCO RX active (first packet %u bytes)", (unsigned)payloadLength);
        vphoneStackLock();
        vphoneHandleRead(3, 0, packet, (unsigned)(headerLength + payloadLength));
        vphoneStackUnlock();
        return 0;
    }
    vphoneDeliver(type, packet, (unsigned)(headerLength + payloadLength));
    return 0;
}

/// Binds the listener at vphoneSocketPath, mode 0600, retrying with backoff. Returns the listening
/// descriptor.
static int vphoneListen(void) {
    unsigned attempt = 0;
    for (;;) {
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        struct sockaddr_un address = {.sun_len = sizeof(address), .sun_family = AF_UNIX};
        int fits = strlcpy(address.sun_path, vphoneSocketPath, sizeof(address.sun_path)) <
                   sizeof(address.sun_path);
        if (!fits)
            errno = ENAMETOOLONG;
        if (fd >= 0 && fits) {
            unlink(vphoneSocketPath);
            if (bind(fd, (struct sockaddr *)&address, sizeof(address)) == 0 &&
                chmod(vphoneSocketPath, 0600) == 0 && listen(fd, 1) == 0) {
                vphoneLog("listening on %s", vphoneSocketPath);
                return fd;
            }
        }
        int error = errno;
        if (fd >= 0)
            close(fd);
        vphoneLog("bind failed: %s", strerror(error));
        usleep(VPhoneBTHCIBackoffMilliseconds(attempt++) * 1000);
    }
}

static void *vphoneListenLoop(void *argument) {
    (void)argument;
    int listener = vphoneListen();
    unsigned attempt = 0;
    for (;;) {
        int fd = accept(listener, NULL, NULL);
        if (fd < 0) {
            if (errno == EINTR || errno == ECONNABORTED)
                continue;
            vphoneLog("accept failed: %s", strerror(errno));
            usleep(VPhoneBTHCIBackoffMilliseconds(attempt++) * 1000);
            continue;
        }
        attempt = 0;
        if (vphoneConfigureSocket(fd) != 0) {
            vphoneLog("configure failed: %s", strerror(errno));
            close(fd);
            continue;
        }
        if (!vphonePeerAllowed(fd)) {
            close(fd);
            continue;
        }
        vphoneLog("client connected");
        pthread_mutex_lock(&vphoneLock);
        vphoneSocket = fd;
        pthread_mutex_unlock(&vphoneLock);
        vphoneFlush(write);
        while (vphoneReadPacket(fd) == 0) {
        }
        vphoneLog("client disconnected");
        pthread_mutex_lock(&vphoneLock);
        close(fd);
        vphoneSocket = -1;
        pthread_mutex_unlock(&vphoneLock);
    }
    return NULL;
}

static int vphoneSectionContains(const struct mach_header_64 *header, intptr_t slide,
                                 const char *segment, const char *section, uint64_t address,
                                 size_t size) {
    unsigned long sectSize = 0;
    const uint8_t *sect = getsectiondata(header, segment, section, &sectSize);
    if (!sect || sectSize < size)
        return 0;
    uint64_t start = (uint64_t)(uintptr_t)sect - (uint64_t)slide;
    return address >= start && address - start <= sectSize - size;
}

static int vphoneCallTargetsSymbol(const struct mach_header_64 *header, intptr_t slide,
                                   uint64_t callAddress, const char *symbolName) {
    if (!callAddress)
        return 0;
    uint64_t slotAddress = 0;
    unsigned long stubsSize = 0;
    const uint8_t *stubs = getsectiondata(header, "__TEXT", "__auth_stubs", &stubsSize);
    int decoded = stubs && VPhoneBTHCIStubSlot(
                               stubs, (uint64_t)(uintptr_t)stubs - (uint64_t)slide, stubsSize,
                               callAddress, &slotAddress);
    if (!decoded) {
        stubs = getsectiondata(header, "__TEXT", "__stubs", &stubsSize);
        decoded = stubs && VPhoneBTHCIStubSlot(
                               stubs, (uint64_t)(uintptr_t)stubs - (uint64_t)slide, stubsSize,
                               callAddress, &slotAddress);
    }
    if (!decoded || (slotAddress & (sizeof(void *) - 1)) != 0)
        return 0;
    int inGot =
        vphoneSectionContains(header, slide, "__DATA_CONST", "__auth_got", slotAddress,
                              sizeof(void *)) ||
        vphoneSectionContains(header, slide, "__DATA_CONST", "__got", slotAddress,
                              sizeof(void *)) ||
        vphoneSectionContains(header, slide, "__DATA", "__got", slotAddress, sizeof(void *)) ||
        vphoneSectionContains(header, slide, "__DATA", "__la_symbol_ptr", slotAddress,
                              sizeof(void *));
    if (!inGot)
        return 0;
    void *expected = dlsym(RTLD_DEFAULT, symbolName);
    if (!expected)
        return 0;
    void *bound = *(void *const *)(uintptr_t)(slotAddress + (uint64_t)slide);
    return ptrauth_strip(bound, ptrauth_key_function_pointer) ==
           ptrauth_strip(expected, ptrauth_key_function_pointer);
}

// MARK: - Install

static void **vphoneSCOSendSlot(const struct mach_header_64 *header, intptr_t slide,
                                const VPhoneBTHCISCOSites *sco) {
    if ((sco->virtTable & 7) != 0 ||
        !vphoneSectionContains(header, slide, "__DATA", "__data", sco->virtTable, 0x38))
        return NULL;
    uintptr_t table = (uintptr_t)(sco->virtTable + (uint64_t)slide);
    void **sendSlot = (void **)(table + 0x30);
    void *expectedSend = (void *)(uintptr_t)(sco->virtualSend + (uint64_t)slide);
    if (ptrauth_strip(*sendSlot, ptrauth_key_function_pointer) != expectedSend)
        return NULL;

    const char *tableName = *(const char *const *)(table + 0x08);
    if (!vphoneSectionContains(header, slide, "__TEXT", "__cstring",
                               (uint64_t)(uintptr_t)tableName - (uint64_t)slide, sizeof("VIRT")) ||
        memcmp(tableName, "VIRT", sizeof("VIRT")) != 0)
        return NULL;
    return sendSlot;
}

__attribute__((constructor)) static void vphoneInstall(void) {
    static const char suffix[] = "/usr/sbin/bluetoothd";
    vphoneLogHandle = os_log_create("com.vphone.bthci", "transport");
    uint32_t imageIndex = UINT32_MAX;
    for (uint32_t i = 0, count = _dyld_image_count(); i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        size_t nameLength = name ? strlen(name) : 0;
        if (nameLength >= sizeof(suffix) - 1 &&
            strcmp(name + nameLength - (sizeof(suffix) - 1), suffix) == 0) {
            imageIndex = i;
            break;
        }
    }
    if (imageIndex == UINT32_MAX) {
        vphoneLog("inert: not bluetoothd");
        return;
    }

    const struct mach_header_64 *header =
        (const struct mach_header_64 *)_dyld_get_image_header(imageIndex);
    intptr_t slide = _dyld_get_image_vmaddr_slide(imageIndex);
    unsigned long textSize = 0, cstringSize = 0;
    const uint8_t *text = getsectiondata(header, "__TEXT", "__text", &textSize);
    const uint8_t *cstrings = getsectiondata(header, "__TEXT", "__cstring", &cstringSize);
    VPhoneBTHCISites sites;
    if (!text || !cstrings ||
        !VPhoneBTHCILocate(text, (uint64_t)(uintptr_t)text - (uint64_t)slide, textSize, cstrings,
                           (uint64_t)(uintptr_t)cstrings - (uint64_t)slide, cstringSize, &sites)) {
        vphoneLog("inert: code locations not matched once");
        return;
    }
    if (!sites.lockCall ||
        !vphoneCallTargetsSymbol(header, slide, sites.lockCall, "pthread_mutex_lock") ||
        (sites.unlockCall &&
         !vphoneCallTargetsSymbol(header, slide, sites.unlockCall, "pthread_mutex_unlock"))) {
        vphoneLog("inert: stack lock calls do not target pthread_mutex");
        return;
    }

    vphoneStackLock = ptrauth_sign_unauthenticated((void (*)(void))(uintptr_t)(sites.lock + (uint64_t)slide),
                                                   ptrauth_key_function_pointer, 0);
    vphoneStackUnlock = ptrauth_sign_unauthenticated(
        (void (*)(void))(uintptr_t)(sites.unlock + (uint64_t)slide), ptrauth_key_function_pointer, 0);
    void **slots = (void **)(uintptr_t)(sites.slots + (uint64_t)slide);
    slots[0] = (void *)vphoneCfgInit;
    slots[1] = (void *)vphoneCreate;
    slots[2] = (void *)vphoneDestroy;
    slots[3] = (void *)vphoneWrite;
    slots[4] = (void *)vphoneIsValid;
    vphoneLog("callbacks installed");

    VPhoneBTHCISCOSites sco;
    if (VPhoneBTHCILocateSCO(text, (uint64_t)(uintptr_t)text - (uint64_t)slide, textSize, cstrings,
                             (uint64_t)(uintptr_t)cstrings - (uint64_t)slide, cstringSize, &sco)) {
        void **sendSlot = vphoneSCOSendSlot(header, slide, &sco);
        if (!sendSlot) {
            vphoneLog("SCO transport inert: VIRT table verification failed");
        } else {
            vphoneCopyPayload = ptrauth_sign_unauthenticated(
                (void (*)(uint8_t *))(uintptr_t)(sco.copyPayload + (uint64_t)slide),
                ptrauth_key_function_pointer, 0);
            vphoneHandleRead = ptrauth_sign_unauthenticated(
                (void (*)(uint32_t, uint32_t, uint8_t *, unsigned))(uintptr_t)(sco.handleRead +
                                                                               (uint64_t)slide),
                ptrauth_key_function_pointer, 0);
            vphoneOrigVirtualSend = (int (*)(uint32_t, uint32_t, uint32_t))*sendSlot;
            *sendSlot = (void *)vphoneVirtualSend;
            vphoneLog("SCO transport installed");
        }
    } else {
        vphoneLog("SCO transport inert: code locations not matched once");
    }

    pthread_t thread;
    if (pthread_create(&thread, NULL, vphoneListenLoop, NULL) == 0)
        pthread_detach(thread);
}
