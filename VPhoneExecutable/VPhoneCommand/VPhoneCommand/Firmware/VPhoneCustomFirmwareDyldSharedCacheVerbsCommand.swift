// VPhoneCustomFirmwareDyldSharedCacheVerbsCommand.swift — `cfw` verbs for the dyld-shared-cache patchers.
//
// Each command here is a thin face over a type in `FirmwarePatcher/DSC/Patchers/`,
// and each one answers to the same verb name, the same positional arguments and
// the same flags as the `scripts/patchers/cfw.py` subcommand it replaces
// (`cfw.py:356-432`). That is not a stylistic choice: `scripts/cfw_install*.sh`,
// `cfw-kit/lib/base_stages.sh` and `scripts/patch_{camera,hv_vmm}_userland.sh`
// invoke these by hand-written argv, so the argv is the contract.
//
// The install reads one line of the output, a `FirmwareGuestPatchOutcome` that
// says why a patch is not needed. For the rest the bar for stdout is that an
// install log still reads like the Python's — which is why every command passes
// `log: stdout` rather than letting the library default to stderr, and prints
// nothing of its own on top. The library already emits the Python's lines,
// including the trailing "… complete".
//
// Exit codes follow the Python exactly: every one of these verbs exits 0 on a
// no-op as well as on a patch, and non-zero only when the patcher throws.

import ArgumentParser
import FirmwarePatcher
import Foundation
import os

/// The optional undo-log flags every cache patch verb carries.
///
/// When `cfw install` runs a cache verb it passes `--undo-log <path>` and
/// `--undo-id <patch identifier>`: the verb captures the original bytes of
/// every write and appends them, tagged with the identifier, to the log at that
/// path. A later `cfw update-environment` reads the same log and, for a patch
/// the VM has since turned off, puts those bytes back. Nothing a researcher runs
/// by hand passes these, so capture stays off by default and the verbs write
/// exactly what they wrote before.
struct DyldSharedCacheUndoOptions: ParsableArguments {
    @Option(name: .customLong("undo-log"), help: "Record original bytes to this log for later revert")
    var undoLog: String?

    @Option(name: .customLong("undo-id"), help: "Patch identifier to tag the recorded bytes with")
    var undoID: String?

    var captures: Bool {
        undoLog != nil
    }

    /// Fold this verb's captured runs into the log file beside the cache.
    ///
    /// A run that captured nothing — an idempotent re-patch over already-written
    /// sites, a self-gated no-op, or a dry run — leaves the log exactly as it is,
    /// so the originals an earlier run recorded for this patch are kept (see
    /// ``DyldSharedCacheUndoLog/updated(existing:captured:patchID:)``). A dry run
    /// never writes. The log is given the owner and mode of the cache's own main
    /// chunk, not 0777: it lives inside the guest System volume, whose modes
    /// stay unchanged (AGENTS.md). A verb that captured no words leaves the
    /// words file alone instead of reading and rewriting hundreds of megabytes.
    func persist(_ captured: DyldSharedCacheUndoLog, dryRun: Bool) throws {
        guard let undoLog, captures, !dryRun, !captured.isEmpty else { return }
        if let batch = DyldSharedCacheBatchRuntime.currentUndoAccumulator(for: undoLog) {
            batch.record(captured: captured, patchID: undoID ?? "")
            return
        }
        let url = URL(fileURLWithPath: undoLog)
        let wordsPath = DyldSharedCacheUndoLog.wordsPath(forLog: undoLog)
        let withWords = captured.words.values.contains { !$0.isEmpty }
        let existing = withWords
            ? (try? DyldSharedCacheUndoLog.load(log: url)) ?? nil
            : (try? Data(contentsOf: url)).flatMap { try? DyldSharedCacheUndoLog.decode($0) }
        guard let merged = DyldSharedCacheUndoLog.updated(
            existing: existing, captured: captured, patchID: undoID ?? "",
        ) else { return }
        if withWords {
            try merged.write(log: url)
        } else {
            try merged.encoded().write(to: url, options: .atomic)
        }
        // Match the cache chunk's owner and mode rather than widening it: the
        // directory name is the cache directory, so its main chunk is the
        // reference for what a file here should be owned and permissioned as.
        let mainChunk = DyldSharedCacheChunkSet.mainCacheURL(in: url.deletingLastPathComponent())
        var metadata = stat()
        if lstat(mainChunk.path, &metadata) == 0 {
            for path in [url.path, wordsPath] where FileManager.default.fileExists(atPath: path) {
                chmod(path, metadata.st_mode & 0o7777)
                chown(path, metadata.st_uid, metadata.st_gid)
            }
        }
    }
}

enum VPhoneCustomFirmwareDyldSharedCacheVerbs {
    /// Registered into `vphone-cli cfw` by `VPhoneCustomFirmwareCommand`.
    static var all: [ParsableCommand.Type] {
        [
            VPhoneCustomFirmwarePatchMetalVertexIDFormatCommand.self,
            VPhoneCustomFirmwarePatchGLESPrimitiveRestartCommand.self,
            VPhoneCustomFirmwarePatchTextRecognitionANECommand.self,
            VPhoneCustomFirmwarePatchAFSCLZ4FallbackCommand.self,
            VPhoneCustomFirmwarePatchMetalCacheReuseKeyCommand.self,
            VPhoneCustomFirmwarePatchGLESPointDrawCommand.self,
            VPhoneCustomFirmwarePatchGLESBlitCommand.self,
            VPhoneCustomFirmwarePatchGLESDepthClipCommand.self,
            VPhoneCustomFirmwarePatchHomeViewEnvironmentCommand.self,
            VPhoneCustomFirmwarePatchSettingsSoftwareUpdateCommand.self,
            VPhoneCustomFirmwarePatchArm64eX1BootstrapCacheCommand.self,
            VPhoneCustomFirmwarePatchArm64eX1CacheCommand.self,
            VPhoneCustomFirmwareDyldSharedCacheRevertCommand.self,
            VPhoneCustomFirmwareDyldSharedCacheUndoWordsCommand.self,
            VPhoneCustomFirmwarePatchHypervisorVirtualMachineDyldSharedCacheCommand.self,
            VPhoneCustomFirmwarePatchIOMFBSwapEndCommand.self,
            VPhoneCustomFirmwarePatchIOS16MachPortsCommand.self,
            VPhoneCustomFirmwarePrepareIOS16SurfaceCommand.self,
            VPhoneCustomFirmwarePrepareIOS16FramebufferCommand.self,
            VPhoneCustomFirmwarePrepareVideoDecoderCommand.self,
            VPhoneCustomFirmwarePatchIOMFBForceKernCommand.self,
            VPhoneCustomFirmwarePatchQuartzCoreUnrotatedFramebufferCommand.self,
            VPhoneCustomFirmwarePatchDyldSharedCacheMaxSlideCommand.self,
            VPhoneCustomFirmwarePatchLSDEmbeddedRegCommand.self,
            VPhoneCustomFirmwarePatchXPCLWCRCommand.self,
            VPhoneCustomFirmwarePatchLockdownModeCommand.self,
            VPhoneCustomFirmwarePatchMISTrustAuthCommand.self,
            VPhoneCustomFirmwarePatchCameraDyldSharedCacheCommand.self,
            VPhoneCustomFirmwarePatchDyldSharedCacheBatchCommand.self,
        ]
    }

