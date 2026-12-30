import Foundation
import Observation

/// What New Machine is set to, and what follows from it. The basic page, the
/// Advanced Options pages and Create read and edit this one object.
@Observable
final class VPhoneLaunchpadNewMachineForm {
    typealias Page = VPhoneLaunchpadNewMachineController.Page

    /// Half the host's cores, at least two.
    static let defaultCPU = max(2, ProcessInfo.processInfo.activeProcessorCount / 2)
    static let defaultMemoryMB = 8192
    static let defaultDiskSizeGB = 64
    static let defaultNetwork = "nat"

    let model: VPhoneLaunchpadModel

    var name = ""
    /// The Core Bundle picked here; nil follows the default version.
    var chosenVersion: String?
    /// The canonical library the machine is created in.
    var location = VPhoneLaunchpadMachineLocations.defaultRoot
    var catalog: VPhoneLaunchpadFirmwareCatalog?
    var catalogError: String?
    /// The names of the IPSWs already in an IPSW cache, to mark the releases
    /// that need no download.
    var downloaded: Set<String> = []
    /// The guest device's product type.
    var guest: String?
    var pairing: String?
    var usesCustomSources = false
    var iphoneSource = ""
    var customGuestProductType: String?
    var inspectedCustomSource: String?
    var cloudOSSource = ""
    /// Run the release on its own cloudOS, where the research board stands in
    /// for vphone600 and the kernelcache is mixed (`fw kernelcache`), as
    /// picked under Firmware; nil keeps the pairing's default
    /// (`defaultsToOwnCloudOS(restoredSystem:)`).
    var ownCloudOSChoice: Bool?
    var cpu = defaultCPU
    var memoryMB = defaultMemoryMB
    var diskSizeGB = defaultDiskSizeGB
    var network = defaultNetwork
    var patches = VPhoneLaunchpadPatchSelection()
    /// The Irisin bootstrap and its first packages, installed once the new
    /// machine has booted.
    var bootstrap = VPhoneLaunchpadBootstrapChoice()
    var patchCatalog: VPhoneLaunchpadPatchCatalog?
    var patchCatalogError: String?
    var keepArtifacts = false
    /// Clone the machine from a template, built first when there is none.
    var usesTemplate = true
    var slimming = VPhoneLaunchpadSlimming()
    /// The page the Advanced Options sheet shows: the one last shown.
    var page = Page.hardware
    var showsAdvanced = false

    init(model: VPhoneLaunchpadModel) {
        self.model = model
    }

    /// Fills in what the sheet opens with.
    func start() {
        if let version = bundleVersion, let known = Self.catalogs[version] {
            apply(known)
        }
        let root = model.machines.preferredRoot
        location = root
        name = suggestedName(in: root)
        #if DEBUG
            if VPhoneLaunchpadPreview.isActive {
                open(VPhoneLaunchpadPreview.newMachinePage)
                patches = VPhoneLaunchpadPreview.newMachinePatches
            }
        #endif
    }

    /// Opens the Advanced Options sheet on `target`; `.basic` closes it.
    func open(_ target: Page) {
        if target == .basic {
            showsAdvanced = false
        } else {
            page = target
            showsAdvanced = true
        }
    }

    // MARK: - Name and location

    var effectiveName: String {
        name.trimmingCharacters(in: .whitespaces)
    }

    var machine: VPhoneLaunchpadMachinePath {
        VPhoneLaunchpadMachinePath(libraryRoot: location, name: effectiveName)
    }

    private func isTaken(_ machine: VPhoneLaunchpadMachinePath) -> Bool {
        model.machines.machines.contains(where: { $0.path == machine })
            || model.machines.creations[machine] != nil
            || FileManager.default.fileExists(atPath: machine.url.path)
    }

    /// A fruit no machine in `root` is named after yet, at random, filled into
    /// the field when the sheet opens. Once all are taken, `<fruit>-2`, then
    /// `-3` and on.
    private func suggestedName(in root: String) -> String {
        let suffixes = [""] + (2 ... 99).map { "-\($0)" }
        for suffix in suffixes {
            let free = Self.fruits.map { $0 + suffix }.filter { !isTaken(VPhoneLaunchpadMachinePath(libraryRoot: root, name: $0)) }
            if let name = free.randomElement() {
                return name
            }
        }
        return "machine"
    }

