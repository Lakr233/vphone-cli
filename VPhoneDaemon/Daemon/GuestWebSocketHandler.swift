import Foundation
import NIOCore
import NIOWebSocket

final class GuestWebSocketHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let hub: APIEventHub
    init(hub: APIEventHub) {
        self.hub = hub
    }

    func handlerAdded(context: ChannelHandlerContext) {
        hub.add(context.channel)
        let hello = APIReply.json(["type": "event", "event": "connected", "data": ["api_version": 1]])
        Self.send(hello.data, on: context.channel)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .text:
            var buffer = frame.unmaskedData
            guard let bytes = buffer.readBytes(length: buffer.readableBytes) else { return }
            do {
                let request = try APIWire.decode(Data(bytes))
                let job = WebSocketJob(channel: context.channel, request: request, hub: hub)
                GuestAPI.queue.async { job.run() }
            } catch {
                let reply = APIReply.json(["type": "response", "id": NSNull(),
                                           "error": ["code": "bad_request", "message": String(describing: error)]])
                Self.send(reply.data, on: context.channel)
            }
        case .ping:
            let pong = WebSocketFrame(fin: true, opcode: .pong, data: frame.unmaskedData)
            context.writeAndFlush(wrapOutboundOut(pong), promise: nil)
        case .connectionClose:
            // Echo the close and let the host drop the connection, so replies
            // still queued ahead of this frame reach it.
            let channel = context.channel
            let echo = WebSocketFrame(fin: true, opcode: .connectionClose, data: frame.unmaskedData)
            context.writeAndFlush(wrapOutboundOut(echo)).whenComplete { _ in
                channel.closeAfterPeer()
            }
        default:
            break
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        hub.remove(context.channel)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error _: Error) {
        context.close(promise: nil)
    }

    fileprivate static func send(_ data: Data, on channel: Channel) {
        let write: @Sendable () -> Void = {
            guard channel.isActive else { return }
            var buffer = channel.allocator.buffer(capacity: data.count)
            buffer.writeBytes(data)
            channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .text, data: buffer), promise: nil)
        }
        if channel.eventLoop.inEventLoop {
            write()
        } else {
            channel.eventLoop.execute(write)
        }
    }
}

private final class WebSocketJob: @unchecked Sendable {
    let channel: Channel
    let request: APIRequest
    let hub: APIEventHub

    init(channel: Channel, request: APIRequest, hub: APIEventHub) {
        self.channel = channel
        self.request = request
        self.hub = hub
    }

    func run() {
        let channel = self.channel
        guard channel.isActive else { return }
        let reply = GuestRequestContext.withCancellation({ !channel.isActive }) {
            APIWire.execute(request)
        }
        guard channel.isActive else { return }
        GuestWebSocketHandler.send(reply.data, on: channel)
        if reply.status == 200 {
            hub.broadcast(name: "operation.completed", data: ["method": request.method])
        }
    }
}