    /// Where the patchers' progress lines go.
    ///
    /// The DSC library defaults some patchers to stderr and some to stdout; the
    /// Python put all of it on stdout, and an install log is read as one stream,
    /// so all eight verbs are pinned here.
    static let stdout: @Sendable (String) -> Void = { line in
        DyldSharedCacheBatchRuntime.recordOutputLine(line)
        print(line)
    }

    /// Tells the install that ran the verb why the patch is not in the guest.
    static func report(_ outcome: FirmwareGuestPatchOutcome) {
        if let line = outcome.line {
            DyldSharedCacheBatchRuntime.recordOutputLine(line)
            print(line)
        }
    }

    /// `int(value, 0)`, which is how `cfw.py` reads `--target-size 0x560`.
    ///
    /// Base is taken from the prefix, so `0x560`, `0o2540`, `0b10101100000` and
    /// `1376` are the same number and a bare `0560` is decimal — Python's rule,
    /// not C's. Underscores are accepted as digit separators, as Python accepts
    /// them.
    static func parseCInteger(_ value: String) throws -> UInt32 {
        let cleaned = value.replacingOccurrences(of: "_", with: "")
        let (radix, digits): (Int, Substring) =
            switch cleaned.prefix(2).lowercased() {
            case "0x": (16, cleaned.dropFirst(2))
            case "0o": (8, cleaned.dropFirst(2))
            case "0b": (2, cleaned.dropFirst(2))
            default: (10, cleaned[...])
            }
        guard !digits.isEmpty, let parsed = UInt32(digits, radix: radix) else {
            throw ValidationError("'\(value)' is not a valid number. Enter a decimal or hexadecimal value.")
        }
        return parsed
    }
}

/// Where the X1 verbs keep their plans: the user's data root unless told
/// otherwise. A plan is keyed on the cache's bytes and this build, so reusing
/// one is the same as planning again.
struct X1PlanCacheOptions: ParsableArguments {
    @Option(name: .customLong("plan-cache"), help: "Directory for stored X1 plans (default: x1-plans in the vphone data root)")
    var directory: String?

    @Flag(name: .customLong("no-plan-cache"), help: "Plan from scratch and store nothing")
    var disabled = false

    var cache: DyldSharedCacheArm64eX1PlanCache? {
        guard !disabled else { return nil }
        return directory.map { DyldSharedCacheArm64eX1PlanCache(root: URL(fileURLWithPath: $0)) }
            ?? DyldSharedCacheArm64eX1PlanCache()
    }
}

struct VPhoneCustomFirmwarePatchArm64eX1BootstrapCacheCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-arm64e-x1-bootstrap-cache",
        abstract: "Lower the cache code needed before launchd installs on-demand X1 handling",
    )

    @Argument(transform: URL.init(fileURLWithPath:)) var directory: URL
    @Flag(name: .customLong("dry-run")) var dryRun = false
    @OptionGroup var undo: DyldSharedCacheUndoOptions
    @OptionGroup var planCache: X1PlanCacheOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        try DyldSharedCacheArm64eX1BootstrapPatcher.patch(
            directory: directory,
            dryRun: dryRun,
            captureUndo: undo.captures,
            onUndo: { captured.merge($0) },
            planCache: planCache.cache,
            log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
        )
        try undo.persist(captured, dryRun: dryRun)
    }
}

struct VPhoneCustomFirmwarePatchArm64eX1CacheCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-arm64e-x1-cache",
        abstract: "Lower the X1 code in every cache image outside the bootstrap closure",
    )

    @Argument(transform: URL.init(fileURLWithPath:)) var directory: URL
    @Flag(name: .customLong("dry-run")) var dryRun = false
    @OptionGroup var undo: DyldSharedCacheUndoOptions
    @OptionGroup var planCache: X1PlanCacheOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        try DyldSharedCacheArm64eX1BootstrapPatcher.patchRemaining(
            directory: directory,
            dryRun: dryRun,
            captureUndo: undo.captures,
            onUndo: { captured.merge($0) },
            planCache: planCache.cache,
            log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
        )
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-hv-vmm-dsc

struct VPhoneCustomFirmwarePatchHypervisorVirtualMachineDyldSharedCacheCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-hv-vmm-dsc",
        abstract: "Mangle the \"kern.hv_vmm_present\" sysctl name in the userland dyld cache",
        discussion: """
        The EXP variant's userland half of the hv_vmm rename: every cstring
        occurrence of the sysctl name inside an executable mapping is rewritten,
        so the identity, store and consumer-service dylibs that ask "am I in a
        VM?" get ENOENT and read as a real device.

        It is a blacklist, not a list: a site is patched unless the dylib that
        contains it is one of the paravirt consumers that must keep seeing the
        truth — the graphics passthrough and compute/accel fast paths, which
        break if they think they are on bare metal. A site whose containing
        dylib cannot be named stops the patch before anything is written.

        Every page written is re-attested against the cache's code-signature
        slots, and so is every page found already mangled: a cache whose bytes
        and slot hashes disagree is one the guest page-faults on. A re-run is
        therefore a no-op that still repairs attestation.

        Runs while the SystemOS cryptex is mounted on the host, wrapped by
        `scripts/patch_hv_vmm_userland.sh dsc`.
        """,
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Flag(name: .customLong("dry-run"), help: "Report every site and write nothing")
    var dryRun = false

    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        let result = try DyldSharedCacheHypervisorVirtualMachinePatcher.patch(
            chunksDirectory: chunksDirectory,
            dryRun: dryRun,
            captureUndo: undo.captures,
            onUndo: { captured.merge($0) },
            log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
        )
        VPhoneCustomFirmwareDyldSharedCacheVerbs.report(result.guestOutcome)
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-metal-vertex-id-format

