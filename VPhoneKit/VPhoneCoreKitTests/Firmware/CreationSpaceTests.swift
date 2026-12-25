import Foundation
import Testing
@testable import VPhoneCoreKit

struct CreationSpaceTests {
    @Test func `every pairing says what a creation takes`() throws {
        for device in VPhoneFirmwareCatalog.report(hostMacOS: 27).devices {
            let guest = VPhoneGuestDevice.named(device.productType)
            for pairing in device.pairings {
                let space = try #require(pairing.space, "\(device.productType)")
                // At least the space cfw install asks for, and the IPSW again.
                let install = VPhoneCreationSpace.customFirmwareInstallGiB(family: guest?.family ?? .iPhone, hasOTA: space.otaGB > 0) << 30
                #expect(space.buildGB > Int(install / 1_000_000_000) + space.ipswGB, "\(pairing.ios.name)")
                // The restore tree, and the merged system in it and on the disk.
                #expect(space.restoredSystemBuildGB > space.ipswGB + 15, "\(pairing.ios.name)")

                let version = VPhoneFirmwareCatalog.version(ofIPSW: VPhoneFirmwareCatalog.restoredIPSW(source: pairing.ios.url, device: device.productType))
                #expect(version != nil, "\(pairing.ios.url)")
                let minimum = VPhoneCreationSpace.minimum(
                    device: guest, version: version, ota: VPhoneFirmwareCatalog.userlandOTA(source: pairing.ios.url, device: guest),
                )
                #expect(minimum.ipswGB < space.ipswGB && minimum.otaGB <= space.otaGB, "\(pairing.ios.name)")
                #expect(minimum.buildGB < space.buildGB && minimum.restoredSystemBuildGB < space.restoredSystemBuildGB, "\(pairing.ios.name)")
                // A new major version needs a row of its own in the table.
                if guest?.family == .iPhone || guest?.family == .iPad {
                    #expect(minimum.ipswGB > 0, "\(pairing.ios.name)")
                }
            }
        }
    }

    /// Up to 3.3.2 every `cfw install` asked for 50 GiB, beside the unpacked
    /// firmware and the disk. A minimum below that refuses nothing that worked.
    @Test func `the minimum is less than what a creation needed before`() {
        let limit = Double(50 << 30) / 1e9
        for device in VPhoneGuestDevice.known {
            for version in ["16.6.1", "18.6.2", "26.0", "27.2", "28.0", nil] {
                for hasOTA in [false, true] {
                    let minimum = VPhoneCreationSpace.minimum(device: device, version: version, hasOTA: hasOTA)
                    let tree = VPhoneCreationSpace.ipswGB(of: device.family, major: version.flatMap { Int($0.prefix(2)) }).lowerBound
                    // Measured with iOS 27.2.
                    let disk = device.family == .iPhone && version?.hasPrefix("27") == true ? 10.3 : 0
                    #expect(Double(minimum.buildGB) <= limit + tree + disk, "\(device.productType) \(version ?? "")")
                }
            }
        }
        // The measured creation: 14.2 GB of files, 10.3 on the disk, 20 GiB for the install.
        #expect(VPhoneCreationSpace.minimum(device: .default, version: "27.2").buildGB <= 46)
        // Of a release that is not in the table only the limit is certain.
        #expect(VPhoneCreationSpace.minimum(device: .default, version: "16.6.1").buildGB == 21)
        #expect(VPhoneCreationSpace.minimum(device: .default, version: nil).ipswGB == 0)
    }

    /// Measured: 41.2 GB in use beside the IPSWs, with an iPhone11,6 on iOS 18.7.2.
    @Test func `minimal is estimated above the measured creation, and below two merged images`() {
        let measured = VPhoneCreationSpace(device: .named("iPhone11,6"), version: "18.7.2").restoredSystemBuildGB
        #expect((46 ... 62).contains(measured))
        #expect((measured ... 66).contains(VPhoneCreationSpace(device: .default, version: "27.2").restoredSystemBuildGB))
    }

