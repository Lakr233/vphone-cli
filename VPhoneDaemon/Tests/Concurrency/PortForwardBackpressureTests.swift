import Foundation
import NIOCore
import NIOPosix
import NIOWebSocket

extension Channel {
    func closeAfterPeer() {
        if let mock = self as? LimiterWebSocketChannel {
            mock.recordCloseAfterPeer()
        }
    }
}

private final class InlineEventLoop: EventLoop, @unchecked Sendable {
    var inEventLoop: Bool { true }
    func execute(_ task: @escaping @Sendable () -> Void) { task() }
    func scheduleTask<T: Sendable>(in _: TimeAmount, _ task: @escaping @Sendable () throws -> T) -> Scheduled<T> { Scheduled() }
    func makeSucceededFuture<T: Sendable>(_ value: T) -> EventLoopFuture<T> { EventLoopFuture(result: .success(value)) }
    func makeFailedFuture<T: Sendable>(_ error: any Error) -> EventLoopFuture<T> { EventLoopFuture(result: .failure(error)) }
    func makePromise<T: Sendable>(of _: T.Type) -> EventLoopPromise<T> { EventLoopPromise<T>() }
}

/// Simulates a slow downstream VSOCK socket behind `GuestVsockWriteLimiter`.
/// Every flush pushes at most 32 KiB downstream, so the socket channel's own
/// `isWritable` stays `true` (matching NIO's 64 KiB write watermark).
private final class SlowDownstreamContext: ChannelHandlerContext {
    var inFlight: [(bytes: [UInt8], promise: EventLoopPromise<Void>)] = []
    var receivedBytes: [UInt8] = []
    var receivedCount = 0
    var receivedHash: UInt64 = 14_695_981_039_346_656_037
    var closed = false
    private var unflushed: [(bytes: [UInt8], promise: EventLoopPromise<Void>?)] = []

    override init(channel: Channel) {
        super.init(channel: channel)
    }

    override func write(_ data: NIOAny, promise: EventLoopPromise<Void>?) {
        let ioData: IOData = data.forceAs()
        guard case let .byteBuffer(buffer) = ioData else {
            preconditionFailure("unexpected fileRegion")
        }
        unflushed.append((bytes: buffer.readableSlice, promise: promise))
    }

    override func flush() {
        guard !unflushed.isEmpty else { return }
        let items = unflushed
        unflushed.removeAll()
        var combined: [UInt8] = []
        for item in items {
            combined.append(contentsOf: item.bytes)
        }
        precondition(combined.count <= GuestVsockWriteLimiter.maximumWriteBytes, "slice exceeded 32 KiB")
        let promise = eventLoop.makePromise(of: Void.self)
        for item in items {
            if let itemPromise = item.promise {
                promise.futureResult.cascade(to: itemPromise)
            }
        }
        inFlight.append((bytes: combined, promise: promise))
    }

    func drainOneSlice() -> Bool {
        guard !inFlight.isEmpty else { return false }
        let next = inFlight.removeFirst()
        receivedCount += next.bytes.count
        for byte in next.bytes {
            receivedHash ^= UInt64(byte)
            receivedHash &*= 1_099_511_628_211
        }
        next.promise.succeed(())
        return true
    }

    override func close(mode _: CloseMode, promise: EventLoopPromise<Void>?) {
        closed = true
        if let ws = channel as? LimiterWebSocketChannel {
            ws.markClosedByLimiter()
        }
        promise?.succeed(())
    }
}

private final class LimiterWebSocketChannel: Channel, @unchecked Sendable {
    let allocator = ByteBufferAllocator()
    let eventLoop: EventLoop = InlineEventLoop()
    let closeFuture = EventLoopFuture<Void>()
    let pipeline = ChannelPipeline()
    let limiter = GuestVsockWriteLimiter()
    lazy var downstream = SlowDownstreamContext(channel: self)

