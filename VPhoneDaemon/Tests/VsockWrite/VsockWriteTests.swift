import Darwin
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

// MARK: - Daemon Boundary Stubs

enum GuestAPIError: Error, Sendable {
    case invalidRequest(String, hint: String? = nil)
    case operationFailed(String)
}

struct APIReply: Sendable {
    let status: Int
    let detail: String

    static func json(_: [String: Any]) -> APIReply {
        APIReply(status: 200, detail: "json")
    }
}

enum APIWire {
    static func error(_ detail: String, status: Int = 400) -> APIReply {
        APIReply(status: status, detail: detail)
    }
}

enum GuestHyperTextHandler {
    static func send(_ reply: APIReply, on channel: Channel) {
        guard let recording = channel as? RecordingHTTPChannel else {
            preconditionFailure("expected RecordingHTTPChannel")
        }
        recording.recordErrorReply(reply)
    }
}

extension Channel {
    func closeAfterPeer() {
        guard let recording = self as? RecordingHTTPChannel else {
            preconditionFailure("expected RecordingHTTPChannel")
        }
        recording.recordCloseAfterPeer()
    }
}

// MARK: - Test EventLoop & Contexts

private enum TestFailure: Error, Sendable, Equatable {
    case headWriteFailed
    case bodyWriteFailed
    case socketWriteFailed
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

private final class DummySocketChannel: Channel, @unchecked Sendable {
    let allocator = ByteBufferAllocator()
    let eventLoop: EventLoop = TestEventLoop()
    let isActive = true

    func write<T: Sendable>(_: T, promise: EventLoopPromise<Void>?) {
        promise?.succeed(())
    }

    @discardableResult
    func writeAndFlush<T: Sendable>(_: T) -> EventLoopFuture<Void> {
        eventLoop.makeSucceededFuture(())
    }

    func setOption<Option: ChannelOption>(_: Option, value _: Option.Value) -> EventLoopFuture<Void> {
        eventLoop.makeSucceededFuture(())
    }

    func close(promise: EventLoopPromise<Void>?) {
        promise?.succeed(())
    }
}

/// Simulates `PendingStreamWritesManager` immediately downstream of `GuestVsockWriteLimiter`:
/// any items buffered before `flush()` are gathered into a single `writev`-equivalent batch.
private final class DownstreamSocketContext: ChannelHandlerContext {
    struct SyscallWrite: Equatable {
        let itemCount: Int
        let bytes: [UInt8]
    }

    var deferCompletions = false
    var failOnSyscallIndex: Int?
    private(set) var unflushedItems: [(bytes: [UInt8], promise: EventLoopPromise<Void>?)] = []
    private(set) var maxConcurrentInFlight = 0
    private(set) var inFlightPromises: [EventLoopPromise<Void>] = []
    private(set) var syscalls: [SyscallWrite] = []
    private(set) var closedModes: [CloseMode] = []
    private(set) var inactiveFired = false

    init() {
        super.init(channel: DummySocketChannel())
    }

    override func write(_ data: NIOAny, promise: EventLoopPromise<Void>?) {
        let ioData: IOData = data.forceAs()
        switch ioData {
        case let .byteBuffer(buffer):
            unflushedItems.append((bytes: buffer.readableSlice, promise: promise))
        case .fileRegion:
            preconditionFailure("unexpected fileRegion in ByteBuffer limiter test")
        }
    }

    override func flush() {
        guard !unflushedItems.isEmpty else { return }
        let items = unflushedItems
        unflushedItems.removeAll()

        var combined: [UInt8] = []
        for item in items {
            combined.append(contentsOf: item.bytes)
        }
        let syscallIndex = syscalls.count
        syscalls.append(SyscallWrite(itemCount: items.count, bytes: combined))

        let batchPromise = eventLoop.makePromise(of: Void.self)
        for item in items {
            if let promise = item.promise {
                batchPromise.futureResult.cascade(to: promise)
            }
        }

        if failOnSyscallIndex == syscallIndex {
            batchPromise.fail(TestFailure.socketWriteFailed)
            return
        }

        if deferCompletions {
            inFlightPromises.append(batchPromise)
            maxConcurrentInFlight = max(maxConcurrentInFlight, inFlightPromises.count)
        } else {
            maxConcurrentInFlight = max(maxConcurrentInFlight, 1)
            batchPromise.succeed(())
        }
    }

