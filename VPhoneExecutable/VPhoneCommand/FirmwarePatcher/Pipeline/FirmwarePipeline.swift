// FirmwarePipeline.swift — Orchestrates full boot-chain firmware patching.
//
// Historical note: this file replaces the old Python firmware patcher implementation.
//
// Pipeline order: AVPBooter → iBSS → iBEC → LLB → TXM → Kernel → DeviceTree
//
// Internal variant selection:
//   .regular — base patchers only
//   .dev     — TXMDevPatcher instead of TXMPatcher
//   .jb      — TXMDevPatcher + IBootCustomFirmwarePatcher (iBSS) + KernelCustomFirmwarePatcher
//              + former EXP kernel and DeviceTree patches. The case keeps its old
//              spelling because its raw value is recorded in every VM's RestoreInfo.
//   .exp     — historical internal variant, currently equivalent to CFW for
//              the boot-chain patcher catalogue. Only CFW is public.
//
// The component catalogue lives in FirmwarePipelineComponents.swift and the
// Restore-directory/firmware-file lookup in FirmwarePipelineDiscovery.swift.

import Darwin
import Foundation
import VPhoneCoreKit
import VPhonePatchKit

/// Orchestrates firmware patching for all boot-chain components.
///
/// The pipeline discovers firmware files inside the VM directory (mirroring
/// `find_restore_dir` + `find_file` in the Python source), loads each file,
/// delegates to the appropriate ``Patcher``, and writes the patched data back.
///
/// The default loader mirrors the Python flow: it loads IM4P containers when
/// present, patches the extracted payload, and re-packages them on save.
public final class FirmwarePipeline {
    // MARK: - Variant

    public enum Variant: String, Sendable {
        case regular
        case dev
        case jb
        case exp
    }

    // MARK: - Firmware Loader (pluggable IM4P support)

    /// Abstraction over IM4P vs raw firmware loading.
    ///
    /// Provide a conforming type to override the default IM4P/raw handling.
    public protocol FirmwareLoader: Sendable {
        /// Load firmware from `url`, returning the mutable payload data.
        func load(from url: URL) throws -> Data
        /// Save patched `data` back to `url`, repackaging as needed.
        func save(_ data: Data, to url: URL) throws
    }

    /// Default loader: transparently handles IM4P containers and raw payloads.
    public struct ContainerFirmwareLoader: FirmwareLoader, Sendable {
        public init() {}
        public func load(from url: URL) throws -> Data {
            try IM4PHandler.load(contentsOf: url).payload
        }

        public func save(_ data: Data, to url: URL) throws {
            let original = try IM4PHandler.load(contentsOf: url).im4p
            try IM4PHandler.save(patchedData: data, originalIM4P: original, to: url)
        }
    }

    // MARK: - Component Descriptor

    /// Describes a single firmware component in the pipeline.
    struct ComponentDescriptor {
        let name: String
        /// If true, search paths are relative to the Restore directory.
        /// If false, relative to the VM directory root.
        let inRestoreDir: Bool
        /// Glob patterns used to locate the file (tried in order).
        let searchPatterns: [String]
        /// Factories that create patchers to run in sequence for the loaded data.
        ///
        /// Throwing, because a loaded `.vphonepatchset` builds its patcher here: a
        /// set that declares a patch for this component but builds no patcher for
        /// it has to say so rather than leave the component untouched.
        let patcherFactories: [(Data, Bool) throws -> any Patcher]

        /// Whether the pipeline keeps this component's untouched bytes aside and
        /// re-patches those on every run — see FirmwarePipelineOriginals.swift.
        ///
        /// False for the two restore image components, and only for them. `Filesystem`
        /// and `Manifest` both name `BuildManifest.plist`, but neither is a patcher
        /// over that one file: `CryptexFilesystemPatcher` rewrites cryptex images
        /// across the restore tree, and `ManifestHashPatcher` rewrites hashes to
        /// match files other steps produced. Putting the manifest back on its own
        /// would describe a tree that no longer exists, so they keep the old
        /// in-place behaviour and opt out here.
        var restorable: Bool = true

        /// A container standing in for the shipped file, and the records of the
        /// swap: the patchers run over its payload and are saved into it. The
        /// research board's kernelcache is replaced by its mix this way
        /// (KernelCacheMixer), whose container carries kmutil's layout
        /// properties rather than the shipped kernel's.
        var replacement: (() throws -> (container: Data, records: [PatchRecord]))? = nil

        /// Optional ordering group for components that share mutable state (for
        /// example `RestoreRamDisk` and `RestoreTrustCache`). Components with
        /// the same non-nil group run sequentially in pipeline order inside one
        /// worker while independent groups execute concurrently.
        var serialGroup: String? = nil

        /// The same descriptor with more patchers appended after the existing ones.
        func appending(_ factories: [(Data, Bool) throws -> any Patcher]) -> ComponentDescriptor {
            guard !factories.isEmpty else { return self }
            return ComponentDescriptor(
                name: name,
                inRestoreDir: inRestoreDir,
                searchPatterns: searchPatterns,
                patcherFactories: patcherFactories + factories,
                restorable: restorable,
                replacement: replacement,
                serialGroup: serialGroup,
            )
        }
    }

    // MARK: - Properties

    let vmDirectory: URL
    let variant: Variant
    let verbose: Bool
    let noBinpack: Bool
    let loader: any FirmwareLoader

    /// The preset to resolve, or nil to apply every patch the variant's patchers
    /// find. Nil is what the tests use, and what keeps a directly built pipeline
    /// behaving as it did before presets existed.
    let preset: VPhonePatchPreset?
    /// The manifests `preset` resolves against.
    let patchSets: [VPhonePatchSetManifest]
    /// Per-VM patches to turn off on top of the preset.
    let blockedPatches: Set<String>
    /// Per-VM patches to turn on that the preset leaves off.
    let allowedPatches: Set<String>

    /// The `.vphonepatchset` bundles `resolvePlan` opened for this run. Empty for a
    /// preset that names only bundled sets, which is every shipped preset.
    let loadedPatchSets = FirmwareExternalPatchSets()

