// KernelCacheMixer.swift — A vphone600-capable kernelcache from the research board's.
//
// A cloudOS without vphone600 components ships only the research board's
// kernelcache, which lacks the iPhone virtualisation kexts (paravirtual GPU,
// touch, audio, FairPlay, ...). The mix:
//
//   1. extracts the donor kernelcache, the vphone600 one of the 26.4 beta
//      cloudOS, into a KDK, naming its stripped symbols from the recipe's map
//      (cached);
//   2. extracts the base, the cloudOS's `kernelcache.release.vresearch101`, the
//      same way;
//   3. keeps the recipe's bundle list: the base without its research-board-only
//      kexts, plus the donor's virtualisation kexts;
//   4. stages the bundles as a volume and links it with the kmutil Apple's
//      build of the base used (KernelCollectionToolchain), as the user;
//   5. restores Apple's CPU subtype if the builder wrote another, branches
//      straight past the auth stubs macOS 27's builder keeps
//      (KernelCollectionStubCalls), checks every bundle was linked, and caches
//      the result.
//
// The maps are research results: BinDiff symbolication against a symbolicated
// KDK of the same family, plus verified fixes (see the README beside the
// recipes). Extraction runs natively in this process; kmutil still performs the link.
// Nothing here needs root.

import Foundation
import Img4tool
import os
import VPhoneArchiveKit
import VPhoneCoreKit
import VPhonePatchKit

public final class KernelCacheMixer {
    let recipes: KernelCacheRecipes
    let cacheDirectory: URL
    let verbose: Bool

    /// kmutil records the absolute path of every codeless kext, so the length of
    /// the volume's path decides where `__PRELINK_INFO` ends and every page after
    /// it. The link gives it the length of the build root Apple linked the base
    /// with, read from the base itself: the output then depends on nothing about
    /// this Mac, and the base rebuilt from its own extraction is Apple's
    /// kernelcache byte for byte, apart from the CPU subtype.
    static func buildRootLength(of payload: Data) throws -> Int {
        let key = Data("<key>_CodelessKextBundlePath</key>".utf8)
        guard let keyRange = payload.range(of: key),
              let open = payload.range(of: Data("<string>".utf8), in: keyRange.upperBound ..< payload.endIndex),
              let extensions = payload.range(of: Data("/System/Library/Extensions/".utf8), in: open.upperBound ..< min(open.upperBound + 2048, payload.endIndex))
        else {
            throw PatcherError.invalidFormat("the base kernelcache records no codeless kext path to take its build root from")
        }
        return extensions.lowerBound - open.upperBound
    }

    /// The base's file name in every cloudOS restore tree.
    static let baseFileName = "kernelcache.release.vresearch101"

    /// Bump when the steps change, so cached mixes are rebuilt.
    /// 7: linked by the base's own kmutil release, not this Mac's.
    static let revision = 7

    public init(
        recipes: KernelCacheRecipes,
        cacheDirectory: URL = VPhoneResources.userDataRoot().appending(path: "kernelcache"),
        verbose: Bool = true,
    ) {
        self.recipes = recipes
        self.cacheDirectory = cacheDirectory
        self.verbose = verbose
    }

    // MARK: - Identification

    /// A research board kernelcache to rebuild, and the guest it boots.
    public struct Input {
        /// The kernelcache as shipped (IM4P or decompressed).
        public let kernelcache: Data
        /// `VPhoneGuestDevice.Family` raw value of the guest.
        public let guest: String
        /// The VM's restore tree, or its folder in `FirmwareOriginals`: where a
        /// donor the guest's IPSW ships is read from.
        public let restoreTree: URL

        public init(kernelcache: Data, guest: String, restoreTree: URL) {
            self.kernelcache = kernelcache
            self.guest = guest
            self.restoreTree = restoreTree
        }
    }

    public func base(for input: Input) throws -> KernelCacheBase {
        if let base = try recipes.base(forKernelcache: input.kernelcache, guest: input.guest) {
            return base
        }
        let supported = (try? recipes.bases().map { ($0.guest.map { "\($0) " } ?? "iOS ") + $0.id }.joined(separator: ", ")) ?? "none"
        throw PatcherError.invalidFormat(
            "this cloudOS has no vphone600 components, and no kernelcache recipe covers its research board kernelcache "
                + "(SHA-256 \(KernelCacheRecipes.sha256(input.kernelcache))) for this \(input.guest) guest "
                + "to rebuild with the virtualisation kexts; recipes exist for \(supported)",
        )
    }

    /// The recipe for the research board kernelcache `restoreDir` restores
    /// with. `fw prepare` asks, so a cloudOS no recipe covers is refused before
    /// anything is patched.
    public static func recipe(forRestoreTree restoreDir: URL) throws -> KernelCacheBase {
        try KernelCacheMixer(recipes: .locate(), verbose: false).base(for: input(forRestoreTree: restoreDir))
    }

    /// Throws what `mix` would for `restoreDir`, without building anything.
    /// `vm create` asks as soon as `fw prepare` finds the recipe, not at
    /// `fw patch` after the restores. Under sudo the mix is built first, as
    /// the invoking user (`fw kernelcache --kernelcache`), as Launchpad does.
    public static func checkMixable(restoreTree restoreDir: URL, extraKexts: [URL] = []) throws {
        let input = try Self.input(forRestoreTree: restoreDir)
        let mixer = try KernelCacheMixer(recipes: .locate(), verbose: false)
        let state = try mixer.state(for: input, extraKexts: extraKexts)
        guard state != .mixed else { return }
        guard geteuid() != 0 else {
            let path = try FirmwarePipeline.manifestComponentPath("RestoreKernelCache", in: restoreDir)
            try mixer.mixAsInvokingUser(input, kernelcache: restoreDir.appending(path: path), extraKexts: extraKexts)
            return
        }
        _ = try mixer.toolchainSource(for: input)
    }

    /// The same for `injectKexts` and the vphone600 kernelcache of `restoreDir`.
    public static func checkInjectable(restoreTree restoreDir: URL, extraKexts: [URL]) throws {
        let kernelcache = try restoreDir.appending(path: FirmwarePipeline.manifestComponentPath("KernelCache", in: restoreDir))
        let shipped = try Data(contentsOf: kernelcache, options: .mappedIfSafe)
        let mixer = try KernelCacheMixer(recipes: .locate(), verbose: false)
        let injection = try mixer.injection(into: shipped, extraKexts: extraKexts)
        guard try mixer.cached(injection) == nil else { return }
        guard geteuid() != 0 else {
            try mixer.injectKextsAsInvokingUser(kernelcache: kernelcache, extraKexts: extraKexts)
            return
        }
        try injection.checkToolchain()
    }

