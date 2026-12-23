import Darwin
import Foundation

// MARK: - VPhoneWorkFolderGuard

/// Cleans up for a run that ends before its own clean-up.
///
/// `fw patch`, `cfw install` and other steps attach disk images, mostly from
/// temporary folders, and eject them when they return. A run that is stopped
/// (Stop Creating in Launchpad, Ctrl-C) or killed does not get that far. Its
/// images stay attached and hold the space of their files, even once those
/// are deleted, until the Mac restarts.
///
/// The first `watch` starts a guard: this executable again, in a session of
/// its own, reading a pipe whose only other end is held here. The system
/// closes that end however this process ends. The guard then ends the tools
/// this process left behind, ejects the images attached from the watched
/// places and deletes the temporary folders. It exits once nothing is watched.
public final class VPhoneWorkFolderGuard: @unchecked Sendable {
    public static let shared = VPhoneWorkFolderGuard()

    private let lock = NSLock()
    private var command: (executable: URL, arguments: [String])?
    private var output: FileHandle?
    /// What is watched, by the path it was given with.
    private var watched: [String: Place] = [:]

    /// The command that calls ``run(input:)``. Until it is set, `watch` does
    /// nothing: only `vphone-cli` sets it, not the tests or the VM process.
    public func use(executable: URL, arguments: [String]) {
        lock.withLock { command = (executable, arguments) }
    }

    /// Has the images attached from `url` (a folder or one image file, which
    /// must exist) ejected if this process ends before `release`. Images that
    /// are attached from there already are left alone. With `deleting`, `url`
    /// is a temporary folder of this run and is deleted too.
    ///
    /// Without a guard the run is as good as before, so a guard that does not
    /// start is only reported.
    public func watch(_ url: URL, deleting: Bool = false) {
        lock.withLock {
            guard let command, watched[url.path] == nil, let place = Place(url, deleting: deleting) else { return }
            do {
                let output = try output ?? Self.start(command)
                self.output = output
                try Self.send(Message(watch: place), to: output)
                watched[url.path] = place
            } catch {
                fputs("warning: a disk image can stay attached if this command is stopped: \(error)\n", stderr)
                close()
            }
        }
    }

    /// Ends `watch` once the run has cleaned up. A temporary folder that still
    /// exists stays watched, and so does a place with an image that is still
    /// attached: the guard tries again when this process ends.
    public func release(_ url: URL) {
        lock.withLock {
            guard let output, let place = watched[url.path] else { return }
            guard place.deleting ? !Self.exists(place.path) : !AttachedImage.all().contains(where: { place.isOurs($0.path) }) else { return }
            watched[url.path] = nil
            if watched.isEmpty {
                close()
            } else {
                try? Self.send(Message(release: place.path), to: output)
            }
        }
    }

    private func close() {
        try? output?.close()
        output = nil
        watched = [:]
    }

    private static func start(_ command: (executable: URL, arguments: [String])) throws -> FileHandle {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(ends[0]) }
        // A child that inherited this end would keep the guard waiting.
        _ = fcntl(ends[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(ends[1], F_SETNOSIGPIPE, 1)
        let output = FileHandle(fileDescriptor: ends[1], closeOnDealloc: true)
        let pid = try VPhoneDetachedProcess.spawn(
            executable: command.executable,
            arguments: command.arguments,
            // Not the caller's folder: it can be on a volume that is unmounted.
            cwd: URL(fileURLWithPath: "/"),
            logFile: URL(fileURLWithPath: "/dev/null"),
            disclaim: false,
            standardInput: ends[0],
        )
        Thread.detachNewThread {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        }
        return output
    }

    private static func send(_ message: Message, to output: FileHandle) throws {
        try output.write(contentsOf: JSONEncoder().encode(message) + Data([0x0A]))
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }
}

// MARK: - Watched places

extension VPhoneWorkFolderGuard {
    /// One line on the pipe.
    struct Message: Codable {
        var watch: Place?
        var release: String?
    }

    struct Place: Codable, Equatable {
        /// Without symbolic links, as `hdiutil` reports an image.
        let path: String
        /// As the tools of the run get it.
        let given: String
        let deleting: Bool
        /// The images that were attached from here before.
        let attachedBefore: [String]

        /// Nil when `url` does not exist.
        init?(_ url: URL, deleting: Bool) {
            guard let path = Self.resolved(url.path), path != "/" else { return nil }
            self.path = path
            given = url.path
            self.deleting = deleting
            attachedBefore = deleting ? [] : AttachedImage.all().map(\.path).filter { Self.is($0, at: path) }
        }

        /// Whether the image at `image` was attached from here by this run.
        func isOurs(_ image: String) -> Bool {
            contains(image) && !attachedBefore.contains(image)
        }

        /// Whether `other` is this place or lies in it.
        func contains(_ other: String) -> Bool {
            Self.is(other, at: path) || Self.is(other, at: given)
        }

        static func `is`(_ other: String, at place: String) -> Bool {
            other == place || other.hasPrefix(place + "/")
        }

