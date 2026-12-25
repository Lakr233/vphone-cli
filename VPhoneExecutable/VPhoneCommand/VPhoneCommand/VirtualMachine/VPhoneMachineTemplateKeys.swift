import ArgumentParser
import FirmwarePatcher
import Foundation
import VPhoneArchiveKit
import VPhoneCoreKit
import VPhonePatchKit

/// Resolves template keys: for a create, from the requested options and the
/// IPSWs before anything is restored; for a machine, from its own records.
/// Both go through ``key(device:ios:cloudOS:preset:blocked:allowed:diskSizeGB:slimming:)``,
/// so the same machine gets the same key either way.
///
/// Lives here rather than in VPhoneCoreKit because the boot-chain part needs
/// the patch catalog and the plan resolver (`FirmwarePatcher`).
enum VPhoneMachineTemplateKeys {
    /// The series of this `vphone-cli`'s bundle, or `unbundled` for a build
    /// outside `VPhone.bundle`. Used only when inspecting legacy format-1/2
    /// templates.
    static var currentSeries: String {
        VPhoneBundleVersion.current().flatMap(VPhoneMachineTemplateKey.series(ofBundleVersion:)) ?? "unbundled"
    }

    // MARK: Target classification

    /// Restore-time / DFU-only components that `vphone-hv` never loads during
    /// normal direct boot of a restored VM or template clone. Future changes to
    /// patches on these components affect only future DFU restores.
    static func isDFUOnlyComponent(_ component: VPhoneFirmwareComponent) -> Bool {
        switch component {
        case .avpBooter, .iBSS, .iBEC, .llb, .restoreRamDisk, .restoreTrustCache:
            true
        case .txm, .sptm, .kernelcache, .deviceTree, .sep, .filesystem, .manifest:
            false
        @unknown default:
            false
        }
    }

    /// Direct-boot Preboot components whose pristine IM4P is kept in
    /// `FirmwareOriginals/` and can be re-patched and swapped into `Preboot`
    /// and `hv-fw/` offline without a DFU restore (`patchedKernelcacheForUpdate`
    /// supports both standard and mixed kernelcaches from `FirmwareOriginals`).
    static func isOfflineUpdatablePrebootComponent(_ component: VPhoneFirmwareComponent) -> Bool {
        switch component {
        case .txm, .sptm, .deviceTree, .kernelcache:
            true
        case .avpBooter, .iBSS, .iBEC, .llb, .restoreRamDisk, .restoreTrustCache, .sep, .filesystem, .manifest:
            false
        @unknown default:
            false
        }
    }

    /// All direct-boot Preboot components eligible for offline re-patching.
    static var updatablePrebootComponents: Set<VPhoneFirmwareComponent> {
        VPhoneCustomFirmwareInstaller.allPrebootComponents.filter(isOfflineUpdatablePrebootComponent)
    }

    /// Updatable Preboot components that have at least one active patch in
    /// `patches`.
    static func activeUpdatablePrebootComponents(
        in patches: some Sequence<String>,
    ) -> Set<VPhoneFirmwareComponent> {
        let targets = Dictionary(
            FirmwarePatchSetCatalog.allDeclarations.map { ($0.identifier, $0.target) },
            uniquingKeysWith: { first, _ in first },
        )
        var active: Set<VPhoneFirmwareComponent> = []
        for identifier in patches {
            guard case let .firmware(component) = targets[identifier],
                  isOfflineUpdatablePrebootComponent(component)
            else { continue }
            active.insert(component)
        }
        return active
    }

