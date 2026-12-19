import Darwin
import Foundation

// MARK: - VPhoneAPFSInodeAttributes

/// On-disk POSIX ownership and mode bits of an APFS inode (`j_inode_val_t`).
public struct VPhoneAPFSInodeAttributes: Equatable, Sendable {
    public var uid: uid_t
    public var gid: gid_t
    public var mode: mode_t

    public init(uid: uid_t, gid: gid_t, mode: mode_t) {
        self.uid = uid
        self.gid = gid
        self.mode = mode
    }

    public var permissionBits: mode_t {
        mode & 0o7777
    }
}

// MARK: - VPhoneAPFSVolumeSelector

/// Selects a volume inside an APFS container (either a whole-file container or
/// an `Apple_APFS` partition inside a GPT disk image).
public enum VPhoneAPFSVolumeSelector: Equatable, Sendable {
    /// First active volume in the container (for single-volume OS/Cryptex DMGs).
    case first
    /// 0-based index into the container's volume array.
    case index(Int)
    /// Match `apfs_vol_role` bitmask.
    case role(UInt16)
    /// Exact match on `apfs_volname`.
    case name(String)
    /// Exact match on `apfs_vol_uuid` (`VolumeUUID` in `diskutil apfs list -plist`).
    case uuid(UUID)
}

// MARK: - VPhoneAPFSOwnershipLedger

/// Tracks true on-disk `(uid, gid, mode)` across an unprivileged `noowners`
/// APFS mount so `VPhoneConfinedDirectory` reads real guest ownership during
/// patching and `VPhoneAPFSInodeTable` writes the final ownership back after
/// unmount.
public final class VPhoneAPFSOwnershipLedger: @unchecked Sendable {
    public let defaultOwner: (uid: uid_t, gid: gid_t)

    private let lock = NSLock()
    private let originalInodes: [UInt64: VPhoneAPFSInodeAttributes]
    private var pendingUpdates: [UInt64: VPhoneAPFSInodeAttributes] = [:]

    public init(
        originalInodes: [UInt64: VPhoneAPFSInodeAttributes] = [:],
        defaultOwner: (uid: uid_t, gid: gid_t) = (0, 0),
    ) {
        self.originalInodes = originalInodes
        self.defaultOwner = defaultOwner
    }

    public func originalAttributes(forInode inode: UInt64) -> VPhoneAPFSInodeAttributes? {
        originalInodes[inode]
    }

    public func pendingAttributes(forInode inode: UInt64) -> VPhoneAPFSInodeAttributes? {
        lock.lock()
        defer { lock.unlock() }
        return pendingUpdates[inode]
    }

    public func effectiveAttributes(for metadata: stat) -> VPhoneAPFSInodeAttributes {
        let inode = UInt64(metadata.st_ino)
        let fileType = metadata.st_mode & S_IFMT
        lock.lock()
        let pending = pendingUpdates[inode]
        lock.unlock()
        if let pending {
            return VPhoneAPFSInodeAttributes(
                uid: pending.uid,
                gid: pending.gid,
                mode: fileType | (pending.mode & 0o7777),
            )
        }
        if let original = originalInodes[inode] {
            return VPhoneAPFSInodeAttributes(
                uid: original.uid,
                gid: original.gid,
                mode: fileType | (original.mode & 0o7777),
            )
        }
        return VPhoneAPFSInodeAttributes(
            uid: defaultOwner.uid,
            gid: defaultOwner.gid,
            mode: metadata.st_mode,
        )
    }

    public func record(inode: UInt64, uid: uid_t, gid: gid_t, mode: mode_t) {
        lock.lock()
        let existingType = (pendingUpdates[inode]?.mode ?? originalInodes[inode]?.mode ?? mode) & S_IFMT
        pendingUpdates[inode] = VPhoneAPFSInodeAttributes(
            uid: uid,
            gid: gid,
            mode: existingType | (mode & 0o7777),
        )
        lock.unlock()
    }

    public func recordOwner(inode: UInt64, uid: uid_t, gid: gid_t, fallbackMode: mode_t = 0) {
        lock.lock()
        let existingMode = pendingUpdates[inode]?.mode ?? originalInodes[inode]?.mode ?? fallbackMode
        pendingUpdates[inode] = VPhoneAPFSInodeAttributes(
            uid: uid,
            gid: gid,
            mode: existingMode,
        )
        lock.unlock()
    }

