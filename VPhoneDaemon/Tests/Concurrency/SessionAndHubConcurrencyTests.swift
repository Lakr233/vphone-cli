import Darwin
import Foundation
import IcliKit
import IcliSystem
import NIOCore
import NIOWebSocket
import VphonedNative

enum GuestAPI {
    static let queue = DispatchQueue(label: "vphoned.tests.ws.queue")
    private static let lock = NSLock()
    private nonisolated(unsafe) static var _executeCount = 0

    static var executeCount: Int {
        get { lock.withLock { _executeCount } }
        set { lock.withLock { _executeCount = newValue } }
    }

    static func execute(method: String, params _: [String: Any]) throws -> [String: Any] {
        executeCount += 1
        return ["ok": true, "method": method]
    }

    static func jailbreakInfo() -> [String: Any] { [:] }
}

private enum SimulatedWriteError: Error, Sendable {
    case overflow
}

private final class InlineEventLoop: EventLoop, @unchecked Sendable {
    var inEventLoop: Bool { true }
    func execute(_ task: @escaping @Sendable () -> Void) { task() }
    func scheduleTask<T: Sendable>(in _: TimeAmount, _ task: @escaping @Sendable () throws -> T) -> Scheduled<T> { Scheduled() }
    func makeSucceededFuture<T: Sendable>(_ value: T) -> EventLoopFuture<T> { EventLoopFuture(result: .success(value)) }
    func makeFailedFuture<T: Sendable>(_ error: any Error) -> EventLoopFuture<T> { EventLoopFuture(result: .failure(error)) }
    func makePromise<T: Sendable>(of _: T.Type) -> EventLoopPromise<T> { EventLoopPromise<T>() }
}

private final class StubChannel: Channel, @unchecked Sendable {
    let allocator = ByteBufferAllocator()
    let eventLoop: EventLoop = InlineEventLoop()
    let closeFuture = EventLoopFuture<Void>()
    private let lock = NSLock()
    private var _isActive = true
    private var _failWrites = false
    private var _stallBinaryWrites = false
    private var _closed = false
    private var _textWrites = 0
    private var _binaryWrites = 0

    var isActive: Bool {
        get { lock.withLock { _isActive } }
        set { lock.withLock { _isActive = newValue } }
    }

    var failWrites: Bool {
        get { lock.withLock { _failWrites } }
        set { lock.withLock { _failWrites = newValue } }
    }

    var stallBinaryWrites: Bool {
        get { lock.withLock { _stallBinaryWrites } }
        set { lock.withLock { _stallBinaryWrites = newValue } }
    }

    var closed: Bool { lock.withLock { _closed } }
    var textWrites: Int { lock.withLock { _textWrites } }
    var binaryWrites: Int { lock.withLock { _binaryWrites } }

    func write<T: Sendable>(_: T, promise: EventLoopPromise<Void>?) { promise?.succeed(()) }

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
        if let frame = data as? WebSocketFrame {
            if frame.opcode == .text {
                lock.withLock { _textWrites += 1 }
            } else if frame.opcode == .binary {
                let stall = lock.withLock {
                    _binaryWrites += 1
                    return _stallBinaryWrites
                }
                if stall {
                    return EventLoopPromise<Void>().futureResult
                }
            }
        }
        return failWrites
            ? eventLoop.makeFailedFuture(SimulatedWriteError.overflow)
            : eventLoop.makeSucceededFuture(())
    }

    func setOption<Option: ChannelOption>(_: Option, value _: Option.Value) -> EventLoopFuture<Void> {
        eventLoop.makeSucceededFuture(())
    }

    func close(promise: EventLoopPromise<Void>?) {
        lock.withLock {
            _closed = true
            _isActive = false
        }
        promise?.succeed(())
    }
}

@main
enum SessionAndHubConcurrencyTests {
    static func main() throws {
        try guestTurnHonorsTimeoutAndDisconnect()
        eventHubEvictsFailedSubscriberWhileKeepingHealthyOnes()
        disconnectedWebSocketJobSkipsExecution()
        stalledShellSessionClosesOnForwardTimeout()
        print("session, event hub, and request cancellation tests passed")
    }

