import CryptoKit
@testable import FirmwarePatcher
import Foundation
import Testing
import VPhonePatchKit

@Suite("X1 plug-ins found on the volume")
struct CustomFirmwareArm64eX1PlugInsTests {
    typealias Fixture = CustomFirmwareArm64eX1InstallationTests.Fixture
    static let accessibility = FirmwareGuestSystemPatchSet.arm64eX1PlugInFolders[0]
    static let declared = Set(FirmwareGuestSystemPatchSet.arm64eX1OptionalImages.map(\.path))

    static func library(_ subtype: UInt32, _ fileType: UInt32 = 8, unvisited: Bool = false) -> Data {
        CustomFirmwareArm64eX1InstallationTests.library(subtype: subtype, fileType: fileType, unvisited: unvisited)
    }

    /// Collects what an install would seal and print.
    final class Record {
        var sealed: [String] = []
        var lines: [String] = []
    }

    static func write(_ image: Data, bundle: String, in fixture: Fixture) throws -> String {
        let name = ((bundle as NSString).lastPathComponent as NSString).deletingPathExtension
        try fixture.write(PropertyListSerialization.data(
            fromPropertyList: ["CFBundleExecutable": name], format: .binary, options: 0,
        ), at: bundle + "/Info.plist")
        try fixture.write(image, at: bundle + "/" + name)
        return bundle + "/" + name
    }

    static func update(
        _ fixture: Fixture, enabled: Bool = true, record: Record = Record(),
    ) throws -> CustomFirmwareArm64eX1PlugIns.Result {
        try CustomFirmwareArm64eX1PlugIns.update(
            system: fixture.system, identifier: accessibility.identifier, folder: accessibility.folder,
            declared: declared, enabled: enabled,
            sealBundle: { record.sealed.append($0) }, log: { record.lines.append($0) },
        )
    }

    @Test func `the subtype and code of a file select it whatever its bundle is called`() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = Self.accessibility.folder, x1 = Self.library(0x8000_000C)
        let ordinary = Self.library(0x8000_0002)
        let bundles = ["Reader.axuiservice", "Setup.bundle", "LaterRelease.somekind"].map { folder + "/" + $0 }
        let paths = try bundles.map { try Self.write(x1, bundle: $0, in: fixture) }
        let plain = try Self.write(ordinary, bundle: folder + "/Plain.axuiservice", in: fixture)
        let named = try Self.write(x1, bundle: folder + "/UIKitPopAccessibility.axbundle", in: fixture)
        try #require(Self.declared.contains(named))

        let record = Record()
        let result = try Self.update(fixture, record: record)
        #expect(result.applied == paths.sorted())
        #expect(result.missReason == nil)
        #expect(result.notNeeded == nil)
        #expect(record.sealed == bundles.sorted())
        #expect(record.lines.count == 3)
        for path in paths {
            var expected = x1
            _ = try CustomFirmwareArm64eX1.lowerCompletelyAndReattest(&expected, identifier: "expected")
            let written = try fixture.system.readData(path)
            #expect(written.subdata(in: 0x200 ..< 0x208) == expected.subdata(in: 0x200 ..< 0x208))
            #expect(written.subdata(in: 0x200 ..< 0x208) == ARM64.pacibsp + ARM64.retab)
            #expect(try fixture.system.readData(path + ".bak") == x1)
        }
        for path in [plain, named] {
            #expect(try fixture.system.readData(path) == (path == plain ? ordinary : x1))
            #expect(try !fixture.system.exists(path + ".bak"))
        }

        // A second run starts from the originals and writes the same.
        let written = try paths.map { try fixture.system.readData($0) }
        #expect(try Self.update(fixture).applied == paths.sorted())
        #expect(try paths.map { try fixture.system.readData($0) } == written)

