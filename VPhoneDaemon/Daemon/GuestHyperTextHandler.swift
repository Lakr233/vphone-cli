import Darwin
import Foundation
import IcliKit
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

final class GuestHyperTextHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    /// Serializes reads and writes against the singleton UIPasteboard.general
    /// across the HTTP event loop threads so concurrent clipboard image
    /// uploads do not race each other's read-back verification.
    private static let clipboardImageLock = NSLock()

    /// Reports whether the peer has closed the receiving side of `fd`
    /// (`SS_CANTSENDMORE`), distinguishing a full disconnect (e.g.
    /// `VSOCK_OP_SHUT(RCV|SEND)`, `VSOCK_OP_RST`, or `AF_UNIX` `close()`)
    /// from a write-only half-close (`SHUT_WR` / `VSOCK_OP_SHUT(SEND)`)
    /// where the peer is still waiting for the HTTP response.
    static func socketWriteEOF(_ fd: Int32) -> Bool {
        guard fd >= 0 else { return true }
        let kq = Darwin.kqueue()
        guard kq >= 0 else { return false }
        defer { Darwin.close(kq) }
        var change = kevent(
            ident: UInt(fd),
            filter: Int16(EVFILT_WRITE),
            flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: 0,
            data: 0,
            udata: nil,
        )
        var event = kevent()
        var timeout = timespec(tv_sec: 0, tv_nsec: 0)
        let count = kevent(kq, &change, 1, &event, 1, &timeout)
        guard count > 0 else { return false }
        return (event.flags & UInt16(EV_EOF | EV_ERROR)) != 0
    }

    private let hub: APIEventHub
    private let fileIO: NonBlockingFileIO
    private let isPeerWriteClosed: @Sendable () -> Bool
    private let peerPollInterval: TimeAmount
    private var currentContext: ChannelHandlerContext?
    private var head: HTTPRequestHead?
    private var body = Data()
    private var exceededLimit = false
    private var upload: GuestFileUpload?
    private var uploadError: (any Error)?
    private var requestInFlight = false
    private var acceptingRequests = true
    private var waitingForPeerClose = false
    private var inputClosed = false
    private var peerClosePoll: Scheduled<Void>?
    private var queuedParts: [HTTPServerRequestPart] = []
    private var queuedHead = 0
    private var queuedBytes = 0
    private var isDrainingQueue = false
    private let maximumJSONBody = 1 << 20
    private let maximumQueuedBytes = 8 << 20

    init(
        hub: APIEventHub,
        fileIO: NonBlockingFileIO,
        isPeerWriteClosed: @escaping @Sendable () -> Bool = { true },
        peerPollInterval: TimeAmount = .milliseconds(100),
    ) {
        self.hub = hub
        self.fileIO = fileIO
        self.isPeerWriteClosed = isPeerWriteClosed
        self.peerPollInterval = peerPollInterval
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        currentContext = context
        let part = unwrapInboundIn(data)
        guard acceptingRequests else { return }
        if requestInFlight || queuedHead < queuedParts.count {
            enqueuePart(part, context: context)
            return
        }
        process(part, context: context)
    }

    private func process(_ part: HTTPServerRequestPart, context: ChannelHandlerContext) {
        switch part {
        case let .head(request):
            head = request
            body.removeAll(keepingCapacity: true)
            exceededLimit = false
            upload = nil
            uploadError = nil
            // Refuse before an upload stages any file in the guest.
            if let refusal = Self.refusal(for: request) {
                head = nil
                acceptingRequests = false
                waitingForPeerClose = true
                dropQueuedParts()
                Self.send(refusal, on: context.channel, keepAlive: false)
                return
            }
            let requestPath = request.uri.split(separator: "?", maxSplits: 1).first
            if request.method == .PUT, requestPath == "/v1/files/content" || requestPath == "/v1/clipboard/image" {
                let isClipboard = requestPath == "/v1/clipboard/image"
                do {
                    upload = try GuestFileUpload(
                        destination: isClipboard
                            ? "/var/root/Library/Caches/vphoned-clipboard-image-\(UUID().uuidString)"
                            : GuestFileTransfer.path(from: request.uri),
                        fileIO: fileIO,
                        channel: context.channel,
                        mode: isClipboard ? 0o600 : Self.uploadMode(from: request.uri),
                        removeAfterCommit: isClipboard,
                        onCommit: isClipboard
                            ? { path in
                                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                                _ = try Self.clipboardImageLock.withLock {
                                    try setClipboardImage(data)
                                }
                            } : nil,
                    )
                } catch { uploadError = error }
            }
        case var .body(buffer):
            guard head != nil else { return }
            let requestPath = head?.uri.split(separator: "?", maxSplits: 1).first
            if head?.method == .PUT, requestPath == "/v1/files/content" || requestPath == "/v1/clipboard/image" {
                upload?.append(buffer, channel: context.channel)
                return
            }
            if body.count + buffer.readableBytes > maximumJSONBody {
                exceededLimit = true
                return
            }
            if let bytes = buffer.readBytes(length: buffer.readableBytes) {
                body.append(contentsOf: bytes)
            }
        case .end:
            guard let head else { return }
            self.head = nil
            let requestBody = body
            body.removeAll(keepingCapacity: true)
            let wasExceeded = exceededLimit
            exceededLimit = false
            let currentUpload = upload
            upload = nil
            let currentUploadError = uploadError
            uploadError = nil

            requestInFlight = true
            let channel = context.channel
            let finish: @Sendable (APIReply, String, Bool) -> Void = { [weak self] reply, contentType, requestedKeepAlive in
                let handler = self
                let deliver: @Sendable () -> Void = {
                    let keepAlive: Bool
                    if let handler {
                        keepAlive = requestedKeepAlive && (!handler.inputClosed || handler.hasQueuedCompleteRequest)
                        if !keepAlive {
                            handler.waitingForPeerClose = true
                        }
                    } else {
                        keepAlive = false
                    }
                    Self.send(reply, on: channel, contentType: contentType, keepAlive: keepAlive) {
                        handler?.finishCurrentRequest(keepAlive: keepAlive)
                    }
                }
                if channel.eventLoop.inEventLoop {
                    deliver()
                } else {
                    channel.eventLoop.execute(deliver)
                }
            }

            let path = head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? head.uri
            if path == "/v1/files/content" || path == "/v1/clipboard/image" {
                if head.method == .PUT {
                    acceptingRequests = false
                    waitingForPeerClose = true
                    dropQueuedParts()
                    if let currentUploadError {
                        finish(APIWire.error(String(describing: currentUploadError)), "application/json; charset=utf-8", false)
                    } else if let currentUpload {
                        currentUpload.finish(channel: channel)
                    } else {
                        finish(APIWire.error("Upload could not be started", status: 500), "application/json; charset=utf-8", false)
                    }
                } else if head.method == .GET, path == "/v1/clipboard/image" {
                    do {
                        guard let image = try Self.clipboardImageLock.withLock({ try clipboardImagePNG() }) else {
                            finish(APIWire.error("Clipboard has no image", status: 404), "application/json; charset=utf-8", head.isKeepAlive)
                            return
                        }
                        finish(APIReply(status: 200, data: image), "image/png", head.isKeepAlive)
                    } catch {
                        finish(APIWire.error(String(describing: error)), "application/json; charset=utf-8", head.isKeepAlive)
                    }
                } else if head.method == .GET {
                    acceptingRequests = false
                    waitingForPeerClose = true
                    dropQueuedParts()
                    do {
                        try GuestFileTransfer.download(
                            path: GuestFileTransfer.path(from: head.uri),
                            fileIO: fileIO,
                            channel: channel,
                        )
                    } catch {
                        finish(APIWire.error(String(describing: error)), "application/json; charset=utf-8", false)
                    }
                } else {
                    finish(APIWire.error("Method not allowed", status: 405), "application/json; charset=utf-8", head.isKeepAlive)
                }
                return
            }
            if wasExceeded {
                finish(APIWire.error("JSON body exceeds 1 MiB", status: 413), "application/json; charset=utf-8", false)
                return
            }
            handle(head, body: requestBody, channel: channel, finish: finish)
        }
    }

    private func handle(
        _ head: HTTPRequestHead,
        body: Data,
        channel: Channel,
        finish: @escaping @Sendable (APIReply, String, Bool) -> Void,
    ) {
        let keepAlive = head.isKeepAlive
        let path = head.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? head.uri
        if head.method == .GET, path == "/v1/health" {
            GuestHealthCheck.shared.request(produce: { GuestAPI.health() }) { outcome in
                let reply: APIReply
                switch outcome {
                case let .success(report):
                    reply = .json(report)
                case .timedOut:
                    reply = .json(status: 503, ["error": [
                        "code": "health_check_timed_out",
                        "message": "Health dependencies did not respond before the deadline",
                    ]])
                case .busy:
                    reply = .json(status: 503, ["error": [
                        "code": "health_check_busy",
                        "message": "A health check is still running or its waiting-request limit was reached",
                    ]])
                }
                finish(reply, "application/json; charset=utf-8", keepAlive)
            }
            return
        }
        if path.hasPrefix("/v1/ports/"), GuestPortForwardHandler.port(from: head.uri) == nil {
            finish(APIWire.error("Port must be a decimal number from 1 to 65535"), "application/json; charset=utf-8", keepAlive)
            return
        }
        if path == "/v1/events" || path == "/v1/shell" || path.hasPrefix("/v1/ports/")
            || path == GuestPortForwardHandler.bluetoothHCIPath
        {
            finish(APIWire.error("WebSocket upgrade required", status: 426), "application/json; charset=utf-8", false)
            return
        }

        do {
            let request: APIRequest
            if head.method == .POST, path == "/v1/rpc" {
                request = try APIWire.decode(body)
            } else {
                let method = try Self.route(head.method, path: path)
                // GET routes only read: a body cannot turn one into a setter
                // such as power.low_power_mode.
                var params: [String: Any] = try head.method == .GET ? [:] : Self.parameters(body)
                let components = URLComponents(string: "http://vphoned\(head.uri)")
                for item in components?.queryItems ?? [] {
                    if let value = item.value {
                        params[item.name] = value
                    }
                }
                request = APIRequest(method: method, params: params, id: nil)
            }
            let closesAfterReply = request.method == "agent.apply_update"
                || request.method == "system.reboot"
                || request.method == "system.shutdown"
                || (request.method == "bootstrap.uninstall" && (request.params["reboot"] as? Bool ?? true))
            let job = HTTPJob(
                channel: channel,
                request: request,
                hub: hub,
                onReply: { reply in
                    finish(reply, "application/json; charset=utf-8", keepAlive && !closesAfterReply)
                },
            )
            GuestAPI.queue.async { job.run() }
        } catch {
            finish(APIWire.error(String(describing: error)), "application/json; charset=utf-8", keepAlive)
        }
    }

    // MARK: - Pipelined Queue & Half-Close

    private static func partSize(_ part: HTTPServerRequestPart) -> Int {
        switch part {
        case let .body(buffer):
            buffer.readableBytes
        case .head, .end:
            256
        }
    }

    private var hasQueuedCompleteRequest: Bool {
        guard queuedHead < queuedParts.count else { return false }
        for index in queuedHead ..< queuedParts.count {
            if case .end = queuedParts[index] {
                return true
            }
        }
        return false
    }

    private func enqueuePart(_ part: HTTPServerRequestPart, context: ChannelHandlerContext) {
        let size = Self.partSize(part)
        if size > maximumQueuedBytes - queuedBytes {
            closeNow(context: context)
            return
        }
        queuedParts.append(part)
        queuedBytes += size
    }

    private func dequeuePart() -> HTTPServerRequestPart {
        let part = queuedParts[queuedHead]
        queuedBytes = max(0, queuedBytes - Self.partSize(part))
        queuedHead += 1
        if queuedHead == queuedParts.count {
            queuedParts.removeAll(keepingCapacity: true)
            queuedHead = 0
            queuedBytes = 0
        } else if queuedHead >= 64, queuedHead * 2 >= queuedParts.count {
            queuedParts.removeFirst(queuedHead)
            queuedHead = 0
        }
        return part
    }

    private func dropQueuedParts() {
        queuedParts.removeAll(keepingCapacity: false)
        queuedHead = 0
        queuedBytes = 0
    }

    private func finishCurrentRequest(keepAlive: Bool) {
        requestInFlight = false
        guard keepAlive, acceptingRequests, let context = currentContext, context.channel.isActive else {
            acceptingRequests = false
            dropQueuedParts()
            if inputClosed, let context = currentContext, context.channel.isActive {
                schedulePeerClosePoll(context: context)
            }
            return
        }
        drainQueuedParts(context: context)
    }

    private func drainQueuedParts(context: ChannelHandlerContext) {
        guard !isDrainingQueue else { return }
        isDrainingQueue = true
        defer { isDrainingQueue = false }
        while !requestInFlight, acceptingRequests, queuedHead < queuedParts.count, context.channel.isActive {
            let part = dequeuePart()
            process(part, context: context)
        }
        if !requestInFlight, inputClosed, !hasQueuedCompleteRequest, context.channel.isActive {
            closeNow(context: context)
        }
    }

    private func schedulePeerClosePoll(context: ChannelHandlerContext) {
        guard peerClosePoll == nil, context.channel.isActive else { return }
        peerClosePoll = context.eventLoop.scheduleTask(in: peerPollInterval) { [weak self] in
            guard let self else { return }
            self.peerClosePoll = nil
            guard let ctx = self.currentContext, ctx.channel.isActive else { return }
            if self.isPeerWriteClosed() {
                self.closeNow(context: ctx)
                return
            }
            self.schedulePeerClosePoll(context: ctx)
        }
    }

    private func closeNow(context: ChannelHandlerContext) {
        peerClosePoll?.cancel()
        peerClosePoll = nil
        acceptingRequests = false
        dropQueuedParts()
        context.close(mode: .all, promise: nil)
    }

    // MARK: - Request Admission

    /// Names a first-party client may use in `Host`. The VM's own client sends
    /// `vphoned`; VPhoneAPIClient and curl send the loopback address the host
    /// proxy listens on. vphoned cannot see that port, so it is ignored.
    private static let localHostnames: Set<String> = ["vphoned", "localhost", "127.0.0.1", "::1"]

    /// First-party clients never send `Origin`. A browser sends it on every
    /// WebSocket handshake and cross-origin POST, and a DNS-rebound page sends
    /// its own name as `Host`, so either marks a request from a web page.
    static func isLocalClient(_ headers: HTTPHeaders) -> Bool {
        guard !headers.contains(name: "Origin") else { return false }
        let hosts = headers["Host"]
        guard let host = hosts.first else { return true }
        return hosts.count == 1 && localHostnames.contains(hostname(host).lowercased())
    }

    private static func hostname(_ host: String) -> String {
        let value = host.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("[") {
            guard let end = value.firstIndex(of: "]") else { return value }
            return String(value[value.index(after: value.startIndex) ..< end])
        }
        // A bare IPv6 literal has no port and more than one colon.
        if value.filter({ $0 == ":" }).count > 1 {
            return value
        }
        return value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? value
    }

    /// POST is the only method a web page can send cross-origin without a
    /// preflight, and only with a form or text content type, so JSON is
    /// required. Binary uploads use PUT.
    private static func refusal(for request: HTTPRequestHead) -> APIReply? {
        guard isLocalClient(request.headers) else {
            return APIWire.error("Requests from web pages are not accepted", status: 403)
        }
        if request.method == .POST {
            let type = request.headers.first(name: "Content-Type")?
                .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
            guard type.hasPrefix("application/json") else {
                return APIWire.error("POST requires Content-Type: application/json", status: 415)
            }
        }
        return nil
    }

    private static func parameters(_ body: Data) throws -> [String: Any] {
        if body.isEmpty {
            return [:]
        }
        guard let object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw GuestAPIError.invalidRequest("Request body must be a JSON object", hint: "Send a JSON object such as {}, or no body")
        }
        return object
    }

    private static func uploadMode(from uri: String) throws -> mode_t {
        let components = URLComponents(string: "http://vphoned\(uri)")
        guard let value = components?.queryItems?.first(where: { $0.name == "mode" })?.value else {
            return 0o644
        }
        guard !value.isEmpty, value.count <= 4,
              value.utf8.allSatisfy({ (48 ... 55).contains($0) }),
              let mode = UInt16(value, radix: 8), mode <= 0o777
        else { throw GuestAPIError.invalidRequest("mode must be an octal permission, up to 0777") }
        return mode_t(mode)
    }

    private static func route(_ verb: HTTPMethod, path: String) throws -> String {
        switch (verb, path) {
        case (.GET, "/v1/device"): "device.snapshot"
        case (.GET, "/v1/device/screen"): "device.screen"
        case (.GET, "/v1/apps"): "apps.list"
        case (.POST, "/v1/processes/spawn"): "processes.spawn"
        case (.POST, "/v1/process/spawn"): "processes.spawn" // its name before the rename
        case (.POST, "/v1/apps/refresh"): "apps.refresh"
        case (.POST, "/v1/apps/launch"): "apps.launch"
        case (.POST, "/v1/apps/terminate"): "apps.terminate"
        case (.GET, "/v1/apps/foreground"): "apps.foreground"
        case (.POST, "/v1/apps/open-url"): "apps.open_url"
        case (.POST, "/v1/apps/install"): "apps.install"
        case (.POST, "/v1/bootstrap/install"): "bootstrap.install"
        case (.POST, "/v1/bootstrap/packages"): "bootstrap.packages"
        case (.GET, "/v1/bootstrap/status"): "bootstrap.status"
        case (.GET, "/v1/bootstrap/inspect"): "bootstrap.inspect"
        case (.POST, "/v1/bootstrap/uninstall"): "bootstrap.uninstall"
        case (.POST, "/v1/bootstrap/firmware"): "bootstrap.firmware"
        case (.POST, "/v1/input/touch"): "input.touch"
        case (.POST, "/v1/input/touch2"): "input.touch2"
        case (.POST, "/v1/input/pointer"): "input.pointer"
        case (.POST, "/v1/input/scroll"): "input.scroll"
        case (.POST, "/v1/input/hid"): "input.hid"
        case (.GET, "/v1/location"): "location.current"
        case (.PUT, "/v1/location"): "location.set"
        case (.DELETE, "/v1/location"): "location.clear"
        case (.GET, "/v1/developer-mode"): "developer_mode.status"
        case (.POST, "/v1/developer-mode/enable"): "developer_mode.enable"
        case (.GET, "/v1/low-power-mode"), (.PUT, "/v1/low-power-mode"): "power.low_power_mode"
        case (.GET, "/v1/timezone"), (.PUT, "/v1/timezone"): "time.timezone"
        case (.GET, "/v1/clock"), (.PUT, "/v1/clock"): "time.clock"
        case (.GET, "/v1/clipboard"), (.PUT, "/v1/clipboard"): verb == .GET ? "clipboard.get" : "clipboard.set"
        case (.DELETE, "/v1/clipboard"): "clipboard.clear"
        case (.GET, "/v1/files"): "files.list"
        case (.POST, "/v1/files/mkdir"): "files.mkdir"
        case (.POST, "/v1/files/remove"): "files.remove"
        case (.POST, "/v1/files/rename"): "files.rename"
        case (.POST, "/v1/settings/get"): "settings.get"
        case (.POST, "/v1/settings/set"): "settings.set"
        case (.POST, "/v1/settings/delete"): "settings.delete"
        case (.GET, "/v1/keychain"): "keychain.list"
        case (.POST, "/v1/keychain"): "keychain.add"
        case (.DELETE, "/v1/keychain"): "keychain.delete"
        default: throw GuestAPIError.invalidRequest("No route for \(verb) \(path)", hint: "Routes are /v1/<area>/<method> as listed in the method catalog; /v1/keychain takes GET, POST and DELETE")
        }
    }

    static func send(
        _ reply: APIReply,
        on channel: Channel,
        contentType: String = "application/json; charset=utf-8",
        keepAlive: Bool = false,
        completion: (@Sendable () -> Void)? = nil,
    ) {
        let write: @Sendable () -> Void = {
            defer { completion?() }
            guard channel.isActive else { return }
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: contentType)
            headers.add(name: "Content-Length", value: String(reply.data.count))
            headers.add(name: "Connection", value: keepAlive ? "keep-alive" : "close")
            let status = HTTPResponseStatus(statusCode: reply.status)
            channel.write(
                HTTPServerResponsePart.head(.init(version: .http1_1, status: status, headers: headers)),
                promise: nil,
            )
            var buffer = channel.allocator.buffer(capacity: reply.data.count)
            buffer.writeBytes(reply.data)
            channel.write(HTTPServerResponsePart.body(.byteBuffer(buffer)), promise: nil)
            if keepAlive {
                channel.writeAndFlush(HTTPServerResponsePart.end(nil), promise: nil)
            } else {
                channel.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { _ in
                    channel.closeAfterPeer()
                }
            }
        }
        if channel.eventLoop.inEventLoop {
            write()
        } else {
            channel.eventLoop.execute(write)
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        currentContext = context
        guard let channelEvent = event as? ChannelEvent, channelEvent == .inputClosed else {
            context.fireUserInboundEventTriggered(event)
            return
        }
        inputClosed = true
        // If the peer's receiving side is already closed (full disconnect,
        // e.g. VSOCK_OP_SHUT(RCV|SEND) or OP_RST), close immediately so any
        // in-flight request sees !channel.isActive and cancels promptly.
        if isPeerWriteClosed() {
            closeNow(context: context)
            return
        }
        // Write-only half-close (SHUT_WR): if no complete request is running,
        // queued, or waiting for the peer to finish reading a Connection: close
        // reply (e.g. an idle connection or truncated request body), close now.
        // Otherwise keep the write side open so pending replies drain cleanly.
        if !requestInFlight && !hasQueuedCompleteRequest && !waitingForPeerClose {
            closeNow(context: context)
            return
        }
        schedulePeerClosePoll(context: context)
    }

    func channelInactive(context: ChannelHandlerContext) {
        resetState()
        context.fireChannelInactive()
    }

    func handlerRemoved(context _: ChannelHandlerContext) {
        resetState()
    }

    private func resetState() {
        peerClosePoll?.cancel()
        peerClosePoll = nil
        currentContext = nil
        acceptingRequests = false
        requestInFlight = false
        waitingForPeerClose = false
        head = nil
        body.removeAll()
        exceededLimit = false
        upload = nil
        uploadError = nil
        dropQueuedParts()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // A refused or malformed WebSocket handshake: the request follows and gets its reply.
        if error is NIOWebSocketUpgradeError { return }
        context.close(promise: nil)
    }
}

private final class HTTPJob: @unchecked Sendable {
    let channel: Channel
    let request: APIRequest
    let hub: APIEventHub
    let onReply: @Sendable (APIReply) -> Void

    init(
        channel: Channel,
        request: APIRequest,
        hub: APIEventHub,
        onReply: @escaping @Sendable (APIReply) -> Void,
    ) {
        self.channel = channel
        self.request = request
        self.hub = hub
        self.onReply = onReply
    }

    func run() {
        let channel = self.channel
        guard channel.isActive else { return }
        let reply = GuestRequestContext.withCancellation({ !channel.isActive }) {
            APIWire.execute(request)
        }
        guard channel.isActive else { return }
        if reply.status == 200 {
            hub.broadcast(name: "operation.completed", data: ["method": request.method])
        }
        onReply(reply)
    }
}
