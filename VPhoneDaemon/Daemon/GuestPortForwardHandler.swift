import NIOCore
import NIOPosix
import NIOWebSocket

/// A WebSocket binary frame is one chunk of the guest byte stream.
/// It connects to a guest loopback port or to the fixed Bluetooth HCI socket, never to a
/// caller-chosen host or path.
final class GuestPortForwardHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    enum Target: Equatable { case loopbackPort(Int), bluetoothHCI }

    static let bluetoothHCIPath = "/v1/bluetooth-hci"
    /// The socket the guest Bluetooth HCI shim listens on.
    static let bluetoothHCISocketPath = "/private/var/mobile/vphone-bthci.sock"

    let target: Target
    private var backend: Channel?
    private var pending: [ByteBuffer] = []
    private var pendingBytes = 0
    private let maximumPendingBytes = 1 << 20
    private var lastBackendWrite: EventLoopFuture<Void>?
    private var closing = false

    init(target: Target) {
        self.target = target
    }

    /// `.loopbackPort` for `/v1/ports/<port>`, `.bluetoothHCI` for exactly `/v1/bluetooth-hci`, else nil.
    static func target(from uri: String) -> Target? {
        if let port = port(from: uri) { return .loopbackPort(port) }
        return uri == bluetoothHCIPath ? .bluetoothHCI : nil
    }

    static func port(from uri: String) -> Int? {
        let prefix = "/v1/ports/"
        guard uri.hasPrefix(prefix) else { return nil }
        let digits = uri.dropFirst(prefix.count)
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48 ... 57).contains($0) }),
              let port = Int(digits), (1 ... 65535).contains(port)
        else { return nil }
        return port
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let webSocket = context.channel
        _ = webSocket.setOption(ChannelOptions.autoRead, value: false)
        let bootstrap = ClientBootstrap(group: context.eventLoop)
            .connectTimeout(.seconds(5))
            .channelInitializer { [weak self] backend in
                backend.pipeline.addHandler(
                    GuestPortBackendHandler(webSocket: webSocket) { [weak self] in
                        self?.closing == false
                    },
                )
            }
        let connection: EventLoopFuture<Channel> = switch target {
        case let .loopbackPort(port):
            bootstrap.connect(host: "127.0.0.1", port: port)
        case .bluetoothHCI:
            bootstrap.connect(unixDomainSocketPath: Self.bluetoothHCISocketPath)
        }
        connection
            .whenComplete { result in
                guard webSocket.isActive, !self.closing else {
                    if case let .success(backend) = result {
                        backend.close(promise: nil)
                    }
                    return
                }
                switch result {
                case let .success(backend):
                    self.backend = backend
                    for chunk in self.pending.dropLast() {
                        backend.write(chunk, promise: nil)
                    }
                    if let chunk = self.pending.last {
                        self.lastBackendWrite = backend.writeAndFlush(chunk)
                        self.lastBackendWrite?.whenFailure { _ in self.closeWithError(on: webSocket) }
                    }
                    self.pending.removeAll()
                    self.pendingBytes = 0
                    _ = webSocket.setOption(ChannelOptions.autoRead, value: backend.isWritable)
                case .failure:
                    self.closeWithError(on: webSocket)
                }
            }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard !closing else { return }
        switch frame.opcode {
        case .binary:
            let chunk = frame.unmaskedData
            if let backend {
                lastBackendWrite = backend.writeAndFlush(chunk)
                let webSocket = context.channel
                lastBackendWrite?.whenFailure { _ in self.closeWithError(on: webSocket) }
            } else {
                pendingBytes += chunk.readableBytes
                guard pendingBytes <= maximumPendingBytes else {
                    closeWithError(on: context.channel)
                    return
                }
                pending.append(chunk)
            }
        case .ping:
            context.writeAndFlush(
                wrapOutboundOut(
                    WebSocketFrame(
                        fin: true, opcode: .pong,
                        data: frame.unmaskedData,
                    ),
                ), promise: nil,
            )
        case .connectionClose:
            closing = true
            let webSocket = context.channel
            context.writeAndFlush(
                wrapOutboundOut(
                    WebSocketFrame(
                        fin: true, opcode: .connectionClose,
                        data: frame.unmaskedData,
                    ),
                ),
            ).whenComplete { _ in
                webSocket.closeAfterPeer()
            }
        default:
            closeWithError(on: context.channel)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        closing = true
        if let backend {
            if let lastBackendWrite {
                // A WebSocket close can arrive in the same read as the final data
                // frame. Let NIO flush those bytes before closing the TCP socket.
                let timeout = context.eventLoop.scheduleTask(in: .seconds(5)) {
                    backend.close(promise: nil)
                }
                lastBackendWrite.whenComplete { _ in
                    timeout.cancel()
                    backend.close(promise: nil)
                }
            } else {
                backend.close(promise: nil)
            }
        }
        backend = nil
        lastBackendWrite = nil
        pending.removeAll()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }

    private func closeWithError(on channel: Channel) {
        guard !closing, channel.isActive else { return }
        closing = true
        var data = channel.allocator.buffer(capacity: 2)
        data.writeInteger(UInt16(1011), endianness: .big)
        channel.writeAndFlush(
            WebSocketFrame(
                fin: true, opcode: .connectionClose,
                data: data,
            ),
        ).whenComplete { _ in
            channel.closeAfterPeer()
        }
    }
}

