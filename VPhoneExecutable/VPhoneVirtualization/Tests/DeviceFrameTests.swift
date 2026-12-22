import AppKit
import VPhoneCoreKit

enum VPhoneLocalization {
    static func text(_ key: String) -> String {
        key
    }
}

/// Stands in for the view that shows the guest.
final class VPhoneVirtualMachineView: NSView {
    var screenScale: CGFloat = 3
    var enclosingDisplayRotation: CGFloat?
    var activePanelPixels: CGSize?
}

@main
struct DeviceFrameTests {
    @MainActor
    static func main() {
        _ = NSApplication.shared
        testModels()
        testScaling()
        testOutline()
        testUsages()
        for orientation in VPhoneDisplayOrientation.allCases {
            testContainer(turnedTo: orientation)
        }
        testFolding()
        testPresses()
        testBackground()
        testRelease()
        print("device frame: all tests passed")
    }

    static func panel(of device: VPhoneGuestDevice) -> CGSize {
        CGSize(
            width: CGFloat(device.screen.width) / CGFloat(device.screen.scale),
            height: CGFloat(device.screen.height) / CGFloat(device.screen.scale),
        )
    }

    // MARK: - Geometry

    /// Every handheld and watch has a frame, and it is a possible device: the
    /// screen's corners stay under the glass, the buttons sit on straight
    /// sides, apart from each other, and inside the window.
    static func testModels() {
        for device in VPhoneGuestDevice.known {
            let panel = panel(of: device)
            let name = device.productType
            guard let frame = VPhoneDeviceFrame(device: device, panel: panel) else {
                precondition(![.iPhone, .iPad, .watch].contains(device.family), "\(name) has no frame")
                continue
            }
            precondition([.iPhone, .iPad, .watch].contains(device.family), "\(name) has a frame")
            let insets = frame.insets
            for inset in [insets.top, insets.left, insets.bottom, insets.right] {
                precondition(inset > frame.band + 2, "\(name): no glass beside the screen")
                precondition(inset < panel.width * 0.4, "\(name): inset \(inset)")
            }
            let outer = CGRect(origin: .zero, size: frame.outerSize(panel: panel))
            let body = frame.bodyRect(panel: panel)
            let glass = frame.bodyCorners.offset(by: -frame.band).path(in: body.insetBy(dx: frame.band, dy: frame.band))
            let screen = frame.screenCorners.path(in: frame.screenRect(panel: panel))
            precondition(screen.subtracting(glass).boundingBoxOfPath.isEmpty, "\(name): the screen reaches the metal")

            let rects = frame.buttons.map { frame.rect(of: $0, panel: panel) }
            for (button, rect) in zip(frame.buttons, rects) {
                precondition(outer.contains(rect), "\(name): \(button.key) is outside the window")
                switch button.edge {
                case .left, .right:
                    precondition(rect.minY > body.minY + 40 && rect.maxY < body.maxY - 40, "\(name): \(button.key) is on a corner")
                case .top:
                    precondition(rect.minX > body.minX + 40 && rect.maxX < body.maxX - 40, "\(name): \(button.key) is on a corner")
                case .chin:
                    precondition(rect.maxY < frame.screenRect(panel: panel).minY, "\(name): \(button.key) covers the screen")
                }
            }
            for (index, rect) in rects.enumerated() {
                precondition(!rects[(index + 1)...].contains(where: rect.intersects), "\(name): buttons overlap")
            }
            precondition(frame.buttons.filter { $0.key == .volumeUp }.count == (device.family == .watch ? 0 : 1))
        }
    }

    /// A machine whose resolution or scale is not its device's.
    static func testScaling() {
        let device = VPhoneGuestDevice.iPhone17_3, panel = panel(of: device)
        let native = VPhoneDeviceFrame(device: device, panel: panel)!
        let double = VPhoneDeviceFrame(device: device, panel: CGSize(width: panel.width * 2, height: panel.height * 2))!
        precondition(abs(double.insets.left - native.insets.left * 2) < 0.001)
        precondition(abs(double.bodyCorners.topLeft - native.bodyCorners.topLeft * 2) < 0.001)
        precondition(abs(double.buttons[1].start - native.buttons[1].start * 2) < 0.001)
        precondition(VPhoneDeviceFrame(device: device, panel: .zero) == nil)
    }

