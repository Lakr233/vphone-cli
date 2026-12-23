import Darwin
import Foundation

// MARK: - VPhoneWorkFolderGuard

/// Cleans up for a run that ends before its own clean-up.
///
/// `fw patch`, `cfw install` and other steps attach disk images and eject them
/// when they return. A run that is stopped (Stop Creating in Launchpad, Ctrl-C)
/// or killed does not get that far. Its images stay attached and hold the
/// space of their files, even once those are deleted, until the Mac restarts.
///
/// The run therefore records what it makes and attaches, and hands every
/// change of the record to a guard: this executable again, in a session of its
/// own, reading a pipe whose only other end is held by the run. The system
/// closes that end however the run ends. The guard then works through the
/// record and touches nothing that is not in it:
///
/// - Processes the run started, known by the unique ID the system gives every
///   process and never gives twice. One in a session of its own, such as a
///   detached machine, was meant to go on.
/// - Images the run attached, known by file and device together, and looked up
///   again right before the ejection, since device numbers are given anew.
/// - Temporary folders the run made, known by path and inode. No symbolic link
///   is followed, neither in the path nor below it.
///
/// Nothing left in the record ends the guard, so none runs beside a machine.
public final class VPhoneWorkFolderGuard: @unchecked Sendable {
    public static let shared = VPhoneWorkFolderGuard()

    private let lock = NSLock()
    private var command: (executable: URL, arguments: [String])?
    private var output: Int32?
    private var record = Record()

    /// The command that calls ``run(input:)``. Until it is set nothing is
    /// recorded: only `vphone-cli` sets it, not the tests or the VM process.
    public func use(executable: URL, arguments: [String]) {
        lock.withLock { command = (executable, arguments) }
    }

    /// Records a temporary folder this run has just made.
    public func made(_ folder: URL) {
        guard isUsed, let folder = Folder(folder) else { return }
        update { $0.folders.append(folder) }
    }

    /// Records `image` as attached by this run, with the device it got.
    /// `attach` attaches it. A run that ends in the middle is covered too: the
    /// record says before that this file is being attached.
    public func attaching<Value>(_ image: URL, _ attach: () throws -> Value) rethrows -> Value {
        // Without the list the image could be somebody else's, so it is not recorded.
        guard isUsed, let before = AttachedImage.all() else { return try attach() }
        let image = Image(image, attached: before)
        update { $0.images.append(image) }
        defer {
            let now = AttachedImage.all()
            update { record in
                guard let now, let index = record.images.lastIndex(of: image) else { return }
                if let attached = record.images[index].attached(in: now) {
                    record.images[index].disk = attached.disk
                } else {
                    record.images.remove(at: index)
                }
            }
        }
        return try attach()
    }

    /// Takes the folders that are deleted and the images that are ejected off
    /// the record. What the run could not clean up stays on it, and the guard
    /// tries again when the run ends.
    public func cleanedUp() {
        guard isUsed, !lock.withLock({ record.isEmpty }), let now = AttachedImage.all() else { return }
        update { record in
            record.folders.removeAll(where: \.isGone)
            record.images.removeAll { $0.attached(in: now) == nil }
        }
    }

    private var isUsed: Bool {
        lock.withLock { command != nil }
    }

    /// Without a guard the run is as good as it was before there was one, so
    /// one that does not start or does not read is only reported.
    private func update(_ change: (inout Record) -> Void) {
        lock.withLock {
            guard let command else { return }
            change(&record)
            if record.isEmpty, output == nil { return }
            do {
                let output = try output ?? Self.start(command)
                self.output = output
                try Self.write(JSONEncoder().encode(record) + Data([0x0A]), to: output)
                // The guard has read that nothing is left, and ends.
                if record.isEmpty { close() }
            } catch {
                fputs("warning: a disk image can stay attached if this command is stopped: \(error)\n", stderr)
                // The guard does nothing while this process still runs.
                close()
                self.command = nil
            }
        }
    }

    private func close() {
        if let output {
            Darwin.close(output)
        }
        output = nil
    }