    /// Boot-chain patches that cannot be updated offline after a restore and
    /// therefore belong in a format-3 template key's immutable digest:
    /// - `.firmware(.filesystem)`, `.firmware(.manifest)`, `.firmware(.sep)`
    /// - any enabled identifier the catalog does not know (external sets)
    static func immutableRestorePatches(_ enabled: some Sequence<String>) -> [String] {
        let enabledSet = Set(enabled)
        let targets = Dictionary(
            FirmwarePatchSetCatalog.allDeclarations.map { ($0.identifier, $0.target) },
            uniquingKeysWith: { first, _ in first },
        )
        return enabledSet.filter { identifier in
            guard let target = targets[identifier] else { return true }
            guard case let .firmware(component) = target else { return false }
            return !isDFUOnlyComponent(component)
                && !isOfflineUpdatablePrebootComponent(component)
        }.sorted()
    }

    /// All non-DFU-only firmware patches (plus unknown external ones).
    static func bootChainPatches(_ enabled: some Sequence<String>) -> [String] {
        let targets = Dictionary(
            FirmwarePatchSetCatalog.allDeclarations.map { ($0.identifier, $0.target) },
            uniquingKeysWith: { first, _ in first },
        )
        return enabled.filter { identifier in
            guard let target = targets[identifier] else { return true }
            if case let .firmware(component) = target {
                return !isDFUOnlyComponent(component)
            }
            return false
        }.sorted()
    }

    /// The immutable patches a format-3 key digests. A shipped preset's
    /// identifier fixes its updatable Preboot and guest patches (which
    /// `vm template upgrade` brings up to date offline), so only immutable
    /// restore-time patches enter the digest. An unshipped preset (a preset
    /// file or `~/.vphone/patches_presets`) can change under the same
    /// identifier, so every non-DFU-only patch counts.
    static func keyedPatches(_ enabled: some Sequence<String>, preset identifier: String) -> [String] {
        if VPhonePatchPresetStore.isShipped(identifier) {
            return immutableRestorePatches(enabled)
        }
        let targets = Dictionary(
            FirmwarePatchSetCatalog.allDeclarations.map { ($0.identifier, $0.target) },
            uniquingKeysWith: { first, _ in first },
        )
        return Set(enabled).filter { id in
            guard let target = targets[id] else { return true }
            if case let .firmware(component) = target {
                return !isDFUOnlyComponent(component)
            }
            return true
        }.sorted()
    }

    /// Explicit per-VM boot-chain overrides (`--block` / `--allow` targeting
    /// non-DFU `.firmware(*)` or unknown patches), normalized against `preset`
    /// so overridden templates never collide with default preset templates.
    static func normalizedBootChainOverrides(
        preset: VPhonePatchPreset,
        iOSVersion: String,
        cloudOSVersion: String,
        blocked: [String],
        allowed: [String],
    ) throws -> [String] {
        guard !blocked.isEmpty || !allowed.isEmpty else { return [] }
        let basePlan = try plan(
            preset: preset,
            iOSVersion: iOSVersion,
            cloudOSVersion: cloudOSVersion,
            blocked: [],
            allowed: [],
        )
        let targets = Dictionary(
            FirmwarePatchSetCatalog.allDeclarations.map { ($0.identifier, $0.target) },
            uniquingKeysWith: { first, _ in first },
        )
        func isBootChainOrUnknown(_ identifier: String) -> Bool {
            guard let target = targets[identifier] else { return true }
            if case let .firmware(component) = target {
                return !isDFUOnlyComponent(component)
            }
            return false
        }
        var tokens: [String] = []
        for id in Set(blocked).sorted() where isBootChainOrUnknown(id) && basePlan.enabled.contains(id) {
            tokens.append("block:\(id)")
        }
        for id in Set(allowed).sorted() where isBootChainOrUnknown(id) && !basePlan.enabled.contains(id) {
            tokens.append("allow:\(id)")
        }
        return tokens
    }