    func completeNextInFlight(error: (any Error)? = nil) {
        precondition(!inFlightPromises.isEmpty, "no in-flight write to complete")
        let promise = inFlightPromises.removeFirst()
        if let error {
            promise.fail(error)
        } else {
            promise.succeed(())
        }
    }

    override func close(mode: CloseMode, promise: EventLoopPromise<Void>?) {
        closedModes.append(mode)
        promise?.succeed(())
    }

    override func fireChannelInactive() {
        inactiveFired = true
    }
}

private enum HTTPChannelEvent {
    case writeUnflushed(HTTPServerResponsePart)
    case writeAndFlush(HTTPServerResponsePart)
    case closeAfterPeer
    case close
    case errorReply(status: Int, detail: String)
}

private enum HTTPWriteAction {
    case succeed
    case deferPromise(EventLoopPromise<Void>)
    case failBody
}

private final class RecordingHTTPChannel: Channel, @unchecked Sendable {
    let allocator = ByteBufferAllocator()
    let eventLoop: EventLoop = TestEventLoop()
    let isActive = true

    private let lock = NSLock()
    private let deferHead: Bool
    private let failBodyChunkIndex: Int?
    private var _events: [HTTPChannelEvent] = []
    private var _deferredHeadPromise: EventLoopPromise<Void>?
    private var _bodyWriteIndex = 0

    init(deferHead: Bool = false, failBodyChunkIndex: Int? = nil) {
        self.deferHead = deferHead
        self.failBodyChunkIndex = failBodyChunkIndex
    }

    var events: [HTTPChannelEvent] {
        lock.withLock { _events }
    }

    var deferredHeadPromise: EventLoopPromise<Void>? {
        lock.withLock { _deferredHeadPromise }
    }

    func write<T: Sendable>(_ data: T, promise: EventLoopPromise<Void>?) {
        guard let part = data as? HTTPServerResponsePart else {
            preconditionFailure("unexpected write payload type")
        }
        lock.withLock {
            _events.append(.writeUnflushed(part))
        }
        promise?.succeed(())
    }

    @discardableResult
    func writeAndFlush<T: Sendable>(_ data: T) -> EventLoopFuture<Void> {
        guard let part = data as? HTTPServerResponsePart else {
            preconditionFailure("unexpected writeAndFlush payload type")
        }
        let action: HTTPWriteAction = lock.withLock {
            _events.append(.writeAndFlush(part))
            switch part {
            case .head:
                if deferHead {
                    let promise = EventLoopPromise<Void>()
                    _deferredHeadPromise = promise
                    return .deferPromise(promise)
                }
                return .succeed
            case .body:
                let index = _bodyWriteIndex
                _bodyWriteIndex += 1
                if failBodyChunkIndex == index {
                    return .failBody
                }
                return .succeed
            case .end:
                return .succeed
            }
        }
        switch action {
        case .succeed:
            return eventLoop.makeSucceededFuture(())
        case let .deferPromise(promise):
            return promise.futureResult
        case .failBody:
            return eventLoop.makeFailedFuture(TestFailure.bodyWriteFailed)
        }
    }

    func setOption<Option: ChannelOption>(_: Option, value _: Option.Value) -> EventLoopFuture<Void> {
        eventLoop.makeSucceededFuture(())
    }

    func close(promise: EventLoopPromise<Void>?) {
        lock.withLock {
            _events.append(.close)
        }
        promise?.succeed(())
    }

    func recordCloseAfterPeer() {
        lock.withLock {
            _events.append(.closeAfterPeer)
        }
    }

    func recordErrorReply(_ reply: APIReply) {
        lock.withLock {
            _events.append(.errorReply(status: reply.status, detail: reply.detail))
        }
    }
}

private final class ReadChunkedLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [(chunkSize: Int, totalBytes: Int)] = []

    func record(chunkSize: Int, totalBytes: Int) {
        lock.withLock {
            _calls.append((chunkSize: chunkSize, totalBytes: totalBytes))
        }
    }

    var calls: [(chunkSize: Int, totalBytes: Int)] {
        lock.withLock { _calls }
    }
}

