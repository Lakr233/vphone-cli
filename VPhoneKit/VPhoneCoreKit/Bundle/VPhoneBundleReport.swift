import Foundation

public struct VPhoneBundleReport: Codable, Equatable, Sendable {
    public let name: String
    public let cpuCount: Int
    public let memoryMB: Int
    /// Elastic VirtIO balloon memory floor in MB, or nil when not set.
    public let minimumMemoryMB: Int?
    public let diskSizeBytes: Int64
    public let network: VPhoneVirtualMachineManifest.NetworkConfig
    public let restoreInfo: VPhoneRestoreInfo?
    /// `false` when the last `cfw install` did not finish; `nil` when unknown.
    public let customFirmwareInstalled: Bool?
    public let udid: String?
    /// Whether vphone-hv unlocks the guest each time it starts. Always
    /// present, so a client can tell a bundle that knows the setting from one
    /// that does not.
    public let unlocksAtStartup: Bool
    /// The template the machine was cloned from (`TemplateSource.plist`),
    /// or nil.
    public let template: String?
    /// Whether `template` is the build the machine was cloned from, an
    /// earlier build since deleted, or deleted; nil when `template` is.
    /// Launchpad reads it rather than the template records, so the rule
    /// (``VPhoneMachineTemplateSource/isClone(of:)``) has one home. Added in
    /// 2.9.0.
    public let templateMatch: VPhoneMachineTemplateMatch?
    /// Whether vphone-hv forwards the Mac's location to the guest. Always
    /// present, like `unlocksAtStartup`.
    public let syncsHostLocation: Bool
    /// Whether vphone-hv holds the guest's CoreDevice tunnel open. Always
    /// present, like `unlocksAtStartup`.
    public let holdsDeveloperTunnel: Bool
    /// Whether vphone-hv gives the guest a USB Bluetooth dongle. Always present.
    public let usesHardwareBluetooth: Bool
    /// Whether vphone-hv records the guest's Bluetooth HCI traffic. Always present.
    public let capturesBluetooth: Bool
    /// The URL of the machine's remote disk, or nil for a disk image.
    /// `diskSizeBytes` is 0 with one.
    public let remoteDisk: String?
    /// Active SSH Ramdisk session when this VM is currently running in
    /// `--ramdisk` mode, or `nil` otherwise.
    public let ramdiskSession: VPhoneSSHRamdiskSession?

    public init(bundle: VPhoneBundle) {
        name = bundle.name
        cpuCount = Int(bundle.manifest.cpuCount)
        memoryMB = Int(bundle.manifest.memorySize / (1024 * 1024))
        minimumMemoryMB = bundle.manifest.minimumMemorySize.map { Int($0 / (1024 * 1024)) }
        diskSizeBytes = bundle.diskSizeBytes
        // The JSON goes to scripts and logs; carry the intercept with its
        // password redacted, as `vm info` prints it.
        let configuredNetwork = bundle.manifest.networkConfig
        network = configuredNetwork.with(intercept: .some(configuredNetwork.intercept.map(
            VPhoneVirtualMachineManifest.NetworkConfig.redactIntercept,
        )))
        restoreInfo = VPhoneRestoreInfo.load(fromBundle: bundle)
        customFirmwareInstalled = VPhoneRestoreInfo.customFirmwareInstalled(inBundle: bundle)
        udid = VPhoneRestoreOperations.resolveUDID(bundle: bundle)
        unlocksAtStartup = bundle.manifest.unlocksScreenAtStartup
        let source = VPhoneMachineTemplates.readSource(inBundle: bundle.url)
        // A machine lives directly in its library's root.
        let library = VPhoneLibrary(root: bundle.url.deletingLastPathComponent())
        if let source {
            if let found = VPhoneMachineTemplates.matchingTemplate(for: source, in: library) {
                template = found.isClone ? found.template.identifier : source.identifier
                templateMatch = found.isClone ? .current : .earlierBuild
            } else {
                template = source.identifier
                templateMatch = .deleted
            }
        } else {
            template = nil
            templateMatch = nil
        }
        syncsHostLocation = bundle.manifest.sharesHostLocation
        holdsDeveloperTunnel = bundle.manifest.keepsDeveloperTunnelOpen
        usesHardwareBluetooth = bundle.manifest.usesHardwareBluetooth
        capturesBluetooth = bundle.manifest.capturesBluetooth
        remoteDisk = bundle.manifest.hasRemoteDisk ? bundle.manifest.diskImage : nil
        ramdiskSession = VPhoneSSHRamdiskSession.loadActive(in: bundle.url)
    }
}
