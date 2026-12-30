// CryptexFilesystemPatcher.swift — CryptexFilesystemPatcher.
//
// Merge the cryptex filesystems inside the main OS filesystem.
//
// A watchOS image has no cryptexes: its dyld caches are in the OS image, and
// only the guest payload is added before the seal.
//
// 1. Collect the AppOS and SystemOS Cryptex from the iPhone BuildManifest
// 2. With the OS, AppOS, and SystemOS images, attach them and copy them to a target image
// 3. Create trustcache for resulting image
// 4. Create mtree for resulting image
// 5. Generate digest.db and SystemVolume root_hash
// 6. Join mtree and digest.db to Ap,SystemVolumeCanonicalMetadata
//
// The supporting steps live beside this file: CryptexFilesystemPatcherGuestPayload.swift,
// CryptexFilesystemPatcherSealing.swift, CryptexFilesystemPatcherManifest.swift,
// CryptexFilesystemPatcherAEA.swift, CryptexFilesystemPatcherDiskImage.swift and
// CryptexFilesystemPatcherProcess.swift.

import CryptoKit
import Darwin
import Foundation
import Img4tool
import VPhoneArchiveKit
import VPhoneCoreKit
import VPhonePatchKit

/// Patcher for the Filesystem payload.
public final class CryptexFilesystemPatcher: BufferedPatcher, PatchOutcomeReporting {
    public let component = "Filesystem"
    public let restoreDir: URL
    public let verbose: Bool
    public let noBinpack: Bool
    public let precomputedAEADigests: PrecomputedAEADigestCache?
    let resources = VPhoneResources.resolve()
    public var gate: VPhonePatchGate = .unrestricted

    var buildManiest: Data
    var rebuiltData: Data?
    /// The guest's `VPhoneGuestDevice.Family`, from the preserved iPhone manifest.
    lazy var guestFamily = VPhoneGuestDevice.Family(rawValue: FirmwarePipeline.guestFamily(restoreDir: restoreDir)) ?? .iPhone
    var tmpDirectories: [URL] = []
    var attachedDevices: Set<String> = []
    /// The CDHashes of each binary the merge signed again, mapped to the ones
    /// it had in the IPSW, so it keeps Apple's constraint category.
    var resignedCDHashes: [Data: [Data]] = [:]
    /// Active ownership ledger while mutating an unprivileged (`geteuid() != 0`)
    /// `noowners` APFS target volume. Applied offline onto the raw image after
    /// detach via `VPhoneAPFSInodeTable.applyLedger`.
    var targetOwnershipLedger: VPhoneAPFSOwnershipLedger?
    /// What became of ``FirmwareRestoreImagePatchSet/frameSize``: known only
    /// with the image mounted, so `findAll()` cannot say.
    var frameSizeResult: FrameSizeResult?
    /// Every part of ``FirmwareRestoreImagePatchSet/watchAudio`` is in the image.
    var watchAudioComplete = false
    /// `st_dev` of the mounted target volume while `targetOwnershipLedger` is
    /// active, so host-side temp file operations never pollute the guest ledger.
    var targetMountDevice: dev_t?

    // MARK: - Init

    public init(
        buildManiest: Data,
        restoreDir: URL,
        verbose: Bool = true,
        noBinpack: Bool = false,
        precomputedAEADigests: PrecomputedAEADigestCache? = nil,
    ) {
        self.buildManiest = buildManiest
        self.restoreDir = restoreDir
        self.verbose = verbose
        self.noBinpack = noBinpack
        self.precomputedAEADigests = precomputedAEADigests
    }

    deinit {
        for device in Array(attachedDevices) {
            try? detachImage(deviceNode: device)
        }
        if attachedDevices.isEmpty {
            for tmp in tmpDirectories {
                try? FileManager.default.removeItem(at: tmp)
            }
            VPhoneWorkFolderGuard.shared.cleanedUp()
        } else {
            let left = tmpDirectories.map(\.path).joined(separator: ", ")
            fputs("warning: filesystem patch image is still attached; left \(left)\(VPhoneWorkFolderGuard.shared.note)\n", stderr)
        }
    }

    // MARK: - Patcher