    /// The plan `patchAll()` resolved, once the OS versions were known. Nil until
    /// then, and nil for the whole run when no preset was given.
    public private(set) var resolvedPlan: VPhonePatchPlan?

    /// The iPhone base `ProductVersion` `patchAll()` read, if it found one.
    public private(set) var baseProductVersion: VPhoneVersion?

    /// The cloudOS `ProductVersion` `patchAll()` read, if it found one.
    public private(set) var cloudOSProductVersion: VPhoneVersion?

    public private(set) var notApplicablePatches: Set<String> = []

    /// Component names whose pristine IM4Ps are kept in `FirmwareOriginals`
    /// even when no patch is enabled for them, so `cfw update-preboot` and
    /// offline template upgrades can patch them later without a restore tree.
    private static let directBootPrebootComponentNames: Set<String> = [
        "kernelcache",
        "TXM",
        VPhoneFirmwareComponent.sptm.rawValue,
        "DeviceTree",
        "GuestDeviceTree",
    ]

    /// Selected patches this run missed, in the order they are declared:
    /// nothing was written for them and no patcher had a fact that says why.
    public private(set) var misses: [FirmwarePatchMiss] = []

    /// ``misses`` by identifier, for the plan and the receipt. Patching the same
    /// firmware again with the same finders does not add them.
    public var unplacedPatches: Set<String> {
        Set(misses.map(\.identifier))
    }

    /// What this run's patchers said about patches without a record.
    var outcomes = PatchOutcomes()

    /// The versions a miss names.
    public var firmwareDescription: String {
        FirmwarePatchMiss.firmware(iOS: baseProductVersion?.description, cloudOS: cloudOSProductVersion?.description)
    }

    // MARK: - Init

    public init(
        vmDirectory: URL,
        variant: Variant = .regular,
        verbose: Bool = true,
        noBinpack: Bool = false,
        preset: VPhonePatchPreset? = nil,
        patchSets: [VPhonePatchSetManifest] = FirmwarePatchSetCatalog.bundled,
        blockedPatches: Set<String> = [],
        allowedPatches: Set<String> = [],
        loader: (any FirmwareLoader)? = nil,
    ) {
        self.vmDirectory = vmDirectory
        self.variant = variant
        self.verbose = verbose
        self.noBinpack = noBinpack
        self.preset = preset
        self.patchSets = patchSets
        self.blockedPatches = blockedPatches
        self.allowedPatches = allowedPatches
        self.loader = loader ?? ContainerFirmwareLoader()
    }

    // MARK: - Pipeline Execution

    /// Run the full patching pipeline.
    ///
    /// Returns combined ``PatchRecord`` arrays from every component, in order.
    /// Throws on the first component that fails to patch, and at the end when a
    /// selected boot-essential patch was missed.
    public func patchAll() throws -> [PatchRecord] {
        resetOutcomes()
        let restoreDir = try findRestoreDirectory()

        log("[*] VM directory:      \(vmDirectory.path)")
        log("[*] Restore directory: \(restoreDir.path)")

        // Detect the iPhone base iOS version (from the pre-hybrid manifest that
        // fw_prepare preserves — the live BuildManifest.plist reads the cloudOS
        // version, not the base). iOS 18 bases need the skywalk-netagent boot-arg.
        let baseVersion = VPhoneVersion(Self.readBaseProductVersion(restoreDir))
        baseProductVersion = baseVersion
        log("[*] iPhone base iOS:   \(baseVersion?.description ?? "unknown")")

        // Frida Stalker kernel patches only apply on cloudOS 26.4+ (where the shapes
        // were validated); older kernels are left untouched. The Frida deb install is
        // separate and version-independent.
        let cloudOSVersion = VPhoneVersion(Self.readCloudOSProductVersion(restoreDir))
        cloudOSProductVersion = cloudOSVersion
        log("[*] cloudOS kernel:    \(cloudOSVersion?.description ?? "unknown")")
        if VPhoneBootROM.kind(ofMachineAt: vmDirectory) == .openAVB {
            log("[*] Boot ROM:          OpenAVB, which needs no ROM patch")
        }

        // The preset resolves here rather than in init: its version gates need the
        // two ProductVersions that were just read, and a conflict or a misnamed
        // patch must stop the run before a single byte is written.
        let plan = try resolvePlan(iOSBase: baseVersion, cloudOS: cloudOSVersion)
        // fw prepare refuses the pairing too; this catches a preset changed since.
        if let plan {
            let guest = readGuestDevice(restoreDir)
            if let refusal = FirmwareRestoreImagePatchSet.hostRefusal(plan: plan, device: guest) {
                throw PatcherError.patchVerificationFailed(refusal)
            }
            if let family = VPhoneGuestDevice.Family(rawValue: Self.guestFamily(restoreDir: restoreDir)),
               let refusal = FirmwareKernelKRWPatchSet.guestRefusal(enabled: Set(plan.enabled), family: family)
               ?? FirmwareRestoreImagePatchSet.cloudOSRefusal(
                   plan: plan, family: family, iOSBase: baseVersion, cloudOS: cloudOSVersion, device: guest,
               )
            {
                throw PatcherError.patchVerificationFailed(refusal)
            }
        }
        try resolveFirmwareApplicability(
            restoreDir: restoreDir,
            iOSBase: baseVersion,
            cloudOS: cloudOSVersion,
            plan: plan,
        )
        resolvedPlan = plan
        let gate = plan.map {
            VPhonePatchGate(
                declared: Set($0.declarations.map(\.identifier)),
                enabled: $0.enabled.subtracting(notApplicablePatches),
            )
        } ?? .unrestricted

        let components = try buildComponentList(
            restoreDir: restoreDir,
            iOSBase: baseVersion,
            plan: plan,
            gate: gate,
        )
        log("[*] Patching \(components.count) boot-chain components ...")

        let allRecords = try patchComponents(
            components, restoreDir: restoreDir, plan: plan, judging: Set(VPhoneFirmwareComponent.allCases),
        )

        log("\n\(String(repeating: "=", count: 60))")
        log("  All \(components.count) components processed successfully! (\(allRecords.count) total patches)")
        log(String(repeating: "=", count: 60))

        return allRecords
    }