    /// Runs this vphone-cli as the sudo user to mix `kernelcache`, the file
    /// `input` was read from, into that user's cache; root never runs the
    /// user's toolchain.
    func mixAsInvokingUser(_ input: Input, kernelcache: URL, extraKexts: [URL] = []) throws {
        guard let user = VPhoneInvokingUser.current else {
            throw PatcherError.invalidFormat(Self.linkInstructions)
        }
        var arguments = ["-H", "-u", "#\(user.uid)", "--", "/usr/bin/env"]
        // sudo resets the environment; keep the override that places the cache.
        if let root = ProcessInfo.processInfo.environment["VPHONE_ROOT"], !root.isEmpty {
            arguments.append("VPHONE_ROOT=\(root)")
        }
        arguments += [VPhoneResources.runningExecutable().path, "fw", "kernelcache", "--kernelcache", kernelcache.path, "--guest", input.guest]
        if !extraKexts.isEmpty {
            arguments.append("--krw")
        }
        print("[*] Building the kernelcache mix as uid \(user.uid)")
        fflush(stdout)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        try Self.runPassingOnStops(process)
        guard process.terminationStatus == 0 else {
            throw PatcherError.invalidFormat("building the kernelcache mix as uid \(user.uid) failed with exit code \(process.terminationStatus)")
        }
        guard try state(for: input, extraKexts: extraKexts) == .mixed else {
            throw PatcherError.invalidFormat("the kernelcache mix built as uid \(user.uid) is not in \(cacheDirectory.path)")
        }
    }

    /// Runs this vphone-cli as the sudo user to inject libvmapplekrw into a native
    /// `vphone600` kernelcache, then reads the cached result.
    func injectKextsAsInvokingUser(kernelcache: URL, extraKexts: [URL]) throws {
        guard let user = VPhoneInvokingUser.current else {
            throw PatcherError.invalidFormat(Self.linkInstructions)
        }
        var arguments = ["-H", "-u", "#\(user.uid)", "--", "/usr/bin/env"]
        if let root = ProcessInfo.processInfo.environment["VPHONE_ROOT"], !root.isEmpty {
            arguments.append("VPHONE_ROOT=\(root)")
        }
        arguments += [VPhoneResources.runningExecutable().path, "fw", "kernelcache", "--kernelcache", kernelcache.path, "--krw"]
        print("[*] Linking the native kernelcache with libvmapplekrw as uid \(user.uid)")
        fflush(stdout)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        try Self.runPassingOnStops(process)
        guard process.terminationStatus == 0 else {
            throw PatcherError.invalidFormat("linking the native kernelcache with libvmapplekrw as uid \(user.uid) failed with exit code \(process.terminationStatus)")
        }
    }

    /// Runs `process`, a sudo, to its end and stops it on SIGINT and SIGTERM.
    /// Foundation gives it a process group of its own, so neither Control-C nor
    /// Launchpad's Cancel, which signals only this process, would stop it.
    /// Throws ``Stopped`` when one came.
    static func runPassingOnStops(_ process: Process, started: () -> Void = {}) throws {
        try process.run()
        let child = process.processIdentifier
        let stopped = OSAllocatedUnfairLock(initialState: false)
        // After the start: the child would inherit an ignored signal.
        let sources = [SIGINT, SIGTERM].map { number in
            let previous = signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler {
                stopped.withLock { $0 = true }
                // Always SIGTERM: without a terminal, as under Launchpad's
                // helper, sudo passes a SIGINT on only with an si_code of
                // SI_USER, which macOS does not set for kill(2).
                kill(child, SIGTERM)
            }
            source.resume()
            return (number, previous, source)
        }
        defer {
            for (number, previous, source) in sources {
                source.cancel()
                signal(number, previous)
            }
        }
        started()
        process.waitUntilExit()
        if stopped.withLock({ $0 }) {
            throw Stopped()
        }
    }

    /// Building the mix was stopped from outside.
    public struct Stopped: Error, CustomStringConvertible {
        public let description = "Stopped while building the kernelcache mix."
    }

    /// Where the kmutil that links `input` comes from; throws when none does.
    func toolchainSource(for input: Input) throws -> KernelCollectionToolchain.Source {
        let base = try base(for: input)
        let version = try KernelCollectionToolchain.builderVersion(of: Self.payload(of: input.kernelcache))
        return try KernelCollectionToolchain.check(version: version, base: base)
    }

    static func input(forRestoreTree restoreDir: URL) throws -> Input {
        let path = try FirmwarePipeline.manifestComponentPath("RestoreKernelCache", in: restoreDir)
        let data = try Data(contentsOf: restoreDir.appending(path: path), options: .mappedIfSafe)
        return Input(kernelcache: data, guest: FirmwarePipeline.guestFamily(restoreDir: restoreDir), restoreTree: restoreDir)
    }

    // MARK: - Mix

    /// What becomes of a research board kernelcache in the cache.
    public enum State: Equatable, Sendable {
        /// Linked: `fw patch` takes it from the cache.
        case mixed
        /// Extracted and staged, not linked yet.
        case staged
        /// Neither yet.
        case missing
    }

    /// Resolve the bundled `libvmapplekrw.kext` directory.
    public static func resolveVMAppleKRWKext() throws -> URL {
        let url = VPhoneResources.resolve().vmAppleKRWKext
        guard FileManager.default.fileExists(atPath: url.appending(path: "Contents/Info.plist").path)
            || FileManager.default.fileExists(atPath: url.appending(path: "Info.plist").path)
        else {
            throw PatcherError.fileNotFound(
                "libvmapplekrw.kext (\(url.path)); rebuild VPhone.bundle with libvmapplekrw staged under Contents/Resources/libvmapplekrw",
            )
        }
        return url
    }

    struct ParsedExtraKext: Equatable {
        let url: URL
        let bundleIdentifier: String
        let infoPlistSHA256: String
        let executableURL: URL?
        let executableSHA256: String
    }