private final class CompletionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _result: Result<Void, any Error>?

    var result: Result<Void, any Error>? {
        lock.withLock { _result }
    }

    var isSucceeded: Bool {
        guard case .success? = result else { return false }
        return true
    }

    var isFailed: Bool {
        guard case .failure? = result else { return false }
        return true
    }

    func observe(_ promise: EventLoopPromise<Void>) {
        promise.futureResult.whenComplete { [self] outcome in
            lock.withLock { _result = outcome }
        }
    }
}

private func nextFreeDescriptor() -> CInt {
    let fd = open("/dev/null", O_RDONLY)
    precondition(fd >= 0, "could not probe free descriptor")
    precondition(close(fd) == 0, "could not close probe descriptor")
    return fd
}

private func deterministicBytes(count: Int, seed: Int = 17) -> [UInt8] {
    guard count > 0 else { return [] }
    return (0 ..< count).map { UInt8(($0 * 131 + seed) & 0xFF) }
}

private func withTempDirectory(_ body: (URL) throws -> Void) rethrows {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("vphone-vsock-write-tests-\(UUID().uuidString)")
    precondition((try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)) != nil)
    defer { try? FileManager.default.removeItem(at: url) }
    try body(url)
}

// MARK: - Test Suite

@main
private enum VsockWriteTests {
    static func main() {
        limiterCoalescesSmallAdjacentWritesIntoSingleScalarSyscall()
        limiterSplitsOversizedHTTPAndWebSocketFlushesBelow32KiB()
        limiterSerializesInFlightSlicesUnderBackpressure()
        limiterPropagatesFailuresAndHonorsCloseModes()
        downloadFlushesHeadBeforeStarting32KiBChunkReads()
        downloadBoundarySizesReassembleWithoutDescriptorLeaks()
        downloadFailuresAndInvalidPathsCleanUp()
        uploadClipboardIsolatesFilesAndCleansUpOnError()
        print("vsock write limiter and file transfer tests passed")
    }

    // MARK: - GuestVsockWriteLimiter

    private static func limiterCoalescesSmallAdjacentWritesIntoSingleScalarSyscall() {
        let limiter = GuestVsockWriteLimiter()
        let context = DownstreamSocketContext()
        limiter.handlerAdded(context: context)

        let headBytes = deterministicBytes(count: 101, seed: 1)
        let bodyBytes = deterministicBytes(count: 300, seed: 2)
        let endPromise = context.eventLoop.makePromise(of: Void.self)
        let endState = CompletionBox()
        endState.observe(endPromise)

        limiter.write(context: context, data: NIOAny(IOData.byteBuffer(ByteBuffer(bytes: headBytes))), promise: nil)
        limiter.write(context: context, data: NIOAny(IOData.byteBuffer(ByteBuffer(bytes: bodyBytes))), promise: nil)
        limiter.write(context: context, data: NIOAny(IOData.byteBuffer(ByteBuffer())), promise: endPromise)
        precondition(context.syscalls.isEmpty && endState.result == nil, "no syscall before flush")

        limiter.flush(context: context)
        precondition(context.syscalls.count == 1, "expected 1 coalesced write, got \(context.syscalls.count)")
        precondition(context.syscalls[0].itemCount == 1, "expected scalar write (itemCount == 1)")
        precondition(context.syscalls[0].bytes == headBytes + bodyBytes)
        precondition(endState.isSucceeded, "trailing 0-byte end promise must succeed with coalesced batch")
    }

