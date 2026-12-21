import Foundation
import VPhoneCoreKit

// MARK: - Memory Dump

/// What the physical and process memory dumps share: one dump of a machine
/// at a time, the checks made before the guest is paused, the sparse file
/// writer, and the folder and `info.json` conventions.
///
/// Files are written without their all-zero 16 KiB blocks, so on APFS each
/// takes only the space of its data. See Research/Host/memory_dump.md.
enum VPhoneMemoryDump {
    enum Failure: LocalizedError, CustomStringConvertible {
        case notRunning
        case busy
        case destinationExists(String)
        case parentMissing(String)
        case insufficientSpace(needed: UInt64, available: UInt64)
        case writeFailed(String, String)

        var errorDescription: String? {
            switch self {
            case .notRunning:
                "The guest is not running. Start it or resume it, then try again."
            case .busy:
                "A memory dump of this machine is already being saved."
            case let .destinationExists(path):
                "\(path) already exists. Choose a name that is not taken."
            case let .parentMissing(path):
                "The folder \(path) does not exist."
            case let .insufficientSpace(needed, available):
                "The memory dump needs up to \(Self.gigabytes(needed)) of free space, and the volume has "
                    + "\(Self.gigabytes(available)). Free some space or choose another volume."
            case let .writeFailed(path, reason):
                "Unable to write \(path): \(reason)"
            }
        }

        /// The control socket reports errors by their description.
        var description: String { errorDescription ?? "memory dump failed" }

        static func gigabytes(_ bytes: UInt64) -> String {
            ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
        }
    }

    // MARK: - Saving

    /// Posted once the guest runs again after a dump's pause or
    /// `VPhoneVirtualMachine.resume()`. The guest's clock stood still while it
    /// was paused, so it is behind the Mac's by as long as the pause lasted;
    /// `VPhoneClockSync` sets it again at once.
    static let guestResumedNotification = Notification.Name("VPhoneMemoryDumpGuestResumed")

    @MainActor private static var savingMachines: Set<ObjectIdentifier> = []

    /// A dump of this VM is being taken; it is paused or about to be.
    @MainActor
    static func isSaving(_ vm: VPhoneVirtualMachine) -> Bool {
        savingMachines.contains(ObjectIdentifier(vm))
    }

    /// The most a physical dump of `memorySize` bytes of guest RAM can take:
    /// the RAM, and room for the note and `info.json`. Most of RAM is usually
    /// in use, so the zero blocks left out cannot be counted on.
    static func spaceNeeded(memorySize: UInt64) -> UInt64 {
        memorySize + (256 << 20)
    }

    /// One dump of a machine at a time, of either kind.
    @MainActor
    static func beginSaving(_ vm: VPhoneVirtualMachine) throws {
        let key = ObjectIdentifier(vm)
        guard !savingMachines.contains(key) else { throw Failure.busy }
        savingMachines.insert(key)
    }

    @MainActor
    static func endSaving(_ vm: VPhoneVirtualMachine) {
        savingMachines.remove(ObjectIdentifier(vm))
    }