    /// Whether the restore tree boots the research board's device tree, which
    /// `FirmwareManifest` takes when the cloudOS has no vphone600ap.
    public static func researchBoardStandsIn(restoreDir: URL) -> Bool {
        (try? manifestComponentPath("RestoreDeviceTree", in: restoreDir))?.contains(".vresearch101") ?? false
    }

    func resolveFirmwareApplicability(
        restoreDir: URL,
        iOSBase: VPhoneVersion?,
        cloudOS: VPhoneVersion?,
        plan: VPhonePatchPlan?,
    ) throws {
        notApplicablePatches = []
        // A native HomeView IPSW already supplied System. Keep this decision
        // in the plan for environment updates after the restore tree is gone.
        let tvOTA = FirmwareGuestSystemPatchSet.tvOTAUserland
        if plan?.isEnabled(tvOTA) == true, Self.guestFamily(restoreDir: restoreDir) == VPhoneGuestDevice.Family.homeView.rawValue {
            notApplicablePatches.insert(tvOTA)
        }
        // Nor does a native HomePod IPSW need an OTA. `fw prepare` records the
        // OTA it stages, so a payload lost after that still stops the install.
        let homePodOTA = FirmwareGuestSystemPatchSet.homePodOTAUserland
        if plan?.isEnabled(homePodOTA) == true,
           Self.guestFamily(restoreDir: restoreDir) == VPhoneGuestDevice.Family.homePod.rawValue,
           !FileManager.default.fileExists(atPath: restoreDir.appendingPathComponent(Self.otaVersionFileName).path)
        {
            notApplicablePatches.insert(homePodOTA)
            log("[=] \(homePodOTA): the IPSW supplied the HomePod's own system; no OTA was staged")
        }
        // The research board patches convert what a cloudOS without vphone600
        // components supplies; any other restore tree has nothing for them.
        if !Self.researchBoardStandsIn(restoreDir: restoreDir) {
            let researchBoard = FirmwareResearchBoardPatchSet.manifest.patches.map(\.identifier)
            notApplicablePatches.formUnion(researchBoard.filter { plan?.isEnabled($0) ?? true })
        }
        let x1KernelPatch = "kernel-boot-arm64e_x1"
        if plan?.isEnabled(x1KernelPatch) ?? false,
           !readGuestDevice(restoreDir).hasArm64eX1Userland
        {
            notApplicablePatches.insert(x1KernelPatch)
        }
        // Pre-check admission supersedes native executable-remap classification;
        // mark executable_remap not applicable so PatchPlan.plist and
        // PatchReceipt.plist do not claim a patch that TXMDevPatcher skips.
        if plan?.isEnabled(TXMDevPatcher.precheckAdmissionID) == true,
           plan?.isEnabled(TXMDevPatcher.executableRemapID) == true
        {
            notApplicablePatches.insert(TXMDevPatcher.executableRemapID)
        }
        let sealPatch = RestoreRamDiskSealPatcher.patchIdentifier
        let sealSelected = plan?.isEnabled(sealPatch)
            ?? (iOSBase?.major == 27 && cloudOS?.major == 26 && cloudOS?.minor == 4)
        guard sealSelected else { return }
        let hashType = try RestoreRamDiskSealPatcher.systemVolumeHashType(in: restoreDir)
        if hashType == RestoreRamDiskSealPatcher.sha256Type {
            notApplicablePatches.insert(sealPatch)
            log("[=] \(sealPatch): SystemVolume root hash uses SHA-256; restore tools stay pristine")
        }
    }

    /// Patch a kernelcache file in place with this VM's selection, without a
    /// restore tree. For `cfw update-kernel`: the pristine kernelcache is kept
    /// in `FirmwareOriginals`, and only the Preboot copy needs replacing, so the
    /// full restore-tree pipeline is not run — just the kernelcache component's
    /// patchers, resolved and gated exactly as `patchAll` would, over the one
    /// file. `url` is a writable copy of the pristine kernelcache (a bare IM4P);
    /// it is left patched and re-wrapped in its own container. The versions come
    /// from the plan `fw patch` recorded, since the live BuildManifest reads the
    /// cloudOS version, not the iOS base. Returns whether any patch applied.
    @discardableResult
    public func patchKernelcacheFile(at url: URL, iOSBase: VPhoneVersion?, cloudOS: VPhoneVersion?) throws -> Bool {
        resetOutcomes()
        let plan = try resolveKernelPlan(iOSBase: iOSBase, cloudOS: cloudOS)
        // The mix is the kernelcache itself, not a change in it.
        outcomes.inPlace.insert(FirmwareResearchBoardPatchSet.kernelMix)
        let gate = plan.map {
            VPhonePatchGate(
                declared: Set($0.declarations.map(\.identifier)),
                enabled: $0.enabled.subtracting(notApplicablePatches),
            )
        } ?? .unrestricted
        // restoreDir is unused when building the kernelcache component's
        // patchers (they take the gate and versions, not files), so the VM
        // directory stands in for the parameter.
        let components = try buildComponentList(restoreDir: vmDirectory, iOSBase: iOSBase, plan: plan, gate: gate)
        guard let kernel = components.first(where: { $0.name == "kernelcache" }) else {
            throw PatcherError.invalidFormat("this build has no kernelcache component to patch")
        }
        let payload = try loader.load(from: url)
        if (try? VMAppleKRWAnchorStamper.readAnchor(in: payload)) != nil {
            outcomes.inPlace.insert(FirmwareKernelKRWPatchSet.kernelKext)
        }
        guard !kernel.patcherFactories.isEmpty else {
            // The preset turns every kernel patcher off: judge any kernel-level
            // replacement patches (such as libvmapplekrw) against the bytes already in `url`.
            try judgePatches(of: [.kernelcache], records: [], plan: plan)
            return false
        }
        let (patched, records) = try patchData(
            payload,
            componentName: "kernelcache",
            patcherFactories: kernel.patcherFactories,
            expectsPatches: plan == nil,
        )
        try judgePatches(of: [.kernelcache], records: records, plan: plan)
        guard !records.isEmpty else { return false }
        try loader.save(patched, to: url)
        return true
    }

