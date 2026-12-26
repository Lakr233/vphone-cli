import NIOCore

/// Bounds each flushed write reaching a VSOCK `SocketChannel` to at most 32 KiB
/// and keeps at most one flushed slice in flight in `PendingWritesManager`.
///
/// CloudOS 26.4+ XNU kernels overwrite `so_snd.sb_hiwat` with the peer's
/// advertised credit on every received packet (`vsock_update_send_buffer_space`),
/// so `SO_SNDBUF = 64 KiB` no longer stops `sosend` from coalescing a small
/// trailing remainder onto a 64 KiB mbuf chain and emitting a packet above
/// `VIRTIO_VSOCK_MAX_PKT_BUF_SIZE` (65,536 bytes). Sending one <= 32 KiB buffer
/// per socket flush keeps HTTP responses, file downloads and upgraded WebSocket
/// frames within the packet limit while still coalescing small adjacent writes
/// (such as a short HTTP head and JSON body) into a single `write(2)` call.
final class GuestVsockWriteLimiter: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = IOData
    typealias OutboundOut = IOData

    static let maximumWriteBytes = 32 * 1024
    /// Bound outbound bytes buffered while a peer is not draining previous
    /// flushed writes, so a stalled WebSocket or port-forward client cannot
    /// grow vphoned's memory without limit.
    static let maximumQueuedBytes = 16 * 1024 * 1024
    /// Absolute ceiling on unflushed bytes when nothing has flushed yet.
    private static let maximumUnflushedBytes = 128 * 1024 * 1024

    private struct Entry {
        var data: IOData
        var promise: EventLoopPromise<Void>?
        var isFlushed: Bool
    }

    private struct Batch {
        let data: IOData
        let promises: [EventLoopPromise<Void>]
    }

    private let limit: Int
    private let maximumQueuedBytes: Int
    private var activeContext: ChannelHandlerContext?
    private var entries: [Entry] = []
    private var head = 0
    private var queuedBytes = 0
    private var writeInFlight = false
    private var isDraining = false
    private var outputClosed = false
    private var pendingOutputClose: EventLoopPromise<Void>?

    init(
        maximumWriteBytes: Int = GuestVsockWriteLimiter.maximumWriteBytes,
        maximumQueuedBytes: Int = GuestVsockWriteLimiter.maximumQueuedBytes
    ) {
        precondition(maximumWriteBytes > 0, "maximumWriteBytes must be positive")
        precondition(maximumQueuedBytes > 0, "maximumQueuedBytes must be positive")
        limit = maximumWriteBytes
        self.maximumQueuedBytes = maximumQueuedBytes
    }

    func handlerAdded(context: ChannelHandlerContext) {
        activeContext = context
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        activeContext = context
        guard !outputClosed else {
            promise?.fail(ChannelError.outputClosed)
            return
        }
        let ioData = unwrapOutboundIn(data)
        let incoming = Self.byteCount(ioData)
        let cap = (writeInFlight || hasFlushedEntries)
            ? maximumQueuedBytes
            : max(maximumQueuedBytes, Self.maximumUnflushedBytes)
        if incoming > cap - queuedBytes {
            outputClosed = true
            promise?.fail(ChannelError.outputClosed)
            failAllPending(error: ChannelError.outputClosed)
            context.close(mode: .all, promise: nil)
            return
        }
        entries.append(Entry(data: ioData, promise: promise, isFlushed: false))
        queuedBytes += incoming
    }

    func flush(context: ChannelHandlerContext) {
        activeContext = context
        guard head < entries.count else { return }
        for index in head ..< entries.count {
            entries[index].isFlushed = true
        }
        drain(context: context)
    }

    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        activeContext = context
        switch mode {
        case .output:
            outputClosed = true
            failUnflushed(error: ChannelError.outputClosed)
            if writeInFlight || hasFlushedEntries {
                attachOutputClosePromise(promise, eventLoop: context.eventLoop)
            } else {
                context.close(mode: .output, promise: promise)
            }
        case .all:
            outputClosed = true
            failAllPending(error: ChannelError.ioOnClosedChannel)
            context.close(mode: .all, promise: promise)
        case .input:
            context.close(mode: .input, promise: promise)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        outputClosed = true
        failAllPending(error: ChannelError.eof)
        context.fireChannelInactive()
    }

    func handlerRemoved(context _: ChannelHandlerContext) {
        activeContext = nil
        outputClosed = true
        failAllPending(error: ChannelError.ioOnClosedChannel)
    }

    // MARK: - Drain

    private var hasFlushedEntries: Bool {
        head < entries.count && entries[head].isFlushed
    }

    private func drain(context: ChannelHandlerContext) {
        guard !isDraining else { return }
        isDraining = true
        defer { isDraining = false }

        while !writeInFlight, let batch = nextFlushedBatch(allocator: context.channel.allocator) {
            writeInFlight = true
            let batchPromises = batch.promises
            let slicePromise = context.eventLoop.makePromise(of: Void.self)
            slicePromise.futureResult.whenComplete { [weak self] result in
                guard let self else {
                    Self.complete(batchPromises, with: result)
                    return
                }
                self.writeInFlight = false
                Self.complete(batchPromises, with: result)
                if case let .failure(error) = result {
                    self.failFlushed(error: error)
                }
                if !self.isDraining, let currentContext = self.activeContext {
                    self.drain(context: currentContext)
                }
            }
            context.write(wrapOutboundOut(batch.data), promise: slicePromise)
            context.flush()
        }

        if !writeInFlight, !hasFlushedEntries, let closePromise = pendingOutputClose {
            pendingOutputClose = nil
            context.close(mode: .output, promise: closePromise)
        }
    }

    private func nextFlushedBatch(allocator: ByteBufferAllocator) -> Batch? {
        guard hasFlushedEntries else { return nil }

        switch entries[head].data {
        case .fileRegion:
            let entry = popHead()
            return Batch(data: entry.data, promises: entry.promise.map { [$0] } ?? [])

        case var .byteBuffer(first):
            if first.readableBytes >= limit {
                let slice = first.readSlice(length: limit)!
                queuedBytes = max(0, queuedBytes - slice.readableBytes)
                var promises: [EventLoopPromise<Void>] = []
                if first.readableBytes == 0 {
                    entries[head].data = .byteBuffer(first)
                    if let promise = popHead().promise {
                        promises.append(promise)
                    }
                    absorbLeadingEmptyBuffers(into: &promises)
                } else {
                    entries[head].data = .byteBuffer(first)
                }
                return Batch(data: .byteBuffer(slice), promises: promises)
            }

            if !hasFollowingNonEmptyFlushedByteBuffer {
                var promises: [EventLoopPromise<Void>] = []
                if let promise = popHead().promise {
                    promises.append(promise)
                }
                absorbLeadingEmptyBuffers(into: &promises)
                return Batch(data: .byteBuffer(first), promises: promises)
            }

            var targetCapacity = 0
            for index in head ..< entries.count {
                guard entries[index].isFlushed, case let .byteBuffer(buffer) = entries[index].data else {
                    break
                }
                targetCapacity = min(limit, targetCapacity + buffer.readableBytes)
                if targetCapacity == limit { break }
            }

            var combined = allocator.buffer(capacity: targetCapacity)
            var promises: [EventLoopPromise<Void>] = []
            while head < entries.count, entries[head].isFlushed, case var .byteBuffer(buffer) = entries[head].data {
                if buffer.readableBytes == 0 {
                    if let promise = popHead().promise {
                        promises.append(promise)
                    }
                    continue
                }
                let room = limit - combined.readableBytes
                guard room > 0 else { break }
                if buffer.readableBytes <= room {
                    combined.writeBuffer(&buffer)
                    if let promise = popHead().promise {
                        promises.append(promise)
                    }
                } else {
                    var part = buffer.readSlice(length: room)!
                    queuedBytes = max(0, queuedBytes - part.readableBytes)
                    combined.writeBuffer(&part)
                    entries[head].data = .byteBuffer(buffer)
                    break
                }
            }
            return Batch(data: .byteBuffer(combined), promises: promises)
        }
    }

    private var hasFollowingNonEmptyFlushedByteBuffer: Bool {
        guard head + 1 < entries.count else { return false }
        for index in (head + 1) ..< entries.count {
            guard entries[index].isFlushed, case let .byteBuffer(buffer) = entries[index].data else {
                return false
            }
            if buffer.readableBytes > 0 {
                return true
            }
        }
        return false
    }

    private func absorbLeadingEmptyBuffers(into promises: inout [EventLoopPromise<Void>]) {
        while head < entries.count, entries[head].isFlushed,
              case let .byteBuffer(buffer) = entries[head].data, buffer.readableBytes == 0
        {
            if let promise = popHead().promise {
                promises.append(promise)
            }
        }
    }

    private func popHead() -> Entry {
        let entry = entries[head]
        queuedBytes = max(0, queuedBytes - Self.byteCount(entry.data))
        head += 1
        if head == entries.count {
            entries.removeAll(keepingCapacity: true)
            head = 0
            queuedBytes = 0
        } else if head >= 64, head * 2 >= entries.count {
            entries.removeFirst(head)
            head = 0
        }
        return entry
    }

    private static func byteCount(_ data: IOData) -> Int {
        switch data {
        case let .byteBuffer(buffer):
            buffer.readableBytes
        case let .fileRegion(region):
            region.readableBytes
        }
    }

    // MARK: - Promise Cleanup

    private func attachOutputClosePromise(_ promise: EventLoopPromise<Void>?, eventLoop: EventLoop) {
        if let existing = pendingOutputClose {
            if let promise {
                existing.futureResult.cascade(to: promise)
            }
        } else if let promise {
            pendingOutputClose = promise
        } else {
            pendingOutputClose = eventLoop.makePromise(of: Void.self)
        }
    }

    private func failUnflushed(error: any Error) {
        while entries.count > head, !entries.last!.isFlushed {
            let removed = entries.removeLast()
            queuedBytes = max(0, queuedBytes - Self.byteCount(removed.data))
            removed.promise?.fail(error)
        }
        if head == entries.count {
            entries.removeAll(keepingCapacity: true)
            head = 0
            queuedBytes = 0
        }
    }

    private func failFlushed(error: any Error) {
        while hasFlushedEntries {
            popHead().promise?.fail(error)
        }
    }

    private func failAllPending(error: any Error) {
        while head < entries.count {
            let entry = entries[head]
            head += 1
            entry.promise?.fail(error)
        }
        entries.removeAll(keepingCapacity: true)
        head = 0
        queuedBytes = 0
        if let closePromise = pendingOutputClose {
            pendingOutputClose = nil
            closePromise.fail(error)
        }
    }

    private static func complete(_ promises: [EventLoopPromise<Void>], with result: Result<Void, any Error>) {
        switch result {
        case .success:
            for promise in promises {
                promise.succeed(())
            }
        case let .failure(error):
            for promise in promises {
                promise.fail(error)
            }
        }
    }
}