private final class GuestPortBackendHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    /// Pause reading from the guest loopback/Unix backend once in-flight
    /// WebSocket writes reach 1 MiB, and resume once they drain to 512 KiB.
    /// `GuestVsockWriteLimiter` keeps the underlying VSOCK channel below NIO's
    /// 64 KiB write watermark, so `webSocket.isWritable` stays true and cannot
    /// throttle this direction on its own.
    static let highWaterMark = 1 << 20
    static let lowWaterMark = highWaterMark / 2

    let webSocket: Channel
    let shouldForward: @Sendable () -> Bool
    private var lastWrite: EventLoopFuture<Void>?
    private var inFlightBytes = 0
    private var readPaused = false

    init(webSocket: Channel, shouldForward: @escaping @Sendable () -> Bool) {
        self.webSocket = webSocket
        self.shouldForward = shouldForward
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard webSocket.isActive, shouldForward() else { return }
        let chunk = unwrapInboundIn(data)
        let chunkBytes = chunk.readableBytes
        let frame = WebSocketFrame(fin: true, opcode: .binary, data: chunk)
        inFlightBytes += chunkBytes
        if !readPaused, inFlightBytes >= Self.highWaterMark {
            readPaused = true
            _ = context.channel.setOption(ChannelOptions.autoRead, value: false)
        }
        let backend = context.channel
        let write = webSocket.writeAndFlush(frame)
        lastWrite = write
        write.whenComplete { [weak self] result in
            guard let self else { return }
            self.inFlightBytes = max(0, self.inFlightBytes - chunkBytes)
            if case .failure = result {
                backend.close(promise: nil)
                return
            }
            if self.readPaused, self.inFlightBytes <= Self.lowWaterMark, backend.isActive {
                self.readPaused = false
                _ = backend.setOption(ChannelOptions.autoRead, value: true)
            }
        }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        _ = webSocket.setOption(ChannelOptions.autoRead, value: context.channel.isWritable)
        context.fireChannelWritabilityChanged()
    }

    func channelInactive(context: ChannelHandlerContext) {
        if let lastWrite {
            lastWrite.whenComplete { _ in self.closeWebSocket() }
        } else {
            closeWebSocket()
        }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }

    private func closeWebSocket() {
        guard webSocket.isActive, shouldForward() else { return }
        var data = webSocket.allocator.buffer(capacity: 2)
        data.writeInteger(UInt16(1000), endianness: .big)
        webSocket.writeAndFlush(
            WebSocketFrame(
                fin: true, opcode: .connectionClose,
                data: data,
            ),
        ).whenComplete { _ in
            // The last bytes of the guest stream may still be queued for
            // host credit; closing now would reset them away.
            self.webSocket.closeAfterPeer()
        }
    }
}