    private static func start(_ command: (executable: URL, arguments: [String])) throws -> Int32 {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(ends[0]) }
        // A child that inherited this end would keep the guard waiting.
        _ = fcntl(ends[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(ends[1], F_SETNOSIGPIPE, 1)
        _ = fcntl(ends[1], F_SETFL, O_NONBLOCK)
        do {
            let pid = try VPhoneDetachedProcess.spawn(
                executable: command.executable,
                arguments: command.arguments,
                // Not the caller's folder: it can be on a volume that is unmounted.
                cwd: URL(fileURLWithPath: "/"),
                // Not the caller's output: whoever reads it waits for its end.
                logFile: URL(fileURLWithPath: "/dev/null"),
                disclaim: false,
                standardInput: ends[0],
            )
            Thread.detachNewThread {
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1, errno == EINTR {}
            }
            return ends[1]
        } catch {
            Darwin.close(ends[1])
            throw error
        }
    }

    /// Gives up after a second: a guard that does not read must not hold up
    /// the run.
    private static func write(_ data: Data, to output: Int32) throws {
        var rest = data[...]
        var waited = 0
        while !rest.isEmpty {
            let count = rest.withUnsafeBytes { Darwin.write(output, $0.baseAddress, $0.count) }
            if count > 0 {
                rest = rest.dropFirst(count)
            } else if errno == EAGAIN, waited < 100 {
                waited += 1
                usleep(10000)
            } else if errno != EINTR {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
        }
    }
}

// MARK: - Record

extension VPhoneWorkFolderGuard {
    /// The whole of it is written after every change, one line of JSON.
    struct Record: Codable, Equatable {
        var run = Run(pid: getpid())
        var folders: [Folder] = []
        var images: [Image] = []

        var isEmpty: Bool {
            folders.isEmpty && images.isEmpty
        }
    }

    /// The process that writes the record.
    struct Run: Codable, Equatable {
        let pid: pid_t
        let uniqueID: UInt64
        let session: pid_t

        init(pid: pid_t) {
            self.pid = pid
            // 0 is the kernel's: no process this guard could end has it as its parent.
            uniqueID = VPhoneProcessIdentity(pid: pid)?.uniqueID ?? 0
            session = getsid(pid)
        }
    }

    struct Folder: Codable, Equatable {
        let path: String
        let given: String
        let device: dev_t
        let inode: ino_t

        /// Nil for a symbolic link and for what is not a folder.
        init?(_ url: URL) {
            guard let found = Self.identity(url.path),
                  let path = resolved(url.path), path != "/",
                  let same = Self.identity(path), found == same
            else { return nil }
            self.path = path
            given = url.path
            device = found.device
            inode = found.inode
        }

        var exists: Bool {
            Self.identity(path).map { $0 == (device, inode) } ?? false
        }

        /// Not the opposite of `exists`: a folder with a volume mounted on it
        /// is another one for the system until the volume is unmounted.
        var isGone: Bool {
            var info = stat()
            return lstat(path, &info) != 0 && errno == ENOENT
        }

        func contains(_ other: String) -> Bool {
            other.hasPrefix(path + "/") || other.hasPrefix(given + "/")
        }

        func delete() throws {
            let url = URL(fileURLWithPath: path)
            try VPhoneConfinedDirectory.pin(absolutePath: url.deletingLastPathComponent().path)
                .removeFolder(url.lastPathComponent, device: device, inode: inode)
        }

        private static func identity(_ path: String) -> (device: dev_t, inode: ino_t)? {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            return (info.st_dev, info.st_ino)
        }
    }

    struct Image: Codable, Equatable {
        /// The file as `attach` gets it, and without symbolic links: `hdiutil`
        /// reports an image with the path it was attached with.
        let paths: Set<String>
        /// Nil while the image is being attached.
        var disk: String?
        /// The devices this file had already: not this run's.
        let before: [String]

        init(_ url: URL, attached images: [AttachedImage]) {
            let paths = Set([url.path, resolved(url.path) ?? url.path])
            self.paths = paths
            before = images.filter { paths.contains($0.path) }.map(\.disk)
        }

        func attached(in images: [AttachedImage]) -> AttachedImage? {
            images.first { paths.contains($0.path) && (disk == nil ? !before.contains($0.disk) : $0.disk == disk) }
        }
    }

    /// Without symbolic links. Nil when nothing is there.
    static func resolved(_ path: String) -> String? {
        realpath(path, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        }
    }
}

// MARK: - The guard process

public extension VPhoneWorkFolderGuard {
    /// Reads the record until the run closes the pipe, then cleans up what is
    /// still on it.
    static func run(input: Int32 = STDIN_FILENO) {
        // `killall vphone-cli` ends the run. The guard is still needed then,
        // and it ends by itself.
        for number in [SIGINT, SIGTERM, SIGHUP] {
            signal(number, SIG_IGN)
        }
        serve(FileHandle(fileDescriptor: input, closeOnDealloc: false), patience: 10)
    }

    internal static func serve(_ input: FileHandle, patience: TimeInterval) {
        guard let record = lastRecord(from: input), !record.isEmpty,
              // Only the process that started this one can have written it.
              VPhoneProcessIdentity(pid: getpid())?.parentID == record.run.uniqueID
        else { return }
        // A process closes its files before its children are handed to
        // launchd. One that goes on has only given up on the guard.
        guard hasEnded(record.run, within: patience) else { return }
        cleanUp(record)
    }

    private static func hasEnded(_ run: Run, within seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while getppid() == run.pid {
            guard Date() < deadline else { return false }
            usleep(20000)
        }
        return true
    }

    internal static func lastRecord(from input: FileHandle) -> Record? {
        // Every line is the whole record, so the last complete one counts.
        var last: Data?
        var pending = Data()
        // `availableData` is empty only at the end of the pipe.
        while case let chunk = input.availableData, !chunk.isEmpty {
            pending += chunk
            while let end = pending.firstIndex(of: 0x0A) {
                last = Data(pending[..<end])
                pending = Data(pending[pending.index(after: end)...])
            }
        }
        return last.flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
    }

    internal static func cleanUp(_ record: Record) {
        endProcesses(startedBy: record.run)
        for image in record.images {
            AttachedImage.all().flatMap(image.attached)?.eject()
        }
        guard let left = AttachedImage.all() else { return }
        for folder in record.folders where !left.contains(where: { folder.contains($0.path) }) {
            try? folder.delete()
        }
    }

    /// Ends what the run started and left behind, for example `aea`. A tool
    /// that attaches an image is let finish instead: the image could come
    /// after its end.
    private static func endProcesses(startedBy run: Run) {
        var asked: [UInt64: Date] = [:]
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            let left = VPhoneProcessIdentity.descendants(of: run.uniqueID, session: run.session)
            if left.isEmpty { return }
            for process in left where VPhoneGuestProcesses.arguments(of: process.pid)?.contains("attach") != true {
                if let since = asked[process.uniqueID] {
                    if Date().timeIntervalSince(since) > 5 { process.signal(SIGKILL) }
                } else {
                    asked[process.uniqueID] = Date()
                    process.signal(SIGTERM)
                }
            }
            usleep(50000)
        }
    }
}

// MARK: - Attached images

extension VPhoneWorkFolderGuard {
    struct AttachedImage: Equatable {
        let path: String
        /// `/dev/disk4`: the disk of the image, not the APFS container that
        /// the system adds for it.
        let disk: String

