import Darwin
import Foundation

// MARK: - Unix Socket

/// A client connection to a Unix-domain stream socket by path: the one place
/// that packs a `sockaddr_un`. Used for a VM's control socket, `vphone.sock`,
/// both to talk to it and to tell a live VM from a stale socket file.
public enum VPhoneUnixSocket {
    /// A socket path identified by its device and inode at bind time, so cleanup
    /// never unlinks a socket another instance later bound at the same path.
    public struct BoundPath: Sendable {
        let path: String
        private let device: dev_t
        private let inode: ino_t

        public init?(_ path: String) {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else { return nil }
            self.path = path
            device = info.st_dev
            inode = info.st_ino
        }

        private func matchesPath() -> Bool {
            var info = stat()
            return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK
                && info.st_dev == device && info.st_ino == inode
        }

        /// Sets socket permissions without following symlinks and confirms the
        /// path still names this bound socket. Returns `0` on success or a
        /// POSIX errno if the entry was replaced or `lchmod` failed.
        public func chmodIfUnchanged(_ mode: mode_t) -> Int32 {
            guard matchesPath() else { return ENOENT }
            guard lchmod(path, mode) == 0 else { return errno }
            guard matchesPath() else { return ENOENT }
            return 0
        }

        public func unlinkIfUnchanged() {
            guard matchesPath() else { return }
            _ = Darwin.unlink(path)
        }
    }

    /// A managed child may exit before it can unlink its own socket.
    public static func removeStale(at path: String) {
        removeStale(at: path, otherUsersRunMachine: VPhoneGuestProcesses.otherUsersRunMachine)
    }

    static func removeStale(at path: String, otherUsersRunMachine: () -> Bool) {
        guard let entry = BoundPath(path), !isLive(path, otherUsersRunMachine: otherUsersRunMachine) else { return }
        entry.unlinkIfUnchanged()
    }

    /// Whether a VM serves the socket file at `path`. A `connect` that fails
    /// with ECONNREFUSED or ENOENT says that none does: the file is what a VM
    /// that exited leaves behind. EACCES says it while no other user runs a
    /// machine: a VM started under sudo owns its sockets as root, so it
    /// refuses this user while it runs, and the files answer the same once it
    /// was killed. Any other failure counts as live.
    static func isLive(
        _ path: String,
        otherUsersRunMachine: () -> Bool = VPhoneGuestProcesses.otherUsersRunMachine,
    ) -> Bool {
        switch connect(to: path) {
        case let .success(fd):
            close(fd)
            return true
        case .failure(.connect(EACCES)):
            return otherUsersRunMachine()
        case let .failure(.connect(failure)):
            return failure != ECONNREFUSED && failure != ENOENT
        case .failure(.pathTooLong), .failure(.socket):
            // A socket that cannot be probed (a path too long for sun_path, or
            // no descriptor to probe with) is there all the same, and calling
            // it stale would let a clone or revert copy or replace the state
            // files of a running guest, so it counts as live; removing a stale
            // one by hand clears the refusal.
            return true
        }
    }

    public enum ConnectError: Error, Equatable {
        /// The path does not fit `sun_path` with its terminating NUL.
        case pathTooLong
        /// `socket(2)` failed, with its errno.
        case socket(Int32)
        /// `connect(2)` failed, with its errno: ECONNREFUSED for a socket
        /// file nobody listens on, ENOENT for no file, EACCES for one this
        /// user may not write.
        case connect(Int32)
    }

    /// A connected descriptor, which the caller closes. A path too long for
    /// `sun_path` is reached through ``withAddressablePath(_:_:)``.
    public static func connect(to path: String) -> Result<Int32, ConnectError> {
        connect(to: path, deadline: nil)
    }

    /// With a deadline, connect without blocking and keep the returned socket
    /// nonblocking for the rest of the timed request.
    static func connect(to path: String, deadline: ContinuousClock.Instant?) -> Result<Int32, ConnectError> {
        withAddressablePath(path) { connectDirectly(to: $0, deadline: deadline) }
    }

    static func wait(for fd: Int32, events: Int16, until deadline: ContinuousClock.Instant) -> Bool {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        while true {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return false }
            // These deadlines cover a ping of at most two seconds. Round up the
            // fractional millisecond; recheck the clock after poll returns.
            let milliseconds = (remaining / .milliseconds(1)).rounded(.up)
            let result = poll(&descriptor, 1, Int32(milliseconds))
            if result < 0, errno == EINTR { continue }
            return result > 0 && ContinuousClock.now < deadline
        }
    }

    /// The bytes `sun_path` holds, terminating NUL included.
    public static let maximumPathLength = MemoryLayout.size(ofValue: sockaddr_un().sun_path)

    /// Runs `body` with a path to the socket file at `path` that fits
    /// `sun_path`: `path` itself when it does, otherwise the same file reached
    /// through a symbolic link to its folder, in a private (0700) folder under
    /// `/tmp` that is removed afterwards. The kernel follows the link, so a
    /// socket bound or connected through it is the one at `path`. A template
    /// being built lives deep in `.templates/.building-…/`, past the 104 bytes.
    /// When no such folder can be made, `body` gets `path` and fails as before.
    public static func withAddressablePath<T>(_ path: String, _ body: (String) throws -> T) rethrows -> T {
        guard path.utf8CString.count > maximumPathLength else { return try body(path) }
        var template = Array("/tmp/vphone.XXXXXX".utf8CString)
        // mkdtemp returns a pointer into the template, and `&template` lends
        // only a buffer that ends with the call: read the name while it is
        // still pinned.
        let created = template.withUnsafeMutableBufferPointer { buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        }
        guard let folder = created else { return try body(path) }
        let link = folder + "/d"
        let target = (path as NSString).deletingLastPathComponent
        defer {
            unlink(link)
            rmdir(folder)
        }
        guard symlink(target, link) == 0 else { return try body(path) }
        return try body(link + "/" + (path as NSString).lastPathComponent)
    }

    private static func connectDirectly(to path: String, deadline: ContinuousClock.Instant?) -> Result<Int32, ConnectError> {
        let bytes = path.utf8CString
        var address = sockaddr_un()
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            return .failure(.pathTooLong)
        }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in bytes.enumerated() {
                buffer[index] = UInt8(bitPattern: byte)
            }
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(.socket(errno)) }
        if deadline != nil, fcntl(fd, F_SETFL, O_NONBLOCK) == -1 {
            let failure = errno
            close(fd)
            return .failure(.socket(failure))
        }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if connected == 0 { return .success(fd) }
        var failure = errno
        if let deadline, failure == EINPROGRESS {
            failure = ETIMEDOUT
            if wait(for: fd, events: Int16(POLLOUT), until: deadline) {
                var length = socklen_t(MemoryLayout<Int32>.size)
                if getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length) == -1 { failure = errno }
                if failure == 0 { return .success(fd) }
            }
        }
        close(fd)
        return .failure(.connect(failure))
    }
}