    static func testOutline() {
        let rect = CGRect(x: 10, y: 20, width: 300, height: 600)
        let corners = VPhoneDeviceFrame.Corners(topLeft: 0, topRight: 60, bottomLeft: 5, bottomRight: 60)
        let path = corners.path(in: rect)
        precondition(path.boundingBoxOfPath.insetBy(dx: -0.01, dy: -0.01).contains(rect))
        precondition(path.contains(CGPoint(x: 11, y: 619)), "a square corner is cut")
        precondition(!path.contains(CGPoint(x: 309, y: 619)) && !path.contains(CGPoint(x: 309, y: 21)), "a round corner is not")
        // Radii larger than the rectangle holds.
        let small = VPhoneDeviceFrame.Corners(500).path(in: CGRect(x: 0, y: 0, width: 20, height: 10))
        precondition(CGRect(x: -0.01, y: -0.01, width: 20.02, height: 10.02).contains(small.boundingBoxOfPath))
    }

    static func testUsages() {
        let codes = VPhoneDeviceFrame.Key.allCases.filter { $0 != .crown }.map { UInt64($0.usage.page) << 32 | UInt64($0.usage.usage) }
        precondition(Set(codes).count == codes.count)
        precondition(VPhoneDeviceFrame.Key.side.usage == (0x0C, 0x30))
    }

    // MARK: - Views

    @MainActor
    static func makeContainer(_ device: VPhoneGuestDevice, orientation: VPhoneDisplayOrientation = .portrait) -> (NSWindow, VPhoneDisplayContainerView) {
        let panel = panel(of: device)
        let container = VPhoneDisplayContainerView(
            displayView: VPhoneVirtualMachineView(),
            deviceFrame: VPhoneDeviceFrame(device: device, panel: panel),
        )
        container.panelSize = panel
        container.backingPanelSize = panel
        let size = orientation.displayedSize(panel: container.outerSize)
        // Never shown, and at another scale than the panel's own.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: size.width * 0.8, height: size.height * 0.8), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = container
        container.turn(to: orientation, windowFrame: nil, animated: false)
        container.layoutSubtreeIfNeeded()
        return (window, container)
    }

    /// The mouse finds the screen, each button and the body where they are
    /// drawn, and nothing in the margin, whichever way the device is turned.
    @MainActor
    static func testContainer(turnedTo orientation: VPhoneDisplayOrientation) {
        for device in [VPhoneGuestDevice.iPhone17_1, .iPhone14_6, .iPhone19_4, .iPad16_1, .watch7_18] {
            let (window, container) = makeContainer(device, orientation: orientation)
            defer { window.close() }
            let view = container.frameView!, frame = view.deviceFrame, panel = container.panelSize
            let scale = view.bounds.width / frame.outerSize(panel: panel).width
            precondition(abs(scale - 0.8) < 0.01, "\(device.productType): does not fill the window (\(scale))")
            func hit(_ point: CGPoint) -> NSView? {
                let scaled = CGPoint(x: point.x * scale, y: point.y * scale)
                return container.hitTest(container.superview!.convert(view.convert(scaled, to: nil), from: nil))
            }
            let screen = frame.screenRect(panel: panel), body = frame.bodyRect(panel: panel)
            precondition(hit(CGPoint(x: screen.midX, y: screen.midY)) === container.displayView)
            precondition(abs(container.displayView.bounds.width - panel.width * scale) < 1)
            precondition(hit(CGPoint(x: screen.midX, y: body.minY + 2)) === view, "\(device.productType): the body is not there")
            precondition(hit(CGPoint(x: 1, y: 1)) !== view, "\(device.productType): the margin takes the mouse")
            if frame.screenCorners.topRight > 20 {
                precondition(hit(CGPoint(x: screen.maxX - 2, y: screen.maxY - 2)) === view, "\(device.productType): the glass in a corner is the screen")
            }
            for button in frame.buttons {
                let rect = frame.rect(of: button, panel: panel)
                // The part that stands out of the body.
                let point = switch button.edge {
                case .left: CGPoint(x: rect.minX + button.height / 2, y: rect.midY)
                case .right: CGPoint(x: rect.maxX - button.height / 2, y: rect.midY)
                case .top: CGPoint(x: rect.midX, y: rect.maxY - button.height / 2)
                case .chin: CGPoint(x: rect.midX, y: rect.midY)
                }
                let found = hit(point)
                precondition(found?.accessibilityRole() == .button, "\(device.productType) \(orientation): \(button.key) is not there")
            }
        }
    }

