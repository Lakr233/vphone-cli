// Drives the shim's send, flush, write and read paths through socketpairs and stub blocks, and its
// listener through a UNIX socket under /tmp.
// The shim source is included, not linked, so the file-static helpers are reachable.
#include <fcntl.h>
#include <os/log.h>
#include <pthread.h>
#include <sys/stat.h>
#include <time.h>

// Capture the shim's log lines instead of sending them to os_log.
static char logLines[64][256];
static int logCount;
static pthread_mutex_t logMutex = PTHREAD_MUTEX_INITIALIZER;
static void captureLog(const char *line) {
    pthread_mutex_lock(&logMutex);
    if (logCount < 64)
        snprintf(logLines[logCount++], sizeof(logLines[0]), "%s", line);
    pthread_mutex_unlock(&logMutex);
}
#undef os_log
#define os_log(handle, format, line) captureLog(line)
#include "libvphonebthci.c"

static int failures;

#define CHECK(condition)                                                                           \
    do {                                                                                           \
        if (!(condition)) {                                                                        \
            failures++;                                                                            \
            fprintf(stderr, "FAILED %s:%d: %s\n", __FILE__, __LINE__, #condition);                 \
        }                                                                                          \
    } while (0)

static int logged(const char *text);

static int writeStatus = -99;
static int writeCalls;
static uint8_t received[512];
static unsigned receivedLength;
static int receivedStatus = -99;
static int stackDepth;
static int stackDepthAtDelivery = -1;

static void stubStackLock(void) { stackDepth++; }
static void stubStackUnlock(void) { stackDepth--; }

static void reset(void) {
    pthread_mutex_lock(&vphoneLock);
    vphoneQueue.length = 0;
    vphoneSocket = -1;
    pthread_mutex_unlock(&vphoneLock);
    vphoneLoggedSCODrop = 0;
    writeStatus = -99;
    writeCalls = 0;
    receivedLength = 0;
    receivedStatus = -99;
    stackDepthAtDelivery = -1;
}

static void makeSocketPair(int fds[2]) {
    CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0);
    CHECK(vphoneConfigureSocket(fds[0]) == 0);
    struct timeval timeout = {.tv_sec = 2};
    CHECK(setsockopt(fds[1], SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) == 0);
    pthread_mutex_lock(&vphoneLock);
    vphoneSocket = fds[0];
    pthread_mutex_unlock(&vphoneLock);
}

/// Creates a transport of `type` whose blocks record what they receive.
static void *createTransport(int type) {
    void *cfg[8] = {0};
    *(int *)cfg = type;
    cfg[6] = (void *)^(int status, void *buffer, unsigned length) {
        receivedStatus = status;
        receivedLength = length;
        stackDepthAtDelivery = stackDepth;
        memcpy(received, buffer, length < sizeof(received) ? length : sizeof(received));
        free(buffer);
    };
    cfg[7] = (void *)^(int status, void *buffer, unsigned length) {
        (void)buffer;
        (void)length;
        writeStatus = status;
        writeCalls++;
    };
    void *handle = NULL;
    CHECK(vphoneCreate(cfg, &handle) == 1);
    return handle;
}

static void completionStub(void *buffer) { (void)buffer; }

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

static void unreadingPeer(void) {
    reset();
    int fds[2];
    makeSocketPair(fds);
    enum { Payload = 60000 };
    uint8_t *packet = calloc(1, 5 + Payload);
    packet[0] = 0x02;
    packet[3] = Payload & 0xff;
    packet[4] = Payload >> 8;
    double start = now();
    CHECK(vphoneSend(packet, 5 + Payload) == 1);
    double elapsed = now() - start;
    CHECK(elapsed >= 0.9&& elapsed < 1.5);
    CHECK(vphoneQueue.length == 5 + Payload);
    free(packet);
    close(fds[0]);
    close(fds[1]);
}

static void closedPeer(void) {
    reset();
    int fds[2];
    makeSocketPair(fds);
    close(fds[1]);
    void *handle = createTransport(2);
    uint8_t command[3] = {0x03, 0x0c, 0x00};
    unsigned written = 0;
    CHECK(vphoneWrite(handle, command, sizeof(command), &written, 0, completionStub) == 1);
    CHECK(written == sizeof(command));
    CHECK(writeCalls == 1 && writeStatus == 0);
    CHECK(vphoneQueue.length == 4 && vphoneQueue.bytes[0] == 0x01 && vphoneQueue.bytes[1] == 0x03);
    CHECK(vphoneIsValid(handle) == 1);
    CHECK(vphoneDestroy(&handle) == 1 && handle == NULL);
    close(fds[0]);
}

