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
    public static let roleUpdate: UInt16 = 0x00C0
    public static let roleXART: UInt16 = 0x0100
    public static let roleHardware: UInt16 = 0x0140

    public static let unknownUID: uid_t = 99
    public static let unknownGID: gid_t = 99

    /// Reads all `J_OBJ_TYPE_INODE` records from the selected unencrypted APFS volume.
    public static func readVolumeInodes(
        imageAt url: URL,
        volume: VPhoneAPFSVolumeSelector = .first,
    ) throws -> [UInt64: VPhoneAPFSInodeAttributes] {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            throw VPhoneAPFSInodeTableError.cannotOpen(url, errno: errno)
        }
        defer { close(fd) }

        let context = try openVolumeContext(fd: fd, url: url, selector: volume)
        var inodes: [UInt64: VPhoneAPFSInodeAttributes] = [:]
        try walkFileSystemLeaves(context: context) { block, _, entries in
            try block.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                for entry in entries {
                    guard entry.keyLength >= 8 else { continue }
                    let objIdAndType = loadU64LE(base, entry.keyStart)
                    let objType = UInt8(objIdAndType >> 60)
                    guard objType == APFSConstants.jObjTypeInode else { continue }
                    guard entry.valueLength >= APFSConstants.inodeValMinSize else {
                        throw VPhoneAPFSInodeTableError.corruptedBTree(
                            "Truncated j_inode_val_t (\(entry.valueLength) bytes) in volume '\(context.volume.name)'",
                        )
                    }
                    let objID = objIdAndType & APFSConstants.objIDMask
                    let uid = uid_t(loadU32LE(base, entry.valueStart + APFSConstants.inodeOwnerOffset))
                    let gid = gid_t(loadU32LE(base, entry.valueStart + APFSConstants.inodeGroupOffset))
                    let mode = mode_t(loadU16LE(base, entry.valueStart + APFSConstants.inodeModeOffset))
                    inodes[objID] = VPhoneAPFSInodeAttributes(uid: uid, gid: gid, mode: mode)
                }
            }
        }
        return inodes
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
        let fd = open(url.path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else {
            throw VPhoneAPFSInodeTableError.cannotOpen(url, errno: errno)
        }
        defer { close(fd) }

        let context = try openVolumeContext(fd: fd, url: url, selector: volume)
        if updates.isEmpty, defaultForUnknownOwner == nil {
            return 0
        }

        let unknownUID32 = UInt32(unknownUID)
        let unknownGID32 = UInt32(unknownGID)
        let fileTypeMask = UInt16(S_IFMT)
        var modifiedCount = 0

        try walkFileSystemLeaves(context: context) { block, leafPaddr, entries in
            var blockDirty = false
            try block.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                let roBase = UnsafeRawPointer(base)
                for entry in entries {
                    guard entry.keyLength >= 8 else { continue }
                    let objIdAndType = loadU64LE(roBase, entry.keyStart)
                    let objType = UInt8(objIdAndType >> 60)
                    guard objType == APFSConstants.jObjTypeInode else { continue }
                    guard entry.valueLength >= APFSConstants.inodeValMinSize else {
                        throw VPhoneAPFSInodeTableError.corruptedBTree(
                            "Truncated j_inode_val_t (\(entry.valueLength) bytes) in volume '\(context.volume.name)'",
                        )
                    }

                    let objID = objIdAndType & APFSConstants.objIDMask
                    let uidOffset = entry.valueStart + APFSConstants.inodeOwnerOffset
                    let gidOffset = entry.valueStart + APFSConstants.inodeGroupOffset
                    let modeOffset = entry.valueStart + APFSConstants.inodeModeOffset

                    let oldUID = loadU32LE(roBase, uidOffset)
                    let oldGID = loadU32LE(roBase, gidOffset)
                    let oldMode = loadU16LE(roBase, modeOffset)

                    let newUID: UInt32
                    let newGID: UInt32
                    let newMode: UInt16

                    if let update = updates[objID] {
                        newUID = UInt32(update.uid)
                        newGID = UInt32(update.gid)
                        newMode = (oldMode & fileTypeMask) | UInt16(update.mode & 0o7777)
                    } else if let fallback = defaultForUnknownOwner,
                              oldUID == unknownUID32 || oldGID == unknownGID32
                    {
                        newUID = oldUID == unknownUID32 ? UInt32(fallback.uid) : oldUID
                        newGID = oldGID == unknownGID32 ? UInt32(fallback.gid) : oldGID
                        newMode = oldMode
                    } else {
                        continue
                    }

                    if newUID != oldUID || newGID != oldGID || newMode != oldMode {
                        storeU32LE(newUID, to: base, at: uidOffset)
                        storeU32LE(newGID, to: base, at: gidOffset)
                        storeU16LE(newMode, to: base, at: modeOffset)
                        blockDirty = true
                        modifiedCount += 1
                    }
                }
            }

            if blockDirty {
                let leafFlags = block.readUInt16LE(at: 32)
                if (leafFlags & APFSConstants.btnodeNoHeader) == 0 {
                    APFSBlockIO.stampChecksum(&block)
                }
                try context.io.writeBlock(block, paddr: leafPaddr)
            }
        }

        guard fsync(fd) == 0 else {
            throw VPhoneAPFSInodeTableError.cannotAccess(url, operation: "sync", errno: errno)
        }
        return modifiedCount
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

// MARK: - APFS On-Disk Implementation