    private static let fruits = [
        "Apple", "Apricot", "Avocado", "Banana", "Blackberry", "Blueberry", "Cherry", "Coconut",
        "Cranberry", "Date", "Durian", "Fig", "Grape", "Guava", "Kiwi", "Kumquat",
        "Lemon", "Lime", "Lychee", "Mango", "Melon", "Mulberry", "Nectarine", "Olive",
        "Orange", "Papaya", "Peach", "Pear", "Persimmon", "Pineapple", "Plum", "Pomegranate",
    ]

    var nameProblem: String? {
        if !VPhoneLaunchpadNames.isValidMachineName(effectiveName) {
            return String(localized: "Use letters, numbers, periods, hyphens, and underscores.")
        }
        if model.machines.machines.contains(where: { $0.path == machine }) || model.machines.creations[machine]?.isRunning == true {
            return String(localized: "A machine with this name already exists.")
        }
        if FileManager.default.fileExists(atPath: machine.url.path) {
            return String(localized: "A folder with this name already exists in this location.")
        }
        if !VPhoneLaunchpadMachineLocations.socketPathFits(root: location, name: effectiveName) {
            return String(localized: "The path is too long. Use a shorter name, or a location with a shorter path.")
        }
        return nil
    }

    /// Why the default location cannot hold the machine, or the template
    /// build, or nil.
    var storageProblem: String? {
        if let problem = VPhoneLaunchpadMachineLocations.problem(with: location) {
            return problem
        }
        // The template is built in a machine named like `template-1a2b3c4d`.
        guard usesTemplate, !VPhoneLaunchpadMachineLocations.socketPathFits(root: location, name: "template-00000000") else {
            return nil
        }
        return String(localized: "The path is too long. Use a location with a shorter path.")
    }

    /// What the creation takes, less the firmware that is already here. The size
    /// of the disk does not count: its image takes only what is written to it.
    private var neededGB: Int {
        let ownPairing = selectedPairing
        let customPairing = catalog?.guests.first { $0.productType == customGuestProductType }?.defaultPairing
        let space = (usesCustomSources ? customPairing : ownPairing)?.space ?? .older
        let build = patches.customisesRestoredSystem ? space.restoredSystemBuildGB : space.buildGB
        guard let sources else { return build + space.ipswGB + space.otaGB + space.cloudOSGB }
        // An OTA and the IPSW of its base device, in the cache's `ota` folder and beside it.
        let files = usesCustomSources ? [] : ownPairing?.ios.files ?? []
        let ipsws = files.filter { !$0.hasPrefix("ota/") }, otas = files.filter { $0.hasPrefix("ota/") }
        let hasIPSW = ipsws.isEmpty ? isLocal(sources.iphone) : ipsws.allSatisfy(downloaded.contains)
        let hasOTA = !otas.isEmpty && otas.allSatisfy(downloaded.contains)
        return build + (hasIPSW ? 0 : space.ipswGB) + (hasOTA ? 0 : space.otaGB) + (isLocal(sources.cloudOS) ? 0 : space.cloudOSGB)
    }

    /// Whether a source is a file on this Mac or is in the IPSW cache.
    private func isLocal(_ source: String) -> Bool {
        guard let url = URL(string: source), let scheme = url.scheme?.lowercased(), scheme.hasPrefix("http") else { return true }
        return downloaded.contains(VPhoneLaunchpadIPSW.cacheName(for: url)) || downloaded.contains(url.lastPathComponent)
    }

    /// Nil when the volume does not say.
    private var freeGB: Int? {
        // The values are those of a link's own volume, not of the one it leads to.
        let root = VPhoneLaunchpadHostSetup.existingAncestor(of: URL(fileURLWithPath: location, isDirectory: true))
            .resolvingSymlinksInPath()
        let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // Some external volumes report 0 for the first.
        let free = max(values?.volumeAvailableCapacityForImportantUsage ?? 0, Int64(values?.volumeAvailableCapacity ?? 0))
        return free > 0 ? Int(free / 1_000_000_000) : nil
    }

    /// What the machine needs and what there is, and whether that is too little.
    /// A clone shares what its template takes, so it is never short; nothing is
    /// said to be short before the catalog with the numbers is read.
    var space: (note: String, isShort: Bool) {
        let free = freeGB
        let isClone = usesTemplate && templateAvailable == true
        return (
            String(localized: "Needs about \(neededGB) GB; \(free ?? 0) GB free."),
            catalog != nil && !isClone && free.map { $0 < neededGB } ?? false,
        )
    }

