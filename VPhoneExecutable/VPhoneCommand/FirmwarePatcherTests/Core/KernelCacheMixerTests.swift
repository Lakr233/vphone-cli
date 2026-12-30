@testable import FirmwarePatcher
import Foundation
import Testing
import VPhoneArchiveKit
import VPhoneCoreKit
import VPhonePatchKit

/// The shipped kernelcache recipes, and the steps of the mix that need no
/// root, kmutil or ipsw.
@Suite("Kernelcache mix")
struct KernelCacheMixerTests {
    @Test("Root refuses an external patch set before loading its code")
    func externalSetPrivilege() throws {
        let preset = VPhonePatchPreset(identifier: "external", title: "External", patchSets: [
            .external(identifier: "test", path: "/does-not-exist.vphonepatchset"),
        ])
        #expect(throws: PatcherError.self) {
            try FirmwarePipeline.validateExecutionPrivilege(preset: preset, effectiveUID: 0)
        }
        try FirmwarePipeline.validateExecutionPrivilege(preset: preset, effectiveUID: 501)
    }

    @Test("Firmware snapshot excludes disks and untrusted tools, and publication replaces links")
    func confinedFirmwareSnapshot() throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let path = realpath(temporary.path, nil) else { throw POSIXError(.ENOENT) }
        let base = URL(fileURLWithPath: String(cString: path))
        free(path)
        defer { try? FileManager.default.removeItem(at: base) }
        let vm = base.appending(path: "vm")
        let restore = vm.appending(path: "Test_Restore")
        try FileManager.default.createDirectory(at: restore.appending(path: ".tools"), withIntermediateDirectories: true)
        try Data("untrusted".utf8).write(to: restore.appending(path: ".tools/tool"))
        try Data("disk".utf8).write(to: vm.appending(path: "Disk.img"))
        let component = restore.appending(path: "component")
        try Data("original".utf8).write(to: component)
        let work = try FirmwarePatchWorkspace(machine: vm, workParent: base.path)
        defer { try? work.remove() }
        #expect(!FileManager.default.fileExists(atPath: work.machine.appending(path: "Disk.img").path))
        #expect(!FileManager.default.fileExists(atPath: work.machine.appending(path: "Test_Restore/.tools").path))
        let outside = base.appending(path: "outside")
        try Data("outside".utf8).write(to: outside)
        try FileManager.default.removeItem(at: component)
        try FileManager.default.createSymbolicLink(at: component, withDestinationURL: outside)
        try Data("patched".utf8).write(to: work.machine.appending(path: "Test_Restore/component"))
        try work.publish()
        #expect(try String(contentsOf: component, encoding: .utf8) == "patched")
        #expect(try String(contentsOf: outside, encoding: .utf8) == "outside")
        let mixer = KernelCacheMixer(recipes: Self.recipes, cacheDirectory: base)
        let cached = base.appending(path: "cached.im4p")
        try Data("cache".utf8).write(to: cached)
        #expect(try mixer.cachedMix(at: cached) == Data("cache".utf8))
        try FileManager.default.removeItem(at: cached)
        try FileManager.default.createSymbolicLink(at: cached, withDestinationURL: outside)
        #expect(throws: (any Error).self) { try mixer.cachedMix(at: cached) }
        try FileManager.default.removeItem(at: component)
        try FileManager.default.createSymbolicLink(at: component, withDestinationURL: outside)
        #expect(throws: (any Error).self) { try FirmwarePatchWorkspace(machine: vm, workParent: base.path) }
    }

    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    static let recipes = KernelCacheRecipes(
        root: repoRoot.appending(path: "VPhoneExecutable/VPhoneVirtualization/Resources/kernelcache_recipes"),
    )

    // MARK: - Recipes

    @Test("Every recipe has its map, its bundle list and its donor")
    func recipesAreComplete() throws {
        let bases = try Self.recipes.bases()
        #expect(bases.map(\.id) == [
            "18.1_22B83", "18.2.1_22C161", "18.3.1_22D72", "18.5_22F76", "18.6_22G86", "18.7.2_22H124", "18.7_22H20",
            "26.4_23E246", "26.5_23F77", "26.6_23G71", "26.7_23H20", "27.2_24B119", "homepod_26.5_23L471", "watch_26.4_23T240",
            "watch_27.2_24S116",
        ])
        for base in bases {
            #expect(FileManager.default.fileExists(atPath: base.symbolsURL.path), "\(base.id)")
            let identifiers = try base.kextIdentifiers()
            #expect(identifiers.count > 100, "\(base.id)")
            #expect(Set(identifiers).count == identifiers.count, "\(base.id)")
            #expect(base.builderLayout == (base.productVersion.hasPrefix("18.") ? .kernelFirst : .kernelLast), "\(base.id)")
            #expect(base.kextSources.contains("base"), "\(base.id)")
            for id in base.donors {
                let donor = try Self.recipes.donor(id: id)
                #expect(donor.symbolsURL.map { FileManager.default.fileExists(atPath: $0.path) } == true)
                #expect(donor.cloudOSSource.map { URL(string: $0)?.scheme == "https" } ?? true)
            }
        }
    }

    @Test("A watch links its own kext set against the kernel the iPhone recipe uses")
    func recipeFollowsGuest() throws {
        let watch = try #require(try Self.recipes.bases().first { $0.guest == "watch" })
        let shared = try Self.recipes.bases().filter { $0.kernel.matches(sha: watch.kernel.sha256) }
        #expect(Set(shared.map(\.id)) == ["26.4_23E246", "watch_26.4_23T240"])
        #expect(watch.kextSources == ["watch7c_26.4_23T240", "base", "vphone600_26.4_23E5207q"])
        #expect(try Self.recipes.donor(id: "watch7c_26.4_23T240").cloudOSSource?.contains("_23T240_") == true)
    }

    @Test("watchOS 27.2 links its kexts against the cloudOS 27.2 kernel of the iPhone recipe")
    func watch272Recipe() throws {
        let watch = try #require(try Self.recipes.bases().first { $0.id == "watch_27.2_24S116" })
        #expect(watch.guest == "watch")
        let shared = try Self.recipes.bases().filter { $0.kernel.matches(sha: watch.kernel.sha256) }
        #expect(Set(shared.map(\.id)) == ["27.2_24B119", "watch_27.2_24S116"])
        #expect(watch.kextSources == ["watch7c_27.2_24S116", "base", "vphone600_26.4_23E5207q"])
        #expect(try Self.recipes.donor(id: "watch7c_27.2_24S116").cloudOSSource?.contains("_24S116_") == true)
        let identifiers = try watch.kextIdentifiers()
        #expect(!identifiers.contains("com.apple.filesystems.hfs.kext"))
        #expect(identifiers.contains("com.apple.security.Image4"))
    }

    @Test("A HomePod links its own kexts against the 26.5 research kernel, with the security-monitor kexts of the base and the virtual machine's gPTP")
    func homePodRecipe() throws {
        let homePod = try #require(try Self.recipes.bases().first { $0.guest == "homePod" })
        let shared = try Self.recipes.bases().filter { $0.kernel.matches(sha: homePod.kernel.sha256) }
        #expect(Set(shared.map(\.id)) == ["26.5_23F77", "homepod_26.5_23L471"])
        #expect(homePod.kextSources == ["b520_26.5_23L471", "base", "vphone600_26.4_23E5207q"])
        #expect(try homePod.pinnedSources() == [
            "com.apple.driver.AppleMobileFileIntegrity": 1, "com.apple.kec.corecrypto": 1, "com.apple.security.AppleImage4": 1,
            "com.apple.iokit.IOTimeSyncFamily": 1, "com.apple.plugin.IOgPTPPlugin": 2,
        ])
        #expect(try Self.recipes.donor(id: "b520_26.5_23L471").cloudOSSource?.contains("_23L471_") == true)
        #expect(try Self.recipes.donor(id: "b520_26.5_23L471").kernel.file == "kernelcache.release.b520")
        for base in try Self.recipes.bases() {
            // A pin outside the bundle list would be ignored, so mix refuses it.
            #expect(try Set(base.pinnedSources().keys).isSubset(of: base.kextIdentifiers()), "\(base.id)")
        }
    }

    @Test("iOS 18 bases link kernel-first against the kexts of the cloudOS 26.1 vphone600 kernelcache")
    func iOS18Recipes() throws {
        let bases = try Self.recipes.bases().filter { $0.productVersion.hasPrefix("18.") }
        #expect(bases.count == 7)
        for base in bases {
            #expect(base.donors == ["vphone600_26.1_23B78"], "\(base.id)")
            #expect(base.guest == nil, "\(base.id)")
        }
        let donor = try Self.recipes.donor(id: "vphone600_26.1_23B78")
        #expect(donor.cloudOSSource?.hasPrefix("https://updates.cdn-apple.com/private-cloud-compute/") == true)
    }

    @Test("A base is linked by the kmutil its kernelcache names, from this Mac or a known macOS release")
    func toolchainSelection() throws {
        let payload = Data(repeating: 0, count: 32) + Data("<key>_PrelinkKCID</key><string>KernelManagement_host-463.100.7</string>".utf8)
        #expect(try KernelCollectionToolchain.builderVersion(of: payload) == "463.100.7")
        #expect(throws: PatcherError.self) { try KernelCollectionToolchain.builderVersion(of: Data("no id".utf8)) }
        #expect(KernelCollectionToolchain.kmutilVersion(of: Data("x(KernelManagement_executables-514.40.8)".utf8)) == "514.40.8")

        guard case .host = KernelCollectionToolchain.source(for: "1.2.3", hostVersion: "1.2.3") else {
            Issue.record("this Mac's kmutil is used when it is the version")
            return
        }
        guard case let .release(release) = KernelCollectionToolchain.source(for: "463.100.7", hostVersion: "514.40.8") else {
            Issue.record("a known version comes from its macOS release")
            return
        }
        #expect(release.macOS == "15.6.1" && release.layout == .kernelFirst)
        #expect(KernelCollectionToolchain.source(for: "0.0.1", hostVersion: "514.40.8") == nil)
        // Every release links in the layout its macOS version gives.
        #expect(KernelCollectionToolchain.releases.filter { $0.layout == .kernelFirst }.map(\.macOS) == ["15.1", "15.6.1", "26.1", "26.2"])
        #expect(Set(KernelCollectionToolchain.releases.map(\.kernelManagement)).count == KernelCollectionToolchain.releases.count)
        #expect(KernelCollectionBuilder.layout(forMacOS: "15.6.1") == .kernelFirst)
        #expect(KernelCollectionBuilder.layout(forMacOS: "26.4") == .kernelLast)
    }

    @Test("The kmutil of a macOS 27 Mac is thinned to its plain arm64e slice")
    func arm64eSlice() throws {
        let binary = try Data(contentsOf: URL(fileURLWithPath: "/usr/bin/kmutil"))
        let slice = try KernelCollectionToolchain.arm64eSlice(of: binary)
        #expect(slice.le32(0) == 0xFEED_FACF && slice.le32(4) == 0x0100_000C && slice.le32(8) & 0xFF == 2)
        #expect(KernelCollectionToolchain.kmutilVersion(of: slice) == KernelCollectionToolchain.hostKmutilVersion)
    }

    @Test("X1-only hosts fall back to dyld_shared_cache_arm64e_x1 and extract arm64e.x1 slices")
    func arm64eX1ToolchainSupport() throws {
        let dir = "/System/Volumes/Preboot/Cryptexes/OS/System/Library/dyld"
        let standard = try KernelCollectionToolchain.hostSharedCacheSelection(directories: [dir]) {
            $0 == "\(dir)/dyld_shared_cache_arm64e" || $0 == "\(dir)/dyld_shared_cache_arm64e_x1"
        }
        #expect(standard.subtype == .arm64e && standard.url.lastPathComponent == "dyld_shared_cache_arm64e")

        let x1Only = try KernelCollectionToolchain.hostSharedCacheSelection(directories: [dir]) {
            $0 == "\(dir)/dyld_shared_cache_arm64e_x1"
        }
        #expect(x1Only.subtype == .arm64eX1 && x1Only.url.lastPathComponent == "dyld_shared_cache_arm64e_x1")
        #expect(throws: PatcherError.self) {
            _ = try KernelCollectionToolchain.hostSharedCacheSelection(directories: [dir]) { _ in false }
        }

        func machO(subtype: UInt32) -> Data {
            var data = Data()
            for word in [UInt32(0xFEED_FACF), 0x0100_000C, 0x8000_0000 | subtype, 2, 0, 0, 0, 0] {
                withUnsafeBytes(of: word.littleEndian) { data.append(contentsOf: $0) }
            }
            return data
        }
        func be32(_ word: UInt32) -> Data {
            withUnsafeBytes(of: word.bigEndian) { Data($0) }
        }
        let e = machO(subtype: 2)
        let x1 = machO(subtype: 12)
        var fat = be32(0xCAFE_BABE) + be32(2)
        fat += be32(0x0100_000C) + be32(0x8000_0002) + be32(64) + be32(UInt32(e.count)) + be32(2)
        fat += be32(0x0100_000C) + be32(0x8000_000C) + be32(96) + be32(UInt32(x1.count)) + be32(2)
        fat += Data(repeating: 0, count: 64 - fat.count) + e + x1

        #expect(try KernelCollectionToolchain.slice(of: fat, subtype: .arm64e) == e)
        #expect(try KernelCollectionToolchain.slice(of: fat, subtype: .arm64eX1) == x1)
        #expect(try KernelCollectionToolchain.slice(of: x1, subtype: .arm64eX1) == x1)
        #expect(throws: PatcherError.self) { _ = try KernelCollectionToolchain.slice(of: e, subtype: .arm64eX1) }

        #expect(A64.isTerminator(0x5500_001F)) // retaasppc #0
        #expect(A64.isTerminator(0x5520_00DF)) // retabsppc #-0x18
        #expect(A64.isTerminator(0xD65F_0BF0)) // retaasppcr x16
        #expect(A64.isTerminator(0xD65F_0FF0)) // retabsppcr x16
    }

    @Test("This Mac's kernel collection builder comes out of its dyld cache as a dylib of its own")
    func builderExtraction() throws {
        let cache = try KernelCollectionToolchain.hostSharedCache()
        let output = FileManager.default.temporaryDirectory.appending(path: "kcb-\(UUID().uuidString).dylib")
        defer { try? FileManager.default.removeItem(at: output) }
        let extractor = try DyldCacheDylibExtractor.extract(cache: cache, path: KernelCollectionToolchain.builderPath, to: output)
        let data = try Data(contentsOf: output)
        #expect(data.le32(0) == 0xFEED_FACF && data.le32(12) == 6) // MH_DYLIB
        #expect(data.le32(24) & DyldCacheDylibExtractor.inCacheFlag == 0)
        var commands: [UInt32] = []
        var offset = 32
        for _ in 0 ..< Int(data.le32(16)) {
            commands.append(data.le32(offset))
            offset += Int(data.le32(offset + 4))
        }
        #expect(commands.contains(0x8000_0034)) // LC_DYLD_CHAINED_FIXUPS
        #expect(!commands.contains(0x1E)) // no split-seg info is claimed
        #expect(extractor.statistics["fixups", default: 0] > 0)
    }

    @Test("kmutil writes the collection beside the volume")
    func kmutilArguments() {
        let arguments = KernelCollectionBuilder.kmutilArguments(volume: "/tmp/x/bbb", kernel: "/tmp/x/bbb/k", identifiers: ["a", "b"])
        #expect(arguments.suffix(2) == ["-B", "/../bbb.kc"])
        #expect(arguments.contains("-R") && arguments.filter { $0 == "-b" }.count == 2)
    }

    @Test("A kernelcache is matched by the SHA-256 of its container or of its payload, and nothing else")
    func matchesByHash() throws {
        let base = try #require(try Self.recipes.bases().first)
        let mixer = KernelCacheMixer(recipes: Self.recipes, verbose: false)
        let input = KernelCacheMixer.Input(kernelcache: Data("not a kernelcache".utf8), guest: "iPhone", restoreTree: URL(fileURLWithPath: "/"))
        #expect(throws: PatcherError.self) { try mixer.base(for: input) }
        #expect(base.kernel.matches(sha: base.kernel.sha256))
        #expect(base.kernel.matches(sha: base.kernel.decompressedSHA256))
        #expect(!base.kernel.matches(sha: String(repeating: "0", count: 64)))
    }

    @Test("A mix is keyed by its recipe alone, which the root link can compute without ipsw")
    func cacheKeyFollowsRecipe() throws {
        let bases = try Self.recipes.bases()
        let mixer = KernelCacheMixer(recipes: Self.recipes, verbose: false)
        let keys = try bases.map { try mixer.cacheKey(base: $0, donors: $0.donors.map { try Self.recipes.donor(id: $0) }) }
        #expect(Set(keys).count == bases.count)
        let first = try #require(bases.first)
        let firstDonors = try first.donors.map { try Self.recipes.donor(id: $0) }
        #expect(try mixer.cacheKey(base: first, donors: firstDonors) == keys.first)
        // Passing an empty extraKexts array yields the exact same cache key.
        #expect(try mixer.cacheKey(base: first, donors: firstDonors, extraKexts: []) == keys.first)
    }

    @Test("Extra kexts perturb the mix cache key by bundle identifier, Info.plist, and Mach-O bytes")
    func extraKextCacheKeyAndNativeRecipes() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        func makeKext(name: String, id: String, execBytes: Data) throws -> URL {
            let kext = root.appending(path: "\(name).kext")
            let macos = kext.appending(path: "Contents/MacOS")
            try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
            let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundleExecutable": name]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: kext.appending(path: "Contents/Info.plist"))
            try execBytes.write(to: macos.appending(path: name))
            return kext
        }

        let kextA = try makeKext(name: "libvmapplekrw", id: VMAppleKRWAnchorStamper.bundleIdentifier, execBytes: Data("v1".utf8))
        let parsedA = try KernelCacheMixer.parseExtraKexts([kextA])

        let base = try #require(try Self.recipes.bases().first)
        let donors = try base.donors.map { try Self.recipes.donor(id: $0) }
        let mixer = KernelCacheMixer(recipes: Self.recipes, verbose: false)

        let plainKey = try mixer.cacheKey(base: base, donors: donors)
        let keyA = try mixer.cacheKey(base: base, donors: donors, extraKexts: parsedA)
        #expect(keyA != plainKey)

        // Mutating the Mach-O executable invalidates the cache key.
        try Data("v2".utf8).write(to: kextA.appending(path: "Contents/MacOS/libvmapplekrw"))
        let parsedB = try KernelCacheMixer.parseExtraKexts([kextA])
        let keyB = try mixer.cacheKey(base: base, donors: donors, extraKexts: parsedB)
        #expect(keyB != keyA)

        // Every donor map ships the base-class vtable symbols needed so
        // KDKBaseVTableSymbols.augmentKnown applies identical virtual-method
        // corrections to donor KDKs as to the base KDK during extra-kext mixes.
        let map = root.appending(path: "donor-symbols.json")
        let allDonorIDs = try Set(Self.recipes.bases().flatMap(\.donors)).sorted()
        for donorID in allDonorIDs {
            let donor = try Self.recipes.donor(id: donorID)
            try VPhoneArchiveWriter.decompress(#require(donor.symbolsURL), to: map)
            let names = try Set(KDKLinkSymbols.loadKnown(Data(contentsOf: map)).values.joined())
            try FileManager.default.removeItem(at: map)
            for vtable in [
                "__ZTV15OSMetaClassBase", "__ZTV11OSMetaClass", "__ZTV8OSObject",
                "__ZTV15IORegistryEntry", "__ZTV9IOService", "__ZTV12IOUserClient",
            ] {
                #expect(names.contains(vtable), "\(donor.id): \(vtable)")
            }
        }
    }

    @Test("Every vphone600 kernelcache a VM boots has a recipe to link a kext into")
    func nativeKernels() throws {
        // A VM boots the research kernelcache; the release one is a donor or
        // describes the same kernel to the host.
        let booted = try Self.recipes.injectableKernels()
        let released = try Self.recipes.nativeKernels().filter { $0.kernel.file == "kernelcache.release.vphone600" }
        #expect(booted.map(\.id).sorted() == [
            "vphone600_26.1_23B78_research", "vphone600_26.2_23C55_research",
            "vphone600_26.3_23D129_research", "vphone600_26.4_23E5207q_research",
        ])
        #expect(Set(booted.compactMap(\.cloudOSSource)) == Set(released.compactMap(\.cloudOSSource)))
        let map = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: map) }
        for recipe in booted {
            try VPhoneArchiveWriter.decompress(#require(recipe.symbolsURL), to: map)
            let names = try Set(KDKLinkSymbols.loadKnown(Data(contentsOf: map)).values.joined())
            try FileManager.default.removeItem(at: map)
            // What the kext links against besides virtual functions.
            for name in ["_copyin", "_copyout", "_IOLog", "__ZTV12IOUserClient", "__ZTV9IOService"] {
                #expect(names.contains(name), "\(recipe.id): \(name)")
            }
        }
    }

    @Test("The volume path takes the length of the build root the base records")
    func buildRootLength() throws {
        let root = "/AppleInternal/Library/BuildRoots/4~X/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS26.6.Internal.sdk"
        let prelink = "<dict><key>_CodelessKextBundlePath</key><string>\(root)/System/Library/Extensions/A.kext</string></dict>"
        #expect(try KernelCacheMixer.buildRootLength(of: Data(repeating: 0, count: 64) + Data(prelink.utf8)) == root.count)
        #expect(throws: PatcherError.self) { try KernelCacheMixer.buildRootLength(of: Data("no prelink info".utf8)) }
    }

    @Test("macOS 26.4 is the first builder that links kernel-last")
    func builderLayout() {
        func layout(_ major: Int, _ minor: Int) -> KernelCacheBase.BuilderLayout {
            KernelCollectionBuilder.layout(forMacOS: OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0))
        }
        #expect(layout(15, 6) == .kernelFirst)
        #expect(layout(26, 3) == .kernelFirst)
        #expect(layout(26, 4) == .kernelLast)
        #expect(layout(27, 0) == .kernelLast)
    }

    // MARK: - KDK

    /// A KDK with one kext per identifier, `<name>.kext/Info.plist` and an executable.
    static func kdk(at url: URL, kexts: [String: String]) throws {
        let extensions = url.appending(path: "System/Library/Extensions")
        for (identifier, path) in kexts {
            let bundle = extensions.appending(path: path)
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            let name = (path as NSString).lastPathComponent.replacingOccurrences(of: ".kext", with: "")
            let plist: [String: Any] = ["CFBundleIdentifier": identifier, "CFBundleExecutable": name]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                .write(to: bundle.appending(path: "Info.plist"))
            try Data(identifier.utf8).write(to: bundle.appending(path: name))
        }
        let coreServices = url.appending(path: "System/Library/CoreServices")
        try FileManager.default.createDirectory(at: coreServices, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["ProductVersion": "26.6", "ProductBuildVersion": "23G71"], format: .xml, options: 0,
        ).write(to: coreServices.appending(path: "SystemVersion.plist"))
        let kernels = url.appending(path: "System/Library/Kernels")
        try FileManager.default.createDirectory(at: kernels, withIntermediateDirectories: true)
        try Data("kernel".utf8).write(to: kernels.appending(path: "kernel"))
    }

    @Test("The mix keeps the wanted base kexts, drops the others and adds the donor's")
    func mixesKDKs() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appending(path: "base/KDK_26.6_23G71.kdk")
        let donor = root.appending(path: "donor/KDK_26.4_23E5207i.kdk")
        try Self.kdk(at: base, kexts: [
            "com.apple.kept": "Kept.kext",
            "com.apple.research.only": "ResearchOnly.kext",
            "com.apple.plugin": "ResearchOnly.kext/PlugIns/Plugin.kext",
        ])
        try Self.kdk(at: donor, kexts: [
            "com.apple.kept": "Kept.kext",
            "com.apple.driver.AppleParavirtGPU": "AppleParavirtGPU.kext",
        ])
        let wanted = ["com.apple.kept", "com.apple.plugin", "com.apple.driver.AppleParavirtGPU"]
        let output = root.appending(path: "mix/KDK_26.6_23G71.kdk")
        let (removed, added) = try KernelCacheKDK.mix(base: base, donor: donor, wanted: wanted, output: output)
        #expect(removed.isEmpty) // the research-only parent stays for its wanted plug-in, without its own Info.plist
        #expect(added == ["com.apple.driver.AppleParavirtGPU"])
        #expect(Set(try KernelCacheKDK.bundles(in: output).keys) == Set(wanted))

        let volume = root.appending(path: "volume")
        let kernel = try KernelCacheKDK.makeVolume(kdk: output, identifiers: wanted, output: volume)
        #expect(kernel.path.hasSuffix("Library/Developer/KDKs/KDK_26.6_23G71.kdk/System/Library/Kernels/kernel"))
        #expect(Set(try KernelCacheKDK.bundles(in: volume).keys) == Set(wanted))

        // The research variant of a kext takes the plain name: kmutil finds no other.
        let plain = output.appending(path: "System/Library/Extensions/Kept.kext/Kept")
        let variant = output.appending(path: "System/Library/Extensions/Kept.kext/Kept_research")
        try FileManager.default.moveItem(at: plain, to: variant)
        let research = root.appending(path: "research")
        _ = try KernelCacheKDK.makeVolume(kdk: output, identifiers: wanted, output: research)
        let linked = research.appending(path: "System/Library/Extensions/Kept.kext/Kept")
        #expect(try Data(contentsOf: linked) == Data(contentsOf: variant))

        #expect(throws: PatcherError.self) {
            try KernelCacheKDK.mix(base: base, donor: donor, wanted: wanted + ["com.apple.nowhere"], output: output)
        }

        // A donor listed before the base supplies the kexts both have; the
        // kernel's KPI bundles stay the base's.
        let first = root.appending(path: "first/KDK_26.4_23T235.kdk")
        try Self.kdk(at: first, kexts: [
            "com.apple.kept": "Kept.kext",
            "com.apple.kpi.bsd": "System.kext/PlugIns/BSDKernel.kext",
        ])
        try Data("first".utf8).write(to: first.appending(path: "System/Library/Extensions/Kept.kext/Kept"))
        let ordered = root.appending(path: "ordered/KDK_26.6_23G71.kdk")
        let (_, addedBy) = try KernelCacheKDK.mix(
            base: base, sources: [first, base, donor], wanted: ["com.apple.kept", "com.apple.driver.AppleParavirtGPU"], output: ordered,
        )
        #expect(addedBy[first] == ["com.apple.kept"])
        #expect(addedBy[donor] == ["com.apple.driver.AppleParavirtGPU"])
        let kept = ordered.appending(path: "System/Library/Extensions/Kept.kext/Kept")
        #expect(try String(contentsOf: kept, encoding: .utf8) == "first")
        #expect(throws: PatcherError.self) {
            try KernelCacheKDK.mix(base: base, sources: [first, base], wanted: ["com.apple.kpi.bsd"], output: ordered)
        }

        // A pinned kext comes from its source although an earlier one has it.
        let pinned = root.appending(path: "pinned/KDK_26.6_23G71.kdk")
        let (_, addedPinned) = try KernelCacheKDK.mix(
            base: base, sources: [first, base, donor], wanted: ["com.apple.kept"], output: pinned, pinned: ["com.apple.kept": 1],
        )
        #expect(addedPinned[first] == nil)
        let keptPinned = pinned.appending(path: "System/Library/Extensions/Kept.kext/Kept")
        #expect(try String(contentsOf: keptPinned, encoding: .utf8) == "com.apple.kept")
        #expect(throws: PatcherError.self) {
            try KernelCacheKDK.mix(
                base: base, sources: [first, base, donor], wanted: ["com.apple.research.only"], output: pinned,
                pinned: ["com.apple.research.only": 0],
            )
        }
        #expect(throws: PatcherError.self) {
            try KernelCacheKDK.mix(
                base: base, sources: [first, base, donor], wanted: ["com.apple.kept"], output: pinned, pinned: ["com.apple.unknown": 1],
            )
        }
    }
}