private enum APFSConstants {
    static let nxMagic: [UInt8] = [0x4E, 0x58, 0x53, 0x42] // "NXSB"
    static let apfsMagic: [UInt8] = [0x41, 0x50, 0x53, 0x42] // "APSB"
    static let gptSignature: [UInt8] = [0x45, 0x46, 0x49, 0x20, 0x50, 0x41, 0x52, 0x54] // "EFI PART"
    // Apple_APFS GPT Partition Type GUID: 7C3457EF-0000-11AA-AA11-00306543ECAC (mixed-endian on disk)
    static let appleAPFSGUID: [UInt8] = [
        0xEF, 0x57, 0x34, 0x7C, 0x00, 0x00, 0xAA, 0x11,
        0xAA, 0x11, 0x00, 0x30, 0x65, 0x43, 0xEC, 0xAC,
    ]

    static let objectTypeMask: UInt32 = 0x0000_FFFF
    static let objectStorageTypeMask: UInt32 = 0xC000_0000
    static let objectStoragePhysical: UInt32 = 0x4000_0000

    static let objectTypeNXSuperblock: UInt32 = 0x0001
    static let objectTypeBTree: UInt32 = 0x0002
    static let objectTypeBTreeNode: UInt32 = 0x0003
    static let objectTypeOmap: UInt32 = 0x000B

    static let nxCheckpointDescTreeBit: UInt32 = 0x8000_0000
    static let nxMaxFileSystems = 100

    static let omapValDeleted: UInt32 = 0x0000_0001
    static let omapValEncrypted: UInt32 = 0x0000_0004

    static let apfsFSUnencrypted: UInt64 = 0x0000_0000_0000_0001

    static let btnodeRoot: UInt16 = 0x0001
    static let btnodeFixedKVSize: UInt16 = 0x0004
    static let btnodeHashed: UInt16 = 0x0008
    static let btnodeNoHeader: UInt16 = 0x0010
    static let btreeNodeHeaderSize = 56
    static let btreeInfoSize = 40
    static let btOffInvalid: UInt16 = 0xFFFF

    static let objIDMask: UInt64 = 0x0FFF_FFFF_FFFF_FFFF
    static let jObjTypeInode: UInt8 = 3
    static let inodeOwnerOffset = 72
    static let inodeGroupOffset = 76
    static let inodeModeOffset = 80
    static let inodeValMinSize = 92

    static let maxBTreeDepth = 32
}

private struct APFSBlockIO {
    let fd: Int32
    let url: URL
    let fileSize: UInt64
    let baseOffset: UInt64
    let blockSize: Int

    static func fileLength(fd: Int32, url: URL) throws -> UInt64 {
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw VPhoneAPFSInodeTableError.cannotAccess(url, operation: "stat", errno: errno)
        }
        guard st.st_size >= 0 else {
            throw VPhoneAPFSInodeTableError.invalidContainer("Negative file size for \(url.path)")
        }
        return UInt64(st.st_size)
    }

    static func readRaw(fd: Int32, url: URL, fileSize: UInt64, offset: UInt64, count: Int) throws -> Data {
        guard count >= 0 else {
            throw VPhoneAPFSInodeTableError.invalidContainer("Negative read length")
        }
        let (endOffset, overflow) = offset.addingReportingOverflow(UInt64(count))
        guard !overflow, endOffset <= fileSize else {
            throw VPhoneAPFSInodeTableError.corruptedBTree(
                "Read at offset 0x\(String(offset, radix: 16)) (\(count) bytes) exceeds image size 0x\(String(fileSize, radix: 16))",
            )
        }
        var data = Data(count: count)
        var totalRead = 0
        while totalRead < count {
            let result = data.withUnsafeMutableBytes { raw -> ssize_t in
                pread(fd, raw.baseAddress! + totalRead, count - totalRead, off_t(offset + UInt64(totalRead)))
            }
            if result < 0 {
                if errno == EINTR {
                    continue
                }
                throw VPhoneAPFSInodeTableError.cannotAccess(url, operation: "read", errno: errno)
            }
            if result == 0 {
                throw VPhoneAPFSInodeTableError.corruptedBTree(
                    "Unexpected EOF reading \(count) bytes at offset 0x\(String(offset, radix: 16))",
                )
            }
            totalRead += result
        }
        return data
    }

    func blockFileOffset(paddr: UInt64) throws -> UInt64 {
        let (byteOffset, mulOverflow) = paddr.multipliedReportingOverflow(by: UInt64(blockSize))
        let (fileOffset, addOverflow) = baseOffset.addingReportingOverflow(byteOffset)
        let (endOffset, endOverflow) = fileOffset.addingReportingOverflow(UInt64(blockSize))
        guard !mulOverflow, !addOverflow, !endOverflow, endOffset <= fileSize else {
            throw VPhoneAPFSInodeTableError.corruptedBTree(
                "Physical block \(paddr) is out of range for image size 0x\(String(fileSize, radix: 16))",
            )
        }
        return fileOffset
    }

    func readBlock(paddr: UInt64) throws -> Data {
        let offset = try blockFileOffset(paddr: paddr)
        return try Self.readRaw(fd: fd, url: url, fileSize: fileSize, offset: offset, count: blockSize)
    }

    func readContiguousBlocks(startPaddr: UInt64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        let startOffset = try blockFileOffset(paddr: startPaddr)
        _ = try blockFileOffset(paddr: startPaddr &+ UInt64(count - 1))
        return try Self.readRaw(fd: fd, url: url, fileSize: fileSize, offset: startOffset, count: blockSize * count)
    }

    func writeBlock(_ block: Data, paddr: UInt64) throws {
        guard block.count == blockSize else {
            throw VPhoneAPFSInodeTableError.corruptedBTree("Block write size mismatch (\(block.count) != \(blockSize))")
        }
        let offset = try blockFileOffset(paddr: paddr)
        var totalWritten = 0
        while totalWritten < blockSize {
            let result = block.withUnsafeBytes { raw -> ssize_t in
                pwrite(fd, raw.baseAddress! + totalWritten, blockSize - totalWritten, off_t(offset + UInt64(totalWritten)))
            }
            if result < 0 {
                if errno == EINTR {
                    continue
                }
                throw VPhoneAPFSInodeTableError.cannotAccess(url, operation: "write", errno: errno)
            }
            if result == 0 {
                throw VPhoneAPFSInodeTableError.cannotAccess(url, operation: "write", errno: EIO)
            }
            totalWritten += result
        }
    }

    static func computeChecksum(_ block: Data) -> UInt64 {
        block.withUnsafeBytes { raw in
            if raw.count == VPhoneAPFSSnapshot.blockSize {
                return VPhoneAPFSSnapshot.checksum(raw)
            }
            guard let base = raw.baseAddress else { return 0 }
            var s1: UInt64 = 0
            var s2: UInt64 = 0
            let modulus: UInt64 = 0xFFFF_FFFF
            var offset = 8
            var batch = 0
            while offset + 4 <= raw.count {
                let word = UInt64(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                s1 &+= word
                s2 &+= s1
                offset &+= 4
                batch &+= 1
                if batch == 512 {
                    s1 %= modulus
                    s2 %= modulus
                    batch = 0
                }
            }
            s1 %= modulus
            s2 %= modulus
            let c1 = modulus - ((s1 + s2) % modulus)
            let c2 = modulus - ((s1 + c1) % modulus)
            return c1 | (c2 << 32)
        }
    }

    static func verifyChecksum(_ block: Data) -> Bool {
        guard block.count >= 8 else { return false }
        return computeChecksum(block) == block.readUInt64LE(at: 0)
    }

    static func stampChecksum(_ block: inout Data) {
        let sum = computeChecksum(block)
        block.writeUInt64LE(sum, at: 0)
    }
}

