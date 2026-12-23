import AppKit
import VPhoneCoreKit

@main
struct MachineWindowTests {
    @MainActor
    static func main() {
        _ = VPhoneApplication.shared
        NSApp.setActivationPolicy(.accessory)
        // Window frames are saved in this program's own preferences.
        let preferences = ProcessInfo.processInfo.processName
        UserDefaults.standard.removePersistentDomain(forName: preferences)
        defer { UserDefaults.standard.removePersistentDomain(forName: preferences) }
        testSymbols()
        for machine in Machine.all {
            testTitlebar(machine)
            testSavedFrame(machine)
        }
        testNarrowWindow()
        testTitlebarMouse()
        for machine in [Machine.iPhone, .duo, .iPad] {
            testTurns(machine)
        }
        for machine in [Machine.iPhone, .duo, .watch, .iPad] {
            for orientation in [VPhoneDisplayOrientation.portrait, .landscapeLeft] {
                testDeviceFrame(machine, orientation)
            }
            testDeviceFrameWithoutRoom(machine)
            testDeviceFrameAtOnce(machine)
        }
        print("machine window: all tests passed")
    }

    // MARK: - Machines

    struct Machine {
        let device: VPhoneGuestDevice
        let family: VPhoneGuestDevice.Family
        var isFoldable = false
        var isHomePod = false

        static let iPhone = Machine(device: .iPhone17_3, family: .iPhone)
        static let duo = Machine(device: .iPhone19_4, family: .iPhone, isFoldable: true)
        static let watch = Machine(device: .watch7_18, family: .watch)
        static let iPad = Machine(device: .iPad16_1, family: .iPad)
        static let all = [
            iPhone, duo, watch, iPad,
            Machine(device: .appleTV14_1, family: .appleTV),
            Machine(device: .audioAccessory5_1, family: .homePod, isHomePod: true),
        ]

        var name: String {
            device.productType
        }
    }

    /// A machine's window, with the guest and the machine it only borrows.
    @MainActor
    struct Opened {
        let controller: VPhoneVirtualMachineWindowController
        let window: NSWindow
        let control: VPhoneGuestControl
        let machine: VPhoneVirtualMachine

        /// The guest's screen, or all a HomePod shows, on the Mac's screen.
        var picture: NSRect {
            let view: NSView = controller.captureView!.isHidden ? window.contentView! : controller.captureView!
            return window.convertToScreen(view.convert(view.bounds, to: nil))
        }

        func close() {
            controller.closeForRestart()
        }
    }

    static func scene(_ machine: Machine) -> String {
        "/nonexistent/machine-window-tests/\(machine.name)"
    }

    @MainActor
    static func open(_ machine: Machine, name: String = "Machine", connected: Bool = true) -> Opened {
        let vm = VPhoneVirtualMachine(), control = VPhoneGuestControl()
        control.guestIOSVersion = "27.0"
        control.guestIPAddress = "192.168.64.2"
        let controller = VPhoneVirtualMachineWindowController()
        controller.showWindow(
            for: vm,
            screenWidth: machine.device.screen.width,
            screenHeight: machine.device.screen.height,
            screenScale: Double(machine.device.screen.scale),
            hardwareKeyboardEnabled: false,
            keySender: VPhoneVirtualMachineKeySender(),
            control: control,
            name: name,
            sceneIdentifier: scene(machine),
            guestFamily: machine.family,
            guestDevice: machine.device,
            homePodGuest: machine.isHomePod,
            foldableGuest: machine.isFoldable,
        )
        control.isConnected = connected
        controller.guestConnectionChanged(connected: connected)
        settle()
        return Opened(controller: controller, window: controller.displayWindow!, control: control, machine: vm)
    }

    /// Lets AppKit lay out, and what the window put off until then run.
    @MainActor
    static func settle(_ seconds: Double = 0.05) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    @MainActor
    static func close(_ a: CGFloat, _ b: CGFloat, within limit: CGFloat = 0.51) -> Bool {
        abs(a - b) <= limit
    }

    // MARK: - Symbols

