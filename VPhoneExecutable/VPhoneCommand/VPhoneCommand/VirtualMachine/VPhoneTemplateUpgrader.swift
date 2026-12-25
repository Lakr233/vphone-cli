import ArgumentParser
import FirmwarePatcher
import Foundation
import VPhoneCoreKit
import VPhonePatchKit

/// Upgrades a frozen machine template offline (no guest boot, no IPSW, no root)
/// to match the running `VPhone.bundle`:
/// - migrates format-2 templates to format-3 keys;
/// - re-patches drifted or bundle-updated direct-boot Preboot components
///   (`kernelcache`, `TXM`, `SPTM`, `DeviceTree`) from `FirmwareOriginals`
///   into `Preboot` and `hv-fw/`;
/// - runs `VPhoneCustomFirmwareInstaller` `.environmentOnly` to refresh
///   `vphoned`, guest dylibs, DSC/Mach-O/Preboot DT patches, and `hv-fw/`;
/// - verifies the staged template evaluates clean with zero remaining drift
///   before atomically swapping it into `.templates/<targetId>` via `RENAME_SWAP`.
enum VPhoneTemplateUpgrader {
    struct Outcome {
        var previousID: String
        var template: VPhoneMachineTemplate
        var upgraded: Bool
        var reasons: [String]
    }