private struct NXSuperblock {
    let xid: UInt64
    let blockSize: Int
    let omapOID: UInt64
    let fsOIDs: [UInt64]
}

private struct APFSVolumeSuperblock {
    let xid: UInt64
    let rootTreeType: UInt32
    let omapOID: UInt64
    let rootTreeOID: UInt64
    let uuid: UUID
    let fsFlags: UInt64
    let name: String
    let role: UInt16
}

private struct APFSBTreeEntry {
    let keyStart: Int
    let keyLength: Int
    let valueStart: Int
    let valueLength: Int
}

private struct APFSVolumeContext {
    let io: APFSBlockIO
    let volume: APFSVolumeSuperblock
    let volumeOmap: APFSOmapResolver
    let rootIsPhysical: Bool
    let rootPaddr: UInt64
}

private final class APFSOmapResolver {
    private let io: APFSBlockIO
    private let rootTreePaddr: UInt64
    private var nodeCache: [UInt64: Data] = [:]

    init(io: APFSBlockIO, omapPhysOID: UInt64) throws {
        self.io = io
        let omapBlock = try io.readBlock(paddr: omapPhysOID)
        guard APFSBlockIO.verifyChecksum(omapBlock) else {
            throw VPhoneAPFSInodeTableError.corruptedBTree("Invalid checksum on omap_phys_t at block \(omapPhysOID)")
        }
        let objType = omapBlock.readUInt32LE(at: 24) & APFSConstants.objectTypeMask
        guard objType == APFSConstants.objectTypeOmap else {
            throw VPhoneAPFSInodeTableError.corruptedBTree(
                "Expected OBJECT_TYPE_OMAP (0xb) at block \(omapPhysOID), got 0x\(String(objType, radix: 16))",
            )
        }
        rootTreePaddr = omapBlock.readUInt64LE(at: 48)
    }

    private func cachedNode(at paddr: UInt64) throws -> Data {
        if let cached = nodeCache[paddr] {
            return cached
        }
        let block = try io.readBlock(paddr: paddr)
        guard APFSBlockIO.verifyChecksum(block) else {
            throw VPhoneAPFSInodeTableError.corruptedBTree("Invalid checksum on Omap B-tree node at block \(paddr)")
        }
        let objType = block.readUInt32LE(at: 24) & APFSConstants.objectTypeMask
        guard objType == APFSConstants.objectTypeBTree || objType == APFSConstants.objectTypeBTreeNode else {
            throw VPhoneAPFSInodeTableError.corruptedBTree(
                "Unexpected object type 0x\(String(objType, radix: 16)) in Omap B-tree at block \(paddr)",
            )
        }
        nodeCache[paddr] = block
        return block
    }

