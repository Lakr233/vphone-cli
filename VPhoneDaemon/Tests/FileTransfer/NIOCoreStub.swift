import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

private func closeDescriptor(_ descriptor: CInt) {
    _ = close(descriptor)
}

public struct ByteBuffer: Sendable, Equatable {
    public var bytes: [UInt8]

    public init(bytes: [UInt8] = []) {
        self.bytes = bytes
    }

    public var readableBytes: Int {
        bytes.count
    }
}

public struct ByteBufferAllocator: Sendable {
    public init() {}
}

public enum IOData: Sendable, Equatable {
    case byteBuffer(ByteBuffer)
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

    internal func _resolve(_ value: Result<Value, any Error>) {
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

    public func flatMap<NewValue: Sendable>(
        _ callback: @escaping @Sendable (Value) -> EventLoopFuture<NewValue>
    ) -> EventLoopFuture<NewValue> {
        let promise = EventLoopPromise<NewValue>()
        whenComplete { outcome in
            switch outcome {
            case let .success(value):
                callback(value).whenComplete { next in
                    switch next {
                    case let .success(nextValue):
                        promise.succeed(nextValue)
                    case let .failure(error):
                        promise.fail(error)
                    }
                }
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
            closeDescriptor(descriptor)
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