    /// The plan ``patchKernelcacheFile(at:iOSBase:cloudOS:)`` patches by, with
    /// the kernel patch this guest has no use for in ``notApplicablePatches``.
    @discardableResult
    public func resolveKernelPlan(iOSBase: VPhoneVersion?, cloudOS: VPhoneVersion?) throws -> VPhonePatchPlan? {
        baseProductVersion = iOSBase
        cloudOSProductVersion = cloudOS
        let plan = try resolvePlan(iOSBase: iOSBase, cloudOS: cloudOS)
        resolvedPlan = plan
        notApplicablePatches = []
        if plan?.isEnabled("kernel-boot-arm64e_x1") ?? false,
           !readGuestDevice(vmDirectory).hasArm64eX1Userland
        {
            notApplicablePatches.insert("kernel-boot-arm64e_x1")
        }
        return plan
    }

    /// The kernel patches live once the kernelcache patched by that plan boots,
    /// for the receipt. A patch without a use here must stay out: the plan
    /// leaves it out too, so `fw patches` would show it as pending for good.
    ///
    /// - Parameter mixed: whether the VM boots a kernelcache mix. It does so
    ///   whatever the selection says, and no other VM has that patch.
    public func liveKernelPatches(mixed: Bool) -> Set<String> {
        let live = (resolvedPlan?.enabled ?? []).subtracting(notApplicablePatches).subtracting(unplacedPatches)
        let mix: Set = [FirmwareResearchBoardPatchSet.kernelMix]
        return mixed ? live.union(mix) : live.subtracting(mix)
    }

    /// Patch one direct-boot Preboot component (`kernelcache`, `TXM`, `SPTM`,
    /// or `DeviceTree`) in place from a writable copy of its `FirmwareOriginals`
    /// IM4P without a restore tree. Used by `cfw update-preboot` and offline
    /// template upgrades so post-restore firmware updates replace only the
    /// Preboot IMG4 payload.
    @discardableResult
    public func patchPrebootComponentFile(
        _ component: VPhoneFirmwareComponent,
        at url: URL,
        boardTreeURL: URL? = nil,
        installsGuestTree: Bool = false,
        iOSBase: VPhoneVersion?,
        cloudOS: VPhoneVersion?,
    ) throws -> Bool {
        if component == .kernelcache {
            return try patchKernelcacheFile(at: url, iOSBase: iOSBase, cloudOS: cloudOS)
        }
        resetOutcomes()
        baseProductVersion = iOSBase
        cloudOSProductVersion = cloudOS
        let plan = try resolvePlan(iOSBase: iOSBase, cloudOS: cloudOS)
        resolvedPlan = plan
        notApplicablePatches = []
        if plan?.isEnabled("kernel-boot-arm64e_x1") ?? false,
           !readGuestDevice(vmDirectory).hasArm64eX1Userland
        {
            notApplicablePatches.insert("kernel-boot-arm64e_x1")
        }
        if plan?.isEnabled(TXMDevPatcher.precheckAdmissionID) == true,
           plan?.isEnabled(TXMDevPatcher.executableRemapID) == true
        {
            notApplicablePatches.insert(TXMDevPatcher.executableRemapID)
        }
        let gate = plan.map {
            VPhonePatchGate(
                declared: Set($0.declarations.map(\.identifier)),
                enabled: $0.enabled.subtracting(notApplicablePatches),
            )
        } ?? .unrestricted

        let componentName: String
        let factories: [(Data, Bool) throws -> any Patcher]
        switch component {
        case .txm:
            let components = try buildComponentList(restoreDir: vmDirectory, iOSBase: iOSBase, plan: plan, gate: gate)
            guard let match = components.first(where: { $0.name == "TXM" }) else {
                throw PatcherError.invalidFormat("this build has no TXM component to patch")
            }
            componentName = match.name
            factories = match.patcherFactories
        case .sptm:
            let components = try buildComponentList(restoreDir: vmDirectory, iOSBase: iOSBase, plan: plan, gate: gate)
            guard let match = components.first(where: { $0.name == VPhoneFirmwareComponent.sptm.rawValue }) else {
                // SPTM is only patched on cloudOS 18; on later releases the
                // pristine file is already the wanted payload.
                return false
            }
            componentName = match.name
            factories = match.patcherFactories
        case .deviceTree:
            let includeDeviceTree = plan?.includesPatchSet(FirmwareDeviceTreePatchSet.identifier) ?? true
            let guestDevice = readGuestDevice(vmDirectory)
            let dtIncludeIdentity = variant == .jb || variant == .exp
            let convertsResearchBoard = (plan?.includesPatchSet(FirmwareResearchBoardPatchSet.identifier) ?? false)
                && !notApplicablePatches.contains(FirmwareResearchBoardPatchSet.deviceTreeConversion)
            componentName = installsGuestTree ? "GuestDeviceTree" : "DeviceTree"
            if includeDeviceTree {
                let sourceTreeData: Data? = try boardTreeURL.map { try loader.load(from: $0) }
                factories = [{ data, verbose in
                    let p = DeviceTreePatcher(
                        data: data,
                        verbose: verbose,
                        includeIdentityPatches: dtIncludeIdentity,
                        device: guestDevice,
                        role: installsGuestTree ? .installed : .shared,
                        sourceTree: sourceTreeData,
                    )
                    p.gate = gate
                    p.convertsResearchBoard = convertsResearchBoard
                    return p
                }]
            } else {
                factories = []
            }
        default:
            throw PatcherError.invalidFormat("\(component.rawValue) cannot be re-patched offline from FirmwareOriginals")
        }

        guard !factories.isEmpty else {
            return false
        }
        let payload = try loader.load(from: url)
        let (patched, records) = try patchData(
            payload,
            componentName: componentName,
            patcherFactories: factories,
            expectsPatches: plan == nil,
        )
        if component == .deviceTree,
           plan?.isEnabled(FirmwareResearchBoardPatchSet.deviceTreeConversion) == true,
           !records.contains(where: { $0.patchID == FirmwareResearchBoardPatchSet.deviceTreeConversion })
        {
            notApplicablePatches.insert(FirmwareResearchBoardPatchSet.deviceTreeConversion)
        }
        try judgePatches(of: [component], records: records, plan: plan)
        guard !records.isEmpty else { return false }
        try loader.save(patched, to: url)
        return true
    }

