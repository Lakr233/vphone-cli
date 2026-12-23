import Foundation

/// The guest product type the Machines table and inspector read from a
/// machine folder, and the OS name it gives.
@main
struct MachineProductTypeTests {
    static func expect(_ condition: Bool, _ message: @autoclosure () -> String, line: Int = #line) {
        precondition(condition, "line \(line): \(message())")
    }

    static func main() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("machine-product-type-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: root) }

        // config.plist's key wins over the restore tree.
        let pad = root.appendingPathComponent("ipad-mini-01", isDirectory: true)
        try manager.createDirectory(at: pad.appendingPathComponent("FirmwareOriginals/iPhone17,3_26.6.2_23G90_Restore"), withIntermediateDirectories: true)
        let config: NSDictionary = ["guestProductType": "iPad16,1", "cpuCount": 8]
        try config.write(to: pad.appendingPathComponent("config.plist"))
        expect(VPhoneLaunchpadMachine.guestProductType(in: pad) == "iPad16,1", "config.plist")

        // A config written before the key: the iPad restore tree's name.
        let older = root.appendingPathComponent("ipad-pro-13", isDirectory: true)
        try manager.createDirectory(at: older.appendingPathComponent("FirmwareOriginals/AVPBooter.vresearch1.bin"), withIntermediateDirectories: true)
        try manager.createDirectory(at: older.appendingPathComponent("FirmwareOriginals/iPhoneOS_iPad17,3_26.6.2_23G90_Restore"), withIntermediateDirectories: true)
        try (["cpuCount": 8] as NSDictionary).write(to: older.appendingPathComponent("config.plist"))
        expect(VPhoneLaunchpadMachine.guestProductType(in: older) == "iPad17,3", "iPad restore tree")

        let phone = root.appendingPathComponent("research-01", isDirectory: true)
        try manager.createDirectory(at: phone.appendingPathComponent("FirmwareOriginals/iPhone17,3_27.0_24A435_Restore"), withIntermediateDirectories: true)
        expect(VPhoneLaunchpadMachine.guestProductType(in: phone) == "iPhone17,3", "iPhone restore tree")
        let tv = root.appendingPathComponent("tv-01", isDirectory: true)
        try manager.createDirectory(at: tv.appendingPathComponent("FirmwareOriginals/iPhoneOS_AppleTV5,3_26.6_23L773_Restore"), withIntermediateDirectories: true)
        expect(VPhoneLaunchpadMachine.guestProductType(in: tv) == "AppleTV5,3", "Apple TV restore tree")
        let homePod = root.appendingPathComponent("homepod-mini", isDirectory: true)
        try manager.createDirectory(at: homePod.appendingPathComponent("FirmwareOriginals/AudioAccessory5,1_27.0_24J361_Restore"), withIntermediateDirectories: true)
        expect(VPhoneLaunchpadMachine.guestProductType(in: homePod) == "AudioAccessory5,1", "HomePod restore tree")
        let vision = root.appendingPathComponent("vision-pro", isDirectory: true)
        try manager.createDirectory(at: vision.appendingPathComponent("FirmwareOriginals/iPhoneOS_RealityDevice14,1_27.2.1_24N124_Restore"), withIntermediateDirectories: true)
        expect(VPhoneLaunchpadMachine.guestProductType(in: vision) == "RealityDevice14,1", "Vision Pro restore tree")
        expect(VPhoneLaunchpadMachine.guestProductType(in: root.appendingPathComponent("missing")) == nil, "nothing to read")


        // restore-info.json's device is the restore identity's, not the guest's.
        let json = #"""
        {"name":"ipad-mini-01","cpuCount":8,"memoryMB":8192,"diskSizeBytes":64000000000,
         "network":{"mode":"nat","macAddress":"9a:84:18:78:7a:31"},
         "restoreInfo":{"ios":{"version":"26.6.2","build":"23G90"},"cloudOS":{"version":"26.4","build":"23E5207q"},"variant":"jb","device":"iPhone99,11"}}
        """#
        var machine = try JSONDecoder().decode(VPhoneLaunchpadMachine.self, from: Data(json.utf8))
        expect(machine.osName == "iOS" && !machine.isPad, "unknown type reads as iOS")
        machine.guestProductType = VPhoneLaunchpadMachine.guestProductType(in: pad)
        expect(machine.isPad && machine.osName == "iPadOS", "iPad guest")
        machine.guestProductType = VPhoneLaunchpadMachine.guestProductType(in: tv)
        expect(machine.isAppleTV && !machine.isPad && machine.osName == "tvOS", "Apple TV guest")
        machine.guestProductType = VPhoneLaunchpadMachine.guestProductType(in: vision)
        expect(machine.osName == "visionOS", "Vision Pro guest OS label")
        expect(VPhoneLaunchpadMachine.requiresStandaloneRestore(for: machine.guestProductType), "Vision Pro skips iOS template setup and slimming")
        expect(!VPhoneLaunchpadMachine.requiresStandaloneRestore(for: "iPad16,1"), "iPad still supports templates")
        let visionDevice = VPhoneLaunchpadFirmwareCatalog.Device(productType: "RealityDevice14,1", name: "Apple Vision Pro", family: "vision", pairings: [])
        expect(visionDevice.osName == "visionOS" && visionDevice.requiresStandaloneRestore, "Vision Pro catalog family")

        machine.guestProductType = VPhoneLaunchpadMachine.guestProductType(in: homePod)
        expect(machine.isHomePod && !machine.isAppleTV && !machine.isPad && machine.osName == "HomePod Software", "HomePod guest")
        let homePodDevice = VPhoneLaunchpadFirmwareCatalog.Device(productType: "AudioAccessory5,1", name: "HomePod mini", family: "homePod", pairings: [])
        expect(homePodDevice.isHomePod && !homePodDevice.isAppleTV && homePodDevice.requiresStandaloneRestore, "HomePod catalog family")
        expect(homePodDevice.osName == "HomePod Software", "HomePod catalog OS label")

        machine.guestProductType = "HomeAccessory17,1"
        expect(machine.isHomeView && !machine.isAppleTV && !machine.isHomePod && machine.osName == "HomeView Software", "HomeView touch guest")
        let homeViewDevice = VPhoneLaunchpadFirmwareCatalog.Device(productType: "HomeAccessory17,1", name: "HomeView", family: "homeView", pairings: [])
        expect(homeViewDevice.isHomeView && homeViewDevice.requiresStandaloneRestore, "HomeView standalone restore")
        expect(homeViewDevice.osName == "HomeView Software", "HomeView OS label")

        // An OTA pairing's build comes from the bundle; an IPSW's from its name.

        let catalog = #"""
        {"device":"iPhone17,3","pairings":[],"devices":[{"productType":"AppleTV14,1","name":"Apple TV 4K (3rd generation)","family":"appleTV","pairings":[
         {"ios":{"name":"tvOS 26.6","url":"https://example.com/AppleTV5,3_26.6_23L773_Restore.ipsw"},"recommendedCloudOS":{"name":"cloudOS 26.4","url":"https://example.com/c"}},
         {"ios":{"name":"tvOS 27.0","url":"https://example.com/9bf3ad6a.aea","build":"24J361","files":["ota/AppleTV14,1_27.0_24J361_OTA.aea","AppleTV5,3_26.6_23L773_Restore.ipsw"]},"recommendedCloudOS":{"name":"cloudOS 26.4","url":"https://example.com/c"}}]}]}
        """#
        let tv4K = try JSONDecoder().decode(VPhoneLaunchpadFirmwareCatalog.self, from: Data(catalog.utf8)).guests[0]
        expect(tv4K.pairings.map(\.build) == ["23L773", "24J361"], "OTA build from the bundle")
        expect(tv4K.pairings[0].ios.files == nil && tv4K.pairings[1].ios.files?.count == 2, "OTA files")

        let fourthGeneration = #"""
        {"device":"iPhone17,3","pairings":[],"devices":[{"productType":"AppleTV18,1","name":"Apple TV 4K (4th generation)","family":"appleTV","pairings":[
         {"ios":{"name":"tvOS 27.2","url":"https://example.com/J265.aea","build":"24K120","files":["ota/AppleTV18,1_27.2_24K120_OTA.aea","AppleTV5,3_26.6_23L773_Restore.ipsw"]},"recommendedCloudOS":{"name":"cloudOS 26.4","url":"https://example.com/c"}}]}]}
        """#
        let j265 = try JSONDecoder().decode(VPhoneLaunchpadFirmwareCatalog.self, from: Data(fourthGeneration.utf8)).guests[0]
        expect(j265.productType == "AppleTV18,1" && j265.isAppleTV && j265.requiresStandaloneRestore, "J265 standalone TV creation")
        expect(j265.pairings.count == 1 && j265.pairings[0].build == "24K120", "J265 only offers tvOS 27.2")
        expect(j265.pairings[0].ios.files?.first == "ota/AppleTV18,1_27.2_24K120_OTA.aea", "J265 OTA download")
        try (["guestProductType": "AppleTV18,1"] as NSDictionary).write(to: tv.appendingPathComponent("config.plist"))
        machine.guestProductType = VPhoneLaunchpadMachine.guestProductType(in: tv)
        expect(machine.guestProductType == "AppleTV18,1" && machine.isAppleTV && machine.osName == "tvOS", "J265 identity wins over HD restore tree")

        // The recommended cloudOS stays the default; only the Minimal preset
        // on iOS or iPadOS 27 and later takes the release's own.
        let iPhone = #"""
        {"device":"iPhone17,3","pairings":[
         {"ios":{"name":"iOS 26.5","url":"https://example.com/iPhone17,3_26.5_23F77_Restore.ipsw"},"recommendedCloudOS":{"name":"cloudOS 26.4","url":"https://example.com/c264"},"matchingCloudOS":{"name":"cloudOS 26.5 (23F75)","url":"https://example.com/c265"},"space":{"ipswGB":14,"otaGB":0,"cloudOSGB":2,"buildGB":48,"restoredSystemBuildGB":61}},
         {"ios":{"name":"iOS 27.2","url":"https://example.com/iPhone17,3_27.2_24B120_Restore.ipsw"},"recommendedCloudOS":{"name":"cloudOS 26.4","url":"https://example.com/c264"},"matchingCloudOS":{"name":"cloudOS 27.2 (24B115)","url":"https://example.com/c272"}},
         {"ios":{"name":"iOS 27 beta 3","url":"https://example.com/iPhone17,3_27.0_24A5300a_Restore.ipsw"},"recommendedCloudOS":{"name":"cloudOS 26.4","url":"https://example.com/c264"}}]}
        """#
        let pairings = try JSONDecoder().decode(VPhoneLaunchpadFirmwareCatalog.self, from: Data(iPhone.utf8)).pairings
        expect(pairings[0].defaultCloudOS(restoredSystem: false).url == "https://example.com/c264", "standard 26.5 on 26.4")
        expect(pairings[0].defaultCloudOS(restoredSystem: true).url == "https://example.com/c264", "minimal 26.5 on 26.4")
        expect(pairings[1].defaultCloudOS(restoredSystem: false).url == "https://example.com/c264", "standard 27.2 on 26.4")
        expect(pairings[1].defaultCloudOS(restoredSystem: true).url == "https://example.com/c272", "minimal 27.2 on its own")
        expect(pairings[2].ios.majorVersion == 27 && pairings[2].needsCloudOS27(restoredSystem: true), "beta name")
        expect(pairings[2].defaultCloudOS(restoredSystem: true).url == "https://example.com/c264", "no own cloudOS")
        expect(!pairings[1].needsCloudOS27(restoredSystem: false) && !pairings[0].needsCloudOS27(restoredSystem: true), "only minimal 27+")
        expect(pairings[1].matchingCloudOS?.buildInName == "24B115" && pairings[1].recommendedCloudOS.buildInName == nil, "build in name")
        expect(pairings[1].cloudOSImages.map(\.url) == ["https://example.com/c264", "https://example.com/c272"], "cloudOS images")
        // The disk space, which a bundle before 3.3.3 does not say.
        expect(pairings[0].space?.buildGB == 48 && pairings[1].space == nil, "space")
        print("Machine product type tests passed: config, restore trees, OS name, catalog builds, default cloudOS")
    }
}
