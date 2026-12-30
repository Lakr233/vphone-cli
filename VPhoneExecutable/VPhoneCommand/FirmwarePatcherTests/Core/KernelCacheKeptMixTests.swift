// KernelCacheKeptMixTests.swift — The mix `cfw update-kernel` installs without a restore tree.
//
// Apple's kernelcaches are not in the repository, so a recipe of two kexts over
// synthetic kernel collections stands in for them: enough load commands to name
// the kernel and the kexts, which is all the cache check reads.

@testable import FirmwarePatcher
import Foundation
import Testing
import VPhoneCoreKit
import VPhonePatchKit

struct KernelCacheKeptMixTests {
    private static let kernel = [UInt8](repeating: 0xA1, count: 16)
    private static let kexts = ["com.example.base", "com.example.codeless"]
    private static let donorFile = "kernelcache.release.guest"

    /// A kernel collection with the kernel's LC_UUID, `entries` as fileset
    /// entries and `named` in its prelink info.
    private static func collection(kernel uuid: [UInt8], entries: [String], named: [String], info: Data? = nil) -> Data {
        func header(type: UInt32, commands: [[UInt8]]) -> [UInt8] {
            var bytes: [UInt8] = []
            for word in [0xFEED_FACF, 0x0100_000C, 0xC000_0002, type, UInt32(commands.count), UInt32(commands.joined().count), 0, 0] {
                bytes.appendLE(word)
            }
            return bytes + commands.joined()
        }
        func fixed(_ name: String) -> [UInt8] {
            Array(name.utf8) + [UInt8](repeating: 0, count: 16 - name.utf8.count)
        }
        var id: [UInt8] = []
        id.appendLE(UInt32(0x1B))
        id.appendLE(UInt32(24))
        let kernelImage = header(type: 2, commands: [id + uuid])
        let info = info.map(Array.init) ?? Array(named.map { "<string>\($0)</string>" }.joined().utf8)
        let kernelOffset = 0x1000
        let infoOffset = 0x2000
        let filesetEntries = (["com.apple.kernel"] + entries).map { name in
            var command: [UInt8] = []
            command.appendLE(UInt32(0x8000_0035))
            command.appendLE(UInt32(32 + 64))
            command.appendLE(UInt64(kernelOffset))
            command.appendLE(UInt64(kernelOffset))
            command.appendLE(UInt32(32))
            command.appendLE(UInt32(0))
            return command + Array(name.utf8) + [UInt8](repeating: 0, count: 64 - name.utf8.count)
        }
        var segment: [UInt8] = []
        segment.appendLE(UInt32(0x19))
        segment.appendLE(UInt32(72))
        segment += fixed("__PRELINK_INFO")
        for value in [infoOffset, info.count, infoOffset, info.count] {
            segment.appendLE(UInt64(value))
        }
        segment += [UInt8](repeating: 0, count: 16)
        var bytes = header(type: 0xC, commands: [segment] + filesetEntries)
        bytes += [UInt8](repeating: 0, count: kernelOffset - bytes.count) + kernelImage
        bytes += [UInt8](repeating: 0, count: infoOffset - bytes.count) + info
        return Data(bytes)
    }

    private static let shipped = collection(kernel: kernel, entries: ["com.example.board"], named: ["com.example.board"])
    private static let mix = collection(kernel: kernel, entries: ["com.example.base"], named: kexts)

    /// A VM folder with a restore tree, and a mixer over one recipe that takes
    /// a kext from the guest's own kernelcache.
    private func withMixer(_ test: (_ vm: URL, _ mixer: KernelCacheMixer, _ input: KernelCacheMixer.Input) throws -> Void) throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        guard let path = realpath(temporary.path, nil) else { throw POSIXError(.ENOENT) }
        let root = URL(fileURLWithPath: String(cString: path))
        free(path)
        defer { try? FileManager.default.removeItem(at: root) }

