import ArgumentParser
import Darwin
import FirmwarePatcher
import Foundation
import VPhoneArchiveKit
import VPhoneCoreKit
import VPhonePatchKit

/// Builds one restore tree from two IPSWs without a shell or a second full
/// copy of either source archive. All extraction and merging happens in one
/// disposable directory inside the VM; only a complete tree is moved into
/// place for the patch/restore steps to see.
enum VPhoneFirmwarePreparer {
    static func usesIOS17GPUTransport(version: String, device: VPhoneGuestDevice) -> Bool {
        version == "17.7" && (device == .iPhone14_6 || device == .iPhone15_4)
    }

    enum Error: Swift.Error, LocalizedError {
        case existingRestore(URL)
        case missingComponent(URL)
        case sourceNameMismatch(URL, version: String, build: String)
        case deviceNotInSource(String, available: [String])

        var errorDescription: String? {
            switch self {
            case let .existingRestore(path):
                "A restore tree already exists at \(path.path). Remove it, then prepare the firmware again."
            case let .missingComponent(path):
                "A firmware component is missing: \(path.path). Check that the IPSW is complete, then prepare the firmware again."
            case let .sourceNameMismatch(path, version, build):
                "The IPSW file name does not match its contents (\(version)/\(build)): \(path.path). Use the original file name or download the IPSW again."
            case let .deviceNotInSource(productType, available):
                "The IPSW does not contain \(productType); it covers \(available.joined(separator: ", ")). Choose one of those with --device, or use that model's IPSW."
            }
        }
    }

    static func prepare(
        iPhoneSource: String,
        cloudOSSource: String,
        gpuDriverBundle: URL? = nil,
        ipswCacheDirectory: URL = VPhoneResources.ipswCacheDirectory(),
        downloadConnections: Int = VPhoneIPSWCache.defaultDownloadConnections,
        device productType: String? = nil,
        otaSource: String? = nil,
        otaKey: String? = nil,
        checksKernelcacheMix: Bool = false,
        bundle: VPhoneBundle,
        resources: VPhoneResources,
    ) throws {
        let fm = FileManager.default
        // A source naming a catalog OTA, such as a tvOS the Apple TV HD never
        // got, restores the OTA's base IPSW and stages that OTA.
        var iPhoneSource = iPhoneSource, otaSource = otaSource, productType = productType
        let requestedOTA = VPhoneFirmwareCatalog.otaRelease(source: iPhoneSource, preferring: productType)
        // An OTA this Mac cannot unpack is refused before any IPSW is
        // downloaded for it, whether it comes as the iPhone source or on its own.
        try (requestedOTA ?? otaSource.flatMap(VPhoneFirmwareCatalog.otaRelease(source:)))?.checkHost()
        if let release = requestedOTA {
            guard let base = VPhoneFirmwareCatalog.restoreBaseURL(for: release) else {
                throw ValidationError("The firmware catalog has no \(release.baseVersion) IPSW to restore the \(release.productType) OTA \(release.version) over.")
            }
            otaSource = otaSource ?? iPhoneSource
            iPhoneSource = base
            productType = productType ?? release.productType
        }
        let existing = try fm.contentsOfDirectory(
            at: bundle.url,
            includingPropertiesForKeys: [.isDirectoryKey],
        )
        for candidate in existing where candidate.lastPathComponent.contains("Restore") {
            if try candidate.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                throw Error.existingRestore(candidate)
            }
        }

        // No restore tree, so any kept boot-chain originals describe firmware that
        // is no longer here. Leaving them would be worse than having none: the
        // component paths under a same-named restore tree — and `AVPBooter*.bin`
        // in the bundle root, whose name does not carry a version at all — would
        // match, and the next `fw patch` would patch last firmware's bytes and
        // save them over this one's. See FirmwarePipelineOriginals.swift.
        let staleOriginals = bundle.url
            .appendingPathComponent(VPhoneBundleOperations.firmwareOriginalsDirectoryName)
        if fm.fileExists(atPath: staleOriginals.path) {
            print("[*] Removing boot-chain originals kept for the previous firmware...")
            try fm.removeItem(at: staleOriginals)
        }
        // The same for a userland staged from an OTA: `cfw install` extracts it
        // whenever it is there and its patch is on.
        let bundleUserland = bundle.url.appendingPathComponent(VPhoneOTAArchive.userlandDirectoryName, isDirectory: true)
        if fm.fileExists(atPath: bundleUserland.path) {
            print("[*] Removing the OTA userland staged for the previous firmware...")
            try fm.removeItem(at: bundleUserland)
        }