    func resolve(oid targetOID: UInt64, maxXid: UInt64) throws -> UInt64? {
        var currentPaddr = rootTreePaddr
        var previousLevel: UInt16?
        var depth = 0

        while true {
            guard depth < APFSConstants.maxBTreeDepth else {
                throw VPhoneAPFSInodeTableError.corruptedBTree("Omap B-tree exceeded maximum depth")
            }
            depth += 1

            let node = try cachedNode(at: currentPaddr)
            let flags = node.readUInt16LE(at: 32)
            let level = node.readUInt16LE(at: 34)
            let nkeys = Int(node.readUInt32LE(at: 36))

            if let prev = previousLevel, level >= prev {
                throw VPhoneAPFSInodeTableError.corruptedBTree("Omap B-tree level did not decrease (\(level) >= \(prev))")
            }
            previousLevel = level

            if nkeys == 0 {
                return nil
            }

            let isFixed = (flags & APFSConstants.btnodeFixedKVSize) != 0
            let entries = try VPhoneAPFSInodeTable.parseBTreeEntries(
                in: node,
                fixedKeySize: isFixed ? 16 : 0,
                fixedValueSize: isFixed ? (level > 0 ? 8 : 16) : 0,
            )

            // Binary search for the last key <= (targetOID, maxXid).
            var low = 0
            var high = entries.count - 1
            var bestIndex: Int?
            while low <= high {
                let mid = low + (high - low) / 2
                let entry = entries[mid]
                guard entry.keyLength >= 16 else {
                    throw VPhoneAPFSInodeTableError.corruptedBTree("Short Omap key (\(entry.keyLength) bytes)")
                }
                let okOID = node.readUInt64LE(at: entry.keyStart)
                let okXid = node.readUInt64LE(at: entry.keyStart + 8)
                if okOID < targetOID || (okOID == targetOID && okXid <= maxXid) {
                    bestIndex = mid
                    low = mid + 1
                } else {
                    high = mid - 1
                }
            }

            guard let idx = bestIndex else {
                return nil
            }

            let chosen = entries[idx]
            if level > 0 {
                guard chosen.valueLength >= 8 else {
                    throw VPhoneAPFSInodeTableError.corruptedBTree("Short Omap internal value (\(chosen.valueLength) bytes)")
                }
                currentPaddr = node.readUInt64LE(at: chosen.valueStart)
            } else {
                let okOID = node.readUInt64LE(at: chosen.keyStart)
                let okXid = node.readUInt64LE(at: chosen.keyStart + 8)
                guard okOID == targetOID, okXid <= maxXid else {
                    return nil
                }
                guard chosen.valueLength >= 16 else {
                    throw VPhoneAPFSInodeTableError.corruptedBTree("Short Omap leaf value (\(chosen.valueLength) bytes)")
                }
                let ovFlags = node.readUInt32LE(at: chosen.valueStart)
                if (ovFlags & APFSConstants.omapValDeleted) != 0 {
                    return nil
                }
                if (ovFlags & APFSConstants.omapValEncrypted) != 0 {
                    throw VPhoneAPFSInodeTableError.encryptedVolumeUnsupported(
                        "Omap entry for OID \(targetOID) is encrypted",
                    )
                }
                return node.readUInt64LE(at: chosen.valueStart + 8)
            }
        }
    }
}

private extension VPhoneAPFSInodeTable {
    static func discoverContainerBaseOffset(fd: Int32, url: URL, fileSize: UInt64) throws -> UInt64 {
        guard fileSize >= 4096 else {
            throw VPhoneAPFSInodeTableError.invalidContainer("Image too small (\(fileSize) bytes)")
        }

        let head = try APFSBlockIO.readRaw(fd: fd, url: url, fileSize: fileSize, offset: 0, count: 64)
        if head.matches(APFSConstants.nxMagic, at: 32) {
            return 0
        }

        for sectorSize: UInt64 in [512, 4096] {
            guard fileSize >= sectorSize * 2 else { continue }
            let gptHeader = try APFSBlockIO.readRaw(fd: fd, url: url, fileSize: fileSize, offset: sectorSize, count: 92)
            guard gptHeader.matches(APFSConstants.gptSignature, at: 0) else { continue }

            let partEntryLBA = gptHeader.readUInt64LE(at: 72)
            let numEntries = gptHeader.readUInt32LE(at: 80)
            let entrySize = gptHeader.readUInt32LE(at: 84)
            guard entrySize >= 128, entrySize <= 4096, numEntries > 0, numEntries <= 4096 else {
                continue
            }

            let (tableOffset, offOverflow) = partEntryLBA.multipliedReportingOverflow(by: sectorSize)
            let tableBytes = UInt64(numEntries) * UInt64(entrySize)
            guard !offOverflow, tableOffset + tableBytes <= fileSize else { continue }

            let table = try APFSBlockIO.readRaw(
                fd: fd,
                url: url,
                fileSize: fileSize,
                offset: tableOffset,
                count: Int(tableBytes),
            )
            for i in 0 ..< Int(numEntries) {
                let entryOffset = i * Int(entrySize)
                guard table.matches(APFSConstants.appleAPFSGUID, at: entryOffset) else { continue }
                let firstLBA = table.readUInt64LE(at: entryOffset + 32)
                let (candidateBase, baseOverflow) = firstLBA.multipliedReportingOverflow(by: sectorSize)
                guard !baseOverflow, candidateBase + 64 <= fileSize else { continue }
                let probe = try APFSBlockIO.readRaw(fd: fd, url: url, fileSize: fileSize, offset: candidateBase, count: 64)
                if probe.matches(APFSConstants.nxMagic, at: 32) {
                    return candidateBase
                }
            }
        }

        throw VPhoneAPFSInodeTableError.invalidContainer(
            "Neither raw NXSB superblock nor GPT Apple_APFS partition found in \(url.path)",
        )
    }