    // MARK: - Core Bundle

    /// The version every step of the creation runs with, and the one the
    /// firmware and patch catalogs are read from.
    var bundleVersion: String? {
        let selectable = model.bundles.selectableVersions
        if let chosenVersion, selectable.contains(chosenVersion) {
            return chosenVersion
        }
        return model.bundles.defaultVersion ?? selectable.first
    }

    /// A new version clears what was read from the old one, so Create cannot
    /// use a pairing or a preset that version never offered.
    func chooseVersion(_ version: String) {
        guard version != bundleVersion else {
            return
        }
        chosenVersion = version
        catalog = nil
        catalogError = nil
        patchCatalog = nil
        patchCatalogError = nil
    }

    // MARK: - Firmware

    var selectedGuest: VPhoneLaunchpadFirmwareCatalog.Device? {
        catalog?.guests.first { $0.id == guest }
    }

    var selectedPairing: VPhoneLaunchpadFirmwareCatalog.Pairing? {
        selectedGuest?.pairings.first { $0.id == pairing }
    }

    /// The guest and the cloudOS firmware, as paths or URLs.
    var sources: (iphone: String, cloudOS: String)? {
        if usesCustomSources {
            let iphone = iphoneSource.trimmingCharacters(in: .whitespaces)
            let cloudOS = cloudOSSource.trimmingCharacters(in: .whitespaces)
            return iphone.isEmpty || cloudOS.isEmpty ? nil : (iphone, cloudOS)
        }
        return selectedPairing.map { ($0.ios.url, ownCloudOS?.url ?? $0.recommendedCloudOS.url) }
    }

    /// Whether the pairing gets its own cloudOS when none is picked: only
    /// for the Minimal preset on iOS 27 and later.
    var defaultsToOwnCloudOS: Bool {
        selectedPairing?.defaultsToOwnCloudOS(restoredSystem: patches.customisesRestoredSystem) ?? false
    }

    var usesOwnCloudOS: Bool {
        ownCloudOSChoice ?? defaultsToOwnCloudOS
    }

    /// The release's own cloudOS, when chosen and the pairing has one.
    var ownCloudOS: VPhoneLaunchpadFirmwareCatalog.Image? {
        usesOwnCloudOS && !usesCustomSources ? selectedPairing?.matchingCloudOS : nil
    }

    /// Whether `fw patch` rebuilds the kernelcache: on the release's own
    /// cloudOS, always for a watch, whose kexts no cloudOS kernelcache has, for
    /// a Vision Pro, whose cloudOS has the research board only, or when
    /// `libvmapplekrw` links its kext into the kernelcache.
    var rebuildsKernelcache: Bool {
        ownCloudOS != nil
            || !usesCustomSources && (selectedGuest?.isWatch == true || selectedGuest?.isVision == true)
            || (patchCatalog?.patch("kernel-exp-vmapplekrw_kext").map(patches.isOn) ?? patches.allowed.contains("kernel-exp-vmapplekrw_kext"))
    }

    /// Custom IPSWs carry the guest identity in their manifest or file name.
    var guestProductType: String? {
        usesCustomSources ? customGuestProductType : selectedGuest?.productType
    }

    /// The device a custom IPSW is for, by the catalog's name for it.
    var customGuestName: String? {
        customGuestProductType.map { type in
            catalog?.guests.first { $0.productType == type }?.name ?? type
        }
    }

    var requiresStandaloneRestore: Bool {
        VPhoneLaunchpadMachine.requiresStandaloneRestore(for: guestProductType)
    }

    /// Whether the pairing's iOS or iPadOS IPSW is downloaded, under the name
    /// `fw prepare` gives it or its own.
    func isDownloaded(_ pairing: VPhoneLaunchpadFirmwareCatalog.Pairing) -> Bool {
        // An OTA pairing needs the OTA and the IPSW it is restored over.
        if let files = pairing.ios.files {
            return !files.isEmpty && files.allSatisfy(downloaded.contains)
        }
        return isLocal(pairing.ios.url)
    }

    /// Select a guest device and its newest release.
    func choose(_ productType: String?) {
        let previous = guestProductType
        guest = productType
        pairing = selectedGuest?.defaultPairing?.id
        applyGuestDefaults(previousProductType: previous)
    }

