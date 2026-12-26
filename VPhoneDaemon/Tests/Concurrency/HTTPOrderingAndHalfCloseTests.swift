import Darwin
import Foundation
import IcliKit
import IcliSystem
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

enum GuestPortForwardHandler {
    static let bluetoothHCIPath = "/v1/bluetooth-hci"
    static func port(from _: String) -> Int? { nil }
}

private final class AtomicState: @unchecked Sendable {
    let lock = NSLock()
    var value = false
    var events: [String] = []
    var rpcCancelled = false

    var flag: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }

    func record(_ event: String) {
        lock.withLock { events.append(event) }
    }

    func reset() {
        lock.withLock {
            value = false
            events.removeAll()
            rpcCancelled = false
        }
    }
}

private let testState = AtomicState()

enum GuestAPI {
    static let queue = DispatchQueue(label: "vphoned.tests.http.queue", attributes: .concurrent)

    static func health() -> [String: Any] {
        testState.record("health")
        return ["status": "ok"]
    }

    static func execute(method: String, params: [String: Any]) throws -> [String: Any] {
        testState.record("start:\(method)")
        if method == "slow" {
            let ms = (params["ms"] as? NSNumber)?.intValue ?? 120
            let deadline = ProcessInfo.processInfo.systemUptime + Double(ms) / 1000.0
            while ProcessInfo.processInfo.systemUptime < deadline {
                if GuestRequestContext.isCancelled {
                    testState.lock.withLock { testState.rpcCancelled = true }
                    testState.record("cancelled:\(method)")
                    throw GuestAPIError.operationFailed("cancelled")
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        testState.record("end:\(method)")
        return ["method": method]
    }
}

private final class CancelBox: @unchecked Sendable {
    let lock = NSLock()
    var cancelled = false
}

private final class SerialEventLoop: EventLoop, @unchecked Sendable {
    private let queue = DispatchQueue(label: "vphoned.tests.http.el")
    private let key = DispatchSpecificKey<UInt8>()

    init() {
        queue.setSpecific(key: key, value: 1)
    }

    var inEventLoop: Bool { DispatchQueue.getSpecific(key: key) == 1 }
    func execute(_ task: @escaping @Sendable () -> Void) { queue.async(execute: task) }
    func sync(_ task: () -> Void) { queue.sync(execute: task) }

    func scheduleTask<T: Sendable>(in delay: TimeAmount, _ task: @escaping @Sendable () throws -> T) -> Scheduled<T> {
        let box = CancelBox()
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(delay.ns))) {
            guard !box.lock.withLock({ box.cancelled }) else { return }
            _ = try? task()
        }
        return Scheduled { box.lock.withLock { box.cancelled = true } }
    }

    func makeSucceededFuture<T: Sendable>(_ value: T) -> EventLoopFuture<T> { EventLoopFuture(result: .success(value)) }
    func makeFailedFuture<T: Sendable>(_ error: any Error) -> EventLoopFuture<T> { EventLoopFuture(result: .failure(error)) }
    func makePromise<T: Sendable>(of _: T.Type) -> EventLoopPromise<T> { EventLoopPromise<T>() }
}

private struct RecordedReply: Sendable {
    let status: Int
    let connection: String?
    let body: String
}

private final class RecordingHTTPChannel: Channel, @unchecked Sendable {
    let allocator = ByteBufferAllocator()
    let loop = SerialEventLoop()
    var eventLoop: EventLoop { loop }
    let closeFuture = EventLoopFuture<Void>()
    private let lock = NSLock()
    private var _isActive = true
    private var _closed = false
    private var currentStatus: Int?
    private var currentConnection: String?
    private var currentBody = Data()
    private var _replies: [RecordedReply] = []
    private var _onReply: (@Sendable (Int) -> Void)?
    private var _onClose: (@Sendable () -> Void)?

    var isActive: Bool {
        get { lock.withLock { _isActive } }
        set { lock.withLock { _isActive = newValue } }
    }

    var closed: Bool { lock.withLock { _closed } }
    var replies: [RecordedReply] { lock.withLock { _replies } }

    var onReply: (@Sendable (Int) -> Void)? {
        get { lock.withLock { _onReply } }
        set { lock.withLock { _onReply = newValue } }
    }