    /// Whether this step has anything to do on the system being merged. A step
    /// the gate allows but this image has no use for is left out of the records
    /// rather than reported as applied.
    func applies(_ identifier: String) -> Bool {
        switch identifier {
        case FirmwareRestoreImagePatchSet.surfaceCompression: isIOS18
        case FirmwareRestoreImagePatchSet.watchAudio: guestFamily == .watch
        case FirmwareRestoreImagePatchSet.trustedDarwinOS: guestFamily == .iPhone || guestFamily == .iPad
        // Tried on iPhone and iPad guests only; a watch keeps its customer release type.
        case FirmwareRestoreImagePatchSet.internalReleaseType: guestFamily == .iPhone || guestFamily == .iPad
        default: true
        }
    }

    /// The steps this guest has no use for. A step that finds nothing to
    /// change throws, so there is no other silent outcome here.
    var patchesNotNeeded: [String: String] {
        var facts = Dictionary(uniqueKeysWithValues: Self.steps.map(\.identifier)
            .filter { $0 != FirmwareRestoreImagePatchSet.surfaceCompression && !applies($0) }
            .map { ($0, "the guest is a \(guestFamily.rawValue)") })
        if case let .notNeeded(fact) = frameSizeResult?.outcome {
            facts[FirmwareRestoreImagePatchSet.frameSize] = fact
        }
        return facts
    }

    var patchesInPlace: Set<String> {
        frameSizeResult?.outcome == .alreadyInPlace ? [FirmwareRestoreImagePatchSet.frameSize] : []
    }

    var patchesLeftOut: [String: FirmwarePatchLeftOut] {
        guard case let .leftOut(leftOut) = frameSizeResult?.outcome else { return [:] }
        return [FirmwareRestoreImagePatchSet.frameSize: leftOut]
    }

    var recordsFromApply: [PatchRecord] {
        (watchAudioComplete ? [Self.record(of: FirmwareRestoreImagePatchSet.watchAudio)] : [])
            + (frameSizeResult?.record.map { [$0] } ?? [])
    }

    var patchesUntriedByVersion: Set<String> {
        let step = FirmwareRestoreImagePatchSet.surfaceCompression
        return applies(step) ? [] : [step]
    }

    /// The steps whose outcome only the merge knows.
    static let stepsDecidedByMerge: Set<String> = [
        FirmwareRestoreImagePatchSet.frameSize, FirmwareRestoreImagePatchSet.watchAudio,
    ]

    /// One record per step the gate lets through, but for those whose record
    /// comes from the merge. The merge itself is the patcher: the pipeline
    /// builds it only when the merge is on.
    public func findAll() throws -> [PatchRecord] {
        Self.steps.map(\.identifier).filter {
            gate.isEnabled($0) && applies($0) && !Self.stepsDecidedByMerge.contains($0)
        }.map(Self.record(of:))
    }

    private static func record(of identifier: String) -> PatchRecord {
        PatchRecord(
            patchID: identifier,
            component: "",
            fileOffset: 0,
            originalBytes: Data(),
            patchedBytes: Data(),
            description: steps.first { $0.identifier == identifier }?.description ?? "",
        )
    }

    static let steps: [(identifier: String, description: String)] = [
        (FirmwareRestoreImagePatchSet.cryptexMerge, "Merge the cryptex filesystems inside the OS filesystem"),
        (FirmwareRestoreImagePatchSet.gpuDriver, "Install the paravirtual GPU driver"),
        (FirmwareRestoreImagePatchSet.surfaceCompression, "Turn off CoreAnimation's surface compression (iOS 18)"),
        (FirmwareRestoreImagePatchSet.mobileActivation, "Patch mobileactivationd"),
        (FirmwareRestoreImagePatchSet.vphoned, "Install vphoned and its launch daemon"),
        (FirmwareRestoreImagePatchSet.launchdCacheLoader, "Patch launchd_cache_loader"),
        (FirmwareRestoreImagePatchSet.virtualBluetooth, "Enable LE connections over the virtual Bluetooth controller"),
        (FirmwareRestoreImagePatchSet.watchAudio, "Install the virtio sound HAL plugin for a watch"),
        (FirmwareRestoreImagePatchSet.frameSize, "Submit display frames in the size the guest's kernel accepts"),
        (FirmwareRestoreImagePatchSet.debugserver, "Re-sign debugserver so it can attach in the guest"),
        (FirmwareRestoreImagePatchSet.launchdJetsam, "Patch launchd's jetsam panic guard"),
        (FirmwareRestoreImagePatchSet.trustedDarwinOS, "Restore as trusted darwinOS and add cryptexctl"),
        (FirmwareRestoreImagePatchSet.internalReleaseType, "Mark the release Internal for offline app authorization"),
    ]

