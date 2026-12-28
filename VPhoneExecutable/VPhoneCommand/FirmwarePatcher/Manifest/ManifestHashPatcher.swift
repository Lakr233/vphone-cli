// ManifestHashPatcher.swift — ManifestHashPatcher.
//
// Update the hash in the firmware manifest according to the actual hash of the corresponding files.
//

import CryptoKit
import Darwin
import Foundation
import Img4tool
import VPhoneCoreKit
import VPhonePatchKit

/// File metadata snapshot used to verify that a precomputed decrypted AEA digest
/// still matches the exact file on disk before reusing it.
public struct PrecomputedFileFingerprint: Equatable, Sendable {
    public let fileSize: UInt64
    public let modificationSeconds: Int
    public let modificationNanoseconds: Int
    public let inode: UInt64

    public static func capture(at url: URL) -> PrecomputedFileFingerprint? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return PrecomputedFileFingerprint(
            fileSize: UInt64(info.st_size),
            modificationSeconds: info.st_mtimespec.tv_sec,
            modificationNanoseconds: info.st_mtimespec.tv_nsec,
            inode: info.st_ino,
        )
    }
}

/// Thread-safe cache of plaintext SHA-384 digests for AEA archives whose
/// plaintext was already produced or decrypted earlier in the same pipeline run.
/// Lookups verify `(size, mtime, inode)` on disk and fall back on any mismatch.
public final class PrecomputedAEADigestCache: @unchecked Sendable {
    private struct Entry {
        let fingerprint: PrecomputedFileFingerprint
        let digest: Data
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    public init() {}

    public func record(digest: Data, forAEAFile url: URL) {
        guard let fingerprint = PrecomputedFileFingerprint.capture(at: url) else { return }
        let key = url.standardizedFileURL.path
        lock.lock()
        entries[key] = Entry(fingerprint: fingerprint, digest: digest)
        lock.unlock()
    }

    public func digest(forAEAFile url: URL) -> Data? {
        guard let current = PrecomputedFileFingerprint.capture(at: url) else { return nil }
        let key = url.standardizedFileURL.path
        lock.lock()
        let entry = entries[key]
        lock.unlock()
        guard let entry, entry.fingerprint == current else { return nil }
        return entry.digest
    }
}

/// Patcher for Manifest payloads.
public final class ManifestHashPatcher: BufferedPatcher {
    public let component = "Manifest"
    public let restoreDir: URL?
    public let verbose: Bool
    public let precomputedAEADigests: PrecomputedAEADigestCache?

    let buffer: BinaryBuffer
    var patches: [PatchRecord] = []
    var rebuiltData: Data?

    // MARK: - Init

    public init(
        data: Data,
        restoreDir: URL?,
        verbose: Bool = true,
        precomputedAEADigests: PrecomputedAEADigestCache? = nil,
    ) {
        buffer = BinaryBuffer(data)
        self.restoreDir = restoreDir
        self.verbose = verbose
        self.precomputedAEADigests = precomputedAEADigests
    }

    // MARK: - Patcher

    public func findAll() throws -> [PatchRecord] {
        rebuiltData = nil
        let root = try parsePayload(buffer.data)
        let newRoot = try applyPatches(buildManifest: root)
        rebuiltData = try serializePayload(newRoot)

        patches = [PatchRecord(
            patchID: FirmwareRestoreImagePatchSet.digestRehash,
            component: "",
            fileOffset: 0,
            originalBytes: Data(),
            patchedBytes: Data(),
            description: "Updated the file hashes according to the actual files",
        )]
        return patches
    }

    @discardableResult
    public func apply() throws -> Int {
        if patches.isEmpty {
            let _ = try findAll()
        }
        if let rebuiltData {
            buffer.data = rebuiltData
        } else {
            throw PatcherError.patchSiteNotFound("ManifestHash")
        }
        return patches.count
    }

    /// Get the patched data.
    public var patchedData: Data {
        buffer.data
    }

    private func parsePayload(_ blob: Data) throws -> PlistDict {
        guard let buildManifest = try PropertyListSerialization.propertyList(
            from: blob,
            options: [],
            format: nil,
        ) as? PlistDict else {
            throw FirmwareManifest.ManifestError.invalidPlist("BuildManifest.plist")
        }
        return buildManifest
    }