    var onClose: (@Sendable () -> Void)? {
        get { lock.withLock { _onClose } }
        set { lock.withLock { _onClose = newValue } }
    }

    func write<T: Sendable>(_ data: T, promise: EventLoopPromise<Void>?) {
        record(data)
        promise?.succeed(())
    }

    func writeAndFlush<T: Sendable>(_ data: T, promise: EventLoopPromise<Void>?) {
        record(data)
        promise?.succeed(())
    }

    @discardableResult
    func writeAndFlush<T: Sendable>(_ data: T) -> EventLoopFuture<Void> {
        record(data)
        return eventLoop.makeSucceededFuture(())
    }

    private func record<T>(_ data: T) {
        guard let part = data as? HTTPServerResponsePart else { return }
        var finishedCount: Int?
        var callback: (@Sendable (Int) -> Void)?
        lock.withLock {
            switch part {
            case let .head(head):
                currentStatus = head.status.code
                currentConnection = head.headers.first(name: "Connection")
                currentBody = Data()
            case let .body(.byteBuffer(buf)):
                currentBody.append(contentsOf: buf.readableSlice)
            case .body(.fileRegion):
                break
            case .end:
                _replies.append(RecordedReply(
                    status: currentStatus ?? -1,
                    connection: currentConnection,
                    body: String(decoding: currentBody, as: UTF8.self),
                ))
                testState.record("reply:\(_replies.count):\(currentStatus ?? -1)")
                currentStatus = nil
                currentConnection = nil
                currentBody = Data()
                finishedCount = _replies.count
                callback = _onReply
            }
        }
        if let finishedCount, let callback {
            callback(finishedCount)
        }
    }

    func setOption<Option: ChannelOption>(_: Option, value _: Option.Value) -> EventLoopFuture<Void> {
        eventLoop.makeSucceededFuture(())
    }

    func close(promise: EventLoopPromise<Void>?) {
        let callback = lock.withLock { () -> (@Sendable () -> Void)? in
            _closed = true
            _isActive = false
            return _onClose
        }
        promise?.succeed(())
        callback?()
    }
}

private func sendRequest(
    _ handler: GuestHyperTextHandler,
    context: ChannelHandlerContext,
    method: HTTPMethod,
    uri: String,
    headers: [(String, String)] = [],
    body: [UInt8] = [],
    keepAlive: Bool = true,
) {
    let head = HTTPRequestHead(method: method, uri: uri, headers: HTTPHeaders(headers), isKeepAlive: keepAlive)
    handler.channelRead(context: context, data: NIOAny(HTTPServerRequestPart.head(head)))
    if !body.isEmpty {
        handler.channelRead(context: context, data: NIOAny(HTTPServerRequestPart.body(ByteBuffer(bytes: body))))
    }
    handler.channelRead(context: context, data: NIOAny(HTTPServerRequestPart.end(nil)))
}

@main
enum HTTPOrderingAndHalfCloseTests {
    static func main() {
        pipelinedSlowThenFastRPCRepliesInOrder()
        pipelinedSlowThenImmediateRepliesNeverJumpAhead()
        socketWriteEOFDistinguishesHalfCloseFromFullClose()
        halfClosePreservesInFlightAndPipelinedReplies()
        halfCloseDuringDrainingCloseReplyDoesNotTruncate()
        halfCloseOnIdleConnectionClosesImmediately()
        fullDisconnectCancelsInFlightRequestImmediately()
        halfCloseFollowedByPeerAbortCancelsInFlightRequest()
        print("HTTP/1.1 ordering and half-close tests passed")
    }