    private static func guestTurnHonorsTimeoutAndDisconnect() throws {
        let turn = GuestTurn()
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let holderDone = DispatchSemaphore(value: 0)

        DispatchQueue.global().async {
            _ = try? turn.run(timeout: 2, busyMessage: "busy", goneMessage: "gone") {
                held.signal()
                release.wait()
            }
            holderDone.signal()
        }
        held.wait()

        // 1) Timeout returns GuestAPIError.busy
        do {
            _ = try turn.run(timeout: 0.12, busyMessage: "busy now", goneMessage: "gone") { 1 }
            preconditionFailure("expected busy error on timeout")
        } catch let error as GuestAPIError {
            precondition(error.code == "busy", "expected code busy, got \(error.code)")
        }

        // 2) Client disconnecting while waiting aborts promptly without executing body
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var cancelled: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let flag = Flag()
        let bodyRan = Flag()
        let start = ProcessInfo.processInfo.systemUptime
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
            flag.cancelled = true
        }
        do {
            _ = try GuestRequestContext.withCancellation({ flag.cancelled }) {
                try turn.run(timeout: 5, busyMessage: "busy", goneMessage: "client gone") {
                    bodyRan.cancelled = true
                    return 1
                }
            }
            preconditionFailure("expected cancellation error when waiting client disconnects")
        } catch let error as GuestAPIError {
            precondition(error.code == "invalid_operation" && error.description == "client gone")
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        precondition(!bodyRan.cancelled, "cancelled waiter must never execute body")
        precondition(elapsed < 1.0, "cancelled waiter took too long: \(elapsed)s")
        precondition(!GuestRequestContext.isCancelled, "thread-local context must be restored")

        release.signal()
        holderDone.wait()
    }

    private static func eventHubEvictsFailedSubscriberWhileKeepingHealthyOnes() {
        let hub = APIEventHub()
        let slow = StubChannel()
        slow.failWrites = true
        let healthy = StubChannel()
        hub.add(slow)
        hub.add(healthy)

        hub.broadcast(name: "device.state", data: ["tick": 1])
        precondition(slow.closed, "failed slow subscriber channel must be closed")
        precondition(hub.hasSubscribers, "healthy subscriber must remain registered")
        precondition(healthy.textWrites == 1, "healthy subscriber must receive broadcast")

        hub.broadcast(name: "device.state", data: ["tick": 2])
        precondition(healthy.textWrites == 2, "healthy subscriber must keep receiving broadcasts")
        precondition(slow.textWrites == 1, "evicted subscriber must receive no further broadcasts")
    }

    private static func disconnectedWebSocketJobSkipsExecution() {
        GuestAPI.executeCount = 0
        let hub = APIEventHub()
        let handler = GuestWebSocketHandler(hub: hub)
        let channel = StubChannel()
        let context = ChannelHandlerContext(channel: channel)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        GuestAPI.queue.async {
            entered.signal()
            release.wait()
        }
        entered.wait()

        let frame = WebSocketFrame(
            fin: true,
            opcode: .text,
            data: ByteBuffer(bytes: Array(#"{"method":"device.info","id":1}"#.utf8)),
        )
        handler.channelRead(context: context, data: NIOAny(frame))
        channel.isActive = false
        handler.channelInactive(context: context)

        release.signal()
        GuestAPI.queue.sync {}
        precondition(GuestAPI.executeCount == 0, "disconnected queued WebSocket job must not execute")
    }

    private static func stalledShellSessionClosesOnForwardTimeout() {
        var fds: [Int32] = [-1, -1]
        precondition(pipe(&fds) == 0)
        ShellNativeStub.readFD = fds[0]
        ShellNativeStub.closedSession = DispatchSemaphore(value: 0)

        let channel = StubChannel()
        channel.stallBinaryWrites = true
        let context = ChannelHandlerContext(channel: channel)
        let handler = GuestShellSessionHandler(
            request: .init(program: "repl", columns: 80, rows: 24),
            forwardTimeout: 0.15,
        )
        handler.handlerAdded(context: context)

        let chunk1 = Array("chunk-1\n".utf8)
        let chunk2 = Array("chunk-2\n".utf8)
        _ = Darwin.write(fds[1], chunk1, chunk1.count)
        Thread.sleep(forTimeInterval: 0.05)
        _ = Darwin.write(fds[1], chunk2, chunk2.count)

        let finished = ShellNativeStub.closedSession.wait(timeout: .now() + 2.0)
        Darwin.close(fds[1])
        precondition(finished == .success, "stalled shell session must reap and release its slot on timeout")
        precondition(channel.closed, "stalled shell channel must be closed on timeout")
        precondition(channel.binaryWrites == 1, "stalled shell must stop forwarding after timeout (got \(channel.binaryWrites))")
    }
}
