import Darwin
import Foundation

public struct ByteBuffer: Sendable, Equatable {
    public private(set) var storage: [UInt8]
    public private(set) var readerIndex: Int

    public init(bytes: [UInt8] = [], readerIndex: Int = 0) {
        storage = bytes
        self.readerIndex = readerIndex
    }

    public var readableBytes: Int {
        storage.count - readerIndex
    }

    public var readableSlice: [UInt8] {
        Array(storage[readerIndex ..< storage.count])
    }

    public mutating func writeBytes<S: Sequence>(_ bytes: S) where S.Element == UInt8 {
        storage.append(contentsOf: bytes)
    }

    public mutating func writeBuffer(_ buffer: inout ByteBuffer) {
        if buffer.readableBytes > 0 {
            storage.append(contentsOf: buffer.storage[buffer.readerIndex ..< buffer.storage.count])
            buffer.readerIndex = buffer.storage.count
        }
    }

    public mutating func readSlice(length: Int) -> ByteBuffer? {
        guard length >= 0, length <= readableBytes else { return nil }
        let slice = Array(storage[readerIndex ..< (readerIndex + length)])
        readerIndex += length
        return ByteBuffer(bytes: slice)
    }

    public static func == (lhs: ByteBuffer, rhs: ByteBuffer) -> Bool {
        lhs.readableSlice == rhs.readableSlice
    }
}

public struct ByteBufferAllocator: Sendable {
    public init() {}

    public func buffer(capacity: Int) -> ByteBuffer {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(max(0, capacity))
        return ByteBuffer(bytes: bytes)
    }
}

public final class NIOFileHandle: @unchecked Sendable {
    private let lock = NSLock()
    public let descriptor: CInt
    private var _isOpen = true

    public var isOpen: Bool {
        lock.withLock { _isOpen }
    }

    public init(_deprecatedTakingOwnershipOfDescriptor descriptor: CInt) {
        self.descriptor = descriptor
    }

    public func close() throws {
        let shouldClose = lock.withLock {
            let openNow = _isOpen
            _isOpen = false
            return openNow
        }
        if shouldClose {
            _ = Darwin.close(descriptor)
        }
    }
}

public struct FileRegion: Sendable {
    public let fileHandle: NIOFileHandle
    public let readableBytes: Int

    public init(fileHandle: NIOFileHandle) throws {
        var statBuffer = stat()
        guard fstat(fileHandle.descriptor, &statBuffer) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        self.fileHandle = fileHandle
        readableBytes = Int(statBuffer.st_size)
    }
}

public enum IOData: Sendable {
    case byteBuffer(ByteBuffer)
    case fileRegion(FileRegion)
}

public struct NIOAny {
    fileprivate let value: Any

    public init(_ value: Any) {
        self.value = value
    }

    public func forceAs<T>(type _: T.Type = T.self) -> T {
        value as! T
    }
}

public enum CloseMode: Sendable, Equatable {
    case input
    case output
    case all
}

public enum ChannelError: Error, Sendable, Equatable {
    case ioOnClosedChannel
    case outputClosed
    case eof
}

public protocol ChannelOption: Sendable {
    associatedtype Value: Sendable
}

public enum ChannelOptions {
    public struct AutoReadOption: ChannelOption {
        public typealias Value = Bool
        public init() {}
    }

    public static let autoRead = AutoReadOption()
}

public final class EventLoopPromise<Value: Sendable>: @unchecked Sendable {
    public let futureResult: EventLoopFuture<Value>

    public init() {
        futureResult = EventLoopFuture<Value>()
    }

    public func succeed(_ value: Value) {
        futureResult._resolve(.success(value))
    }

    public func fail(_ error: any Error) {
        futureResult._resolve(.failure(error))
    }
}