    /// Patch every component in order, against the files under `restoreDir` and the
    /// VM directory root.
    ///
    /// Each component is patched from the bytes the firmware shipped with rather
    /// than from whatever the last run left behind, so running this twice produces
    /// the same files as running it once — see FirmwarePipelineOriginals.swift for
    /// why that is not how it used to work.
    ///
    /// Split out of ``patchAll()`` so a test can drive the loop, and with it the
    /// originals behaviour, over a component whose patcher it controls. The real
    /// boot chain needs firmware fixtures that are not in the repository.
    ///
    /// `judging` names the components whose selected patches must all have an
    /// outcome at the end; those listed in `components` by default.
    func patchComponents(
        _ components: [ComponentDescriptor],
        restoreDir: URL,
        plan: VPhonePatchPlan?,
        judging: Set<VPhoneFirmwareComponent>? = nil,
    ) throws -> [PatchRecord] {
        if loadedPatchSets.isEmpty {
            return try patchComponentsParallel(
                components,
                restoreDir: restoreDir,
                plan: plan,
                judging: judging,
                loader: loader,
            )
        }
        return try patchComponentsSerial(components, restoreDir: restoreDir, plan: plan, judging: judging)
    }

    private func patchComponentsParallel(
        _ components: [ComponentDescriptor],
        restoreDir: URL,
        plan: VPhonePatchPlan?,
        judging: Set<VPhoneFirmwareComponent>?,
        loader: any FirmwareLoader,
    ) throws -> [PatchRecord] {
        struct PreparedItem {
            let component: ComponentDescriptor
            let fileURL: URL
            let sourceURL: URL
            let stashedNow: Bool
        }
        enum StageItem {
            case parallel(PreparedItem)
            case serial(ComponentDescriptor)
        }

        var items: [StageItem] = []
        var workGroups: [[(stageIndex: Int, item: PreparedItem)]] = []
        var groupIndexByName: [String: Int] = [:]
        var newlyStashedURLs: [URL] = []
        var committedStashes = Set<URL>()
        var completedParallelLoop = false
        defer {
            if !completedParallelLoop {
                for url in newlyStashedURLs where !committedStashes.contains(url) {
                    discardStash(for: url)
                }
            }
        }

        for component in components {
            if component.restorable, !component.patcherFactories.isEmpty, component.replacement == nil {
                let baseDir = component.inRestoreDir ? restoreDir : vmDirectory
                let fileURL = try findFile(in: baseDir, patterns: component.searchPatterns, label: component.name)
                let (sourceURL, stashedNow) = try pristineInput(for: fileURL)
                if stashedNow {
                    newlyStashedURLs.append(fileURL)
                }
                let prepared = PreparedItem(
                    component: component,
                    fileURL: fileURL,
                    sourceURL: sourceURL,
                    stashedNow: stashedNow,
                )
                let work = (items.count, prepared)
                if let groupName = component.serialGroup {
                    if let existingIdx = groupIndexByName[groupName] {
                        workGroups[existingIdx].append(work)
                    } else {
                        groupIndexByName[groupName] = workGroups.count
                        workGroups.append([work])
                    }
                } else {
                    workGroups.append([work])
                }
                items.append(.parallel(prepared))
            } else {
                items.append(.serial(component))
            }
        }

        guard workGroups.count > 1 else {
            // Single or zero independent parallel work group: fall back to serial path.
            for group in workGroups {
                for (_, item) in group where item.stashedNow {
                    discardStash(for: item.fileURL)
                }
            }
            completedParallelLoop = true
            return try patchComponentsSerial(components, restoreDir: restoreDir, plan: plan, judging: judging)
        }

        struct WorkerOutcome {
            var rawCount: Int = 0
            var patchedData: Data = Data()
            var records: [PatchRecord] = []
            var outcomes = PatchOutcomes()
            var logs: [String] = []
            var error: (any Error)?
        }

        final class ResultsBox: @unchecked Sendable {
            var results: [WorkerOutcome?]
            init(count: Int) {
                results = Array(repeating: nil, count: count)
            }
        }

        let box = ResultsBox(count: items.count)
        let verbose = self.verbose
        let expectsPatches = plan == nil

        DispatchQueue.concurrentPerform(iterations: workGroups.count) { groupIdx in
            for (stageIndex, prepared) in workGroups[groupIdx] {
                var out = WorkerOutcome()
                do {
                    let rawData = try loader.load(from: prepared.sourceURL)
                    out.rawCount = rawData.count
                    let (patched, records, localOutcomes, logs) = try Self.patchDataIsolated(
                        rawData,
                        componentName: prepared.component.name,
                        patcherFactories: prepared.component.patcherFactories,
                        expectsPatches: expectsPatches,
                        verbose: verbose,
                    )
                    out.patchedData = patched
                    out.records = records
                    out.outcomes = localOutcomes
                    out.logs = logs
                } catch {
                    out.error = error
                }
                box.results[stageIndex] = out
                if out.error != nil {
                    // Stop running later dependent members of the same serialGroup.
                    break
                }
            }
        }

        var allRecords: [PatchRecord] = []
        for (stageIdx, stageItem) in items.enumerated() {
            switch stageItem {
            case let .parallel(prepared):
                let component = prepared.component
                let fileURL = prepared.fileURL
                let sourceURL = prepared.sourceURL
                let stashedNow = prepared.stashedNow
                guard let result = box.results[stageIdx] else { continue }

                log("\n\(String(repeating: "=", count: 60))")
                log("  \(component.name): \(fileURL.path)")
                log(String(repeating: "=", count: 60))
                if sourceURL != fileURL {
                    log(stashedNow
                        ? "  original: kept in \(Self.originalsDirectoryName)/"
                        : "  original: re-patching the copy in \(Self.originalsDirectoryName)/")
                }

                if let error = result.error {
                    if stashedNow {
                        discardStash(for: fileURL)
                        throw staleFirmwareError(component: component.name, underlying: error)
                    }
                    throw error
                }

                log("  format: \(result.rawCount) bytes")
                for line in result.logs { log(line) }
                outcomes.merge(result.outcomes)

                if stashedNow, result.records.isEmpty, let plan,
                   let target = Self.firmwareComponent(named: component.name),
                   !unexplained(in: [target], records: allRecords, plan: plan).isEmpty
                {
                    discardStash(for: fileURL)
                    throw staleFirmwareError(
                        component: component.name,
                        underlying: PatcherError.patchSiteNotFound("\(component.name): no patches found"),
                    )
                }

                if result.records.isEmpty {
                    if try restorePristine(to: fileURL) {
                        log("  [+] every patch is off, unpatched image restored")
                    } else {
                        log("  [=] unchanged, not rewritten")
                    }
                    committedStashes.insert(fileURL)
                } else {
                    try restorePristine(to: fileURL)
                    try loader.save(result.patchedData, to: fileURL)
                    committedStashes.insert(fileURL)
                    log("  [+] saved")
                }
                allRecords.append(contentsOf: result.records)

            case let .serial(component):
                try runSerialComponent(component, restoreDir: restoreDir, plan: plan, allRecords: &allRecords)
            }
        }
        completedParallelLoop = true

        try judgePatches(
            of: judging ?? Set(components.compactMap { Self.firmwareComponent(named: $0.name) }),
            records: allRecords,
            plan: plan,
        )
        return allRecords
    }

