import Compression
import Darwin
import Foundation
import zlib

/// High-throughput multi-core extractor for local ZIP / ZIP64 archives (IPSWs).
///
/// Reads the Central Directory once via `pread`, validates every selected member
/// path against the resolved destination, pre-creates directories, and unpacks
/// regular files concurrently across a bounded worker pool (largest entries
/// first) using `pread` + `pwrite` with CRC-32 verification.
///
/// Returns `false` without writing anything when an archive is not a ZIP or
/// contains encrypted entries, symlinks, or compression methods other than
/// stored (0) and deflate (8), letting callers fall back seamlessly to
/// ``VPhoneArchiveExtractor``.
public enum VPhoneLocalZipExtractor {
    private struct Entry: Sendable {
        let name: String
        let targetPath: String
        let compressionMethod: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let mode: mode_t
        let isDirectory: Bool
    }

    private static let storedChunkSize = 2 * 1024 * 1024
    private static let deflateBufferSize = 1024 * 1024

    /// Attempts to unpack `archive` into `destination` in parallel.
    ///
    /// - Parameters:
    ///   - archive: Path to a local `.zip` / `.ipsw` file.
    ///   - destination: Existing destination directory.
    ///   - makeWritable: Ensures extracted files have owner-write (`0o200`).
    ///   - filter: Optional predicate selecting archive member paths to extract.
    ///   - isCancelled: Optional cancellation check polled between chunks.
    /// - Returns: `true` if extracted by this fast path, `false` if the caller
    ///   should fall back to ``VPhoneArchiveExtractor``.
    @discardableResult
    public static func extract(
        _ archive: URL,
        into destination: URL,
        makeWritable: Bool = false,
        filter: (@Sendable (String) -> Bool)? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil,
    ) throws -> Bool {
        let fd = open(archive.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            throw VPhoneArchiveError.cannotOpen(
                path: archive.path,
                reason: String(cString: strerror(errno)),
            )
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        let fileSize = UInt64(max(0, st.st_size))
        guard fileSize >= 22 else { return false }

        let resolvedDestination = try VPhoneArchivePaths.resolved(destination)
        let destinationPath = resolvedDestination.path

        guard let parsed = try parseEntries(
            fd: fd,
            fileSize: fileSize,
            destination: resolvedDestination,
            destinationPath: destinationPath,
            filter: filter,
        ) else {
            return false
        }

        let fm = FileManager.default
        var directories = Set<String>()
        var files: [Entry] = []
        files.reserveCapacity(parsed.count)

        for entry in parsed {
            if entry.isDirectory {
                directories.insert(entry.targetPath)
            } else {
                let parent = (entry.targetPath as NSString).deletingLastPathComponent
                if parent != destinationPath {
                    directories.insert(parent)
                }
                files.append(entry)
            }
        }

        for dir in directories.sorted() {
            if isCancelled?() == true { throw VPhoneArchiveError.cancelled }
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }

        guard !files.isEmpty else { return true }

        // Largest-Processing-Time scheduling: start multi-GB DMGs & AEAs first
        // so one huge entry does not trail at the end after small files finish.
        files.sort {
            if $0.uncompressedSize != $1.uncompressedSize {
                return $0.uncompressedSize > $1.uncompressedSize
            }
            return $0.name < $1.name
        }

        final class SharedState: @unchecked Sendable {
            private let lock = NSLock()
            private var nextIndex = 0
            private var firstError: Swift.Error?
            private var cancelled = false

            func claim(count: Int) -> Int? {
                lock.lock()
                defer { lock.unlock() }
                if cancelled || firstError != nil || nextIndex >= count {
                    return nil
                }
                let index = nextIndex
                nextIndex += 1
                return index
            }

            func recordFailure(_ error: Swift.Error) {
                lock.lock()
                cancelled = true
                if firstError == nil {
                    firstError = error
                }
                lock.unlock()
            }

            var isStopped: Bool {
                lock.lock()
                defer { lock.unlock() }
                return cancelled || firstError != nil
            }

            var error: Swift.Error? {
                lock.lock()
                defer { lock.unlock() }
                return firstError
            }
        }

        let workerCount = min(files.count, min(8, max(2, ProcessInfo.processInfo.activeProcessorCount)))
        let state = SharedState()
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)
        let archivePath = archive.path
        let entries = files

        for _ in 0 ..< workerCount {
            group.enter()
            queue.async {
                defer { group.leave() }
                while let idx = state.claim(count: entries.count) {
                    if isCancelled?() == true {
                        state.recordFailure(VPhoneArchiveError.cancelled)
                        return
                    }
                    do {
                        try extractFile(
                            entries[idx],
                            fromFD: fd,
                            fileSize: fileSize,
                            archivePath: archivePath,
                            makeWritable: makeWritable,
                            isCancelled: { state.isStopped || (isCancelled?() == true) },
                        )
                    } catch {
                        state.recordFailure(error)
                        return
                    }
                }
            }
        }
        group.wait()

        if let error = state.error {
            throw error
        }
        return true
    }