    public func recordMode(inode: UInt64, mode: mode_t) {
        lock.lock()
        let existing = pendingUpdates[inode] ?? originalInodes[inode]
        let uid = existing?.uid ?? defaultOwner.uid
        let gid = existing?.gid ?? defaultOwner.gid
        let existingType = (existing?.mode ?? mode) & S_IFMT
        pendingUpdates[inode] = VPhoneAPFSInodeAttributes(
            uid: uid,
            gid: gid,
            mode: existingType | (mode & 0o7777),
        )
        lock.unlock()
    }

    public func snapshotOriginalInodes() -> [UInt64: VPhoneAPFSInodeAttributes] {
        originalInodes
    }

    public func snapshotPendingUpdates() -> [UInt64: VPhoneAPFSInodeAttributes] {
        lock.lock()
        defer { lock.unlock() }
        return pendingUpdates
    }
}

// MARK: - VPhoneAPFSInodeTableError

public enum VPhoneAPFSInodeTableError: Error, CustomStringConvertible, Sendable {
    case cannotOpen(URL, errno: Int32)
    case cannotAccess(URL, operation: String, errno: Int32)
    case invalidContainer(String)
    case volumeNotFound(String)
    case corruptedBTree(String)
    case encryptedVolumeUnsupported(String)

    public var description: String {
        switch self {
        case let .cannotOpen(url, err):
            "Unable to open \(url.path): \(String(cString: strerror(err)))."
        case let .cannotAccess(url, op, err):
            "Unable to \(op) \(url.path): \(String(cString: strerror(err)))."
        case let .invalidContainer(detail):
            "Invalid APFS container: \(detail)"
        case let .volumeNotFound(detail):
            "APFS volume not found: \(detail)"
        case let .corruptedBTree(detail):
            "Corrupted APFS B-tree: \(detail)"
        case let .encryptedVolumeUnsupported(detail):
            "Encrypted APFS volume cannot be modified offline: \(detail)"
        }
    }
}

// MARK: - VPhoneAPFSInodeTable

/// Offline APFS B-tree `J_OBJ_TYPE_INODE` reader and in-place POSIX ownership /
/// mode patcher for unprivileged guest volume modifications.
public enum VPhoneAPFSInodeTable {
    public static let roleSystem: UInt16 = 0x0001
    public static let roleUser: UInt16 = 0x0002
    public static let roleRecovery: UInt16 = 0x0004
    public static let roleVM: UInt16 = 0x0008
    public static let rolePreboot: UInt16 = 0x0010
    public static let roleInstaller: UInt16 = 0x0020
    public static let roleData: UInt16 = 0x0040
    public static let roleBaseband: UInt16 = 0x0080
    public static let roleXART: UInt16 = 0x0200

    public static let unknownUID: uid_t = 99
    public static let unknownGID: gid_t = 99

    /// Reads all `J_OBJ_TYPE_INODE` records from the selected unencrypted APFS volume.
    public static func readVolumeInodes(
        imageAt url: URL,
        volume: VPhoneAPFSVolumeSelector = .first,
    ) throws -> [UInt64: VPhoneAPFSInodeAttributes] {
        _ = (url, volume)
        throw VPhoneAPFSInodeTableError.invalidContainer("unimplemented stub")
    }

    /// Rewrites `owner`, `group`, and `0o7777` mode bits in place on the selected
    /// unencrypted APFS volume's `J_OBJ_TYPE_INODE` records and recomputes modified
    /// leaf blocks' Fletcher-64 checksums.
    @discardableResult
    public static func applyOwnership(
        imageAt url: URL,
        volume: VPhoneAPFSVolumeSelector = .first,
        updates: [UInt64: VPhoneAPFSInodeAttributes],
        defaultForUnknownOwner: (uid: uid_t, gid: gid_t)? = (0, 0),
    ) throws -> Int {
        _ = (url, volume, updates, defaultForUnknownOwner)
        throw VPhoneAPFSInodeTableError.invalidContainer("unimplemented stub")
    }

    /// Convenience wrapper applying `ledger` onto `url`.
    @discardableResult
    public static func applyLedger(
        _ ledger: VPhoneAPFSOwnershipLedger,
        imageAt url: URL,
        volume: VPhoneAPFSVolumeSelector = .first,
        defaultForUnknownOwner: (uid: uid_t, gid: gid_t)? = nil,
    ) throws -> Int {
        try applyOwnership(
            imageAt: url,
            volume: volume,
            updates: ledger.snapshotPendingUpdates(),
            defaultForUnknownOwner: defaultForUnknownOwner ?? ledger.defaultOwner,
        )
    }
}
