#!/bin/zsh
set -euo pipefail

# Runs host-side concurrency, backpressure, cancellation, and staging tests for
# vphoned without needing a guest VM.

daemon="${0:a:h:h}"
root="${daemon:h}"
tests="$daemon/Tests/Concurrency"
icli="$root/.build/XcodeBundle/SourcePackages/checkouts/icli"
while (( $# )); do
    case "$1" in
        --icli) icli=$2; shift 2 ;;
        *) print -u2 "Unknown option: $1"; exit 2 ;;
    esac
done
icli=${icli:A}

temporary="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/vphone-concurrency-tests.XXXXXX")"
trap '/bin/rm -rf "$temporary"' EXIT

compiler=("${SWIFTC:-swiftc}")
cc=("${CC:-clang}")
if [[ -x /usr/bin/xcrun ]]; then
    compiler=(/usr/bin/xcrun --sdk macosx swiftc)
    cc=(/usr/bin/xcrun --sdk macosx clang)
fi

# 1. GuestVsockWriteLimiter backpressure & prefix compaction
d1="$temporary/limiter"
mkdir -p "$d1"
flags1=(-swift-version 6 -warnings-as-errors -module-cache-path "$d1/modules" -I "$d1" -L "$d1")
"${compiler[@]}" "${flags1[@]}" -emit-library -emit-module -module-name NIOCore \
    "$daemon/Tests/VsockWrite/NIOCoreStub.swift" -o "$d1/libNIOCore.dylib"
"${compiler[@]}" "${flags1[@]}" -parse-as-library -lNIOCore -Xlinker -rpath -Xlinker "$d1" \
    "$daemon/Daemon/GuestVsockWriteLimiter.swift" \
    "$tests/LimiterConcurrencyTests.swift" \
    -o "$d1/limiter-tests"
"$d1/limiter-tests"