    private static func limiterSplitsOversizedHTTPAndWebSocketFlushesBelow32KiB() {
        // Covers:
        // 1. #868 / #1052 shape: 101-byte HTTP head + 65,536-byte chunk = 65,637 B
        // 2. Port-forward WebSocket shape: 4-byte WS header + 65,536-byte payload = 65,540 B
        // 3. Multi-chunk RPC small-remainder shape: 110-byte HTTP head + 131,690-byte JSON = 131,800 B (2 * 64 KiB + 728 B)
        let cases: [(head: Int, body: Int, expectedSlices: [Int])] = [
            (101, 65_536, [32_768, 32_768, 101]),
            (4, 65_536, [32_768, 32_768, 4]),
            (110, 131_690, [32_768, 32_768, 32_768, 32_768, 728]),
            (128, 65_408, [32_768, 32_768]), // exact 64 KiB boundary + trailing 0-byte end promise
        ]

        for entry in cases {
            let limiter = GuestVsockWriteLimiter()
            let context = DownstreamSocketContext()
            limiter.handlerAdded(context: context)

            let headBytes = deterministicBytes(count: entry.head, seed: 3)
            let bodyBytes = deterministicBytes(count: entry.body, seed: 7)
            let endPromise = context.eventLoop.makePromise(of: Void.self)
            let endState = CompletionBox()
            endState.observe(endPromise)

            limiter.write(context: context, data: NIOAny(IOData.byteBuffer(ByteBuffer(bytes: headBytes))), promise: nil)
            limiter.write(context: context, data: NIOAny(IOData.byteBuffer(ByteBuffer(bytes: bodyBytes))), promise: nil)
            limiter.write(context: context, data: NIOAny(IOData.byteBuffer(ByteBuffer())), promise: endPromise)
            limiter.flush(context: context)

            let lengths = context.syscalls.map(\.bytes.count)
            precondition(lengths == entry.expectedSlices, "expected slices \(entry.expectedSlices), got \(lengths)")
            precondition(context.syscalls.allSatisfy { $0.itemCount == 1 && $0.bytes.count <= 32 * 1024 })
            let reassembled = context.syscalls.flatMap(\.bytes)
            precondition(reassembled == headBytes + bodyBytes, "reassembled bytes mismatch for \(entry)")
            precondition(endState.isSucceeded, "end promise must succeed after final slice for \(entry)")
        }
    }

    private static func limiterSerializesInFlightSlicesUnderBackpressure() {
        let limiter = GuestVsockWriteLimiter()
        let context = DownstreamSocketContext()
        context.deferCompletions = true
        limiter.handlerAdded(context: context)

        let firstPayload = deterministicBytes(count: 70_000, seed: 11)
        let firstPromise = context.eventLoop.makePromise(of: Void.self)
        let firstState = CompletionBox()
        firstState.observe(firstPromise)

        limiter.write(context: context, data: NIOAny(IOData.byteBuffer(ByteBuffer(bytes: firstPayload))), promise: firstPromise)
        limiter.flush(context: context)

        // Only slice 0 (32 KiB) may enter downstream PendingWritesManager while blocked on EWOULDBLOCK.
        precondition(context.syscalls.count == 1 && context.syscalls[0].bytes.count == 32_768)
        precondition(context.inFlightPromises.count == 1)
        precondition(firstState.result == nil)

        // Enqueue and flush another 10 KiB write while slice 0 is still blocked.
        let secondPayload = deterministicBytes(count: 10_000, seed: 19)
        let secondPromise = context.eventLoop.makePromise(of: Void.self)
        let secondState = CompletionBox()
        secondState.observe(secondPromise)
        limiter.write(context: context, data: NIOAny(IOData.byteBuffer(ByteBuffer(bytes: secondPayload))), promise: secondPromise)
        limiter.flush(context: context)
        precondition(context.syscalls.count == 1, "must not push second slice while first is in flight")

        // Complete slice 0 -> slice 1 (32,768 B) is issued; firstPromise still incomplete (4,464 B left in firstPayload).
        context.completeNextInFlight()
        precondition(context.syscalls.count == 2 && context.syscalls[1].bytes.count == 32_768)
        precondition(firstState.result == nil && secondState.result == nil)

        // Complete slice 1 -> slice 2 coalesces remaining 4,464 B of firstPayload + 10,000 B of secondPayload = 14,464 B.
        context.completeNextInFlight()
        precondition(context.syscalls.count == 3 && context.syscalls[2].bytes.count == 14_464)
        precondition(firstState.result == nil && secondState.result == nil)

        // Complete slice 2 -> both promises succeed, max concurrent in-flight was strictly 1.
        context.completeNextInFlight()
        precondition(context.syscalls.count == 3)
        precondition(context.maxConcurrentInFlight == 1)
        precondition(firstState.isSucceeded && secondState.isSucceeded)
        precondition(context.syscalls.flatMap(\.bytes) == firstPayload + secondPayload)
    }