static void hostPacket(void) {
    reset();
    int fds[2];
    makeSocketPair(fds);
    void *handle = createTransport(2);
    const uint8_t stream[] = {0x04, 0x0e, 0x04, 0x01, 0x03, 0x0c, 0x00};
    CHECK(write(fds[1], stream, sizeof(stream)) == (ssize_t)sizeof(stream));
    CHECK(vphoneReadPacket(fds[0]) == 0);
    CHECK(receivedStatus == 0 && receivedLength == 6);
    CHECK(memcmp(received, stream + 1, 6) == 0);
    CHECK(stackDepthAtDelivery == 1 && stackDepth == 0);

    const uint8_t bad[] = {0x09};
    CHECK(write(fds[1], bad, sizeof(bad)) == 1);
    CHECK(vphoneReadPacket(fds[0]) == -1);

    CHECK(vphoneDestroy(&handle) == 1);
    close(fds[0]);
    close(fds[1]);
}

static void fullQueue(void) {
    reset();
    void *handle = createTransport(2);
    vphoneQueue.length = VPHONE_BTHCI_QUEUE_CAPACITY;
    uint8_t command[3] = {0x03, 0x0c, 0x00};
    CHECK(vphoneWrite(handle, command, sizeof(command), NULL, 0, completionStub) == 1);
    CHECK(writeCalls == 1 && writeStatus != 0);
    CHECK(vphoneQueue.length == VPHONE_BTHCI_QUEUE_CAPACITY);
    CHECK(logged("queue full; dropped 4 bytes"));
    CHECK(vphoneDestroy(&handle) == 1);
}

static const uint8_t packetOne[] = {0x01, 0x03, 0x0c, 0x01, 0xaa};
static const uint8_t packetTwo[] = {0x02, 0x01, 0x00, 0x02, 0x00, 0xbb, 0xcc};
static const uint8_t packetThree[] = {0x01, 0x05, 0x0c, 0x02, 0xdd, 0xee};
static int flushCalls;

static ssize_t failingSecond(int fd, const void *bytes, size_t length) {
    (void)fd;
    (void)bytes;
    return ++flushCalls == 2 ? -1 : (ssize_t)length;
}

static void failedFlush(void) {
    reset();
    int fds[2];
    makeSocketPair(fds);
    VPhoneBTHCIQueueAppend(&vphoneQueue, packetOne, sizeof(packetOne));
    VPhoneBTHCIQueueAppend(&vphoneQueue, packetTwo, sizeof(packetTwo));
    VPhoneBTHCIQueueAppend(&vphoneQueue, packetThree, sizeof(packetThree));
    flushCalls = 0;
    vphoneFlush(failingSecond);
    CHECK(flushCalls == 2);
    CHECK(vphoneQueue.length == sizeof(packetTwo) + sizeof(packetThree));
    CHECK(memcmp(vphoneQueue.bytes, packetTwo, sizeof(packetTwo)) == 0);
    CHECK(memcmp(vphoneQueue.bytes + sizeof(packetTwo), packetThree, sizeof(packetThree)) == 0);
    close(fds[0]);
    close(fds[1]);
}

static int waitFor(int (*condition)(void)) {
    for (double end = now() + 5; now() < end; usleep(10000))
        if (condition())
            return 1;
    return 0;
}

static int socketIsClosed(void) {
    pthread_mutex_lock(&vphoneLock);
    int closed = vphoneSocket == -1;
    pthread_mutex_unlock(&vphoneLock);
    return closed;
}

static int socketIsOpen(void) { return !socketIsClosed(); }
static int packetReceived(void) { return receivedLength == 6; }

static int loggedCount(const char *text) {
    pthread_mutex_lock(&logMutex);
    int found = 0;
    for (int i = 0; i < logCount; i++)
        if (strstr(logLines[i], text))
            found++;
    pthread_mutex_unlock(&logMutex);
    return found;
}

static int logged(const char *text) { return loggedCount(text) > 0; }

static char testSocketPath[104];
static char missingDirectoryPath[128];

static int isListening(void) { return logged("listening on "); }

