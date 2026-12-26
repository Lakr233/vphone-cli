import Darwin
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

enum GuestFileTransfer {
    /// Body chunk size per flush for `GET /v1/files/content`, kept well below
    /// virtio-vsock's 64 KiB packet payload ceiling.
    static let downloadChunkSize = 32 * 1024

    static func path(from uri: String) throws -> String {
        let components = URLComponents(string: "http://vphoned\(uri)")
        guard let path = components?.queryItems?.first(where: { $0.name == "path" })?.value,
              path.hasPrefix("/"), !path.contains("\0")
        else { throw GuestAPIError.invalidRequest("An absolute path query parameter is required", hint: "Pass ?path=/absolute/path without NUL characters") }
        return path
    }

    static func download(path: String, fileIO: NonBlockingFileIO, channel: Channel) {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else {
            GuestHyperTextHandler.send(APIWire.error("File could not be opened", status: 404), on: channel)
            return
        }
        let handle = NIOFileHandle(_deprecatedTakingOwnershipOfDescriptor: fd)
        do {
            var statBuffer = stat()
            guard fstat(fd, &statBuffer) == 0, (statBuffer.st_mode & S_IFMT) == S_IFREG else {
                throw GuestAPIError.invalidRequest("Path is not a regular file", hint: "Pass a regular file, not a directory, symlink or device")
            }
            let region = try FileRegion(fileHandle: handle)
            var headers = HTTPHeaders()
            headers.add(name: "Content-Type", value: "application/octet-stream")
            headers.add(name: "Content-Length", value: String(region.readableBytes))
            headers.add(name: "Connection", value: "close")
            channel.writeAndFlush(
                HTTPServerResponsePart.head(.init(version: .http1_1, status: .ok, headers: headers)),
            ).flatMap {
                fileIO.readChunked(
                    fileRegion: region,
                    chunkSize: Self.downloadChunkSize,
                    allocator: channel.allocator,
                    eventLoop: channel.eventLoop,
                ) { bytes in
                    channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(bytes)))
                }
            }.whenComplete { result in
                try? handle.close()
                switch result {
                case .success:
                    channel.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { _ in
                        channel.closeAfterPeer()
                    }
                case .failure:
                    channel.close(promise: nil)
                }
            }
        } catch {
            try? handle.close()
            GuestHyperTextHandler.send(APIWire.error(String(describing: error), status: 400), on: channel)
        }
    }
}

final class GuestFileUpload: @unchecked Sendable {
    private let destination: String
    private let temporary: String
    private let handle: NIOFileHandle
    private let fileIO: NonBlockingFileIO
    private var offset: Int64 = 0
    private var writes: EventLoopFuture<Void>
    private var pendingWrites = 0
    private let onCommit: ((String) throws -> Void)?
    private let mode: mode_t
    private let removeAfterCommit: Bool

    init(
        destination: String,
        fileIO: NonBlockingFileIO,
        channel: Channel,
        mode: mode_t = 0o644,
        removeAfterCommit: Bool = false,
        onCommit: ((String) throws -> Void)? = nil,
    ) throws {
        let parent = (destination as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let temporary = destination + ".vphoned-" + UUID().uuidString + ".tmp"
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw GuestAPIError.operationFailed("Could not create upload file") }
        self.destination = destination
        self.temporary = temporary
        handle = NIOFileHandle(_deprecatedTakingOwnershipOfDescriptor: fd)
        self.fileIO = fileIO
        writes = channel.eventLoop.makeSucceededFuture(())
        self.onCommit = onCommit
        self.mode = mode
        self.removeAfterCommit = removeAfterCommit
    }

    func append(_ buffer: ByteBuffer, channel: Channel) {
        let start = offset
        offset += Int64(buffer.readableBytes)
        pendingWrites += 1
        _ = channel.setOption(ChannelOptions.autoRead, value: false)
        writes = writes.flatMap { [fileIO, handle] in
            fileIO.write(fileHandle: handle, toOffset: start, buffer: buffer, eventLoop: channel.eventLoop)
        }
        writes.whenComplete { [self] result in
            pendingWrites -= 1
            if case .failure = result {
                channel.close(promise: nil)
            } else if pendingWrites == 0, channel.isActive {
                _ = channel.setOption(ChannelOptions.autoRead, value: true)
            }
        }
    }

    func finish(channel: Channel) {
        writes.whenComplete { [self] result in
            var renamed = false
            defer {
                if removeAfterCommit, renamed {
                    unlink(destination)
                }
            }
            do {
                try handle.close()
                switch result {
                case let .failure(error): throw error
                case .success: break
                }
                guard chmod(temporary, mode) == 0 else {
                    throw GuestAPIError.operationFailed("Could not set upload permissions")
                }
                guard rename(temporary, destination) == 0 else {
                    throw GuestAPIError.operationFailed("Could not replace destination file")
                }
                renamed = true
                try onCommit?(destination)
                GuestHyperTextHandler.send(.json(["result": ["path": destination, "size": offset]]), on: channel)
            } catch {
                if !renamed {
                    unlink(temporary)
                }
                GuestHyperTextHandler.send(APIWire.error(String(describing: error), status: 500), on: channel)
            }
        }
    }

    deinit {
        if handle.isOpen {
            try? handle.close()
        }
        unlink(temporary)
    }
}
