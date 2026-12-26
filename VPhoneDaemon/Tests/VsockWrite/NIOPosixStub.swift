import Darwin
import Foundation
import NIOCore

public struct NonBlockingFileIO: Sendable {
    public typealias ReadChunkedObserver = @Sendable (_ chunkSize: Int, _ totalBytes: Int) -> Void

    private let onReadChunked: ReadChunkedObserver?

    public init(onReadChunked: ReadChunkedObserver? = nil) {
        self.onReadChunked = onReadChunked
    }

    public func readChunked(
        fileRegion: FileRegion,
        chunkSize: Int,
        allocator _: ByteBufferAllocator,
        eventLoop: EventLoop,
        chunkHandler: @escaping @Sendable (ByteBuffer) -> EventLoopFuture<Void>,
    ) -> EventLoopFuture<Void> {
        precondition(chunkSize > 0, "chunkSize must be positive")
        onReadChunked?(chunkSize, fileRegion.readableBytes)
        let total = fileRegion.readableBytes
        guard total > 0 else {
            return eventLoop.makeSucceededFuture(())
        }
        return Self.readChunkedStep(
            fileRegion: fileRegion,
            chunkSize: chunkSize,
            offset: 0,
            total: total,
            eventLoop: eventLoop,
            chunkHandler: chunkHandler,
        )
    }

    private static func readChunkedStep(
        fileRegion: FileRegion,
        chunkSize: Int,
        offset: Int,
        total: Int,
        eventLoop: EventLoop,
        chunkHandler: @escaping @Sendable (ByteBuffer) -> EventLoopFuture<Void>,
    ) -> EventLoopFuture<Void> {
        guard offset < total else {
            return eventLoop.makeSucceededFuture(())
        }
        let want = min(chunkSize, total - offset)
        var storage = [UInt8](repeating: 0, count: want)
        var filled = 0
        while filled < want {
            let count = storage.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else { return -1 }
                return pread(
                    fileRegion.fileHandle.descriptor,
                    baseAddress.advanced(by: filled),
                    want - filled,
                    off_t(offset + filled),
                )
            }
            if count < 0, errno == EINTR { continue }
            if count < 0 {
                return eventLoop.makeFailedFuture(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
            }
            if count == 0 { break }
            filled += count
        }
        if filled == 0 {
            return eventLoop.makeSucceededFuture(())
        }
        let chunk = ByteBuffer(bytes: Array(storage[0 ..< filled]))
        let nextOffset = offset + filled
        return chunkHandler(chunk).flatMap {
            readChunkedStep(
                fileRegion: fileRegion,
                chunkSize: chunkSize,
                offset: nextOffset,
                total: total,
                eventLoop: eventLoop,
                chunkHandler: chunkHandler,
            )
        }
    }

    public func write(
        fileHandle: NIOFileHandle,
        toOffset offset: Int64,
        buffer: ByteBuffer,
        eventLoop: EventLoop,
    ) -> EventLoopFuture<Void> {
        let bytes = buffer.readableSlice
        var written = 0
        while written < bytes.count {
            let count = bytes.withUnsafeBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else { return -1 }
                return pwrite(
                    fileHandle.descriptor,
                    baseAddress.advanced(by: written),
                    bytes.count - written,
                    off_t(offset) + off_t(written),
                )
            }
            if count < 0, errno == EINTR { continue }
            if count < 0 {
                return eventLoop.makeFailedFuture(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO))
            }
            written += count
        }
        return eventLoop.makeSucceededFuture(())
    }
}