/// The listen loop has failed to bind twice, so it retried after the first failure.
static int bindFailureRetried(void) {
    char text[64];
    snprintf(text, sizeof(text), "bind failed: %s", strerror(ENOENT));
    return loggedCount(text) >= 2;
}

static void removeTestSocket(void) { unlink(testSocketPath); }

static int connectClient(void) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un address = {.sun_len = sizeof(address), .sun_family = AF_UNIX};
    strlcpy(address.sun_path, testSocketPath, sizeof(address.sun_path));
    CHECK(connect(fd, (struct sockaddr *)&address, sizeof(address)) == 0);
    struct timeval timeout = {.tv_sec = 2};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    return fd;
}

/// Reads the queued command the shim flushes to a new client.
static void expectQueuedCommand(int client) {
    uint8_t flushed[4] = {0};
    CHECK(read(client, flushed, sizeof(flushed)) == (ssize_t)sizeof(flushed));
    CHECK(flushed[0] == 0x01 && flushed[1] == 0x03 && flushed[2] == 0x0c && flushed[3] == 0x00);
}

static void listening(void) {
    reset();
    void *handle = createTransport(2);
    snprintf(testSocketPath, sizeof(testSocketPath), "/tmp/vphone-bthci-test-%d.sock", (int)getpid());
    atexit(removeTestSocket);

    // A regular file left at the path is replaced by the socket.
    FILE *stale = fopen(testSocketPath, "w");
    CHECK(stale != NULL);
    if (stale)
        fclose(stale);
    vphoneSocketPath = testSocketPath;
    vphoneRequiredPeerUID = getuid();
    pthread_t thread;
    CHECK(pthread_create(&thread, NULL, vphoneListenLoop, NULL) == 0);
    pthread_detach(thread);
    CHECK(waitFor(isListening));
    char line[160];
    snprintf(line, sizeof(line), "listening on %s", testSocketPath);
    CHECK(logged(line));
    struct stat info;
    CHECK(stat(testSocketPath, &info) == 0);
    CHECK(S_ISSOCK(info.st_mode));
    CHECK((info.st_mode & 07777) == 0600);

    // Written while no client is connected: queued, then flushed to the first client.
    uint8_t command[3] = {0x03, 0x0c, 0x00};
    CHECK(vphoneWrite(handle, command, sizeof(command), NULL, 0, completionStub) == 1);
    CHECK(vphoneQueue.length == 4);
    int client = connectClient();
    expectQueuedCommand(client);
    CHECK(logged("client connected"));
    CHECK(waitFor(socketIsOpen));

    const uint8_t stream[] = {0x04, 0x0e, 0x04, 0x01, 0x03, 0x0c, 0x00};
    CHECK(write(client, stream, sizeof(stream)) == (ssize_t)sizeof(stream));
    CHECK(waitFor(packetReceived));
    CHECK(memcmp(received, stream + 1, 6) == 0);

    // The client closes; a packet written meanwhile is queued, and a second client gets it.
    close(client);
    CHECK(waitFor(socketIsClosed));
    CHECK(logged("client disconnected"));
    CHECK(vphoneWrite(handle, command, sizeof(command), NULL, 0, completionStub) == 1);
    CHECK(vphoneQueue.length == 4);
    receivedLength = 0;
    client = connectClient();
    expectQueuedCommand(client);
    CHECK(write(client, stream, sizeof(stream)) == (ssize_t)sizeof(stream));
    CHECK(waitFor(packetReceived));
    CHECK(memcmp(received, stream + 1, 6) == 0);
    close(client);
    CHECK(waitFor(socketIsClosed));
    CHECK(vphoneDestroy(&handle) == 1);
}

/// A peer whose uid is not the required one is closed at once, and the queue is left as it is.
/// Runs against the listener `listening` started.
static void rejectedPeer(void) {
    void *handle = createTransport(2);
    uint8_t command[3] = {0x03, 0x0c, 0x00};
    CHECK(vphoneWrite(handle, command, sizeof(command), NULL, 0, completionStub) == 1);
    CHECK(vphoneQueue.length == 4);
    vphoneRequiredPeerUID = getuid() + 1;
    int client = connectClient();
    struct timeval timeout = {.tv_sec = 5};
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    uint8_t byte;
    double start = now();
    CHECK(read(client, &byte, 1) == 0);
    CHECK(now() - start < 5);
    close(client);
    char line[64];
    snprintf(line, sizeof(line), "rejected peer uid %u", (unsigned)getuid());
    CHECK(logged(line));
    CHECK(socketIsClosed());
    pthread_mutex_lock(&vphoneLock);
    CHECK(vphoneQueue.length == 4 && vphoneQueue.bytes[0] == 0x01 && vphoneQueue.bytes[1] == 0x03);
    pthread_mutex_unlock(&vphoneLock);
    vphoneRequiredPeerUID = getuid();
    CHECK(vphoneDestroy(&handle) == 1);
    reset();
}