    private func patchComponentsSerial(
        _ components: [ComponentDescriptor],
        restoreDir: URL,
        plan: VPhonePatchPlan?,
        judging: Set<VPhoneFirmwareComponent>?,
    ) throws -> [PatchRecord] {
        var allRecords: [PatchRecord] = []

        for component in components {
            try runSerialComponent(component, restoreDir: restoreDir, plan: plan, allRecords: &allRecords)
        }

        // Only now: a board-presenting guest has two device trees, and a patch
        // may belong to either.
        try judgePatches(
            of: judging ?? Set(components.compactMap { Self.firmwareComponent(named: $0.name) }),
            records: allRecords,
            plan: plan,
        )
        return allRecords
    }

    private func runSerialComponent(
        _ component: ComponentDescriptor,
        restoreDir: URL,
        plan: VPhonePatchPlan?,
        allRecords: inout [PatchRecord],
    ) throws {
            let baseDir = component.inRestoreDir ? restoreDir : vmDirectory
            // A plan without the boot chain, kernel and TXM sets (the `minimal`
            // preset) leaves those components with no factories, and the pass
            // below puts back what an earlier preset patched: a stock boot chain
            // is what the restore image patches expect.
            let keepsOriginal = component.restorable

            guard !component.patcherFactories.isEmpty || component.replacement != nil else {
                log("  [=] \(component.name): no patches for \(variant.rawValue)")
                // The preset dropped this component's whole patch set. If an earlier
                // run patched it, the file on disk is now carrying patches nothing
                // selects any more, so it goes back to how the restore left it.
                if keepsOriginal,
                   let fileURL = try? findFile(
                       in: baseDir,
                       patterns: component.searchPatterns,
                       label: component.name,
                   )
                {
                    if try restorePristine(to: fileURL) {
                        log("  [+] \(component.name): unpatched image restored")
                    } else if Self.directBootPrebootComponentNames.contains(component.name) {
                        // Keep pristine direct-boot Preboot components even when
                        // a preset leaves their patches off, so a later offline
                        // update can turn patches on without a restore tree.
                        _ = try? pristineInput(for: fileURL)
                    }
                }
                return
            }
            let fileURL = try findFile(in: baseDir, patterns: component.searchPatterns, label: component.name)

            log("\n\(String(repeating: "=", count: 60))")
            log("  \(component.name): \(fileURL.path)")
            log(String(repeating: "=", count: 60))

            // Load — from the copy of the shipped file, not from the bytes the last
            // run wrote. The first run is the one that puts it aside.
            var sourceURL = fileURL
            var stashedNow = false
            if keepsOriginal {
                (sourceURL, stashedNow) = try pristineInput(for: fileURL)
                if sourceURL != fileURL {
                    log(stashedNow
                        ? "  original: kept in \(Self.originalsDirectoryName)/"
                        : "  original: re-patching the copy in \(Self.originalsDirectoryName)/")
                }
            }
            var rawData = try loader.load(from: sourceURL)
            // The stand-in goes where the shipped file was, so `save` below
            // repackages into its container.
            var replacementRecords: [PatchRecord]?
            if let replacement = component.replacement {
                let (container, records): (Data, [PatchRecord])
                do {
                    (container, records) = try replacement()
                } catch {
                    // Nothing is written yet. An original aside says the file is patched.
                    if stashedNow { discardStash(for: fileURL) }
                    throw error
                }
                try container.write(to: fileURL)
                rawData = try loader.load(from: fileURL)
                replacementRecords = records
                log("  replaced by the stand-in for \(records.map(\.patchID).joined(separator: ", "))")
            }
            log("  format: \(rawData.count) bytes")

            let currentData: Data
            let componentRecords: [PatchRecord]
            do {
                (currentData, componentRecords) = try patchData(
                    rawData,
                    componentName: component.name,
                    patcherFactories: component.patcherFactories,
                    expectsPatches: plan == nil,
                )
                // Not one site in a file this run took as unpatched. A stand-in
                // was never that file, and may be the only patch there is.
                if stashedNow, replacementRecords == nil, componentRecords.isEmpty, let plan,
                   let target = Self.firmwareComponent(named: component.name),
                   !unexplained(in: [target], records: allRecords, plan: plan).isEmpty
                {
                    throw PatcherError.patchSiteNotFound("\(component.name): no patches found")
                }
            } catch {
                // A copy made this run is the one thing here that was never proved
                // pristine, so it does not get to become the next run's baseline.
                guard stashedNow else { throw error }
                if replacementRecords != nil {
                    // The patchers read the stand-in, which is no original either.
                    try restorePristine(to: fileURL)
                    discardStash(for: fileURL)
                    throw error
                }
                discardStash(for: fileURL)
                throw staleFirmwareError(component: component.name, underlying: error)
            }

            if let replacementRecords {
                // Already in place; the patchers' result, if any, is saved into it.
                if !componentRecords.isEmpty {
                    try loader.save(currentData, to: fileURL)
                }
                log("  [+] saved")
                allRecords.append(contentsOf: replacementRecords)
                allRecords.append(contentsOf: componentRecords)
                return
            }

            if componentRecords.isEmpty {
                // Every patch for this component is off. Re-sealing an unmodified
                // payload would rewrite a signed image for no reason — but if an
                // earlier run did patch it, the file on disk still has to go back.
                if keepsOriginal, try restorePristine(to: fileURL) {
                    log("  [+] every patch is off, unpatched image restored")
                } else {
                    log("  [=] unchanged, not rewritten")
                }
            } else {
                // `save` repackages the container it finds at the destination, so
                // the shipped one goes back first. Otherwise the second run would
                // wrap its payload in the container the first run wrote, and two
                // runs of the same plan would not produce the same file.
                if keepsOriginal {
                    try restorePristine(to: fileURL)
                }
                try loader.save(currentData, to: fileURL)
                log("  [+] saved")
            }

            allRecords.append(contentsOf: componentRecords)
    }