    static func openVolumeContext(
        fd: Int32,
        url: URL,
        selector: VPhoneAPFSVolumeSelector,
    ) throws -> APFSVolumeContext {
        let fileSize = try APFSBlockIO.fileLength(fd: fd, url: url)
        let baseOffset = try discoverContainerBaseOffset(fd: fd, url: url, fileSize: fileSize)

        let block0Header = try APFSBlockIO.readRaw(fd: fd, url: url, fileSize: fileSize, offset: baseOffset, count: 40)
        guard block0Header.matches(APFSConstants.nxMagic, at: 32) else {
            throw VPhoneAPFSInodeTableError.invalidContainer("Missing NXSB magic at container offset 0x\(String(baseOffset, radix: 16))")
        }
        let blockSize = Int(block0Header.readUInt32LE(at: 36))
        guard blockSize >= 4096, blockSize <= 65536, (blockSize & (blockSize - 1)) == 0 else {
            throw VPhoneAPFSInodeTableError.invalidContainer("Unsupported APFS block size \(blockSize)")
        }

        let io = APFSBlockIO(fd: fd, url: url, fileSize: fileSize, baseOffset: baseOffset, blockSize: blockSize)
        let nx = try readLatestContainerSuperblock(io: io)
        let containerOmap = try APFSOmapResolver(io: io, omapPhysOID: nx.omapOID)

        var volumes: [APFSVolumeSuperblock] = []
        for fsOID in nx.fsOIDs {
            guard let volPaddr = try containerOmap.resolve(oid: fsOID, maxXid: nx.xid) else { continue }
            let volBlock = try io.readBlock(paddr: volPaddr)
            guard APFSBlockIO.verifyChecksum(volBlock),
                  volBlock.matches(APFSConstants.apfsMagic, at: 32)
            else {
                throw VPhoneAPFSInodeTableError.corruptedBTree("Invalid apfs_superblock_t at block \(volPaddr)")
            }
            volumes.append(parseVolumeSuperblock(volBlock))
        }

        let selected = try selectVolume(from: volumes, selector: selector)
        guard (selected.fsFlags & APFSConstants.apfsFSUnencrypted) != 0 else {
            throw VPhoneAPFSInodeTableError.encryptedVolumeUnsupported(
                "Volume '\(selected.name)' (\(selected.uuid.uuidString)) is encrypted (apfs_fs_flags=0x\(String(selected.fsFlags, radix: 16)))",
            )
        }

        let volumeOmap = try APFSOmapResolver(io: io, omapPhysOID: selected.omapOID)
        let rootIsPhysical = (selected.rootTreeType & APFSConstants.objectStorageTypeMask) == APFSConstants.objectStoragePhysical
        let rootPaddr: UInt64
        if rootIsPhysical {
            rootPaddr = selected.rootTreeOID
        } else {
            guard let resolved = try volumeOmap.resolve(oid: selected.rootTreeOID, maxXid: selected.xid) else {
                throw VPhoneAPFSInodeTableError.corruptedBTree(
                    "Unable to resolve root tree OID \(selected.rootTreeOID) for volume '\(selected.name)'",
                )
            }
            rootPaddr = resolved
        }

        return APFSVolumeContext(
            io: io,
            volume: selected,
            volumeOmap: volumeOmap,
            rootIsPhysical: rootIsPhysical,
            rootPaddr: rootPaddr,
        )
    }

    static func readLatestContainerSuperblock(io: APFSBlockIO) throws -> NXSuperblock {
        let block0 = try io.readBlock(paddr: 0)
        var bestBlock: Data?
        var bestXid: UInt64 = 0

        if isValidNXSuperblock(block0) {
            bestBlock = block0
            bestXid = block0.readUInt64LE(at: 16)
        }

        let xpDescBlocksRaw = block0.readUInt32LE(at: 104)
        let xpDescBase = block0.readUInt64LE(at: 112)
        let isDescTree = (xpDescBlocksRaw & APFSConstants.nxCheckpointDescTreeBit) != 0
            || (xpDescBase & (1 << 63)) != 0

        if !isDescTree {
            let descCount = UInt64(xpDescBlocksRaw)
            let maxBlocks = (io.fileSize - io.baseOffset) / UInt64(io.blockSize)
            for i in 0 ..< descCount {
                let (paddr, overflow) = xpDescBase.addingReportingOverflow(i)
                guard !overflow, paddr < maxBlocks else { break }
                let candidate = try io.readBlock(paddr: paddr)
                guard isValidNXSuperblock(candidate) else { continue }
                let xid = candidate.readUInt64LE(at: 16)
                if bestBlock == nil || xid > bestXid {
                    bestBlock = candidate
                    bestXid = xid
                }
            }
        }

        guard let chosen = bestBlock else {
            throw VPhoneAPFSInodeTableError.invalidContainer("No valid NXSB checkpoint superblock found")
        }

        var fsOIDs: [UInt64] = []
        for i in 0 ..< APFSConstants.nxMaxFileSystems {
            let oid = chosen.readUInt64LE(at: 184 + i * 8)
            if oid != 0 {
                fsOIDs.append(oid)
            }
        }

        return NXSuperblock(
            xid: chosen.readUInt64LE(at: 16),
            blockSize: Int(chosen.readUInt32LE(at: 36)),
            omapOID: chosen.readUInt64LE(at: 160),
            fsOIDs: fsOIDs,
        )
    }

    static func isValidNXSuperblock(_ block: Data) -> Bool {
        guard block.count >= 1024,
              APFSBlockIO.verifyChecksum(block),
              block.matches(APFSConstants.nxMagic, at: 32)
        else {
            return false
        }
        let objType = block.readUInt32LE(at: 24) & APFSConstants.objectTypeMask
        return objType == APFSConstants.objectTypeNXSuperblock
    }