    func applyPatches(buildManifest: PlistDict) throws -> PlistDict {
        var buildManifest = buildManifest
        guard let restoreDir else {
            throw FirmwareManifest.ManifestError.fileNotFound("the restore directory")
        }

        // We assume that FirmwareManifest has generated the manifest containing a single build identity.
        guard let buildIdentities = buildManifest["BuildIdentities"] as? [Any],
              buildIdentities.count == 1
        else {
            throw FirmwareManifest.ManifestError.missingKey("BuildIdentities in BuildManifest")
        }
        guard var buildIdentity = buildIdentities.first! as? PlistDict else {
            throw FirmwareManifest.ManifestError.missingKey("BuildIdentity in BuildIdentities")
        }
        guard let identityManifest = buildIdentity["Manifest"] as? PlistDict else {
            throw FirmwareManifest.ManifestError.missingKey("Manifest in BuildIdentity")
        }

        var newBuildIdentityManifest = PlistDict()
        for (comp, dict) in identityManifest {
            guard var dict = dict as? PlistDict else {
                throw FirmwareManifest.ManifestError.missingKey("component in build identity")
            }
            guard let info = dict["Info"] as? PlistDict else {
                throw FirmwareManifest.ManifestError.missingKey("Info in build identity component")
            }
            guard let path = info["Path"] as? String else {
                throw FirmwareManifest.ManifestError.missingKey("Path in build identity component info")
            }

            let componentURL = restoreDir.appendingPathComponent(path)
            if try Self.isAEA(componentURL) {
                // Apple's manifests hash the decrypted image of an AEA-wrapped
                // component, and an 18.x restore verifies the image it wrote
                // against that digest ("read-back digest verification failed").
                if let cached = precomputedAEADigests?.digest(forAEAFile: componentURL) {
                    if verbose {
                        print("  [manifest] reused precomputed digest for \(componentURL.lastPathComponent)")
                    }
                    dict["Digest"] = cached
                } else {
                    dict["Digest"] = try decryptedDigest(of: componentURL)
                }
                newBuildIdentityManifest[comp] = dict
                continue
            }
            // Mapped, not read. This loop hashes every component the build
            // identity names, and that list includes `OS` — the filesystem
            // DMG, which is ten gigabytes. Reading it meant holding all of it
            // while SHA384 walked it; mapping means the kernel pages it in
            // ahead of the hash and evicts behind it.
            let componentData = try Data(
                contentsOf: componentURL,
                options: .mappedIfSafe,
            )
            let finalData = try patchIm4pTypeTag(comp, info["Img4PayloadType"] as? String, componentData)
            let shaHash = SHA384.hash(data: finalData)
            dict["Digest"] = Data(shaHash)
            newBuildIdentityManifest[comp] = dict
        }

        buildIdentity["Manifest"] = newBuildIdentityManifest
        buildManifest["BuildIdentities"] = [buildIdentity]
        return buildManifest
    }

    static func isAEA(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try handle.read(upToCount: 4) == Data("AEA1".utf8)
    }

    /// Streams a file from disk using a single reused 4 MiB buffer and returns
    /// its SHA-384 digest without per-chunk heap allocations.
    public static func sha384File(at url: URL) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(fd) }
        _ = Darwin.fcntl(fd, F_RDAHEAD, 1)

        let chunkSize = 4 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 4096)
        defer { buffer.deallocate() }

        var hasher = SHA384()
        while true {
            let bytesRead = Darwin.read(fd, buffer, chunkSize)
            if bytesRead > 0 {
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: bytesRead))
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return Data(hasher.finalize())
    }

    /// The SHA-384 of an AEA archive's decrypted payload, streamed straight from
    /// `/usr/bin/aea decrypt` stdout so no multi-gigabyte temporary plaintext
    /// file is written to disk.
    private func decryptedDigest(of url: URL) throws -> Data {
        let key = try vphoneRunBlocking { try await VPhoneAEA.symmetricKey(of: url) }
        return try Self.streamingDecryptedDigest(of: url, keyValue: key, verbose: verbose)
    }

    static func streamingDecryptedDigest(
        of url: URL,
        keyValue: String,
        verbose: Bool = false,
    ) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/aea")
        process.arguments = ["decrypt", "-i", url.path, "-key-value", keyValue]
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        // Close parent copies of the child's write ends so EOF arrives when aea exits.
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        final class StderrBox: @unchecked Sendable {
            var data = Data()
        }
        let stderrBox = StderrBox()
        let stderrGroup = DispatchGroup()
        stderrGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrBox.data = (try? stderrPipe.fileHandleForReading.readToEnd()) ?? Data()
            try? stderrPipe.fileHandleForReading.close()
            stderrGroup.leave()
        }

        var hasher = SHA384()
        var readError: Error?
        let stdoutHandle = stdoutPipe.fileHandleForReading
        defer { try? stdoutHandle.close() }
        do {
            while let chunk = try stdoutHandle.read(upToCount: 4 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            readError = error
            if process.isRunning {
                process.terminate()
            }
        }

        process.waitUntilExit()
        stderrGroup.wait()

        if let readError {
            throw readError
        }
        guard process.terminationStatus == 0 else {
            let stderrText = String(decoding: stderrBox.data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw PatcherError.invalidFormat("Unable to decrypt \(url.lastPathComponent): \(stderrText)")
        }
        if verbose {
            print("  [manifest] hashed the decrypted \(url.lastPathComponent)")
        }
        return Data(hasher.finalize())
    }

    private func serializePayload(_ buildManifest: PlistDict) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: buildManifest,
            format: .xml,
            options: 0,
        )
    }
}

func patchIm4pTypeTag(_ component: String, _ declaredType: String?, _ data: Data) throws -> Data {
    guard [
        "RestoreKernelCache",
        "RestoreDeviceTree",
        "RestoreSEP",
        "RestoreLogo",
        "RestoreTrustCache",
        "RestoreDCP",
        "Ap,RestoreDCP2",
        "Ap,RestoreTMU",
        "Ap,RestoreCIO",
        "Ap,DCP2",
        "Ap,RestoreSecureM3Firmware",
        "Ap,RestoreSecurePageTableMonitor",
        "Ap,RestoreTrustedExecutionMonitor",
        "Ap,RestorecL4",
    ].contains(component) else {
        return data
    }
    guard let declaredType else {
        throw FirmwareManifest.ManifestError.missingKey("Img4PayloadType in build identity component info")
    }
    return try IM4P(data).renamed(to: declaredType).data
}