    // MARK: - Central Directory Parsing

    private static func parseEntries(
        fd: Int32,
        fileSize: UInt64,
        destination: URL,
        destinationPath: String,
        filter: ((String) -> Bool)?,
    ) throws -> [Entry]? {
        let tailLength = Int(min(fileSize, 66_000))
        let tailOffset = fileSize - UInt64(tailLength)
        guard let tail = readExact(fd: fd, offset: tailOffset, count: tailLength) else {
            return nil
        }

        guard let eocd = lastIndex(of: [0x50, 0x4B, 0x05, 0x06], in: tail),
              eocd + 22 <= tail.count
        else {
            return nil
        }

        // Multi-disk ZIPs fall back to libarchive.
        if u16(tail, eocd + 4) != 0 || u16(tail, eocd + 6) != 0 {
            return nil
        }

        var entryCount = UInt64(u16(tail, eocd + 10))
        var directorySize = UInt64(u32(tail, eocd + 12))
        var directoryOffset = UInt64(u32(tail, eocd + 16))

        if entryCount == 0xFFFF || directorySize == 0xFFFF_FFFF || directoryOffset == 0xFFFF_FFFF {
            guard let locator = lastIndex(of: [0x50, 0x4B, 0x06, 0x07], in: tail),
                  locator + 20 <= tail.count
            else {
                return nil
            }
            let zip64Offset = u64(tail, locator + 8)
            guard zip64Offset + 56 <= fileSize,
                  let record = readExact(fd: fd, offset: zip64Offset, count: 56),
                  record[0] == 0x50, record[1] == 0x4B, record[2] == 0x06, record[3] == 0x06
            else {
                return nil
            }
            entryCount = u64(record, 32)
            directorySize = u64(record, 40)
            directoryOffset = u64(record, 48)
        }

        guard directorySize <= 256 * 1024 * 1024,
              directoryOffset <= fileSize,
              directorySize <= fileSize - directoryOffset,
              let directory = readExact(fd: fd, offset: directoryOffset, count: Int(directorySize))
        else {
            return nil
        }

        var entries: [Entry] = []
        entries.reserveCapacity(Int(min(entryCount, 65_536)))
        var cursor = 0

        for _ in 0 ..< entryCount {
            guard cursor + 46 <= directory.count,
                  directory[cursor] == 0x50,
                  directory[cursor + 1] == 0x4B,
                  directory[cursor + 2] == 0x01,
                  directory[cursor + 3] == 0x02
            else {
                return nil
            }

            let versionMadeBy = u16(directory, cursor + 4)
            let flags = u16(directory, cursor + 8)
            let method = u16(directory, cursor + 10)
            let entryCRC = u32(directory, cursor + 16)
            var compressed = UInt64(u32(directory, cursor + 20))
            var uncompressed = UInt64(u32(directory, cursor + 24))
            let nameLen = Int(u16(directory, cursor + 28))
            let extraLen = Int(u16(directory, cursor + 30))
            let commentLen = Int(u16(directory, cursor + 32))
            let extAttr = u32(directory, cursor + 38)
            var localHeaderOffset = UInt64(u32(directory, cursor + 42))

            let nameStart = cursor + 46
            let extraStart = nameStart + nameLen
            let nextRecord = extraStart + extraLen + commentLen
            guard nextRecord <= directory.count else { return nil }

            guard let name = String(
                bytes: directory[nameStart ..< extraStart],
                encoding: .utf8,
            ) else {
                return nil
            }

            if compressed == 0xFFFF_FFFF || uncompressed == 0xFFFF_FFFF || localHeaderOffset == 0xFFFF_FFFF {
                var pos = extraStart
                let extraEnd = extraStart + extraLen
                while pos + 4 <= extraEnd {
                    let tag = u16(directory, pos)
                    let size = Int(u16(directory, pos + 2))
                    pos += 4
                    guard pos + size <= extraEnd else { return nil }
                    if tag == 0x0001 {
                        var fpos = pos
                        let fend = pos + size
                        if uncompressed == 0xFFFF_FFFF {
                            guard fpos + 8 <= fend else { return nil }
                            uncompressed = u64(directory, fpos)
                            fpos += 8
                        }
                        if compressed == 0xFFFF_FFFF {
                            guard fpos + 8 <= fend else { return nil }
                            compressed = u64(directory, fpos)
                            fpos += 8
                        }
                        if localHeaderOffset == 0xFFFF_FFFF {
                            guard fpos + 8 <= fend else { return nil }
                            localHeaderOffset = u64(directory, fpos)
                            fpos += 8
                        }
                        break
                    }
                    pos += size
                }
            }
            cursor = nextRecord

            if let filter, !filter(name) {
                continue
            }

            // Encrypted entries or non-standard compression fall back to libarchive.
            if (flags & 0x0001) != 0 {
                return nil
            }
            if method != 0 && method != 8 {
                return nil
            }

            let isUnix = (versionMadeBy >> 8) == 3
            let unixMode = isUnix ? mode_t((extAttr >> 16) & 0xFFFF) : 0
            let fileType = unixMode & S_IFMT
            if isUnix && fileType != 0 && fileType != S_IFREG && fileType != S_IFDIR {
                // Symlinks, FIFOs, devices fall back to libarchive.
                return nil
            }
            let isDir = name.hasSuffix("/") || fileType == S_IFDIR
            if isDir {
                let trimmed = name.hasSuffix("/") ? String(name.dropLast()) : name
                if trimmed.isEmpty { continue }
                let targetPath = try validatedTargetPath(
                    member: name,
                    destination: destination,
                    destinationPath: destinationPath,
                )
                entries.append(Entry(
                    name: name,
                    targetPath: targetPath,
                    compressionMethod: method,
                    crc32: entryCRC,
                    compressedSize: compressed,
                    uncompressedSize: uncompressed,
                    localHeaderOffset: localHeaderOffset,
                    mode: 0o755,
                    isDirectory: true,
                ))
                continue
            }

            let targetPath = try validatedTargetPath(
                member: name,
                destination: destination,
                destinationPath: destinationPath,
            )
            let permBits = mode_t(unixMode & 0o777)
            let mode: mode_t = (isUnix && permBits != 0) ? permBits : 0o644
            entries.append(Entry(
                name: name,
                targetPath: targetPath,
                compressionMethod: method,
                crc32: entryCRC,
                compressedSize: compressed,
                uncompressedSize: uncompressed,
                localHeaderOffset: localHeaderOffset,
                mode: mode,
                isDirectory: false,
            ))
        }

        return entries
    }