    private func applyGuestDefaults(previousProductType: String?) {
        let previousPreset = VPhoneLaunchpadPatchSelection.defaultPreset(forDevice: previousProductType)
        let nextPreset = VPhoneLaunchpadPatchSelection.defaultPreset(forDevice: guestProductType)
        let hadOwnPreset = previousPreset != VPhoneLaunchpadPatchSelection.defaultPreset
        let hasOwnPreset = nextPreset != VPhoneLaunchpadPatchSelection.defaultPreset
        // Preserve custom iPhone/iPad patch and template settings when
        // switching between guests that share the iOS creation workflow.
        guard hadOwnPreset != hasOwnPreset
            || hasOwnPreset && previousProductType != guestProductType else { return }
        patches = VPhoneLaunchpadPatchSelection()
        patches.preset = VPhoneLaunchpadPatchSelection.defaultPreset(forDevice: guestProductType)
        usesTemplate = hasOwnPreset ? false : templateAvailable ?? true
        slimming = VPhoneLaunchpadSlimming()
        if hasOwnPreset {
            slimming.slim = false
        }
        reloadPatches()
    }

    // MARK: - Template and slimming

    /// Whether a current template was built from the chosen device, release
    /// and cloudOS; nil for custom IPSWs and until the template list is read.
    var templateAvailable: Bool? {
        guard !usesCustomSources, let guest, let pairing = selectedPairing, let templates = model.machines.templates else {
            return nil
        }
        let cloudOS = ownCloudOS ?? pairing.recommendedCloudOS
        let others = catalog?.guests.flatMap(\.pairings).flatMap(\.cloudOSImages) ?? []
        return templates.contains {
            !$0.stale && $0.key.device == guest && $0.key.iOSBuild == pairing.build && $0.isBuilt(on: cloudOS, notOn: others)
        }
    }

    var warnsAboutServiceTrimming: Bool {
        slimming.slim && slimming.trimsServices
            && VPhoneLaunchpadSlimming.warnsAboutServiceTrimming(iphoneSource: sources?.iphone ?? "")
    }

    /// The bootstrap the toggles ask for, as the preset and the device allow it.
    var installsBootstrap: (bootstrap: Bool, packages: Bool) {
        bootstrap.resolved(presetAllows: !patches.customisesRestoredSystem, device: guestProductType)
    }

    // MARK: - Following a choice

    // The controller calls these once a value has changed.

    /// A cloudOS picked under Firmware is for that release and preset; the
    /// next one starts from its own default.
    func forgetCloudOSChoice() {
        ownCloudOSChoice = nil
    }

    /// Off when there is no template to clone; it can still be turned on to
    /// build one.
    func followTemplateAvailability() {
        if let templateAvailable, !requiresStandaloneRestore, !patches.customisesRestoredSystem {
            usesTemplate = templateAvailable
        }
    }

    /// The Minimal preset is restored on its own and not slimmed.
    func followRestoredSystem() {
        guard !requiresStandaloneRestore else { return }
        if patches.customisesRestoredSystem {
            usesTemplate = false
            slimming.slim = false
        } else {
            usesTemplate = templateAvailable ?? true
            slimming = VPhoneLaunchpadSlimming()
        }
    }

    /// The guest is now the custom IPSW's, or the catalog's again.
    func followSourceKind() {
        applyGuestDefaults(previousProductType: usesCustomSources ? selectedGuest?.productType : customGuestProductType)
    }

    // MARK: - Summary

    /// A setting on an advanced page that stops Create, and that page. The
    /// basic page names it under Advanced Options, which opens on it.
    var advancedProblem: (page: Page, text: String)? {
        if let problem = storageProblem {
            return (.storage, problem)
        }
        if let problem = slimming.problem {
            return (.slimming, problem)
        }
        return nil
    }

    var canCreate: Bool {
        nameProblem == nil && advancedProblem == nil && sources != nil && bundleVersion != nil
            && (!usesCustomSources || inspectedCustomSource == iphoneSource)
    }

    var advancedSummary: String {
        let networkTitle = VPhoneLaunchpadNewMachineAdvancedView.networkModes.first { $0.tag == network }?.title ?? network
        return String(localized: "\(cpu) cores, \(memoryMB / 1024) GB memory, \(diskSizeGB) GB disk, \(networkTitle)")
    }