    private static func limiterPropagatesFailuresAndHonorsCloseModes() {
        // 1. Failure on slice 0 fails trailing flushed promises (including 0-byte .end).
        do {
            let limiter = GuestVsockWriteLimiter()
            let context = DownstreamSocketContext()
            context.failOnSyscallIndex = 0
            limiter.handlerAdded(context: context)

            let endPromise = context.eventLoop.makePromise(of: Void.self)
            let endState = CompletionBox()
            endState.observe(endPromise)

            limiter.write(context: context, data: NIOAny(IOData.byteBuffer(ByteBuffer(bytes: deterministicBytes(count: 70_000)))), promise: nil)
            limiter.write(context: context, data: NIOAny(IOData.byteBuffer(ByteBuffer())), promise: endPromise)
            limiter.flush(context: context)

            precondition(context.syscalls.count == 1, "must stop draining after failed slice")
            precondition(endState.isFailed, "trailing end promise must fail when an earlier slice fails")
        }

        // 2. close(mode: .output) fails unflushed writes immediately and waits for in-flight flushed slices.
        do {
            let limiter = GuestVsockWriteLimiter()
            let context = DownstreamSocketContext()
            context.deferCompletions = true
            limiter.handlerAdded(context: context)

            let flushedPromise = context.eventLoop.makePromise(of: Void.self)
            let flushedState = CompletionBox()
            flushedState.observe(flushedPromise)
            limiter.write(context: context, data: NIOAny(IOData.byteBuffer(ByteBuffer(bytes: deterministicBytes(count: 40_000)))), promise: flushedPromise)
            limiter.flush(context: context)

            let unflushedPromise = context.eventLoop.makePromise(of: Void.self)
            let unflushedState = CompletionBox()
            unflushedState.observe(unflushedPromise)
            limiter.write(context: context, data: NIOAny(IOData.byteBuffer(ByteBuffer(bytes: [1, 2, 3]))), promise: unflushedPromise)

            let closePromise = context.eventLoop.makePromise(of: Void.self)
            let closeState = CompletionBox()
            closeState.observe(closePromise)
            limiter.close(context: context, mode: .output, promise: closePromise)

            precondition(unflushedState.isFailed, "unflushed write must fail on output close")
            precondition(context.closedModes.isEmpty && closeState.result == nil, "output close must wait for flushed slices")

            context.completeNextInFlight() // completes 32,768 B, sends remaining 7,232 B
            precondition(context.closedModes.isEmpty)
            context.completeNextInFlight() // completes remaining 7,232 B -> triggers output close
            precondition(flushedState.isSucceeded)
            precondition(context.closedModes == [.output] && closeState.isSucceeded)
        }
    }

    // MARK: - GuestFileTransfer.download

    private static func downloadFlushesHeadBeforeStarting32KiBChunkReads() {
        precondition(GuestFileTransfer.downloadChunkSize == 32 * 1024)
        withTempDirectory { dir in
            let payload = deterministicBytes(count: 75_152) // exact size from #868
            let fileURL = dir.appendingPathComponent("sample-75152.bin")
            try! Data(payload).write(to: fileURL)

            let baselineFD = nextFreeDescriptor()
            let log = ReadChunkedLog()
            let fileIO = NonBlockingFileIO { chunkSize, totalBytes in
                log.record(chunkSize: chunkSize, totalBytes: totalBytes)
            }
            let channel = RecordingHTTPChannel(deferHead: true)

            GuestFileTransfer.download(path: fileURL.path, fileIO: fileIO, channel: channel)

            precondition(log.calls.isEmpty, "readChunked must not start before HTTP head flush completes")
            precondition(channel.events.count == 1)
            guard case let .writeAndFlush(.head(head)) = channel.events[0] else {
                preconditionFailure("expected first event to be writeAndFlush(.head)")
            }
            precondition(head.headers.first(name: "Content-Length") == "75152")

            channel.deferredHeadPromise!.succeed(())

            precondition(log.calls.count == 1 && log.calls[0].chunkSize == 32 * 1024 && log.calls[0].totalBytes == 75_152)
            var chunkSizes: [Int] = []
            var reassembled: [UInt8] = []
            for event in channel.events {
                switch event {
                case .writeUnflushed:
                    preconditionFailure("download must not enqueue unflushed writes")
                case let .writeAndFlush(.body(.byteBuffer(buffer))):
                    chunkSizes.append(buffer.readableBytes)
                    reassembled.append(contentsOf: buffer.readableSlice)
                default:
                    break
                }
            }
            precondition(chunkSizes == [32_768, 32_768, 9_616], "unexpected chunks: \(chunkSizes)")
            precondition(reassembled == payload)
            if case .writeAndFlush(.end(nil)) = channel.events[channel.events.count - 2],
               case .closeAfterPeer = channel.events[channel.events.count - 1]
            {} else {
                preconditionFailure("expected .end followed by .closeAfterPeer")
            }
            precondition(nextFreeDescriptor() == baselineFD, "download leaked file descriptor")
        }
    }