    static func parseVolumeSuperblock(_ block: Data) -> APFSVolumeSuperblock {
        let uuidBytes: uuid_t = (
            block[240], block[241], block[242], block[243],
            block[244], block[245], block[246], block[247],
            block[248], block[249], block[250], block[251],
            block[252], block[253], block[254], block[255],
        )
        let nameSlice = block[704 ..< 960]
        let nameBytes = nameSlice.prefix { $0 != 0 }
        let name = String(decoding: nameBytes, as: UTF8.self)
        let role = block.readUInt16LE(at: 964)

        return APFSVolumeSuperblock(
            xid: block.readUInt64LE(at: 16),
            rootTreeType: block.readUInt32LE(at: 116),
            omapOID: block.readUInt64LE(at: 128),
            rootTreeOID: block.readUInt64LE(at: 136),
            uuid: UUID(uuid: uuidBytes),
            fsFlags: block.readUInt64LE(at: 264),
            name: name,
            role: role,
        )
    }

    static func selectVolume(
        from volumes: [APFSVolumeSuperblock],
        selector: VPhoneAPFSVolumeSelector,
    ) throws -> APFSVolumeSuperblock {
        let matched: APFSVolumeSuperblock? = switch selector {
        case .first:
            volumes.first
        case let .index(idx):
            (idx >= 0 && idx < volumes.count) ? volumes[idx] : nil
        case let .role(mask):
            volumes.first { $0.role == mask }
        case let .name(name):
            volumes.first { $0.name == name }
        case let .uuid(uuid):
            volumes.first { $0.uuid == uuid }
        }

        guard let matched else {
            let available = volumes
                .map { "'\($0.name)' (role=0x\(String($0.role, radix: 16)), uuid=\($0.uuid.uuidString))" }
                .joined(separator: ", ")
            throw VPhoneAPFSInodeTableError.volumeNotFound(
                "No volume matching \(selector). Available: [\(available)]",
            )
        }
        return matched
    }

