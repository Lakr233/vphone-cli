import Foundation
import NIOCore
import NIOEmbedded
import NIOHTTP1
import NIOPosix
import Testing

// Only the daemon's RPC errors, upload reply and peer shutdown are guest-specific.
enum GuestAPIError: Error {
    case invalidRequest(String, hint: String)
    case operationFailed(String)
}

struct APIWire {
    static func error(_ message: String, status: Int) -> APIWire { APIWire() }
    static func json(_ reply: [String: Any]) -> APIWire { APIWire() }
}

enum GuestHyperTextHandler {
    static func send(_ reply: APIWire, on channel: Channel) { fatalError("Unexpected reply") }
}

extension Channel {
    func closeAfterPeer() { close(promise: nil) }
}

// Observe the encoded bytes a single flush could put into writev. Keep
// promises pending until flush, just as a backpressured transport would.
private final class Transport: ChannelOutboundHandler, @unchecked Sendable {
    typealias OutboundIn = IOData
    typealias OutboundOut = IOData
    let reject: Int?
    private var pending = Data()
    private var promises: [EventLoopPromise<Void>] = []
    private(set) var batches: [Data] = []

    init(reject: Int?) { self.reject = reject }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        guard case let .byteBuffer(buffer) = unwrapOutboundIn(data) else {
            fatalError("Expected an in-memory body")
        }
        pending.append(contentsOf: buffer.readableBytesView)
        if let promise { promises.append(promise) }
    }

    func flush(context: ChannelHandlerContext) {
        let fail = batches.count == reject
        batches.append(pending)
        pending = Data()
        let writes = promises
        promises = []
        for promise in writes {
            if fail { promise.fail(ChannelError.ioOnClosedChannel) }
            else { promise.succeed(()) }
        }
    }
}

private func download(_ contents: Data, reject: Int? = nil) async throws -> [Data] {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try contents.write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }

    let transport = Transport(reject: reject)
    let channel = try await NIOAsyncTestingChannel { channel in
        try channel.pipeline.syncOperations.addHandlers([transport, HTTPResponseEncoder()])
    }
    try await channel.testingEventLoop.executeInContext {
        GuestFileTransfer.download(path: file.path, fileIO: NonBlockingFileIO(threadPool: .singleton), channel: channel)
    }
    try await channel.closeFuture.get()
    _ = try await channel.finish(acceptAlreadyClosed: true)
    return transport.batches
}

@Test(.timeLimit(.minutes(1)), arguments: [0, 1, 32767, 32768, 32769, 65535, 65536, 65537, 262151])
func boundedDownload(size: Int) async throws {
    let bytes = Data((0 ..< size).map { UInt8($0 % 251) })
    let batches = try await download(bytes)
    let first = try #require(batches.first)
    let header = String(decoding: first.prefix(1024), as: UTF8.self)
    #expect(header.hasPrefix("HTTP/1.1 200 OK\r\n"))
    #expect(header.contains("Content-Length: \(size)\r\n"))
    #expect(header.hasSuffix("\r\n\r\n"))
    #expect(batches.map(\.count).max() ?? 0 < 64 * 1024)
    #expect(batches.last?.isEmpty == true)
    #expect(batches.dropFirst().reduce(into: Data()) { $0.append($1) } == bytes)
}

@Test(.timeLimit(.minutes(1)), arguments: [0, 1])
func stopAtFailedWrite(reject: Int) async throws {
    let batches = try await download(Data(repeating: 42, count: 128 * 1024), reject: reject)
    #expect(batches.count == reject + 1)
}