struct VPhoneCustomFirmwarePatchMetalVertexIDFormatCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-metal-vertex-id-format",
        abstract: "Serialize legacy GLES vertex ID formats as UInt for the paravirtual GPU",
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Flag(name: .customLong("dry-run"), help: "Report the patch sites without writing")
    var dryRun = false

    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        do {
            try DyldSharedCacheMetalVertexFormatPatcher.patch(
                chunksDirectory: chunksDirectory,
                dryRun: dryRun,
                captureUndo: undo.captures,
                onUndo: { captured.merge($0) },
                log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
            )
        } catch {
            // A rollback failure returns all pre-write originals, including
            // partially written ranges. Preserve them before reporting failure.
            // A verified rollback returns no records and changes no undo log.
            do {
                try undo.persist(captured, dryRun: dryRun)
            } catch let persistenceError {
                throw ValidationError("\(error.localizedDescription) Recovery undo could not be saved: \(persistenceError.localizedDescription)")
            }
            throw error
        }
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-text-recognition-ane

struct VPhoneCustomFirmwarePatchTextRecognitionANECommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-text-recognition-ane",
        abstract: "Run TextRecognition's E5 models on the CPU of a guest without a Neural Engine",
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Flag(name: .customLong("dry-run"), help: "Report the patch sites without writing")
    var dryRun = false

    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        do {
            let result = try DyldSharedCacheTextRecognitionANEPatcher.patch(
                chunksDirectory: chunksDirectory,
                dryRun: dryRun,
                captureUndo: undo.captures,
                onUndo: { captured.merge($0) },
                log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
            )
            VPhoneCustomFirmwareDyldSharedCacheVerbs.report(result.outcome)
        } catch {
            do {
                try undo.persist(captured, dryRun: dryRun)
            } catch let persistenceError {
                throw ValidationError("\(error.localizedDescription) Recovery undo could not be saved: \(persistenceError.localizedDescription)")
            }
            throw error
        }
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-afsc-lz4-fallback

struct VPhoneCustomFirmwarePatchAFSCLZ4FallbackCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-afsc-lz4-fallback",
        abstract: "Route AppleFSCompression LZ4 decmpfs types 15/16 to built-in default type 8 (LZVN)",
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Flag(name: .customLong("dry-run"), help: "Report the patch sites without writing")
    var dryRun = false

    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        do {
            let result = try DyldSharedCacheAFSCLZ4FallbackPatcher.patch(
                chunksDirectory: chunksDirectory,
                dryRun: dryRun,
                captureUndo: undo.captures,
                onUndo: { captured.merge($0) },
                log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
            )
            VPhoneCustomFirmwareDyldSharedCacheVerbs.report(result.outcome)
        } catch {
            do {
                try undo.persist(captured, dryRun: dryRun)
            } catch let persistenceError {
                throw ValidationError("\(error.localizedDescription) Recovery undo could not be saved: \(persistenceError.localizedDescription)")
            }
            throw error
        }
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-gles-primitive-restart

struct VPhoneCustomFirmwarePatchGLESPrimitiveRestartCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-gles-primitive-restart",
        abstract: "Preserve disabled GLES primitive restart through native primitive expansion",
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Flag(name: .customLong("dry-run"), help: "Report the patch sites without writing")
    var dryRun = false

    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        do {
            try DyldSharedCacheGLESPrimitiveRestartPatcher.patch(
                chunksDirectory: chunksDirectory,
                dryRun: dryRun,
                captureUndo: undo.captures,
                onUndo: { captured.merge($0) },
                log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
            )
        } catch {
            // A rollback failure returns all pre-write originals, including
            // partially written ranges. Preserve them before reporting failure.
            // A verified rollback returns no records and changes no undo log.
            do {
                try undo.persist(captured, dryRun: dryRun)
            } catch let persistenceError {
                throw ValidationError("\(error.localizedDescription) Recovery undo could not be saved: \(persistenceError.localizedDescription)")
            }
            throw error
        }
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-metal-cache-reuse-key

struct VPhoneCustomFirmwarePatchMetalCacheReuseKeyCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-metal-cache-reuse-key",
        abstract: "Validate compiler cache identities while permitting reuse across boots",
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Flag(name: .customLong("dry-run"), help: "Report the patch sites without writing")
    var dryRun = false

    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        do {
            try DyldSharedCacheMetalCacheReusePatcher.patch(
                chunksDirectory: chunksDirectory,
                dryRun: dryRun,
                captureUndo: undo.captures,
                onUndo: { captured.merge($0) },
                log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
            )
        } catch {
            // A rollback failure returns all pre-write originals, including
            // partially written ranges. Preserve them before reporting failure.
            // A verified rollback returns no records and changes no undo log.
            do {
                try undo.persist(captured, dryRun: dryRun)
            } catch let persistenceError {
                throw ValidationError("\(error.localizedDescription) Recovery undo could not be saved: \(persistenceError.localizedDescription)")
            }
            throw error
        }
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-gles-depth-clip

struct VPhoneCustomFirmwarePatchGLESDepthClipCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-gles-depth-clip",
        abstract: "Convert GLES viewport depth for the paired compiler clip correction"
    )

    @Argument(transform: URL.init(fileURLWithPath:))
    var chunksDirectory: URL
    @Flag(name: .customLong("dry-run")) var dryRun = false
    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        do {
            try DyldSharedCacheGLESDepthClipPatcher.patch(
                chunksDirectory: chunksDirectory, dryRun: dryRun, captureUndo: undo.captures,
                onUndo: { captured.merge($0) }, log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout
            )
        } catch {
            do { try undo.persist(captured, dryRun: dryRun) }
            catch let persistenceError {
                throw ValidationError("\(error.localizedDescription) Recovery undo could not be saved: \(persistenceError.localizedDescription)")
            }
            throw error
        }
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-gles-blit-orientation