    static func parseBTreeEntries(
        in block: Data,
        fixedKeySize: Int,
        fixedValueSize: Int,
    ) throws -> [APFSBTreeEntry] {
        guard block.count >= APFSConstants.btreeNodeHeaderSize + APFSConstants.btreeInfoSize else {
            throw VPhoneAPFSInodeTableError.corruptedBTree("B-tree node block too small (\(block.count) bytes)")
        }
        return try block.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else {
                throw VPhoneAPFSInodeTableError.corruptedBTree("Empty B-tree node block")
            }
            let blockCount = raw.count
            let flags = loadU16LE(base, 32)
            let nkeys = Int(loadU32LE(base, 36))
            let tocOffset = Int(loadU16LE(base, 40))
            let tocLength = Int(loadU16LE(base, 42))

            let tocStart = APFSConstants.btreeNodeHeaderSize + tocOffset
            let keyAreaStart = tocStart + tocLength
            let isRoot = (flags & APFSConstants.btnodeRoot) != 0
            let valAreaEnd = blockCount - (isRoot ? APFSConstants.btreeInfoSize : 0)

            guard tocStart >= APFSConstants.btreeNodeHeaderSize,
                  keyAreaStart <= valAreaEnd
            else {
                throw VPhoneAPFSInodeTableError.corruptedBTree("Invalid B-tree table_space bounds")
            }

            let isFixed = (flags & APFSConstants.btnodeFixedKVSize) != 0
            let entryWidth = isFixed ? 4 : 8
            guard nkeys * entryWidth <= tocLength else {
                throw VPhoneAPFSInodeTableError.corruptedBTree(
                    "B-tree nkeys (\(nkeys)) exceeds table_space length (\(tocLength))",
                )
            }

            var entries: [APFSBTreeEntry] = []
            entries.reserveCapacity(nkeys)

            if isFixed {
                var i = 0
                while i < nkeys {
                    let entryPos = tocStart + i * 4
                    let kOff = Int(loadU16LE(base, entryPos))
                    let vOff = loadU16LE(base, entryPos + 2)
                    let keyStart = keyAreaStart + kOff
                    guard keyStart >= keyAreaStart, keyStart + fixedKeySize <= valAreaEnd else {
                        throw VPhoneAPFSInodeTableError.corruptedBTree("Fixed B-tree key out of bounds at index \(i)")
                    }
                    let valueStart: Int
                    let valueLength: Int
                    if vOff == APFSConstants.btOffInvalid {
                        valueStart = valAreaEnd
                        valueLength = 0
                    } else {
                        valueStart = valAreaEnd - Int(vOff)
                        valueLength = fixedValueSize
                        guard valueStart >= keyAreaStart, valueStart + valueLength <= valAreaEnd else {
                            throw VPhoneAPFSInodeTableError.corruptedBTree("Fixed B-tree value out of bounds at index \(i)")
                        }
                    }
                    entries.append(APFSBTreeEntry(
                        keyStart: keyStart,
                        keyLength: fixedKeySize,
                        valueStart: valueStart,
                        valueLength: valueLength,
                    ))
                    i &+= 1
                }
            } else {
                var i = 0
                while i < nkeys {
                    let entryPos = tocStart + i * 8
                    let kOff = Int(loadU16LE(base, entryPos))
                    let kLen = Int(loadU16LE(base, entryPos + 2))
                    let vOff = loadU16LE(base, entryPos + 4)
                    let vLen = Int(loadU16LE(base, entryPos + 6))
                    let keyStart = keyAreaStart + kOff
                    guard keyStart >= keyAreaStart, keyStart + kLen <= valAreaEnd else {
                        throw VPhoneAPFSInodeTableError.corruptedBTree("Variable B-tree key out of bounds at index \(i)")
                    }
                    let valueStart: Int
                    let valueLength: Int
                    if vOff == APFSConstants.btOffInvalid {
                        valueStart = valAreaEnd
                        valueLength = 0
                    } else {
                        valueStart = valAreaEnd - Int(vOff)
                        valueLength = vLen
                        guard valueStart >= keyAreaStart, valueStart + valueLength <= valAreaEnd else {
                            throw VPhoneAPFSInodeTableError.corruptedBTree("Variable B-tree value out of bounds at index \(i)")
                        }
                    }
                    entries.append(APFSBTreeEntry(
                        keyStart: keyStart,
                        keyLength: kLen,
                        valueStart: valueStart,
                        valueLength: valueLength,
                    ))
                    i &+= 1
                }
            }
            return entries
        }
    }

    static func walkFileSystemLeaves(
        context: APFSVolumeContext,
        visitLeaf: (inout Data, UInt64, [APFSBTreeEntry]) throws -> Void,
    ) throws {
        var stack: [(paddr: UInt64, expectedMaxLevel: UInt16?)] = [(context.rootPaddr, nil)]
        var visited: Set<UInt64> = []
        var rootFixedKeySize = 0
        var rootFixedValSize = 0

        func processNode(block: inout Data, paddr: UInt64, expectedMaxLevel: UInt16?) throws {
            let (flags, rawType, level, infoKeySize, infoValSize) = block.withUnsafeBytes { raw -> (UInt16, UInt32, UInt16, Int, Int) in
                let base = raw.baseAddress!
                let f = loadU16LE(base, 32)
                let rt = loadU32LE(base, 24)
                let lv = loadU16LE(base, 34)
                if (f & APFSConstants.btnodeRoot) != 0 {
                    let infoStart = raw.count - APFSConstants.btreeInfoSize
                    return (f, rt, lv, Int(loadU32LE(base, infoStart + 8)), Int(loadU32LE(base, infoStart + 12)))
                }
                return (f, rt, lv, 0, 0)
            }
            let isNoHeader = (flags & APFSConstants.btnodeNoHeader) != 0
            if isNoHeader {
                // Sealed (APFS_FS_AUTHENTICATED) B-tree nodes zero their 32-byte
                // obj_phys_t header and rely on parent SHA-256 hashes instead of Fletcher-64.
                let zeroHeader = block.withUnsafeBytes { raw -> Bool in
                    let p = raw.baseAddress!.assumingMemoryBound(to: UInt64.self)
                    return (p[0] | p[1] | p[2] | p[3]) == 0
                }
                guard zeroHeader else {
                    throw VPhoneAPFSInodeTableError.corruptedBTree(
                        "Non-zero obj_phys_t header on BTNODE_NOHEADER FS Root B-tree node at block \(paddr)",
                    )
                }
            } else {
                guard APFSBlockIO.verifyChecksum(block) else {
                    throw VPhoneAPFSInodeTableError.corruptedBTree(
                        "Invalid checksum on FS Root B-tree node at block \(paddr)",
                    )
                }
                let objType = rawType & APFSConstants.objectTypeMask
                guard objType == APFSConstants.objectTypeBTree || objType == APFSConstants.objectTypeBTreeNode else {
                    throw VPhoneAPFSInodeTableError.corruptedBTree(
                        "Unexpected object type 0x\(String(objType, radix: 16)) in FS Root B-tree at block \(paddr)",
                    )
                }
            }

            if let expectedMaxLevel, level > expectedMaxLevel {
                throw VPhoneAPFSInodeTableError.corruptedBTree(
                    "FS Root B-tree level \(level) exceeded expected max \(expectedMaxLevel)",
                )
            }
            if (flags & APFSConstants.btnodeRoot) != 0 {
                rootFixedKeySize = infoKeySize
                rootFixedValSize = infoValSize
            }

            let indexValSize = (flags & APFSConstants.btnodeHashed) != 0 ? 40 : 8
            let entries = try parseBTreeEntries(
                in: block,
                fixedKeySize: rootFixedKeySize,
                fixedValueSize: level > 0 ? indexValSize : rootFixedValSize,
            )

            if level == 0 {
                try visitLeaf(&block, paddr, entries)
            } else {
                let childrenArePhysical = context.rootIsPhysical
                    || (rawType & APFSConstants.objectStorageTypeMask) == APFSConstants.objectStoragePhysical
                var childPaddrs: [UInt64] = []
                childPaddrs.reserveCapacity(entries.count)
                let childOIDs: [UInt64] = try block.withUnsafeBytes { raw in
                    let base = raw.baseAddress!
                    var oids: [UInt64] = []
                    oids.reserveCapacity(entries.count)
                    for entry in entries {
                        guard entry.valueLength >= 8 else {
                            throw VPhoneAPFSInodeTableError.corruptedBTree(
                                "Short internal node value (\(entry.valueLength) bytes) at block \(paddr)",
                            )
                        }
                        oids.append(loadU64LE(base, entry.valueStart))
                    }
                    return oids
                }
                for childOID in childOIDs {
                    if childrenArePhysical {
                        childPaddrs.append(childOID)
                    } else {
                        let resolved: UInt64?
                        if isNoHeader {
                            // Sealed (BTNODE_HASHED | BTNODE_NOHEADER) trees store child OIDs
                            // as offsets relative to the sealed tree's rootTreeOID.
                            let rebased = context.volume.rootTreeOID &+ childOID
                            resolved = try context.volumeOmap.resolve(oid: rebased, maxXid: context.volume.xid)
                                ?? context.volumeOmap.resolve(oid: childOID, maxXid: context.volume.xid)
                        } else {
                            resolved = try context.volumeOmap.resolve(oid: childOID, maxXid: context.volume.xid)
                        }
                        guard let resolved else {
                            throw VPhoneAPFSInodeTableError.corruptedBTree(
                                "Unresolved FS B-tree child OID \(childOID) in volume '\(context.volume.name)'",
                            )
                        }
                        childPaddrs.append(resolved)
                    }
                }
                if level == 1 {
                    // Batch contiguous physical leaf blocks into fewer pread() syscalls.
                    let blockSize = context.io.blockSize
                    let maxRun = 64
                    var idx = 0
                    while idx < childPaddrs.count {
                        let startPaddr = childPaddrs[idx]
                        var runLen = 1
                        while runLen < maxRun,
                              idx + runLen < childPaddrs.count,
                              childPaddrs[idx + runLen] == startPaddr &+ UInt64(runLen)
                        {
                            runLen += 1
                        }
                        if runLen == 1 {
                            guard visited.insert(startPaddr).inserted else {
                                throw VPhoneAPFSInodeTableError.corruptedBTree(
                                    "Cycle detected in FS Root B-tree at block \(startPaddr)",
                                )
                            }
                            var leaf = try context.io.readBlock(paddr: startPaddr)
                            try processNode(block: &leaf, paddr: startPaddr, expectedMaxLevel: 0)
                        } else {
                            let batchData = try context.io.readContiguousBlocks(startPaddr: startPaddr, count: runLen)
                            for offsetIndex in 0 ..< runLen {
                                let leafPaddr = startPaddr &+ UInt64(offsetIndex)
                                guard visited.insert(leafPaddr).inserted else {
                                    throw VPhoneAPFSInodeTableError.corruptedBTree(
                                        "Cycle detected in FS Root B-tree at block \(leafPaddr)",
                                    )
                                }
                                let sliceStart = offsetIndex * blockSize
                                var leaf = Data(batchData[sliceStart ..< sliceStart + blockSize])
                                try processNode(block: &leaf, paddr: leafPaddr, expectedMaxLevel: 0)
                            }
                        }
                        idx += runLen
                    }
                } else {
                    for childPaddr in childPaddrs.reversed() {
                        stack.append((childPaddr, level - 1))
                    }
                }
            }
        }

        while let item = stack.popLast() {
            guard visited.insert(item.paddr).inserted else {
                throw VPhoneAPFSInodeTableError.corruptedBTree("Cycle detected in FS Root B-tree at block \(item.paddr)")
            }
            var block = try context.io.readBlock(paddr: item.paddr)
            try processNode(block: &block, paddr: item.paddr, expectedMaxLevel: item.expectedMaxLevel)
        }
    }
}