static void peerCheckOnPipe(void) {
    int fds[2];
    CHECK(pipe(fds) == 0);
    CHECK(vphonePeerAllowed(fds[0]) == 0);
    char line[64];
    snprintf(line, sizeof(line), "peer check failed: %s", strerror(ENOTSOCK));
    CHECK(logged(line));
    close(fds[0]);
    close(fds[1]);
}

static void bindFailure(void) {
    snprintf(missingDirectoryPath, sizeof(missingDirectoryPath),
             "/tmp/vphone-bthci-missing-%d/vphone-bthci.sock", (int)getpid());
    vphoneSocketPath = missingDirectoryPath;
    vphoneRequiredPeerUID = getuid();
    pthread_t thread;
    CHECK(pthread_create(&thread, NULL, vphoneListenLoop, NULL) == 0);
    pthread_detach(thread);
    CHECK(waitFor(bindFailureRetried));
}

static void aclAndLmp(void) {
    reset();
    int fds[2];
    makeSocketPair(fds);
    void *acl = createTransport(3);
    uint8_t data[6] = {0x01, 0x00, 0x02, 0x00, 0xaa, 0xbb};
    unsigned written = 0;
    CHECK(vphoneWrite(acl, data, sizeof(data), &written, 0, completionStub) == 1);
    CHECK(written == sizeof(data) && writeCalls == 1 && writeStatus == 0);
    uint8_t sent[7] = {0};
    CHECK(read(fds[1], sent, sizeof(sent)) == (ssize_t)sizeof(sent));
    CHECK(sent[0] == 0x02 && memcmp(sent + 1, data, sizeof(data)) == 0);

    // ACL host delivery goes to the type-3 read block with the header kept.
    const uint8_t stream[] = {0x02, 0x01, 0x00, 0x02, 0x00, 0xcc, 0xdd};
    CHECK(write(fds[1], stream, sizeof(stream)) == (ssize_t)sizeof(stream));
    CHECK(vphoneReadPacket(fds[0]) == 0);
    CHECK(receivedStatus == 0 && receivedLength == 6);
    CHECK(memcmp(received, stream + 1, 6) == 0);
    CHECK(stackDepthAtDelivery == 1 && stackDepth == 0);

    // A type-5 (LMP) write is dropped but still reported as done.
    void *lmp = createTransport(5);
    size_t queued = vphoneQueue.length;
    writeCalls = 0;
    writeStatus = -99;
    written = 0;
    CHECK(vphoneWrite(lmp, data, sizeof(data), &written, 0, completionStub) == 1);
    CHECK(written == sizeof(data) && writeCalls == 1 && writeStatus == 0);
    CHECK(vphoneQueue.length == queued);
    CHECK(vphoneDestroy(&lmp) == 1);
    CHECK(vphoneDestroy(&acl) == 1);
    close(fds[0]);
    close(fds[1]);
}

static void invalidAfterDestroy(void) {
    reset();
    void *handle = createTransport(2);
    void *stale = handle;
    CHECK(vphoneIsValid(handle) == 1);
    CHECK(vphoneDestroy(&handle) == 1);
    CHECK(vphoneIsValid(stale) == 0);
}

/// Outside bluetoothd the constructor stops before it locates anything: the stack helpers and the
/// callback slots are left unwritten and no listener is started. Runs before any other test.
static void notBluetoothd(void) {
    CHECK(logged("inert: not bluetoothd"));
    CHECK(vphoneStackLock == NULL && vphoneStackUnlock == NULL);
    CHECK(!logged("callbacks installed"));
    usleep(200000);  // a listener the constructor started would have bound by now
    CHECK(!logged("listening on ") && !logged("bind failed:"));
    struct stat info;
    CHECK(stat(vphoneSocketPath, &info) != 0);
}