struct VPhoneCustomFirmwarePatchGLESBlitCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-gles-blit-orientation",
        abstract: "Preserve GLES framebuffer copy orientation on paravirtual Metal"
    )

    @Argument(transform: URL.init(fileURLWithPath:)) var chunksDirectory: URL
    @Flag(name: .customLong("dry-run")) var dryRun = false
    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        do {
            try DyldSharedCacheGLESBlitPatcher.patch(
                chunksDirectory: chunksDirectory, dryRun: dryRun, captureUndo: undo.captures,
                onUndo: { captured.merge($0) }, log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout
            )
        } catch {
            do { try undo.persist(captured, dryRun: dryRun) }
            catch let persistenceError {
                throw ValidationError("\(error.localizedDescription) Recovery undo could not be saved: \(persistenceError.localizedDescription)")
            }
            throw error
        }
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-gles-point-draw

struct VPhoneCustomFirmwarePatchGLESPointDrawCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-gles-point-draw",
        abstract: "Submit valid GLES points despite missing paravirtual pipeline usage flags",
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Flag(name: .customLong("dry-run"), help: "Report the patch sites without writing")
    var dryRun = false

    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        do {
            try DyldSharedCacheGLESPointDrawPatcher.patch(
                chunksDirectory: chunksDirectory,
                dryRun: dryRun,
                captureUndo: undo.captures,
                onUndo: { captured.merge($0) },
                log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
            )
        } catch {
            // A rollback failure returns all pre-write originals, including
            // partially written ranges. Preserve them before reporting failure.
            // A verified rollback returns no records and changes no undo log.
            do {
                try undo.persist(captured, dryRun: dryRun)
            } catch let persistenceError {
                throw ValidationError("\(error.localizedDescription) Recovery undo could not be saved: \(persistenceError.localizedDescription)")
            }
            throw error
        }
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-iomfb-swapend

struct VPhoneCustomFirmwarePatchIOMFBSwapEndCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-iomfb-swapend",
        abstract: "Make IOMobileFramebuffer's _kern_SwapEnd submit what the guest's kernel accepts",
        discussion: """
        The kernel compares the size of a submitted frame with the one it was
        built for and refuses any other, so a userland from another release
        presents nothing and the VM window stays black. Screenshots taken in the
        guest still work, because they do not go through this call.

        --kernel reads the accepted size from the guest's kernelcache, and the
        two sizes decide. Equal sizes need nothing. A 0x830-byte swap for a
        kernel that accepts 0x6e0 is converted field by field, because most of
        its fields moved. A swap below 0x560 bytes is resized for a kernel that
        accepts 0x560. No change is known for any other pair: it is reported as
        left out, and nothing is written.

        --target-size sets the size instead, in any base `int(x, 0)` reads, and
        rewrites only the size move of an older release. Default is 0x588 for a
        stock 26.4 base; iOS 26.0, 18, 17 and 16 use 0x560.

        The site is found by shape, not offset: the selector move, then the size
        move, then the two zeroed argument registers, then the call. A userland
        whose SwapEnd no longer has that shape is an error, not a silent skip.

        Already-correct is a no-op that still re-attests, so re-running over a
        patched cache is safe.
        """,
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Option(
        name: .customLong("kernel"),
        help: "The guest's kernelcache (IMG4, IM4P or Mach-O), to read the accepted size from",
        transform: URL.init(fileURLWithPath:),
    )
    var kernel: URL?

    @Option(
        name: .customLong("target-size"),
        help: "Payload size the base kernel's userclient accepts (hex or decimal)",
        transform: VPhoneCustomFirmwareDyldSharedCacheVerbs.parseCInteger,
    )
    var targetSize: UInt32?

    @Flag(name: .customLong("dry-run"), help: "Report the site and the rewrite, and write nothing")
    var dryRun = false

    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func validate() throws {
        guard kernel == nil || targetSize == nil else {
            throw ValidationError("Use --kernel or --target-size, not both.")
        }
    }

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        let accepted = try kernel.map {
            try IOMobileFramebufferSwapEndKernelSize.acceptedSize(in: Data(contentsOf: $0))
        }
        if let accepted {
            print("  [.] the guest's kernel accepts a 0x\(String(accepted, radix: 16, uppercase: true))-byte swap")
        }
        let result = try DyldSharedCacheIOMFBSwapEndPatcher.patch(
            chunksDirectory: chunksDirectory,
            targetSize: accepted ?? targetSize ?? DyldSharedCacheIOMFBSwapEndPatcher.defaultTargetSize,
            matchingKernel: accepted != nil,
            dryRun: dryRun,
            captureUndo: undo.captures,
            onUndo: { captured.merge($0) },
            log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
        )
        try undo.persist(captured, dryRun: dryRun)
        VPhoneCustomFirmwareDyldSharedCacheVerbs.report(result.outcome)
    }
}

// MARK: - patch-iomfb-force-kern

struct VPhoneCustomFirmwarePatchIOMFBForceKernCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-iomfb-force-kern",
        abstract: "Retarget IOMobileFramebuffer's public Swap* trampolines onto their _kern_Swap* siblings",
        discussion: """
        iOS 27's IOMobileFramebuffer defaults present onto the `_virt_*`
        callback path, which the 26.4 paravirt GPU never receives — so the host
        scans out nothing and the VZ view stays black. Each public
        `_IOMobileFramebufferSwap*` entry point is a thin dispatch trampoline;
        this retargets its branch at the `_kern_Swap*` sibling, which is the
        userclient method-5 path the paravirt GPU does scan out.

        Only a function that still looks like a thin trampoline is retargeted.
        One that does not is left on the virt path and reported, and a cache
        missing a required entry point is refused before anything is written —
        so a half-forced IOMFB is not a state this can leave behind.

        `_kern_Swap*` are stripped local symbols, so the cache's `.symbols`
        side file has to be present; without it there would be zero pairs to
        find, which would read as "this userland has none".

        Pairs with the KernelCustomFirmwarePatchIomfbSwap kernel patches, which make the
        userclient accept 27's native 0x6e0 SwapEnd struct. Modified pages are
        re-attested; an already-forced cache is a no-op.
        """,
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Flag(name: .customLong("dry-run"), help: "Report every entry point and write nothing")
    var dryRun = false

    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        try DyldSharedCacheIOMFBForceKernPatcher.patch(
            chunksDirectory: chunksDirectory,
            dryRun: dryRun,
            captureUndo: undo.captures,
            onUndo: { captured.merge($0) },
            log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
        )
        try undo.persist(captured, dryRun: dryRun)
    }
}

