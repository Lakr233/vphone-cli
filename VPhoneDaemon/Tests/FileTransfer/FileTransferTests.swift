import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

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
        guard let recording = channel as? RecordingChannel else {
            preconditionFailure("expected RecordingChannel")
        }
        recording.recordErrorReply(reply)
    }
}

extension Channel {
    func closeAfterPeer() {
        guard let recording = self as? RecordingChannel else {
            preconditionFailure("expected RecordingChannel")
        }
        recording.recordCloseAfterPeer()
    }
}

// MARK: - Test Harness

private enum TestFailure: Error, Sendable {
    case headWriteFailed
    case bodyWriteFailed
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

private final class RecordingChannel: Channel, @unchecked Sendable {
    enum Event: Equatable, Sendable {
        case writeUnflushed(HTTPServerResponsePart)
        case writeAndFlush(HTTPServerResponsePart)
        case closeAfterPeer
        case close
        case errorReply(status: Int, detail: String)
    }

    let allocator = ByteBufferAllocator()
    let eventLoop: EventLoop = TestEventLoop()
    let isActive = true

    private let lock = NSLock()
    private let deferHead: Bool
    private let failBodyChunkIndex: Int?
    private var _events: [Event] = []
    private var _deferredHeadPromise: EventLoopPromise<Void>?
    private var _bodyWriteIndex = 0

    init(deferHead: Bool = false, failBodyChunkIndex: Int? = nil) {
        self.deferHead = deferHead
        self.failBodyChunkIndex = failBodyChunkIndex
    }