static volatile int mutexPairSink;

static __attribute__((noinline)) void sampleMutexPair(pthread_mutex_t *m) {
    pthread_mutex_lock(m);
    pthread_mutex_unlock(m);
    mutexPairSink = 1;
}

static void stubTargetTests(void) {
    pthread_mutex_t m = PTHREAD_MUTEX_INITIALIZER;
    sampleMutexPair(&m);
    pthread_mutex_destroy(&m);

    const struct mach_header_64 *header =
        (const struct mach_header_64 *)_dyld_get_image_header(0);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    const uint32_t *insns =
        (const uint32_t *)ptrauth_strip((const void *)sampleMutexPair,
                                        ptrauth_key_function_pointer);
    uint64_t baseUnslid = (uint64_t)(uintptr_t)insns - (uint64_t)slide;
    uint64_t targets[2] = {0, 0};
    int found = 0;
    for (int i = 0; i < 24 && found < 2; i++) {
        uint32_t w = insns[i];
        if ((w & 0xfc000000u) != 0x94000000u)
            continue;
        uint32_t imm26 = w & 0x03ffffffu;
        int64_t signedImm = (int64_t)(imm26 ^ 0x02000000u) - 0x02000000;
        targets[found++] = baseUnslid + (uint64_t)i * 4 + (uint64_t)(signedImm * 4);
    }
    CHECK(found == 2);
    CHECK(vphoneCallTargetsSymbol(header, slide, targets[0], "pthread_mutex_lock") == 1);
    CHECK(vphoneCallTargetsSymbol(header, slide, targets[1], "pthread_mutex_unlock") == 1);
    CHECK(vphoneCallTargetsSymbol(header, slide, targets[0], "pthread_mutex_unlock") == 0);
    CHECK(vphoneCallTargetsSymbol(header, slide, targets[1], "pthread_mutex_lock") == 0);
    CHECK(vphoneCallTargetsSymbol(header, slide, 0, "pthread_mutex_lock") == 0);
    CHECK(vphoneCallTargetsSymbol(header, slide, baseUnslid, "pthread_mutex_lock") == 0);
}

static int origSendCalls;
static uint32_t origSendType;
static int origVirtualSendStub(uint32_t packetType, uint32_t hdrWord0, uint32_t payloadLen) {
    (void)hdrWord0;
    (void)payloadLen;
    origSendCalls++;
    origSendType = packetType;
    return 0x271;
}

static uint8_t fakeCopySrc[255];
static unsigned fakeCopyLen;
static void copyPayloadStub(uint8_t *dst) {
    memcpy(dst, fakeCopySrc, fakeCopyLen);
}

static void scoTableTests(void) {
    // Use the test executable's real __data and __cstring sections with its ASLR slide.
    static void *table[7] = {[1] = "VIRT", [6] = (void *)origVirtualSendStub};
    const struct mach_header_64 *header = (const struct mach_header_64 *)_dyld_get_image_header(0);
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);
    VPhoneBTHCISCOSites sites = {
        .virtTable = (uintptr_t)table - slide,
        .virtualSend = (uintptr_t)ptrauth_strip(origVirtualSendStub, ptrauth_key_function_pointer) - slide,
    };
    CHECK(vphoneSCOSendSlot(header, slide, &sites) == &table[6]);
    sites.virtTable++;
    CHECK(vphoneSCOSendSlot(header, slide, &sites) == NULL);
    sites.virtTable--;
    sites.virtualSend += 4;
    CHECK(vphoneSCOSendSlot(header, slide, &sites) == NULL);
    sites.virtualSend -= 4;
    table[1] = "VIRTUAL";
    CHECK(vphoneSCOSendSlot(header, slide, &sites) == NULL);
    char stackName[] = "VIRT";
    table[1] = stackName;
    CHECK(vphoneSCOSendSlot(header, slide, &sites) == NULL);
    table[1] = (void *)1;
    CHECK(vphoneSCOSendSlot(header, slide, &sites) == NULL);
    table[1] = "VIRT";
}

static uint32_t scoRxType;
static uint32_t scoRxStatus;
static unsigned scoRxLen;
static uint8_t scoRxBuf[260];
static int scoRxStackDepth;
static void handleReadStub(uint32_t type, uint32_t status, uint8_t *buffer, unsigned length) {
    scoRxType = type;
    scoRxStatus = status;
    scoRxLen = length;
    scoRxStackDepth = stackDepth;
    if (buffer && length <= sizeof(scoRxBuf))
        memcpy(scoRxBuf, buffer, length);
    free(buffer);
}