public final class EventLoopFuture<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, any Error>?
    private var callbacks: [@Sendable (Result<Value, any Error>) -> Void] = []

    public init() {}

    public init(result: Result<Value, any Error>) {
        self.result = result
    }

    func _resolve(_ value: Result<Value, any Error>) {
        let pending: [@Sendable (Result<Value, any Error>) -> Void]
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        result = value
        pending = callbacks
        callbacks.removeAll()
        lock.unlock()
        for callback in pending {
            callback(value)
        }
    }

    public func whenComplete(_ callback: @escaping @Sendable (Result<Value, any Error>) -> Void) {
        let existing: Result<Value, any Error>?
        lock.lock()
        existing = result
        if existing == nil {
            callbacks.append(callback)
        }
        lock.unlock()
        if let existing {
            callback(existing)
        }
    }

    public func cascade(to promise: EventLoopPromise<Value>?) {
        guard let promise else { return }
        whenComplete { result in
            switch result {
            case let .success(value):
                promise.succeed(value)
            case let .failure(error):
                promise.fail(error)
            }
        }
    }

    public func flatMap<NewValue: Sendable>(
        _ callback: @escaping @Sendable (Value) -> EventLoopFuture<NewValue>,
    ) -> EventLoopFuture<NewValue> {
        let promise = EventLoopPromise<NewValue>()
        whenComplete { outcome in
            switch outcome {
            case let .success(value):
                callback(value).cascade(to: promise)
            case let .failure(error):
                promise.fail(error)
            }
        }
        return promise.futureResult
    }
}

public protocol EventLoop: AnyObject, Sendable {
    func makeSucceededFuture<T: Sendable>(_ value: T) -> EventLoopFuture<T>
    func makeFailedFuture<T: Sendable>(_ error: any Error) -> EventLoopFuture<T>
    func makePromise<T: Sendable>(of type: T.Type) -> EventLoopPromise<T>
}

public protocol Channel: AnyObject, Sendable {
    var allocator: ByteBufferAllocator { get }
    var eventLoop: EventLoop { get }
    var isActive: Bool { get }

    func write<T: Sendable>(_ data: T, promise: EventLoopPromise<Void>?)
    @discardableResult
    func writeAndFlush<T: Sendable>(_ data: T) -> EventLoopFuture<Void>
    func setOption<Option: ChannelOption>(_ option: Option, value: Option.Value) -> EventLoopFuture<Void>
    func close(promise: EventLoopPromise<Void>?)
}

open class ChannelHandlerContext {
    public let channel: Channel
    public var eventLoop: EventLoop { channel.eventLoop }

    public init(channel: Channel) {
        self.channel = channel
    }

    open func write(_ data: NIOAny, promise: EventLoopPromise<Void>?) {}
    open func flush() {}
    open func close(mode: CloseMode, promise: EventLoopPromise<Void>?) {}
    open func fireChannelInactive() {}
}

public protocol ChannelHandler: AnyObject {
    func handlerAdded(context: ChannelHandlerContext)
    func handlerRemoved(context: ChannelHandlerContext)
}

public extension ChannelHandler {
    func handlerAdded(context _: ChannelHandlerContext) {}
    func handlerRemoved(context _: ChannelHandlerContext) {}
}

public protocol ChannelInboundHandler: ChannelHandler {
    associatedtype InboundIn
    associatedtype InboundOut = Never

    func channelInactive(context: ChannelHandlerContext)
}

public extension ChannelInboundHandler {
    func channelInactive(context: ChannelHandlerContext) {
        context.fireChannelInactive()
    }
}

public protocol ChannelOutboundHandler: ChannelHandler {
    associatedtype OutboundIn
    associatedtype OutboundOut = Never

    func unwrapOutboundIn(_ value: NIOAny) -> OutboundIn
    func wrapOutboundOut(_ value: OutboundOut) -> NIOAny
    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?)
    func flush(context: ChannelHandlerContext)
    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?)
}

public extension ChannelOutboundHandler {
    func unwrapOutboundIn(_ value: NIOAny) -> OutboundIn {
        value.forceAs()
    }

    func wrapOutboundOut(_ value: OutboundOut) -> NIOAny {
        NIOAny(value)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        context.write(data, promise: promise)
    }

    func flush(context: ChannelHandlerContext) {
        context.flush()
    }

    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        context.close(mode: mode, promise: promise)
    }
}

public typealias ChannelDuplexHandler = ChannelInboundHandler & ChannelOutboundHandler