    /// Whether this guest is restored as trusted darwinOS.
    var trustedDarwinOS: Bool {
        gate.isEnabled(FirmwareRestoreImagePatchSet.trustedDarwinOS)
            && applies(FirmwareRestoreImagePatchSet.trustedDarwinOS)
    }

    @discardableResult
    public func apply() throws -> Int {
        print("Merging filesystems…")
        let (unencryptedImage, aeaImage) = try mergeFilesystems()
        defer {
            if attachedDevices.isEmpty {
                try? FileManager.default.removeItem(at: unencryptedImage)
            }
        }

        print("Creating trustcache…")
        let trustcachePath = try createTrustcache(filesystem: unencryptedImage)

        print("Creating mtree…")
        // The restore gets the image as encrypted above, so whatever changes
        // from here on is what its mtree finds different (see parseEditTime).
        let editStart = Date()
        let didEdit = try removeSpecificSystemFiles(filesystem: unencryptedImage)
        let mtreePath = try createMtree(filesystem: unencryptedImage)

        print("Creating digest database and root hash…")
        // The merged image was shrunk to its minimum size. With a remap,
        // apfs_sealvolume copies the whole fsroot tree first and fails with
        // ENOSPC (exit 65) in the space that is left.
        try growImage(dmg: unencryptedImage, by: Self.sealHeadroom)
        let (digestDbPath, rootHashPath) = try createDigestAndHash(
            filesystem: unencryptedImage,
            mtree: mtreePath,
            remap: didEdit,
            editedSince: editStart,
        )
        let metadataPath = try compressCanonicalMetadata(mtree: mtreePath, digestDb: digestDbPath)
        let rootHashContainer = try wrapRootHash(rootHashPath)

        // update trustcache, metadata, root_hash path
        let updatedManifest = try setUpdatedComponentsInManifest(
            filesystem: aeaImage,
            trustcache: trustcachePath,
            metadata: metadataPath,
            rootHash: rootHashContainer,
        )
        rebuiltData = try serializePayload(updatedManifest)

        guard attachedDevices.isEmpty else {
            throw VPhonePatchKit.PatcherError.patchVerificationFailed("The filesystem image is still attached. Detach it, then try again.")
        }

        return 1
    }

    /// Get the patched data.
    public var patchedData: Data {
        rebuiltData!
    }

    /// Pin the mounted target volume, attaching `targetOwnershipLedger` when
    /// running unprivileged so every confined directory operation records true
    /// guest POSIX ownership and permissions.
    func pinTargetMount(_ targetMount: String) throws -> VPhoneConfinedDirectory {
        try VPhoneConfinedDirectory.pin(
            absolutePath: targetMount,
            ownershipLedger: targetOwnershipLedger,
        )
    }

