import Darwin
import Foundation
import NIOCore

private final class Counter: @unchecked Sendable {
    var value = 0
}

private final class TestEventLoop: EventLoop, @unchecked Sendable {
    func makeSucceededFuture<T: Sendable>(_ value: T) -> EventLoopFuture<T> {
        EventLoopFuture(result: .success(value))
    }

    func makeFailedFuture<T: Sendable>(_ error: any Error) -> EventLoopFuture<T> {
        EventLoopFuture(result: .failure(error))
    }

    func makePromise<T: Sendable>(of _: T.Type) -> EventLoopPromise<T> {
        EventLoopPromise<T>()
    }
}

private final class DummyChannel: Channel, @unchecked Sendable {
    let allocator = ByteBufferAllocator()
    let eventLoop: EventLoop = TestEventLoop()
    let isActive = true

    func write<T: Sendable>(_: T, promise: EventLoopPromise<Void>?) { promise?.succeed(()) }
    @discardableResult
    func writeAndFlush<T: Sendable>(_: T) -> EventLoopFuture<Void> { eventLoop.makeSucceededFuture(()) }
    func setOption<Option: ChannelOption>(_: Option, value _: Option.Value) -> EventLoopFuture<Void> {
        eventLoop.makeSucceededFuture(())
    }
    func close(promise: EventLoopPromise<Void>?) { promise?.succeed(()) }
}

private final class RecordingContext: ChannelHandlerContext {
    var deferCompletions = false
    var inFlight: [EventLoopPromise<Void>] = []
    var closedModes: [CloseMode] = []
    var totalWrittenBytes = 0

    init() { super.init(channel: DummyChannel()) }

    override func write(_ data: NIOAny, promise: EventLoopPromise<Void>?) {
        let ioData: IOData = data.forceAs()
        if case let .byteBuffer(buffer) = ioData {
            totalWrittenBytes += buffer.readableBytes
        }
        if deferCompletions {
            if let promise { inFlight.append(promise) }
        } else {
            promise?.succeed(())
        }
    }

    override func flush() {}

    override func close(mode: CloseMode, promise: EventLoopPromise<Void>?) {
        closedModes.append(mode)
        promise?.succeed(())
    }

    func completeOne() {
        inFlight.removeFirst().succeed(())
    }
}

private func footprintBytes() -> UInt64 {
    var info = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    return status == 0 ? info.ri_phys_footprint : 0
}

@main
enum LimiterConcurrencyTests {
    static func main() {
        stalledPeerExceedingQueueCapClosesChannel()
        singleLargeUnflushedResponseExceedingCapStillSucceeds()
        continuousNonEmptyingStreamCompactsPrefix()
        print("limiter backpressure and compaction tests passed")
    }

    private static func stalledPeerExceedingQueueCapClosesChannel() {
        let limiter = GuestVsockWriteLimiter(maximumWriteBytes: 32 * 1024, maximumQueuedBytes: 256 * 1024)
        let context = RecordingContext()
        context.deferCompletions = true
        limiter.handlerAdded(context: context)

        let failed = Counter()
        let chunk = ByteBuffer(bytes: [UInt8](repeating: 0x41, count: 32 * 1024))
        for _ in 0 ..< 20 {
            let promise = context.eventLoop.makePromise(of: Void.self)
            promise.futureResult.whenComplete { result in
                if case .failure = result { failed.value += 1 }
            }
            limiter.write(context: context, data: NIOAny(IOData.byteBuffer(chunk)), promise: promise)
            limiter.flush(context: context)
        }
        precondition(failed.value > 0, "stalled peer writes above maximumQueuedBytes must fail")
        precondition(context.closedModes.contains(.all), "overflowed stalled channel must close")
    }

    private static func singleLargeUnflushedResponseExceedingCapStillSucceeds() {
        // A single large HTTP reply (head + body larger than maximumQueuedBytes)
        // written before any flush must not be rejected while nothing is stalled.
        let limiter = GuestVsockWriteLimiter(maximumWriteBytes: 32 * 1024, maximumQueuedBytes: 256 * 1024)
        let context = RecordingContext()
        limiter.handlerAdded(context: context)

        let head = ByteBuffer(bytes: [UInt8](repeating: 0x48, count: 128))
        let body = ByteBuffer(bytes: [UInt8](repeating: 0x42, count: 512 * 1024))
        let succeeded = Counter()
        let endPromise = context.eventLoop.makePromise(of: Void.self)
        endPromise.futureResult.whenComplete { result in
            if case .success = result { succeeded.value += 1 }
        }
        limiter.write(context: context, data: NIOAny(IOData.byteBuffer(head)), promise: nil)
        limiter.write(context: context, data: NIOAny(IOData.byteBuffer(body)), promise: endPromise)
        limiter.flush(context: context)

        precondition(succeeded.value == 1, "single large unflushed reply must succeed")
        precondition(context.closedModes.isEmpty, "healthy single reply must not close channel")
        precondition(context.totalWrittenBytes == 128 + 512 * 1024)
    }

    private static func continuousNonEmptyingStreamCompactsPrefix() {
        let limiter = GuestVsockWriteLimiter()
        let context = RecordingContext()
        context.deferCompletions = true
        limiter.handlerAdded(context: context)

        let seed = ByteBuffer(bytes: [UInt8](repeating: 0x43, count: 32 * 1024))
        for _ in 0 ..< 2 {
            limiter.write(context: context, data: NIOAny(IOData.byteBuffer(seed)), promise: nil)
            limiter.flush(context: context)
        }

        let before = footprintBytes()
        for index in 0 ..< 1500 {
            let chunk = ByteBuffer(bytes: [UInt8](repeating: UInt8(index & 0xFF), count: 32 * 1024))
            limiter.write(context: context, data: NIOAny(IOData.byteBuffer(chunk)), promise: nil)
            limiter.flush(context: context)
            context.completeOne()
        }
        let after = footprintBytes()
        let deltaMB = Double(Int64(after) - Int64(before)) / (1024 * 1024)
        precondition(deltaMB < 12.0, "non-emptying stream leaked prefix memory: +\(deltaMB) MB")
    }
}