static void scoTxAndRx(void) {
    reset();
    int fds[2];
    makeSocketPair(fds);
    origSendCalls = 0;
    origSendType = 0;
    scoRxLen = 0;
    scoRxType = 0;
    scoRxStatus = 99;
    scoRxStackDepth = -1;
    vphoneOrigVirtualSend = origVirtualSendStub;
    vphoneCopyPayload = copyPayloadStub;
    vphoneHandleRead = handleReadStub;
    vphoneLoggedSCOTx = 0;
    vphoneLoggedSCORx = 0;

    // Non-SCO delegates to original send.
    CHECK(vphoneVirtualSend(1, 0x0c03, 0) == 0x271);
    CHECK(origSendCalls == 1 && origSendType == 1);

    // SCO TX writes H4 0x03 without queuing.
    fakeCopyLen = 4;
    fakeCopySrc[0] = 0xde;
    fakeCopySrc[1] = 0xad;
    fakeCopySrc[2] = 0xbe;
    fakeCopySrc[3] = 0xef;
    // The first half of a split write carries bluetoothd's private 0x4000 marker.
    CHECK(vphoneVirtualSend(3, 0x4100, 4) == 0x271);
    uint8_t tx[8] = {0};
    CHECK(read(fds[1], tx, sizeof(tx)) == (ssize_t)sizeof(tx));
    const uint8_t expectTx[] = {0x03, 0x00, 0x01, 0x04, 0xde, 0xad, 0xbe, 0xef};
    CHECK(memcmp(tx, expectTx, sizeof(expectTx)) == 0);
    CHECK(vphoneQueue.length == 0);
    CHECK(vphonePacketLength(expectTx, sizeof(expectTx)) == sizeof(expectTx));
    CHECK(vphonePacketLength(expectTx, 3) == 0);

    // Oversized or empty SCO TX returns 101.
    CHECK(vphoneVirtualSend(3, 0x0100, 0) == 101);
    CHECK(vphoneVirtualSend(3, 0x0100, 256) == 101);

    // SCO RX calls handle_read(3, 0, buf, len) under stack lock and does not double-free.
    const uint8_t rx[] = {0x03, 0x00, 0x01, 0x03, 0x12, 0x34, 0x56};
    CHECK(write(fds[1], rx, sizeof(rx)) == (ssize_t)sizeof(rx));
    CHECK(vphoneReadPacket(fds[0]) == 0);
    CHECK(scoRxType == 3 && scoRxStatus == 0 && scoRxLen == 6);
    CHECK(scoRxStackDepth == 1 && stackDepth == 0);
    CHECK(memcmp(scoRxBuf, rx + 1, 6) == 0);

    // A controller may report lost data with no payload. Preserve Packet_Status_Flag.
    const uint8_t lost[] = {0x03, 0xab, 0x2c, 0};
    CHECK(write(fds[1], lost, sizeof(lost)) == (ssize_t)sizeof(lost));
    CHECK(vphoneReadPacket(fds[0]) == 0);
    CHECK(scoRxStatus == 0 && scoRxLen == 3 && memcmp(scoRxBuf, lost + 1, 3) == 0);

    uint8_t maximum[4 + 255] = {0x03, 0xab, 0x0c, 255};
    fakeCopyLen = 255;
    for (unsigned i = 0; i < fakeCopyLen; i++)
        maximum[4 + i] = fakeCopySrc[i] = (uint8_t)i;
    uint8_t sent[sizeof(maximum)];
    CHECK(vphoneVirtualSend(3, 0xfcab, 255) == 0x271);
    CHECK(vphoneReadFully(fds[1], sent, sizeof(sent)) == 0);
    CHECK(memcmp(sent, maximum, sizeof(sent)) == 0);
    maximum[2] |= 0x10;
    CHECK(write(fds[1], maximum, sizeof(maximum)) == (ssize_t)sizeof(maximum));
    CHECK(vphoneReadPacket(fds[0]) == 0);
    CHECK(scoRxLen == sizeof(maximum) - 1 && memcmp(scoRxBuf, maximum + 1, scoRxLen) == 0);
    fakeCopyLen = 4;

    // No bypass of, append to, or damage to a pending boot packet.
    CHECK(vphoneLoggedSCODrop == 0);
    int drops = loggedCount("SCO TX dropped");
    CHECK(VPhoneBTHCIQueueAppend(&vphoneQueue, packetOne, sizeof(packetOne)));
    CHECK(vphoneVirtualSend(3, 0x0100, 4) == 101);
    CHECK(vphoneLoggedSCODrop == 1);
    CHECK(logged("SCO TX dropped: queue-pending"));
    CHECK(vphoneQueue.length == sizeof(packetOne));
    CHECK(memcmp(vphoneQueue.bytes, packetOne, sizeof(packetOne)) == 0);
    vphoneFlush(write);
    CHECK(vphoneReadFully(fds[1], sent, sizeof(packetOne)) == 0);
    CHECK(memcmp(sent, packetOne, sizeof(packetOne)) == 0);

    // When handle_read is NULL, SCO RX is dropped cleanly without closing the stream.
    vphoneHandleRead = NULL;
    scoRxLen = 0;
    CHECK(write(fds[1], rx, sizeof(rx)) == (ssize_t)sizeof(rx));
    CHECK(vphoneReadPacket(fds[0]) == 0);
    CHECK(scoRxLen == 0);

    // A truncated header cannot be delivered.
    vphoneHandleRead = handleReadStub;
    CHECK(write(fds[1], rx, 3) == 3);
    CHECK(shutdown(fds[1], SHUT_WR) == 0);
    CHECK(vphoneReadPacket(fds[0]) == -1 && scoRxLen == 0);

    // Disconnected SCO TX returns 101 and does not pollute the boot command queue.
    vphoneSocket = -1;
    CHECK(vphoneVirtualSend(3, 0x0100, 4) == 101);
    CHECK(loggedCount("SCO TX dropped") == drops + 1);
    CHECK(vphoneQueue.length == 0);

    close(fds[0]);
    close(fds[1]);
}

