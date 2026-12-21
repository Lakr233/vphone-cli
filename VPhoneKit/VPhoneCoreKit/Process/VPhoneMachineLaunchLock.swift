import Darwin
import Foundation

/// Held by the CLI running the VM. Lock the machine directory itself so aliases
/// share a lock and a config.plist rewrite cannot replace the locked inode.
public final class VPhoneMachineLaunchLock {
    static let childDescriptor: Int32 = 3
    let descriptor: Int32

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

    deinit {
        // An inherited duplicate keeps the flock until the last close.
        close(descriptor)
    }
}