    /// Said where the firmware is chosen: `fw kernelcache` fetches the kmutil
    /// of the kernelcache's macOS once, unless this Mac has the same.
    var kernelcacheNote: String? {
        rebuildsKernelcache
            ? String(localized: "The kernelcache is rebuilt for this firmware. The first time, this can download about 1 GB more.")
            : nil
    }

    /// The advanced settings that differ from what the sheet opened with.
    var changedCount: Int {
        let defaultSlimming = VPhoneLaunchpadSlimming()
        return [
            cpu != Self.defaultCPU,
            memoryMB != Self.defaultMemoryMB,
            diskSizeGB != Self.defaultDiskSizeGB,
            // Off is the default when no template exists to clone.
            usesTemplate != (templateAvailable ?? true),
            slimming != defaultSlimming,
            chosenVersion != nil && bundleVersion != model.bundles.defaultVersion,
            usesCustomSources,
            !usesCustomSources && selectedPairing?.matchingCloudOS != nil && usesOwnCloudOS != defaultsToOwnCloudOS,
            patches != VPhoneLaunchpadPatchSelection(),
            installsBootstrap.bootstrap,
            network != Self.defaultNetwork,
            !usesTemplate && keepArtifacts,
        ].count(where: \.self)
    }

    // MARK: - Create

    /// Starts the pipeline and returns the machine it makes, or nil while a
    /// choice is missing.
    func create() -> VPhoneLaunchpadMachinePath? {
        guard let sources, let bundleVersion else {
            return nil
        }
        let options = VPhoneLaunchpadCreationPipeline.Options(
            name: effectiveName,
            libraryRoot: location,
            bundleVersion: bundleVersion,
            iphoneSource: sources.iphone,
            cloudOSSource: sources.cloudOS,
            // An iPad IPSW often covers two sizes; name the one chosen.
            // Apple TV and HomePod are named too, so the restore tree identifies them.
            device: guestProductType,
            cpuCount: cpu,
            memoryMB: memoryMB,
            diskSizeGB: diskSizeGB,
            network: network,
            patches: patches,
            guestPatches: patchCatalog?.guestOverrides(patches) ?? [],
            keepArtifacts: keepArtifacts,
            usesTemplate: usesTemplate,
            slimming: slimming,
            installsBootstrap: installsBootstrap.bootstrap,
            installsBootstrapPackages: installsBootstrap.packages,
            bootstrapLayout: VPhoneLaunchpadBootstrapChoice.layout(device: guestProductType),
        )
        let pipeline = model.machines.create(options)
        model.machines.selection = [pipeline.machine]
        return pipeline.machine
    }
}

// MARK: - Firmware catalog

extension VPhoneLaunchpadNewMachineForm {
    /// Each Core Bundle version's catalog, read once per session, so the
    /// sheet opens on the same rows it shows after loading.
    private static var catalogs: [String: VPhoneLaunchpadFirmwareCatalog] = [:]

    /// The default version's catalog, read once per session.
    static func catalog(_ model: VPhoneLaunchpadModel) async -> VPhoneLaunchpadFirmwareCatalog? {
        await prefetchCatalog(model)
        return model.bundles.defaultVersion.flatMap { catalogs[$0] }
    }

    /// Reads the default version's catalog ahead of the sheet.
    static func prefetchCatalog(_ model: VPhoneLaunchpadModel) async {
        guard let version = model.bundles.defaultVersion, catalogs[version] == nil,
              let commandLine = model.bundles.commandLine(version: version),
              let catalog = try? await fetchCatalog(commandLine)
        else {
            return
        }
        catalogs[version] = catalog
    }

    private struct CatalogFailure: LocalizedError {
        var errorDescription: String?
    }

    private static func fetchCatalog(_ commandLine: VPhoneLaunchpadCommandLine) async throws -> VPhoneLaunchpadFirmwareCatalog {
        let result = try await commandLine.run(["fw", "catalog", "--json"], recordInHistory: false)
        guard result.succeeded, let data = result.jsonData else {
            throw CatalogFailure(errorDescription: result.tail)
        }
        return try JSONDecoder().decode(VPhoneLaunchpadFirmwareCatalog.self, from: data)
    }

