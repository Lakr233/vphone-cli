import ArgumentParser
import FirmwarePatcher
import Foundation
import VPhoneArchiveKit
import VPhoneCoreKit
import VPhonePatchKit

struct VPhoneVirtualMachineCreateCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create",
        abstract: "Create a VM end-to-end (prepare → patch → restore → CFW → first boot)",
        discussion: """
        Runs the full custom-firmware pipeline for a new VM. Requires an internet connection \
        to download IPSWs and a Mac that passes host preflight (macOS 26 or later, not \
        itself a VM). No sudo or root privileges are required.

        By default the pipeline builds a template instead of the VM: a machine in \
        <library>/.templates that never boots, keyed by the guest device, the iOS and cloudOS \
        builds, the preset and the disk size. The VM is then cloned from it with a new identity, \
        and every later create with the same key clones from the same template in a fraction \
        of a second, without an IPSW download or a restore, sharing every unchanged block \
        on disk. Such machines share the template's SEP root secret and Data volume keys; \
        --no-template builds the VM on its own, with keys of its own, as before. \
        --template <id> clones from a template listed by vm template list.

        After cfw install a new template's System volume is trimmed offline (--trim, standard \
        by default; vm template trim describes the tiers). It then boots once before it is \
        frozen (its setup boot): the orig-fs snapshot is deleted, which frees what the trim \
        removed, Setup Assistant skipped, first-boot work waited for, the default system apps \
        removed (App Store, Home, TV, News, FaceTime, iTunes Store, Messages, Games, Find My, \
        Wallet; never Phone or Camera) and the trimmed service profile applied, then it reboots, \
        is checked and shut down. Every clone starts at the Lock Screen with that state. \
        --slim off trims nothing and keeps every app and service (Setup is still skipped); \
        --trim, --keep-languages, --service-profile, --remove-apps, --keep-apps and \
        --accounts-off pick parts. Each choice is part of the key, so templates with different \
        slimming live side by side. A template never keeps the restore tree: --keep-artifacts \
        keeps it only with --no-template.

        --cpu, --memory, --network, --unlock-at-startup and --hardware-bluetooth are set on the new \
        VM, whichever way it is made.

        --krw gives an iOS or iPadOS guest libvmapplekrw, for research on what follows a compromise of \
        the kernel: a kernel extension and /usr/bin/vmapplekrw, with info (where the kernel is), kr64 \
        and kw64 (one load or store in the kernel). It turns off no protection: a write to a page \
        the kernel may not write panics as on a phone. The kernelcache is linked again for it, which \
        downloads about 1 GB once unless this Mac has the right kmutil. It works with every preset \
        that carries com.vphone.patchset.krw, among them standard and minimal, and is part of the \
        template key. It is short for allowing kernel-exp-vmapplekrw_kext and system-vmapplekrw-exp-tools; \
        fw set-patches does that on a VM that exists.

        --remote-disk <nbd-url> --from-manifest <config.plist> makes a VM whose disk is an NBD \
        export. <library>/<name>/ must already exist and hold only MachineState/, which may be a \
        mounted volume, with the nvram.bin, SEPStorage and hv-fw/ of the template the export was \
        copied from, and its PatchPlan.plist, PatchReceipt.plist and restore-info.json. Nothing \
        is copied to a local disk, downloaded or booted. A failure removes only what this command \
        added.

        The first start makes a new identity (ECID and MAC address) and records it in \
        MachineState/identity.plist. To move a VM to another Mac, make it there around the same \
        MachineState with --keep-identity. Without that option an existing record is removed.
        """,
    )

    @OptionGroup var lib: VPhoneLibraryOption
    @Argument(help: "new VM name") var name: String
    @Option(name: .shortAndLong, help: "iPhone IPSW URL or local path") var iphoneSource: String?
    @Option(name: .shortAndLong, help: "cloudOS IPSW URL or local path") var cloudosSource: String?
    @Option(help: "iPhone version to resolve to an IPSW; the cloudOS defaults to its recommended one")
    var iphoneVersion: String?
    @Option(help: "iPhone build to resolve to an IPSW; the cloudOS defaults to its recommended one")
    var iphoneBuild: String?
    @Option(help: "GPU driver bundle from the same cloudOS build, for offline AEA recovery")
    var gpuDriverBundle: String?
    @Option(help: "Directory for downloaded IPSWs, shared by every VM (default: ~/.vphone/ipsws or $VPHONE_ROOT/ipsws)")
    var ipswCache: String?
    @Option(help: ArgumentHelp(
        "Guest device, when the IPSW covers several models (iPad15,5 from the iPad Air IPSW)",
        valueName: "product-type",
    ))
    var device: String?
    @Option(help: ArgumentHelp(
        "Full OTA (.aea or .zip) URL or local path for an OTA userland guest, including Apple TV 4K and HomePod mini (default: the catalog's OTA when required)",
        valueName: "ota",
    ))
    var otaSource: String?
    @Option(help: ArgumentHelp("The OTA's AEA key in base64, as AppleDB lists it (default: the catalog's)", valueName: "base64"))
    var otaKey: String?
    @Option(name: .shortAndLong, help: "Disk size (GB, default 64)") var diskSize: UInt64?
    @Option(
        name: .customLong("preset"),
        help: "Patch preset name, or path to a preset plist, for the new VM. Defaults to standard; run `fw patches` to see what each one applies.",
    )
    var preset: String?
    @Flag(help: "Link libvmapplekrw into the kernel and install its tools: kernel reads and writes for research (iOS and iPadOS)")
    var krw = false
    @Option(name: .long, help: "CPU cores (default 8)") var cpu: UInt?
    @Option(name: .long, help: "Memory (MB, default 8192)") var memory: UInt64?
    @Option(name: [.customShort("n"), .long], help: "Network mode: nat (default) | tunnel | none")
    var network: String?
    @Option(name: .long, help: "Unlock the guest when it starts: on | off (default)")
    var unlockAtStartup: String?
    @Flag(name: .long, help: "Give the guest a USB Bluetooth dongle from the Mac at boot") var hardwareBluetooth = false
    @Option(help: ArgumentHelp("Clone the VM from this template (vm template list)", valueName: "id"))
    var template: String?
    @Flag(help: "Build the VM on its own, with SEP and Data volume keys of its own, instead of from a template")
    var noTemplate = false
    @Flag(help: "Do not upgrade a matched template offline before cloning")
    var noTemplateUpgrade = false
    @Flag(help: "Do not boot the new VM to check that vphoned answers")
    var skipFirstBoot = false
    @Option(help: ArgumentHelp(
        "During the first boot, install the Irisin bootstrap in this layout, then owngoal-bootstrap-vphone through irisin-cli: roothide | rootless (deprecated; not on tvOS)",
        valueName: "layout",
    ))
    var bootstrap: String?
    @OptionGroup(title: "Template slimming") var slimming: VPhoneTemplateSlimmingOptions
    @Flag(
        name: .customLong("keep-artifacts"),
        help: "Keep the prepared restore tree after installation. Downloaded IPSWs always stay in the IPSW cache.",
    )
    var keepArtifacts = false
    @Flag(name: .customShort("v"), help: "Increase verbosity: -v tool detail, -vv guest serial, -vvv internal trace")
    var verboseCount: Int
    @OptionGroup(title: "Remote disk") var remote: VPhoneRemoteDiskCreateOptions

    /// A local donor can identify the guest even when --device is omitted.
    /// Validation reads it once; explicit device selection always takes precedence.
    private var inferredProductType: String?

    private var selectedGuest: VPhoneGuestDevice? {
        VPhoneGuestDevice.named(device ?? inferredProductType)
    }

    private var selectedDevice: String? {
        device ?? inferredProductType
    }

    private var ipswCacheDirectory: URL {
        ipswCache.map {
            URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true)
        } ?? VPhoneResources.ipswCacheDirectory()
    }

    private var usesTVOS: Bool {
        selectedGuest?.usesTVOS == true
    }

    /// Templates and their setup boot drive iOS Setup Assistant and its apps,
    /// and wait for data migration, which a headless visionOS guest never
    /// finishes. Launchpad builds these guests without a template too.
    private var buildsWithoutTemplate: Bool {
        usesTVOS || selectedGuest?.family == .vision
    }

    /// A preset that customises the system before the restore (`minimal`): the
    /// offline trim and the setup boot of a template write the System volume,
    /// which would break that system's seal.
    private var customisesRestoredSystem: Bool {
        (try? resolvedPreset().preset)?.patchSets
            .contains { $0.identifier == FirmwareRestoreImagePatchSet.identifier } ?? false
    }

    private func resolvedPreset() throws -> (preset: VPhonePatchPreset, file: VPhonePatchPreset?) {
        try VPhonePatchPresetStore.resolve(preset ?? defaultPreset)
    }

    private var defaultPreset: String {
        VPhoneGuestDevice.defaultPresetIdentifier(for: selectedGuest)
    }

    mutating func validate() throws {
        if remote.isUsed {
            try validateRemoteDisk()
            return
        }
        // Named templates reject firmware options below and need no IPSW read.
        // localArchive also recognizes an existing cached remote source without
        // downloading or changing the cache.
        if template == nil, device == nil, let iphoneSource,
           let archive = try VPhoneIPSWCache.localArchive(iphoneSource, in: ipswCacheDirectory)
        {
            inferredProductType = VPhoneIPSWCache.guestDevice(for: archive)?.productType
        }

        if iphoneSource != nil, iphoneVersion != nil || iphoneBuild != nil {
            throw ValidationError("Use either --iphone-source or --iphone-version/--iphone-build.")
        }
        if let bootstrap {
            guard bootstrap == "roothide" || bootstrap == "rootless" else {
                throw ValidationError("--bootstrap takes roothide or rootless, not \(bootstrap).")
            }
            if skipFirstBoot {
                throw ValidationError("--bootstrap installs during the first boot; --skip-first-boot leaves it out.")
            }
            if bootstrap == "rootless", usesTVOS {
                throw ValidationError("Irisin serves only a roothide bootstrap on tvOS.")
            }
        }
        if template != nil, noTemplate {
            throw ValidationError("--template and --no-template exclude each other.")
        }
        if noTemplate, noTemplateUpgrade {
            throw ValidationError("--no-template-upgrade applies only when cloning from a template.")
        }
        if noTemplate, try !slimming.request.isEmpty {
            throw ValidationError("The slimming switches shape a template; --no-template builds the VM without one.")
        }
        if otaSource != nil || otaKey != nil,
           VPhoneGuestDevice.named(device)?.otaRestoreBase == nil,
           VPhoneGuestDevice.named(device)?.family != .homePod {
            throw ValidationError("--ota-source and --ota-key require an OTA userland device, such as --device AppleTV14,1 or AudioAccessory5,1.")
        }
        if buildsWithoutTemplate {
            if template != nil {
                throw ValidationError("A tvOS, HomePod or visionOS guest is built without a template; --template cannot be used.")
            }
            if try !slimming.request.isEmpty {
                throw ValidationError("A tvOS, HomePod or visionOS guest is built without a template; the slimming switches do not apply.")
            }
        }
        if customisesRestoredSystem {
            if template != nil {
                throw ValidationError("The \(preset ?? defaultPreset) preset builds a VM without a template; --template cannot be used.")
            }
            if try !slimming.request.isEmpty {
                throw ValidationError("The \(preset ?? defaultPreset) preset builds a VM without a template; the slimming switches do not apply.")
            }
        }
        if krw, let family = selectedGuest?.family,
           let refusal = FirmwareKernelKRWPatchSet.guestRefusal(enabled: Set(allowedPatches), family: family)
        {
            throw ValidationError(refusal)
        }
        _ = try slimming.resolve()
        if template != nil {
            let firmware = [
                ("--iphone-source", iphoneSource != nil),
                ("--cloudos-source", cloudosSource != nil),
                ("--iphone-version", iphoneVersion != nil),
                ("--iphone-build", iphoneBuild != nil),
                ("--gpu-driver-bundle", gpuDriverBundle != nil),
                ("--ipsw-cache", ipswCache != nil),
                ("--keep-artifacts", keepArtifacts),
            ].filter(\.1).map(\.0)
            if !firmware.isEmpty {
                throw ValidationError("\(firmware.joined(separator: ", ")) cannot be used with --template: the template's firmware is already installed.")
            }
        }
    }

    /// What `--krw` turns on, as `fw set-patches --allow` would.
    private var allowedPatches: [String] {
        krw ? FirmwareKernelKRWPatchSet.patches : []
    }

    /// The checks run makes before any work, which validate leaves to it.
    func checkOptions() throws -> (
        patchPreset: (preset: VPhonePatchPreset, file: VPhonePatchPreset?),
        networkMode: VPhoneVirtualMachineManifest.NetworkConfig.NetworkMode?,
        unlocks: Bool?,
    ) {
        if let device, VPhoneGuestDevice.named(device) == nil {
            throw ValidationError("vphone runs \(VPhoneGuestDevice.known.map(\.productType).joined(separator: ", ")) guests, not \(device).")
        }
        if let template {
            _ = try VPhoneMachineTemplates.template(template, in: lib.library)
        }
        let patchPreset = try resolvedPreset()
        // A preset file may leave the patch set out, and then nothing is linked.
        let uncarried = VPhonePatchScope.uncarriedPatchMessages(
            ids: allowedPatches,
            in: FirmwarePatchSetCatalog.bundled,
            preset: patchPreset.preset,
            presets: FirmwarePatchSetCatalog.builtInPresets,
        )
        guard template != nil || uncarried.isEmpty else {
            throw ValidationError("--krw: " + uncarried.joined(separator: "\n"))
        }
        return try (
            patchPreset,
            network.map(VPhoneVirtualMachineConfigCommand.parseMode),
            unlockAtStartup.map { try VPhoneVirtualMachineConfigCommand.parseSwitch($0, option: "--unlock-at-startup") },
        )
    }

    func run() throws {
        if remote.isUsed {
            try runRemoteDisk()
            return
        }
        let resources = VPhoneResources.resolve()
        let (patchPreset, networkMode, unlocks) = try checkOptions()
        let templateUse: VPhoneVirtualMachineCreator.TemplateUse = if let template {
            .identifier(template)
        } else if noTemplate || buildsWithoutTemplate || customisesRestoredSystem {
            .none
        } else {
            .automatic
        }

        // The host preflight runs up front, before any download or restore:
        // the DFU restore and the first boot both start the guest in
        // `vphone-hv`. A clone from a named template that skips its first
        // boot starts no guest at all.
        let launcher: VPhoneGuestLaunchPlanner? = if case .identifier = templateUse, skipFirstBoot {
            nil
        } else {
            try VPhoneHostPreflight.check()
        }

        var sources = VPhoneFirmwareSources(iphoneSource: nil, cloudosSource: nil)
        if templateUse == .none || templateUse == .automatic {
            var iphone = iphoneSource
            var cloudos = cloudosSource
            if iphoneVersion != nil || iphoneBuild != nil {
                let lookup = VPhoneFirmwareSourceSelection.lookupDevice(selectedDevice)
                let release = try VPhoneFirmwareSourceSelection.release(
                    device: lookup,
                    version: iphoneVersion,
                    build: iphoneBuild,
                    readme: VPhoneFirmwareSourceSelection.compatibilityGuide(resources),
                    downloadURLs: VPhoneFirmwareSourceSelection.restoreURLs(forDevice: lookup),
                )
                iphone = release.url
                print("[+] IPSW: \(release.version) (\(release.build)) \(release.url)")
                if cloudos == nil {
                    let recommended = VPhoneFirmwareCatalog.recommendedCloudOS(
                        forDevice: selectedDevice ?? VPhoneFirmwareCatalog.device,
                        version: release.version,
                        url: release.url,
                    )
                    cloudos = recommended.url
                    print("[+] cloudOS: \(recommended.name), recommended for \(release.version)")
                }
            }
            // Prompt for any firmware component not supplied on the command line,
            // from the guest device's builds.
            sources = try VPhoneFirmwareSourceSelection.resolve(iphone: iphone, cloudos: cloudos, device: selectedDevice)
            guard sources.iphoneSource != nil, sources.cloudosSource != nil else {
                throw ValidationError("Specify both --iphone-source and --cloudos-source when running without a terminal.")
            }
        }
        let orchestrator = VPhoneVirtualMachineCreator(
            library: lib.library,
            resources: resources,
            launcher: launcher,
        )
        try orchestrator.run(.init(
            name: name,
            iphoneSource: sources.iphoneSource,
            cloudosSource: sources.cloudosSource,
            gpuDriverBundle: gpuDriverBundle.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) },
            ipswCacheDirectory: ipswCacheDirectory,
            device: selectedDevice,
            otaSource: otaSource,
            otaKey: otaKey,
            patchPreset: patchPreset.preset.identifier,
            patchPresetFile: patchPreset.file,
            allowedPatches: allowedPatches,
            cpuCount: cpu ?? 8,
            memoryMB: memory ?? 8192,
            diskSizeGB: diskSize ?? 64,
            networkMode: networkMode,
            unlocksAtStartup: unlocks,
            hardwareBluetooth: hardwareBluetooth ? true : nil,
            verbosity: VPhoneVerbosity(count: verboseCount),
            keepArtifacts: keepArtifacts,
            template: templateUse,
            templateRequest: VPhoneMachineTemplateRequest(
                device: device,
                patchPreset: preset == nil ? nil : patchPreset.preset.identifier,
                diskSizeGB: diskSize,
                slimming: slimming.request.isEmpty ? nil : slimming.resolve(),
            ),
            allowsTemplateUpgrade: !noTemplateUpgrade,
            skipsFirstBoot: skipFirstBoot,
            bootstrapLayout: bootstrap,
            slimming: slimming.resolve(),
        ))
        if let created = try? lib.library.bundle(named: name) {
            VPhonePatchPresetStore.warnOnBluetoothMismatch(created)
        }
    }
}