    @Test func `only an iPhone or iPad updated by an OTA keeps the former limit`() throws {
        func limit(_ product: String, ota: Bool) throws -> Int64 {
            try VPhoneCreationSpace.customFirmwareInstallGiB(family: #require(VPhoneGuestDevice.named(product)).family, hasOTA: ota)
        }
        #expect(try limit("iPhone17,3", ota: false) == 20)
        #expect(try limit("iPhone17,3", ota: true) == 50)
        #expect(try limit("AppleTV14,1", ota: true) == 20)
        #expect(try limit("AudioAccessory5,1", ota: true) == 20)
        #expect(try limit("HomeAccessory17,1", ota: false) == 10)
        #expect(try limit("RealityDevice14,1", ota: false) == 10)
        // An OTA that is not in the catalog counts too.
        #expect(VPhoneCreationSpace(device: .default, version: "27.2", hasOTA: true).buildGB
            > VPhoneCreationSpace(device: .default, version: "27.2").buildGB + 30)
    }

    @Test func `an OTA adds to its base device's IPSW`() throws {
        let tv = try #require(VPhoneGuestDevice.named("AppleTV14,1"))
        let base = try #require(VPhoneFirmwareCatalog.pairings(for: "AppleTV5,3").first { $0.iosName == "tvOS 26.6" }?.iosURL)
        // The pairing of the base's own version names the base's IPSW.
        let same = try #require(VPhoneFirmwareCatalog.userlandOTA(source: base, device: tv))
        #expect(same.version == same.baseVersion)
        #expect(VPhoneFirmwareCatalog.userlandOTA(source: base, device: .named("AppleTV5,3")) == nil)
        #expect(VPhoneFirmwareCatalog.userlandOTA(source: base, device: nil) == nil)

        let hd = VPhoneCreationSpace(device: .named("AppleTV5,3"), version: "26.6")
        let withOTA = VPhoneCreationSpace(device: tv, version: "26.6", ota: same)
        #expect(withOTA.ipswGB == hd.ipswGB && withOTA.otaGB > 0 && hd.otaGB == 0)
        #expect(withOTA.buildGB > hd.buildGB)
    }

    @Test func `the version comes from the name Apple gives an IPSW`() {
        func version(_ name: String) -> String? {
            VPhoneFirmwareCatalog.version(ofIPSW: name)
        }
        #expect(version("https://example.invalid/a/iPhone17,3_26.3_23D127_Restore.ipsw") == "26.3")
        #expect(version("/Volumes/x_y/iPad_Pro_M4_26.0.1_23A355_Restore.ipsw") == "26.0.1")
        #expect(version("HomeAccessory17,1,HomeAccessory17,2_27.3_24V669_Restore.ipsw") == "27.3")
        #expect(version("/tmp/my_own_phone_Restore.ipsw") == nil)
        #expect(version("/tmp/phone.ipsw") == nil)
    }

    @Test func `the device comes from the name too, and an unknown one refuses nothing for certain`() throws {
        func device(_ name: String) -> String? {
            VPhoneFirmwareCatalog.device(ofSource: "https://example.invalid/\(name)")?.productType
        }
        #expect(device("iPhone17,3_26.3_23D127_Restore.ipsw") == "iPhone17,3")
        #expect(device("AppleTV5,3_26.6_23L773_Restore.ipsw") == "AppleTV5,3")
        #expect(device("HomeAccessory17,1,HomeAccessory17,2_27.3_24V669_Restore.ipsw") == "HomeAccessory17,1")
        #expect(device("iPhone17,35_26.3_23D127_Restore.ipsw") == nil)
        #expect(device("iPad_Pro_M4_26.0_23A341_Restore.ipsw") == nil)
        let ota = try #require(VPhoneFirmwareCatalog.otaReleases.first)
        #expect(VPhoneFirmwareCatalog.device(ofSource: ota.url) != nil)

        let unknown = VPhoneCreationSpace.minimum(device: nil, version: "27.2")
        #expect(unknown.ipswGB == 0 && unknown.buildGB == 21)
        #expect(VPhoneCreationSpace(device: nil, version: "27.2") == VPhoneCreationSpace(device: .default, version: "27.2"))
    }

    // MARK: - Downloads