        let (phone, cloud, device) = try resolveSources(
            iPhoneSource: iPhoneSource,
            cloudOSSource: cloudOSSource,
            ipswCacheDirectory: ipswCacheDirectory,
            device: productType,
            downloadConnections: downloadConnections,
        )
        if phone.version.hasPrefix("17.") {
            let iPhone15 = device == .iPhone15_4
            let se3 = device == .iPhone14_6 && phone.build == "21H16" && cloud.build == "23B85"
            guard phone.version == "17.7", cloud.version == "26.1", iPhone15 || se3 else {
                throw ValidationError("Experimental iOS 17 bring-up supports iPhone15,4 17.7 with cloudOS 26.1 and iPhone14,6 17.7 (21H16) with cloudOS 26.1 (23B85).")
            }
        }
        if phone.version.hasPrefix("16."),
           !(phone.version == "16.6.1" && device.productType == "iPhone15,2" && cloud.version == "26.1") {
            throw ValidationError("The local iOS 16 experiment is limited to iPhone15,2 16.6.1 with cloudOS 26.1.")
        }
        let ota: (file: URL, key: String?, version: String, build: String)?
        let restored = device.restoreDevice(for: phone.productTypes)
        if restored != device || (device.family == .homePod && otaSource != nil) {
            ota = try resolveOTA(
                otaSource,
                key: otaKey,
                device: device,
                build: requestedOTA?.build ?? phone.build,
                ipswCacheDirectory: ipswCacheDirectory,
                downloadConnections: downloadConnections,
            )
        } else { ota = nil }
        if ota == nil, otaSource != nil || otaKey != nil {
            throw ValidationError("--ota-source and --ota-key require an OTA userland restore. Omit them for a native \(device.productType) IPSW.")
        }

        // Preparation must use the same selection as patch/install: a serial
        // configuration with the GPU disabled must not restore another PCC VM
        // merely to recover a driver that will never be installed.
        let selection = VPhonePatchPresetStore.selection(forVM: bundle.url)
        guard let preset = VPhonePatchPresetStore.preset(named: selection.presetIdentifier, forVM: bundle.url) else {
            let available = VPhonePatchPresetStore.availablePresets().map(\.identifier)
            throw ValidationError("Unknown patch preset '\(selection.presetIdentifier)'. Available: \(available.joined(separator: ", "))")
        }
        let pipeline = FirmwarePipeline(
            vmDirectory: bundle.url,
            variant: .jb,
            verbose: false,
            preset: preset,
            blockedPatches: Set(selection.blockedPatches),
            allowedPatches: Set(selection.allowedPatches),
        )
        guard let plan = try pipeline.resolvePlan(iOSBase: VPhoneVersion(ota?.version ?? phone.version), cloudOS: VPhoneVersion(cloud.version)) else {
            throw ValidationError("Patch preset '\(selection.presetIdentifier)' did not resolve.")
        }
        // The patch that installs a HomePod's OTA userland says for which releases it applies.
        if let ota, device.family == .homePod, !plan.isEnabled(FirmwareGuestSystemPatchSet.homePodOTAUserland) {
            throw ValidationError("The '\(selection.presetIdentifier)' preset does not install a HomePod Software \(ota.version) userland from an OTA. Use the release's own IPSW without --ota-source, or a preset whose \(FirmwareGuestSystemPatchSet.homePodOTAUserland) patch covers it.")
        }
        if let refusal = FirmwareKernelKRWPatchSet.guestRefusal(enabled: Set(plan.enabled), family: device.family) {
            throw ValidationError(refusal)
        }
        if let refusal = FirmwareRestoreImagePatchSet.hostRefusal(
            plan: plan,
            device: device,
        ) {
            throw ValidationError(refusal)
        }
        if let refusal = FirmwareRestoreImagePatchSet.cloudOSRefusal(
            plan: plan,
            family: device.family,
            iOSBase: VPhoneVersion(ota?.version ?? phone.version),
            cloudOS: VPhoneVersion(cloud.version),
            device: device,
        ) {
            throw ValidationError(refusal)
        }

        let name = restored.restoreTreeName(version: phone.version, build: phone.build)
        let destination = bundle.url.appendingPathComponent(name)
        let staging = bundle.url.appendingPathComponent(".firmware-prepare-\(UUID().uuidString)")
        let phoneTree = staging.appendingPathComponent(name)
        let cloudTree = staging.appendingPathComponent("cloudOS")
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer {
            let entries = (try? fm.contentsOfDirectory(atPath: staging.path)) ?? []
            if entries.contains(where: { $0.hasPrefix(".pcc-system-") || $0.hasPrefix(".pcc-restoration-") }) {
                fputs("warning: PCC mount may still be active; left staging at \(staging.path)\n", stderr)
            } else {
                try? fm.removeItem(at: staging)
            }
        }
        try fm.createDirectory(at: phoneTree, withIntermediateDirectories: false)
        try fm.createDirectory(at: cloudTree, withIntermediateDirectories: false)

        let wantsCryptexctl = plan.isEnabled(FirmwareRestoreImagePatchSet.cryptexMerge)
            && (device.family == .iPhone || device.family == .iPad)
        let wantsGPUDriver = !device.hasPlainArm64Userland
            && (plan.isEnabled("system-extensions-boot-gpu_bundle") || plan.isEnabled(FirmwareRestoreImagePatchSet.gpuDriver))
        let ownReleaseDriver = plan.isEnabled(FirmwareGuestSystemPatchSet.ios18GPUTransport)
            && (phone.version != "17.7" || usesIOS17GPUTransport(version: phone.version, device: device))
        let cachedDriver = cachedGPUDriver(for: cloud)
        let cachedCryptexctl = cachedDriver.deletingLastPathComponent()
            .appendingPathComponent(VPhonePCCCryptexctl.name)
        let gpuCacheLooksReady = !wantsGPUDriver || gpuDriverBundle != nil || ownReleaseDriver
            || fm.fileExists(atPath: cachedDriver.appendingPathComponent("Info.plist").path)
        let cryptexctlCacheLooksReady = !wantsCryptexctl || fm.isExecutableFile(atPath: cachedCryptexctl.path)
        let cloudSkippedPaths: Set<String> = (gpuCacheLooksReady && cryptexctlCacheLooksReady)
            ? skippableCloudOSImagePaths(in: cloud.file)
            : []