    /// Mirrors real NIO where `GuestVsockWriteLimiter` keeps downstream writes <= 32 KiB,
    /// below NIO's 64 KiB write-buffer high watermark, so `isWritable` stays `true`.
    var isWritable: Bool { true }
    private(set) var isActive = true
    private(set) var closedByLimiter = false
    private(set) var closeAfterPeerCalled = false
    private(set) var closeFramesSent: [UInt16] = []
    private(set) var autoRead = true
    private(set) var inFlightBytes = 0
    private(set) var maxInFlightBytes = 0

    init() {
        limiter.handlerAdded(context: downstream)
    }

    func markClosedByLimiter() {
        closedByLimiter = true
        isActive = false
    }

    func recordCloseAfterPeer() {
        closeAfterPeerCalled = true
    }

    func write<T: Sendable>(_: T, promise: EventLoopPromise<Void>?) {
        promise?.succeed(())
    }

    func writeAndFlush<T: Sendable>(_ data: T, promise: EventLoopPromise<Void>?) {
        writeAndFlush(data).whenComplete { result in
            switch result {
            case .success: promise?.succeed(())
            case let .failure(error): promise?.fail(error)
            }
        }
    }

    @discardableResult
    func writeAndFlush<T: Sendable>(_ data: T) -> EventLoopFuture<Void> {
        guard isActive else { return eventLoop.makeFailedFuture(ChannelError.ioOnClosedChannel) }
        guard let frame = data as? WebSocketFrame else {
            return eventLoop.makeSucceededFuture(())
        }
        if frame.opcode == .connectionClose {
            var payload = frame.unmaskedData
            if let raw = payload.readBytes(length: 2) {
                closeFramesSent.append(UInt16(raw[0]) << 8 | UInt16(raw[1]))
            }
            return eventLoop.makeSucceededFuture(())
        }
        let payload = frame.unmaskedData.readableSlice
        let promise = eventLoop.makePromise(of: Void.self)
        inFlightBytes += payload.count
        if inFlightBytes > maxInFlightBytes {
            maxInFlightBytes = inFlightBytes
        }
        promise.futureResult.whenComplete { [weak self] _ in
            guard let self else { return }
            self.inFlightBytes = max(0, self.inFlightBytes - payload.count)
        }
        limiter.write(context: downstream, data: NIOAny(IOData.byteBuffer(ByteBuffer(bytes: payload))), promise: promise)
        limiter.flush(context: downstream)
        return promise.futureResult
    }

    func setOption<Option: ChannelOption>(_ option: Option, value: Option.Value) -> EventLoopFuture<Void> {
        if option is ChannelOptions.AutoReadOption, let flag = value as? Bool {
            autoRead = flag
        }
        return eventLoop.makeSucceededFuture(())
    }

    func close(promise: EventLoopPromise<Void>?) {
        isActive = false
        promise?.succeed(())
    }
}

private final class BackendLoopbackChannel: Channel, @unchecked Sendable {
    let allocator = ByteBufferAllocator()
    let eventLoop: EventLoop
    let closeFuture = EventLoopFuture<Void>()
    let pipeline = ChannelPipeline()
    var isWritable: Bool = true
    private(set) var isActive = true
    private(set) var autoRead = true
    private(set) var pauseCount = 0
    private(set) var resumeCount = 0

    init(eventLoop: EventLoop) {
        self.eventLoop = eventLoop
    }

    func write<T: Sendable>(_: T, promise: EventLoopPromise<Void>?) { promise?.succeed(()) }
    func writeAndFlush<T: Sendable>(_: T, promise: EventLoopPromise<Void>?) { promise?.succeed(()) }
    @discardableResult
    func writeAndFlush<T: Sendable>(_: T) -> EventLoopFuture<Void> { eventLoop.makeSucceededFuture(()) }

    func setOption<Option: ChannelOption>(_ option: Option, value: Option.Value) -> EventLoopFuture<Void> {
        if option is ChannelOptions.AutoReadOption, let flag = value as? Bool {
            if autoRead && !flag { pauseCount += 1 }
            if !autoRead && flag { resumeCount += 1 }
            autoRead = flag
        }
        return eventLoop.makeSucceededFuture(())
    }