    /// Resolves the preset against the two versions the way `fw patch` will.
    static func plan(
        preset: VPhonePatchPreset,
        iOSVersion: String,
        cloudOSVersion: String,
        blocked: [String] = [],
        allowed: [String] = [],
    ) throws -> VPhonePatchPlan {
        let pipeline = FirmwarePipeline(
            vmDirectory: FileManager.default.temporaryDirectory,
            variant: .jb,
            verbose: false,
            preset: preset,
            blockedPatches: Set(blocked),
            allowedPatches: Set(allowed),
        )
        guard let plan = try pipeline.resolvePlan(iOSBase: VPhoneVersion(iOSVersion), cloudOS: VPhoneVersion(cloudOSVersion)) else {
            throw ValidationError("Patch preset '\(preset.identifier)' did not resolve.")
        }
        return plan
    }

    static func key(
        device: String,
        ios: VPhoneRestoreInfo.OSVersion,
        cloudOS: VPhoneRestoreInfo.OSVersion,
        preset: VPhonePatchPreset,
        blocked: [String] = [],
        allowed: [String] = [],
        diskSizeGB: UInt64,
        slimming: VPhoneMachineTemplateSlimming = .none,
    ) throws -> VPhoneMachineTemplateKey {
        let plan = try plan(
            preset: preset,
            iOSVersion: ios.version,
            cloudOSVersion: cloudOS.version,
            blocked: blocked,
            allowed: allowed,
        )
        let overrides = try normalizedBootChainOverrides(
            preset: preset,
            iOSVersion: ios.version,
            cloudOSVersion: cloudOS.version,
            blocked: blocked,
            allowed: allowed,
        )
        // The slimming this iOS can take: `trimmed` is `none` where vphoned
        // has no service list (VPhoneMachineTemplateSlimming.fitted).
        let fitted = try self.fitted(slimming, toIOSVersion: ios.version)
        return VPhoneMachineTemplateKey(
            formatVersion: VPhoneMachineTemplateKey.currentFormatVersion,
            device: device,
            iOSVersion: ios.version,
            iOSBuild: ios.build,
            cloudOSVersion: cloudOS.version,
            cloudOSBuild: cloudOS.build,
            patchPreset: plan.presetIdentifier,
            bootChainPlanDigest: VPhoneMachineTemplateKey.planDigest(
                bootChainPatches: keyedPatches(plan.enabled, preset: plan.presetIdentifier),
                overrides: overrides,
                parameters: plan.parameters,
            ),
            bundleSeries: "",
            restoreRevision: VPhoneMachineTemplateKey.currentRestoreRevision,
            diskSizeGB: diskSizeGB,
            slimming: fitted,
        )
    }

    /// Use manifest/restore-record versions, never a source filename. Keep
    /// notices off stdout so `vm template find --json` remains valid JSON.
    static func fitted(_ slimming: VPhoneMachineTemplateSlimming, toIOSVersion version: String) throws -> VPhoneMachineTemplateSlimming {
        do {
            let fitted = try slimming.fitted(toIOSVersion: version)
            if fitted.serviceProfile != slimming.serviceProfile {
                let note = "note: skipping service trimming (including extra service groups): no trimmed service list for iOS \(version); keeping services\n"
                FileHandle.standardError.write(Data(note.utf8))
            }
            return fitted
        } catch let error as VPhoneTemplateSlimmingError {
            throw ValidationError(error.description)
        }
    }

    // MARK: Builds of a request

    /// The device and builds of the two IPSWs when both are local files or
    /// already in the IPSW cache, read without downloading; nil otherwise. A
    /// local path that no longer exists counts as not here.
    static func localBuilds(
        iPhoneSource: String,
        cloudOSSource: String,
        cache: URL,
        device: String?,
    ) throws -> VPhoneMachineTemplateBuilds? {
        guard let phone = try VPhoneIPSWCache.localArchive(iPhoneSource, in: cache),
              let cloud = try VPhoneIPSWCache.localArchive(cloudOSSource, in: cache)
        else {
            return nil
        }
        try VPhoneIPSWCache.checkPair(iPhone: phone, cloudOS: cloud)
        let guest = VPhoneIPSWCache.guestDevice(for: phone, preferring: device) ?? .default
        if let device, VPhoneGuestDevice.named(device) != guest {
            throw ValidationError("The iPhone IPSW is for \(phone.productTypes.joined(separator: ", ")), not \(device).")
        }
        return VPhoneMachineTemplateBuilds(
            device: guest.productType,
            ios: .init(version: phone.version, build: phone.build),
            cloudOS: .init(version: cloud.version, build: cloud.build),
            origin: .ipsw,
        )
    }