        print("[*] Extracting \(restored.productType) and cloudOS IPSWs in parallel...")
        if !cloudSkippedPaths.isEmpty {
            print("[*] Skipping \(cloudSkippedPaths.count) cached cloudOS OS image(s) during extraction")
        }
        let cloudFilter: (@Sendable (String) -> Bool)?
        if cloudSkippedPaths.isEmpty {
            cloudFilter = nil
        } else {
            let skipped = cloudSkippedPaths
            cloudFilter = { @Sendable path in !skipped.contains(path) }
        }
        let phoneAlreadyWritable = try extractIPSWsInParallel(
            phoneArchive: phone.file,
            phoneDestination: phoneTree,
            cloudArchive: cloud.file,
            cloudDestination: cloudTree,
            cloudFilter: cloudFilter,
        )

        if !phoneAlreadyWritable {
            try makeUserWritable(phoneTree)
        }
        try mergeCloudOS(from: cloudTree, into: phoneTree)
        let originalManifest = phoneTree.appendingPathComponent("BuildManifest.plist")
        try clone(originalManifest, to: phoneTree.appendingPathComponent("iPhone-BuildManifest.plist"))
        try FirmwareManifest.generate(
            iPhoneDir: phoneTree,
            cloudOSDir: cloudTree,
            device: restored,
            boardTargetType: plan.isEnabled(FirmwareDeviceTreePatchSet.boardTargetType),
            verbose: true,
        )
        // A cloudOS without vphone600 components restores the research board's,
        // whose kernelcache `fw patch` rebuilds from a recipe. libvmapplekrw is linked
        // into either.
        let extraKexts = plan.isEnabled(FirmwareKernelKRWPatchSet.kernelKext) ? [try KernelCacheMixer.resolveVMAppleKRWKext()] : []
        if FirmwarePipeline.researchBoardStandsIn(restoreDir: phoneTree) {
            let recipe = try KernelCacheMixer.recipe(forRestoreTree: phoneTree)
            print("[+] No vphone600 components in this cloudOS: the research board stands in, kernelcache recipe \(recipe.id)")
            // `vm create` would otherwise stop only at `fw patch`, after the GPU restore.
            if checksKernelcacheMix {
                try KernelCacheMixer.checkMixable(restoreTree: phoneTree, extraKexts: extraKexts)
            }
        } else if checksKernelcacheMix, !extraKexts.isEmpty {
            try KernelCacheMixer.checkInjectable(restoreTree: phoneTree, extraKexts: extraKexts)
        }
        let userland = staging.appendingPathComponent(VPhoneOTAArchive.userlandDirectoryName, isDirectory: true)
        if let ota {
            try stageOTA(ota, device: device, restoreTree: phoneTree, userland: userland)
            let version: [String: String] = ["ProductVersion": ota.version, "ProductBuildVersion": ota.build]
            try PropertyListSerialization.data(fromPropertyList: version, format: .xml, options: 0)
                .write(to: phoneTree.appendingPathComponent(FirmwarePipeline.otaVersionFileName))
        }
        // A plain-arm64 Apple TV cannot load the arm64e paravirtual GPU driver.
        // `cfw install` installs the driver after the restore, the restore image
        // (the `minimal` preset) before it; both take it from here.
        if wantsGPUDriver {
            // Both legacy GPU clients use the measured cloudOS 18.6 driver.
            let driverRelease = phone.version == "17.7" ? "18.6" : VPhonePCCGPUDriver.release(phone.version)
            if let gpuDriverBundle {
                print("[*] Staging GPU driver from local bundle...")
                try VPhonePCCGPUDriver.stage(
                    from: gpuDriverBundle,
                    into: phoneTree,
                    expectedPlatformVersion: ownReleaseDriver ? driverRelease : cloud.version,
                )
            } else if ownReleaseDriver {
                try stageIOS18GPUDriver(
                    forVersion: driverRelease,
                    into: phoneTree,
                    staging: staging,
                    ipswCacheDirectory: ipswCacheDirectory,
                    downloadConnections: downloadConnections,
                )
            } else if (try? VPhonePCCGPUDriver.stage(
                from: cachedDriver,
                into: phoneTree,
                expectedPlatformVersion: cloud.version,
            )) != nil {
                print("[+] GPU driver reused from cloudOS \(cloud.version) (\(cloud.build)) cache")
            } else {
                try materializeSkippedCloudOSImages(cloudSkippedPaths, from: cloud.file, into: cloudTree)
                try stageGPUDriverFromCloudOS(
                    cloudOSDirectory: cloudTree,
                    into: phoneTree,
                    expectedPlatformVersion: cloud.version,
                    label: "cloudOS \(cloud.version) (\(cloud.build))",
                    cachedDestination: cachedDriver,
                    stageCryptexctl: wantsCryptexctl,
                )
            }

            let source = resources.gpuCompilerPlugin
            guard fm.fileExists(atPath: source.path) else { throw Error.missingComponent(source) }
            print("[*] Merging bundled GPU compiler plugin...")
            let pluginName = "libAppleParavirtCompilerPluginIOGPUFamily.dylib"
            let destinationPlugin = VPhonePCCGPUDriver.stagedBundle(in: phoneTree).appendingPathComponent(pluginName)
            if fm.fileExists(atPath: destinationPlugin.path) {
                try fm.removeItem(at: destinationPlugin)
            }
            try fm.copyItem(at: source, to: destinationPlugin)
            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: destinationPlugin.path)
        } else {
            print("[*] GPU bundle is off for this guest; skipping driver recovery and compiler plugin staging")
        }

        // The restore image patches reseal the merged system with the macOS
        // tool of the same version, which `fw patch` finds in the tree.
        if plan.isEnabled(FirmwareRestoreImagePatchSet.cryptexMerge) {
            print("[*] Staging apfs_sealvolume for \(phone.version)...")
            try VPhoneFirmwareSealToolCommand.stage(
                version: phone.version,
                into: phoneTree.appendingPathComponent(".tools"),
            )
        }
        // A trusted darwinOS guest gets cloudOS's cryptexctl in the merged
        // system. Tried for every restore image, so a box turned on after
        // this step usually finds it, but only a guest with the patch on
        // already (Launchpad records the build's overrides before this step)
        // needs it to succeed, and only for one does a failed key fetch cost
        // a cloudOS restore in a temporary VM.
        if wantsCryptexctl {
            let required = plan.isEnabled(FirmwareRestoreImagePatchSet.trustedDarwinOS)
            let staged = VPhonePCCCryptexctl.staged(in: phoneTree)
            // Kept beside this cloudOS build's GPU driver, since its key comes
            // from Apple's WKMS, which refuses cloudOS keys at times.
            let cached = cachedGPUDriver(for: cloud).deletingLastPathComponent()
                .appendingPathComponent(VPhonePCCCryptexctl.name)
            do {
                if fm.isExecutableFile(atPath: staged.path) {
                    print("[+] cryptexctl staged from cloudOS along with its GPU driver")
                } else if fm.isExecutableFile(atPath: cached.path),
                          (try? VPhonePCCCryptexctl.stage(file: cached, into: phoneTree)) != nil
                {
                    print("[+] cryptexctl reused from cloudOS \(cloud.version) (\(cloud.build)) cache")
                } else {
                    try materializeSkippedCloudOSImages(cloudSkippedPaths, from: cloud.file, into: cloudTree)
                    print("[*] Staging cryptexctl from cloudOS \(cloud.version) for trusted darwinOS...")
                    do {
                        try VPhonePCCCryptexctl.stage(cloudOSDirectory: cloudTree, into: phoneTree)
                    } catch where required {
                        print("[*] \(error.localizedDescription)")
                        print("[*] Restoring cloudOS in a temporary vphone VM to take its cryptexctl...")
                        try VPhonePCCGPURecovery.stage(
                            cloudOSDirectory: cloudTree,
                            into: phoneTree,
                            expectedPlatformVersion: cloud.version,
                            gpuDriver: false,
                        )
                    }
                }
                // Every later machine on this cloudOS build skips the key.
                if !fm.isExecutableFile(atPath: cached.path) {
                    do {
                        try fm.createDirectory(at: cached.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? fm.removeItem(at: cached)
                        try fm.copyItem(at: staged, to: cached)
                        try VPhoneHostFilePermissions.makeAccessible(at: cached)
                    } catch {
                        fputs("warning: could not cache cryptexctl at \(cached.path): \(error.localizedDescription)\n", stderr)
                    }
                }
            } catch where !required {
                print("[*] cryptexctl not staged (\(error.localizedDescription)). Only the trusted darwinOS environment needs it; a restore tree prepared with it turned on gets it from a cloudOS restore.")
            }
        }

        // The destination did not exist at entry and the staging directory is
        // on the same volume. One rename exposes the complete restore tree.
        guard !fm.fileExists(atPath: destination.path) else { throw Error.existingRestore(destination) }
        try fm.moveItem(at: phoneTree, to: destination)
        print("[+] Restore tree ready: \(destination.path)")
        if ota != nil {
            try fm.moveItem(at: userland, to: bundleUserland)
            print("[+] OTA userland ready: \(bundleUserland.path)")
        }
        try recordGuestDevice(device, in: bundle)
    }

    /// Finds both IPSWs, downloading a remote one into the shared cache, and
    /// the guest device the iPhone IPSW gives, without extracting anything.
    /// `vm create` calls it before `prepare` to learn the template key; the
    /// second call finds both in place.
    static func resolveSources(
        iPhoneSource: String,
        cloudOSSource: String,
        ipswCacheDirectory: URL = VPhoneResources.ipswCacheDirectory(),
        device productType: String? = nil,
        downloadConnections: Int = VPhoneIPSWCache.defaultDownloadConnections,
    ) throws -> (phone: VPhoneIPSWCache.Archive, cloud: VPhoneIPSWCache.Archive, device: VPhoneGuestDevice) {
        let ota = VPhoneFirmwareCatalog.otaRelease(source: iPhoneSource, preferring: productType)
        if let ota, let productType, ota.productType != productType {
            throw Error.deviceNotInSource(productType, available: [ota.productType])
        }
        // Before its base IPSW is downloaded (`fw ota` and template builds come here first).
        try ota?.checkHost()
        let iPhoneSource = ota.flatMap(VPhoneFirmwareCatalog.restoreBaseURL(for:)) ?? iPhoneSource
        let productType = productType ?? ota?.productType
        // Remote IPSWs go to one cache shared by every machine; keeping them
        // inside the machine downloaded both again for each new one (#513).
        // Local IPSWs are read in place and are never copied into the cache.
        print("[*] Resolving iPhone IPSW...")
        let phone = try resolve(
            iPhoneSource, in: ipswCacheDirectory, connections: downloadConnections, label: "downloading iPhone IPSW",
        )
        print("[*] Resolving cloudOS IPSW...")
        let cloud = try resolve(
            cloudOSSource, in: ipswCacheDirectory, connections: downloadConnections, label: "downloading cloudOS IPSW",
        )
        try VPhoneIPSWCache.checkPair(iPhone: phone, cloudOS: cloud)
        // A shared IPSW can cover either HomeView board. Only the older
        // OTA path uses the HD identity for the restore tree.
        let wanted = VPhoneGuestDevice.named(productType)
        let expected = wanted?.restoreDevice(for: phone.productTypes)
        let restored = VPhoneIPSWCache.guestDevice(for: phone, preferring: expected?.productType) ?? .default
        if let productType, expected != restored {
            throw Error.deviceNotInSource(expected?.productType ?? productType, available: phone.productTypes)
        }
        try checkIPhoneName(iPhoneSource, archive: phone, device: restored)
        let device = wanted ?? restored
        let over = restored == device ? "" : " over the \(restored.productName) IPSW"
        print("[+] \(device.productType) \(phone.version) (\(phone.build))\(over); cloudOS \(cloud.version) (\(cloud.build))")
        return (phone, cloud, device)
    }

    // MARK: - OTA userland

    /// The OTA a device without an IPSW takes its device tree and userland
    /// from, with its key, version and build: `source` and `key` when given,
    /// else the catalog's OTA of the IPSW's build, downloaded into the IPSW cache's `ota` folder
    /// unless it is already there. Its manifest is checked now, before any
    /// IPSW is unpacked for it.
    static func resolveOTA(
        _ source: String?,
        key: String?,
        device: VPhoneGuestDevice,
        build: String,
        ipswCacheDirectory: URL,
        downloadConnections: Int,
    ) throws -> (file: URL, key: String?, version: String, build: String) {
        // A catalog OTA is of its own build, which differs from the IPSW's
        // when it is restored over its base's last release.
        let release = source.flatMap { VPhoneFirmwareCatalog.otaRelease(source: $0, preferring: device.productType) }
            ?? VPhoneFirmwareCatalog.otaRelease(for: device.productType, build: build)
        try release?.checkHost()
        let build = release?.build ?? build
        guard source != nil || release != nil else {
            throw ValidationError("The firmware catalog has no \(device.productType) OTA for build \(build). Pass the device's full OTA of that build with --ota-source, and its key with --ota-key.")
        }
        print("[*] Resolving \(device.productType) OTA...")
        let bar = VPhoneProgressBar(label: "downloading OTA")
        let file = try vphoneRunBlocking {
            try await VPhoneOTAArchive.resolve(
                source,
                release: release,
                in: ipswCacheDirectory,
                connections: downloadConnections,
            ) { done, total in
                bar.update(done: done, total: total)
            }
        }
        bar.finish()
        // A local file of the catalog's build takes the catalog's key too.
        let key = key ?? release?.key
        // A HomePod owner may supply a renamed local full OTA over the last
        // restore IPSW. Its manifest gives the target identity; catalog sources
        // remain pinned to the catalog build. Staging checks that identity again.
        let expectedBuild: String? = device.family == .homePod && release == nil ? nil : build
        let identity = try VPhoneOTAArchive.checkIdentity(of: file, key: key, device: device, build: expectedBuild)
        print("[+] \(device.productType) OTA \(identity.version) (\(identity.build)): \(file.path)")
        return (file, key, identity.version, identity.build)
    }

    /// The device's own device tree into the restore tree, beside its base's,
    /// and the OTA's payload chunks into `userland`.
    private static func stageOTA(
        _ ota: (file: URL, key: String?, version: String, build: String),
        device: VPhoneGuestDevice,
        restoreTree: URL,
        userland: URL,
    ) throws {
        print("[*] Staging \(device.productType) device tree and userland from the OTA...")
        let flash = restoreTree.appendingPathComponent(
            (device.boardDeviceTreePath as NSString).deletingLastPathComponent,
            isDirectory: true,
        )
        try FileManager.default.createDirectory(at: flash, withIntermediateDirectories: true)
        let staged = try VPhoneOTAArchive.stageUserland(
            from: ota.file,
            key: ota.key,
            device: device,
            build: ota.build,
            deviceTreeDirectory: flash,
            userlandDirectory: userland,
            requireFullUpdate: device.family == .homePod,
        ) { name in
            if VPhoneOTAArchive.isChunkName(name) {
                print("    \(name)")
            }
        }
        if device.family == .homePod {
            let metadata = ["Device": device.productType, "Version": staged.version, "Build": staged.build]
            try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
                .write(to: userland.appendingPathComponent("Version.plist"), options: .atomic)
        }
        print("[+] \(staged.deviceTree.lastPathComponent) and \(staged.chunks.count) payload chunks staged")
    }

    /// Resolves one source, with a progress bar while it downloads. Launchpad
    /// reads the bar as `progress` lines and shows the percentage on its
    /// firmware step (#590).
    private static func resolve(
        _ source: String,
        in cacheDirectory: URL,
        connections: Int,
        label: String,
    ) throws -> VPhoneIPSWCache.Archive {
        let bar = VPhoneProgressBar(label: label)
        let archive = try vphoneRunBlocking {
            try await VPhoneIPSWCache.resolve(source, in: cacheDirectory, connections: connections) { done, total in
                bar.update(done: done, total: total)
            }
        }
        bar.finish()
        return archive
    }

    /// Records which device's OS the VM runs, and gives it that device's
    /// display. `fw patch` reads the device back from the restore tree; the
    /// manifest is what the VM window and the guest's screen size follow.
    static func recordGuestDevice(_ device: VPhoneGuestDevice, in bundle: VPhoneBundle) throws {
        let configURL = bundle.url.appendingPathComponent("config.plist")
        guard FileManager.default.fileExists(atPath: configURL.path) else { return }
        let manifest = try VPhoneVirtualMachineManifest.load(from: configURL)
        let updated = manifest.updating(guestDevice: device)
        guard updated.guestProductType != manifest.guestProductType
            || updated.screenConfig != manifest.screenConfig
        else { return }
        try updated.write(to: configURL)
        let screen = updated.screenConfig
        print("[+] Guest device: \(device.productName) (\(device.productType)), display \(screen.width)x\(screen.height) @ \(screen.pixelsPerInch) ppi")
    }

    // MARK: - GPU driver cache

    /// Where the driver recovered from this cloudOS build is kept. The bundle
    /// is cached as the System volume has it, before the compiler plugin merge.
    static func cachedGPUDriver(
        for cloud: VPhoneIPSWCache.Archive,
        in cacheDirectory: URL = VPhoneResources.gpuDriverCacheDirectory(),
    ) -> URL {
        cacheDirectory
            .appendingPathComponent("\(cloud.version)_\(cloud.build)", isDirectory: true)
            .appendingPathComponent(VPhonePCCGPUDriver.name, isDirectory: true)
    }

    /// The driver of an iOS 18 release's own cloudOS, for its GPU transport:
    /// cached by an earlier machine, or recovered from that cloudOS the same
    /// way as a paired cloudOS's driver and cached for the next one.
    static func stageIOS18GPUDriver(
        forVersion version: String,
        into phoneTree: URL,
        staging: URL,
        ipswCacheDirectory: URL,
        downloadConnections: Int,
        cacheDirectory: URL = VPhoneResources.gpuDriverCacheDirectory(),
    ) throws {
        let fm = FileManager.default
        let release = VPhonePCCGPUDriver.release(version)
        // Cached per cloudOS build, as `<version>_<build>`.
        let builds = ((try? fm.contentsOfDirectory(atPath: cacheDirectory.path)) ?? [])
            .filter { VPhonePCCGPUDriver.release(String($0.prefix { $0 != "_" })) == release }
            .sorted()
        for build in builds.reversed() {
            let driver = cacheDirectory
                .appendingPathComponent(build, isDirectory: true)
                .appendingPathComponent(VPhonePCCGPUDriver.name, isDirectory: true)
            if (try? VPhonePCCGPUDriver.stage(from: driver, into: phoneTree, expectedPlatformVersion: release)) != nil {
                print("[+] iOS \(release) GPU driver reused from cloudOS \(build) cache")
                return
            }
        }
        guard let option = VPhoneFirmwareCatalog.iOS18CloudOS(forVersion: version) else {
            throw ValidationError("No known cloudOS \(release) supplies a GPU driver iOS \(version) can load. Pass one with --gpu-driver-bundle, or block \(FirmwareGuestSystemPatchSet.ios18GPUTransport).")
        }
        print("[*] Resolving \(option.name) for the iOS \(release) GPU driver...")
        let archive = try resolve(
            option.url, in: ipswCacheDirectory, connections: downloadConnections, label: "downloading \(option.name)",
        )
        let tree = staging.appendingPathComponent("cloudOS-\(release)", isDirectory: true)
        try fm.createDirectory(at: tree, withIntermediateDirectories: false)
        try VPhoneArchiveExtractor.extract(archive.file, into: tree, options: .intoHostDirectory)
        try stageGPUDriverFromCloudOS(
            cloudOSDirectory: tree,
            into: phoneTree,
            expectedPlatformVersion: archive.version,
            label: option.name,
            cachedDestination: cachedGPUDriver(for: archive, in: cacheDirectory),
        )
    }

    /// Resolves the cloudOS OS image for direct driver extraction, falling back
    /// to a temporary cloudOS restore when the manifest has multiple OS images
    /// or the AEA image carries no embedded key, then caches the staged driver.
    private static func stageGPUDriverFromCloudOS(
        cloudOSDirectory: URL,
        into phoneTree: URL,
        expectedPlatformVersion: String,
        label: String,
        cachedDestination: URL,
        stageCryptexctl: Bool = false,
    ) throws {
        var stagedDirectly = false
        let osPath: String?
        do {
            osPath = try FirmwarePipeline.manifestComponentPath("OS", in: cloudOSDirectory)
        } catch {
            print("[*] Could not resolve a unique OS image in \(label) (\(error.localizedDescription)); falling back to temporary restore...")
            osPath = nil
        }
        if let osPath {
            let image = cloudOSDirectory.appending(path: osPath)
            print("[*] Trying the \(label) OS image for its GPU driver...")
            if try VPhonePCCGPUDriver.stage(
                fromSystemImage: image,
                into: phoneTree,
                expectedPlatformVersion: expectedPlatformVersion,
                stageCryptexctl: stageCryptexctl,
            ) {
                print("[+] GPU driver extracted from the PCC OS image without a temporary restore")
                stagedDirectly = true
            }
        }
        if !stagedDirectly {
            print("[*] Restoring \(label) in a temporary vphone VM to extract its GPU driver...")
            try VPhonePCCGPURecovery.stage(
                cloudOSDirectory: cloudOSDirectory,
                into: phoneTree,
                expectedPlatformVersion: expectedPlatformVersion,
            )
        }
        // Every later machine on this cloudOS build skips the restore.
        do {
            try storeGPUDriver(VPhonePCCGPUDriver.stagedBundle(in: phoneTree), at: cachedDestination)
        } catch {
            fputs("warning: could not cache the GPU driver at \(cachedDestination.path): \(error.localizedDescription)\n", stderr)
        }
    }

    /// Copies into a private directory, then renames it into place, so a
    /// concurrent prepare never sees half a bundle. If another prepare stores
    /// the same build in between, its copy is kept.
    static func storeGPUDriver(_ bundle: URL, at destination: URL) throws {
        let fm = FileManager.default
        let buildDirectory = destination.deletingLastPathComponent()
        let cacheDirectory = buildDirectory.deletingLastPathComponent()
        try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try VPhoneHostFilePermissions.makeDirectoryAccessible(at: cacheDirectory)
        let pending = cacheDirectory.appendingPathComponent(".\(UUID().uuidString).partial", isDirectory: true)
        defer { try? fm.removeItem(at: pending) }
        try fm.createDirectory(at: pending, withIntermediateDirectories: false)
        try fm.copyItem(at: bundle, to: pending.appendingPathComponent(destination.lastPathComponent))
        try VPhoneHostFilePermissions.makeAccessible(at: pending)
        // This runs only when the cached copy did not stage, so whatever is
        // there is incomplete or damaged and would block the rename for good.
        if fm.fileExists(atPath: buildDirectory.path) {
            try fm.removeItem(at: buildDirectory)
        }
        do {
            try fm.moveItem(at: pending, to: buildDirectory)
        } catch {
            if fm.fileExists(atPath: destination.path) {
                return
            }
            throw error
        }
    }

    private static func checkIPhoneName(
        _ source: String,
        archive: VPhoneIPSWCache.Archive,
        device: VPhoneGuestDevice,
    ) throws {
        let basename = URL(string: source)?.lastPathComponent
            ?? URL(fileURLWithPath: source).lastPathComponent
        // An iPad IPSW names every model it covers: `iPad16,1,iPad16,2_…`.
        let product = NSRegularExpression.escapedPattern(for: device.productType)
        let pattern = "^(?:[^_/]*,)?" + product + "(?:,[^_/]*)?_([^_]+)_([^_]+)_Restore\\.ipsw$"
        guard let range = basename.range(of: pattern, options: .regularExpression) else { return }
        let components = basename[range].split(separator: "_")
        guard components.count == 4 else { return }
        if String(components[1]) != archive.version || String(components[2]) != archive.build {
            throw Error.sourceNameMismatch(archive.file, version: archive.version, build: archive.build)
        }
    }

    private static func mergeCloudOS(from cloud: URL, into phone: URL) throws {
        let fm = FileManager.default
        try copyMatching(from: cloud, into: phone) { $0.hasPrefix("kernelcache.") }
        for subdirectory in ["agx", "all_flash", "ane", "dfu", "pmp"] {
            let source = cloud.appending(path: "Firmware/\(subdirectory)")
            let destination = phone.appending(path: "Firmware/\(subdirectory)")
            guard fm.fileExists(atPath: source.path) else { throw Error.missingComponent(source) }
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            try copyMatching(from: source, into: destination) { _ in true }
        }
        let cloudFirmware = cloud.appendingPathComponent("Firmware")
        let phoneFirmware = phone.appendingPathComponent("Firmware")
        try copyMatching(from: cloudFirmware, into: phoneFirmware) { $0.hasSuffix(".im4p") }
        try copyMatching(from: cloud, into: phone, overwrite: false) { $0.hasSuffix(".dmg") }
        try copyMatching(from: cloudFirmware, into: phoneFirmware, overwrite: false) {
            $0.hasSuffix(".dmg.trustcache")
        }
    }

    private static func copyMatching(
        from source: URL,
        into destination: URL,
        overwrite: Bool = true,
        where predicate: (String) -> Bool,
    ) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { throw Error.missingComponent(source) }
        let names = try fm.contentsOfDirectory(atPath: source.path).filter(predicate)
        for name in names {
            let to = destination.appendingPathComponent(name)
            if !overwrite, fm.fileExists(atPath: to.path) {
                continue
            }
            try clone(source.appendingPathComponent(name), to: to)
        }
    }

    /// Collects cloudOS `OS` system image member paths that are only needed if
    /// GPU driver or `cryptexctl` recovery must inspect or restore cloudOS.
    /// Any path also referenced by a non-`OS` manifest component (such as
    /// `RestoreRamDisk`) is never skipped.
    private static func skippableCloudOSImagePaths(in cloudArchive: URL) -> Set<String> {
        guard let plist = try? VPhoneIPSWCache.buildManifest(of: cloudArchive),
              let identities = plist["BuildIdentities"] as? [[String: Any]]
        else { return [] }
        var osPaths = Set<String>()
        var otherPaths = Set<String>()
        for identity in identities {
            guard let manifest = identity["Manifest"] as? [String: Any] else { continue }
            for (key, value) in manifest {
                guard let entry = value as? [String: Any],
                      let info = entry["Info"] as? [String: Any],
                      let path = info["Path"] as? String,
                      !path.isEmpty
                else { continue }
                if key == "OS" {
                    osPaths.insert(path)
                } else {
                    otherPaths.insert(path)
                }
            }
        }
        return osPaths.subtracting(otherPaths)
    }

    /// Extracts any previously skipped cloudOS OS image members on demand if a
    /// cached GPU driver or `cryptexctl` failed validation.
    private static func materializeSkippedCloudOSImages(
        _ skipped: Set<String>,
        from cloudArchive: URL,
        into cloudDestination: URL,
    ) throws {
        guard !skipped.isEmpty else { return }
        let fm = FileManager.default
        let missing = skipped.filter { !fm.fileExists(atPath: cloudDestination.appendingPathComponent($0).path) }
        guard !missing.isEmpty else { return }
        let missingSet = Set(missing)
        let extracted = try VPhoneLocalZipExtractor.extract(
            cloudArchive,
            into: cloudDestination,
            makeWritable: true,
            filter: { [missingSet] path in missingSet.contains(path) },
        )
        if !extracted {
            try VPhoneArchiveExtractor.extract(
                cloudArchive,
                into: cloudDestination,
                options: .intoHostDirectory,
            )
        }
    }

    @discardableResult
    private static func extractIPSWsInParallel(
        phoneArchive: URL,
        phoneDestination: URL,
        cloudArchive: URL,
        cloudDestination: URL,
        cloudFilter: (@Sendable (String) -> Bool)? = nil,
    ) throws -> Bool {
        final class ExtractionState: @unchecked Sendable {
            private let lock = NSLock()
            private var cancelled = false
            private var firstError: Swift.Error?
            private var phoneFastPath = false

            var isCancelled: Bool {
                lock.lock()
                defer { lock.unlock() }
                return cancelled
            }

            func setPhoneFastPath(_ value: Bool) {
                lock.lock()
                phoneFastPath = value
                lock.unlock()
            }

            var usedPhoneFastPath: Bool {
                lock.lock()
                defer { lock.unlock() }
                return phoneFastPath
            }

            func recordFailure(_ error: Swift.Error) {
                lock.lock()
                cancelled = true
                if firstError == nil {
                    firstError = error
                }
                lock.unlock()
            }

            var error: Swift.Error? {
                lock.lock()
                defer { lock.unlock() }
                return firstError
            }
        }

        let state = ExtractionState()
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)

        let runExtraction: @Sendable (URL, URL, Bool, (@Sendable (String) -> Bool)?) -> Void = {
            archive, destination, isPhone, filter in
            defer { group.leave() }
            do {
                let fast = try VPhoneLocalZipExtractor.extract(
                    archive,
                    into: destination,
                    makeWritable: isPhone,
                    filter: filter,
                    isCancelled: { state.isCancelled },
                )
                if isPhone {
                    state.setPhoneFastPath(fast)
                }
                if !fast {
                    try VPhoneArchiveExtractor.extract(
                        archive,
                        into: destination,
                        options: .intoHostDirectory,
                        isCancelled: { state.isCancelled },
                    )
                }
            } catch {
                state.recordFailure(error)
            }
        }

        group.enter()
        queue.async { runExtraction(phoneArchive, phoneDestination, true, nil) }
        group.enter()
        queue.async { runExtraction(cloudArchive, cloudDestination, false, cloudFilter) }
        group.wait()

        if let error = state.error {
            throw error
        }
        return state.usedPhoneFastPath
    }

    private static func clone(_ source: URL, to destination: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else { throw Error.missingComponent(source) }
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        if clonefile(source.path, destination.path, UInt32(CLONE_NOOWNERCOPY)) == 0 {
            return
        }
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.copyItem(at: source, to: destination)
    }

    private static func makeUserWritable(_ directory: URL) throws {
        let fm = FileManager.default
        guard let entries = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
        ) else { return }
        for case let file as URL in entries {
            let values = try file.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                continue
            }
            let attributes = try fm.attributesOfItem(atPath: file.path)
            let mode = (attributes[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o644
            try fm.setAttributes(
                [.posixPermissions: NSNumber(value: mode | 0o200)],
                ofItemAtPath: file.path,
            )
        }
    }
}