struct VPhoneCustomFirmwarePrepareIOS16FramebufferCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "prepare-ios16-framebuffer",
        abstract: "Prepare UUID-checked runtime metadata for the iOS 16 framebuffer adapter"
    )
    @Argument(transform: URL.init(fileURLWithPath:)) var chunksDirectory: URL
    @Argument(transform: URL.init(fileURLWithPath:)) var output: URL
    func run() throws {
        let metadata = try DyldSharedCacheIOS16SurfaceAdapter.swapMetadata(directory: chunksDirectory)
        try metadata.write(to: output, options: .atomic)
    }
}

struct VPhoneCustomFirmwarePrepareIOS16SurfaceCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "prepare-ios16-surface",
        abstract: "Prepare UUID-checked runtime metadata for the iOS 16 IOSurface adapter"
    )
    @Argument(transform: URL.init(fileURLWithPath:)) var chunksDirectory: URL
    @Argument(transform: URL.init(fileURLWithPath:)) var output: URL
    func run() throws {
        let metadata = try DyldSharedCacheIOS16SurfaceAdapter.metadata(directory: chunksDirectory)
        try metadata.write(to: output, options: .atomic)
    }
}

struct VPhoneCustomFirmwarePrepareVideoDecoderCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "prepare-video-decoder",
        abstract: "Prepare UUID-checked runtime metadata for the PV video decoder compatibility patch"
    )
    @Argument(transform: URL.init(fileURLWithPath:)) var chunksDirectory: URL
    @Argument(transform: URL.init(fileURLWithPath:)) var output: URL
    func run() throws {
        let metadata = try DyldSharedCacheVideoDecodeMetadata.metadata(directory: chunksDirectory)
        try metadata.write(to: output, options: .atomic)
    }
}

struct VPhoneCustomFirmwarePatchIOS16MachPortsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-ios16-mach-ports",
        abstract: "Adapt iOS 16's early registered-port lookup to the cloudOS 26.1 protocol"
    )
    @Argument(transform: URL.init(fileURLWithPath:)) var chunksDirectory: URL
    @Flag(name: .customLong("dry-run")) var dryRun = false
    @OptionGroup var undo: DyldSharedCacheUndoOptions
    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        try DyldSharedCacheMachPortsPatcher.apply(
            directory: chunksDirectory, dryRun: dryRun, captureUndo: undo.captures,
            onUndo: { captured.merge($0) }, log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout
        )
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-dsc-maxslide

struct VPhoneCustomFirmwarePatchDyldSharedCacheMaxSlideCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-dsc-maxslide",
        abstract: "Zero dyld_cache_header.maxSlide when the cache would overflow the kernel's shared region",
        discussion: """
        The vphone600 26.x kernel reserves a fixed 6 GiB shared region and
        charges it the cache's mapped span plus the header's maxSlide. iOS 27's
        userland cache (~5.95 GiB) plus 512 MiB of slide does not fit, so
        `_shared_region_map_and_slide` returns ENOMEM, dyld cannot map libSystem
        and launchd — pid 1 — takes the kernel down with it. Zeroing maxSlide
        lets the cache map at slide 0, which fits.

        Self-gating on the cache's real span, so a 26.x or 18.x base that fits
        with full slide is left alone and a cache already at maxSlide 0 is left
        alone either way. Both are reported and exit 0.

        --force zeroes maxSlide even when the cache fits. It is for running this
        verb by hand; `cfw install` never passes it.

        Page 0's slot is re-attested after the write, and on any run over a
        header already at maxSlide 0. The kernel does not check that page, but
        Xcode's dsc_extractor does: with a stale slot it extracts no symbols
        from the cache, and LLDB reads every system library from the guest.
        """,
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Flag(name: .customLong("dry-run"), help: "Decide and report, and write nothing")
    var dryRun = false

    @Flag(name: .customLong("force"), help: "Zero maxSlide even when the cache already fits")
    var force = false

    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        let result = try DyldSharedCacheMaxSlidePatcher.patch(
            chunksDirectory: chunksDirectory,
            dryRun: dryRun,
            force: force,
            captureUndo: undo.captures,
            onUndo: { captured.merge($0) },
        )
        VPhoneCustomFirmwareDyldSharedCacheVerbs.report(result.guestOutcome)
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-lsd-embedded-reg

struct VPhoneCustomFirmwarePatchLSDEmbeddedRegCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-lsd-embedded-reg",
        abstract: "Open lsd's embedded-registration path so CFW app installs can register",
        discussion: """
        On iOS 27, `-[_LSDModifyClient
        clientIsEntitledForEmbeddedRegistrationOperations]` demands three
        privileged entitlements from its XPC peer, which nothing we install has,
        and uicache's own registration call is a stub. That leaves an app
        installed and unregistered — no icon, no launch. NOPing the gate makes
        the method fall through to success, which is what unblocks
        vphoned/TrollStore/uicache installs.

        One instruction, found by the method's control-flow shape rather than by
        offset, and the page is re-attested afterwards.

        A userland that never asks for the entitlement does not need this, which
        is reported and exits 0. One that asks for it without the method, or
        without the shape, is an error — a LaunchServices rewrite has to stop the
        install rather than be guessed at, because the silent alternative boots a
        guest in which no app can register.
        """,
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Flag(name: .customLong("dry-run"), help: "Report the gate and write nothing")
    var dryRun = false

    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        let result = try DyldSharedCacheLSDEmbeddedRegPatcher.patch(
            chunksDirectory: chunksDirectory,
            dryRun: dryRun,
            captureUndo: undo.captures,
            onUndo: { captured.merge($0) },
            log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
        )
        VPhoneCustomFirmwareDyldSharedCacheVerbs.report(result.guestOutcome)
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-mis-trust-auth