    /// What `draw` leaves in a bitmap of `size` at two pixels a point, in pixels.
    @MainActor
    static func ink(_ size: NSSize, _ draw: (NSBitmapImageRep) -> Void) -> NSRect {
        let width = Int(size.width * 2), height = Int(size.height * 2)
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0,
        )!
        bitmap.size = size
        draw(bitmap)
        var bounds = NSRect.null
        for y in 0 ..< height {
            for x in 0 ..< width where bitmap.colorAt(x: x, y: y)!.alphaComponent > 0.5 {
                bounds = bounds.union(NSRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return bounds
    }

    @MainActor
    static func ink(_ image: NSImage) -> NSRect {
        ink(image.size) { bitmap in
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            image.draw(in: NSRect(origin: .zero, size: image.size))
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// The symbols look equally large: their longer sides are the same, they
    /// sit in the middle, and they take two thirds of the button.
    @MainActor
    static func testSymbols() {
        typealias Controller = VPhoneVirtualMachineWindowController
        let symbols = [Controller.homeImage, Controller.homeSlashImage, Controller.foldImage(for: .closed), Controller.foldImage(for: .open)]
        let home = ink(symbols[0])
        for (index, symbol) in symbols.enumerated() {
            let drawn = ink(symbol)
            precondition(symbol.isTemplate && symbol.accessibilityDescription?.isEmpty == false, "symbol \(index)")
            precondition(symbol.size == symbols[0].size, "symbol \(index): \(symbol.size)")
            precondition(close(max(drawn.width, drawn.height), max(home.width, home.height), within: 1), "symbol \(index): \(drawn), Home \(home)")
            precondition(close(drawn.midX, symbol.size.width, within: 0.5) && close(drawn.midY, symbol.size.height, within: 0.5), "symbol \(index) is not in the middle: \(drawn)")
        }
        let share = home.width / 2 / Controller.titlebarButtonSide
        precondition(share > 0.6 && share < 0.72, "Home takes \(share) of its button")
    }

    // MARK: - Title Bar

    @MainActor
    static func emptyToolbar() -> NSToolbar {
        let toolbar = NSToolbar(identifier: "machine-window-tests")
        toolbar.displayMode = .iconOnly
        return toolbar
    }

    /// The title bar's height in a window of the system's own.
    @MainActor
    static func systemTitlebarHeight(_ style: NSWindow.ToolbarStyle) -> CGFloat {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.toolbar = emptyToolbar()
        window.toolbarStyle = style
        return window.frame.height - window.contentRect(forFrameRect: window.frame).height
    }

    @MainActor
    static func frameInWindow(_ view: NSView) -> NSRect {
        view.convert(view.bounds, to: nil)
    }

    @MainActor
    static func windowButtons(_ window: NSWindow) -> [NSRect] {
        [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].map { frameInWindow(window.standardWindowButton($0)!) }
    }

    @MainActor
    static func testTitlebar(_ machine: Machine) {
        let opened = open(machine)
        defer { opened.close() }
        let window = opened.window, content = window.contentRect(forFrameRect: window.frame)
        let height = window.frame.height - content.height
        precondition(close(height, systemTitlebarHeight(.unifiedCompact)), "\(machine.name): title bar \(height)")
        precondition(
            close(opened.picture.width, content.width, within: 1) && close(opened.picture.height, content.height, within: 1),
            "\(machine.name): the window does not fit its picture, \(opened.picture.size) in \(content.size)",
        )

        // One gap between the window buttons, also right after AppKit put them
        // back for a new subtitle.
        for version in ["27.0.1", "27.0.2", "27.0.3"] {
            let buttons = windowButtons(window), gap = VPhoneVirtualMachineWindowController.titlebarSpacing
            precondition(close(buttons[0].minX, gap), "\(machine.name): \(buttons)")
            precondition(close(buttons[1].minX - buttons[0].maxX, gap) && close(buttons[2].minX - buttons[1].maxX, gap), "\(machine.name): \(buttons)")
            opened.control.guestIOSVersion = version
            opened.controller.updateSubtitle(control: opened.control)
        }

        // The buttons at the right are as far from the edge as from the top.
        let buttons = [opened.controller.homeButton, opened.controller.foldButton].compactMap(\.self).map(frameInWindow)
        precondition(buttons.count == (machine.isHomePod ? 0 : machine.isFoldable ? 2 : 1))
        for button in buttons {
            let top = window.frame.height - button.maxY
            precondition(close(button.width, button.height) && close(button.minY - content.height, top), "\(machine.name): \(button)")
            if button == buttons.last {
                precondition(close(window.frame.width - button.maxX, top), "\(machine.name): \(button)")
            }
        }
        // The bezel is not drawn here, only the symbol, at its own size.
        if let home = opened.controller.homeButton {
            let drawn = ink(home.bounds.size) { home.cacheDisplay(in: home.bounds, to: $0) }
            let symbol = ink(home.image!)
            precondition(close(drawn.width, symbol.width, within: 1), "\(machine.name): Home's symbol is drawn at \(drawn), not \(symbol)")
        }
        // The name and what is under it stay in the title bar.
        let title = frameInWindow(opened.controller.subtitleLabel!.superview!)
        precondition(title.minY > content.height && title.maxY < window.frame.height, "\(machine.name): \(title)")
        precondition(close(title.midY, windowButtons(window)[0].midY, within: 1))
    }

    /// A name too long for the window ends before the buttons, and is gone
    /// where only its "…" would be left. The window keeps it.
    @MainActor
    static func testNarrowWindow() {
        for machine in [Machine.duo, .watch] {
            let opened = open(machine, name: "A machine with a name that is much too long for its window")
            defer { opened.close() }
            for width in [300, 150, 215] as [CGFloat] {
                opened.window.setFrame(NSRect(origin: opened.window.frame.origin, size: NSSize(width: width, height: 400)), display: true)
                settle()
                for label in [opened.controller.titleLabel!, opened.controller.subtitleLabel!] {
                    precondition(label.isHidden == (width == 150), "\(machine.name) at \(width): \(label.stringValue)")
                    precondition(label.isHidden || label.frame.width >= 30, "\(machine.name) at \(width): \(label.frame)")
                }
                precondition(opened.window.title.hasSuffix("its window"))
                guard width != 150 else { continue }
                let title = frameInWindow(opened.controller.subtitleLabel!.superview!)
                let button = frameInWindow(opened.controller.homeButton!), zoom = windowButtons(opened.window)[2]
                precondition(title.minX > zoom.maxX && title.maxX < button.minX, "\(machine.name) at \(width): \(title), \(button)")
            }
        }
    }

    /// The name takes no click for itself: the title bar moves the window there
    /// as well.
    @MainActor
    static func testTitlebarMouse() {
        let opened = open(.iPhone)
        defer { opened.close() }
        let frame = opened.window.contentView!.superview!
        let title = frameInWindow(opened.controller.subtitleLabel!.superview!)
        for point in [NSPoint(x: title.midX, y: title.midY), NSPoint(x: title.midX, y: opened.window.frame.height - 3)] {
            var hit = frame.hitTest(point)
            precondition(hit != nil && !(hit is NSButton))
            while let view = hit, view !== frame {
                precondition(view.mouseDownCanMoveWindow, "\(view) keeps the title bar from moving the window")
                hit = view.superview
            }
        }
    }

    // MARK: - Turns

    /// A window turned and turned back is where it was, at every size, also
    /// when the way back begins before the turn is over.
    @MainActor
    static func testTurns(_ machine: Machine) {
        let opened = open(machine)
        defer { opened.close() }
        let window = opened.window, controller = opened.controller, visible = window.screen!.visibleFrame
        let shape = window.contentAspectRatio, least = window.contentMinSize
        func place(_ width: CGFloat) -> NSRect {
            let size = NSSize(width: width, height: max((width * shape.height / shape.width).rounded(), least.height.rounded(.up)))
            let content = NSRect(x: (visible.midX - size.width / 2).rounded(), y: (visible.midY - size.height / 2).rounded(), width: size.width, height: size.height)
            window.setFrame(window.frameRect(forContentRect: content), display: true)
            settle(0.01)
            return window.frame
        }
        // An iPhone Duo's least width on its side is 392: narrower windows
        // must not be made wider before they turn.
        for width in [271, 280, 291, 315, 340, 361, 391, 392] as [CGFloat] {
            let before = place(width)
            var turned: NSRect?
            for turn in 1 ... 5 {
                controller.applyOrientation(.landscapeLeft, to: window, force: true)
                turned = turned ?? window.frame
                precondition(window.frame == turned && window.frame.width > before.width, "\(machine.name) at \(width), \(turn): turned to \(window.frame), not \(turned!)")
                controller.applyOrientation(.portrait, to: window, force: true)
                precondition(window.frame == before, "\(machine.name) at \(width), \(turn): \(window.frame), not \(before)")
            }
        }

        let before = place(315)
        controller.applyOrientation(.landscapeLeft, to: window, force: true)
        let turned = window.frame
        controller.applyOrientation(.portrait, to: window, force: true)
        for seconds in [0.02, 0.1, 0.15, 0.175, 0.25] {
            controller.applyOrientation(.landscapeLeft, to: window)
            settle(seconds)
            controller.applyOrientation(.portrait, to: window)
            settle(0.5)
            precondition(window.frame == before, "\(machine.name), back after \(seconds) s: \(window.frame), not \(before)")
        }
        // To the other side on the way: the same window, all the way there.
        controller.applyOrientation(.landscapeLeft, to: window)
        settle(0.15)
        controller.applyOrientation(.landscapeRight, to: window)
        settle(0.5)
        precondition(window.frame == turned, "\(machine.name), to the other side: \(window.frame), not \(turned)")
    }

    // MARK: - Device Frame

    /// Shows the device or takes it away, to the end or for some seconds, and
    /// returns what could be seen on the way: the window, the guest's screen and
    /// how far the device had come in.
    @MainActor
    static func switchDevice(_ opened: Opened, _ enabled: Bool, for seconds: Double? = nil) -> [(window: NSRect, picture: NSRect, reveal: CGFloat)] {
        let container = opened.controller.displayContainer!, start = Date()
        opened.controller.setDeviceFrameDisplay(enabled)
        var seen: [(NSRect, NSRect, CGFloat)] = []
        repeat {
            settle(0.004)
            seen.append((opened.window.frame, opened.picture, container.frameView.reveal))
        } while container.isRevealing && -start.timeIntervalSinceNow < seconds ?? 5
        let took = -start.timeIntervalSinceNow
        precondition(took < 1, "the device took \(took) s in \(seen.count) steps")
        return seen
    }

    @MainActor
    static func distance(_ a: NSRect, _ b: NSRect) -> CGFloat {
        max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.maxX - b.maxX), abs(a.maxY - b.maxY))
    }

    @MainActor
    static func openForDevice(_ machine: Machine, _ orientation: VPhoneDisplayOrientation, height: CGFloat) -> Opened {
        let opened = open(machine)
        opened.control.turned?(orientation)
        opened.controller.applyOrientation(orientation, to: opened.window, force: true)
        // An iPhone Duo's window has a least size, and begins at it here.
        let shape = opened.window.contentAspectRatio, least = opened.window.contentMinSize
        let size = NSSize(width: (height * shape.width / shape.height).rounded(), height: height)
        let content = NSRect(x: 420, y: 260, width: max(size.width, least.width.rounded(.up)), height: max(size.height, least.height.rounded(.up)))
        opened.window.setFrame(opened.window.frameRect(forContentRect: content), display: true)
        settle()
        return opened
    }

    /// The window grows around the guest's screen, which stays where it is and
    /// is not laid out again on the way. Back and forth ends where it began,
    /// also from half way.
    @MainActor
    static func testDeviceFrame(_ machine: Machine, _ orientation: VPhoneDisplayOrientation) {
        let name = "\(machine.name) \(orientation)"
        let opened = openForDevice(machine, orientation, height: orientation.isSideways ? 260 : 380)
        defer { opened.close() }
        let alone = opened.window.frame, picture = opened.picture, container = opened.controller.displayContainer!
        var around: NSRect?
        for turn in 1 ... 3 {
            for enabled in [true, false] {
                let laidOut = opened.controller.captureView!.layouts
                let seen = switchDevice(opened, enabled)
                let off = seen.map { distance($0.picture, picture) }.max()!
                precondition(off < 1, "\(name), \(turn): the screen moved by \(off)")
                precondition(seen.contains { $0.reveal > 0.1 && $0.reveal < 0.9 }, "\(name): the device came in at once")
                let sizes = seen.map(\.window.width)
                precondition(Set(sizes).count > 2, "\(name), \(enabled): the window changed at once, \(sizes)")
                precondition(sizes == sizes.sorted(by: enabled ? { $0 < $1 } : { $0 > $1 }), "\(name): the window went back and forth, \(sizes)")
                // Once at each end, for what whole pixels are off by.
                precondition(opened.controller.captureView!.layouts - laidOut <= 2, "\(name): the guest's screen was laid out on the way")
                precondition(!container.isRevealing && container.frameView.reveal == 1 && (container.frameView.deviceFrame != nil) == enabled)
                if enabled {
                    around = around ?? opened.window.frame
                    precondition(opened.window.frame.width > alone.width + 8 && opened.window.frame == around, "\(name): \(opened.window.frame)")
                    precondition(opened.window.titlebarSeparatorStyle == .none)
                } else {
                    precondition(opened.window.frame == alone, "\(name), \(turn): the window is \(opened.window.frame), not \(alone)")
                    precondition(opened.window.titlebarSeparatorStyle == .automatic)
                }
            }
        }
        // A second click before the device is all there, and a third.
        let half = switchDevice(opened, true, for: 0.14)
        precondition(container.isRevealing && half.last!.reveal > 0 && half.last!.reveal < 1, "\(name): \(half.last!.reveal)")
        let back = switchDevice(opened, false)
        precondition(back[0].reveal <= half.last!.reveal && distance(back[0].window, half.last!.window) < 6, "\(name): a jump at the second click")
        precondition(opened.window.frame == alone && distance(opened.picture, picture) < 1, "\(name): \(opened.window.frame), not \(alone)")
        _ = switchDevice(opened, true, for: 0.1)
        _ = switchDevice(opened, false, for: 0.1)
        _ = switchDevice(opened, true)
        let device = container.deviceFrame
        precondition(opened.window.frame == around && distance(opened.picture, picture) < 1, "\(name): \(opened.window.frame), not \(around!)")
        // A turn begins when the device is gone, and fits the window to whole
        // points once more.
        opened.controller.setDeviceFrameDisplay(false)
        opened.controller.applyOrientation(orientation, to: opened.window, force: true)
        precondition(!container.isRevealing && container.frameView.deviceFrame == nil, "\(name): the device is still there")
        precondition(distance(opened.window.frame, alone) <= 1, "\(name): \(opened.window.frame), not \(alone)")
        // Without an animation it is there at once, at the same place.
        opened.window.setFrame(alone, display: false)
        container.showDevice(device, within: .zero, animated: false)
        precondition(!container.isRevealing && opened.window.frame == around && distance(opened.picture, picture) < 1, "\(name): \(opened.window.frame)")
    }

    /// A window as large as the Mac's screen allows has no room for the device
    /// around the same picture: the picture gets smaller, in steps, and is as
    /// large as before when the device goes.
    @MainActor
    static func testDeviceFrameWithoutRoom(_ machine: Machine) {
        let opened = openForDevice(machine, .portrait, height: 400)
        defer { opened.close() }
        let window = opened.window, visible = window.screen!.visibleFrame
        let bar = window.frame.height - window.contentRect(forFrameRect: window.frame).height, shape = window.contentAspectRatio
        let height = visible.height - bar
        window.setFrame(NSRect(x: visible.midX - 200, y: visible.minY, width: (height * shape.width / shape.height).rounded(), height: visible.height), display: true)
        settle()
        let alone = window.frame, before = opened.picture, seen = switchDevice(opened, true)
        precondition(visible.insetBy(dx: -1, dy: -1).contains(window.frame), "\(machine.name): \(window.frame) is not in \(visible)")
        precondition(opened.picture.height < before.height - 4 && window.frame.contains(opened.picture))
        let heights = seen.map(\.picture.height)
        precondition(zip(heights, heights.dropFirst()).allSatisfy { $0 >= $1 - 1 }, "\(machine.name): \(heights)")
        precondition(heights.contains { $0 < before.height - 1 && $0 > opened.picture.height + 1 }, "\(machine.name): the picture changed at once, \(heights)")

        // Nobody touched the window: it is the one from before, every time.
        let around = window.frame, small = opened.picture
        for turn in 1 ... 5 {
            _ = switchDevice(opened, false)
            precondition(window.frame == alone, "\(machine.name), \(turn): the window is \(window.frame), not \(alone)")
            precondition(distance(opened.picture, before) < 1, "\(machine.name), \(turn): the picture is \(opened.picture), not \(before)")
            _ = switchDevice(opened, true)
            precondition(window.frame == around && distance(opened.picture, small) < 1, "\(machine.name), \(turn): \(window.frame), not \(around)")
        }
        // An iPhone Duo opened, closed or asked again meanwhile: the same.
        for unfolded in machine.isFoldable ? [true, true, false, false] : [] {
            let around = window.frame
            opened.controller.setDuoUnfolded(unfolded)
            settle()
            precondition(window.frame == around, "\(machine.name), unfolded \(unfolded): the window is \(window.frame), not \(around)")
            _ = switchDevice(opened, false)
            precondition(window.frame == alone && distance(opened.picture, before) < 1, "\(machine.name), unfolded \(unfolded): \(window.frame), not \(alone)")
            _ = switchDevice(opened, true)
        }
        // Moved or resized with the device, it keeps the picture it has.
        window.setFrameOrigin(NSPoint(x: around.minX + 30, y: around.minY))
        settle()
        let moved = opened.picture
        _ = switchDevice(opened, false)
        precondition(distance(opened.picture, moved) <= 1 && window.frame.height < alone.height, "\(machine.name), moved: \(window.frame), \(opened.picture), not \(moved)")
        window.setFrame(alone, display: true)
        settle()
        _ = switchDevice(opened, true)
        let content = window.contentRect(forFrameRect: window.frame)
        window.setFrame(window.frameRect(forContentRect: content.insetBy(dx: content.width * 0.1, dy: content.height * 0.1)), display: true)
        settle()
        let resized = opened.picture
        _ = switchDevice(opened, false)
        precondition(distance(opened.picture, resized) <= 1 && window.frame.height < around.height, "\(machine.name), resized: \(window.frame), \(opened.picture), not \(resized)")
    }

    /// With Reduce Motion the device is there at once, as it is when the window
    /// opens with it.
    @MainActor
    static func testDeviceFrameAtOnce(_ machine: Machine) {
        let opened = openForDevice(machine, .portrait, height: 380), container = opened.controller.displayContainer!
        let alone = opened.window.frame, picture = opened.picture
        _ = switchDevice(opened, true)
        let around = opened.window.frame
        _ = switchDevice(opened, false)
        let own = #selector(getter: NSWorkspace.accessibilityDisplayShouldReduceMotion)
        let setting = class_getInstanceMethod(NSWorkspace.self, own)!, stand = class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.reducesMotionInTests))!
        method_exchangeImplementations(setting, stand)
        for enabled in [true, false] {
            opened.controller.setDeviceFrameDisplay(enabled)
            precondition(!container.isRevealing && container.frameView.reveal == 1, "\(machine.name): Reduce Motion has an animation")
            precondition(opened.window.frame == (enabled ? around : alone) && distance(opened.picture, picture) < 1, "\(machine.name): \(opened.window.frame)")
        }
        method_exchangeImplementations(setting, stand)
        opened.close()

        VPhoneDeviceFrameDisplay.isEnabled = true
        defer { VPhoneDeviceFrameDisplay.isEnabled = false }
        // `open` waits for less than an animation takes.
        let framed = open(machine)
        defer { framed.close() }
        let shown = framed.controller.displayContainer!
        precondition(!shown.isRevealing && shown.frameView.reveal == 1 && shown.frameView.deviceFrame != nil, "\(machine.name): the window opens with an animation")
        precondition(framed.window.titlebarSeparatorStyle == .none)
    }