        static func resolved(_ path: String) -> String? {
            realpath(path, nil).map { pointer in
                defer { free(pointer) }
                return String(cString: pointer)
            }
        }
    }
}

// MARK: - The guard process

public extension VPhoneWorkFolderGuard {
    /// Reads what to watch until the run closes the pipe, then cleans up what
    /// is still watched.
    static func run(input: Int32 = STDIN_FILENO) {
        // `killall vphone-cli` ends the run. The guard is still needed then,
        // and it ends by itself.
        for number in [SIGINT, SIGTERM, SIGHUP] {
            signal(number, SIG_IGN)
        }
        let run = getppid()
        let places = places(from: FileHandle(fileDescriptor: input, closeOnDealloc: false))
        guard !places.isEmpty else { return }
        // A process closes its files before its children are handed to launchd.
        for _ in 0 ..< 100 where getppid() == run {
            usleep(50000)
        }
        cleanUp(places)
    }

    internal static func places(from input: FileHandle) -> [Place] {
        var places: [Place] = []
        var pending = Data()
        // `availableData` is empty only at the end of the pipe.
        while case let chunk = input.availableData, !chunk.isEmpty {
            pending += chunk
            while let end = pending.firstIndex(of: 0x0A) {
                let message = try? JSONDecoder().decode(Message.self, from: Data(pending[..<end]))
                pending = Data(pending[pending.index(after: end)...])
                if let place = message?.watch {
                    places.append(place)
                }
                if let path = message?.release {
                    places.removeAll { $0.path == path }
                }
            }
        }
        return places
    }

    internal static func cleanUp(_ places: [Place]) {
        let isOurs = { (path: String) in places.contains { $0.isOurs(path) } }
        // Taken at once: a new run on the same machine can attach its own
        // images while the tools of the ended one are waited for.
        var images = Set(AttachedImage.all().map(\.path).filter(isOurs))
        images.formUnion(endTools(of: places))
        images.formUnion(AttachedImage.all().map(\.path).filter { path in places.contains { $0.deleting && $0.contains(path) } })
        for image in AttachedImage.all() where images.contains(image.path) {
            image.eject()
        }
        let left = AttachedImage.all().map(\.path)
        for place in places where place.deleting && !left.contains(where: place.contains) {
            let url = URL(fileURLWithPath: place.path)
            // Follows no link and does not enter a volume that is still mounted.
            _ = try? VPhoneConfinedDirectory.pin(absolutePath: url.deletingLastPathComponent().path)
                .removeItem(url.lastPathComponent)
        }
    }

    /// Ends the tools the run left behind: processes without a parent that
    /// were given a path in `places`. One that attaches an image is let
    /// finish, since the image can come after its end otherwise. Returns the
    /// images those attached.
    private static func endTools(of places: [Place]) -> Set<String> {
        var images = Set<String>()
        var asked: [pid_t: Date] = [:]
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            let tools = VPhoneGuestProcesses.orphans().filter { tool in
                tool.pid != getpid() && tool.arguments.contains { argument in places.contains { $0.contains(argument) } }
            }
            if tools.isEmpty { break }
            for tool in tools {
                if tool.arguments.contains("attach") {
                    images.formUnion(tool.arguments.compactMap(Place.resolved))
                } else if let since = asked[tool.pid] {
                    if Date().timeIntervalSince(since) > 5 { kill(tool.pid, SIGKILL) }
                } else {
                    asked[tool.pid] = Date()
                    kill(tool.pid, SIGTERM)
                }
            }
            usleep(100_000)
        }
        return images
    }
}

// MARK: - Attached images

extension VPhoneWorkFolderGuard {
    struct AttachedImage: Equatable {
        let path: String
        /// `/dev/disk4`, the disk of the image itself before the APFS
        /// container that the system adds for it.
        let disks: [String]

        /// Every attached image, also one whose file is deleted. `diskutil`
        /// has no such list.
        static func all() -> [AttachedImage] {
            guard let result = try? VPhoneProcessRunner.runCapturing(
                URL(fileURLWithPath: "/usr/bin/hdiutil"), ["info", "-plist"], timeout: 60,
            ), result.succeeded else { return [] }
            return parse(Data(result.stdout.utf8))
        }

        static func parse(_ plist: Data) -> [AttachedImage] {
            let root = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
            return (root?["images"] as? [[String: Any]] ?? []).compactMap { image in
                guard let path = image["image-path"] as? String else { return nil }
                let entities = image["system-entities"] as? [[String: Any]] ?? []
                let disks = entities.compactMap { entity -> (name: String, isScheme: Bool)? in
                    guard let name = entity["dev-entry"] as? String,
                          name.range(of: "^/dev/disk[0-9]+$", options: .regularExpression) != nil
                    else { return nil }
                    return (name, (entity["content-hint"] as? String)?.hasSuffix("_partition_scheme") == true)
                }
                return AttachedImage(path: path, disks: disks.filter(\.isScheme).map(\.name) + disks.filter { !$0.isScheme }.map(\.name))
            }
        }

        /// Asks after every step whether the image is gone: the number of an
        /// ejected disk can belong to another image right away.
        func eject() {
            for force in [false, true] {
                for disk in disks {
                    guard Self.all().contains(where: { $0.path == path && $0.disks.first == disks.first }) else { return }
                    if force { Self.diskutil("unmountDisk", "force", disk) }
                    Self.diskutil("eject", disk)
                }
            }
        }

        private static func diskutil(_ arguments: String...) {
            _ = try? VPhoneProcessRunner.runCapturing(URL(fileURLWithPath: "/usr/sbin/diskutil"), arguments, timeout: 60)
        }
    }
}