        /// Every attached image, also one whose file is deleted, or nil when
        /// the list cannot be read. `diskutil` has no such list.
        static func all() -> [AttachedImage]? {
            guard let result = try? VPhoneProcessRunner.runCapturing(
                URL(fileURLWithPath: "/usr/bin/hdiutil"), ["info", "-plist"], timeout: 10,
            ), result.succeeded else { return nil }
            return parse(Data(result.stdout.utf8))
        }

        static func parse(_ plist: Data) -> [AttachedImage]? {
            guard let root = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
                  let images = root["images"] as? [[String: Any]]
            else { return nil }
            return images.compactMap { image in
                guard let path = image["image-path"] as? String,
                      let entities = image["system-entities"] as? [[String: Any]]
                else { return nil }
                let disks = entities.filter { entity in
                    (entity["dev-entry"] as? String)?.range(of: "^/dev/disk[0-9]+$", options: .regularExpression) != nil
                }
                let scheme = disks.first { ($0["content-hint"] as? String)?.hasSuffix("_partition_scheme") == true }
                return ((scheme ?? disks.first)?["dev-entry"] as? String).map { AttachedImage(path: path, disk: $0) }
            }
        }

        var isAttached: Bool {
            Self.all()?.contains(self) == true
        }

        /// Every step asks first whether this file still has this device.
        func eject() {
            guard isAttached else { return }
            diskutil("eject", disk)
            guard isAttached else { return }
            diskutil("unmountDisk", "force", disk)
            guard isAttached else { return }
            diskutil("eject", disk)
        }

        private func diskutil(_ arguments: String...) {
            _ = try? VPhoneProcessRunner.runCapturing(URL(fileURLWithPath: "/usr/sbin/diskutil"), arguments, timeout: 60)
        }
    }
}