        func write(_ text: String, _ path: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        let sha = KernelCacheRecipes.sha256(Self.shipped)
        try write("""
        {"id": "base", "productVersion": "27.2", "symbols": "symbols", "kexts": "kexts.txt", "builderLayout": "kernel-last",
         "guest": "watch", "sources": ["guest", "base", "cloud"],
         "kernel": {"file": "\(KernelCacheMixer.baseFileName)", "sha256": "\(sha)", "decompressedSHA256": "\(sha)", "kdk": "KDK_1_A.kdk"}}
        """, "recipes/bases/base/manifest.json")
        try write("{}", "recipes/bases/base/symbols")
        try write(Self.kexts.joined(separator: "\n"), "recipes/bases/base/kexts.txt")
        try write("""
        {"id": "guest", "kernel": {"file": "\(Self.donorFile)", "sha256": "g", "decompressedSHA256": "g", "kdk": "KDK_1_G.kdk"}}
        """, "recipes/donors/guest/manifest.json")
        try write("""
        {"id": "cloud", "cloudOSSource": "https://example.com/cloud.ipsw",
         "kernel": {"file": "kernelcache.release.vphone600", "sha256": "c", "decompressedSHA256": "c", "kdk": "KDK_1_C.kdk"}}
        """, "recipes/donors/cloud/manifest.json")
        try write("the guest's kernelcache", "vm/Watch_Restore/\(Self.donorFile)")

        let mixer = KernelCacheMixer(
            recipes: KernelCacheRecipes(root: root.appendingPathComponent("recipes")),
            cacheDirectory: root.appendingPathComponent("cache"), verbose: false,
        )
        let vm = root.appendingPathComponent("vm")
        try test(vm, mixer, KernelCacheMixer.Input(
            kernelcache: Self.shipped, guest: "watch", restoreTree: vm.appendingPathComponent("Watch_Restore"),
        ))
    }

    @Test func `the cached mix is taken`() throws {
        try withMixer { _, mixer, input in
            #expect(try mixer.state(for: input) == .missing)
            try mixer.storeMix(Self.mix, at: mixer.locations(for: input).paths.mixed)
            #expect(try mixer.state(for: input) == .mixed)
            #expect(try mixer.mixKept(input) == Self.mix)
        }
    }

    @Test(arguments: [
        ("another kernel", collection(kernel: [UInt8](repeating: 0xB2, count: 16), entries: ["com.example.base"], named: kexts)),
        ("the shipped kernelcache", shipped),
        ("a kext too few", collection(kernel: kernel, entries: ["com.example.base"], named: ["com.example.base"])),
        ("a cut file", mix.prefix(0x1800)),
        ("no kernelcache", Data("mix".utf8)),
        ("an empty file", Data()),
    ])
    func `a file that is something else under the mix's name is not taken`(what: String, contents: Data) throws {
        try withMixer { _, mixer, input in
            try mixer.storeMix(contents, at: mixer.locations(for: input).paths.mixed)
            #expect(try mixer.state(for: input) == .missing, "\(what)")
        }
    }

    /// What root asks before `fw patch` needs a vphone600 kernelcache with an
    /// extra kext: it takes one from the cache and never links.
    @Test func `a native kernelcache with an extra kext is ready once it is cached`() throws {
        try withMixer { vm, mixer, _ in
            func native(_ kexts: [String]) throws -> Data {
                let info = try PropertyListSerialization.data(
                    fromPropertyList: [
                        "_PrelinkKCID": "KernelManagement_host-514.40.8",
                        "_PrelinkInfoDictionary": kexts.map { ["CFBundleIdentifier": $0] },
                    ],
                    format: .xml,
                    options: 0,
                )
                return Self.collection(kernel: Self.kernel, entries: [], named: [], info: info)
            }
            let shipped = try native(["com.example.native"])
            let kext = vm.appendingPathComponent("Extra.kext")
            try FileManager.default.createDirectory(at: kext, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.example.extra"], format: .xml, options: 0)
                .write(to: kext.appendingPathComponent("Info.plist"))
            #expect(throws: PatcherError.self) {
                _ = try mixer.hasInjected([kext], into: shipped)
            }

            let recipe = vm.deletingLastPathComponent().appendingPathComponent("recipes/kernels/native")
            try FileManager.default.createDirectory(at: recipe, withIntermediateDirectories: true)
            let sha = KernelCacheRecipes.sha256(shipped)
            try Data("""
            {"id": "native", "kernel": {"file": "kernelcache.research.vphone600", "sha256": "\(sha)", "decompressedSHA256": "\(sha)", "kdk": "KDK_1_N.kdk"}}
            """.utf8).write(to: recipe.appendingPathComponent("manifest.json"))
            #expect(try !mixer.hasInjected([kext], into: shipped))

            let entry = try #require(try mixer.recipes.nativeKernel(forKernelcache: shipped))
            let key = try mixer.nativeInjectCacheKey(recipe: entry, extraKexts: KernelCacheMixer.parseExtraKexts([kext]))
            let cached = mixer.cacheDirectory.appending(path: "mix/vphone600-krw/\(key).im4p")
            try mixer.storeMix(shipped, at: cached)
            #expect(try !mixer.hasInjected([kext], into: shipped), "the cached file lacks the extra kext")
            let injected = try native(["com.example.native", "com.example.extra"])
            try mixer.storeMix(injected, at: cached)
            #expect(try mixer.hasInjected([kext], into: shipped))
            #expect(try mixer.injectKexts(into: shipped, extraKexts: [kext]) == injected)
        }
    }