static void scoCongestion(void) {
    reset();
    CHECK(vphoneLoggedSCODrop == 0);
    int fds[2];
    makeSocketPair(fds);
    // Fill the outgoing socket, then restore the shim's normal blocking descriptor.
    int flags = fcntl(fds[0], F_GETFL);
    CHECK(fcntl(fds[0], F_SETFL, flags | O_NONBLOCK) == 0);
    uint8_t filler[1024] = {0};
    size_t queued = 0;
    ssize_t n;
    while ((n = write(fds[0], filler, sizeof(filler))) > 0)
        queued += (size_t)n;
    CHECK(n == -1 && errno == EAGAIN && queued > 0);
    CHECK(fcntl(fds[0], F_SETFL, flags) == 0);
    vphoneCopyPayload = copyPayloadStub;
    fakeCopyLen = 1;
    fakeCopySrc[0] = 0xaa;
    double start = now();
    CHECK(vphoneVirtualSend(3, 0x0100, 1) == 101);
    CHECK(now() - start < 0.5);
    CHECK(vphoneLoggedSCODrop == 1);
    CHECK(logged("SCO TX dropped: congested"));
    CHECK(vphoneQueue.length == 0);

    // Drain exactly the filler. A stray SCO prefix or a shutdown breaks the next frame.
    while (queued) {
        n = read(fds[1], filler, queued < sizeof(filler) ? queued : sizeof(filler));
        if (n <= 0)
            break;
        queued -= (size_t)n;
    }
    CHECK(queued == 0);
    CHECK(vphoneVirtualSend(3, 0x0100, 1) == 0x271);
    const uint8_t expected[] = {0x03, 0, 1, 1, 0xaa};
    CHECK(vphoneReadFully(fds[1], filler, sizeof(expected)) == 0);
    CHECK(memcmp(filler, expected, sizeof(expected)) == 0);

    // Max-size 255-byte SCO payload (259 B H4 frame) with only 258 B free must fail atomically,
    // restore SO_SNDTIMEO to {1, 0}, and succeed once the final byte is drained.
    vphoneLoggedSCODrop = 0;
    CHECK(fcntl(fds[0], F_SETFL, flags | O_NONBLOCK) == 0);
    queued = 0;
    memset(filler, 0x55, sizeof(filler));
    while ((n = write(fds[0], filler, 256)) > 0)
        queued += (size_t)n;
    while ((n = write(fds[0], filler, 1)) > 0)
        queued += (size_t)n;
    CHECK(n == -1 && errno == EAGAIN && queued >= 258);
    CHECK(fcntl(fds[0], F_SETFL, flags) == 0);
    uint8_t drained[259];
    CHECK(vphoneReadFully(fds[1], drained, 258) == 0);
    queued -= 258;
    fakeCopyLen = 255;
    for (size_t i = 0; i < 255; i++)
        fakeCopySrc[i] = (uint8_t)(i ^ 0x3c);
    start = now();
    CHECK(vphoneVirtualSend(3, 0x0100, 255) == 101);
    CHECK(now() - start < 0.5);
    CHECK(vphoneLoggedSCODrop == 1);
    struct timeval tv = {.tv_sec = 0, .tv_usec = 0};
    socklen_t tvLen = sizeof(tv);
    CHECK(getsockopt(fds[0], SOL_SOCKET, SO_SNDTIMEO, &tv, &tvLen) == 0 &&
          tv.tv_sec == 1 && tv.tv_usec == 0);
    CHECK(vphoneReadFully(fds[1], drained, 1) == 0);
    queued -= 1;
    CHECK(vphoneVirtualSend(3, 0x0100, 255) == 0x271);
    while (queued) {
        size_t chunk = queued < sizeof(filler) ? queued : sizeof(filler);
        CHECK(vphoneReadFully(fds[1], filler, chunk) == 0);
        for (size_t i = 0; i < chunk; i++)
            CHECK(filler[i] == 0x55);
        queued -= chunk;
    }
    uint8_t fullFrame[4 + 255];
    CHECK(vphoneReadFully(fds[1], fullFrame, sizeof(fullFrame)) == 0);
    CHECK(fullFrame[0] == 0x03 && fullFrame[1] == 0x00 && fullFrame[2] == 0x01 &&
          fullFrame[3] == 255 && memcmp(fullFrame + 4, fakeCopySrc, 255) == 0);

    // Closing the peer socket reports disconnected cleanly.
    vphoneLoggedSCODrop = 0;
    close(fds[1]);
    fakeCopyLen = 1;
    fakeCopySrc[0] = 0xbb;
    CHECK(vphoneVirtualSend(3, 0x0100, 1) == 101);
    CHECK(logged("SCO TX dropped: disconnected"));
    close(fds[0]);
}

