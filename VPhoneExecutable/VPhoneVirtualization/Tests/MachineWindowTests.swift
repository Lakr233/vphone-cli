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
        static let all = [
            iPhone, duo, watch,
            Machine(device: .iPad16_1, family: .iPad),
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
