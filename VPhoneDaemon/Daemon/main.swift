import Darwin
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket
import VphonedNative

let mode = vp_native_process_mode()
if mode == 2 {
    // A scripting session, spawned by the worker for one script or one
    // interactive session. None of the startup below belongs here; see
    // GuestScriptSession.
    exit(GuestScriptSession.run())
}
if mode != 1 {
    guard mode == 0 else { exit(64) }
    vp_native_bootstrap_cached_binary()
    exit(vp_native_run_proxy())
}

guard vp_native_watch_proxy() == 0 else { exit(1) }
// visionOS runs this agent through iPad compatibility: of the iPhone display,
// input, sensor and lock-screen startup, only the touchscreen applies there.
let iPhoneStartup = !GuestRuntimePlatform.isVisionOS
if iPhoneStartup {
    // Fast local stat/unlink before binding so `/v1/health` reports a drop from
    // its very first answer.
    GuestMobileGestaltCache.dropIfStaleOnStartup()
}
GuestProcessSpool.shared.sweepAll()

let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
// Keep the dedicated control-plane I/O threads at the same priority as
// the accept queue. A busy foreground JS loop can occupy the only vCPU.
for loop in group.makeIterator() {
    loop.execute {
        _ = pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0)
    }
}
let filePool = NIOThreadPool(numberOfThreads: 2)
filePool.start()
let fileIO = NonBlockingFileIO(threadPool: filePool)
let hub = APIEventHub()
let eventPublisher = GuestEventPublisher(hub: hub)
let vsockSendBufferLimit: SocketOptionValue = 64 * 1024
var acceptSource: DispatchSourceRead?

do {
    let listener = vp_vsock_listen(1339, 128)
    guard listener >= 0 else { throw IOError(errnoCode: errno, reason: "listen on vsock 1339") }
    let listenerFlags = fcntl(listener, F_GETFL, 0)
    guard listenerFlags >= 0, fcntl(listener, F_SETFL, listenerFlags | O_NONBLOCK) == 0 else {
        let code = errno
        Darwin.close(listener)
        throw IOError(errnoCode: code, reason: "set non-blocking on vsock 1339")
    }

    let source = GuestVsockListener.start(
        listener: listener,
        group: group,
        filePool: filePool,
        fileIO: fileIO,
        hub: hub,
        eventPublisher: eventPublisher,
        sendBufferLimit: vsockSendBufferLimit,
    )
    acceptSource = source
    vp_native_confirm_cached_binary()
    NSLog("vphoned: HTTP/WebSocket API listening on vsock 1339")
    // The proxy started this thread ahead of iOS's other services, so that the
    // API answers early. What follows must not hold up the lock screen.
    pthread_set_qos_class_self_np(QOS_CLASS_DEFAULT, 0)

    // Run boot-time XPC, HID and bootstrap maintenance asynchronously off the
    // server bind path so the host control probe connects immediately.
    let startupQueue = DispatchQueue(label: "vphoned.startup", qos: .userInitiated)
    startupQueue.async {
        if iPhoneStartup {
            GuestLockScreenIdle.startOnStartup()
            GuestAPI.enableOutdatedServicesOnStartup()
            GuestMobileGestaltCache.presentAlwaysOnDisplayOnStartup()
            GuestIconServicesCache.dropIfOlderThanGPUOnStartup()
            GuestCoreAnimationCompression.applyOnStartup()
            GuestWebGPU.allowOnStartup()
            GuestVirtualAudioProduct.storeOnStartup()
            GuestFoldPose.startOnStartup()
            GuestDeviceHubControl.startOnStartup()
            vp_vcam_start()
            GuestHomePodDisplay.startOnStartup()
            _ = vp_hid_load()
        }
        // Before the iOS 16 lab's own registration: the first one wins.
        if GuestRuntimePlatform.registersTouchscreen {
            vp_touchscreen_start()
        }
        if iPhoneStartup {
            vp_keyboard_start()
            vp_ios16_touchscreen_start()
            vp_ios16_keybagless_ui_start()
            GuestScreenUnlock.startTapToWake()
        }
        GuestIrisinInstaller.refreshBootstrapOnStartup()
        if iPhoneStartup {
            GuestAPI.restoreUSBSerialOnStartup()
            GuestStaticNames.restoreOnStartup()
            GuestLocationdWatchdog.shared.startOnStartup()
            GuestDeveloperModeSnapshot.shared.startOnStartup()
            GuestAPI.reinstallPersistedCryptexesOnStartup()
        }
    }

} catch {
    NSLog("vphoned: HTTP/WebSocket API failed: %@", String(describing: error))
    exit(1)
}