    @Test func `each file counts alone, and a local one takes nothing`() throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("vphone-space-\(UUID().uuidString)")
        let otaFolder = cache.appendingPathComponent(VPhoneOTARelease.cacheDirectoryName)
        try FileManager.default.createDirectory(at: otaFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cache) }
        let tv = try #require(VPhoneGuestDevice.named("AppleTV14,1"))
        let ota = try #require(VPhoneFirmwareCatalog.otaReleases.last { $0.productType == tv.productType })
        let base = try #require(VPhoneFirmwareCatalog.restoreBaseURL(for: ota))
        func downloads(_ phone: String, otaSource: String? = nil, here: Set<String> = []) -> VPhoneCreationDownloads {
            VPhoneCreationDownloads(
                iPhoneSource: phone, cloudOSSource: "cloud", otaSource: otaSource, ota: ota, device: tv, cache: cache,
                isHere: here.contains,
            )
        }
        #expect(downloads(ota.url) == .init(ipsw: true, ota: true, cloudOS: true))
        #expect(downloads(ota.url, here: [base, "cloud"]) == .init(ipsw: false, ota: true, cloudOS: false))
        // A base IPSW that is a local file, beside an OTA from the catalog.
        #expect(downloads("/base.ipsw", here: ["/base.ipsw"]) == .init(ipsw: false, ota: true, cloudOS: true))
        // The OTA as a local file, by its path or as a file URL.
        let local = cache.appendingPathComponent("own.ota")
        try Data([1]).write(to: local)
        for source in [local.path, local.absoluteString] {
            #expect(downloads("/base.ipsw", otaSource: source) == .init(ipsw: true, ota: false, cloudOS: true))
        }
        try Data([1]).write(to: otaFolder.appendingPathComponent(ota.fileName))
        #expect(downloads(ota.url) == .init(ipsw: true, ota: false, cloudOS: true))
    }

    @Test func `each volume counts alone`() {
        let space = VPhoneCreationSpace(ipswGB: 5, otaGB: 6, cloudOSGB: 2, buildGB: 40, restoredSystemBuildGB: 70)
        func required(_ downloads: VPhoneCreationDownloads, minimal: Bool = false, same: Bool = true) -> [Int] {
            let needed = space.required(downloads, restoredSystem: minimal, sameVolume: same)
            return [needed.machine, needed.cache]
        }
        #expect(required(.init(ipsw: false, ota: false, cloudOS: false)) == [40, 0])
        #expect(required(.init(ipsw: false, ota: true, cloudOS: false)) == [46, 0])
        #expect(required(.init(ipsw: true, ota: true, cloudOS: true)) == [53, 0])
        #expect(required(.init(ipsw: true, ota: false, cloudOS: true), same: false) == [40, 7])
        #expect(required(.init(ipsw: false, ota: false, cloudOS: false), minimal: true) == [70, 0])
    }

    // MARK: - Free space

    @Test func `only a volume that is too small is short`() {
        // Neither folder exists: the volume is that of the nearest one that does.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vphone-space-\(UUID().uuidString)/machines")
        func shortage(_ gigabytes: Int, free: Int64?) -> VPhoneCreationSpaceError? {
            VPhoneCreationSpace(ipswGB: 0, otaGB: 0, cloudOSGB: 0, buildGB: gigabytes, restoredSystemBuildGB: 0).shortage(
                machines: folder,
                cache: folder,
                downloads: .init(ipsw: false, ota: false, cloudOS: false),
                restoredSystem: false,
                free: { _ in free },
            )
        }
        #expect(shortage(40, free: 40_000_000_000) == nil)
        #expect(shortage(40, free: nil) == nil)
        #expect(shortage(40, free: 39_999_999_999)?.freeGB == 39)
    }

    @Test func `a link leads to the volume of its target`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vphone-space-\(UUID().uuidString)")
        let target = root.appendingPathComponent("target"), link = root.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        defer { try? FileManager.default.removeItem(at: root) }
        // Only the resolved path answers for the volume the link leads to.
        for folder in [link, link.appendingPathComponent("not/there")] {
            let volume = try #require(VPhoneVolumeSpace(containing: folder))
            #expect(volume.path.hasSuffix("/target"))
            #expect(try #require(volume.freeBytes) > 0)
            #expect(try #require(volume.reclaimableBytes) >= #require(volume.freeBytes) - 1 << 30)
        }
    }

    @Test func `an install needs space that is really free, or the former limit`() {
        func may(_ gibibytes: Int64, free: Int64, reclaimable: Int64) -> Bool {
            VPhoneVolumeSpace.hasRoomForInstall(gibibytes: gibibytes, free: free << 30, reclaimable: reclaimable << 30)
        }
        #expect(may(20, free: 21, reclaimable: 21))
        #expect(!may(20, free: 12, reclaimable: 30))
        #expect(may(20, free: 12, reclaimable: 51))
        #expect(!may(50, free: 40, reclaimable: 50))
        #expect(may(50, free: 40, reclaimable: 51))
    }
}
