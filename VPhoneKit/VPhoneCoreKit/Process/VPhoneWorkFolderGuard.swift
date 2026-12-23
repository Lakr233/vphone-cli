import Darwin
import Foundation

/// What a run as root becomes when it is stopped. Nil while nothing is recorded.
private nonisolated(unsafe) var cleanUpCommand: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?

/// The argument that tells it the signal: two digits, in the same place for
/// every ``cleanUpCommand``.
private nonisolated(unsafe) var cleanUpSignal: UnsafeMutablePointer<CChar>?

/// Only what is allowed in a signal handler. `execv` ends every other thread, so
/// the run does not go on beside its clean-up: it could eject a device number
/// that belongs to somebody else's image by then.
private func replaceWithCleanUp(stoppedBy number: Int32) {
    if let command = cleanUpCommand, let digits = cleanUpSignal {
        digits[0] = CChar(48 + number / 10)
        digits[1] = CChar(48 + number % 10)
        execv(command[0], command)
    }
    // As without a record.
    signal(number, SIG_DFL)
    kill(getpid(), number)
}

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
/// record and touches nothing that is not in it. It sends no signal to any
/// process, so it cannot end a machine; it waits for the tools of the run.
///
/// - Images the run attached, known by file and device together, and looked up
///   again right before the ejection, since device numbers are given anew.
/// - Temporary folders the run made, known by path and inode. No symbolic link
///   is followed, neither in the path nor below it.
///
/// Nothing left in the record ends the guard, so none runs beside a machine.
///
/// A run as root, which Launchpad's helper starts for `cfw install`, has no
/// guard. It does the same itself when it is stopped by SIGINT, as from Stop
/// Creating, SIGTERM or SIGHUP: ``finish(_:stoppedBy:)``.
public final class VPhoneWorkFolderGuard: @unchecked Sendable {
    public static let shared = VPhoneWorkFolderGuard()

    private let lock = NSLock()
    private var command: (executable: URL, arguments: [String])?
    private var isRoot = false
    /// How long this run still waits for the guards of others, in all.
    private var patience: TimeInterval = 10
    private var output: Int32?
    /// What the signals did before, while a run as root catches them.
    private var caught: [(signal: Int32, former: sig_t?)] = []
    private var record = Record()

    /// The command that calls ``run(input:)``, or ``finish(_:stoppedBy:)`` with
    /// a signal and a record as further arguments. Until it is set nothing is
    /// recorded: only `vphone-cli` sets it, not the tests or the VM process.
    public func use(executable: URL, arguments: [String]) {
        use(executable: executable, arguments: arguments, isRoot: geteuid() == 0)
    }

