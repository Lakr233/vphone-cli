import AppKit
import VPhoneCoreKit

// Stand-ins for what the machine window talks to, so its controller runs
// without a guest. `run-machine-window-tests.sh` builds them with the real
// controller, display container and device frame.

enum VPhoneLocalization {
    static let bundle = Bundle.main

    static func text(_ key: String) -> String {
        key
    }

    static func format(_ key: String, _ arguments: any CVarArg...) -> String {
        String(format: key, arguments: arguments)
    }
}

// MARK: - Machine

final class VPhoneHypervisorBackend {
    var frameCount: UInt64 = 0
    var presented = 0

    func presentExistingFrame() {
        presented += 1
    }

    func setUIVisible(_: Bool) {}
}

final class VPhoneVirtualMachine {
    let hypervisorBackend = VPhoneHypervisorBackend()
    var networkMode: VPhoneVirtualMachineManifest.NetworkConfig.NetworkMode = .nat
    var isDFU = false
}

final class VPhoneVirtualMachineKeySender {
    weak var window: NSWindow?
}

@MainActor
final class VPhoneClipboardSync {
    init(control _: VPhoneGuestControl) {}
    func adoptGuestClipboard() {}
    func bringGuestCopyToMac() {}
    func connectionChanged(connected _: Bool) {}
}

/// Shows `picture` as the guest's screen, and counts how often its size or
/// layout changes.
final class VPhoneVirtualMachineView: NSView {
    var hypervisorBackend: VPhoneHypervisorBackend?
    var hardwareKeyboardEnabled = false
    var keySender: VPhoneVirtualMachineKeySender?
    weak var control: VPhoneGuestControl?
    var clipboardSync: VPhoneClipboardSync?
    var screenScale: CGFloat = 3
    var enclosingDisplayRotation: CGFloat?
    var activePanelPixels: CGSize?
    var isGuestPaused = false
    var isMouseCaptured = false
    var layouts = 0

    static var picture: CGImage?
    private let pictureLayer = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        pictureLayer.contents = Self.picture
        layer?.addSublayer(pictureLayer)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layout() {
        super.layout()
        layouts += 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pictureLayer.frame = bounds
        CATransaction.commit()
    }

    func setMouseCaptured(_ captured: Bool) {
        isMouseCaptured = captured
    }

    func releaseHeldKeys() {}
}

// MARK: - Guest

@MainActor
final class VPhoneGuestControl {
    var isConnected = false
    var guestIOSVersion: String?
    var guestIPAddress: String?
    var foldPosition: VPhoneFoldPosition?
    var connectionGeneration = 0
    var isChangingOrientation = false
    var guestCapabilities: Set<String> = []
    var turned: ((VPhoneDisplayOrientation?) -> Void)?
    var folded: ((VPhoneFoldPosition?) -> Void)?

    func sendHIDPress(page _: UInt32, usage _: UInt32) {}
    func sendHIDDown(page _: UInt32, usage _: UInt32, longPress _: Bool = false) {}
    func sendHIDUp(page _: UInt32, usage _: UInt32, minimumHold _: Duration = .zero, longPress _: Bool = false) {}

    func setFoldPosition(_ position: VPhoneFoldPosition, duration _: Double) async throws {
        foldPosition = position
        folded?(position)
    }

    func call(_: String) async throws -> [String: Any] {
        [:]
    }

    func followGuestFold(angle _: Double) {}
    func followOrientation(_: [String: Any]) {}

    func observeInterfaceOrientation(_ handler: @escaping (VPhoneDisplayOrientation?) -> Void) {
        turned = handler
    }

    func observeFoldAngle(_: @escaping (Double?, Double) -> Void) {}

    func observeFoldPosition(_ handler: @escaping (VPhoneFoldPosition?) -> Void) {
        folded = handler
    }
}

// MARK: - Interface

final class VPhoneApplication: NSApplication {
    func releaseHeldGuestKeys() {}
}

@MainActor
final class VPhoneHostHotKeys {
    static let shared = VPhoneHostHotKeys()
    func suspend() {}
    func resume() {}
}

@MainActor
enum VPhoneAlert {
    weak static var hostWindow: NSWindow?
    static func present(title _: String, message _: String, style _: NSAlert.Style) {}
}

/// The real one draws with Metal.
final class VPhoneHomePodDisplayView: NSView {
    static let defaultContentSize = NSSize(width: 480, height: 480)

    enum Control {
        case surface
        var usage: UInt32 {
            0
        }
    }

    struct ControlEvent {
        let control: Control
        let down: Bool
        var minimumHold: Duration = .zero
        var longPress = false
    }

    var onControlChange: ((ControlEvent) -> Void)?

    func update(geometry _: VPhoneHomePodDisplayGeometry, frame _: VPhoneHomePodDisplayFrame) {}
    func clearDisplay() {}
    func releaseControls() {}
    func focusControls() {}
}
