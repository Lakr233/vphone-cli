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

    /// As the real one does: the event goes on to the views it is in.
    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
    }
}

/// Counts the drags a view starts instead of moving.
final class DragWindow: NSWindow {
    var drags = 0
    override func performDrag(with _: NSEvent) {
        drags += 1
    }
}

@main
struct DeviceFrameTests {
    @MainActor
    static func main() {
        _ = NSApplication.shared
        testModels()
        testCorners()
        testDuo()
        testScaling()
        testOutline()
        testUsages()
        for orientation in VPhoneDisplayOrientation.allCases {
            testContainer(turnedTo: orientation)
        }
        testFolding()
        testPresses()
        testSwitching()
        testDragging()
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
            let glass = (frame.glassCorners ?? frame.bodyCorners.offset(by: -frame.band)).path(in: body.insetBy(dx: frame.band, dy: frame.band))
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

    /// Each model's screen corners, in its own points, as Apple's simulator
    /// cuts them. The iPhone Air's and the iPad (A16)'s are those of their
    /// masks, which differ from the radius their profiles state.
    static func testCorners() {
        let radii: [String: CGFloat] = [
            "iPhone11,6": 39, "iPhone14,5": 47.33, "iPhone14,6": 0, "iPhone15,2": 55, "iPhone15,4": 55,
            "iPhone17,1": 62, "iPhone17,2": 62, "iPhone17,3": 55, "iPhone17,4": 55, "iPhone17,5": 47.33,
            "iPhone18,1": 62, "iPhone18,2": 62, "iPhone18,3": 62, "iPhone18,4": 65, "iPhone18,5": 47.33,
            "iPhone19,2": 62, "iPad15,3": 18, "iPad15,4": 18, "iPad15,5": 18, "iPad15,6": 18,
            "iPad15,7": 21.5, "iPad15,8": 21.5, "iPad16,1": 21.5, "iPad16,2": 21.5, "iPad16,3": 30, "iPad16,4": 30,
            "iPad16,5": 30, "iPad16,6": 30, "iPad17,1": 30, "iPad17,2": 30, "iPad17,3": 30, "iPad17,4": 30, "Watch7,18": 50,
        ]
        for device in VPhoneGuestDevice.known where device != .iPhone19_4 {
            guard let frame = VPhoneDeviceFrame(device: device, panel: panel(of: device)) else { continue }
            guard let radius = radii[device.productType] else { preconditionFailure("\(device.productType): add its corner radius") }
            precondition(frame.screenCorners.uniform == radius, "\(device.productType): \(frame.screenCorners)")
        }
    }

    /// The inner display is 669 points wide, shown on the cover's 466-point
    /// panel, and its corners and body shrink with it.
    static func testDuo() {
        let device = VPhoneGuestDevice.iPhone19_4, panel = panel(of: device)
        let closed = VPhoneDeviceFrame(device: device, panel: panel)!
        let open = VPhoneDeviceFrame(device: device, panel: panel, unfolded: true)!
        precondition(panel.width == 466)
        precondition(closed.screenCorners == VPhoneDeviceFrame.Corners(topLeft: 8, topRight: 59, bottomLeft: 8, bottomRight: 59))
        precondition(abs(open.screenCorners.uniform! - 55 * 466 / 669) < 0.01, "\(open.screenCorners)")
        precondition(closed.spine > 0 && !closed.isHinged && open.spine == 0 && open.isHinged)
        // Turned as the guest holds it open, left is up and top is right.
        precondition(closed.buttons.map(\.edge) == [.top, .top, .right])
        precondition(open.buttons.map(\.edge) == [.left, .left, .top])
        // Folding moves neither the window nor the middle of the device.
        for scale in [1, 0.5] as [CGFloat] {
            let panel = CGSize(width: panel.width * scale, height: panel.height * scale)
            let sizes = [false, true].map { VPhoneDeviceFrame(device: device, panel: panel, unfolded: $0)!.outerSize(panel: panel) }
            precondition(abs(sizes[0].width - sizes[1].width) < 0.01 && abs(sizes[0].height - sizes[1].height) < 0.01)
        }
        let outer = closed.outerSize(panel: panel), body = closed.bodyRect(panel: panel)
        precondition(abs((body.minX - closed.spine + body.maxX) / 2 - outer.width / 2) < 0.01, "the closed device is off center")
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
        precondition(VPhoneDeviceFrame(device: device, panel: CGSize(width: panel.height, height: panel.width)) == nil)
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
        let codes = VPhoneDeviceFrame.Key.allCases.filter { $0 != .crown }.compactMap(\.usage).map { UInt64($0.page) << 32 | UInt64($0.usage) }
        precondition(Set(codes).count == codes.count)
        precondition(VPhoneDeviceFrame.Key.side.usage! == (0x0C, 0x30))
        precondition(VPhoneDeviceFrame.Key.action.usage! == (0x0B, 0x2D))
        precondition(VPhoneDeviceFrame.Key.allCases.filter { $0.usage == nil } == [.ringSwitch])
    }

    // MARK: - Views

    @MainActor
    static func makeContainer(_ device: VPhoneGuestDevice, orientation: VPhoneDisplayOrientation = .portrait) -> (DragWindow, VPhoneDisplayContainerView) {
        let panel = panel(of: device)
        let container = VPhoneDisplayContainerView(
            displayView: VPhoneVirtualMachineView(),
        )
        container.deviceFrame = VPhoneDeviceFrame(device: device, panel: panel)
        container.panelSize = panel
        container.backingPanelSize = panel
        let size = orientation.displayedSize(panel: container.outerSize)
        // Never shown, and at another scale than the panel's own.
        let window = DragWindow(contentRect: NSRect(x: 0, y: 0, width: size.width * 0.8, height: size.height * 0.8), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = container
        container.turn(to: orientation, windowFrame: nil, animated: false)
        container.layoutSubtreeIfNeeded()
        return (window, container)
    }

    /// The mouse finds the screen, each button and the body where they are
    /// drawn, whichever way the device is turned.
    @MainActor
    static func testContainer(turnedTo orientation: VPhoneDisplayOrientation) {
        for device in [VPhoneGuestDevice.iPhone17_1, .iPhone14_6, .iPhone19_4, .iPad16_1, .watch7_18] {
            let (window, container) = makeContainer(device, orientation: orientation)
            defer { window.close() }
            let view = container.frameView, frame = view.deviceFrame!, panel = container.panelSize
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
                if button.key == .ringSwitch {
                    precondition(found === view, "\(device.productType) \(orientation): the ring switch is only drawn, and takes a click")
                    continue
                }
                precondition(found?.accessibilityRole() == .button, "\(device.productType) \(orientation): \(button.key) is not there")
            }
        }
    }

    /// Opening an iPhone Duo rounds the hinge side and moves its buttons.
    @MainActor
    static func testFolding() {
        let (window, container) = makeContainer(.iPhone19_4)
        defer { window.close() }
        let panel = container.panelSize, outer = container.outerSize
        let screen = container.frameView.screenView
        precondition(screen.layer?.mask != nil && screen.layer?.cornerRadius == 0)
        container.deviceFrame = VPhoneDeviceFrame(device: .iPhone19_4, panel: panel, unfolded: true)
        container.layoutSubtreeIfNeeded()
        precondition(screen.layer?.mask == nil && abs(screen.layer!.cornerRadius - 55 * 466 / 669 * 0.8) < 0.1)
        precondition(abs(container.outerSize.width - outer.width) < 0.01)
        let buttons = container.frameView.subviews.filter { $0.accessibilityRole() == .button }
        precondition(buttons.count == 3, "\(buttons.count) buttons are left")
    }

    /// A button is down for as long as the mouse holds it, and comes up
    /// wherever the mouse does.
    @MainActor
    static func testPresses() {
        let (window, container) = makeContainer(.iPhone17_1)
        defer { window.close() }
        let view = container.frameView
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
            button = container.frameView.subviews.first { $0.accessibilityLabel() == "Side Button" }
            window.contentView = nil
            window.close()
        }
        precondition(button == nil && view == nil, "a closed window keeps its device")
    }