// MARK: - Remote disk

struct VPhoneRemoteDiskCreateOptions: ParsableArguments {
    @Option(help: ArgumentHelp("Make the VM on this NBD export (nbd://host[:port]/export) instead of a disk image", valueName: "nbd-url"))
    var remoteDisk: String?
    @Option(help: ArgumentHelp("With --remote-disk: the template's config.plist", valueName: "config.plist"))
    var fromManifest: String?
    @OptionGroup var attachment: VPhoneRemoteDiskAttachmentOptions
    @Flag(help: "With --remote-disk: be the device recorded in MachineState/identity.plist, not a new one")
    var keepIdentity = false
    @Flag(name: .customLong("json"), help: "With --remote-disk: print the new VM as JSON")
    var json = false

    var isUsed: Bool {
        remoteDisk != nil || fromManifest != nil || attachment.isUsed || keepIdentity || json
    }
}

/// What `vm create --remote-disk` and `vm storage` say about an attachment.
struct VPhoneRemoteDiskAttachmentOptions: ParsableArguments {
    @Option(help: ArgumentHelp("How long the guest's I/O waits for a lost NBD server before the disk fails (60-600)", valueName: "seconds"))
    var nbdTimeout: Int?
    @Option(help: ArgumentHelp(
        "Name of the volume and its write generation, such as <volume>/<generation>. The read cache is reused while it stays the same, whatever the URL. Never use one for two volumes, and change it whenever anything but this VM may have written the volume. Without it the cache starts empty at every start",
        valueName: "string",
    ))
    var diskEpoch: String?
    @Option(help: ArgumentHelp("Size cap of the read cache in the VM folder (default 4096)", valueName: "MB"))
    var diskCacheMb: Int?

