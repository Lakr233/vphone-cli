import Foundation
import Testing
@testable import VPhoneCoreKit

@Suite("Compatibility boot arguments")
struct BootArgumentsTests {
    // MARK: - The rule

    static let visionVersions: [(String?, String?, Bool)] = [
        ("26.4", "26.4", true),
        ("26.4.0", "26.4.0", true),
        ("26.3", "26.4", false),
        ("26.4.1", "26.4", false),
        ("26.5", "26.4", false),
        ("27.0", "26.4", false),
        ("26.4", "26.3", false),
        ("26.4", "26.4.1", false),
        ("26.4", "26.5", false),
        ("26.4", "27.0", false),
        ("26.4", "26.x", false),
        (nil, "26.4", false),
        ("26.4", nil, false),
        (nil, nil, false),
    ]

    @Test(arguments: visionVersions)
    func `only the tested visionOS and PCC versions change OOL policy`(
        _ base: String?, _ cloud: String?, _ enabled: Bool,
    ) {
        let arguments = VPhoneHypervisorBootPlanner.compatibilityBootArguments(
            for: .realityDevice14_1, iOS: base, cloudOS: cloud,
        )
        #expect(arguments == (enabled ? "ool_port_array_enforced=0" : ""))
    }

    @Test(arguments: [
        VPhoneGuestDevice.iPhone17_3, .iPad16_1, .appleTV14_1,
        .audioAccessory5_1, .watch7_18,
    ])
    func `other guest families keep the stock 26 point 4 policy`(_ guest: VPhoneGuestDevice) {
        #expect(VPhoneHypervisorBootPlanner.compatibilityBootArguments(for: guest, iOS: "26.4", cloudOS: "26.4").isEmpty)
    }

    @Test(arguments: ["16.6.1", "17.7", "18.0", "18.1", "18.6.2", "18.7.2"])
    func `iOS 16 to 18 get the Skywalk argument on every cloudOS`(_ base: String) {
        for cloud in [nil, "18.1", "26.1", "26.4"] as [String?] {
            #expect(VPhoneHypervisorBootPlanner.compatibilityBootArguments(
                for: .iPhone11_6, iOS: base, cloudOS: cloud,
            ) == "if_attach_nx=0x3")
        }
    }

    // MARK: - A direct boot of a machine

    /// A machine restored with `versions` (userland, cloudOS); nil records none.
    private func bootArguments(
        guest: VPhoneGuestDevice = .iPhone17_3, versions: (String, String)?, isDFU: Bool = false,
    ) throws -> String? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bundle = VPhoneBundle(url: folder, manifest: VPhoneVirtualMachineManifest(
            cpuCount: 2,
            memorySize: 1024 * 1024,
            romImages: .init(avpBooter: "a", avpSEPBooter: "b"),
            guestProductType: guest.productType,
        ))
        if let versions {
            try VPhoneRestoreInfo(
                ios: .init(version: versions.0, build: "A"), cloudOS: .init(version: versions.1, build: "B"),
            ).write(toBundle: bundle)
        }
        return VPhoneHypervisorBootPlanner.bootArguments(for: bundle, isDFU: isDFU)
    }

    @Test func `a direct boot carries what the restored versions need`() throws {
        #expect(try bootArguments(versions: ("18.6.2", "26.1")) == "if_attach_nx=0x3")
        #expect(try bootArguments(guest: .realityDevice14_1, versions: ("26.4", "26.4")) == "ool_port_array_enforced=0")
    }

    @Test func `every other direct boot keeps the default line`() throws {
        #expect(try bootArguments(versions: ("26.4", "26.4")) == nil)
        #expect(try bootArguments(versions: ("27.0", "26.4")) == nil)
        #expect(try bootArguments(versions: nil) == nil)
        #expect(try bootArguments(versions: ("18.6.2", "26.1"), isDFU: true) == nil)
    }
}