// The main thread runs the main run loop instead of waiting on the server.
// UIPasteboard learns there that another process changed the clipboard; with
// the main thread blocked, vphoned kept the clipboard as it first read it and
// asked pasted for items of a generation it had already dropped, so a copy
// made in a guest app never reached the host.
// The timer only keeps the run loop from returning while nothing else is
// scheduled on it.
RunLoop.main.add(Timer(fire: .distantFuture, interval: 0, repeats: false) { _ in _ = acceptSource }, forMode: .default)
RunLoop.main.run()

// MARK: - VSOCK Listener

/// Runs the VSOCK accept loop outside top-level `main.swift` so its
/// DispatchSource callbacks do not inherit `@MainActor` executor assertions.
private enum GuestVsockListener {
    private static let acceptQueue = DispatchQueue(label: "vphoned.vsock.accept", qos: .userInitiated)

    static func start(
        listener: Int32,
        group: MultiThreadedEventLoopGroup,
        filePool: NIOThreadPool,
        fileIO: NonBlockingFileIO,
        hub: APIEventHub,
        eventPublisher: GuestEventPublisher,
        sendBufferLimit: SocketOptionValue,
    ) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: acceptQueue)
        source.setEventHandler {
            while true {
                let clientFD = accept(listener, nil, nil)
                if clientFD < 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    if errno == EINTR { continue }
                    let code = errno
                    NSLog("vphoned: accept on vsock 1339 failed: %s", strerror(code))
                    if code != ECONNABORTED, code != EMFILE, code != ENFILE, code != ENOBUFS, code != ENOMEM {
                        source.cancel()
                    }
                    break
                }
                let flags = fcntl(clientFD, F_GETFL, 0)
                guard fcntl(clientFD, F_SETNOSIGPIPE, 1) == 0,
                      flags >= 0,
                      fcntl(clientFD, F_SETFL, flags | O_NONBLOCK) == 0
                else {
                    NSLog("vphoned: connection refused during setup: %s", strerror(errno))
                    Darwin.close(clientFD)
                    continue
                }
                attach(
                    clientFD: clientFD,
                    group: group,
                    fileIO: fileIO,
                    hub: hub,
                    sendBufferLimit: sendBufferLimit,
                )
            }
        }
        source.setCancelHandler {
            Darwin.close(listener)
            DispatchQueue.main.async {
                try? group.syncShutdownGracefully()
                try? filePool.syncShutdownGracefully()
                _ = eventPublisher
                exit(0)
            }
        }
        source.resume()
        return source
    }

    private static func attach(
        clientFD: Int32,
        group: MultiThreadedEventLoopGroup,
        fileIO: NonBlockingFileIO,
        hub: APIEventHub,
        sendBufferLimit: SocketOptionValue,
    ) {
        let http = GuestHyperTextHandler(
            hub: hub,
            fileIO: fileIO,
            isPeerWriteClosed: { GuestHyperTextHandler.socketWriteEOF(clientFD) },
        )
        let upgrader = NIOWebSocketServerUpgrader(
            maxFrameSize: 1 << 20,
            shouldUpgrade: { channel, request in
                // Browsers apply no CORS to WebSockets; refuse any handshake
                // that carries Origin or a non-loopback Host. The refused
                // request then reaches GuestHyperTextHandler, which replies 403.
                let allowed = GuestHyperTextHandler.isLocalClient(request.headers) &&
                    (request.uri == "/v1/events" || GuestPortForwardHandler.target(from: request.uri) != nil ||
                        GuestShellSessionHandler.request(from: request.uri) != nil)
                guard allowed else { return channel.eventLoop.makeSucceededFuture(nil) }
                // A client that gave the host proxy its token as a WebSocket
                // subprotocol expects the server to select that protocol.
                var headers = HTTPHeaders()
                if let offered = request.headers[canonicalForm: "Sec-WebSocket-Protocol"]
                    .first(where: { $0.hasPrefix("vphone-token.") })
                {
                    headers.add(name: "Sec-WebSocket-Protocol", value: String(offered))
                }
                return channel.eventLoop.makeSucceededFuture(headers)
            },
            upgradePipelineHandler: { channel, request in
                // WebSocket streams treat any transport EOF as full closure.
                _ = channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: false)
                // Add the post-upgrade handlers synchronously on the channel's
                // event loop (removeHandler's future completes there). Building
                // them through syncOperations keeps them off any concurrency
                // boundary, so NIOWebSocketFrameAggregator's unavailable Sendable
                // conformance is never required. The pipeline is unchanged.
                return channel.pipeline.removeHandler(http).flatMapThrowing {
                    let sync = channel.pipeline.syncOperations
                    if let target = GuestPortForwardHandler.target(from: request.uri) {
                        try sync.addHandlers([
                            NIOWebSocketFrameAggregator(
                                minNonFinalFragmentSize: 1,
                                maxAccumulatedFrameCount: 32,
                                maxAccumulatedFrameSize: 1 << 20,
                            ),
                            GuestPortForwardHandler(target: target),
                        ])
                    } else if let session = GuestShellSessionHandler.request(from: request.uri) {
                        try sync.addHandlers([
                            NIOWebSocketFrameAggregator(
                                minNonFinalFragmentSize: 1,
                                maxAccumulatedFrameCount: 32,
                                maxAccumulatedFrameSize: 1 << 20,
                            ),
                            GuestShellSessionHandler(request: session),
                        ])
                    } else {
                        try sync.addHandlers([
                            NIOWebSocketFrameAggregator(
                                minNonFinalFragmentSize: 1,
                                maxAccumulatedFrameCount: 32,
                                maxAccumulatedFrameSize: 1 << 20,
                            ),
                            GuestWebSocketHandler(hub: hub),
                        ])
                    }
                }
            },
        )
        // Bound Darwin's mbuf chains to the 64 KiB payload limit used by
        // virtio-vsock backends, even when sosend coalesces a small remainder.
        // The value is not read back: the cloudOS 26.4 kernel sets a VSOCK
        // send buffer to the peer's credit again with every packet it
        // receives (vsock_update_send_buffer_space), 262144 bytes under
        // Virtualization, so a check that raced the first request refused a
        // connection the host had already written to.
        ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socketOption(.so_sndbuf), value: sendBufferLimit)
            .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .channelInitializer { channel in
                channel.pipeline.addHandler(GuestVsockWriteLimiter(), position: .first).flatMap {
                    // Disable HTTPServerPipelineHandler read-pausing so EVFILT_READ stays
                    // registered while a request executes; GuestHyperTextHandler enforces
                    // strict HTTP/1.1 per-connection response ordering and uses
                    // allowRemoteHalfClosure + EVFILT_WRITE EOF to distinguish SHUT_WR
                    // half-closes from full peer disconnects.
                    channel.pipeline.configureHTTPServerPipeline(
                        withPipeliningAssistance: false,
                        withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in }),
                    )
                }.flatMap { channel.pipeline.addHandler(http) }
            }
            .withConnectedSocket(clientFD)
            .whenFailure { error in
                NSLog("vphoned: connection refused during setup: %@", String(describing: error))
            }
    }
}