    /// Checks the destination before the guest is paused, so a dump that
    /// cannot be written never stops it, and creates the folder.
    static func prepare(_ folder: URL, needed: UInt64) throws {
        let manager = FileManager.default
        let parent = folder.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: parent.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Failure.parentMissing(parent.path)
        }
        guard !manager.fileExists(atPath: folder.path) else {
            throw Failure.destinationExists(folder.path)
        }
        try checkSpace(at: parent, needed: needed)
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        } catch {
            throw Failure.writeFailed(folder.path, error.localizedDescription)
        }
    }

    /// Throws unless the volume of `url` has `needed` bytes free. A volume
    /// that does not say is let through.
    static func checkSpace(at url: URL, needed: UInt64) throws {
        // "Important usage" counts purgeable space, but some volumes, a disk
        // image for one, report it as 0; the larger of the two is the space.
        let values = try? url.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
        ])
        let important = values?.volumeAvailableCapacityForImportantUsage.map { UInt64(max($0, 0)) }
        let plain = values?.volumeAvailableCapacity.map { UInt64(max($0, 0)) }
        if important != nil || plain != nil {
            let available = max(important ?? 0, plain ?? 0)
            if available < needed {
                throw Failure.insufficientSpace(needed: needed, available: available)
            }
        }
    }

    // MARK: - Writing

    /// "myphone Memory 2026-11-19 at 15.20.11", in the Mac's local time, as
    /// macOS names screenshots.
    static func folderName(machine: String, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return "\(machine) Memory \(formatter.string(from: date))"
    }

    private static let blockSize = 16 * 1024
    /// Contiguous data is written in runs of up to this many bytes.
    private static let maximumRun = 16 << 20

    /// A process named `launchd` becomes `launchd.core`. Anything but letters,
    /// digits, `-`, `_` and `.` becomes `_`.
    static func fileName(forCore name: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        let safe = String(name.map { allowed.contains($0) ? $0 : "_" })
        return (safe.isEmpty || safe.hasPrefix(".") ? "core" + safe : safe) + ".core"
    }

    /// Writes `length` bytes to a new file, leaving holes for the all-zero
    /// blocks. Returns the number of bytes written.
    static func writeSparse(_ bytes: UnsafeRawPointer, length: Int, to url: URL) throws -> UInt64 {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
        guard fd >= 0 else {
            throw Failure.writeFailed(url.path, "open: \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        guard ftruncate(fd, off_t(length)) == 0 else {
            throw Failure.writeFailed(url.path, "ftruncate: \(String(cString: strerror(errno)))")
        }
        let stored = try writeSparse(bytes, length: length, into: fd, at: 0, path: url.path)
        guard fsync(fd) == 0 else { throw Failure.writeFailed(url.path, "fsync: \(String(cString: strerror(errno)))") }
        return stored
    }

    /// Writes `length` bytes at `offset` of an open file that is already
    /// long enough, leaving the all-zero blocks as holes.
    static func writeSparse(
        _ bytes: UnsafeRawPointer,
        length: Int,
        into fd: Int32,
        at offset: UInt64,
        path: String,
    ) throws -> UInt64 {
        func failure(_ call: String) -> Failure {
            Failure.writeFailed(path, "\(call): \(String(cString: strerror(errno)))")
        }
        guard length >= 0, offset <= UInt64(Int64.max) - UInt64(length) else {
            throw Failure.writeFailed(path, "invalid file range")
        }
        let base = Int64(offset)

        let zero = [UInt8](repeating: 0, count: blockSize)
        var stored: UInt64 = 0
        var position = 0
        while position < length {
            // Skip a run of zero blocks, then gather the data blocks after it.
            let size = min(blockSize, length - position)
            if memcmp(bytes + position, zero, size) == 0 {
                position += size
                continue
            }
            var end = position + size
            while end < length, end - position < maximumRun {
                let next = min(blockSize, length - end)
                if memcmp(bytes + end, zero, next) == 0 { break }
                end += next
            }
            var written = position
            while written < end {
                let result = pwrite(fd, bytes + written, end - written, off_t(base + Int64(written)))
                if result < 0 {
                    if errno == EINTR { continue }
                    throw failure("pwrite")
                }
                guard result > 0 else { throw Failure.writeFailed(path, "pwrite made no progress") }
                written += result
            }
            stored += UInt64(end - position)
            position = end
        }
        return stored
    }

    // MARK: - Description

    /// Pretty, key-sorted JSON without escaped slashes, readable by everyone.
    static func writeJSON(_ object: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes],
        )
        try data.write(to: url)
        try VPhoneHostFilePermissions.makeAccessible(at: url)
    }

    /// Seconds to one decimal, written as such: a Double would come out of
    /// JSONSerialization as 14.300000000000001.
    static func tenths(_ seconds: Double) -> NSDecimalNumber {
        NSDecimalNumber(string: String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), seconds))
    }
}
