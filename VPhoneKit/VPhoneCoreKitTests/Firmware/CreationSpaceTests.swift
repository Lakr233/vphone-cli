import Foundation
import Testing
@testable import VPhoneCoreKit

struct CreationSpaceTests {
    @Test func `every pairing says what a creation takes`() throws {
        for device in VPhoneFirmwareCatalog.report(hostMacOS: 27).devices {
            for pairing in device.pairings {
                let space = try #require(pairing.space, "\(device.productType)")
                // At least the space cfw install asks for, and the IPSW twice.
                #expect(space.buildGB > 21 + space.firmwareGB, "\(pairing.ios.name)")
                // The restore tree and the merged system image twice.
                #expect(space.restoredSystemBuildGB > space.firmwareGB + 15, "\(pairing.ios.name)")
            }
        }
    }

    @Test func `an OTA adds to its base device's IPSW`() throws {
        let tv = try #require(VPhoneGuestDevice.named("AppleTV14,1"))
        let base = try #require(VPhoneFirmwareCatalog.pairings(for: "AppleTV5,3").last?.iosURL)
        // The pairing of the base's own version names the base's IPSW.
        let same = try #require(VPhoneFirmwareCatalog.userlandOTA(source: base, device: tv))
        #expect(same.version == same.baseVersion)
        #expect(VPhoneFirmwareCatalog.userlandOTA(source: base, device: .named("AppleTV5,3")) == nil)
        #expect(VPhoneFirmwareCatalog.userlandOTA(source: base, device: nil) == nil)

        let hd = VPhoneCreationSpace(device: .named("AppleTV5,3"))
        let withOTA = VPhoneCreationSpace(device: tv, ota: same)
        #expect(withOTA.firmwareGB > hd.firmwareGB)
        #expect(withOTA.buildGB > hd.buildGB)
    }

    @Test func `files that are here take nothing, and each volume counts alone`() {
        let space = VPhoneCreationSpace(device: .named("RealityDevice14,1"))
        func required(_ firmware: Bool, _ cloudOS: Bool, minimal: Bool = false, same: Bool = true) -> [Int] {
            let needed = space.required(firmwareIsLocal: firmware, cloudOSIsLocal: cloudOS, restoredSystem: minimal, sameVolume: same)
            return [needed.machine, needed.cache]
        }
        #expect(required(true, true) == [space.buildGB, 0])
        #expect(required(false, true) == [space.buildGB + space.firmwareGB, 0])
        #expect(required(false, false) == [space.buildGB + space.firmwareGB + space.cloudOSGB, 0])
        #expect(required(false, false, same: false) == [space.buildGB, space.firmwareGB + space.cloudOSGB])
        #expect(required(true, true, minimal: true) == [space.restoredSystemBuildGB, 0])
    }

    @Test func `a creation the disk cannot hold is refused, one it can is not`() throws {
        // Neither folder exists: the volume is that of the nearest one that does.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vphone-space-\(UUID().uuidString)/machines")
        func check(_ gigabytes: Int) throws {
            try VPhoneCreationSpace(firmwareGB: 0, cloudOSGB: 0, buildGB: gigabytes, restoredSystemBuildGB: gigabytes).check(
                machines: folder,
                cache: folder,
                iPhoneSource: "/phone.ipsw",
                cloudOSSource: "/cloud.ipsw",
                ota: nil,
                restoredSystem: false,
                isLocal: { _ in true },
            )
        }
        try check(0)
        #expect(throws: VPhoneCreationSpaceError.self) { try check(1_000_000) }
    }
}