    private static func validatedTargetPath(
        member: String,
        destination: URL,
        destinationPath: String,
    ) throws -> String {
        guard !member.isEmpty, !member.hasPrefix("/") else {
            throw VPhoneArchiveError.pathEscapesDestination(
                member: member,
                destination: destinationPath,
            )
        }
        let targetPath = destination.appendingPathComponent(member).standardized.path
        guard targetPath == destinationPath || targetPath.hasPrefix(destinationPath + "/") else {
            throw VPhoneArchiveError.pathEscapesDestination(
                member: member,
                destination: destinationPath,
            )
        }
        return targetPath
    }

    // MARK: - Single File Extraction

    private static func extractFile(
        _ entry: Entry,
        fromFD srcFD: Int32,
        fileSize: UInt64,
        archivePath: String,
        makeWritable: Bool,
        isCancelled: () -> Bool,
    ) throws {
        guard entry.localHeaderOffset + 30 <= fileSize,
              let lh = readExact(fd: srcFD, offset: entry.localHeaderOffset, count: 30),
              lh[0] == 0x50, lh[1] == 0x4B, lh[2] == 0x03, lh[3] == 0x04
        else {
            throw VPhoneArchiveError.readFailed(
                path: archivePath,
                reason: "invalid local file header for \(entry.name)",
            )
        }

        let nameLen = UInt64(u16(lh, 26))
        let extraLen = UInt64(u16(lh, 28))
        let dataOffset = entry.localHeaderOffset + 30 + nameLen + extraLen
        guard dataOffset <= fileSize, entry.compressedSize <= fileSize - dataOffset else {
            throw VPhoneArchiveError.readFailed(
                path: archivePath,
                reason: "truncated member \(entry.name)",
            )
        }

        let fileMode: mode_t = makeWritable ? (entry.mode | 0o200) : entry.mode
        let outFD = open(
            entry.targetPath,
            O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC,
            fileMode,
        )
        guard outFD >= 0 else {
            throw VPhoneArchiveError.writeFailed(
                path: entry.targetPath,
                reason: String(cString: strerror(errno)),
            )
        }
        defer { close(outFD) }
        _ = fchmod(outFD, fileMode)

        var runningCRC = uLong(zlib.crc32(0, nil, 0))
        var totalWritten: UInt64 = 0

        if entry.compressionMethod == 0 {
            guard entry.compressedSize == entry.uncompressedSize else {
                throw VPhoneArchiveError.readFailed(
                    path: archivePath,
                    reason: "stored size mismatch for \(entry.name)",
                )
            }
            let bufSize = Int(min(UInt64(storedChunkSize), max(1, entry.compressedSize)))
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
            defer { buffer.deallocate() }

            var remaining = entry.compressedSize
            var srcOff = dataOffset
            var dstOff: UInt64 = 0

            while remaining > 0 {
                if isCancelled() { throw VPhoneArchiveError.cancelled }
                let want = Int(min(UInt64(bufSize), remaining))
                try preadExact(
                    fd: srcFD,
                    into: buffer,
                    count: want,
                    offset: srcOff,
                    archivePath: archivePath,
                )
                runningCRC = zlib.crc32(runningCRC, buffer, uInt(want))
                try pwriteExact(
                    fd: outFD,
                    from: buffer,
                    count: want,
                    offset: dstOff,
                    targetPath: entry.targetPath,
                )
                srcOff += UInt64(want)
                dstOff += UInt64(want)
                remaining -= UInt64(want)
                totalWritten += UInt64(want)
            }
        } else {
            // Method 8: raw DEFLATE via Apple Compression streaming decoder.
            if entry.uncompressedSize > 0 {
                var stream = compression_stream(
                    dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
                    dst_size: 0,
                    src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
                    src_size: 0,
                    state: nil,
                )
                guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                    throw VPhoneArchiveError.readFailed(
                        path: archivePath,
                        reason: "failed to initialize deflate decoder for \(entry.name)",
                    )
                }
                defer { compression_stream_destroy(&stream) }

                let inBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: deflateBufferSize)
                let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: deflateBufferSize)
                defer {
                    inBuf.deallocate()
                    outBuf.deallocate()
                }

