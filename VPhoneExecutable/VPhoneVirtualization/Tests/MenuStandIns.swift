import AppKit
import VPhoneCoreKit

// What the menus of the machine window reach for besides AppKit: the VM, the
// guest connection and the windows the items open. Only the state the menus
// read is here; nothing starts a VM or talks to a guest.

struct StandInError: Error {}

// MARK: - Virtual Machine

@MainActor
final class VPhoneNetworkConditionerModel {
    struct Value { var enabled = false }
    var value = Value()
    var onActivityChange: ((Bool) -> Void)?
}

@MainActor
final class VPhoneVirtualMachine {
    var isPaused = false
    var usesHardwareKeyboard = true
    var memorySize: UInt64 = 4 << 30
    var tunnelNetwork: AnyObject? = NSObject()
    var networkConditioner: VPhoneNetworkConditionerModel? = VPhoneNetworkConditionerModel()
    var networkMode: VPhoneVirtualMachineManifest.NetworkConfig.NetworkMode = .nat
    var isDFU = false
    var isSwitchingNetworkMode = false
    func pause() async throws { isPaused = true }
    func resume() async throws { isPaused = false }
    func resumeWhenSettled() async throws { isPaused = false }
}

enum VPhoneMemoryDump {
    enum Failure: LocalizedError {
        case busy
        static func gigabytes(_ bytes: UInt64) -> String { "\(bytes >> 30) GB" }
    }

    static func spaceNeeded(memorySize: UInt64) -> UInt64 { memorySize }
    static func folderName(machine: String, date _: Date) -> String { machine }
}

@MainActor
enum VPhonePhysicalMemoryDump {
    static func save(from _: VPhoneVirtualMachine, machineName _: String, to folder: URL) async throws
        -> (folder: URL, resumeFailure: String?) { (folder, nil) }
}

@MainActor
enum VPhoneProcessMemoryDump {
    struct ExpectedName { var displayName: String }
    static func folderName(machine: String, process _: String, pid _: Int32, date _: Date) -> String { machine }
    static func save(
        from _: VPhoneVirtualMachine, machineName _: String, pid _: Int32, expectedName _: ExpectedName, to folder: URL,
    ) async throws -> (folder: URL, resumeFailure: String?) { (folder, nil) }
}

// MARK: - Guest Connection

@MainActor
final class VPhoneGuestControl {
    enum ControlError: Error, CustomStringConvertible {
        case notConnected
        case guestPaused
        case unsupportedCapability(String)
        case protocolError(String)
        case guestError(String)
        case bootstrapAlreadyInstalled(String)
        var description: String { "control error" }
    }

    var isConnected = false
    var isHomePodGuest = false
    var guestCapabilities: [String] = []
    var connectionGeneration: UInt64 = 0
    var unlocksAtStartup = false
    var syncsHostLocation = false
    var deviceOrientation: VPhoneDisplayOrientation?
    var foldPosition: VPhoneFoldPosition?
    var interfaceOrientation: VPhoneDisplayOrientation? {
        didSet { orientationObserver?(interfaceOrientation) }
    }

    var isSetupAssistantPending = false {
        didSet { setupAssistantObserver?(isSetupAssistantPending) }
    }

    private var orientationObserver: ((VPhoneDisplayOrientation?) -> Void)?
    private var setupAssistantObserver: ((Bool) -> Void)?

    func observeInterfaceOrientation(_ observer: @escaping (VPhoneDisplayOrientation?) -> Void) {
        orientationObserver = observer
    }

    func observeSetupAssistantPending(_ observer: @escaping (Bool) -> Void) {
        setupAssistantObserver = observer
    }

    func followOrientation(_: [String: Any]) {}
    func sendLocationStop() {}
    func rotate(toFirstOf _: [VPhoneDisplayOrientation]) async throws {}
    func call(_: String, params _: [String: Any] = [:]) async throws -> [String: Any] { throw StandInError() }
    func bootstrapStatus() async throws -> [String: Any] { [:] }
    func completedBootstrap() async -> (root: String, layout: String)? { nil }
    func installBootstrap(layout _: String, localURL _: URL?) async throws -> [String: Any] { [:] }
    func installBootstrapPackages() async throws -> [String: Any] { [:] }
    func installedBootstrap() async throws -> [String: Any] { [:] }
    func uninstallBootstrap(at _: [String], reboot _: Bool) async throws -> [String: Any] { [:] }
    func rebuildBootstrapAppRegistrations() async throws -> [String: Any] { [:] }
    func installCryptex(from _: URL) async throws -> String { "" }
    func listCryptexes() async throws -> String { "" }
    func installIPA(localURL _: URL) async throws -> String { "" }
    func openURL(_: String) async throws {}
    func guestBinaryHash() async throws -> String { "" }
    func isDeveloperModeEnabled() async throws -> Bool { true }
    func sendPing() async throws {}
    static func normalizedUDID(_: String) -> String? { nil }
    func profileUDID() async throws -> String? { nil }
    @discardableResult func setProfileUDID(_: String?) async throws -> String? { nil }
    func restartGuest() async throws {}
    func shutDownGuest() async throws {}
    func screenshotJPEG() async throws -> Data { Data() }
    func skipSetupAssistant() async throws {}
}

