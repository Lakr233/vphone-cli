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
// visionOS runs this agent through iPad compatibility: none of the iPhone
// display, input, sensor or lock-screen startup applies there.
let iPhoneStartup = !GuestRuntimePlatform.isVisionOS
if iPhoneStartup {
    // First, so the Lock Screen timeout is in place before SpringBoard reads it.
    GuestLockScreenIdle.startOnStartup()
    // Before the server, so `/v1/health` reports a drop from its first answer.
    GuestMobileGestaltCache.dropIfStaleOnStartup()
    GuestMobileGestaltCache.presentAlwaysOnDisplayOnStartup()
    // Settings' row icons rendered before the iOS 18 GPU transport are blank.
    GuestIconServicesCache.dropIfOlderThanGPUOnStartup()
    // An iOS 18 screen stays black until backboardd runs without surface compression.
    GuestCoreAnimationCompression.applyOnStartup()
    // Before audiomxd is asked for sound again; see the type for what it cannot cover.
    GuestVirtualAudioProduct.storeOnStartup()
    // After SpringBoard has had time to come up, so the inner panel's layout
    // matches the posture it was booted with.
    GuestFoldPose.startOnStartup()
    GuestDeviceHubControl.startOnStartup()
    vp_vcam_start()
    GuestHomePodDisplay.startOnStartup()
    // Multi-finger injection is resolved here so the first pinch is not the call
    // that pays for `dlopen`; a base without the symbols logs and stays a no-op.
    _ = vp_hid_load()
    vp_ios16_touchscreen_start()
    vp_ios16_keybagless_ui_start()
    // The VM's touchscreen has no wake gesture; a tap on a dark screen lights it.
    GuestScreenUnlock.startTapToWake()
}
GuestIrisinInstaller.refreshBootstrapOnStartup()
GuestProcessSpool.shared.sweepAll()
if iPhoneStartup {
    GuestAPI.restoreUSBSerialOnStartup()
    GuestStaticNames.shared.restoreOnStartup()
    // locationd can deadlock as it starts; this restarts it.
    GuestLocationdWatchdog.shared.startOnStartup()
    GuestDeveloperModeSnapshot.shared.startOnStartup()
    // Trusted darwinOS guests only: the cryptexes installed with `persist`.
    GuestAPI.reinstallPersistedCryptexesOnStartup()
}

let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
let filePool = NIOThreadPool(numberOfThreads: 2)
filePool.start()
let fileIO = NonBlockingFileIO(threadPool: filePool)
let hub = APIEventHub()
let eventPublisher = GuestEventPublisher(hub: hub)
let vsockSendBufferLimit: SocketOptionValue = 64 * 1024

do {
    let server = try ServerBootstrap(group: group)
        .serverChannelOption(ChannelOptions.backlog, value: 128)
        // Bound Darwin's mbuf chains to the 64 KiB payload limit used by
        // virtio-vsock backends, even when sosend coalesces a small remainder.
        // The value is not read back: the cloudOS 26.4 kernel sets a VSOCK
        // send buffer to the peer's credit again with every packet it
        // receives (vsock_update_send_buffer_space), 262144 bytes under
        // Virtualization, so a check that raced the first request refused a
        // connection the host had already written to.
        .childChannelOption(ChannelOptions.socketOption(.so_sndbuf), value: vsockSendBufferLimit)
        .childChannelInitializer { channel in
            let http = GuestHyperTextHandler(hub: hub, fileIO: fileIO)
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
                    // Add the post-upgrade handlers synchronously on the channel's
                    // event loop (removeHandler's future completes there). Building
                    // them through syncOperations keeps them off any concurrency
                    // boundary, so NIOWebSocketFrameAggregator's unavailable Sendable
                    // conformance is never required. The pipeline is unchanged.
                    channel.pipeline.removeHandler(http).flatMapThrowing {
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
            return channel.pipeline.addHandler(GuestVsockWriteLimiter(), position: .first).flatMap {
                channel.pipeline.configureHTTPServerPipeline(
                    withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in }),
                )
            }.flatMap { channel.pipeline.addHandler(http) }
        }
        .bind(to: VsockAddress(cid: .any, port: 1339))
        .wait()
    try server.pipeline.addHandler(GuestAcceptErrorLogger()).wait()
    vp_native_confirm_cached_binary()
    NSLog("vphoned: HTTP/WebSocket API listening on vsock 1339")
    server.closeFuture.whenComplete { _ in
        DispatchQueue.main.async {
            try? group.syncShutdownGracefully()
            try? filePool.syncShutdownGracefully()
            _ = eventPublisher
            exit(0)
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
RunLoop.main.add(Timer(fire: .distantFuture, interval: 0, repeats: false) { _ in }, forMode: .default)
RunLoop.main.run()

// MARK: - Refused connections

/// Logs a connection that was closed while it was being set up, or an accept
/// that failed. SwiftNIO reports both only as an error on the listening
/// channel, after its accept handler, and closes the connection without a
/// word; the host just sees it end before any reply.
final class GuestAcceptErrorLogger: ChannelInboundHandler, Sendable {
    typealias InboundIn = Channel

    func errorCaught(context _: ChannelHandlerContext, error: Error) {
        NSLog("vphoned: connection refused during setup: %@", String(describing: error))
    }
}