struct VPhoneCustomFirmwarePatchMISTrustAuthCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-mis-trust-auth",
        abstract: "Accept a provisioning profile that wants online authorization",
        discussion: """
        A guest restored by this project is hacktivated, so it holds no
        activation record and `online-auth-agent` can never obtain the device
        identity an authorization request is signed with. `libmis`'s
        `checkTrustAndAuthorization` therefore returns 0xE8008026 — "missing
        trust and/or authorization" — and the profile stays in the
        "Profile Needs Network Validation" state for good. In practice that is
        what stops an app signed with a free personal-team Apple Development
        certificate from launching, and what makes Settings' "Verify App" fail.

        The function is short-circuited to return success. Two instructions,
        written after the prologue's `pacibsp` so the PAC pair stays balanced.
        The function is static and carries no symbol, so it is found by the log
        string that names it and confirmed by the failure code its prologue
        seeds; the page is re-attested afterwards.

        A cache without libmis is reported and exits 0, and a cache already
        carrying the patched shape is a no-op. A libmis without the string, or
        with the string but not the prologue, is an error — MIS has been
        rewritten, and guessing at it would be worse than stopping.
        """,
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Flag(name: .customLong("dry-run"), help: "Report the site and write nothing")
    var dryRun = false

    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        let result = try DyldSharedCacheMISTrustAuthPatcher.patch(
            chunksDirectory: chunksDirectory,
            dryRun: dryRun,
            captureUndo: undo.captures,
            onUndo: { captured.merge($0) },
            log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
        )
        VPhoneCustomFirmwareDyldSharedCacheVerbs.report(result.guestOutcome)
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-xpc-lwcr

struct VPhoneCustomFirmwarePatchXPCLWCRCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-xpc-lwcr",
        abstract: "Stop libxpc's Lightweight Code Requirement self-check from brk-aborting",
        discussion: """
        Under our code-signing environment, iOS 27's LWCR matcher hands
        `_xpc_token_satisfies_lwcr` the contradictory pair (matched = 0,
        error_code = MATCH). The consistency assertion takes that as
        memory corruption and traps, which crash-loops every daemon that pins an
        entitlement peer-requirement on its peer — intelligencetasksd,
        searchpartyd, transparencyd, bluetoothd and the rest.

        Three words: `matched` is derived from `error_code` instead of being
        cross-checked against it, and the abort is dropped. The pages are
        re-attested.

        A libxpc without this assertion does not need the patch, which is
        reported and exits 0, and a cache already carrying the patched shape is a
        no-op. A libxpc that asserts it but has neither shape is an error.
        """,
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Flag(name: .customLong("dry-run"), help: "Report the three sites and write nothing")
    var dryRun = false

    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        let result = try DyldSharedCacheXPCLWCRPatcher.apply(
            directory: chunksDirectory,
            dryRun: dryRun,
            captureUndo: undo.captures,
            onUndo: { captured.merge($0) },
            log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
        )
        VPhoneCustomFirmwareDyldSharedCacheVerbs.report(result.guestOutcome)
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-lockdown-mode

struct VPhoneCustomFirmwarePatchLockdownModeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-lockdown-mode",
        abstract: "Stop os_lockdown_mode_enabled() aborting when the Lockdown Mode sysctl is missing",
        discussion: """
        iOS 27's libSystem treats a failed read of
        `security.mac.lockdown_mode_state_public` as unrecoverable and aborts.
        The vphone600 26.x kernel does not implement that MAC sysctl, launchd is
        the first caller, and pid 1 aborting is a kernel panic before the guest
        ever reaches a login screen.

        NOPing the error branch lets the query fall through with 0 — Lockdown
        Mode off, which is the truth here — and boot continues. The page is
        re-attested.

        A userland that never reads the sysctl does not need this, which is
        reported and exits 0, and a cache already patched is a no-op. One that
        reads it from code this patch does not know is an error.
        """,
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Flag(name: .customLong("dry-run"), help: "Report the gate and write nothing")
    var dryRun = false

    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        let result = try DyldSharedCacheLockdownModePatcher.patch(
            chunksDirectory: chunksDirectory,
            dryRun: dryRun,
            captureUndo: undo.captures,
            onUndo: { captured.merge($0) },
            log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
        )
        VPhoneCustomFirmwareDyldSharedCacheVerbs.report(result.guestOutcome)
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - patch-camera-dsc

struct VPhoneCustomFirmwarePatchCameraDyldSharedCacheCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-camera-dsc",
        abstract: "Stub the AVFoundation init-time validation that crashes Camera.app on a VM",
        discussion: """
        The host-side virtual camera synthesises a single `vphone-cam`
        AVCaptureDevice through cameracaptured's device-list, discovery-session
        and serializer paths. AVFoundation's init-time validation does not
        survive a device assembled that way, so Camera.app dies on launch. This
        short-circuits the entry points that do that validation to a constant
        return, which is what makes the app launch-survivable.

        <dsc_header> is the unsuffixed `dyld_shared_cache_arm64e` file — the one
        whose local-symbol table resolves the entry points, not a subcache.

        --force accepts an entry point whose prologue is neither the expected
        authenticated B-key stack form nor the replacement already in place,
        which is otherwise refused rather than overwritten blind. Both legacy
        `pacibsp` and the X1 PC-bound form are expected. Modified pages are
        re-attested; an already-patched cache is a no-op.
        """,
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Argument(
        help: "The dyld_shared_cache_arm64e file symbols resolve against (not a chunk)",
        transform: URL.init(fileURLWithPath:),
    )
    var dscHeader: URL

    @Flag(name: .customLong("dry-run"), help: "Report every site and write nothing")
    var dryRun = false

    @Flag(name: .customLong("force"), help: "Patch an entry point whose prologue is not the expected one")
    var force = false

    @OptionGroup var undo: DyldSharedCacheUndoOptions

    func run() throws {
        var captured = DyldSharedCacheUndoLog()
        try DyldSharedCacheCameraPatcher.applyAll(
            chunksDirectory: chunksDirectory,
            symbolCacheURL: dscHeader,
            dryRun: dryRun,
            force: force,
            captureUndo: undo.captures,
            onUndo: { captured.merge($0) },
            log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
        )
        try undo.persist(captured, dryRun: dryRun)
    }
}