    func loadCatalog() async {
        #if DEBUG
            if VPhoneLaunchpadPreview.isActive {
                catalog = VPhoneLaunchpadPreview.catalog
                choose(catalog?.guests.first?.id)
                return
            }
        #endif
        guard let version = bundleVersion, let commandLine = model.bundles.commandLine(version: version) else {
            return
        }
        if let known = Self.catalogs[version] {
            apply(known)
            return
        }
        do {
            let catalog = try await Self.fetchCatalog(commandLine)
            Self.catalogs[version] = catalog
            // Another version may have been chosen meanwhile.
            if version == bundleVersion {
                apply(catalog)
            }
        } catch {
            if version == bundleVersion {
                catalogError = error.localizedDescription
            }
        }
    }

    /// The guest and pairing chosen under the previous version stay when
    /// this one offers them too.
    private func apply(_ catalog: VPhoneLaunchpadFirmwareCatalog) {
        self.catalog = catalog
        catalogError = nil
        if !catalog.guests.contains(where: { $0.id == guest }) {
            choose(catalog.guests.first?.id)
        } else if selectedGuest?.pairings.contains(where: { $0.id == pairing }) != true {
            pairing = selectedGuest?.defaultPairing?.id
        }
    }

    func loadDownloaded() async {
        guard let scan = try? await VPhoneLaunchpadIPSWCache.scan(libraryRoots: model.machines.roots, machineFolders: []) else {
            return
        }
        var names = Set(scan.ipsws.filter { !$0.isDownloading }.map(\.name))
        // OTAs are in each cache's `ota` folder, under the names pairings list.
        for directory in scan.cacheDirectories {
            let ota = directory.appendingPathComponent("ota", isDirectory: true)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: ota.path)) ?? []
                where !name.hasPrefix(".") && name.lowercased().hasSuffix(".aea")
            {
                names.insert("ota/\(name)")
            }
        }
        downloaded = names
    }

    /// Reads which guest the custom IPSW is for. Create waits for it.
    func inspectCustomSource() async {
        let source = iphoneSource
        let type = await Task.detached {
            VPhoneLaunchpadIPSW.productType(forSource: source)
        }.value
        guard !Task.isCancelled, usesCustomSources, source == iphoneSource else { return }
        let previous = customGuestProductType
        customGuestProductType = type
        applyGuestDefaults(previousProductType: previous)
        inspectedCustomSource = source
    }
}

// MARK: - Patches

extension VPhoneLaunchpadNewMachineForm {
    /// Takes another preset or an edited choice, and reads the catalog
    /// against it.
    func choosePatches(_ selection: VPhoneLaunchpadPatchSelection) {
        patches = selection
        reloadPatches()
    }

    private func reloadPatches() {
        Task { await loadPatchCatalog() }
    }

    /// Read again whenever the preset or the version changes: `inPreset`, which
    /// the note and the editor read the checkmarks against, is reported per
    /// preset, and each version declares its own patches.
    func loadPatchCatalog() async {
        let version = bundleVersion
        let requested = patches.presetArgument
        do {
            let catalog = try await VPhoneLaunchpadPatchCatalog.read(
                using: version.flatMap(model.bundles.commandLine(version:)),
                machine: nil,
                preset: requested,
            )
            // A second switch may have overtaken this read.
            guard requested == patches.presetArgument, version == bundleVersion else {
                return
            }
            patches.adoptFile(from: catalog)
            // Overrides naming a patch this version does not declare are dropped.
            patches.normalize(against: catalog)
            patchCatalog = catalog
            patchCatalogError = nil
        } catch {
            guard requested == patches.presetArgument, version == bundleVersion else {
                return
            }
            // A preset file the bundle cannot read: back to the device's
            // preset, saying why.
            if patches.presetFile != nil {
                patches = VPhoneLaunchpadPatchSelection(preset: VPhoneLaunchpadPatchSelection.defaultPreset(forDevice: guestProductType))
                await loadPatchCatalog()
                patchCatalogError = VPhoneLaunchpadError.message(for: error)
                return
            }
            // The first read after a version change: that version may not
            // have the chosen preset, so fall back to the default one.
            if patchCatalog == nil, requested != VPhoneLaunchpadPatchSelection.defaultPreset {
                patches = VPhoneLaunchpadPatchSelection()
                await loadPatchCatalog()
                return
            }
            patchCatalogError = VPhoneLaunchpadError.message(for: error)
        }
    }
}
