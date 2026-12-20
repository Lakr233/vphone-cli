import Foundation
import Testing
@testable import VPhoneCoreKit

/// Which boot ROM a machine starts from, and how it gets there.
///
/// New machines copy this bundle's OpenAVB and keep it as `OpenAVB.bin`. A
/// machine created by 2.x may still name Apple's `AVPBooter.vresearch1.bin`:
/// boot resolves OpenAVB for it, and adopting the bundle's ROMs records OpenAVB
/// and OpenSEP in its folder. Changing ROM only repoints `romImages.avpBooter`
/// and leaves the other ROM in the folder.
struct BootROMTests {
    // MARK: - Fixtures

    private func makeRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A ROM image of `kind`: OpenAVB's carries its console prefix.
    private func rom(_ kind: VPhoneBootROM, in dir: URL, tag: UInt8 = 0) throws -> URL {
        var bytes = Data([0x1F, 0x20, 0x03, 0xD5, tag])
        if kind == .openAVB {
            bytes.append(Data("....OpenBootROM: SEP bootstrap complete\n".utf8))
        }
        let url = dir.appendingPathComponent(UUID().uuidString + ".bin")
        try bytes.write(to: url)
        return url
    }

    /// A machine created from `resources`, by default the ROM fixture.
    private func newMachine(in root: URL, resources: VPhoneResources? = nil) throws -> VPhoneBundle {
        try VPhoneBundleOperations.create(
            .init(name: "phone", cpuCount: 2, memoryMB: 2048, diskSizeGB: 1),
            in: VPhoneLibrary(root: root.appendingPathComponent("library")),
            resources: resources ?? .romFixture(in: root),
        )
    }

    /// A machine as 2.x created it: its manifest names Apple's ROMs, the
    /// folder holds them, and it holds no open ROM. Apple's SEP ROM carries its
    /// version string.
    private func legacyMachine(in root: URL) throws -> VPhoneBundle {
        let created = try newMachine(in: root)
        let fm = FileManager.default
        try fm.removeItem(at: created.url.appendingPathComponent("OpenAVB.bin"))
        try fm.removeItem(at: created.url.appendingPathComponent("OpenSEP.bin"))
        try fm.copyItem(at: rom(.apple, in: root, tag: 7), to: created.url.appendingPathComponent("AVPBooter.vresearch1.bin"))
        try (Data([0x1F, 0x20, 0x03, 0xD5]) + Data("....AVPSEPBooter-9.120.2\0".utf8))
            .write(to: created.url.appendingPathComponent("AVPSEPBooter.vresearch1.bin"))
        let manifest = created.manifest.updating(romImages: .init(
            avpBooter: "AVPBooter.vresearch1.bin",
            avpSEPBooter: "AVPSEPBooter.vresearch1.bin",
        ))
        try manifest.write(to: created.configURL)
        return VPhoneBundle(url: created.url, manifest: manifest)
    }

    /// A manifest encoded with sorted keys, so equal manifests encode alike.
    private func encoded(_ manifest: VPhoneVirtualMachineManifest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(manifest)
    }

    // MARK: - Recognition

    @Test func `OpenAVB is recognised by its console prefix and anything else is Apple's`() throws {
        #expect(VPhoneBootROM.kind(of: Data("xxOpenBootROM: iLLB container accepted\n".utf8)) == .openAVB)
        #expect(VPhoneBootROM.kind(of: Data("iBoot for vresearch101".utf8)) == .apple)
        #expect(VPhoneBootROM.kind(of: Data()) == .apple)
        #expect(VPhoneBootROM.kind(at: URL(fileURLWithPath: "/nonexistent/rom.bin")) == nil)
    }