    /// Opening an iPhone Duo rounds the hinge side and moves nothing.
    @MainActor
    static func testFolding() {
        let (window, container) = makeContainer(.iPhone19_4)
        defer { window.close() }
        let closed = container.frameView!.deviceFrame, screen = container.frameView!.screenView.frame
        container.setDuoUnfolded(true)
        container.layoutSubtreeIfNeeded()
        let open = container.frameView!.deviceFrame
        precondition(open.screenCorners.topLeft > 50 && closed.screenCorners.topLeft < 10)
        precondition(open.bodyCorners.topLeft > closed.bodyCorners.topLeft)
        precondition(open.insets == closed.insets && open.buttons == closed.buttons)
        precondition(container.frameView!.screenView.frame == screen)
        container.setDuoUnfolded(false)
        precondition(container.frameView!.deviceFrame == closed)
    }

    /// A button is down for as long as the mouse holds it, and comes up
    /// wherever the mouse does.
    @MainActor
    static func testPresses() {
        let (window, container) = makeContainer(.iPhone17_1)
        defer { window.close() }
        let view = container.frameView!
        var events: [String] = []
        view.onKey = { events.append("\($0) \($1 ? "down" : "up")") }
        func mouse(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1,
            )!
        }
        let button = view.subviews.first { $0.accessibilityLabel() == "Side Button" }!
        let point = button.convert(NSPoint(x: button.bounds.maxX - 1, y: button.bounds.midY), to: nil)
        button.mouseDown(with: mouse(.leftMouseDown, point))
        precondition(events == ["side down"])
        button.mouseUp(with: mouse(.leftMouseUp, NSPoint(x: -400, y: -400)))
        precondition(events == ["side down", "side up"])
        button.mouseUp(with: mouse(.leftMouseUp, point))
        precondition(events.count == 2, "a release without a press")
        precondition(button.accessibilityPerformPress() && events.count == 4)
        // An alert takes the release away.
        button.mouseDown(with: mouse(.leftMouseDown, point))
        view.releaseButtons()
        precondition(events.suffix(2) == ["side down", "side up"])
        button.mouseUp(with: mouse(.leftMouseUp, point))
        precondition(events.count == 6)
    }

    /// A window that has closed leaves nothing behind.
    @MainActor
    static func testRelease() {
        weak var button: NSView?
        weak var view: NSView?
        autoreleasepool {
            let (window, container) = makeContainer(.iPhone17_1)
            view = container.frameView
            button = container.frameView!.subviews.first { $0.accessibilityLabel() == "Side Button" }
            window.contentView = nil
            window.close()
        }
        precondition(button == nil && view == nil, "a closed window keeps its device")
    }

    /// The window is clear around a device, and black around a bare panel and
    /// in full screen.
    @MainActor
    static func testBackground() {
        let (window, container) = makeContainer(.iPhone17_3)
        defer { window.close() }
        precondition(container.layer!.backgroundColor!.alpha == 0)
        container.isFullScreen = true
        precondition(container.layer!.backgroundColor!.alpha == 1)
        container.isFullScreen = false
        precondition(container.layer!.backgroundColor!.alpha == 0)
        let (television, bare) = makeContainer(.appleTV14_1)
        defer { television.close() }
        precondition(bare.frameView == nil && bare.layer!.backgroundColor!.alpha == 1)
        precondition(bare.outerSize == bare.panelSize)
    }
}