    private static func patchDataIsolated(
        _ rawData: Data,
        componentName: String,
        patcherFactories: [(Data, Bool) throws -> any Patcher],
        expectsPatches: Bool,
        verbose: Bool,
    ) throws -> (Data, [PatchRecord], PatchOutcomes, [String]) {
        var currentData = rawData
        var componentRecords: [PatchRecord] = []
        var localOutcomes = PatchOutcomes()
        var logs: [String] = []

        for makePatcher in patcherFactories {
            let patcher = try makePatcher(currentData, verbose)
            let records = try patcher.findAll()
            if let reporting = patcher as? any PatchOutcomeReporting {
                localOutcomes.add(reporting)
            }

            guard !records.isEmpty else {
                guard !expectsPatches else {
                    throw PatcherError.patchSiteNotFound("\(componentName): no patches found")
                }
                logs.append("  [=] \(componentName): nothing to write")
                continue
            }

            let count = try patcher.apply()
            logs.append("  [+] \(count) \(componentName) patches applied")

            componentRecords.append(contentsOf: records)
            if let reporting = patcher as? any PatchOutcomeReporting {
                componentRecords.append(contentsOf: reporting.recordsFromApply)
                try localOutcomes.addAfterApply(reporting, records: componentRecords)
            }
            if let buffered = patcher as? any BufferedPatcher {
                currentData = buffered.patchedData
            } else {
                var data = currentData
                for record in records {
                    let range = record.fileOffset ..< record.fileOffset + record.patchedBytes.count
                    data.replaceSubrange(range, with: record.patchedBytes)
                }
                currentData = data
            }
        }

        return (currentData, componentRecords, localOutcomes, logs)
    }

    func patchData(
        _ rawData: Data,
        componentName: String,
        patcherFactories: [(Data, Bool) throws -> any Patcher],
        expectsPatches: Bool = true,
    ) throws -> (Data, [PatchRecord]) {
        var currentData = rawData
        var componentRecords: [PatchRecord] = []

        for makePatcher in patcherFactories {
            let patcher = try makePatcher(currentData, verbose)
            let records = try patcher.findAll()
            if let reporting = patcher as? any PatchOutcomeReporting {
                outcomes.add(reporting)
            }

            guard !records.isEmpty else {
                // Without a plan every patch is expected. With one,
                // `judgePatches` names each patch that should have landed.
                guard !expectsPatches else {
                    throw PatcherError.patchSiteNotFound("\(componentName): no patches found")
                }
                log("  [=] \(componentName): nothing to write")
                continue
            }

            let count = try patcher.apply()
            log("  [+] \(count) \(componentName) patches applied")

            componentRecords.append(contentsOf: records)
            if let reporting = patcher as? any PatchOutcomeReporting {
                componentRecords.append(contentsOf: reporting.recordsFromApply)
                try outcomes.addAfterApply(reporting, records: componentRecords)
            }
            currentData = extractPatchedData(from: patcher, fallback: currentData, records: records)
        }

        return (currentData, componentRecords)
    }

    // MARK: - Outcomes

    /// Forget what an earlier run of this pipeline found.
    private func resetOutcomes() {
        misses = []
        outcomes = PatchOutcomes()
    }

    /// The component a descriptor patches. The two device trees of a guest that
    /// presents its board are one component.
    static func firmwareComponent(named name: String) -> VPhoneFirmwareComponent? {
        name == "GuestDeviceTree" ? .deviceTree : VPhoneFirmwareComponent(rawValue: name)
    }

    /// The selected patches of `components` that have neither a record nor a
    /// fact that explains it.
    private func unexplained(
        in components: Set<VPhoneFirmwareComponent>,
        records: [PatchRecord],
        plan: VPhonePatchPlan,
    ) -> [VPhonePatchDeclaration] {
        selectedWithoutRecord(in: components, records: records, plan: plan)
            .filter { !outcomes.explains($0.identifier) }
    }

    private func selectedWithoutRecord(
        in components: Set<VPhoneFirmwareComponent>,
        records: [PatchRecord],
        plan: VPhonePatchPlan,
    ) -> [VPhonePatchDeclaration] {
        plan.declarations.filter { declaration in
            guard case let .firmware(component) = declaration.target, components.contains(component) else { return false }
            return plan.isEnabled(declaration.identifier)
                && !notApplicablePatches.contains(declaration.identifier)
                && !records.contains { declaration.covers(recordIdentifier: $0.patchID) }
        }
    }