    var isUsed: Bool {
        nbdTimeout != nil || diskEpoch != nil || diskCacheMb != nil
    }
}

extension VPhoneVirtualMachineCreateCommand {
    private func validateRemoteDisk() throws {
        let excluded = try [
            ("--template", template != nil),
            ("--no-template", noTemplate),
            ("--no-template-upgrade", noTemplateUpgrade),
            ("--iphone-source", iphoneSource != nil),
            ("--cloudos-source", cloudosSource != nil),
            ("--iphone-version", iphoneVersion != nil),
            ("--iphone-build", iphoneBuild != nil),
            ("--gpu-driver-bundle", gpuDriverBundle != nil),
            ("--ipsw-cache", ipswCache != nil),
            ("--device", device != nil),
            ("--ota-source", otaSource != nil),
            ("--ota-key", otaKey != nil),
            ("--disk-size", diskSize != nil),
            ("--preset", preset != nil),
            ("--krw", krw),
            ("--bootstrap", bootstrap != nil),
            ("--keep-artifacts", keepArtifacts),
            ("the slimming switches", !slimming.request.isEmpty),
        ].filter(\.1).map(\.0)
        guard excluded.isEmpty else {
            throw ValidationError("\(excluded.joined(separator: ", ")) cannot be used with --remote-disk: the guest on it is already installed.")
        }
        do {
            try remoteDiskMachine().validate()
        } catch let error as VPhoneRemoteDiskError {
            throw ValidationError(error.description)
        }
        _ = try network.map(VPhoneVirtualMachineConfigCommand.parseMode)
        _ = try unlockAtStartup.map { try VPhoneVirtualMachineConfigCommand.parseSwitch($0, option: "--unlock-at-startup") }
    }