    func use(executable: URL, arguments: [String], isRoot: Bool) {
        lock.withLock {
            command = (executable, arguments)
            self.isRoot = isRoot
        }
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
        guard let command = lock.withLock({ command }) else { return try attach() }
        let waited = Self.waitForOthers(command.arguments, atMost: lock.withLock { patience })
        lock.withLock { patience -= waited }
        guard let before = AttachedImage.seen() else {
            // The image could be somebody else's, so it is not recorded.
            Self.warn("the list of attached images cannot be read")
            return try attach()
        }
        let image = Image(image, attached: before)
        update { $0.images.append(image) }
        defer {
            var wasRead = false
            var attached: AttachedImage?
            _ = Self.haveEnded(atMost: 1) {
                guard let now = AttachedImage.all() else { return true }
                wasRead = true
                attached = image.attached(in: now)
                return attached == nil
            }
            update { record in
                guard wasRead, let index = record.images.lastIndex(of: image) else { return }
                if let attached {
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
        guard isUsed, !lock.withLock({ record.isEmpty }) else { return }
        let gone = lock.withLock { record.images }.filter(\.isGone)
        update { record in
            record.folders.removeAll(where: \.isGone)
            record.images.removeAll(where: gone.contains)
        }
    }

    /// Takes them off the record though they may still be there. For a run that
    /// goes on with something that must not end with it, such as a machine.
    public func forget(_ folder: URL, _ image: URL) {
        guard isUsed, !lock.withLock({ record.isEmpty }) else { return }
        update { record in
            record.folders.removeAll { $0.given == folder.path }
            record.images.removeAll { $0.paths.contains(image.path) }
        }
    }

    /// For a message about something the run could not clean up.
    public var note: String {
        lock.withLock { output == nil ? "" : " (vphone-cli tries again when this command has ended)" }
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
            if isRoot {
                record.isEmpty ? stopListening() : listen(command)
                return
            }
            if record.isEmpty, output == nil { return }
            do {
                let output = try output ?? Self.start(command)
                self.output = output
                try Self.write(JSONEncoder().encode(record) + Data([0x0A]), to: output)
                // The guard has read that nothing is left, and ends.
                if record.isEmpty { close() }
            } catch {
                Self.warn("\(error)")
                // The guard does nothing while this process still runs.
                close()
                self.command = nil
            }
        }
    }

    private static func warn(_ reason: String) {
        fputs("warning: a disk image can stay attached if this command is stopped: \(reason)\n", stderr)
    }

    /// Waits for the guards of runs that have ended, and says how long. One of
    /// them may be about to eject the very file this run attaches, for example
    /// `Disk.img` when a command is stopped and started again at once: the
    /// second attach would get the device of the first.
    static func waitForOthers(_ arguments: [String], atMost seconds: TimeInterval) -> TimeInterval {
        let began = Date()
        _ = haveEnded(atMost: seconds) {
            let running = VPhoneGuestProcesses.allPIDs().compactMap(VPhoneProcessIdentity.init)
            let known = Set(running.map(\.uniqueID))
            return running.contains { process in
                !known.contains(process.parentID)
                    && VPhoneGuestProcesses.arguments(of: process.pid).map { Array($0.dropFirst()) } == arguments
            }
        }
        return Date().timeIntervalSince(began)
    }

    // MARK: As root

    private func listen(_ command: (executable: URL, arguments: [String])) {
        guard let json = try? JSONEncoder().encode(record) else { return }
        if cleanUpSignal == nil { cleanUpSignal = strdup("00") }
        let arguments = ([command.executable.path] + command.arguments).map { strdup($0) }
            + [cleanUpSignal, strdup(String(decoding: json, as: UTF8.self)), nil]
        // The former one is not freed: the handler may be reading it.
        let new = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: arguments.count)
        new.initialize(from: arguments, count: arguments.count)
        cleanUpCommand = new

        guard caught.isEmpty else { return }
        for number in [SIGHUP, SIGINT, SIGTERM] {
            // Caught and not ignored: the tools this run starts would inherit that.
            let former = signal(number, replaceWithCleanUp)
            // The caller wants it ignored, as `nohup` and a script's `&` do.
            if unsafeBitCast(former, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self) {
                signal(number, SIG_IGN)
            } else {
                caught.append((number, former))
            }
        }
    }

    private func stopListening() {
        for (number, former) in caught {
            signal(number, former)
        }
        caught = []
        cleanUpCommand = nil
    }

    /// The clean-up of a run as root, in the same process: it ends as the run
    /// would have, by the signal `number`.
    public static func finish(_ json: String, stoppedBy number: Int32) {
        guard [SIGHUP, SIGINT, SIGTERM].contains(number) else { return }
        // A closing Terminal window can send it more than once. Another SIGINT
        // or SIGTERM ends the clean-up at once.
        signal(SIGHUP, SIG_IGN)
        // Blocked since the handler that led here.
        var stopped = sigset_t()
        sigemptyset(&stopped)
        sigaddset(&stopped, number)
        sigprocmask(SIG_UNBLOCK, &stopped, nil)
        if let record = try? JSONDecoder().decode(Record.self, from: Data(json.utf8)), record.run.pid == getpid() {
            fputs("vphone-cli was stopped. It ejects its disk images and deletes its work folders; stop it again to leave them.\n", stderr)
            cleanUp(record, toolsMayGoOn: true)
        }
        signal(number, SIG_DFL)
        kill(getpid(), number)
    }

    // MARK: The guard process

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
            // 0 is the kernel's: no tool of a run has it as its parent.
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

        /// Not for one that is being attached: ``attaching(_:_:)`` finds out
        /// what becomes of it.
        var isGone: Bool {
            guard let disk else { return false }
            return AttachedImage.holding(disk).map { !paths.contains($0.path) } ?? true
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
        guard haveEnded(atMost: patience, { getppid() == record.run.pid }) else { return }
        cleanUp(record)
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

    /// Sends no signal to any process. A tool that is just attaching an image is
    /// waited for, because the image comes with its end. Others, such as `aea`,
    /// end by themselves; as long as one goes on, the folders stay, unless
    /// `toolsMayGoOn`: then it writes into a deleted file until it ends.
    internal static func cleanUp(_ record: Record, toolsMayGoOn: Bool = false, patience: TimeInterval = 600) {
        _ = haveEnded(atMost: 60) {
            tools(of: record.run).contains { VPhoneGuestProcesses.arguments(of: $0.pid)?.contains("attach") == true }
        }
        let images = record.images.compactMap { image in
            let attached = attachment(of: image)
            attached?.eject()
            return attached
        }
        guard toolsMayGoOn || haveEnded(atMost: patience, { !tools(of: record.run).isEmpty }),
              let seen = AttachedImage.seen() else { return }
        let left = seen + images.filter(\.isAttached)
        for folder in record.folders where !left.contains(where: { folder.contains($0.path) }) {
            // Something can still be written into it as root.
            _ = haveEnded(atMost: 3) {
                try? folder.delete()
                return folder.exists
            }
        }
    }

    private static func tools(of run: Run) -> [VPhoneProcessIdentity] {
        VPhoneProcessIdentity.descendants(of: run.uniqueID, session: run.session)
    }

    private static func haveEnded(atMost seconds: TimeInterval, _ goesOn: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while goesOn() {
            guard Date() < deadline else { return false }
            usleep(100_000)
        }
        return true
    }

    /// An `attach` that was killed can still bring its image, measured 1.5
    /// seconds later. So an image whose device the run did not get to know is
    /// looked for again for three seconds.
    private static func attachment(of image: Image) -> AttachedImage? {
        if let disk = image.disk {
            return AttachedImage.holding(disk).flatMap { image.paths.contains($0.path) ? $0 : nil }
        }
        var attached: AttachedImage?
        _ = haveEnded(atMost: 3) {
            attached = AttachedImage.all().flatMap(image.attached)
            return attached == nil
        }
        return attached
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
        /// the list cannot be read. `diskutil` has no such list. Tried more than
        /// once: it can fail while an image is just coming or going.
        ///
        /// One list proves that an image is attached, never that it is not: 58 of
        /// 2948 left out an attached one, with status 0, while others came and
        /// went. For that there are ``holding(_:look:)`` and ``seen()``.
        static func all() -> [AttachedImage]? {
            for attempt in 0 ..< 5 {
                if attempt > 0 { usleep(200_000) }
                if let result = try? VPhoneProcessRunner.runCapturing(
                    URL(fileURLWithPath: "/usr/bin/hdiutil"), ["info", "-plist"], timeout: 10,
                ), result.succeeded, let images = parse(Data(result.stdout.utf8)) {
                    return images
                }
            }
            return nil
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

        /// What at least one of two lists names.
        static func seen() -> [AttachedImage]? {
            guard let first = all() else { return nil }
            usleep(100_000)
            return first + (all() ?? []).filter { !first.contains($0) }
        }

        /// The image `disk` belongs to now. Nil when the system has no such
        /// device any more, which it says at once and reliably, or when no list
        /// names it for three seconds: then it is not the device of an image.
        static func holding(_ disk: String, look: () -> [AttachedImage]? = all) -> AttachedImage? {
            var image: AttachedImage?
            _ = haveEnded(atMost: 3) {
                guard access(disk, F_OK) == 0 else { return false }
                image = look()?.first { $0.disk == disk }
                return image == nil
            }
            return image
        }

        var isAttached: Bool {
            Self.holding(disk) == self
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