@inline(__always)
private func loadU16LE(_ base: UnsafeRawPointer, _ offset: Int) -> UInt16 {
    UInt16(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
}

@inline(__always)
private func loadU32LE(_ base: UnsafeRawPointer, _ offset: Int) -> UInt32 {
    UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
}

@inline(__always)
private func loadU64LE(_ base: UnsafeRawPointer, _ offset: Int) -> UInt64 {
    UInt64(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
}

@inline(__always)
private func storeU16LE(_ value: UInt16, to base: UnsafeMutableRawPointer, at offset: Int) {
    var le = value.littleEndian
    withUnsafeBytes(of: &le) { src in
        base.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 2)
    }
}

@inline(__always)
private func storeU32LE(_ value: UInt32, to base: UnsafeMutableRawPointer, at offset: Int) {
    var le = value.littleEndian
    withUnsafeBytes(of: &le) { src in
        base.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 4)
    }
}

private extension Data {
    func matches(_ bytes: [UInt8], at offset: Int) -> Bool {
        guard offset >= 0, offset + bytes.count <= count else { return false }
        for i in 0 ..< bytes.count {
            if self[startIndex + offset + i] != bytes[i] {
                return false
            }
        }
        return true
    }

    func readUInt16LE(at offset: Int) -> UInt16 {
        withUnsafeBytes { raw in
            UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
        }
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        withUnsafeBytes { raw in
            UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }
    }

    func readUInt64LE(at offset: Int) -> UInt64 {
        withUnsafeBytes { raw in
            UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
        }
    }

    mutating func writeUInt16LE(_ value: UInt16, at offset: Int) {
        var le = value.littleEndian
        withUnsafeMutableBytes { raw in
            Swift.withUnsafeBytes(of: &le) { src in
                raw.baseAddress!.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 2)
            }
        }
    }

    mutating func writeUInt32LE(_ value: UInt32, at offset: Int) {
        var le = value.littleEndian
        withUnsafeMutableBytes { raw in
            Swift.withUnsafeBytes(of: &le) { src in
                raw.baseAddress!.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 4)
            }
        }
    }

    mutating func writeUInt64LE(_ value: UInt64, at offset: Int) {
        var le = value.littleEndian
        withUnsafeMutableBytes { raw in
            Swift.withUnsafeBytes(of: &le) { src in
                raw.baseAddress!.advanced(by: offset).copyMemory(from: src.baseAddress!, byteCount: 8)
            }
        }
    }
}