    private static func downloadBoundarySizesReassembleWithoutDescriptorLeaks() {
        let sizes = [0, 1, 32_767, 32_768, 32_769, 65_435, 65_535, 65_536, 65_537, 75_152, 131_073]
        withTempDirectory { dir in
            for size in sizes {
                let payload = deterministicBytes(count: size)
                let fileURL = dir.appendingPathComponent("size-\(size).bin")
                try! Data(payload).write(to: fileURL)

                let baselineFD = nextFreeDescriptor()
                let channel = RecordingHTTPChannel()
                GuestFileTransfer.download(path: fileURL.path, fileIO: NonBlockingFileIO(), channel: channel)

                var reassembled: [UInt8] = []
                for event in channel.events {
                    switch event {
                    case .writeUnflushed:
                        preconditionFailure("size \(size): unexpected unflushed write")
                    case let .writeAndFlush(.body(.byteBuffer(buffer))):
                        precondition(buffer.readableBytes > 0 && buffer.readableBytes <= 32 * 1024)
                        reassembled.append(contentsOf: buffer.readableSlice)
                    default:
                        break
                    }
                }
                precondition(reassembled == payload, "size \(size): reassembled mismatch")
                precondition(nextFreeDescriptor() == baselineFD, "size \(size): descriptor leak")
            }
        }
    }

    private static func downloadFailuresAndInvalidPathsCleanUp() {
        withTempDirectory { dir in
            let fileURL = dir.appendingPathComponent("fail.bin")
            try! Data(deterministicBytes(count: 65_537)).write(to: fileURL)

            // Head failure
            do {
                let baselineFD = nextFreeDescriptor()
                let log = ReadChunkedLog()
                let channel = RecordingHTTPChannel(deferHead: true)
                GuestFileTransfer.download(path: fileURL.path, fileIO: NonBlockingFileIO { c, t in log.record(chunkSize: c, totalBytes: t) }, channel: channel)
                channel.deferredHeadPromise!.fail(TestFailure.headWriteFailed)
                precondition(log.calls.isEmpty)
                guard case .close? = channel.events.last else { preconditionFailure("expected close on head failure") }
                precondition(nextFreeDescriptor() == baselineFD)
            }

            // Body failure
            do {
                let baselineFD = nextFreeDescriptor()
                let channel = RecordingHTTPChannel(failBodyChunkIndex: 1)
                GuestFileTransfer.download(path: fileURL.path, fileIO: NonBlockingFileIO(), channel: channel)
                guard case .close? = channel.events.last else { preconditionFailure("expected close on body failure") }
                precondition(nextFreeDescriptor() == baselineFD)
            }

            // Missing file & directory
            do {
                let baselineFD = nextFreeDescriptor()
                let missingChannel = RecordingHTTPChannel()
                GuestFileTransfer.download(path: dir.appendingPathComponent("missing").path, fileIO: NonBlockingFileIO(), channel: missingChannel)
                guard case .errorReply(status: 404, _)? = missingChannel.events.first else { preconditionFailure("expected 404") }

                let dirChannel = RecordingHTTPChannel()
                GuestFileTransfer.download(path: dir.path, fileIO: NonBlockingFileIO(), channel: dirChannel)
                guard case .errorReply(status: 400, _)? = dirChannel.events.first else { preconditionFailure("expected 400") }
                precondition(nextFreeDescriptor() == baselineFD)
            }
        }

        precondition((try? GuestFileTransfer.path(from: "/v1/files/content?path=/var/mobile/a.bin")) == "/var/mobile/a.bin")
        precondition((try? GuestFileTransfer.path(from: "/v1/files/content")) == nil)
        precondition((try? GuestFileTransfer.path(from: "/v1/files/content?path=rel/a")) == nil)
        precondition((try? GuestFileTransfer.path(from: "/v1/files/content?path=/tmp/a%00b")) == nil)
    }