    // MARK: - Saved Frame

    /// A frame saved under the taller title bar leaves the guest's screen
    /// where it was, and the window opens there again afterwards.
    @MainActor
    static func testSavedFrame(_ machine: Machine) {
        let first = open(machine)
        let content = first.window.contentRect(forFrameRect: first.window.frame), shape = first.window.contentAspectRatio
        first.close()
        let scene = "vphone-scene-\(scene(machine))"
        NSWindow.removeFrame(usingName: "\(scene)-compact")

        // Two thirds of the size, elsewhere, as an older version saves it.
        let height = (content.height * 2 / 3).rounded()
        let picture = NSRect(x: 210, y: 160, width: (height * shape.width / shape.height).rounded(), height: height)
        let old = NSWindow(contentRect: picture, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        old.isReleasedWhenClosed = false
        old.toolbar = emptyToolbar()
        old.toolbarStyle = .unified
        old.setFrame(old.frameRect(forContentRect: picture), display: false)
        old.saveFrame(usingName: scene)

        for launch in ["first", "second"] {
            let opened = open(machine)
            let now = opened.picture
            opened.close()
            precondition(
                close(now.minX, picture.minX, within: 1) && close(now.minY, picture.minY, within: 1)
                    && close(now.width, picture.width, within: 1) && close(now.height, picture.height, within: 1),
                "\(machine.name), \(launch) launch: the screen moved from \(picture) to \(now)",
            )
        }
        NSWindow.removeFrame(usingName: scene)
        NSWindow.removeFrame(usingName: "\(scene)-compact")
    }
}

extension NSWorkspace {
    @objc func reducesMotionInTests() -> Bool {
        true
    }
}
