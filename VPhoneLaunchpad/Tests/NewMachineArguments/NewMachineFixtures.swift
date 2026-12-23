import Foundation

/// A catalog with a device of every family, and one template.
nonisolated enum NewMachineFixtures {
    private static let base = "https://example.invalid"

    static let catalog: VPhoneLaunchpadFirmwareCatalog = {
        func image(_ name: String, _ file: String) -> String {
            #"{"name":"\#(name)","url":"\#(base)/\#(file)"}"#
        }
        func pairing(_ system: String, _ version: String, _ build: String, _ device: String, cloudOS: String = "26.4", own: String? = nil) -> String {
            #"{"ios":\#(image("\(system) \(version)", "\(device)_\(version)_\(build)_Restore.ipsw")),"recommendedCloudOS":\#(image("cloudOS \(cloudOS)", "cloudos-\(cloudOS.prefix { $0 != " " })"))"#
                + (own.map { #","matchingCloudOS":\#(image("cloudOS \($0)", "cloudos-\($0)"))"# } ?? "") + "}"
        }
        func device(_ type: String, _ name: String, _ family: String, _ pairings: [String]) -> String {
            #"{"productType":"\#(type)","name":"\#(name)","family":"\#(family)","pairings":[\#(pairings.joined(separator: ","))]}"#
        }
        let phone = [
            pairing("iOS", "18.6.2", "22G100", "iPhone17,3", own: "18.6"),
            pairing("iOS", "26.6.2", "23G90", "iPhone17,3"),
            pairing("iOS", "27.0", "24A435", "iPhone17,3", own: "27.0"),
        ]
        let devices = [
            device("iPhone17,3", "iPhone 16", "iPhone", phone),
            device("iPhone11,6", "iPhone XS Max", "iPhone", [pairing("iOS", "18.6.2", "22G100", "iPhone11,6")]),
            device("iPad16,1", "iPad mini", "iPad", [
                pairing("iPadOS", "26.6.2", "23G90", "iPad16,1,iPad16,2"),
                pairing("iPadOS", "27.0.1", "24A446", "iPad16,1,iPad16,2", own: "27.0"),
            ]),
            device("iPhone14,6", "iPhone SE", "iPhone", [pairing("iOS", "26.6.2", "23G90", "iPhone14,6")]),
            device("AppleTV5,3", "Apple TV HD", "appleTV", [pairing("tvOS", "26.6", "23M80", "AppleTV5,3")]),
            device("AppleTV14,1", "Apple TV 4K", "appleTV", [pairing("tvOS", "27.0", "24J350", "AppleTV14,1")]),
            device("AppleTV18,1", "Apple TV Pro", "appleTV", [pairing("tvOS", "27.0", "24J350", "AppleTV18,1")]),
            device("AudioAccessory5,1", "HomePod mini", "homePod", [pairing("HomePod Software", "27.0", "24J350", "AudioAccessory5,1")]),
            device("HomeAccessory17,1", "Home Display", "homeView", [pairing("HomePod Software", "27.0", "24J350", "HomeAccessory17,1")]),
            device("HomeAccessory17,2", "Home Display Wall", "homeView", [pairing("HomePod Software", "27.0", "24J350", "HomeAccessory17,2")]),
            device("Watch7,18", "Apple Watch", "watch", [pairing("watchOS", "27.0", "24R350", "Watch7,18", own: "27.0")]),
            device("RealityDevice14,1", "Apple Vision Pro", "vision", [pairing("visionOS", "27.2.1", "24N124", "Apple_Vision_Pro", cloudOS: "27.2 (24B115)")]),
        ]
        let json = #"{"device":"iPhone17,3","pairings":[\#(phone.joined(separator: ","))],"devices":[\#(devices.joined(separator: ","))]}"#
        return try! JSONDecoder().decode(VPhoneLaunchpadFirmwareCatalog.self, from: Data(json.utf8))
    }()

    /// Of iOS 27.0 on cloudOS 26.4.
    static let template = """
    {"id":"52b1fcc75e0c","path":"/var/empty/.templates/52b1fcc75e0c","created":"2026-10-08T10:00:00Z",
     "builtWithBundleVersion":"3.3.0","bootChainBundleVersion":"3.3.0","sourceMachine":"template-1a2b3c4d",
     "allocatedBytes":17580000000,"diskSizeBytes":64000000000,"machines":[],"stale":false,"staleReasons":[],
     "sources":{"IPhone":"\(base)/iPhone17,3_27.0_24A435_Restore.ipsw","CloudOS":"\(base)/cloudos-26.4"},"steps":{},
     "key":{"Device":"iPhone17,3","IOSVersion":"27.0","IOSBuild":"24A435","CloudOSVersion":"26.4","CloudOSBuild":"23E5207q",
            "PatchPreset":"standard","BootChainPlanDigest":"01e9","BundleSeries":"3.3","DiskSizeGB":64,"FormatVersion":2,
            "Slimming":{"TrimTier":"none","SetupBoot":true,"ServiceProfile":"none","ServiceGroups":[],"RemovedApps":[]}}}
    """

    static func found(_ isFound: Bool) -> String {
        isFound
            ? #"{"resolved":true,"id":"52b1fcc75e0c","usable":true,"building":false,"template":\#(template)}"#
            : #"{"resolved":true,"id":"52b1fcc75e0c","usable":false,"building":false}"#
    }
}