# 2. GuestTurn, APIEventHub eviction, disconnected WebSocketJob, GuestShellSessionHandler timeout
d2="$temporary/session"
mkdir -p "$d2"
cat > "$d2/NIOCoreStub.swift" <<'EOF'
import Foundation
public enum Endianness: Sendable { case big, little }
public struct TimeAmount: Sendable { public static func seconds(_: Int64) -> TimeAmount { TimeAmount() } }
public final class Scheduled<T: Sendable>: @unchecked Sendable { public init() {}; public func cancel() {} }
public struct ByteBuffer: Sendable, Equatable {
    public var storage: [UInt8]
    public var readerIndex: Int
    public init(bytes: [UInt8] = [], readerIndex: Int = 0) { storage = bytes; self.readerIndex = readerIndex }
    public var readableBytes: Int { storage.count - readerIndex }
    public mutating func writeBytes<S: Sequence>(_ bytes: S) where S.Element == UInt8 { storage.append(contentsOf: bytes) }
    public mutating func writeInteger<T: FixedWidthInteger>(_ value: T, endianness: Endianness = .big) {
        let encoded = endianness == .big ? value.bigEndian : value.littleEndian
        withUnsafeBytes(of: encoded) { storage.append(contentsOf: $0) }
    }
    public mutating func readBytes(length: Int) -> [UInt8]? {
        guard length >= 0, length <= readableBytes else { return nil }
        let slice = Array(storage[readerIndex ..< (readerIndex + length)])
        readerIndex += length
        return slice
    }
    public mutating func readString(length: Int) -> String? {
        readBytes(length: length).map { String(decoding: $0, as: UTF8.self) }
    }
}
public struct ByteBufferAllocator: Sendable {
    public init() {}
    public func buffer(capacity: Int) -> ByteBuffer {
        var bytes: [UInt8] = []; bytes.reserveCapacity(max(0, capacity)); return ByteBuffer(bytes: bytes)
    }
}
public struct NIOAny {
    fileprivate let value: Any
    public init(_ value: Any) { self.value = value }
    public func forceAs<T>(type _: T.Type = T.self) -> T { value as! T }
}
public protocol ChannelOption: Sendable { associatedtype Value: Sendable }
public enum ChannelOptions {
    public struct AutoReadOption: ChannelOption { public typealias Value = Bool; public init() {} }
    public static let autoRead = AutoReadOption()
}
public final class EventLoopPromise<Value: Sendable>: @unchecked Sendable {
    public let futureResult = EventLoopFuture<Value>()
    public init() {}
    public func succeed(_ value: Value) { futureResult._resolve(.success(value)) }
    public func fail(_ error: any Error) { futureResult._resolve(.failure(error)) }
}
public final class EventLoopFuture<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, any Error>?
    private var callbacks: [@Sendable (Result<Value, any Error>) -> Void] = []
    public init() {}
    public init(result: Result<Value, any Error>) { self.result = result }
    func _resolve(_ value: Result<Value, any Error>) {
        let pending: [@Sendable (Result<Value, any Error>) -> Void]
        lock.lock(); guard result == nil else { lock.unlock(); return }
        result = value; pending = callbacks; callbacks.removeAll(); lock.unlock()
        for callback in pending { callback(value) }
    }
    public func whenComplete(_ callback: @escaping @Sendable (Result<Value, any Error>) -> Void) {
        let existing: Result<Value, any Error>?
        lock.lock(); existing = result; if existing == nil { callbacks.append(callback) }; lock.unlock()
        if let existing { callback(existing) }
    }
}
public protocol EventLoop: AnyObject, Sendable {
    var inEventLoop: Bool { get }
    func execute(_ task: @escaping @Sendable () -> Void)
    func scheduleTask<T: Sendable>(in delay: TimeAmount, _ task: @escaping @Sendable () throws -> T) -> Scheduled<T>
    func makeSucceededFuture<T: Sendable>(_ value: T) -> EventLoopFuture<T>
    func makeFailedFuture<T: Sendable>(_ error: any Error) -> EventLoopFuture<T>
    func makePromise<T: Sendable>(of type: T.Type) -> EventLoopPromise<T>
}
public protocol Channel: AnyObject, Sendable {
    var allocator: ByteBufferAllocator { get }
    var eventLoop: EventLoop { get }
    var closeFuture: EventLoopFuture<Void> { get }
    var isActive: Bool { get }
    func write<T: Sendable>(_ data: T, promise: EventLoopPromise<Void>?)
    func writeAndFlush<T: Sendable>(_ data: T, promise: EventLoopPromise<Void>?)
    @discardableResult func writeAndFlush<T: Sendable>(_ data: T) -> EventLoopFuture<Void>
    func setOption<Option: ChannelOption>(_ option: Option, value: Option.Value) -> EventLoopFuture<Void>
    func close(promise: EventLoopPromise<Void>?)
}
open class ChannelHandlerContext {
    public let channel: Channel
    public var eventLoop: EventLoop { channel.eventLoop }
    public init(channel: Channel) { self.channel = channel }
    open func writeAndFlush(_: NIOAny, promise: EventLoopPromise<Void>?) { promise?.succeed(()) }
    @discardableResult open func writeAndFlush(_: NIOAny) -> EventLoopFuture<Void> { eventLoop.makeSucceededFuture(()) }
    open func fireChannelInactive() {}
    open func close(promise: EventLoopPromise<Void>?) { channel.close(promise: promise) }
}
public protocol ChannelHandler: AnyObject { func handlerAdded(context: ChannelHandlerContext) }
public extension ChannelHandler { func handlerAdded(context _: ChannelHandlerContext) {} }
public protocol ChannelInboundHandler: ChannelHandler {
    associatedtype InboundIn; associatedtype OutboundOut = Never
    func unwrapInboundIn(_ value: NIOAny) -> InboundIn
    func wrapOutboundOut(_ value: OutboundOut) -> NIOAny
    func channelRead(context: ChannelHandlerContext, data: NIOAny)
    func channelInactive(context: ChannelHandlerContext)
    func errorCaught(context: ChannelHandlerContext, error: Error)
}
public extension ChannelInboundHandler {
    func unwrapInboundIn(_ value: NIOAny) -> InboundIn { value.forceAs() }
    func wrapOutboundOut(_ value: OutboundOut) -> NIOAny { NIOAny(value) }
}
EOF
cat > "$d2/NIOWebSocketStub.swift" <<'EOF'
import NIOCore
public enum WebSocketOpcode: Sendable, Equatable { case text, binary, ping, pong, connectionClose, continuation }
public struct WebSocketFrame: Sendable {
    public let fin: Bool
    public let opcode: WebSocketOpcode
    public let unmaskedData: ByteBuffer
    public init(fin: Bool, opcode: WebSocketOpcode, data: ByteBuffer) {
        self.fin = fin; self.opcode = opcode; self.unmaskedData = data
    }
}
EOF
cat > "$d2/IcliSystemStub.swift" <<'EOF'
public enum IcliError: Error, @unchecked Sendable {
    case failed(String)
    case commandFailed([String: Any])
    public var code: String { "failed" }
    public var message: String { "failed" }
}
EOF
cat > "$d2/IcliKitStub.swift" <<'EOF'
public func probeAvailable() -> Bool { true }
EOF
cat > "$d2/VphonedNativeStub.swift" <<'EOF'
import Darwin
import Foundation
public enum ShellNativeStub {
    nonisolated(unsafe) public static var readFD: Int32 = -1
    nonisolated(unsafe) public static var closedSession = DispatchSemaphore(value: 0)
}
public func vp_session_open(_: UnsafePointer<CChar>?, _: Int32, _: Int32, _ pid: UnsafeMutablePointer<pid_t>) -> Int32 {
    pid.pointee = 99999
    return ShellNativeStub.readFD
}
public func vp_session_resize(_: Int32, _: Int32, _: Int32) {}
public func vp_session_close(_ fd: Int32, _: pid_t, _: Int32) -> Int32 {
    if fd >= 0 { Darwin.close(fd) }
    ShellNativeStub.closedSession.signal()
    return 0
}
EOF
flags2=(-swift-version 6 -warnings-as-errors -module-cache-path "$d2/modules" -I "$d2" -L "$d2")
"${compiler[@]}" "${flags2[@]}" -emit-library -emit-module -module-name NIOCore "$d2/NIOCoreStub.swift" -o "$d2/libNIOCore.dylib"
"${compiler[@]}" "${flags2[@]}" -emit-library -emit-module -module-name NIOWebSocket -lNIOCore "$d2/NIOWebSocketStub.swift" -o "$d2/libNIOWebSocket.dylib"
"${compiler[@]}" "${flags2[@]}" -emit-library -emit-module -module-name IcliSystem "$d2/IcliSystemStub.swift" -o "$d2/libIcliSystem.dylib"
"${compiler[@]}" "${flags2[@]}" -emit-library -emit-module -module-name IcliKit "$d2/IcliKitStub.swift" -o "$d2/libIcliKit.dylib"
"${compiler[@]}" "${flags2[@]}" -emit-library -emit-module -module-name VphonedNative "$d2/VphonedNativeStub.swift" -o "$d2/libVphonedNative.dylib"
"${compiler[@]}" "${flags2[@]}" -parse-as-library -lNIOCore -lNIOWebSocket -lIcliSystem -lIcliKit -lVphonedNative -Xlinker -rpath -Xlinker "$d2" \
    "$daemon/Daemon/GuestMethodSpec.swift" "$daemon/Daemon/GuestPaging.swift" \
    "$daemon/Daemon/GuestBootstrapProgram.swift" "$daemon/Daemon/APIWire.swift" \
    "$daemon/Daemon/GuestWebSocketHandler.swift" "$daemon/Daemon/GuestShellSessionHandler.swift" \
    "$tests/SessionAndHubConcurrencyTests.swift" \
    -o "$d2/session-hub-tests"