// Exercise the listener started by listening(). A partial payload dies with its connection.
static void scoReconnect(void) {
    const uint8_t frame[] = {0x03, 0x23, 0x01, 2, 0xaa, 0xbb};
    vphoneHandleRead = handleReadStub;
    vphoneCopyPayload = copyPayloadStub;
    scoRxLen = 0;
    int client = connectClient();
    CHECK(waitFor(socketIsOpen));
    CHECK(write(client, frame, 5) == 5);
    close(client);
    CHECK(waitFor(socketIsClosed));
    CHECK(scoRxLen == 0);

    client = connectClient();
    CHECK(waitFor(socketIsOpen));
    fakeCopyLen = 2;
    memcpy(fakeCopySrc, frame + 4, 2);
    CHECK(vphoneVirtualSend(3, 0x0123, 2) == 0x271);
    uint8_t tx[sizeof(frame)];
    CHECK(vphoneReadFully(client, tx, sizeof(tx)) == 0);
    CHECK(memcmp(tx, frame, sizeof(frame)) == 0);
    CHECK(write(client, frame, sizeof(frame)) == (ssize_t)sizeof(frame));
    close(client);
    CHECK(waitFor(socketIsClosed));
    CHECK(scoRxLen == sizeof(frame) - 1 && memcmp(scoRxBuf, frame + 1, scoRxLen) == 0);
}

int main(void) {
    notBluetoothd();
    scoTableTests();
    vphoneStackLock = stubStackLock;
    vphoneStackUnlock = stubStackUnlock;
    unreadingPeer();
    closedPeer();
    hostPacket();
    fullQueue();
    failedFlush();
    listening();
    scoReconnect();
    rejectedPeer();
    peerCheckOnPipe();
    bindFailure();
    aclAndLmp();
    scoTxAndRx();
    scoCongestion();
    invalidAfterDestroy();
    stubTargetTests();
    if (failures) {
        fprintf(stderr, "%d checks failed\n", failures);
        return 1;
    }
    puts("BTHCIShimTests: all checks passed");
    return 0;
}