// MARK: - dsc-revert

/// Put the pristine bytes back for cache patches a VM has turned off.
///
/// The inverse of the `--undo-log` the patch verbs write. Given the undo log
/// and the identifiers no longer selected, it restores each recorded run and
/// re-attests the pages they land in — which reproduces the original slot
/// hashes exactly when the page is now pristine and the correct ones when
/// another still-enabled patch shares the page. The log is rewritten without
/// the reverted identifiers, so a cache patch cannot be reverted twice and a
/// re-enable records its originals afresh.
///
/// `cfw install` and `cfw update-environment` invoke this; it is not a verb a
/// researcher reaches for by hand. A patch named here with no records in the
/// log is a cache patch that wrote nothing (an idempotent no-op), and reverting
/// it is correctly nothing.
struct VPhoneCustomFirmwareDyldSharedCacheRevertCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-dsc-revert",
        abstract: "Restore pristine bytes for dyld-shared-cache patches that are now off",
        shouldDisplay: false,
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Option(name: .customLong("undo-log"), help: "The undo log the patch verbs wrote")
    var undoLog: String

    @Option(name: .customLong("patch"), help: "A patch identifier to revert (repeatable)")
    var patches: [String] = []

    @Flag(name: .customLong("dry-run"), help: "Report what would be reverted and write nothing")
    var dryRun = false

    func run() throws {
        let url = URL(fileURLWithPath: undoLog)
        guard let stored = try DyldSharedCacheUndoLog.load(log: url) else {
            print("  [=] no dyld undo log at \(undoLog); nothing to revert")
            return
        }
        let wanted = Set(patches)
        guard !wanted.intersection(stored.patchIDs).isEmpty else {
            print("  [=] dyld undo log has no records for the patches to revert; nothing to do")
            return
        }
        // Normalize before restoring any patch. Reverting a separate patch
        // also removes the record that identifies its false X1 entries.
        let log = try stored.convertingRunsToWords(
            of: DyldSharedCacheArm64eX1BootstrapPatcher.wordUndoPatchIDs,
            in: chunksDirectory,
        ) ?? stored
        let present = wanted.intersection(log.patchIDs)
        guard !present.isEmpty else {
            print("  [=] dyld undo log has no records for the patches to revert; nothing to do")
            return
        }
        if dryRun {
            for record in log.records(forPatchIDs: present) {
                print("  [.] dry-run: would restore \(record.original.count) byte(s) at 0x"
                    + String(record.vma, radix: 16, uppercase: true) + " (\(record.patchID))")
            }
            for patchID in present.sorted() {
                if let words = log.words[patchID], !words.isEmpty {
                    print("  [.] dry-run: would restore \(words.count) instruction(s) (\(patchID))")
                }
            }
            return
        }
        let spans = try log.restore(
            patchIDs: present,
            in: chunksDirectory,
            log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
        )
        if !spans.isEmpty {
            let chunks = try DyldSharedCacheChunkSet(directory: chunksDirectory)
            try DyldSharedCacheCodeSignature.reattest(
                in: chunks,
                modifiedSpans: spans,
                log: VPhoneCustomFirmwareDyldSharedCacheVerbs.stdout,
            )
        }
        let remaining = log.removing(patchIDs: present)
        try remaining.write(log: url)
        for path in [url.path, DyldSharedCacheUndoLog.wordsPath(forLog: undoLog)] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: path)
        }
        print("  [+] reverted \(present.count) dyld patch(es): \(present.sorted().joined(separator: ", "))")
    }
}

// MARK: - dsc-undo-words

/// Convert the X1 lowering's page runs in an undo log written by 2.15.0 or
/// earlier into words, once. Those runs are gigabytes of originals, and every cache verb
/// that records anything decodes and re-encodes the whole log; the words keep
/// only the instructions the lowering changed, in the file beside it.
/// Also repairs logs converted before ownership was checked.
/// `cfw install` and `cfw update-environment` invoke this before the cache patches.
struct VPhoneCustomFirmwareDyldSharedCacheUndoWordsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-dsc-undo-words",
        abstract: "Keep the X1 lowering's undo as words instead of page runs",
        shouldDisplay: false,
    )

    @Argument(
        help: "The guest's /System/Library/Caches/com.apple.dyld directory",
        transform: URL.init(fileURLWithPath:),
    )
    var chunksDirectory: URL

    @Option(name: .customLong("undo-log"), help: "The undo log the patch verbs wrote")
    var undoLog: String

    func run() throws {
        let url = URL(fileURLWithPath: undoLog)
        guard let log = try DyldSharedCacheUndoLog.load(log: url),
              let converted = try log.convertingRunsToWords(
                  of: DyldSharedCacheArm64eX1BootstrapPatcher.wordUndoPatchIDs,
                  in: chunksDirectory,
              )
        else { return }
        try converted.write(log: url)
        var metadata = stat()
        if lstat(url.path, &metadata) == 0 {
            let wordsPath = DyldSharedCacheUndoLog.wordsPath(forLog: undoLog)
            chmod(wordsPath, metadata.st_mode & 0o7777)
            chown(wordsPath, metadata.st_uid, metadata.st_gid)
        }
        let runs = log.records.count - converted.records.count
        let words = converted.words.values.reduce(0) { $0 + $1.count }
        if runs > 0 {
            print("  [+] dyld undo log: \(runs) X1 page run(s) kept as \(words) instruction(s)")
        } else {
            let removed = log.words.values.reduce(0) { $0 + $1.count } - words
            print("  [+] dyld undo log: removed \(removed) instruction(s) owned by other patches from the X1 undo")
        }
    }
}

// MARK: - patch-dsc-batch

/// Process-local runtime hooks used only while `patch-dsc-batch` executes
/// multiple DSC verbs inside one child `vphone-cli` process.
enum DyldSharedCacheBatchRuntime {
    final class UndoAccumulator: @unchecked Sendable {
        let undoLogPath: String
        private let lock = NSLock()
        private var loaded = false
        private var loadedWithWords = false
        private var dirty = false
        private var dirtyWords = false
        private var current: DyldSharedCacheUndoLog?