    @Test func `the checked-in OpenAVB image is recognised as OpenAVB`() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let image = VPhoneBootROM.openAVBSource(resources: VPhoneResources(base: repository))
        #expect(image.path.hasSuffix("Resources/OpenAVB/OpenAVB.bin"))
        #expect(VPhoneBootROM.kind(at: image) == .openAVB)
    }

    // MARK: - vm new

    @Test func `a new machine records this bundle's OpenAVB and OpenSEP under their names`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let machine = try newMachine(in: root)
        let images = try #require(machine.manifest.romImages)
        #expect(images.avpBooter == "OpenAVB.bin")
        #expect(images.avpSEPBooter == "OpenSEP.bin")
        #expect(images.avpBooter == VPhoneVirtualMachineManifest.ROMImages.default.avpBooter)
        #expect(images.avpSEPBooter == VPhoneVirtualMachineManifest.ROMImages.default.avpSEPBooter)
        #expect(try Data(contentsOf: machine.url.appendingPathComponent("OpenAVB.bin")) == VPhoneResources.openAVBStandIn)
        #expect(!FileManager.default.fileExists(atPath: machine.url.appendingPathComponent("AVPBooter.vresearch1.bin").path))
        #expect(VPhoneBootROM.kind(ofMachineAt: machine.url) == .openAVB)
    }

    @Test func `a new machine refuses a bundle without a readable OpenAVB`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = try VPhoneResources.romFixture(in: root)
        try FileManager.default.removeItem(at: resources.base.appendingPathComponent("OpenAVB/OpenAVB.bin"))
        #expect(throws: (any Error).self) {
            try newMachine(in: root, resources: resources)
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("library/phone").path))
    }

    // MARK: - Boot

    @Test func `boot resolves the machine's own OpenAVB`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let machine = try newMachine(in: root)

        let resolved = try VPhoneHypervisorBootPlanner.resolveOpenAVB(for: machine, resources: .romFixture(in: root))
        #expect(resolved?.path == machine.url.appendingPathComponent("OpenAVB.bin").path)
    }

    @Test func `boot falls back to this bundle's OpenAVB for a machine that names AVPBooter`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let machine = try legacyMachine(in: root)
        let resources = try VPhoneResources.romFixture(in: root)

        let resolved = VPhoneHypervisorBootPlanner.resolveOpenAVB(for: machine, resources: resources)
        #expect(resolved?.path == VPhoneBootROM.openAVBSource(resources: resources).path)
        #expect(resolved.flatMap(VPhoneBootROM.kind(at:)) == .openAVB)
    }

    @Test func `boot resolves no OpenAVB when neither the machine nor the bundle has one`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let machine = try legacyMachine(in: root)
        let empty = VPhoneResources(base: root.appendingPathComponent("Empty", isDirectory: true))

        #expect(VPhoneHypervisorBootPlanner.resolveOpenAVB(for: machine, resources: empty) == nil)
    }

    // MARK: - Adopting the bundle's ROMs

    @Test func `adopting the bundle's ROMs records OpenAVB and OpenSEP and keeps Apple's`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = try legacyMachine(in: root)
        let appleROM = try Data(contentsOf: legacy.url.appendingPathComponent("AVPBooter.vresearch1.bin"))
        let appleSEPROM = try Data(contentsOf: legacy.url.appendingPathComponent("AVPSEPBooter.vresearch1.bin"))

        let adopted = try VPhoneBundleOperations.adoptBundledROMs(in: legacy, resources: .romFixture(in: root))
        #expect(adopted.manifest.romImages?.avpBooter == "OpenAVB.bin")
        #expect(adopted.manifest.romImages?.avpSEPBooter == "OpenSEP.bin")
        let saved = try VPhoneVirtualMachineManifest.load(from: adopted.configURL)
        #expect(saved.romImages?.avpBooter == "OpenAVB.bin")
        #expect(saved.romImages?.avpSEPBooter == "OpenSEP.bin")
        #expect(try Data(contentsOf: adopted.url.appendingPathComponent("OpenAVB.bin")) == VPhoneResources.openAVBStandIn)
        #expect(try Data(contentsOf: adopted.url.appendingPathComponent("OpenSEP.bin")) == VPhoneResources.openSEPStandIn)
        // Apple's ROMs, with whatever fw patch did to them, are still there.
        #expect(try Data(contentsOf: adopted.url.appendingPathComponent("AVPBooter.vresearch1.bin")) == appleROM)
        #expect(try Data(contentsOf: adopted.url.appendingPathComponent("AVPSEPBooter.vresearch1.bin")) == appleSEPROM)
    }

    /// A folder that names Apple's ROMs but also holds open ones (it switched
    /// with `--rom` on 2.x) gets those named; they are not overwritten.
    @Test func `adopting the bundle's ROMs names open ROMs already in the folder`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = try legacyMachine(in: root)
        let ownAVB = Data("an earlier OpenAVB....OpenBootROM: SEP bootstrap complete\n".utf8)
        try ownAVB.write(to: legacy.url.appendingPathComponent("OpenAVB.bin"))
        try VPhoneResources.openSEPStandIn.write(to: legacy.url.appendingPathComponent("OpenSEP.bin"))
        #expect(VPhoneBootROM.kind(at: legacy.url.appendingPathComponent("OpenAVB.bin")) == .openAVB)

        let adopted = try VPhoneBundleOperations.adoptBundledROMs(in: legacy, resources: .romFixture(in: root))
        #expect(adopted.manifest.romImages?.avpBooter == "OpenAVB.bin")
        #expect(adopted.manifest.romImages?.avpSEPBooter == "OpenSEP.bin")
        #expect(try Data(contentsOf: adopted.url.appendingPathComponent("OpenAVB.bin")) == ownAVB)
    }

    @Test func `adopting the bundle's ROMs leaves a machine that has them unwritten`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let machine = try newMachine(in: root)
        let config = try Data(contentsOf: machine.configURL)
        let modified = try #require(
            try FileManager.default.attributesOfItem(atPath: machine.configURL.path)[.modificationDate] as? Date,
        )

        let adopted = try VPhoneBundleOperations.adoptBundledROMs(in: machine, resources: .romFixture(in: root))
        #expect(try encoded(adopted.manifest) == encoded(machine.manifest))
        #expect(try Data(contentsOf: machine.configURL) == config)
        #expect(try FileManager.default.attributesOfItem(atPath: machine.configURL.path)[.modificationDate] as? Date == modified)
    }

    // MARK: - Changing ROM

    @Test func `changing ROM repoints the manifest and keeps the other ROM`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let apple = try legacyMachine(in: root)
        let patchedApple = try Data(contentsOf: apple.url.appendingPathComponent("AVPBooter.vresearch1.bin"))

        let switched = try VPhoneBundleOperations.installBootROM(from: rom(.openAVB, in: root), in: apple)
        #expect(switched.manifest.romImages?.avpBooter == "OpenAVB.bin")
        #expect(switched.manifest.romImages?.avpSEPBooter == apple.manifest.romImages?.avpSEPBooter)
        #expect(try VPhoneVirtualMachineManifest.load(from: switched.configURL).romImages?.avpBooter == "OpenAVB.bin")
        #expect(VPhoneBootROM.kind(ofMachineAt: switched.url) == .openAVB)
        // The Apple ROM, with whatever fw patch did to it, is still there.
        #expect(try Data(contentsOf: apple.url.appendingPathComponent("AVPBooter.vresearch1.bin")) == patchedApple)

        // Back to it: the folder's own copy, not a new one.
        let kept = switched.url.appendingPathComponent("AVPBooter.vresearch1.bin")
        let back = try VPhoneBundleOperations.installBootROM(from: kept, in: switched)
        #expect(back.manifest.romImages?.avpBooter == "AVPBooter.vresearch1.bin")
        #expect(try Data(contentsOf: kept) == patchedApple)
        #expect(VPhoneBootROM.kind(ofMachineAt: back.url) == .apple)
    }

    @Test func `installing OpenAVB again replaces the copy in the folder`() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let machine = try newMachine(in: root)
        let newer = try rom(.openAVB, in: root, tag: 2)

        try VPhoneBundleOperations.installBootROM(from: newer, in: machine)
        #expect(try Data(contentsOf: machine.url.appendingPathComponent("OpenAVB.bin")) == Data(contentsOf: newer))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: machine.url.path).filter { $0.hasPrefix(".") }
        #expect(leftovers.isEmpty)
    }
}
