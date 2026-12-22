import Darwin
import Foundation

/// Held by the CLI running the VM. Lock the machine directory itself so aliases
/// share a lock and a config.plist rewrite cannot replace the locked inode.
public final class VPhoneMachineLaunchLock {
    static let childDescriptor: Int32 = 3
    private(set) var descriptor: Int32

    public init(directory: URL, inherited: Bool = false) throws {
        let fd: Int32
        if inherited {
            fd = Self.childDescriptor
            var inheritedDirectory = stat()
            var target = stat()
            guard fstat(fd, &inheritedDirectory) == 0, stat(directory.path, &target) == 0,
                  target.st_mode & S_IFMT == S_IFDIR,
                  inheritedDirectory.st_dev == target.st_dev, inheritedDirectory.st_ino == target.st_ino
            else { throw POSIXError(.EBADF) }
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw POSIXError(.EBADF) }
        } else {
            fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let error = errno
            close(fd)
            throw POSIXError(.init(rawValue: error) ?? .EIO)
        }
        descriptor = fd
    }

    /// Errors returned by external or network filesystems that do not support
    /// `flock` on directories.
    public static func isUnsupportedFilesystemError(_ error: POSIXError) -> Bool {
        let code = error.code.rawValue
        return code == ENOTSUP || code == EOPNOTSUPP || code == ENOLCK
    }

    /// Non-blocking probe for whether another open file description holds an
    /// exclusive launch lock on `directory`. Best-effort: returns `false` if
    /// the directory cannot be opened or the filesystem does not support
    /// `flock`.
    public static func isHeld(directory: URL) -> Bool {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 {
            return false
        }
        return errno == EWOULDBLOCK
    }

    /// Releases this handle's descriptor immediately. Safe to call more than
    /// once; an inherited duplicate in a child process retains the lock until
    /// the last descriptor for the open file description is closed.
    public func release() {
        guard descriptor >= 0 else { return }
        let fd = descriptor
        descriptor = -1
        close(fd)
    }

    deinit {
        release()
    }
}