        // Turned off, each original comes back, with no record but its backup.
        let off = try Self.update(fixture, enabled: false)
        #expect(off.applied.isEmpty && off.missReason == nil && off.notNeeded == nil)
        for path in paths {
            #expect(try fixture.system.readData(path) == x1)
            #expect(try !fixture.system.exists(path + ".bak"))
        }
    }

    /// The walk leaves a second PAC and return pair behind in one image, and the
    /// other has an instruction no lowering is known for.
    @Test func `an image that cannot be lowered is named and left as it was`() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = Self.accessibility.folder
        let unknown = Self.unknownInstruction()
        let refused = try [
            Self.write(Self.library(0x8000_000C, unvisited: true), bundle: folder + "/Partial.axuiservice", in: fixture),
            Self.write(unknown, bundle: folder + "/Unknown.bundle", in: fixture),
        ]
        let originals = try refused.map { try fixture.system.readData($0) }
        let good = try Self.write(Self.library(0x8000_000C), bundle: folder + "/Good.axuiservice", in: fixture)
        let record = Record()
        let result = try Self.update(fixture, record: record)
        #expect(result.applied == [good])
        #expect(Set(result.missed.keys) == Set(refused))
        let reason = try #require(result.missReason)
        #expect(reason.contains("Partial (") && reason.contains("unvisited candidates"))
        #expect(reason.contains("Unknown (") && reason.contains("pacia171615"))
        #expect(!reason.contains("Good"))
        #expect(record.sealed == [folder + "/Good.axuiservice"])
        #expect(try refused.map { try fixture.system.readData($0) } == originals)
        for path in refused { #expect(try !fixture.system.exists(path + ".bak")) }
    }

    @Test func `X1 code an install cannot seal is a miss`() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = Self.accessibility.folder, x1 = Self.library(0x8000_000C, 6)
        _ = try Self.write(Self.library(0x8000_0002), bundle: folder + "/Host.bundle", in: fixture)
        let inner = folder + "/Host.bundle/Frameworks/Inner.framework/Inner"
        try fixture.write(x1, at: inner)
        try fixture.write(Data(x1.prefix(40)), at: folder + "/Host.bundle/Broken")
        let result = try Self.update(fixture)
        #expect(Set(result.missed.keys) == [inner, folder + "/Host.bundle/Broken"])
        #expect(result.applied.isEmpty)
        #expect(result.notNeeded == nil)
        #expect(try fixture.system.readData(inner) == x1)
        #expect(try !fixture.system.exists(inner + ".bak"))
    }

    @Test func `a system without such plug-ins needs nothing and is not written`() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = Self.accessibility.folder
        #expect(try Self.update(fixture).notNeeded == "this firmware has no \(folder)")
        #expect(try Self.update(fixture, enabled: false).notNeeded == nil)
        let plain = try Self.write(Self.library(0x8000_0002), bundle: folder + "/Plain.axuiservice", in: fixture)
        let before = try #require(try fixture.system.status(plain))
        let record = Record()
        let result = try Self.update(fixture, record: record)
        #expect(result.notNeeded == "no other plug-in in \(folder) has X1 instructions")
        #expect(result.missReason == nil)
        #expect(record.sealed.isEmpty && record.lines.isEmpty)
        #expect(try fixture.system.status(plain)?.st_ino == before.st_ino)
        #expect(try !fixture.system.exists(plain + ".bak"))
    }

    @Test func `an image with its own patch says why it needs none`() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let image = try #require(FirmwareGuestSystemPatchSet.arm64eX1OptionalImages.first {
            $0.identifier == FirmwareGuestSystemPatchSet.arm64eX1CIBarcode
        })
        func fact() throws -> String? {
            var lines: [String] = []
            #expect(try CustomFirmwareArm64eX1Installation.update(
                system: fixture.system, identifier: image.identifier, path: image.path, bundle: image.bundle,
                enabled: true, priorApplied: false, sealBundle: { _ in }, log: { lines.append($0) },
            ) == .notApplicable)
            return lines.only
        }
        let prefix = "  [*] Not needed: \(image.identifier) "
        #expect(try fact() == prefix + "(this firmware has no CIBarcode)")
        try fixture.write(Self.library(0x8000_0002), at: image.path)
        #expect(try fact() == prefix + "(CIBarcode is arm64e already)")
        try fixture.write(Self.library(0), at: image.path)
        #expect(try fact() == prefix + "(CIBarcode is not an X1 image)")
        var lowered = Self.library(0x8000_000C)
        _ = try CustomFirmwareArm64eX1.lowerCompletelyAndReattest(&lowered, identifier: "test")
        try fixture.write(lowered, at: image.path)
        #expect(try fact() == prefix + "(CIBarcode has no X1 instructions)")
    }

    @Test func `each folder has one patch, for the iPhone presets, and the audit names it`() throws {
        let folders = FirmwareGuestSystemPatchSet.arm64eX1PlugInFolders
        #expect(Set(folders.map(\.folder)) == ["System/Library/AccessibilityBundles", "System/Library/CoreImage"])
        for (identifier, folder) in folders {
            let declaration = try #require(FirmwareGuestSystemPatchSet.manifest.patches.first { $0.identifier == identifier })
            #expect(declaration.target == .guestFile(path: "/" + folder))
            #expect(FirmwarePatchSetCatalog.tvOSBlockedPatches.contains(identifier))
            #expect(FirmwareGuestSystemPatchSet.arm64eX1UserspaceLoweringPatches.contains(identifier))
            for version in ["26.6.2", "27.1", "27.3.1", "28.0"] {
                let plan = try VPhonePatchPlan.resolve(
                    preset: FirmwarePatchSetCatalog.standardPreset, patchSets: FirmwarePatchSetCatalog.bundled,
                    iOSBase: VPhoneVersion(version), cloudOS: VPhoneVersion("27.2"),
                )
                #expect(plan.isEnabled(identifier))
            }
            let fixture = try Fixture()
            defer { fixture.remove() }
            _ = try Self.write(Self.library(0x8000_000C), bundle: folder + "/New.plugin", in: fixture)
            #expect(try CustomFirmwareArm64eX1Audit.scan(root: fixture.url).images.only?.declarations == [identifier])
        }
        let named = FirmwareGuestSystemPatchSet.arm64eX1AccessibilityImages[0]
        #expect(FirmwareGuestSystemPatchSet.arm64eX1PlugInPatch(forImage: named.path) == nil)
    }

    /// `pacia171615`, which the lowering refuses, ahead of the return.
    static func unknownInstruction() -> Data {
        var data = library(0x8000_000C)
        // __text gains a third instruction, and the one code slot follows.
        data.replaceSubrange(144 ..< 152, with: Data([12, 0, 0, 0, 0, 0, 0, 0]))
        data.replaceSubrange(0x204 ..< 0x20C, with: ARM64.encodeU32(0xDAC1_8BFE)
            + ARM64.encodeU32(CustomFirmwareArm64eX1Tests.ret))
        let hash = CustomFirmwareArm64eX1Tests.signedFixture().1
        data.replaceSubrange(hash ..< hash + 32, with: Data(SHA256.hash(data: data.prefix(0x400))))
        return data
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