    /// The body moves the window; a touch on the guest's screen never does.
    @MainActor
    static func testDragging() {
        let (window, container) = makeContainer(.iPhone17_1)
        defer { window.close() }
        func press(_ view: NSView, _ point: NSPoint) {
            view.mouseDown(with: NSEvent.mouseEvent(
                with: .leftMouseDown, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1,
            )!)
        }
        let view = container.frameView, screen = container.displayView
        press(screen, NSPoint(x: screen.bounds.midX, y: screen.bounds.midY))
        precondition(window.drags == 0, "a touch on the screen drags the window")
        press(view, NSPoint(x: view.bounds.midX, y: 4))
        precondition(window.drags == 1, "the device does not move the window")
        container.deviceFrame = nil
        container.layoutSubtreeIfNeeded()
        press(screen, NSPoint(x: screen.bounds.midX, y: screen.bounds.midY))
        precondition(window.drags == 1, "a touch on the whole screen drags the window")
        // A paused guest's view leaves the mouse to the one around it.
        press(container.frameView.screenView, NSPoint(x: 100, y: 100))
        precondition(window.drags == 1, "a click on a paused screen drags the window")
    }

    /// Without a device the whole screen shows, uncut, on black; a guest that
    /// has none never gets one.
    @MainActor
    static func testSwitching() {
        let (window, container) = makeContainer(.iPhone17_3)
        defer { window.close() }
        let screen = container.frameView.screenView, panel = container.panelSize
        precondition(container.layer!.backgroundColor == nil && screen.layer!.cornerRadius > 0)
        let scale = container.screenScale
        precondition(abs(screen.frame.width - panel.width * scale) < 1)
        for device in [nil, VPhoneDeviceFrame(device: .iPhone17_3, panel: panel), nil] {
            container.deviceFrame = device
            container.layoutSubtreeIfNeeded()
            let buttons = container.frameView.subviews.filter { $0.accessibilityRole() == .button }
            precondition(buttons.count == device?.buttons.count ?? 0)
        }
        precondition(container.outerSize == panel && screen.frame == container.frameView.bounds)
        precondition(screen.layer!.cornerRadius == 0 && screen.layer!.mask == nil)
        precondition(container.layer!.backgroundColor!.alpha == 1)
        let corner = NSPoint(x: container.frameView.frame.minX + 1, y: container.frameView.frame.maxY - 1)
        precondition(container.hitTest(corner) === container.displayView, "a corner of the whole screen takes no touch")
        precondition(VPhoneDeviceFrame(device: .appleTV14_1, panel: Self.panel(of: .appleTV14_1)) == nil)
    }
}