    /// The builds a request names without downloading: from the IPSWs when
    /// they are here, else from a template recorded with the same sources
    /// (``VPhoneMachineTemplates/resolveBuilds(sources:device:in:local:)``).
    /// Nil when only a download would tell.
    static func resolveBuilds(
        iPhoneSource: String,
        cloudOSSource: String,
        cache: URL,
        device: String?,
        in library: VPhoneLibrary,
    ) throws -> VPhoneMachineTemplateBuilds? {
        try VPhoneMachineTemplates.resolveBuilds(
            sources: VPhoneMachineTemplateSources(iPhone: iPhoneSource, cloudOS: cloudOSSource),
            device: device,
            in: library,
        ) {
            try localBuilds(iPhoneSource: iPhoneSource, cloudOSSource: cloudOSSource, cache: cache, device: device)
        }
    }

    // MARK: Recorded machine

    /// What a machine's records say about it, for adopting it.
    struct Recorded {
        var key: VPhoneMachineTemplateKey
        /// The bundle that built the boot chain, when any record names it.
        var bootChainBundleVersion: String?
        /// Non-DFU boot-chain patches whose receipt differs from the plan.
        var drift: [String]
    }

    /// The key a machine's own records give: the restored versions, the
    /// guest device, the immutable restore plan + boot-chain overrides, and
    /// the disk size. `slimming` is what was done to it.
    static func recorded(_ bundle: VPhoneBundle, slimming: VPhoneMachineTemplateSlimming = .none) throws -> Recorded {
        guard VPhoneRestoreInfo.customFirmwareInstalled(inBundle: bundle) == true else {
            throw ValidationError("VM '\(bundle.name)' has no completed CFW install, so it cannot be a template.")
        }
        guard let info = VPhoneRestoreInfo.load(fromBundle: bundle) else {
            throw ValidationError("VM '\(bundle.name)' records no restored iOS and cloudOS versions (restore-info.json).")
        }
        guard let plan = VPhonePatchPresetStore.plan(forVM: bundle.url) else {
            throw ValidationError("VM '\(bundle.name)' has no \(VPhonePatchPresetStore.planFileName): its boot chain is not described.")
        }
        let selection = VPhonePatchPresetStore.selection(forVM: bundle.url)
        let overrides: [String]
        if let preset = VPhonePatchPresetStore.preset(named: plan.presetIdentifier, forVM: bundle.url),
           let normalized = try? normalizedBootChainOverrides(
               preset: preset,
               iOSVersion: info.ios.version,
               cloudOSVersion: info.cloudOS.version,
               blocked: selection.blockedPatches,
               allowed: selection.allowedPatches,
           )
        {
            overrides = normalized
        } else {
            overrides = []
        }
        let bootChainVersion = bootChainBundleVersion(of: bundle)
        let key = VPhoneMachineTemplateKey(
            formatVersion: VPhoneMachineTemplateKey.currentFormatVersion,
            device: bundle.manifest.guestDevice.productType,
            iOSVersion: info.ios.version,
            iOSBuild: info.ios.build,
            cloudOSVersion: info.cloudOS.version,
            cloudOSBuild: info.cloudOS.build,
            patchPreset: plan.presetIdentifier,
            bootChainPlanDigest: VPhoneMachineTemplateKey.planDigest(
                bootChainPatches: keyedPatches(plan.selectedPatches, preset: plan.presetIdentifier),
                overrides: overrides,
                parameters: plan.parameters,
            ),
            bundleSeries: "",
            restoreRevision: VPhoneMachineTemplateKey.currentRestoreRevision,
            diskSizeGB: diskSizeGB(of: bundle),
            slimming: slimming,
        )
        return Recorded(
            key: key,
            bootChainBundleVersion: bootChainVersion,
            drift: firmwareDriftStates(
                of: bundle,
                wanted: Set(plan.enabledPatches),
                planned: Set(plan.enabledPatches),
                restoredCustomisedSystem: VPhoneCustomFirmwareInstaller.restoredCustomisedSystem(plan),
            ).map(\.identifier).sorted(),
        )
    }