        init(undoLogPath: String) {
            self.undoLogPath = undoLogPath
        }

        func record(captured: DyldSharedCacheUndoLog, patchID: String) {
            lock.lock()
            defer { lock.unlock() }
            let withWords = captured.words.values.contains { !$0.isEmpty }
            let url = URL(fileURLWithPath: undoLogPath)
            if !loaded {
                current = withWords
                    ? (try? DyldSharedCacheUndoLog.load(log: url)) ?? nil
                    : (try? Data(contentsOf: url)).flatMap { try? DyldSharedCacheUndoLog.decode($0) }
                loaded = true
                loadedWithWords = withWords
            } else if withWords, !loadedWithWords {
                if let diskWords = (try? DyldSharedCacheUndoLog.load(log: url))?.words, !diskWords.isEmpty {
                    var upgraded = current ?? DyldSharedCacheUndoLog()
                    for (k, v) in diskWords where upgraded.words[k] == nil {
                        upgraded.words[k] = v
                    }
                    current = upgraded
                }
                loadedWithWords = true
            }
            if let merged = DyldSharedCacheUndoLog.updated(
                existing: current, captured: captured, patchID: patchID,
            ) {
                current = merged
                dirty = true
                if withWords { dirtyWords = true }
            }
        }

        func flush() throws {
            lock.lock()
            let shouldWrite = dirty
            let shouldWriteWords = dirtyWords
            let logToWrite = current
            dirty = false
            dirtyWords = false
            lock.unlock()
            guard shouldWrite, let merged = logToWrite else { return }
            let url = URL(fileURLWithPath: undoLogPath)
            let wordsPath = DyldSharedCacheUndoLog.wordsPath(forLog: undoLogPath)
            if shouldWriteWords {
                try merged.write(log: url)
            } else {
                try merged.encoded().write(to: url, options: .atomic)
            }
            let mainChunk = DyldSharedCacheChunkSet.mainCacheURL(in: url.deletingLastPathComponent())
            var metadata = stat()
            if lstat(mainChunk.path, &metadata) == 0 {
                for path in [url.path, wordsPath] where FileManager.default.fileExists(atPath: path) {
                    chmod(path, metadata.st_mode & 0o7777)
                    chown(path, metadata.st_uid, metadata.st_gid)
                }
            }
        }
    }

    private struct State: @unchecked Sendable {
        var accumulator: UndoAccumulator?
        var capturedLines: [String]?
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    static func installAccumulator(_ acc: UndoAccumulator?) {
        state.withLock { $0.accumulator = acc }
    }

    static func currentUndoAccumulator(for path: String) -> UndoAccumulator? {
        state.withLock { st in
            guard let acc = st.accumulator, acc.undoLogPath == path else { return nil }
            return acc
        }
    }

    static func beginCapture() {
        state.withLock { $0.capturedLines = [] }
    }

    static func recordOutputLine(_ line: String) {
        state.withLock { st in
            if st.capturedLines != nil {
                st.capturedLines?.append(line)
            }
        }
    }

    static func endCapture() -> String {
        let lines = state.withLock { st -> [String] in
            let collected = st.capturedLines ?? []
            st.capturedLines = nil
            return collected
        }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }
}

struct DyldSharedCacheBatchItem: Codable, Sendable {
    let id: String
    let verb: String
    let args: [String]
    let stopOnError: Bool
}

struct DyldSharedCacheBatchOutcome: Codable, Sendable {
    let id: String
    let output: String
    let error: String?
}

struct VPhoneCustomFirmwarePatchDyldSharedCacheBatchCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "patch-dsc-batch",
        abstract: "Internal batched runner for dyld shared cache patch verbs",
        shouldDisplay: false,
    )

    @Option(name: .customLong("spec"), help: "Path to JSON array of batch items")
    var specPath: String

    @Option(name: .customLong("results"), help: "Path to write JSON array of batch outcomes")
    var resultsPath: String

    @Option(name: .customLong("undo-log"), help: "Shared dyld undo log path")
    var undoLog: String

    func run() throws {
        let specData = try Data(contentsOf: URL(fileURLWithPath: specPath))
        let items = try JSONDecoder().decode([DyldSharedCacheBatchItem].self, from: specData)
        var byVerb: [String: ParsableCommand.Type] = [:]
        for commandType in VPhoneCustomFirmwareDyldSharedCacheVerbs.all {
            if commandType == VPhoneCustomFirmwarePatchDyldSharedCacheBatchCommand.self {
                continue
            }
            if let name = commandType.configuration.commandName {
                byVerb[name] = commandType
            }
        }

        let accumulator = DyldSharedCacheBatchRuntime.UndoAccumulator(undoLogPath: undoLog)
        DyldSharedCacheBatchRuntime.installAccumulator(accumulator)
        defer {
            DyldSharedCacheBatchRuntime.installAccumulator(nil)
            try? accumulator.flush()
        }

        var outcomes: [DyldSharedCacheBatchOutcome] = []
        outcomes.reserveCapacity(items.count)

        for item in items {
            var itemError: String?
            var flushFailed = false
            DyldSharedCacheBatchRuntime.beginCapture()
            autoreleasepool {
                do {
                    guard let commandType = byVerb[item.verb] else {
                        throw ValidationError("Unknown dyld shared cache verb '\(item.verb)'")
                    }
                    var command = try commandType.parse(
                        item.args + ["--undo-log", undoLog, "--undo-id", item.id],
                    )
                    try command.run()
                    do {
                        try accumulator.flush()
                    } catch {
                        flushFailed = true
                        throw error
                    }
                } catch {
                    if !flushFailed {
                        try? accumulator.flush()
                    }
                    itemError = "\(error)"
                }
            }
            let capturedOutput = DyldSharedCacheBatchRuntime.endCapture()
            outcomes.append(DyldSharedCacheBatchOutcome(
                id: item.id,
                output: capturedOutput,
                error: itemError,
            ))
            if flushFailed || (itemError != nil && item.stopOnError) {
                break
            }
        }

        let encoded = try JSONEncoder().encode(outcomes)
        try encoded.write(to: URL(fileURLWithPath: resultsPath), options: .atomic)
    }
}