    func close(promise: EventLoopPromise<Void>?) {
        isActive = false
        promise?.succeed(())
    }
}

@main
enum PortForwardBackpressureTests {
    static func main() {
        slowReaderCompletes64MiBPortForwardWithBoundedQueue()
        print("port forward backpressure tests passed")
    }

    private static func slowReaderCompletes64MiBPortForwardWithBoundedQueue() {
        let webSocket = LimiterWebSocketChannel()
        let backend = BackendLoopbackChannel(eventLoop: webSocket.eventLoop)
        ClientBootstrap.nextBackendChannel = backend

        let forwarder = GuestPortForwardHandler(target: .loopbackPort(8080))
        let wsContext = ChannelHandlerContext(channel: webSocket)
        forwarder.handlerAdded(context: wsContext)

        guard let backendHandler = backend.pipeline.handlers.first as? any AnyInboundHandler else {
            preconditionFailure("expected GuestPortBackendHandler to be added to backend pipeline")
        }
        let backendContext = ChannelHandlerContext(channel: backend)

        let totalBytes = 64 * 1024 * 1024
        let chunkSize = 64 * 1024
        let totalChunks = totalBytes / chunkSize
        var sentChunks = 0
        var expectedHash: UInt64 = 14_695_981_039_346_656_037

        // Simulate a fast guest sender and a slow host reader:
        // While backend.autoRead is true, the guest TCP socket delivers up to 4
        // 64 KiB reads per loop (matching NIO's maxMessagesPerRead), while the
        // slow peer drains only one 32 KiB VSOCK slice per tick.
        var iterations = 0
        while (sentChunks < totalChunks || !webSocket.downstream.inFlight.isEmpty), webSocket.isActive, backend.isActive {
            iterations += 1
            precondition(iterations < 20_000, "port forward transfer stalled without progress")

            var burst = 0
            while backend.autoRead, sentChunks < totalChunks, burst < 4, webSocket.isActive, backend.isActive {
                let seed = UInt8(sentChunks & 0xFF)
                var chunk = [UInt8](repeating: seed, count: chunkSize)
                chunk[0] = UInt8((sentChunks >> 8) & 0xFF)
                chunk[chunkSize - 1] = UInt8((sentChunks ^ 0xA5) & 0xFF)
                for byte in chunk {
                    expectedHash ^= UInt64(byte)
                    expectedHash &*= 1_099_511_628_211
                }
                backendHandler.deliverRead(context: backendContext, data: NIOAny(ByteBuffer(bytes: chunk)))
                sentChunks += 1
                burst += 1
            }

            _ = webSocket.downstream.drainOneSlice()
        }

        // Complete the backend stream cleanly after all 64 MiB have been sent.
        if backend.isActive {
            backendHandler.deliverInactive(context: backendContext)
        }

        precondition(!webSocket.closedByLimiter, "port forward was killed by write limiter cap after \(webSocket.downstream.receivedCount) bytes (maxInFlight=\(webSocket.maxInFlightBytes))")
        precondition(sentChunks == totalChunks, "only sent \(sentChunks)/\(totalChunks) chunks")
        precondition(webSocket.downstream.receivedCount == totalBytes, "received \(webSocket.downstream.receivedCount)/\(totalBytes) bytes")
        precondition(webSocket.downstream.receivedHash == expectedHash, "64 MiB payload checksum mismatch")
        precondition(webSocket.maxInFlightBytes <= 2 * 1024 * 1024, "in-flight bytes grew unbounded to \(webSocket.maxInFlightBytes)")
        precondition(backend.pauseCount > 0 && backend.resumeCount > 0, "expected backend autoRead backpressure pauses/resumes (pause=\(backend.pauseCount), resume=\(backend.resumeCount))")
        precondition(webSocket.closeFramesSent == [1000] && webSocket.closeAfterPeerCalled, "expected clean WebSocket 1000 close after 64 MiB transfer")
    }
}