    /// The machine's disk in decimal GB, the unit `vm new --disk-size` takes.
    static func diskSizeGB(of bundle: VPhoneBundle) -> UInt64 {
        let bytes = max(bundle.diskSizeBytes, 0)
        return (UInt64(bytes) + 500_000_000) / 1_000_000_000
    }

    /// Launchpad's binding names the bundle that built the boot chain; without
    /// it, the `cfw install` that finished the machine is the best witness,
    /// as long as no environment update has rewritten that part since.
    static func bootChainBundleVersion(of bundle: VPhoneBundle) -> String? {
        let binding = bundle.url.appendingPathComponent("launchpad.json")
        if VPhoneVirtualMachineManifest.fileKind(at: binding) == .regularFile,
           let data = try? Data(contentsOf: binding),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let version = object["bootChain"] as? String, !version.isEmpty
        {
            return version
        }
        if let guest = VPhonePatchPresetStore.receipt(forVM: bundle.url)?.parts[VPhoneVirtualMachinePatchReceipt.guestPart],
           guest.writer == "cfw install"
        {
            return guest.bundleVersion
        }
        return nil
    }

    /// Pending non-DFU firmware patch states against the VM's receipt/plan.
    static func firmwareDriftStates(
        of bundle: VPhoneBundle,
        wanted: Set<String>,
        planned: Set<String>?,
        restoredCustomisedSystem: Bool,
    ) -> [FirmwarePatchDrift.PatchState] {
        let receipt = VPhonePatchPresetStore.receipt(forVM: bundle.url)
        let applied = receipt.map { receipt in
            receipt.parts.mapValues { Set($0.patches) }
        }
        let notApplicable = Set(receipt?.parts.values.flatMap(\.notApplicable) ?? [])
        let declarations = FirmwarePatchSetCatalog.allDeclarations.filter {
            if case let .firmware(component) = $0.target {
                return !isDFUOnlyComponent(component)
            }
            return false
        }
        return FirmwarePatchDrift.states(
            declarations: declarations,
            wanted: wanted,
            planned: planned,
            applied: applied,
            notApplicable: notApplicable,
            missed: Set(receipt?.parts.values.flatMap(\.missed) ?? []),
            standIns: FirmwareGuestSystemPatchSet.prebootRepairs,
            restoredCustomisedSystem: restoredCustomisedSystem,
            part: VPhoneVirtualMachinePatchReceipt.part(for:),
        )
        .filter { $0.isPending == true }
    }

    /// Pending guest patch identifiers against the VM's receipt/plan.
    static func guestDriftIdentifiers(
        of bundle: VPhoneBundle,
        wanted: Set<String>,
        planned: Set<String>?,
    ) -> [String] {
        let receipt = VPhonePatchPresetStore.receipt(forVM: bundle.url)
        let applied = receipt.map { receipt in
            receipt.parts.mapValues { Set($0.patches) }
        }
        let notApplicable = Set(receipt?.parts.values.flatMap(\.notApplicable) ?? [])
        let declarations = FirmwarePatchSetCatalog.allDeclarations.filter { !$0.target.isBootChain }
        return FirmwarePatchDrift.states(
            declarations: declarations,
            wanted: wanted,
            planned: planned,
            applied: applied,
            notApplicable: notApplicable,
            missed: Set(receipt?.parts.values.flatMap(\.missed) ?? []),
            standIns: FirmwareGuestSystemPatchSet.prebootRepairs,
            part: VPhoneVirtualMachinePatchReceipt.part(for:),
        )
        .filter { $0.isPending == true }
        .map(\.identifier)
        .sorted()
    }