    private func remoteDiskMachine() throws -> VPhoneRemoteDiskMachine {
        guard let disk = remote.remoteDisk, let manifest = remote.fromManifest, let timeout = remote.attachment.nbdTimeout else {
            throw ValidationError("A VM on a remote disk needs --remote-disk, --from-manifest and --nbd-timeout.")
        }
        return VPhoneRemoteDiskMachine(
            name: name,
            disk: disk,
            options: .init(
                reconnectTimeoutSeconds: timeout,
                epoch: remote.attachment.diskEpoch,
                cacheMegabytes: remote.attachment.diskCacheMb,
            ),
            manifestSource: URL(fileURLWithPath: (manifest as NSString).expandingTildeInPath),
            keepsIdentity: remote.keepIdentity,
        )
    }

    private func runRemoteDisk() throws {
        let library = lib.library
        let created = try VPhoneBundleOperations.createOnRemoteDisk(remoteDiskMachine(), in: library)
        let bundle: VPhoneBundle
        do {
            bundle = try VPhoneBundleOperations.updateConfig(
                bundleNamed: name,
                in: library,
                cpuCount: cpu,
                memoryMB: memory,
                networkMode: network.map(VPhoneVirtualMachineConfigCommand.parseMode),
                unlocksAtStartup: unlockAtStartup.map {
                    try VPhoneVirtualMachineConfigCommand.parseSwitch($0, option: "--unlock-at-startup")
                },
                hardwareBluetooth: hardwareBluetooth ? true : nil,
            )
        } catch {
            try? VPhoneBundleOperations.undoCreateOnRemoteDisk(named: name, in: library)
            throw error
        }
        if !created.missingRecords.isEmpty {
            fputs("warning: MachineState has no \(created.missingRecords.joined(separator: ", ")); "
                + "without the template's copy the memory balloon stays off and the guest's version is unknown\n", stderr)
        }
        VPhonePatchPresetStore.warnOnBluetoothMismatch(bundle)
        guard remote.json else {
            print("created \(bundle.name) on \(bundle.manifest.diskImage)")
            return
        }
        var report = VPhoneVirtualMachineStorageCommand.report(of: bundle)
        report["path"] = bundle.url.path
        report["cpu"] = bundle.manifest.cpuCount
        report["memory_mb"] = bundle.manifest.memorySize / (1024 * 1024)
        report["network"] = bundle.manifest.networkConfig.mode.rawValue
        report["unlock_at_startup"] = bundle.manifest.unlocksScreenAtStartup
        report["boot_rom"] = bundle.manifest.romImages?.avpBooter ?? ""
        report["sep_rom"] = bundle.manifest.romImages?.avpSEPBooter ?? ""
        report["device"] = bundle.manifest.guestDevice.productType
        report["identity_kept"] = remote.keepIdentity
        report["missing_records"] = created.missingRecords
        try VPhoneVirtualMachineStorageCommand.printJSON(report)
    }
}