    static func parseExtraKexts(_ urls: [URL]) throws -> [ParsedExtraKext] {
        let fm = FileManager.default
        return try urls.map { url in
            let contentsInfo = url.appending(path: "Contents/Info.plist")
            let flatInfo = url.appending(path: "Info.plist")
            let infoURL: URL
            let executableDir: URL
            if fm.fileExists(atPath: contentsInfo.path) {
                infoURL = contentsInfo
                executableDir = url.appending(path: "Contents/MacOS")
            } else if fm.fileExists(atPath: flatInfo.path) {
                infoURL = flatInfo
                executableDir = url
            } else {
                throw PatcherError.fileNotFound("Info.plist inside extra kext \(url.path)")
            }
            let infoData = try Data(contentsOf: infoURL)
            guard let plist = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any],
                  let identifier = plist["CFBundleIdentifier"] as? String, !identifier.isEmpty
            else {
                throw PatcherError.invalidFormat("extra kext \(url.path) has no CFBundleIdentifier in Info.plist")
            }
            let execURL: URL?
            let execSHA: String
            if let executableName = plist["CFBundleExecutable"] as? String, !executableName.isEmpty {
                let executableURL = executableDir.appending(path: executableName)
                guard fm.fileExists(atPath: executableURL.path) else {
                    throw PatcherError.fileNotFound("executable \(executableName) inside extra kext \(url.path)")
                }
                execURL = executableURL
                execSHA = KernelCacheRecipes.sha256(try Data(contentsOf: executableURL))
            } else {
                execURL = nil
                execSHA = "codeless"
            }
            return ParsedExtraKext(
                url: url,
                bundleIdentifier: identifier,
                infoPlistSHA256: KernelCacheRecipes.sha256(infoData),
                executableURL: execURL,
                executableSHA256: execSHA,
            )
        }
    }

    static func mergedIdentifiers(_ base: [String], extraKexts: [ParsedExtraKext]) -> [String] {
        var result = base
        var seen = Set(base)
        for extra in extraKexts where seen.insert(extra.bundleIdentifier).inserted {
            result.append(extra.bundleIdentifier)
        }
        return result
    }

    static func stageExtraKexts(_ extraKexts: [ParsedExtraKext], into volume: URL) throws {
        guard !extraKexts.isEmpty else { return }
        let fm = FileManager.default
        let extensions = volume.appending(path: "System/Library/Extensions")
        try fm.createDirectory(at: extensions, withIntermediateDirectories: true)
        for extra in extraKexts {
            let destination = extensions.appending(path: extra.url.lastPathComponent)
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.copyItem(at: extra.url, to: destination)
        }
    }

    public func state(for input: Input, extraKexts: [URL] = []) throws -> State {
        let parsedExtras = try Self.parseExtraKexts(extraKexts)
        let (base, paths) = try locations(for: input, extraKexts: parsedExtras)
        if try cachedMix(of: input, base: base, extraKexts: parsedExtras, at: paths.mixed) != nil {
            return .mixed
        }
        return Self.isStaged(paths.staged) ? .staged : .missing
    }

    /// The mixed kernelcache (an IMG4 `krnl` container) for a research board
    /// one: from the cache, or staged and linked as the invoking user. Root
    /// only reads a mix from the cache: it never runs the user's toolchain.
    public func mix(_ input: Input, extraKexts: [URL] = []) throws -> Data {
        let parsedExtras = try Self.parseExtraKexts(extraKexts)
        let (base, paths) = try locations(for: input, extraKexts: parsedExtras)
        let extraSuffix = parsedExtras.isEmpty ? "" : ", extra \(parsedExtras.map(\.bundleIdentifier).joined(separator: ", "))"
        log("  [kc] base \(base.id) (\(base.productVersion)), donors \(base.donors.joined(separator: ", "))\(extraSuffix)")
        if let data = try cachedMix(of: input, base: base, extraKexts: parsedExtras, at: paths.mixed) {
            log("  [kc] using the cached mix \(paths.mixed.path)")
            return data
        }
        if FileManager.default.fileExists(atPath: paths.mixed.path) {
            log("  [kc] \(paths.mixed.path) is not a mix of this kernelcache; building it again")
        }
        guard geteuid() != 0 else {
            throw PatcherError.invalidFormat(Self.linkInstructions)
        }
        if !Self.isStaged(paths.staged) {
            try stage(input, extraKexts: extraKexts)
        }
        return try link(input, extraKexts: extraKexts)
    }

    /// The mix of an input kept in `FirmwareOriginals`
    /// (`FirmwarePipeline.keptResearchBoardKernelcache`), for a VM without a
    /// restore tree. Root has the invoking user build one the cache lacks.
    public func mixKept(_ input: Input, extraKexts: [URL] = []) throws -> Data {
        if geteuid() == 0, try state(for: input, extraKexts: extraKexts) != .mixed {
            try mixAsInvokingUser(input, kernelcache: input.restoreTree.appending(path: Self.baseFileName), extraKexts: extraKexts)
        }
        return try mix(input, extraKexts: extraKexts)
    }

    /// Inject `extraKexts` into a native `vphone600` kernelcache (where
    /// `researchBoardStandsIn` is false): matches the shipped kernelcache against
    /// the recipes of `KernelCacheRecipes.injectableKernels` by SHA-256, extracts its KDK natively with its
    /// symbol map, stages every kext from its `__PRELINK_INFO` plus `extraKexts`, links
    /// via the matching `KernelCollectionToolchain`, runs `finalize` (including
    /// `VMAppleKRWAnchorStamper`), and caches under `mix/vphone600-krw/<key>.im4p`.
    public func injectKexts(into shipped: Data, extraKexts: [URL]) throws -> Data {
        guard !extraKexts.isEmpty else { return shipped }
        let injection = try injection(into: shipped, extraKexts: extraKexts)
        let (recipe, payload, parsedExtras) = (injection.recipe, injection.payload, injection.extraKexts)
        let (allIdentifiers, mixedURL, stagedURL) = (injection.identifiers, injection.mixed, injection.staged)

        log("  [kc] native \(recipe.id), extra \(parsedExtras.map(\.bundleIdentifier).joined(separator: ", "))")
        if let data = try cached(injection) {
            log("  [kc] using the cached native kernelcache \(mixedURL.path)")
            return data
        }
        guard geteuid() != 0 else {
            throw PatcherError.invalidFormat(Self.linkInstructions)
        }
        try injection.checkToolchain()
        let (version, expectedLayout) = (injection.builderVersion, injection.layout)

        let fm = FileManager.default
        if !Self.isStaged(stagedURL) {
            try? fm.removeItem(at: stagedURL)
            let work = stagedURL.appending(path: "work")
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            log("  [kc] staging native \(recipe.id) in \(stagedURL.path)")

            try Self.check(payload, recipe.kernel.decompressedSHA256, "decompressed \(recipe.kernel.file)")
            let decompressed = work.appending(path: "\(recipe.kernel.file).decompressed")
            try payload.write(to: decompressed)
            log("  [kc] extracting the native kernelcache with its symbol map")
            let nativeKDK = try extract(
                kernelcache: decompressed, symbols: recipe.symbolsURL, kdk: recipe.kernel.kdk,
                into: work.appending(path: "native"), extraKexts: parsedExtras,
            )

            let volume = stagedURL.appending(path: "volume")
            try KernelCacheKDK.makeVolume(kdk: nativeKDK, identifiers: injection.ownIdentifiers, output: volume)
            try Self.stageExtraKexts(parsedExtras, into: volume)
            try fm.removeItem(at: work)
            try Data(KDKExtraction.revision.utf8).write(to: stagedURL.appending(path: "extractor.version"))
            try Data().write(to: stagedURL.appending(path: Self.stagedMarker))
            log("  [kc] staged \(allIdentifiers.count) kexts (\(parsedExtras.count) injected)")
        }

        let toolchain = try KernelCollectionToolchain.prepare(
            version: version, expectedLayout: expectedLayout, id: recipe.id,
            cache: cacheDirectory.appending(path: "kmutil"), log: log,
        )
        log("  [kc] linking with kmutil \(version) of macOS \(toolchain.manifest.macOS) (\(toolchain.manifest.build))")
        let work = stagedURL.appending(path: "link")
        try? fm.removeItem(at: work)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let kmutilLog = work.appending(path: "kmutil.log")
        defer {
            if let text = try? Data(contentsOf: kmutilLog) {
                try? storeMix(text, at: mixedURL.deletingPathExtension().appendingPathExtension("kmutil.log"))
            }
        }
        var output = try KernelCollectionBuilder.link(
            staged: stagedURL.appending(path: "volume"), kdk: recipe.kernel.kdk, identifiers: allIdentifiers,
            pathLength: Self.buildRootLength(of: payload), toolchain: toolchain, log: kmutilLog,
        )
        output = try finalize(output, original: payload, identifiers: allIdentifiers, work: work)
        try storeMix(output, at: mixedURL)
        log("  [kc] native kernelcache with injected kexts: \(output.count) bytes, cached at \(mixedURL.path)")
        return output
    }

    /// Inject `extraKexts` into a native `vphone600` kernelcache kept on disk.
    /// Under root, delegates the link to the invoking user when not yet cached.
    public func injectKextsKept(into shipped: Data, kernelcache: URL, extraKexts: [URL]) throws -> Data {
        guard !extraKexts.isEmpty else { return shipped }
        if geteuid() == 0, try !hasInjected(extraKexts, into: shipped) {
            try injectKextsAsInvokingUser(kernelcache: kernelcache, extraKexts: extraKexts)
        }
        return try injectKexts(into: shipped, extraKexts: extraKexts)
    }

    /// Whether `injectKexts` takes its result from the cache.
    public func hasInjected(_ extraKexts: [URL], into shipped: Data) throws -> Bool {
        try cached(injection(into: shipped, extraKexts: extraKexts)) != nil
    }

    /// A native kernelcache and the kexts to link into it.
    private struct Injection {
        let shipped: Data
        let payload: Data
        let recipe: KernelCacheDonor
        /// The kexts it ships with, and those with the extra ones.
        let ownIdentifiers: [String]
        let identifiers: [String]
        let extraKexts: [ParsedExtraKext]
        let builderVersion: String
        let layout: KernelCacheBase.BuilderLayout
        let mixed: URL
        let staged: URL

        func checkToolchain() throws {
            _ = try KernelCollectionToolchain.check(version: builderVersion, expectedLayout: layout, id: recipe.id)
        }
    }

    private func injection(into shipped: Data, extraKexts: [URL]) throws -> Injection {
        let parsedExtras = try Self.parseExtraKexts(extraKexts)
        let payload = try Self.payload(of: shipped)
        guard let recipe = try recipes.nativeKernel(forKernelcache: shipped, decompressed: payload) else {
            let supported = (try? recipes.injectableKernels().map(\.id).joined(separator: ", ")) ?? "none"
            throw PatcherError.invalidFormat(
                "no native kernelcache recipe matches SHA-256 \(KernelCacheRecipes.sha256(shipped)) "
                    + "(decompressed \(KernelCacheRecipes.sha256(payload))) for extra kext injection; "
                    + "recipes exist for \(supported)",
            )
        }
        let ownIdentifiers = try Self.prelinkKextIdentifiers(of: payload)
        let key = try nativeInjectCacheKey(recipe: recipe, extraKexts: parsedExtras)
        return try Injection(
            shipped: shipped,
            payload: payload,
            recipe: recipe,
            ownIdentifiers: ownIdentifiers,
            identifiers: Self.mergedIdentifiers(ownIdentifiers, extraKexts: parsedExtras),
            extraKexts: parsedExtras,
            builderVersion: KernelCollectionToolchain.builderVersion(of: payload),
            layout: Self.inferredLayout(of: payload, recipe: recipe),
            mixed: cacheDirectory.appending(path: "mix/vphone600-krw/\(key).im4p"),
            staged: cacheDirectory.appending(path: "staged/vphone600-krw/\(key)"),
        )
    }

    private func cached(_ injection: Injection) throws -> Data? {
        guard let data = try cachedMix(at: injection.mixed), !data.isEmpty,
              (try? Self.isMix(data, of: injection.shipped, kexts: injection.identifiers)) == true
        else { return nil }
        return data
    }

    /// All kext bundle identifiers listed in the kernel collection's `__PRELINK_INFO`,
    /// excluding `com.apple.kernel` itself.
    static func prelinkKextIdentifiers(of payload: Data) throws -> [String] {
        let collection = try KDKKernelCollection(payload)
        let infos = try collection.prelinkInfo()
        var identifiers: [String] = []
        var seen: Set<String> = [KDKKernelCollection.kernelIdentifier]
        for info in infos {
            guard let id = info["CFBundleIdentifier"] as? String, !id.isEmpty,
                  seen.insert(id).inserted
            else { continue }
            identifiers.append(id)
        }
        guard !identifiers.isEmpty else {
            throw PatcherError.invalidFormat("the native kernelcache __PRELINK_INFO lists no kext identifiers")
        }
        return identifiers
    }

    /// Infer whether a kernel collection was linked `kernel-first` or `kernel-last`
    /// from the relative placement of `com.apple.kernel`'s `__TEXT_EXEC` and the
    /// kexts' `__TEXT_EXEC` sections, falling back to the KDK release version.
    static func inferredLayout(of payload: Data, recipe: KernelCacheDonor) throws -> KernelCacheBase.BuilderLayout {
        let collection = try KDKKernelCollection(payload)
        let kernelImage = try collection.image(KDKKernelCollection.kernelIdentifier)
        if let kernelExec = kernelImage.segments.first(where: { $0.name == "__TEXT_EXEC" })?.address {
            var kextExecAddresses: [UInt64] = []
            for entry in collection.entries where entry.identifier != KDKKernelCollection.kernelIdentifier {
                if let image = try? collection.image(entry.identifier),
                   let seg = image.segments.first(where: { $0.name == "__TEXT_EXEC" && $0.memorySize > 0 })
                {
                    kextExecAddresses.append(seg.address)
                    break
                }
            }
            if let kextExec = kextExecAddresses.first {
                return kernelExec > kextExec ? .kernelLast : .kernelFirst
            }
        }
        let versionPart = recipe.kernel.kdk.dropFirst(4).split(separator: "_").first.map(String.init) ?? ""
        return KernelCollectionBuilder.layout(forMacOS: versionPart)
    }

    func nativeInjectCacheKey(recipe: KernelCacheDonor, extraKexts: [ParsedExtraKext]) throws -> String {
        var material = Data("native|\(Self.identity(recipe.kernel))|".utf8)
        if let symbols = recipe.symbolsURL {
            material += try Data(contentsOf: symbols)
        }
        material += Data("\(Self.revision)|\(KDKExtraction.revision)".utf8)
        material += Data("|vtables:\(KDKBaseVTableSymbols.revision)".utf8)
        for extra in extraKexts.sorted(by: { $0.bundleIdentifier < $1.bundleIdentifier }) {
            material += Data("|extra:\(extra.bundleIdentifier):\(extra.infoPlistSHA256):\(extra.executableSHA256)".utf8)
        }
        return String(KernelCacheRecipes.sha256(material).prefix(16))
    }

    /// The donors only the guest's own IPSW ships.
    func guestDonors(for input: Input) throws -> [KernelCacheDonor] {
        try base(for: input).donors.map { try recipes.donor(id: $0) }.filter { $0.cloudOSSource == nil }
    }

    /// The file of a guest donor that neither the cache nor `input.restoreTree`
    /// has, so that `input` cannot be mixed. Nil when nothing is missing.
    public func missingGuestDonor(for input: Input) throws -> String? {
        guard try state(for: input) == .missing else { return nil }
        return try guestDonors(for: input).first {
            try cachedDonorKDK($0) == nil
                && !FileManager.default.fileExists(atPath: input.restoreTree.appending(path: $0.kernel.file).path)
        }?.kernel.file
    }

    /// Extracts both kernelcaches and stages the volume kmutil links, as the
    /// invoking user, entirely in process. Does nothing when the mix
    /// or its volume is already in the cache.
    public func stage(_ input: Input, extraKexts: [URL] = []) throws {
        guard try state(for: input, extraKexts: extraKexts) == .missing else { return }
        let parsedExtras = try Self.parseExtraKexts(extraKexts)
        let (base, paths) = try locations(for: input, extraKexts: parsedExtras)
        guard geteuid() != 0 else {
            throw PatcherError.invalidFormat(Self.linkInstructions)
        }
        // Refuse a base no kmutil links before anything is extracted.
        _ = try toolchainSource(for: input)
        let donors = try base.donors.map { try recipes.donor(id: $0) }

        let fm = FileManager.default
        try? fm.removeItem(at: paths.staged)
        let work = paths.staged.appending(path: "work")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        log("  [kc] staging in \(paths.staged.path)")

        let donorKDKs = try donors.map {
            try donorKDK(
                $0,
                restoreTree: input.restoreTree,
                extraKexts: parsedExtras,
                workDirectory: parsedExtras.isEmpty ? nil : work,
            )
        }
        let payload = try Self.payload(of: input.kernelcache)
        try Self.check(payload, base.kernel.decompressedSHA256, "decompressed \(base.kernel.file)")
        let decompressed = work.appending(path: "\(base.kernel.file).decompressed")
        try payload.write(to: decompressed)
        log("  [kc] extracting the base kernelcache with its symbol map")
        let baseKDK = try extract(
            kernelcache: decompressed, symbols: base.symbolsURL, kdk: base.kernel.kdk,
            into: work.appending(path: "base"), extraKexts: parsedExtras,
        )

        let identifiers = try base.kextIdentifiers()
        let mixKDK = work.appending(path: "mix/\(base.kernel.kdk)")
        let sources = base.kextSources.map { source in
            base.donors.firstIndex(of: source).map { donorKDKs[$0] } ?? baseKDK
        }
        let pinned = try base.pinnedSources()
        let (removed, added) = try KernelCacheKDK.mix(
            base: baseKDK, sources: sources, wanted: identifiers, output: mixKDK, pinned: pinned,
        )
        let addedText = zip(donors, donorKDKs).map { "\(added[$1]?.count ?? 0) from \($0.id)" }.joined(separator: ", ")
        log("  [kc] mix: \(identifiers.count) kexts, \(removed.count) research board kexts removed, \(addedText)")
        let volume = paths.staged.appending(path: "volume")
        try KernelCacheKDK.makeVolume(kdk: mixKDK, identifiers: identifiers, output: volume)
        try Self.stageExtraKexts(parsedExtras, into: volume)
        try fm.removeItem(at: work)
        try Data(KDKExtraction.revision.utf8).write(to: paths.staged.appending(path: "extractor.version"))
        try Data().write(to: paths.staged.appending(path: Self.stagedMarker))
        log("  [kc] staged")
    }

    /// Links a staged volume with the kmutil the base names, as the user,
    /// and caches the result.
    @discardableResult
    public func link(_ input: Input, extraKexts: [URL] = []) throws -> Data {
        let parsedExtras = try Self.parseExtraKexts(extraKexts)
        let (base, paths) = try locations(for: input, extraKexts: parsedExtras)
        if let data = try cachedMix(of: input, base: base, extraKexts: parsedExtras, at: paths.mixed) {
            return data
        }
        guard geteuid() != 0 else {
            throw PatcherError.invalidFormat(Self.linkInstructions)
        }
        guard Self.isStaged(paths.staged) else {
            throw PatcherError.fileNotFound("the staged \(base.id) kernelcache volume in \(paths.staged.path); run `vphone-cli fw kernelcache` first")
        }
        let payload = try Self.payload(of: input.kernelcache)
        let version = try KernelCollectionToolchain.builderVersion(of: payload)
        let toolchain = try KernelCollectionToolchain.prepare(
            version: version, base: base, cache: cacheDirectory.appending(path: "kmutil"), log: log,
        )
        log("  [kc] linking with kmutil \(version) of macOS \(toolchain.manifest.macOS) (\(toolchain.manifest.build))")
        let identifiers = Self.mergedIdentifiers(try base.kextIdentifiers(), extraKexts: parsedExtras)
        let work = paths.staged.appending(path: "link")
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let kmutilLog = work.appending(path: "kmutil.log")
        // Beside the mix, whether the link worked or not: kmutil leaves out a
        // kext it does not accept without failing.
        defer {
            if let text = try? Data(contentsOf: kmutilLog) {
                try? storeMix(text, at: paths.mixed.deletingPathExtension().appendingPathExtension("kmutil.log"))
            }
        }
        var output = try KernelCollectionBuilder.link(
            staged: paths.staged.appending(path: "volume"), kdk: base.kernel.kdk, identifiers: identifiers,
            pathLength: Self.buildRootLength(of: payload), toolchain: toolchain, log: kmutilLog,
        )
        output = try finalize(output, original: payload, identifiers: identifiers, work: work)
        try storeMix(output, at: paths.mixed)
        log("  [kc] mixed kernelcache: \(output.count) bytes, cached at \(paths.mixed.path)")
        return output
    }

    // MARK: - Cache

    /// The cached mix of `input`. Its name says what it should be, not what it
    /// is: a file that is something else reads as none, and is built again.
    func cachedMix(of input: Input, base: KernelCacheBase, extraKexts: [ParsedExtraKext] = [], at url: URL) throws -> Data? {
        let identifiers = Self.mergedIdentifiers(try base.kextIdentifiers(), extraKexts: extraKexts)
        guard let data = try cachedMix(at: url), !data.isEmpty,
              (try? Self.isMix(data, of: input.kernelcache, kexts: identifiers)) == true
        else { return nil }
        return data
    }

    /// Whether `data` is `kernelcache`'s own kernel, by its LC_UUID, linked
    /// with all of `kexts`, codeless ones included. No recipe's list contains
    /// another's for the same kernel, so this tells their mixes apart too.
    static func isMix(_ data: Data, of kernelcache: Data, kexts: [String]) throws -> Bool {
        let mix = try KDKKernelCollection(payload(of: data))
        let shipped = try KDKKernelCollection(payload(of: kernelcache))
        guard let kernel = try mix.kernelUUID(), try kernel == shipped.kernelUUID(),
              let info = mix.segments.first(where: { $0.name == "__PRELINK_INFO" }),
              let offset = Int(exactly: info.fileOffset), let size = Int(exactly: info.fileSize)
        else { return false }
        let names = try Data(mix.bytes.bytes(offset, size))
        return kexts.allSatisfy { names.range(of: Data(">\($0)<".utf8)) != nil }
    }

    /// A privileged patch run must not follow a cache link to another host
    /// file. Keep the descriptor alive through the read, including a rename.
    func cachedMix(at url: URL) throws -> Data? {
        do {
            let root = try VPhoneConfinedDirectory.pin(absolutePath: cacheDirectory.path)
            guard url.path.hasPrefix(cacheDirectory.path + "/") else {
                throw PatcherError.invalidFormat("The kernelcache input is outside its cache directory.")
            }
            let relative = String(url.path.dropFirst(cacheDirectory.path.count + 1))
            let file = try root.openRegularFile(relative, requireSingleLink: true)
            let uid = VPhoneInvokingUser.current?.uid ?? getuid()
            guard file.owner == 0 || file.owner == uid else {
                throw PatcherError.invalidFormat("The cached kernelcache belongs to another user.")
            }
            return try withExtendedLifetime(file) {
                try FileHandle(fileDescriptor: file.descriptor, closeOnDealloc: false).readToEnd()
            }
        } catch VPhoneConfinedDirectoryError.missing {
            return nil
        }
    }

    static let stagedMarker = ".staged"

    static func isStaged(_ directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appending(path: stagedMarker).path)
    }

    /// The recipe and where its mix and staged volume are kept.
    func locations(for input: Input, extraKexts: [ParsedExtraKext] = []) throws -> (base: KernelCacheBase, paths: (mixed: URL, staged: URL)) {
        let base = try base(for: input)
        let key = try cacheKey(base: base, donors: base.donors.map { try recipes.donor(id: $0) }, extraKexts: extraKexts)
        return (base, (
            cacheDirectory.appending(path: "mix/\(base.id)/\(key).im4p"),
            cacheDirectory.appending(path: "staged/\(base.id)/\(key)"),
        ))
    }

    /// Writes the mix into the invoking user's cache without following a link:
    /// root writes there.
    func storeMix(_ data: Data, at url: URL) throws {
        let user = VPhoneInvokingUser.current
        let cache = cacheDirectory.path
        // A privileged linker only consumes an existing user stage. Do not
        // create or revisit a path through its user-writable ancestors as root.
        if geteuid() != 0 {
            try FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true)
        }
        let root = try VPhoneConfinedDirectory.pin(absolutePath: cache)
        guard url.path.hasPrefix(cache + "/") else {
            throw PatcherError.invalidFormat("The kernelcache output is outside its cache directory.")
        }
        let relative = String(url.path.dropFirst(cache.count + 1))
        let (directory, leaf) = try root.parent(of: relative, create: true)
        try directory.writeFile(leaf, contents: data, mode: 0o644, owner: user.map { ($0.uid, $0.gid) })
        // Under sudo, so the user's later runs can store here too.
        if geteuid() == 0 {
            var current = root
            try current.setPermissions(mode: 0o777, owner: user.map { ($0.uid, $0.gid) })
            for name in relative.split(separator: "/").dropLast() {
                current = try current.directory(String(name))
                try current.setPermissions(mode: 0o777, owner: user.map { ($0.uid, $0.gid) })
            }
        }
    }

    public static let linkInstructions = "the kernelcache mix is not built yet, and root does not build it. Build it as your user with `vphone-cli fw kernelcache <vm>`, then run this again."

    // MARK: - Steps

    /// Puts back Apple's CPU subtype (the 26.x builder writes 0xc0000002 where
    /// some kernelcaches have 0x2) and checks every requested bundle was linked.
    func finalize(_ im4pData: Data, original: Data, identifiers: [String], work: URL) throws -> Data {
        guard let im4p = try? IM4P(im4pData) else {
            throw PatcherError.invalidFormat("kmutil's output is not an IM4P container")
        }
        var payload = try im4p.payload()
        guard payload.count > 12, original.count > 12, payload.prefix(4) == original.prefix(4) else {
            throw PatcherError.invalidFormat("kmutil's output is not a Mach-O kernel collection")
        }
        let missing = identifiers.filter { payload.range(of: Data(">\($0)<".utf8)) == nil }
        guard missing.isEmpty else {
            throw PatcherError.invalidFormat("kexts missing from the linked kernelcache: \(missing.joined(separator: ", "))")
        }
        var changed = false
        let start = payload.startIndex
        let subtype = payload[start + 8 ..< start + 12]
        let wanted = original[original.startIndex + 8 ..< original.startIndex + 12]
        if subtype != wanted {
            log("  [kc] restoring CPU subtype \(Data(wanted).hex) (the builder wrote \(Data(subtype).hex))")
            payload.replaceSubrange(start + 8 ..< start + 12, with: wanted)
            changed = true
        }
        let stubs = try KernelCollectionStubCalls.directCalls(in: payload)
        if stubs.branches > 0 {
            log("  [kc] the builder kept \(stubs.stubs) auth stubs; \(stubs.branches) calls now branch to their targets directly")
            payload = stubs.payload
            changed = true
        }
        if identifiers.contains(VMAppleKRWAnchorStamper.bundleIdentifier) {
            let stamped = try VMAppleKRWAnchorStamper.stamp(in: payload)
            log(
                "  [kc] stamped libvmapplekrw anchor at 0x\(String(stamped.fileOffset, radix: 16)) "
                    + "(self=0x\(String(stamped.anchor.unslidSelfVA, radix: 16)), "
                    + "kernel=0x\(String(stamped.anchor.unslidKernelBase, radix: 16)), "
                    + "kc=0x\(String(stamped.anchor.unslidKCBase, radix: 16)))",
            )
            payload = stamped.payload
            changed = true
        }
        guard changed else { return im4pData }
        let url = work.appending(path: "finalized.im4p")
        try IM4PHandler.save(patchedData: payload, originalIM4P: im4p, to: url)
        return try Data(contentsOf: url)
    }

    /// Extract natively. A kernelcache whose kexts carry no DTPlatformBuild
    /// gives KDK_<version>_.kdk; the recipe supplies the build.
    /// When `extraKexts` is non-empty, resolves any missing KPI C++ base-class
    /// virtual method symbols from `com.apple.kernel`'s vtables before exporting.
    func extract(
        kernelcache: URL,
        symbols: URL?,
        kdk: String,
        into directory: URL,
        extraKexts: [ParsedExtraKext] = [],
    ) throws -> URL {
        let fm = FileManager.default
        try? fm.removeItem(at: directory)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var messages: [String] = []
        defer { try? messages.joined(separator: "\n").write(to: directory.appending(path: "extract.log"), atomically: true, encoding: .utf8) }
        var known: [UInt64: [String]] = [:]
        if let symbols {
            let json = directory.appending(path: "symbols.json")
            try VPhoneArchiveWriter.decompress(symbols, to: json)
            known = try KDKLinkSymbols.loadKnown(Data(contentsOf: json))
            try fm.removeItem(at: json)
        }
        let payloadData = try Data(contentsOf: kernelcache, options: .mappedIfSafe)
        if !extraKexts.isEmpty {
            let extraMachOs = try extraKexts.compactMap { extra -> Data? in
                guard let url = extra.executableURL else { return nil }
                return try Data(contentsOf: url)
            }
            if !extraMachOs.isEmpty {
                let collection = try KDKKernelCollection(payloadData)
                let augmented = try KDKBaseVTableSymbols.augmentKnown(
                    known,
                    in: collection,
                    extraKextMachOs: extraMachOs,
                )
                known = augmented.known
                if !augmented.added.isEmpty {
                    log("  [kc] resolved or corrected \(augmented.added.count) base-class vtable symbol(s) for extra kexts")
                    messages.append("Resolved or corrected \(augmented.added.count) base-class vtable symbols: \(augmented.added.map(\.name).joined(separator: ", "))")
                }
            }
        }
        do {
            _ = try KDKExtraction.extract(payloadData, to: directory, known: known) {
                messages.append($0)
            }
        } catch {
            messages.append("ERROR: \(error)")
            throw error
        }

        let produced = try fm.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("KDK_") && $0.hasSuffix(".kdk") }
        guard produced.count == 1, let name = produced.first else {
            throw PatcherError.fileNotFound("the native KDK extraction wrote into \(directory.path) (found \(produced))")
        }
        var url = directory.appending(path: name)
        if name != kdk {
            let parts = kdk.dropFirst(4).dropLast(4).split(separator: "_", omittingEmptySubsequences: false)
            guard parts.count == 2, name == "KDK_\(parts[0])_.kdk" else {
                throw PatcherError.invalidFormat("extracted \(name), the recipe expects \(kdk)")
            }
            let systemVersion = url.appending(path: "System/Library/CoreServices/SystemVersion.plist")
            var plist = try KernelCacheKDK.plist(at: systemVersion)
            plist["ProductBuildVersion"] = String(parts[1])
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: systemVersion)
            let renamed = directory.appending(path: kdk)
            try fm.moveItem(at: url, to: renamed)
            url = renamed
        }
        return url
    }

    private func donorDirectory(_ donor: KernelCacheDonor) -> URL {
        cacheDirectory.appending(path: "donors/\(donor.id)")
    }

    private func donorMarker(_ donor: KernelCacheDonor) -> URL {
        donorDirectory(donor).appending(path: "extract/.complete")
    }

    private func donorKey(_ donor: KernelCacheDonor) throws -> String {
        var material = Data(Self.identity(donor.kernel).utf8)
        if let symbols = donor.symbolsURL {
            material += try Data(contentsOf: symbols)
        }
        material += Data(KDKExtraction.revision.utf8)
        return KernelCacheRecipes.sha256(material)
    }

    /// The donor's KDK an earlier mix left in the cache.
    func cachedDonorKDK(_ donor: KernelCacheDonor) throws -> URL? {
        let kdk = donorDirectory(donor).appending(path: "extract/\(donor.kernel.kdk)")
        guard try (try? String(contentsOf: donorMarker(donor), encoding: .utf8)) == donorKey(donor),
              FileManager.default.fileExists(atPath: kdk.path)
        else { return nil }
        return kdk
    }

    /// The donor's KDK, extracted once into `donors/<id>`.
    /// When `extraKexts` is non-empty, extracts into `workDirectory` with the
    /// same `KDKBaseVTableSymbols` corrections that `baseKDK` applies, so donor
    /// kexts and the base kernel agree on every moved virtual-method symbol name
    /// without altering the default `donors/<id>/extract` cache.
    func donorKDK(
        _ donor: KernelCacheDonor,
        restoreTree: URL,
        extraKexts: [ParsedExtraKext] = [],
        workDirectory: URL? = nil,
    ) throws -> URL {
        if extraKexts.isEmpty, let kdk = try cachedDonorKDK(donor) {
            log("  [kc] using the cached donor KDK \(kdk.path)")
            return kdk
        }
        let fm = FileManager.default
        let directory = donorDirectory(donor)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let payload = try Self.payload(of: donorKernelcache(donor, in: directory, restoreTree: restoreTree))
        try Self.check(payload, donor.kernel.decompressedSHA256, "decompressed donor \(donor.kernel.file)")
        let extractTarget: URL
        let decompressed: URL
        if let workDirectory {
            extractTarget = workDirectory.appending(path: "donor-\(donor.id)")
            decompressed = workDirectory.appending(path: "donor-\(donor.id).decompressed")
        } else {
            extractTarget = directory.appending(path: "extract")
            decompressed = directory.appending(path: "\(donor.kernel.file).decompressed")
        }
        try payload.write(to: decompressed)
        defer { try? fm.removeItem(at: decompressed) }
        log("  [kc] extracting the donor kernelcache \(donor.id)")
        let extracted = try extract(
            kernelcache: decompressed, symbols: donor.symbolsURL, kdk: donor.kernel.kdk,
            into: extractTarget, extraKexts: extraKexts,
        )
        if extraKexts.isEmpty {
            try donorKey(donor).write(to: donorMarker(donor), atomically: true, encoding: .utf8)
        }
        return extracted
    }

    /// The donor kernelcache: from the guest's restore tree for one its IPSW
    /// ships, else kept in `directory` once read from its cloudOS IPSW, of
    /// which only that one entry is downloaded.
    func donorKernelcache(_ donor: KernelCacheDonor, in directory: URL, restoreTree: URL) throws -> Data {
        guard let cloudOSSource = donor.cloudOSSource else {
            let data = try Data(contentsOf: restoreTree.appending(path: donor.kernel.file), options: .mappedIfSafe)
            guard donor.kernel.matches(sha: KernelCacheRecipes.sha256(data)) else {
                throw PatcherError.invalidFormat("the guest's \(donor.kernel.file) does not match the \(donor.id) recipe")
            }
            return data
        }
        let local = directory.appending(path: donor.kernel.file)
        if let data = try? Data(contentsOf: local), donor.kernel.matches(sha: KernelCacheRecipes.sha256(data)) {
            return data
        }
        guard let source = URL(string: cloudOSSource) else {
            throw PatcherError.invalidFormat("the \(donor.id) recipe has no valid cloudOS URL")
        }
        log("  [kc] reading \(donor.kernel.file) from \(source.absoluteString)")
        let file = donor.kernel.file
        let data = try vphoneRunBlocking {
            let zip = try await VPhoneRemoteZip.open(source)
            return try await zip.read(zip.entry(endingWith: file))
        }
        guard donor.kernel.matches(sha: KernelCacheRecipes.sha256(data)) else {
            throw PatcherError.invalidFormat("the downloaded \(file) does not match the \(donor.id) recipe")
        }
        try data.write(to: local)
        return data
    }

    // MARK: - Helpers

    /// What decides the output: the kernelcaches, maps and bundle list, the
    /// layout, native extractor revision and this file's steps. When `extraKexts`
    /// is empty, the hash material is byte-identical to a standard mix.
    func cacheKey(base: KernelCacheBase, donors: [KernelCacheDonor], extraKexts: [ParsedExtraKext] = []) throws -> String {
        var material = Data("\(Self.identity(base.kernel))|".utf8)
        for donor in donors {
            material += Data("\(Self.identity(donor.kernel))|".utf8)
        }
        for url in [base.symbolsURL, base.kextsURL] + donors.compactMap(\.symbolsURL) {
            material += try Data(contentsOf: url)
        }
        material += Data("\(Self.revision)|\(base.builderLayout.rawValue)|\(KDKExtraction.revision)".utf8)
        // A recipe with its own source order is keyed on it too.
        if base.sources != nil {
            material += Data("|\(base.kextSources.joined(separator: ","))".utf8)
        }
        if let overrides = base.kextOverrides {
            material += Data("|\(overrides.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ","))".utf8)
        }
        if !extraKexts.isEmpty {
            material += Data("|vtables:\(KDKBaseVTableSymbols.revision)".utf8)
            for extra in extraKexts.sorted(by: { $0.bundleIdentifier < $1.bundleIdentifier }) {
                material += Data("|extra:\(extra.bundleIdentifier):\(extra.infoPlistSHA256):\(extra.executableSHA256)".utf8)
            }
        }
        return String(KernelCacheRecipes.sha256(material).prefix(16))
    }

    static func identity(_ kernel: KernelCacheFile) -> String {
        "\(kernel.file)|\(kernel.sha256)|\(kernel.decompressedSHA256)|\(kernel.kdk)"
    }

    static func check(_ data: Data, _ sha: String, _ what: String) throws {
        let actual = KernelCacheRecipes.sha256(data)
        guard actual == sha else {
            throw PatcherError.invalidFormat("\(what): SHA-256 \(actual), the recipe expects \(sha)")
        }
    }

    static func payload(of data: Data) throws -> Data {
        if let im4p = try? IM4P(data) {
            return try im4p.payload()
        }
        return data
    }

    /// Runs a tool with its output in `log`, which a failure quotes the end of.
    static func run(_ executable: String, _ arguments: [String], environment: [String: String] = [:], log: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: log.path) {
            fm.createFile(atPath: log.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        try handle.seekToEnd()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        process.standardOutput = handle
        process.standardError = handle
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            let tail = text.split(separator: "\n", omittingEmptySubsequences: false).suffix(25).joined(separator: "\n")
            throw PatcherError.invalidFormat("\((executable as NSString).lastPathComponent) failed with exit code \(process.terminationStatus) (log: \(log.path)):\n\(tail)")
        }
    }

    func log(_ message: String) {
        if verbose {
            print(message)
        }
    }
}