    // MARK: Evaluation & Upgrade eligibility

    /// Complete status of a template against the running `vphone-cli`.
    struct Evaluation {
        /// The format-3 key this template upgrades to (equal to `template.key`
        /// when already format 3 and immutable restore choices match).
        var targetKey: VPhoneMachineTemplateKey?
        /// Reasons the template cannot be used as-is (`stale == !staleReasons.isEmpty`).
        var staleReasons: [String] = []
        /// Offline updates `vm template upgrade` will apply to bring this
        /// template to the running bundle's latest state.
        var upgradeReasons: [String] = []
        /// Direct-boot Preboot components whose patch IDs drifted against the receipt.
        var driftedPrebootComponents: Set<VPhoneFirmwareComponent> = []
        /// Direct-boot Preboot components that `vm template upgrade` must
        /// re-patch from `FirmwareOriginals` (includes active/available Preboot
        /// components when the bundle version advanced, not just ID drift).
        var prebootComponentsToUpdate: Set<VPhoneFirmwareComponent> = []
        var guestDrifted = false
        var bundleChanged = false
        var keyChanged = false
        /// True when the template was built or upgraded by a newer bundle than
        /// the running one; older bundles must never downgrade or overwrite it.
        var fromNewerBundle = false
        /// True when the template's bundle or patch plan could not be read;
        /// callers must never auto-delete an unreadable template.
        var unreadable = false
        /// True when `vm template upgrade` can bring this template completely
        /// up to date offline without a DFU restore.
        var canUpgrade = false

        var stale: Bool { !staleReasons.isEmpty }
        var needsUpgrade: Bool { !upgradeReasons.isEmpty }
    }