    /// mergeFilesystems merges the main OS filesystem with the Cryptexes filesystems.
    /// It returns the path of the merged image (plain and encrypted)
    func mergeFilesystems() throws -> (URL, URL) {
        let osPath = try componentPath("OS")
        let osDmgPath = try decryptAeaFile(restoreDir.appending(path: osPath))
        let newDmgPath = restoreDir.appending(path: "new-filesystem.dmg")

        let tmpDir = try createTmpDir()
        let targetImagePath = tmpDir.appending(path: "disk.dmg")
        let targetLedger: VPhoneAPFSOwnershipLedger? = geteuid() == 0
            ? nil
            : VPhoneAPFSOwnershipLedger(defaultOwner: (0, 0))
        do {
            let targetDevice: String
            let targetMount: String
            if let targetLedger {
                print("- Preparing unsealed OS image…")
                (targetDevice, targetMount) = try prepareUnsealedTargetImage(
                    from: osDmgPath,
                    to: targetImagePath,
                    targetLedger: targetLedger,
                )
            } else {
                print("- Converting OS image…")
                try convertToRawImage(input: osDmgPath, output: targetImagePath)
                // The decrypted OS image is only the conversion's input. Gone now,
                // its ~7 GB are free for the merge, which on a nearly full disk
                // otherwise runs out of room (iOS 18.6 22G86 with 24 GB free).
                try? FileManager.default.removeItem(at: osDmgPath)
                (targetDevice, targetMount) = try attachImage(path: targetImagePath, forceRW: true)
            }
            targetOwnershipLedger = targetLedger
            if targetLedger != nil {
                var mountInfo = stat()
                if stat(targetMount, &mountInfo) == 0 {
                    targetMountDevice = mountInfo.st_dev
                }
            }
            defer {
                targetOwnershipLedger = nil
                targetMountDevice = nil
                try? detachImage(deviceNode: targetDevice)
            }

            if guestFamily != .watch {
                print("- Merging App OS cryptex…")
                try copyCryptex(targetMount: targetMount, appOS: true)

                print("- Merging System OS cryptex…")
                try copyCryptex(targetMount: targetMount, systemOS: true)

                print("- Fixing dyld cache…")
                try addDyldSymlinks(targetMount: targetMount)
            }

            if gate.isEnabled(FirmwareRestoreImagePatchSet.gpuDriver) {
                print("- Fixing GPU driver…")
                try addGpuDriver(targetMount: targetMount)
            }
            if gate.isEnabled(FirmwareRestoreImagePatchSet.surfaceCompression), isIOS18 {
                print("- Turning off CoreAnimation's surface compression (iOS 18)…")
                try addCoreAnimationDefaults(targetMount: targetMount)
            }

            if gate.isEnabled(FirmwareRestoreImagePatchSet.mobileActivation) {
                print("- Patching mobile activation…")
                try patchMobileActivation(targetMount: targetMount)
            }

            if gate.isEnabled(FirmwareRestoreImagePatchSet.vphoned) {
                print("- Adding vphoned…")
                try addVphoned(targetMount: targetMount)
                try injectLaunchDaemons(targetMount: targetMount)
            }
            if gate.isEnabled(FirmwareRestoreImagePatchSet.launchdCacheLoader) {
                try patchLaunchdCacheLoader(targetMount: targetMount)
            }
            if gate.isEnabled(FirmwareRestoreImagePatchSet.virtualBluetooth) {
                try editGuestFile(CustomFirmwareBluetoothVirtualController.relativePath, targetMount: targetMount, mode: 0o644) { file in
                    try CustomFirmwareBluetoothVirtualController.patch(at: file)
                }
                print("  [+] \(CustomFirmwareBluetoothVirtualController.feature) on")
            }
            if gate.isEnabled(FirmwareRestoreImagePatchSet.watchAudio), applies(FirmwareRestoreImagePatchSet.watchAudio) {
                print("- Adding the watch speaker…")
                try addWatchAudio(targetMount: targetMount)
                watchAudioComplete = try patchWatchAudioBudget(targetMount: targetMount)
            }
            if gate.isEnabled(FirmwareRestoreImagePatchSet.frameSize) {
                print("- Comparing the display frame sizes…")
                try matchFrameSize(targetMount: targetMount)
            }
            if gate.isEnabled(FirmwareRestoreImagePatchSet.debugserver) {
                print("- Re-signing debugserver for in-guest attach…")
                try patchDebugserver(targetMount: targetMount)
            }
            if gate.isEnabled(FirmwareKernelKRWPatchSet.guestTools) {
                print("- Adding libvmapplekrw guest tools…")
                try addVMAppleKRWTools(targetMount: targetMount)
            }
            if gate.isEnabled(FirmwareRestoreImagePatchSet.launchdJetsam) {
                print("- Patching launchd's jetsam panic guard…")
                try patchLaunchdJetsam(targetMount: targetMount)
            }
            if trustedDarwinOS {
                print("- Adding cryptexctl for trusted darwinOS…")
                try addCryptexctl(targetMount: targetMount)
            }
            if gate.isEnabled(FirmwareRestoreImagePatchSet.internalReleaseType), applies(FirmwareRestoreImagePatchSet.internalReleaseType) {
                print("- Marking the release Internal for offline app authorization…")
                try markInternalReleaseType(targetMount: targetMount)
            }
            try removeHostEventLog(mount: targetMount)
        }

        guard attachedDevices.isEmpty else {
            throw VPhonePatchKit.PatcherError.patchVerificationFailed("The filesystem image is still attached. Detach it, then try again.")
        }

        print("- Finalizing merged image…")
        try shrinkImage(dmg: targetImagePath)
        if let targetLedger {
            print("- Applying POSIX ownership and permissions to APFS inodes…")
            let patchedInodes = try VPhoneAPFSInodeTable.applyLedger(
                targetLedger,
                imageAt: targetImagePath,
                volume: .first,
            )
            print("  [+] Updated \(patchedInodes) APFS inodes")
        }
        try moveMergedImage(from: targetImagePath, to: newDmgPath)
        let metadata = try getAeaMetadata(restoreDir.appending(path: osPath))
        let key = try getAeaKey(restoreDir.appending(path: osPath), metadata: metadata)
        let finalFile = newDmgPath.appendingPathExtension("aea")
        let finalDestination = restoreDir.appending(path: finalFile.lastPathComponent)
        if FileManager.default.fileExists(atPath: finalDestination.path) {
            try FileManager.default.removeItem(at: finalDestination)
        }
        // Hash `newDmgPath` before `apply()` mutates it for mtree/sealing so
        // `ManifestHashPatcher` can reuse the digest instead of decrypting
        // `new-filesystem.dmg.aea` again. Run serially before `aea encrypt` to
        // avoid competing for disk/page-cache bandwidth on 8 GB hosts.
        let osPlainDigest: Data? = if precomputedAEADigests != nil {
            try? ManifestHashPatcher.sha384File(at: newDmgPath)
        } else {
            nil
        }
        try encryptAeaFile(newDmgPath, output: finalFile, key: key, metadata: metadata)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: finalDestination.path)
        if let osPlainDigest {
            precomputedAEADigests?.record(digest: osPlainDigest, forAEAFile: finalDestination)
        }
        return (newDmgPath, finalDestination)
    }

    func copyCryptex(targetMount: String, appOS: Bool = false, systemOS: Bool = false) throws {
        guard appOS || systemOS, !(appOS && systemOS) else {
            throw VPhonePatchKit.PatcherError.patchVerificationFailed("Specify exactly one cryptex to copy: AppOS or SystemOS.")
        }

        let sourceAEA: URL?
        let osPath: URL
        if appOS {
            sourceAEA = nil
            osPath = try restoreDir.appending(path: componentPath("Cryptex1,AppOS"))
        } else {
            let aeaURL = try restoreDir.appending(path: componentPath("Cryptex1,SystemOS"))
            sourceAEA = aeaURL
            osPath = try decryptAeaFile(aeaURL)
        }
        // The System OS image is a decrypted copy; drop it once detached.
        defer { if systemOS { try? FileManager.default.removeItem(at: osPath) } }
        if let sourceAEA, let cache = precomputedAEADigests,
           (try? getBuildIdentityManifest(data: buildManiest)["Cryptex1,SystemOS"]) != nil,
           let digest = try? ManifestHashPatcher.sha384File(at: osPath)
        {
            cache.record(digest: digest, forAEAFile: sourceAEA)
        }
        let sourceLedger: VPhoneAPFSOwnershipLedger? = if targetOwnershipLedger != nil {
            VPhoneAPFSOwnershipLedger(originalInodes: try readVolumeInodes(fromDiskImage: osPath))
        } else {
            nil
        }
        let (osDevice, osMount) = try attachImage(path: osPath, readonly: true)
        defer { try? detachImage(deviceNode: osDevice) }

        let target = try pinTargetMount(targetMount)
        let relative = appOS ? "System/Cryptexes/App" : "System/Cryptexes/OS"
        try target.removeItem(relative)
        _ = try target.directory(relative, create: true)
        try copyImageContents(
            source: URL(filePath: osMount),
            destination: URL(filePath: targetMount).appending(path: relative),
            sourceLedger: sourceLedger,
            targetLedger: targetOwnershipLedger,
            clearSetID: false,
        )
    }

    func createTmpDir() throws -> URL {
        let tmpDir = restoreDir.appending(path: ".filesystem-patch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: false)
        tmpDirectories.append(tmpDir)
        VPhoneWorkFolderGuard.shared.made(tmpDir)
        return tmpDir
    }

    /// Creates a private mount-point directory under /private/var/tmp so
    /// rootless `diskutil image attach` does not target an external `noowners`
    /// volume, while keeping large working images beside `restoreDir`.
    func createMountDir() throws -> URL {
        var template = Array("/private/var/tmp/vphone-cryptex-mnt.XXXXXXXX".utf8CString)
        let created = template.withUnsafeMutableBufferPointer { buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        }
        guard let created else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let mountDir = URL(fileURLWithPath: created, isDirectory: true)
        tmpDirectories.append(mountDir)
        VPhoneWorkFolderGuard.shared.made(mountDir)
        return mountDir
    }
}