    // MARK: - GuestFileUpload

    private static func uploadClipboardIsolatesFilesAndCleansUpOnError() {
        withTempDirectory { dir in
            let fileIO = NonBlockingFileIO()
            let payloadA = deterministicBytes(count: 1024, seed: 11)
            let payloadB = deterministicBytes(count: 2048, seed: 29)
            let destA = dir.appendingPathComponent("vphoned-clipboard-image-\(UUID().uuidString)").path
            let destB = dir.appendingPathComponent("vphoned-clipboard-image-\(UUID().uuidString)").path
            var seenA: [UInt8]?
            var seenB: [UInt8]?

            let channelA = RecordingHTTPChannel()
            let channelB = RecordingHTTPChannel()
            let uploadA = try! GuestFileUpload(
                destination: destA,
                fileIO: fileIO,
                channel: channelA,
                mode: 0o600,
                removeAfterCommit: true,
                onCommit: { path in seenA = Array(try Data(contentsOf: URL(fileURLWithPath: path))) },
            )
            let uploadB = try! GuestFileUpload(
                destination: destB,
                fileIO: fileIO,
                channel: channelB,
                mode: 0o600,
                removeAfterCommit: true,
                onCommit: { path in seenB = Array(try Data(contentsOf: URL(fileURLWithPath: path))) },
            )
            // Interleave appends and finishes as concurrent requests would.
            uploadA.append(ByteBuffer(bytes: Array(payloadA.prefix(400))), channel: channelA)
            uploadB.append(ByteBuffer(bytes: payloadB), channel: channelB)
            uploadA.append(ByteBuffer(bytes: Array(payloadA.dropFirst(400))), channel: channelA)
            uploadB.finish(channel: channelB)
            uploadA.finish(channel: channelA)

            precondition(seenA == payloadA, "upload A saw wrong bytes")
            precondition(seenB == payloadB, "upload B saw wrong bytes")
            precondition(!FileManager.default.fileExists(atPath: destA), "upload A destination leaked")
            precondition(!FileManager.default.fileExists(atPath: destB), "upload B destination leaked")

            // When onCommit throws, removeAfterCommit still deletes the staged destination file.
            let destFail = dir.appendingPathComponent("vphoned-clipboard-image-\(UUID().uuidString)").path
            let channelFail = RecordingHTTPChannel()
            let uploadFail = try! GuestFileUpload(
                destination: destFail,
                fileIO: fileIO,
                channel: channelFail,
                mode: 0o600,
                removeAfterCommit: true,
                onCommit: { _ in throw GuestAPIError.operationFailed("bad image") },
            )
            uploadFail.append(ByteBuffer(bytes: [1, 2, 3, 4]), channel: channelFail)
            uploadFail.finish(channel: channelFail)
            guard case .errorReply(status: 500, _)? = channelFail.events.last else {
                preconditionFailure("expected 500 error reply when onCommit throws")
            }
            precondition(!FileManager.default.fileExists(atPath: destFail), "failed clipboard upload leaked file")

            // Normal file upload (removeAfterCommit == false) keeps its destination file.
            let destKeep = dir.appendingPathComponent("kept.bin").path
            let channelKeep = RecordingHTTPChannel()
            let uploadKeep = try! GuestFileUpload(destination: destKeep, fileIO: fileIO, channel: channelKeep, mode: 0o644)
            uploadKeep.append(ByteBuffer(bytes: [9, 8, 7]), channel: channelKeep)
            uploadKeep.finish(channel: channelKeep)
            precondition((try? Array(Data(contentsOf: URL(fileURLWithPath: destKeep)))) == [9, 8, 7])
            try! FileManager.default.removeItem(atPath: destKeep)

            let leftovers = try! FileManager.default.contentsOfDirectory(atPath: dir.path)
            precondition(leftovers.isEmpty, "unexpected leftover files: \(leftovers)")
        }
    }
}