    /// Evaluates whether `template` is current, offline-upgradable, or
    /// unupgradably stale against `currentBundleVersion`.
    static func evaluate(
        _ template: VPhoneMachineTemplate,
        currentBundleVersion: String? = VPhoneBundleVersion.current(),
    ) -> Evaluation {
        let key = template.key
        var result = Evaluation()

        // Format 1 templates never ran a setup boot and cannot be upgraded offline.
        if key.formatVersion < 2 || !key.slimming.setupBoot {
            VPhoneMachineTemplateReason.append(.missingSetupBoot(key.formatVersion), to: &result.staleReasons)
            return result
        }

        let selection = VPhonePatchPresetStore.selection(forVM: template.url)
        guard let preset = VPhonePatchPresetStore.preset(named: key.patchPreset, forVM: template.url) else {
            VPhoneMachineTemplateReason.append(.unknownPreset(key.patchPreset), to: &result.staleReasons)
            return result
        }

        guard let targetKey = try? self.key(
            device: key.device,
            ios: .init(version: key.iOSVersion, build: key.iOSBuild),
            cloudOS: .init(version: key.cloudOSVersion, build: key.cloudOSBuild),
            preset: preset,
            blocked: selection.blockedPatches,
            allowed: selection.allowedPatches,
            diskSizeGB: key.diskSizeGB,
            slimming: key.slimming,
        ) else {
            VPhoneMachineTemplateReason.append(
                .unresolvedPresetForVersions(key.patchPreset, iOS: key.iOSVersion, cloudOS: key.cloudOSVersion),
                to: &result.staleReasons,
            )
            return result
        }
        result.targetKey = targetKey

        let isLegacyFormat2 = key.formatVersion == 2
        if isLegacyFormat2 {
            // Legacy format-2 templates predate RestoreRevision; only migrate
            // them while format 3 is still on restore revision 1.
            guard VPhoneMachineTemplateKey.currentRestoreRevision == 1 else {
                VPhoneMachineTemplateReason.append(
                    .restoreLayoutChanged(from: 1, to: VPhoneMachineTemplateKey.currentRestoreRevision),
                    to: &result.staleReasons,
                )
                return result
            }
            result.keyChanged = true
            VPhoneMachineTemplateReason.append(
                .formatVersion(key.formatVersion, current: VPhoneMachineTemplateKey.currentFormatVersion),
                to: &result.staleReasons,
            )
            VPhoneMachineTemplateReason.append(
                .keyFormatMigration(from: key.formatVersion, to: VPhoneMachineTemplateKey.currentFormatVersion),
                to: &result.upgradeReasons,
            )
        } else if key.formatVersion != VPhoneMachineTemplateKey.currentFormatVersion {
            VPhoneMachineTemplateReason.append(
                .formatVersion(key.formatVersion, current: VPhoneMachineTemplateKey.currentFormatVersion),
                to: &result.staleReasons,
            )
            return result
        } else if targetKey != key {
            let changed = key.differences(from: targetKey)
            VPhoneMachineTemplateReason.append(.resolvedDifferently(changed.joined(separator: "; ")), to: &result.staleReasons)
            return result
        }

        if let currentBundle = currentBundleVersion {
            if let built = template.record.builtWithBundleVersion, !built.isEmpty {
                if built != currentBundle {
                    switch VPhoneBundleVersion.compare(currentBundle, built) {
                    case .orderedDescending:
                        result.bundleChanged = true
                        VPhoneMachineTemplateReason.append(.builtWithOlderBundle(built, current: currentBundle), to: &result.upgradeReasons)
                    case .orderedAscending:
                        result.fromNewerBundle = true
                        VPhoneMachineTemplateReason.append(.builtWithNewerBundle(built, current: currentBundle), to: &result.staleReasons)
                        return result
                    case .orderedSame, nil:
                        break
                    }
                }
            } else {
                result.bundleChanged = true
                VPhoneMachineTemplateReason.append(.builtWithOlderBundle("unknown", current: currentBundle), to: &result.upgradeReasons)
            }
        }

        guard let bundle = try? template.bundle(),
              let wanted = try? plan(
                  preset: preset,
                  iOSVersion: key.iOSVersion,
                  cloudOSVersion: key.cloudOSVersion,
                  blocked: selection.blockedPatches,
                  allowed: selection.allowedPatches,
              )
        else {
            result.unreadable = true
            VPhoneMachineTemplateReason.append(.unreadable, to: &result.staleReasons)
            return result
        }

        let recordedPlan = VPhonePatchPresetStore.plan(forVM: template.url)
        let restoredCustomised = VPhoneCustomFirmwareInstaller.restoredCustomisedSystem(recordedPlan)
        let notApplicable = Set(recordedPlan?.notApplicablePatches ?? [])
        let planned = recordedPlan.map { Set($0.enabledPatches) }
        let wantedEffective = wanted.enabled.subtracting(notApplicable)
        let kernelMixEnabled = recordedPlan?.isEnabled(FirmwareResearchBoardPatchSet.kernelMix) == true
            && !notApplicable.contains(FirmwareResearchBoardPatchSet.kernelMix)

        let fwDrift = firmwareDriftStates(
            of: bundle,
            wanted: wantedEffective,
            planned: planned,
            restoredCustomisedSystem: restoredCustomised,
        )
        var unupgradablePatches: [String] = []
        var driftedPrebootByComponent: [VPhoneFirmwareComponent: [String]] = [:]
        for state in fwDrift {
            guard case let .firmware(component) = state.target else { continue }
            if !restoredCustomised, isOfflineUpdatablePrebootComponent(component) {
                driftedPrebootByComponent[component, default: []].append(state.identifier)
            } else {
                unupgradablePatches.append(state.identifier)
            }
        }
        if !unupgradablePatches.isEmpty {
            VPhoneMachineTemplateReason.append(
                .immutableRestoreDrift(unupgradablePatches.sorted().joined(separator: ", ")),
                to: &result.staleReasons,
            )
            return result
        }

        let driftedComponents = Set(driftedPrebootByComponent.keys)
        result.driftedPrebootComponents = driftedComponents
        for component in driftedComponents.sorted(by: { $0.rawValue < $1.rawValue }) {
            let ids = (driftedPrebootByComponent[component] ?? []).sorted()
            VPhoneMachineTemplateReason.append(
                .prebootPatchesChanged(component: component.rawValue, patches: ids.joined(separator: ", ")),
                to: &result.upgradeReasons,
            )
        }

        if !restoredCustomised {
            let updatable = updatablePrebootComponents
            let active = activeUpdatablePrebootComponents(in: wantedEffective.union(planned ?? []))
            let available = VPhoneCustomFirmwareInstaller.availableFirmwareOriginals(
                among: updatable,
                in: template.url,
                guestDevice: bundle.manifest.guestDevice,
                kernelMixEnabled: kernelMixEnabled,
            )
            // When the bundle version advanced, existing patch implementations
            // may have changed without changing patch IDs; re-patch every active
            // and available Preboot component from FirmwareOriginals.
            let requiredOriginals = result.bundleChanged ? driftedComponents.union(active) : driftedComponents
            if !requiredOriginals.isEmpty {
                let missingOriginals = VPhoneCustomFirmwareInstaller.missingFirmwareOriginals(
                    for: requiredOriginals,
                    in: template.url,
                    guestDevice: bundle.manifest.guestDevice,
                    kernelMixEnabled: kernelMixEnabled,
                )
                if !missingOriginals.isEmpty {
                    VPhoneMachineTemplateReason.append(
                        .missingFirmwareOriginals(missingOriginals.map(\.rawValue).joined(separator: ", ")),
                        to: &result.staleReasons,
                    )
                    return result
                }
            }
            result.prebootComponentsToUpdate = result.bundleChanged
                ? requiredOriginals.union(available)
                : driftedComponents

            let guestDrift = guestDriftIdentifiers(
                of: bundle,
                wanted: wantedEffective,
                planned: planned,
            )
            if !guestDrift.isEmpty {
                result.guestDrifted = true
                VPhoneMachineTemplateReason.append(
                    .guestPatchesChanged(guestDrift.joined(separator: ", ")),
                    to: &result.upgradeReasons,
                )
            }
        }

        // Only a format-2 key (which we migrate) or a non-stale format-3 template
        // with pending offline updates is upgradable.
        let nonFormat2Stale = isLegacyFormat2 ? result.staleReasons.dropFirst() : result.staleReasons[...]
        result.canUpgrade = nonFormat2Stale.isEmpty && !result.upgradeReasons.isEmpty
        return result
    }

    /// Finds an existing upgradable template (typically a format-2 template) in
    /// `library` whose format-3 target key equals `targetKey`.
    static func findUpgradableMatch(
        for targetKey: VPhoneMachineTemplateKey,
        in library: VPhoneLibrary,
        currentBundleVersion: String? = VPhoneBundleVersion.current(),
    ) -> (template: VPhoneMachineTemplate, evaluation: Evaluation)? {
        let templates = (try? VPhoneMachineTemplates.list(in: library).templates) ?? []
        let matches = templates
            .filter { $0.identifier != targetKey.identifier }
            .sorted { $0.record.created > $1.record.created }
        for candidate in matches {
            let evaluation = evaluate(candidate, currentBundleVersion: currentBundleVersion)
            if evaluation.canUpgrade, evaluation.targetKey == targetKey {
                return (candidate, evaluation)
            }
        }
        return nil
    }

    // MARK: Staleness

    /// Why `template` would not serve a fresh create as-is.
    static func staleReasons(_ template: VPhoneMachineTemplate) -> [String] {
        evaluate(template).staleReasons
    }
}