"$d2/session-hub-tests"

# 3. ui.wait lock release, ui.ocr off interfaceLock, input.type vs screen.unlock serialization & disconnect stop
d3="$temporary/ui"
mkdir -p "$d3"
print -r -- "module IcliPrivate { header \"$icli/Sources/IcliPrivate/include/IcliInterfaceGeometry.h\" export * }" > "$d3/module.modulemap"
"${cc[@]}" -std=c11 -fPIC -Wall -Wextra -Werror -I"$icli/Sources/IcliPrivate/include" -c "$icli/Sources/IcliPrivate/InterfaceGeometry.c" -o "$d3/geometry.o"
print -r -- 'import Foundation' > "$d3/Selectors.swift"
/usr/bin/sed -n '/^public struct ElementSelector {/,/^}/p' "$icli/Sources/IcliKit/Input/Screen.swift" >> "$d3/Selectors.swift"
/usr/bin/sed -n '/^func ensure(/,/^}/p' "$icli/Sources/IcliKit/Internal.swift" >> "$d3/Selectors.swift"
cat > "$d3/ConcurrencyIcliExtra.swift" <<'EOF'
import Foundation
public final class ConcurrencyInputState: @unchecked Sendable {
    public static let shared = ConcurrencyInputState()
    private let lock = NSLock()
    private var _isLocked = false
    private var _hasPasscode = false
    private var _onTypeChar: (@Sendable (Character) -> Void)?
    private var _onHidPress: (@Sendable (Int, Int) -> Void)?
    public var isLocked: Bool {
        get { lock.withLock { _isLocked } }
        set { lock.withLock { _isLocked = newValue } }
    }
    public var hasPasscode: Bool {
        get { lock.withLock { _hasPasscode } }
        set { lock.withLock { _hasPasscode = newValue } }
    }
    public var onTypeChar: (@Sendable (Character) -> Void)? {
        get { lock.withLock { _onTypeChar } }
        set { lock.withLock { _onTypeChar = newValue } }
    }
    public var onHidPress: (@Sendable (Int, Int) -> Void)? {
        get { lock.withLock { _onHidPress } }
        set { lock.withLock { _onHidPress = newValue } }
    }
}
public func lockState() -> [String: Any] { ["locked": ConcurrencyInputState.shared.isLocked, "screen_off": false] }
public func hidPress(page: Int, usage: Int) throws -> [String: Any] {
    ConcurrencyInputState.shared.onHidPress?(page, usage)
    return ["page": page, "usage": usage]
}
EOF
cat > "$d3/ConcurrencyNativeExtra.swift" <<'EOF'
public func vp_screen_undim() -> Int32 { 0 }
public func vp_tap_to_wake_start(_: @escaping @convention(c) () -> Void) {}
EOF
/usr/bin/sed 's/public func typeText(_ text: String, delayMS: Double = 30, stopped: () -> Bool = { false }) throws -> \[String: Any\] { unscoped() }/public func typeText(_ text: String, delayMS: Double = 30, stopped: () -> Bool = { false }) throws -> [String: Any] { var sent = 0; for ch in text { if stopped() { return ["sent": sent, "method": "unicode_hid", "stopped": true] }; ConcurrencyInputState.shared.onTypeChar?(ch); sent += 1 }; return ["sent": sent, "method": "unicode_hid"] }/; s/"locked": PointInputWitness.locked, "screen_off": false/"locked": ConcurrencyInputState.shared.isLocked, "screen_off": false, "passcode_enabled": ConcurrencyInputState.shared.hasPasscode/' \
    "$daemon/Tests/PointGeometry/IcliTestSupport.swift" > "$d3/IcliTestSupportWired.swift"