                var compressedRemaining = entry.compressedSize
                var srcOff = dataOffset
                var dstOff: UInt64 = 0
                stream.src_size = 0
                stream.src_ptr = UnsafePointer(inBuf)

                while true {
                    if isCancelled() { throw VPhoneArchiveError.cancelled }
                    if stream.src_size == 0 && compressedRemaining > 0 {
                        let want = Int(min(UInt64(deflateBufferSize), compressedRemaining))
                        try preadExact(
                            fd: srcFD,
                            into: inBuf,
                            count: want,
                            offset: srcOff,
                            archivePath: archivePath,
                        )
                        srcOff += UInt64(want)
                        compressedRemaining -= UInt64(want)
                        stream.src_ptr = UnsafePointer(inBuf)
                        stream.src_size = want
                    }

                    stream.dst_ptr = outBuf
                    stream.dst_size = deflateBufferSize
                    let flags: Int32 = compressedRemaining == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
                    let status = compression_stream_process(&stream, flags)
                    let produced = deflateBufferSize - stream.dst_size
                    if produced > 0 {
                        runningCRC = zlib.crc32(runningCRC, outBuf, uInt(produced))
                        try pwriteExact(
                            fd: outFD,
                            from: outBuf,
                            count: produced,
                            offset: dstOff,
                            targetPath: entry.targetPath,
                        )
                        dstOff += UInt64(produced)
                        totalWritten += UInt64(produced)
                    }

                    if status == COMPRESSION_STATUS_END {
                        break
                    }
                    guard status == COMPRESSION_STATUS_OK else {
                        throw VPhoneArchiveError.readFailed(
                            path: archivePath,
                            reason: "deflate error decoding \(entry.name)",
                        )
                    }
                    if produced == 0 && stream.src_size == 0 && compressedRemaining == 0 {
                        throw VPhoneArchiveError.readFailed(
                            path: archivePath,
                            reason: "unexpected end of deflate stream for \(entry.name)",
                        )
                    }
                }
            }
        }

        guard totalWritten == entry.uncompressedSize else {
            throw VPhoneArchiveError.readFailed(
                path: archivePath,
                reason: "size mismatch for \(entry.name): got \(totalWritten), expected \(entry.uncompressedSize)",
            )
        }
        guard UInt32(truncatingIfNeeded: runningCRC) == entry.crc32 else {
            throw VPhoneArchiveError.readFailed(
                path: archivePath,
                reason: "CRC-32 mismatch for \(entry.name)",
            )
        }
    }

    // MARK: - Low-Level I/O & Decoding

    private static func readExact(fd: Int32, offset: UInt64, count: Int) -> [UInt8]? {
        guard count >= 0 else { return nil }
        if count == 0 { return [] }
        var bytes = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let n = bytes.withUnsafeMutableBytes { ptr in
                pread(fd, ptr.baseAddress! + done, count - done, off_t(offset + UInt64(done)))
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            done += n
        }
        return bytes
    }

    private static func preadExact(
        fd: Int32,
        into buffer: UnsafeMutablePointer<UInt8>,
        count: Int,
        offset: UInt64,
        archivePath: String,
    ) throws {
        var done = 0
        while done < count {
            let n = pread(fd, buffer + done, count - done, off_t(offset + UInt64(done)))
            if n < 0 {
                if errno == EINTR { continue }
                throw VPhoneArchiveError.readFailed(
                    path: archivePath,
                    reason: String(cString: strerror(errno)),
                )
            }
            if n == 0 {
                throw VPhoneArchiveError.readFailed(
                    path: archivePath,
                    reason: "unexpected EOF",
                )
            }
            done += n
        }
    }

    private static func pwriteExact(
        fd: Int32,
        from buffer: UnsafePointer<UInt8>,
        count: Int,
        offset: UInt64,
        targetPath: String,
    ) throws {
        var done = 0
        while done < count {
            let n = pwrite(fd, buffer + done, count - done, off_t(offset + UInt64(done)))
            if n < 0 {
                if errno == EINTR { continue }
                throw VPhoneArchiveError.writeFailed(
                    path: targetPath,
                    reason: String(cString: strerror(errno)),
                )
            }
            if n == 0 {
                throw VPhoneArchiveError.writeFailed(
                    path: targetPath,
                    reason: "short write",
                )
            }
            done += n
        }
    }

    private static func lastIndex(of pattern: [UInt8], in data: [UInt8]) -> Int? {
        guard data.count >= pattern.count else { return nil }
        for idx in stride(from: data.count - pattern.count, through: 0, by: -1) {
            var match = true
            for j in 0 ..< pattern.count {
                if data[idx + j] != pattern[j] {
                    match = false
                    break
                }
            }
            if match { return idx }
        }
        return nil
    }

    private static func u16(_ d: [UInt8], _ o: Int) -> UInt16 {
        UInt16(d[o]) | (UInt16(d[o + 1]) << 8)
    }

    private static func u32(_ d: [UInt8], _ o: Int) -> UInt32 {
        UInt32(d[o])
            | (UInt32(d[o + 1]) << 8)
            | (UInt32(d[o + 2]) << 16)
            | (UInt32(d[o + 3]) << 24)
    }

    private static func u64(_ d: [UInt8], _ o: Int) -> UInt64 {
        UInt64(u32(d, o)) | (UInt64(u32(d, o + 4)) << 32)
    }
}