    /// Upgrades `template` in place (or migrates it to its format-3 key) under
    /// deterministic locks on both identifiers.
    static func upgrade(
        _ template: VPhoneMachineTemplate,
        in library: VPhoneLibrary,
        resources: VPhoneResources,
        force: Bool = false,
        log: (String) -> Void = { print($0) },
    ) throws -> Outcome {
        let currentBundleVersion = VPhoneBundleVersion.current()
        let initialEval = VPhoneMachineTemplateKeys.evaluate(template, currentBundleVersion: currentBundleVersion)
        guard let targetKey = initialEval.targetKey else {
            throw VPhoneMachineTemplateError.stale(
                identifier: template.identifier,
                reasons: initialEval.staleReasons,
            )
        }
        if !initialEval.canUpgrade, !force {
            if !initialEval.stale {
                return Outcome(previousID: template.identifier, template: template, upgraded: false, reasons: [])
            }
            throw VPhoneMachineTemplateError.stale(
                identifier: template.identifier,
                reasons: initialEval.staleReasons,
            )
        }
        if initialEval.stale, !initialEval.canUpgrade {
            // Even with --force, an unupgradable template (missing originals,
            // newer bundle, format 1 without setup boot, immutable restore
            // drift) cannot be upgraded offline.
            throw VPhoneMachineTemplateError.stale(
                identifier: template.identifier,
                reasons: initialEval.staleReasons,
            )
        }

        // Acquire locks in sorted identifier order so concurrent upgrades can
        // never deadlock across oldId -> newId migrations.
        let lockIDs = Array(Set([template.identifier, targetKey.identifier])).sorted()
        var locks: [VPhoneMachineTemplateLock] = []
        defer {
            for lock in locks.reversed() {
                lock.release()
            }
        }
        for id in lockIDs {
            locks.append(try VPhoneMachineTemplates.lock(id, in: library, wait: true))
        }

        // Re-check after acquiring the lock: another process may have finished
        // upgrading or migrating this template while we waited.
        if targetKey.identifier != template.identifier,
           let existingTarget = try VPhoneMachineTemplates.template(for: targetKey, in: library)
        {
            let targetEval = VPhoneMachineTemplateKeys.evaluate(existingTarget, currentBundleVersion: currentBundleVersion)
            if !targetEval.canUpgrade, !targetEval.stale, !force {
                // Clean up the superseded legacy folder if it is still there.
                if (try? VPhoneMachineTemplates.template(template.identifier, in: library)) != nil {
                    _ = try? VPhoneMachineTemplates.delete(template.identifier, in: library)
                }
                return Outcome(previousID: template.identifier, template: existingTarget, upgraded: false, reasons: [])
            }
        }

        let currentSource: VPhoneMachineTemplate
        if let reloaded = try? VPhoneMachineTemplates.template(template.identifier, in: library) {
            currentSource = reloaded
        } else if let migrated = try VPhoneMachineTemplates.template(for: targetKey, in: library) {
            return Outcome(previousID: template.identifier, template: migrated, upgraded: false, reasons: [])
        } else {
            throw VPhoneMachineTemplateError.notFound(template.identifier)
        }

        let eval = VPhoneMachineTemplateKeys.evaluate(currentSource, currentBundleVersion: currentBundleVersion)
        guard let resolvedTargetKey = eval.targetKey else {
            throw VPhoneMachineTemplateError.stale(identifier: currentSource.identifier, reasons: eval.staleReasons)
        }
        if !eval.canUpgrade, !force {
            if !eval.stale {
                return Outcome(previousID: currentSource.identifier, template: currentSource, upgraded: false, reasons: [])
            }
            throw VPhoneMachineTemplateError.stale(identifier: currentSource.identifier, reasons: eval.staleReasons)
        }
        if eval.stale, !eval.canUpgrade {
            throw VPhoneMachineTemplateError.stale(identifier: currentSource.identifier, reasons: eval.staleReasons)
        }

        let reasons = eval.upgradeReasons.isEmpty && force ? ["forced upgrade"] : eval.upgradeReasons
        log("[*] Upgrading template \(currentSource.identifier)"
            + (resolvedTargetKey.identifier != currentSource.identifier ? " → \(resolvedTargetKey.identifier)" : "")
            + " (\(reasons.joined(separator: "; ")))")

        let build = try VPhoneMachineTemplates.beginUpgradeStaging(
            for: resolvedTargetKey,
            from: currentSource,
            in: library,
        )
        do {
            let stagedBundle = try VPhoneBundle.load(at: build.bundleURL)
            let booted = try VPhoneBundleOperations.installBootROM(
                from: VPhoneBundleOperations.defaultROMSource(resources: resources),
                in: stagedBundle,
            )
            _ = try VPhoneBundleOperations.installSEPROM(
                from: VPhoneBundleOperations.defaultSEPROMSource(resources: resources),
                in: booted,
            )

            let selection = VPhonePatchPresetStore.selection(forVM: build.bundleURL)
            guard let preset = VPhonePatchPresetStore.preset(named: resolvedTargetKey.patchPreset, forVM: build.bundleURL) else {
                throw ValidationError("Unknown patch preset '\(resolvedTargetKey.patchPreset)'.")
            }
            let freshPlan = try VPhoneMachineTemplateKeys.plan(
                preset: preset,
                iOSVersion: resolvedTargetKey.iOSVersion,
                cloudOSVersion: resolvedTargetKey.cloudOSVersion,
                blocked: selection.blockedPatches,
                allowed: selection.allowedPatches,
            )
            let existingPlan = VPhonePatchPresetStore.plan(forVM: build.bundleURL)
            let restoredCustomised = VPhoneCustomFirmwareInstaller.restoredCustomisedSystem(existingPlan)
            let notApplicable = Set(existingPlan?.notApplicablePatches ?? [])
            try VPhonePatchPresetStore.write(
                VPhoneVirtualMachinePatchPlan(
                    plan: freshPlan,
                    iOSBase: VPhoneVersion(resolvedTargetKey.iOSVersion),
                    cloudOS: VPhoneVersion(resolvedTargetKey.cloudOSVersion),
                    notApplicablePatches: notApplicable,
                    guestKernel: existingPlan?.guestKernel,
                ),
                forVM: build.bundleURL,
            )

            var componentsToUpdate = eval.prebootComponentsToUpdate
            if !restoredCustomised {
                if force {
                    let kernelMixEnabled = existingPlan?.isEnabled(FirmwareResearchBoardPatchSet.kernelMix) == true
                        && !notApplicable.contains(FirmwareResearchBoardPatchSet.kernelMix)
                    let updatable = VPhoneMachineTemplateKeys.updatablePrebootComponents
                    let available = VPhoneCustomFirmwareInstaller.availableFirmwareOriginals(
                        among: updatable,
                        in: build.bundleURL,
                        guestDevice: stagedBundle.manifest.guestDevice,
                        kernelMixEnabled: kernelMixEnabled,
                    )
                    componentsToUpdate.formUnion(available)
                }
                if !componentsToUpdate.isEmpty {
                    log("[*] Updating Preboot firmware: \(componentsToUpdate.map(\.rawValue).sorted().joined(separator: ", "))")
                    try VPhoneCustomFirmwareInstaller.updatePrebootComponents(
                        componentsToUpdate,
                        bundle: build.bundleURL,
                        resources: resources,
                    )
                }
                if eval.guestDrifted || eval.bundleChanged || !componentsToUpdate.isEmpty || force {
                    log("[*] Updating guest environment offline...")
                    _ = try VPhoneCustomFirmwareInstaller.elevate(
                        bundle: build.bundleURL,
                        resources: resources,
                        mode: .environmentOnly,
                    )
                }
            }

            updateLaunchpadBindingIfPresent(
                in: build.bundleURL,
                bundleVersion: currentBundleVersion,
                updatedBootChain: !componentsToUpdate.isEmpty,
            )

            var updatedRecord = currentSource.record
            updatedRecord.key = resolvedTargetKey
            updatedRecord.identifier = resolvedTargetKey.identifier
            if let currentBundleVersion {
                updatedRecord.builtWithBundleVersion = currentBundleVersion
                if !componentsToUpdate.isEmpty || updatedRecord.bootChainBundleVersion == nil {
                    updatedRecord.bootChainBundleVersion = currentBundleVersion
                }
            }

            // Verify that the staged template evaluates completely clean
            // before atomically swapping it into place. If any drift or
            // staleness remains, abandon staging and leave the original intact.
            var previewRecord = updatedRecord
            previewRecord.frozen = true
            let previewTemplate = VPhoneMachineTemplate(url: build.bundleURL, record: previewRecord)
            let postEval = VPhoneMachineTemplateKeys.evaluate(
                previewTemplate,
                currentBundleVersion: currentBundleVersion,
            )
            if postEval.stale || postEval.needsUpgrade {
                let remaining = postEval.staleReasons + postEval.upgradeReasons
                throw VPhoneMachineTemplateError.upgradeIncomplete(
                    identifier: resolvedTargetKey.identifier,
                    reasons: remaining.isEmpty
                        ? ["staged template still has pending updates after upgrade"]
                        : remaining,
                )
            }

            let committed = try VPhoneMachineTemplates.commitUpgrade(
                build,
                replacing: currentSource.identifier,
                record: updatedRecord,
            )
            log("[+] Upgraded template \(committed.identifier) at \(committed.url.path)")
            return Outcome(
                previousID: currentSource.identifier,
                template: committed,
                upgraded: true,
                reasons: reasons,
            )
        } catch {
            try? VPhoneMachineTemplates.abandon(build)
            throw error
        }
    }

    /// Updates `launchpad.json` inside a Launchpad-built template so future
    /// clones do not inherit stale `guestEnvironment` / `bundle` version tags.
    private static func updateLaunchpadBindingIfPresent(
        in bundleURL: URL,
        bundleVersion: String?,
        updatedBootChain: Bool,
    ) {
        guard let bundleVersion else { return }
        let file = bundleURL.appendingPathComponent("launchpad.json")
        guard VPhoneVirtualMachineManifest.fileKind(at: file) == .regularFile,
              let data = try? Data(contentsOf: file),
              var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }
        json["bundle"] = bundleVersion
        json["guestEnvironment"] = bundleVersion
        if updatedBootChain || json["bootChain"] == nil {
            json["bootChain"] = bundleVersion
        }
        if let encoded = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
            try? encoded.write(to: file, options: .atomic)
            try? VPhoneHostFilePermissions.makeAccessible(at: file)
        }
    }
}