    @Test func `a patched vphone600 kernelcache is read as shipped`() throws {
        try withMixer { vm, _, input in
            let name = "kernelcache.research.vphone600"
            let components = [
                "KernelCache": ["Info": ["Path": name]],
                "RestoreDeviceTree": ["Info": ["Path": "Firmware/all_flash/DeviceTree.vphone600ap.im4p"]],
            ]
            try PropertyListSerialization.data(fromPropertyList: ["BuildIdentities": [["Manifest": components]]], format: .xml, options: 0)
                .write(to: input.restoreTree.appendingPathComponent("BuildManifest.plist"))
            let pipeline = FirmwarePipeline(vmDirectory: vm, variant: .jb, verbose: false)
            try Self.shipped.write(to: input.restoreTree.appendingPathComponent(name))
            #expect(try Data(contentsOf: #require(try pipeline.nativeKernelcache())) == Self.shipped)
            _ = try pipeline.pristineInput(for: input.restoreTree.appendingPathComponent(name))
            try Data("patched".utf8).write(to: input.restoreTree.appendingPathComponent(name))
            #expect(try Data(contentsOf: #require(try pipeline.nativeKernelcache())) == Self.shipped)
        }
    }

    @Test func `the guest's own kernelcache is kept for the next mix`() throws {
        try withMixer { vm, mixer, input in
            #expect(try mixer.missingGuestDonor(for: input) == nil)
            try FirmwarePipeline(vmDirectory: vm, variant: .jb, verbose: false).stashGuestDonors(for: input, mixer: mixer)
            try FileManager.default.removeItem(at: input.restoreTree)

            let kept = KernelCacheMixer.Input(
                kernelcache: input.kernelcache, guest: input.guest,
                restoreTree: vm.appendingPathComponent("FirmwareOriginals/Watch_Restore"),
            )
            #expect(try mixer.missingGuestDonor(for: kept) == nil)
            // A VM patched before it was kept.
            try FileManager.default.removeItem(at: kept.restoreTree)
            #expect(try mixer.missingGuestDonor(for: kept) == Self.donorFile)
            // The cloud donor is downloaded, and a finished mix needs neither.
            try mixer.storeMix(Self.mix, at: mixer.locations(for: kept).paths.mixed)
            #expect(try mixer.missingGuestDonor(for: kept) == nil)
        }
    }

    @Test func `originals are not read through a link`() throws {
        try withMixer { vm, _, _ in
            let tree = vm.appendingPathComponent("elsewhere/Watch_Restore")
            try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
            try Self.shipped.write(to: tree.appendingPathComponent(KernelCacheMixer.baseFileName))
            let machine = try VPhoneConfinedDirectory(root: vm.path)
            #expect(try FirmwarePipeline.keptResearchBoardKernelcache(in: machine, guest: .watch7_18) == nil)
            try FileManager.default.createSymbolicLink(
                at: vm.appendingPathComponent("FirmwareOriginals"), withDestinationURL: tree.deletingLastPathComponent(),
            )
            #expect(try FirmwarePipeline.keptResearchBoardKernelcache(in: machine, guest: .watch7_18) == nil)
        }
    }

    @Test(.serialized, arguments: [SIGINT, SIGTERM])
    func `a stop ends the program that builds the mix with a signal sudo passes on`(number: Int32) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        let start = ContinuousClock.now
        #expect(throws: KernelCacheMixer.Stopped.self) {
            try KernelCacheMixer.runPassingOnStops(process) { kill(getpid(), number) }
        }
        #expect(!process.isRunning)
        #expect(process.terminationReason == .uncaughtSignal)
        #expect(process.terminationStatus == SIGTERM)
        #expect(ContinuousClock.now - start < .seconds(30))
    }

    @Test func `every recipe names its base as fw patch keeps it`() throws {
        #expect(try KernelCacheMixerTests.recipes.bases().allSatisfy { $0.kernel.file == KernelCacheMixer.baseFileName })
    }

    /// The cache check tells a watch's mix from an iPhone's by the kexts.
    @Test func `no recipe of a kernel has all the kexts of another`() throws {
        let bases = try KernelCacheMixerTests.recipes.bases()
        for base in bases {
            for other in bases where other.id != base.id && other.kernel.sha256 == base.kernel.sha256 {
                #expect(try !Set(base.kextIdentifiers()).isSubset(of: other.kextIdentifiers()), "\(base.id) in \(other.id)")
            }
        }
    }
}