    var events: [Event] {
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
        enum Action {
            case succeed
            case deferPromise(EventLoopPromise<Void>)
            case failBody
        }
        let action: Action = lock.withLock {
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

private func nextFreeDescriptor() -> CInt {
    let fd = open("/dev/null", O_RDONLY)
    precondition(fd >= 0, "could not probe free descriptor")
    precondition(close(fd) == 0, "could not close probe descriptor")
    return fd
}

private func deterministicBytes(count: Int) -> [UInt8] {
    guard count > 0 else { return [] }
    return (0 ..< count).map { UInt8(($0 * 131 + 17) & 0xFF) }
}

private func withTempDirectory(_ body: (URL) throws -> Void) rethrows {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("vphone-file-transfer-tests-\(UUID().uuidString)")
    precondition((try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)) != nil)
    defer { try? FileManager.default.removeItem(at: url) }
    try body(url)
}

// MARK: - Tests

@main
private enum FileTransferTests {
    static func main() {
        downloadChunkSizeIsBoundedTo32KiB()
        headFlushesBeforeReadChunkedStarts()
        boundaryFileSizesReassembleExactlyWithBoundedWrites()
        headFlushFailureSkipsReadChunkedAndClosesHandle()
        bodyWriteFailureStopsStreamAndClosesHandle()
        missingFileAndDirectoryReturnErrorsWithoutLeakingDescriptors()
        pathQueryValidation()
        print("file transfer: 32 KiB chunking, deterministic head/body flush, error cleanup and path validation passed")
    }

    private static func downloadChunkSizeIsBoundedTo32KiB() {
        precondition(GuestFileTransfer.downloadChunkSize == 32 * 1024, "expected 32 KiB downloadChunkSize")
        precondition(GuestFileTransfer.downloadChunkSize < 64 * 1024, "chunk size must stay below 64 KiB vsock limit")
    }

    private static func headFlushesBeforeReadChunkedStarts() {
        withTempDirectory { dir in
            let payload = deterministicBytes(count: 65_537)
            let fileURL = dir.appendingPathComponent("boundary-65537.bin")
            try! Data(payload).write(to: fileURL)

            let baselineFD = nextFreeDescriptor()
            let log = ReadChunkedLog()
            let fileIO = NonBlockingFileIO { chunkSize, totalBytes in
                log.record(chunkSize: chunkSize, totalBytes: totalBytes)
            }
            let channel = RecordingChannel(deferHead: true)

            GuestFileTransfer.download(path: fileURL.path, fileIO: fileIO, channel: channel)

            // Before the head flush completes, no body read may start and no unflushed write may exist.
            precondition(log.calls.isEmpty, "readChunked started before HTTP head flush completed")
            precondition(channel.events.count == 1, "expected only the flushed HTTP head before head promise completes")
            guard case let .writeAndFlush(.head(head)) = channel.events[0] else {
                preconditionFailure("first event must be writeAndFlush(.head)")
            }
            precondition(head.version == .http1_1 && head.status == .ok)
            precondition(head.headers.first(name: "Content-Type") == "application/octet-stream")
            precondition(head.headers.first(name: "Content-Length") == "65537")
            precondition(head.headers.first(name: "Connection") == "close")

            guard let headPromise = channel.deferredHeadPromise else {
                preconditionFailure("expected deferred head promise")
            }
            headPromise.succeed(())

            precondition(log.calls.count == 1, "readChunked should run once after head flush")
            precondition(log.calls[0].chunkSize == 32 * 1024)
            precondition(log.calls[0].totalBytes == 65_537)

            var bodyChunkLengths: [Int] = []
            var reassembled: [UInt8] = []
            for event in channel.events {
                switch event {
                case .writeUnflushed:
                    preconditionFailure("download must not enqueue unflushed writes")
                case let .writeAndFlush(.body(.byteBuffer(buffer))):
                    precondition(buffer.readableBytes > 0 && buffer.readableBytes <= 32 * 1024)
                    bodyChunkLengths.append(buffer.readableBytes)
                    reassembled.append(contentsOf: buffer.bytes)
                default:
                    break
                }
            }
            precondition(bodyChunkLengths == [32_768, 32_768, 1], "unexpected chunk partition: \(bodyChunkLengths)")
            precondition(reassembled == payload, "reassembled bytes differ from source file")
            precondition(Array(channel.events.suffix(2)) == [.writeAndFlush(.end(nil)), .closeAfterPeer])
            precondition(nextFreeDescriptor() == baselineFD, "download leaked file descriptor")
        }
    }

    private static func boundaryFileSizesReassembleExactlyWithBoundedWrites() {
        let sizes = [
            0,
            1,
            100,
            32 * 1024 - 1,
            32 * 1024,
            32 * 1024 + 1,
            64 * 1024 - 101,
            64 * 1024 - 1,
            64 * 1024,
            64 * 1024 + 1,
            96 * 1024,
            128 * 1024 + 1,
        ]
        withTempDirectory { dir in
            for size in sizes {
                let payload = deterministicBytes(count: size)
                let fileURL = dir.appendingPathComponent("size-\(size).bin")
                try! Data(payload).write(to: fileURL)

                let baselineFD = nextFreeDescriptor()
                let log = ReadChunkedLog()
                let fileIO = NonBlockingFileIO { chunkSize, totalBytes in
                    log.record(chunkSize: chunkSize, totalBytes: totalBytes)
                }
                let channel = RecordingChannel()

                GuestFileTransfer.download(path: fileURL.path, fileIO: fileIO, channel: channel)

                precondition(log.calls.count == 1 && log.calls[0].chunkSize == 32 * 1024 && log.calls[0].totalBytes == size)
                guard case let .writeAndFlush(.head(head))? = channel.events.first else {
                    preconditionFailure("size \(size): first event must be flushed head")
                }
                precondition(head.headers.first(name: "Content-Length") == String(size))

                var reassembled: [UInt8] = []
                var bodyChunkCount = 0
                for event in channel.events {
                    switch event {
                    case .writeUnflushed:
                        preconditionFailure("size \(size): unexpected unflushed write")
                    case let .writeAndFlush(.body(.byteBuffer(buffer))):
                        precondition(buffer.readableBytes > 0 && buffer.readableBytes <= 32 * 1024)
                        bodyChunkCount += 1
                        reassembled.append(contentsOf: buffer.bytes)
                    default:
                        break
                    }
                }
                let expectedChunks = size == 0 ? 0 : (size + 32 * 1024 - 1) / (32 * 1024)
                precondition(bodyChunkCount == expectedChunks, "size \(size): expected \(expectedChunks) chunks, got \(bodyChunkCount)")
                precondition(reassembled == payload, "size \(size): reassembled content mismatch")
                precondition(Array(channel.events.suffix(2)) == [.writeAndFlush(.end(nil)), .closeAfterPeer])
                precondition(nextFreeDescriptor() == baselineFD, "size \(size): leaked file descriptor")
            }
        }
    }

    private static func headFlushFailureSkipsReadChunkedAndClosesHandle() {
        withTempDirectory { dir in
            let fileURL = dir.appendingPathComponent("head-fail.bin")
            try! Data(deterministicBytes(count: 65_537)).write(to: fileURL)

            let baselineFD = nextFreeDescriptor()
            let log = ReadChunkedLog()
            let fileIO = NonBlockingFileIO { chunkSize, totalBytes in
                log.record(chunkSize: chunkSize, totalBytes: totalBytes)
            }
            let channel = RecordingChannel(deferHead: true)

            GuestFileTransfer.download(path: fileURL.path, fileIO: fileIO, channel: channel)
            channel.deferredHeadPromise!.fail(TestFailure.headWriteFailed)

            precondition(log.calls.isEmpty, "readChunked must not run after head flush failure")
            precondition(channel.events.last == .close, "channel must close on head flush failure")
            precondition(!channel.events.contains(.closeAfterPeer), "closeAfterPeer must not run on failure")
            precondition(nextFreeDescriptor() == baselineFD, "head failure leaked file descriptor")
        }
    }

    private static func bodyWriteFailureStopsStreamAndClosesHandle() {
        withTempDirectory { dir in
            let fileURL = dir.appendingPathComponent("body-fail.bin")
            try! Data(deterministicBytes(count: 65_537)).write(to: fileURL)

            let baselineFD = nextFreeDescriptor()
            let fileIO = NonBlockingFileIO()
            let channel = RecordingChannel(failBodyChunkIndex: 1)

            GuestFileTransfer.download(path: fileURL.path, fileIO: fileIO, channel: channel)

            let bodyWrites = channel.events.filter {
                if case .writeAndFlush(.body) = $0 { return true }
                return false
            }
            precondition(bodyWrites.count == 2, "stream must stop after failing chunk 1 (indices 0 and 1 written)")
            precondition(!channel.events.contains(.writeAndFlush(.end(nil))), "must not send .end after body failure")
            precondition(!channel.events.contains(.closeAfterPeer), "must not call closeAfterPeer after body failure")
            precondition(channel.events.last == .close, "channel must close after body failure")
            precondition(nextFreeDescriptor() == baselineFD, "body failure leaked file descriptor")
        }
    }

    private static func missingFileAndDirectoryReturnErrorsWithoutLeakingDescriptors() {
        withTempDirectory { dir in
            let fileIO = NonBlockingFileIO()

            let missingBaselineFD = nextFreeDescriptor()
            let missingChannel = RecordingChannel()
            GuestFileTransfer.download(
                path: dir.appendingPathComponent("does-not-exist.bin").path,
                fileIO: fileIO,
                channel: missingChannel
            )
            guard case .errorReply(status: 404, _)? = missingChannel.events.first,
                  missingChannel.events.count == 1
            else {
                preconditionFailure("expected single 404 error reply for missing file")
            }
            precondition(nextFreeDescriptor() == missingBaselineFD, "missing file leaked descriptor")

            let dirBaselineFD = nextFreeDescriptor()
            let dirChannel = RecordingChannel()
            GuestFileTransfer.download(path: dir.path, fileIO: fileIO, channel: dirChannel)
            guard case .errorReply(status: 400, _)? = dirChannel.events.first,
                  dirChannel.events.count == 1
            else {
                preconditionFailure("expected single 400 error reply for directory")
            }
            precondition(nextFreeDescriptor() == dirBaselineFD, "directory error leaked descriptor")
        }
    }

    private static func pathQueryValidation() {
        precondition((try? GuestFileTransfer.path(from: "/v1/files/content?path=/var/mobile/file.bin")) == "/var/mobile/file.bin")
        precondition((try? GuestFileTransfer.path(from: "/v1/files/content")) == nil)
        precondition((try? GuestFileTransfer.path(from: "/v1/files/content?path=relative/path")) == nil)
        precondition((try? GuestFileTransfer.path(from: "/v1/files/content?path=/tmp/bad%00name")) == nil)
    }
}