@MainActor
final class VPhoneVirtualMachineKeySender {
    func sendHome() {}
    func sendTVControlCenter() {}
    func sendWatchSideButton() {}
    func sendPower() {}
    func sendVolumeUp() {}
    func sendVolumeDown() {}
    func sendSpotlight() {}
    func sendGlobe() {}
    func typeFromClipboard() {}
}

@MainActor
final class VPhoneVirtualMachineView: NSView {
    var trackpadGesturesEnabled = true
    var mouseMode = VPhoneGuestMouseMode.pointer
    var onMouseCaptureChange: ((Bool) -> Void)?
    private(set) var isMouseCaptured = false
    func performBackGesture() {}
    func setMouseCaptured(_ captured: Bool) {
        guard captured != isMouseCaptured else { return }
        isMouseCaptured = captured
        onMouseCaptureChange?(captured)
    }
}

// MARK: - Host Devices

@MainActor
final class VPhoneCameraServer {
    var sourceList = VPhoneCameraSourceList()
    var unavailable: [Int: String] = [:]
    var isConnected = false
    var isStreaming = false
    var canStream: Bool { isConnected && !sourceList.sources.isEmpty }
    func setSources(_ list: VPhoneCameraSourceList) { sourceList = list }
    func setRotation(_: VPhoneCameraRotation, forSourceAt _: Int) {}
    func startStreaming() { isStreaming = true }
    func stopStreaming() { isStreaming = false }
    static func rotation(of _: VPhoneCameraSource) -> VPhoneCameraRotation { .upright }
}

@MainActor
final class VPhoneLocationProvider {
    struct ReplayPoint { var latitude, longitude, altitude, speed, course: Double }
    var isReplaying = false
    func startForwarding() {}
    func stopForwarding() {}
    func sendPreset(name _: String, latitude _: Double, longitude _: Double, altitude _: Double = 0) {}
    func startReplay(name _: String, points _: [ReplayPoint], intervalSeconds _: Double, loop _: Bool) { isReplaying = true }
    func stopReplay() { isReplaying = false }
}

@MainActor
final class VPhoneScreenRecorder {
    var isRecording = false
    func startRecording(view _: NSView) throws { isRecording = true }
    func stopRecording() async -> URL? { isRecording = false; return nil }
    func copyScreenshotToPasteboard(jpegData _: Data) throws {}
    func saveScreenshot(jpegData _: Data) throws -> URL { throw StandInError() }
}

@MainActor
final class VPhoneDeveloperTunnel {
    var isEnabled = false
}

// MARK: - Windows

@MainActor
final class VPhoneGuestToolWindow {
    init(title _: String, autosaveName _: String, size _: NSSize, minSize _: NSSize, controller _: @escaping () -> NSViewController) {}
    func show() {}
    func close() {}
}

@MainActor
final class VPhoneNetworkConditionerController: NSViewController {
    init(model _: VPhoneNetworkConditionerModel) { super.init(nibName: nil, bundle: nil) }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }
}

@MainActor
final class VPhoneExternalDisplayWindowController: NSWindowController {
    var isConfiguring = false
    init(control _: VPhoneGuestControl) { super.init(window: nil) }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }
    func connect(width _: Int, height _: Int) async throws {}
    func disconnect() {}
}

@MainActor
final class VPhoneTVRemoteWindowController {
    init(control _: VPhoneGuestControl) {}
    func show() {}
    func close() {}
    func connectionChanged() {}
}

@MainActor
final class VPhoneLocationWindowController: NSWindowController {
    init(onApply _: @escaping (Double, Double) -> Void) { super.init(window: nil) }
    @available(*, unavailable) required init?(coder _: NSCoder) { fatalError() }
}

@MainActor
final class VPhoneGuestToolsWindowController {
    enum Action { case getClipboard, setClipboard, readSetting, writeSetting }
    init(control _: VPhoneGuestControl) {}
    func show(_: Action) {}
}

@MainActor
final class VPhoneGuestPanelsWindowController {
    var onDumpProcess: ((Int32, VPhoneProcessMemoryDump.ExpectedName) -> Void)?
    init(control _: VPhoneGuestControl) {}
    func show(_: VPhoneGuestPanel) {}
    func attitudeConnectionChanged() {}
    func closeAttitudeDials() {}
}