    private static func pipelinedSlowThenFastRPCRepliesInOrder() {
        testState.reset()
        let ch = RecordingHTTPChannel()
        let ctx = ChannelHandlerContext(channel: ch)
        let handler = GuestHyperTextHandler(hub: APIEventHub(), fileIO: NonBlockingFileIO())
        let done = DispatchSemaphore(value: 0)
        ch.onReply = { count in
            if count >= 2 { done.signal() }
        }

        let slowBody = Array(#"{"method":"slow","params":{"ms":120},"id":1}"#.utf8)
        let fastBody = Array(#"{"method":"fast","id":2}"#.utf8)
        let jsonHeaders = [("Content-Type", "application/json")]

        ch.loop.sync {
            sendRequest(handler, context: ctx, method: .POST, uri: "/v1/rpc", headers: jsonHeaders, body: slowBody)
            sendRequest(handler, context: ctx, method: .POST, uri: "/v1/rpc", headers: jsonHeaders, body: fastBody)
        }
        precondition(done.wait(timeout: .now() + 2.0) == .success, "timed out waiting for pipelined RPC replies")

        let replies = ch.replies
        precondition(replies.count == 2, "expected 2 replies, got \(replies.count)")
        precondition(replies[0].status == 200 && replies[0].body.contains("\"id\":1"), "first reply wrong: \(replies[0])")
        precondition(replies[1].status == 200 && replies[1].body.contains("\"id\":2"), "second reply wrong: \(replies[1])")

        let events = testState.lock.withLock { testState.events }
        let reply1Index = events.firstIndex(of: "reply:1:200")
        let fastStartIndex = events.firstIndex(of: "start:fast")
        precondition(
            reply1Index != nil && fastStartIndex != nil && reply1Index! < fastStartIndex!,
            "second request started before first reply was sent: \(events)",
        )
    }

    private static func pipelinedSlowThenImmediateRepliesNeverJumpAhead() {
        let jsonHeaders = [("Content-Type", "application/json")]
        let slowBody = Array(#"{"method":"slow","params":{"ms":120},"id":1}"#.utf8)
        let oversizedBody = [UInt8](repeating: UInt8(ascii: "a"), count: (1 << 20) + 128)

        let cases: [(name: String, method: HTTPMethod, uri: String, headers: [(String, String)], body: [UInt8], expectedStatus: Int)] = [
            ("health", .GET, "/v1/health", [], [], 200),
            ("404-clipboard", .GET, "/v1/clipboard/image", [], [], 404),
            ("405-files", .DELETE, "/v1/files/content", [], [], 405),
            ("413-oversized", .POST, "/v1/rpc", jsonHeaders, oversizedBody, 413),
            ("403-origin", .GET, "/v1/health", [("Origin", "https://example.invalid")], [], 403),
        ]

        for entry in cases {
            testState.reset()
            let ch = RecordingHTTPChannel()
            let ctx = ChannelHandlerContext(channel: ch)
            let handler = GuestHyperTextHandler(hub: APIEventHub(), fileIO: NonBlockingFileIO())
            let done = DispatchSemaphore(value: 0)
            ch.onReply = { count in
                if count >= 2 { done.signal() }
            }

            ch.loop.sync {
                sendRequest(handler, context: ctx, method: .POST, uri: "/v1/rpc", headers: jsonHeaders, body: slowBody)
                sendRequest(handler, context: ctx, method: entry.method, uri: entry.uri, headers: entry.headers, body: entry.body)
            }
            precondition(done.wait(timeout: .now() + 2.0) == .success, "\(entry.name): timed out waiting for 2 replies")

            let replies = ch.replies
            precondition(replies.count == 2, "\(entry.name): expected 2 replies, got \(replies.count)")
            precondition(
                replies[0].status == 200 && replies[0].body.contains("\"id\":1"),
                "\(entry.name): immediate reply jumped ahead of slow RPC: \(replies)",
            )
            precondition(
                replies[1].status == entry.expectedStatus,
                "\(entry.name): expected second status \(entry.expectedStatus), got \(replies[1].status)",
            )
            if entry.name == "health" {
                precondition(replies[1].body.contains("\"status\":\"ok\""), "unexpected health body: \(replies[1].body)")
            }
        }
    }

    private static func socketWriteEOFDistinguishesHalfCloseFromFullClose() {
        var fds: [Int32] = [-1, -1]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0, "socketpair failed")
        defer {
            if fds[0] >= 0 { Darwin.close(fds[0]) }
            if fds[1] >= 0 { Darwin.close(fds[1]) }
        }

        precondition(!GuestHyperTextHandler.socketWriteEOF(fds[1]), "open socket must not report write EOF")

        precondition(shutdown(fds[0], SHUT_WR) == 0, "shutdown(SHUT_WR) failed")
        precondition(
            !GuestHyperTextHandler.socketWriteEOF(fds[1]),
            "peer SHUT_WR half-close must NOT report write EOF while peer is still reading",
        )

        Darwin.close(fds[0])
        fds[0] = -1
        precondition(
            GuestHyperTextHandler.socketWriteEOF(fds[1]),
            "peer full close() must report write EOF",
        )
    }

    private static func halfClosePreservesInFlightAndPipelinedReplies() {
        let jsonHeaders = [("Content-Type", "application/json")]

        // 1) Single slow request + immediate SHUT_WR (write EOF == false) still delivers reply.
        do {
            testState.reset()
            let ch = RecordingHTTPChannel()
            let ctx = ChannelHandlerContext(channel: ch)
            let handler = GuestHyperTextHandler(
                hub: APIEventHub(),
                fileIO: NonBlockingFileIO(),
                isPeerWriteClosed: { false },
                peerPollInterval: .milliseconds(20),
            )
            let done = DispatchSemaphore(value: 0)
            ch.onReply = { count in
                if count >= 1 { done.signal() }
            }
            let slowBody = Array(#"{"method":"slow","params":{"ms":100},"id":1}"#.utf8)
            ch.loop.sync {
                sendRequest(handler, context: ctx, method: .POST, uri: "/v1/rpc", headers: jsonHeaders, body: slowBody, keepAlive: true)
                handler.userInboundEventTriggered(context: ctx, event: ChannelEvent.inputClosed)
            }
            precondition(done.wait(timeout: .now() + 2.0) == .success, "half-closed client did not receive reply")
            let replies = ch.replies
            precondition(replies.count == 1 && replies[0].status == 200 && replies[0].body.contains("\"id\":1"))
            precondition(replies[0].connection == "close", "final reply after inputClosed should send Connection: close")
            ch.loop.sync { handler.channelInactive(context: ctx) }
        }

        // 2) Two pipelined requests + SHUT_WR delivers both replies in order, closing on the last.
        do {
            testState.reset()
            let ch = RecordingHTTPChannel()
            let ctx = ChannelHandlerContext(channel: ch)
            let handler = GuestHyperTextHandler(
                hub: APIEventHub(),
                fileIO: NonBlockingFileIO(),
                isPeerWriteClosed: { false },
                peerPollInterval: .milliseconds(20),
            )
            let done = DispatchSemaphore(value: 0)
            ch.onReply = { count in
                if count >= 2 { done.signal() }
            }
            let slowBody = Array(#"{"method":"slow","params":{"ms":100},"id":1}"#.utf8)
            let fastBody = Array(#"{"method":"fast","id":2}"#.utf8)
            ch.loop.sync {
                sendRequest(handler, context: ctx, method: .POST, uri: "/v1/rpc", headers: jsonHeaders, body: slowBody, keepAlive: true)
                sendRequest(handler, context: ctx, method: .POST, uri: "/v1/rpc", headers: jsonHeaders, body: fastBody, keepAlive: true)
                handler.userInboundEventTriggered(context: ctx, event: ChannelEvent.inputClosed)
            }
            precondition(done.wait(timeout: .now() + 2.0) == .success, "half-closed pipelined client missed replies")
            let replies = ch.replies
            precondition(replies.count == 2)
            precondition(replies[0].body.contains("\"id\":1") && replies[0].connection == "keep-alive")
            precondition(replies[1].body.contains("\"id\":2") && replies[1].connection == "close")
            ch.loop.sync { handler.channelInactive(context: ctx) }
        }
    }

    private static func halfCloseDuringDrainingCloseReplyDoesNotTruncate() {
        testState.reset()
        let ch = RecordingHTTPChannel()
        let ctx = ChannelHandlerContext(channel: ch)
        let handler = GuestHyperTextHandler(
            hub: APIEventHub(),
            fileIO: NonBlockingFileIO(),
            isPeerWriteClosed: { false },
            peerPollInterval: .milliseconds(20),
        )
        let done = DispatchSemaphore(value: 0)
        ch.onReply = { count in
            if count >= 1 { done.signal() }
        }
        // Connection: close response queued before SHUT_WR arrives must not be aborted
        // by close(mode: .all) while the peer is still reading it.
        ch.loop.sync {
            sendRequest(handler, context: ctx, method: .GET, uri: "/v1/clipboard/image", keepAlive: false)
        }
        precondition(done.wait(timeout: .now() + 1.0) == .success)
        ch.loop.sync {
            handler.userInboundEventTriggered(context: ctx, event: ChannelEvent.inputClosed)
        }
        precondition(!ch.closed && ch.isActive, "write-only half-close while draining Connection: close reply must not force-close")
        ch.loop.sync { handler.channelInactive(context: ctx) }
    }

    private static func halfCloseOnIdleConnectionClosesImmediately() {
        let ch = RecordingHTTPChannel()
        let ctx = ChannelHandlerContext(channel: ch)
        let handler = GuestHyperTextHandler(
            hub: APIEventHub(),
            fileIO: NonBlockingFileIO(),
            isPeerWriteClosed: { false },
        )
        ch.loop.sync {
            handler.userInboundEventTriggered(context: ctx, event: ChannelEvent.inputClosed)
        }
        precondition(ch.closed, "idle connection must close immediately on inputClosed")
    }

    private static func fullDisconnectCancelsInFlightRequestImmediately() {
        testState.reset()
        let ch = RecordingHTTPChannel()
        let ctx = ChannelHandlerContext(channel: ch)
        let handler = GuestHyperTextHandler(
            hub: APIEventHub(),
            fileIO: NonBlockingFileIO(),
            isPeerWriteClosed: { true },
        )
        let slowBody = Array(#"{"method":"slow","params":{"ms":4000},"id":1}"#.utf8)
        let jsonHeaders = [("Content-Type", "application/json")]
        let start = ProcessInfo.processInfo.systemUptime
        ch.loop.sync {
            sendRequest(handler, context: ctx, method: .POST, uri: "/v1/rpc", headers: jsonHeaders, body: slowBody)
        }
        Thread.sleep(forTimeInterval: 0.05)
        ch.loop.sync {
            handler.userInboundEventTriggered(context: ctx, event: ChannelEvent.inputClosed)
        }
        precondition(ch.closed && !ch.isActive, "full disconnect must close channel immediately")

        let deadline = ProcessInfo.processInfo.systemUptime + 1.0
        while ProcessInfo.processInfo.systemUptime < deadline {
            if testState.lock.withLock({ testState.rpcCancelled }) { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        precondition(testState.lock.withLock { testState.rpcCancelled }, "full disconnect must cancel in-flight RPC")
        precondition(elapsed < 1.0, "full disconnect cancellation took too long: \(elapsed)s")
        precondition(ch.replies.isEmpty, "cancelled RPC must not emit a reply")
    }

    private static func halfCloseFollowedByPeerAbortCancelsInFlightRequest() {
        testState.reset()
        let peerWriteClosed = AtomicState()
        let ch = RecordingHTTPChannel()
        let ctx = ChannelHandlerContext(channel: ch)
        let handler = GuestHyperTextHandler(
            hub: APIEventHub(),
            fileIO: NonBlockingFileIO(),
            isPeerWriteClosed: { peerWriteClosed.flag },
            peerPollInterval: .milliseconds(20),
        )
        let closedSem = DispatchSemaphore(value: 0)
        ch.onClose = { closedSem.signal() }

        let slowBody = Array(#"{"method":"slow","params":{"ms":4000},"id":1}"#.utf8)
        let jsonHeaders = [("Content-Type", "application/json")]
        ch.loop.sync {
            sendRequest(handler, context: ctx, method: .POST, uri: "/v1/rpc", headers: jsonHeaders, body: slowBody)
            handler.userInboundEventTriggered(context: ctx, event: ChannelEvent.inputClosed)
        }
        Thread.sleep(forTimeInterval: 0.06)
        precondition(ch.isActive && !ch.closed, "half-closed client must stay active before abort")

        // Peer aborts while slow request is still running.
        peerWriteClosed.flag = true
        precondition(closedSem.wait(timeout: .now() + 1.0) == .success, "peer abort after half-close must close channel")

        let deadline = ProcessInfo.processInfo.systemUptime + 1.0
        while ProcessInfo.processInfo.systemUptime < deadline {
            if testState.lock.withLock({ testState.rpcCancelled }) { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        precondition(testState.lock.withLock { testState.rpcCancelled }, "aborted half-closed RPC must cancel promptly")
        precondition(ch.replies.isEmpty, "aborted half-closed RPC must not emit a reply")
    }
}