flags3=(-swift-version 6 -module-cache-path "$d3/modules" -I "$d3" -L "$d3")
"${compiler[@]}" "${flags3[@]}" -emit-library -emit-module -module-name IcliKit \
    "$icli/Sources/IcliKit/Input/InterfaceGeometry.swift" "$d3/IcliTestSupportWired.swift" "$d3/ConcurrencyIcliExtra.swift" \
    "$daemon/Tests/IcliForegroundStub.swift" "$d3/Selectors.swift" "$d3/geometry.o" -o "$d3/libIcliKit.dylib"
"${compiler[@]}" "${flags3[@]}" -emit-library -emit-module -module-name VphonedNative \
    "$daemon/Tests/PointGeometry/NativeTestSupport.swift" "$d3/ConcurrencyNativeExtra.swift" -o "$d3/libVphonedNative.dylib"
"${compiler[@]}" "${flags3[@]}" -parse-as-library -lIcliKit -lVphonedNative -framework Vision -Xlinker -rpath -Xlinker "$d3" \
    "$daemon/Daemon/GuestMethodSpec.swift" "$daemon/Daemon/GuestPaging.swift" "$daemon/Daemon/GuestPointGeometry.swift" \
    "$daemon/Daemon/GuestAPI+PointGeometry.swift" "$daemon/Daemon/GuestAPIInputMethods.swift" \
    "$daemon/Daemon/GuestAPI+Input.swift" "$daemon/Daemon/GuestTextRecognition.swift" \
    "$daemon/Daemon/GuestAPI+SemanticGeometry.swift" "$daemon/Daemon/GuestAPI+Foreground.swift" \
    "$daemon/Daemon/GuestScreenUnlock.swift" "$tests/UIAndInputConcurrencyTests.swift" \
    -o "$d3/ui-input-tests"
"$d3/ui-input-tests"

# 4. System app restore unique .partial-<UUID> staging
d4="$temporary/staging"
mkdir -p "$d4"
print -r -- 'public enum _Stub {}' > "$d4/Empty.swift"
flags4=(-swift-version 6 -warnings-as-errors -module-cache-path "$d4/modules" -I "$d4" -L "$d4")
"${compiler[@]}" "${flags4[@]}" -emit-library -emit-module -module-name IcliKit "$d4/Empty.swift" -o "$d4/libIcliKit.dylib"
"${compiler[@]}" "${flags4[@]}" -emit-library -emit-module -module-name IcliSystem "$d4/Empty.swift" -o "$d4/libIcliSystem.dylib"
"${compiler[@]}" "${flags4[@]}" -emit-library -emit-module -module-name VphonedNative "$d4/Empty.swift" -o "$d4/libVphonedNative.dylib"
"${compiler[@]}" "${flags4[@]}" -parse-as-library -lIcliKit -lIcliSystem -lVphonedNative -Xlinker -rpath -Xlinker "$d4" \
    "$daemon/Daemon/GuestAPI+SystemAppsRestore.swift" "$tests/SystemAppsStagingTests.swift" \
    -o "$d4/staging-tests"
"$d4/staging-tests"

# 5. External display concurrent configure serialization
d5="$temporary/extdisp"
mkdir -p "$d5"
"${cc[@]}" -fobjc-arc -Wall -Wextra -Werror \
    -I"$daemon/Native" -I"$daemon/Native/Include" \
    -framework Foundation -framework CoreGraphics -framework ImageIO \
    "$daemon/Native/vphoned_external_display.m" \
    "$tests/ExternalDisplayConcurrencyTests.m" \
    -o "$d5/extdisp-tests"
"$d5/extdisp-tests"