    /// Settle every selected patch of `components`: applied, in place, not
    /// needed, or missed. Names each miss even in a quiet run, and throws when
    /// the guest cannot boot without one of them.
    ///
    /// `kernel-boot-shared_region_size` is not looked for on a cloudOS 27 kernel,
    /// which has the wider region itself. It still counts as placed there: by its
    /// name in the receipt `cfw install` knows that the kernel maps a cache over
    /// 6 GiB, and so do 3.3.0 to 3.3.2.
    func judgePatches(
        of components: Set<VPhoneFirmwareComponent>,
        records: [PatchRecord],
        plan: VPhonePatchPlan?,
    ) throws {
        guard let plan else { return }
        var untried: [String] = []
        for declaration in selectedWithoutRecord(in: components, records: records, plan: plan) {
            let identifier = declaration.identifier
            if outcomes.inPlace.contains(identifier) {
                log("  [=] \(identifier): already in place")
            } else if let fact = outcomes.notNeeded[identifier] {
                log("  [=] \(identifier): not needed, \(fact)")
                notApplicablePatches.insert(identifier)
            } else if outcomes.untriedByVersion.contains(identifier) {
                untried.append(identifier)
                if identifier != FirmwareKernelCustomFirmwarePatchSet.sharedRegionSize {
                    notApplicablePatches.insert(identifier)
                }
            } else if let leftOut = outcomes.leftOut[identifier] {
                misses.append(FirmwarePatchMiss(declaration, leftOut: leftOut))
            } else {
                misses.append(FirmwarePatchMiss(declaration))
            }
        }
        if !untried.isEmpty {
            print("[*] Not looked for on \(firmwareDescription), by version alone: \(untried.sorted().joined(separator: ", "))")
        }
        for miss in misses {
            print(miss.line(firmware: firmwareDescription))
        }
        try FirmwarePatchMiss.requireBootEssentials(misses, firmware: firmwareDescription)
    }

    // MARK: - Preset Resolution

    /// Resolve the preset against the versions just read, and report what it did.
    ///
    /// Returns nil when no preset was given, which leaves every patcher
    /// unrestricted.
    ///
    /// Every `.vphonepatchset` the preset names is opened here, before the plan is
    /// resolved and so before a byte is written. Opening one means reading and
    /// checking its manifest, then mapping its executable — in that order, so a set
    /// that conflicts with another or needs a newer PatchKit is refused without its
    /// code ever running.
    ///
    /// Public so the tests and `vm create`'s template key can resolve a preset,
    /// external sets included, without a restore tree to patch.
    public func resolvePlan(iOSBase: VPhoneVersion?, cloudOS: VPhoneVersion?) throws -> VPhonePatchPlan? {
        guard let preset = preset.map(FirmwarePatchSetCatalog.current) else { return nil }
        try Self.validateExecutionPrivilege(preset: preset, effectiveUID: geteuid())

        var available = patchSets
        for reference in preset.patchSets {
            guard case let .external(identifier, path) = reference else { continue }
            let set = try VPhonePatchSetBundle.inspect(at: URL(fileURLWithPath: path))
            try set.validate(expecting: identifier)
            try loadedPatchSets.add(set)
            available.append(set.manifest)
            log("[*] External set:      \(set.manifest.identifier) \(set.manifest.version)"
                + " (\(set.manifest.patches.count) patches) from \(set.url.path)")
        }

        let plan = try VPhonePatchPlan.resolve(
            preset: preset,
            patchSets: available,
            iOSBase: iOSBase,
            cloudOS: cloudOS,
            blocked: Set(FirmwarePatchSetCatalog.currentExcludedIdentifiers(blockedPatches.sorted())),
            allowed: Set(FirmwarePatchSetCatalog.currentIdentifiers(allowedPatches.sorted())),
            presets: FirmwarePatchSetCatalog.builtInPresets,
        )

        log("[*] Patch preset:     \(preset.identifier)"
            + "  (\(plan.patchSets.count) sets, \(plan.enabled.count) patches on)")
        if !plan.skippedByVersion.isEmpty {
            log("[*] Not for iOS \(iOSBase?.description ?? "of an unknown release") on cloudOS "
                + "\(cloudOS?.description ?? "of an unknown release"): \(plan.skippedByVersion.count) selected patches")
            let skipped = plan.declarations.filter { plan.skippedByVersion.contains($0.identifier) }
            for (releases, patches) in Dictionary(grouping: skipped, by: \.applicability.description).sorted(by: { $0.key < $1.key }) {
                log("    declared for \(releases): \(patches.map(\.identifier).sorted().joined(separator: ", "))")
            }
        }
        let blocked: [String] = plan.declarations
            .filter { !plan.enabled.contains($0.identifier) && !plan.skippedByVersion.contains($0.identifier) }
            .map(\.identifier)
            .sorted()
        if !blocked.isEmpty {
            log("[*] Turned off:        \(blocked.joined(separator: ", "))")
        }
        if !plan.droppedBootEssentials.isEmpty {
            // Allowed — an external set may be replacing them — but never quiet.
            log("[!] Boot-essential patches are off: "
                + plan.droppedBootEssentials.joined(separator: ", "))
        }
        return plan
    }

    /// A user preset is data, but an external patch set loads native code.
    /// Privileged runs must reject it before inspecting or loading any bundle.
    static func validateExecutionPrivilege(preset: VPhonePatchPreset, effectiveUID: uid_t) throws {
        guard effectiveUID == 0 else { return }
        for reference in preset.patchSets {
            if case .external = reference {
                throw PatcherError.invalidFormat("External patch sets cannot run as root. Use only bundled patch sets for privileged firmware operations.")
            }
        }
    }

    // MARK: - Data Extraction

    /// Extract the patched data from a patcher's internal buffer.
    ///
    /// Every patcher in this project conforms to ``BufferedPatcher`` and hands its
    /// bytes back through it. Asking through the protocol rather than downcasting
    /// to each known type is also the only way a patcher from a loaded
    /// `.vphonepatchset` can contribute anything: the pipeline has never heard of
    /// its type, and bytes it could not read would be silently dropped.
    func extractPatchedData(from patcher: any Patcher, fallback: Data, records: [PatchRecord]) -> Data {
        if let buffered = patcher as? any BufferedPatcher {
            return buffered.patchedData
        }

        // Fallback: apply records manually to a copy of the original data.
        var data = fallback
        for record in records {
            let range = record.fileOffset ..< record.fileOffset + record.patchedBytes.count
            data.replaceSubrange(range, with: record.patchedBytes)
        }
        return data
    }

    // MARK: - Logging

    func log(_ message: String) {
        if verbose {
            print(message)
        }
    }
}
