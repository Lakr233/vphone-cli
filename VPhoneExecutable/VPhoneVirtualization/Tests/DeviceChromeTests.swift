//
//  DeviceChromeTests.swift
//  VPhoneVirtualMachineKit
//
//  Created by Phineas Guo on 2026/12/22.
//

import AppKit
import DeviceChromeKit
import VPhoneCoreKit

// Stand in for the Metal view without starting a hypervisor.
final class VPhoneVirtualMachineView: NSView {
    weak var chromeState: VPhoneChromeState?
    var enclosingDisplayRotation: CGFloat?
    var activePanelPixels: CGSize?
    var screenScale: CGFloat = 3
    var points = [CGPoint]()
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { record(event) }
    override func mouseDragged(with event: NSEvent) { record(event) }
    override func mouseUp(with event: NSEvent) { record(event) }
    private func record(_ event: NSEvent) {
        guard chromeState?.isDuplicate(event) != true else { return }
        points.append(convert(event.locationInWindow, from: nil))
    }
}

// An invisible test window should accept the first click without activating the app.
private final class VPhoneChromeTestWindow: NSWindow {
    override var canBecomeKey: Bool { false }
}

@main
@MainActor
struct DeviceChromeTests {
    private static let expectedTitlebarSpacing: CGFloat = 8

    static func main() async throws {
        _ = NSApplication.shared
        let missing = await VPhoneDeviceChrome.prepare(
            productType: "iPhone17,3", pixels: CGSize(width: 1179, height: 2556),
            developerRoot: URL(fileURLWithPath: "/nonexistent")
        )
        precondition(missing == nil)
        let screen = VPhoneVirtualMachineView()
        let plain = VPhoneDisplayContainerView(displayView: screen)
        precondition(plain.layer?.backgroundColor == NSColor.black.cgColor)
        plain.panelSize = CGSize(width: 300, height: 600)
        plain.frame.size = CGSize(width: 600, height: 300)
        plain.turn(to: .landscapeLeft, windowFrame: nil, animated: false)
        precondition(abs(screen.bounds.width - 300) < 0.01 && abs(screen.bounds.height - 600) < 0.01)
        precondition(screen.enclosingDisplayRotation == 270)

        let unknown = await VPhoneDeviceChrome.prepare(
            productType: "Unknown1,1", pixels: CGSize(width: 1179, height: 2556)
        )
        precondition(unknown == nil)
        let profiles = (try? DeviceModel.installed()) ?? []
        if let tablet = profiles.first(where: { $0.modelIdentifier == "iPad16,2" }),
           (try? DeviceChrome(model: tablet)) != nil {
            let wifi = await VPhoneDeviceChrome.prepare(
                productType: "iPad16,1", pixels: CGSize(width: 1488, height: 2266)
            )
            precondition(["iPad16,1", "iPad16,2"].contains(wifi?.panel(at: 0).model.modelIdentifier ?? ""))
        }
        for device in [VPhoneGuestDevice.iPhone17_3, .iPhone14_6] {
            let pixels = CGSize(width: device.screen.width, height: device.screen.height)
            let mismatch = await VPhoneDeviceChrome.prepare(productType: device.productType, pixels: CGSize(width: 32, height: 32))
            precondition(mismatch == nil)
            guard case .single(let chrome) = await VPhoneDeviceChrome.prepare(productType: device.productType, pixels: pixels) else {
                precondition(!profiles.contains {
                    $0.modelIdentifier == device.productType && (try? DeviceChrome(model: $0)) != nil
                })
                print("Skipping unavailable profile: \(device.productName)")
                continue
            }
            let names = Set(chrome.buttons.map(\.name))
            precondition(names.isSuperset(of: ["power", "volume-up", "volume-down"]))
            precondition(device == .iPhone14_6 ? names.isSuperset(of: ["home", "mute"]) : names.contains("action"))
            var buttons = VPhoneChromeButtons()
            let power = chrome.buttons.first { $0.name == "power" }!
            precondition(buttons.handle(power, phase: .down)?.down == true)
            precondition(buttons.handle(power, phase: .down) == nil)
            precondition(buttons.release()?.down == false)
            precondition(buttons.handle(power, phase: .up) == nil)
            precondition(buttons.release() == nil)
            try await verify(chrome)
        }
        if let pair = try? DeviceFoldableChrome(models: profiles) {
            let product = pair.cover.model.modelIdentifier
            let mismatch = await VPhoneDeviceChrome.prepare(productType: product, pixels: CGSize(width: 1, height: 100))
            precondition(mismatch == nil)
            guard case .duo(let prepared) = await VPhoneDeviceChrome.prepare(
                productType: product, pixels: CGSize(width: 1398, height: 2034)
            ) else { preconditionFailure("Missing Duo profiles") }
            try await verifyDuo(prepared, flat: true)
            if DeviceFoldableChrome.is3DAvailable {
                try await verifyDuo(prepared, flat: false)
            }
        }
        print("Device chrome tests passed")
    }

    static func verifyDuo(_ pair: DeviceFoldableChrome, flat: Bool) async throws {
        let screen = VPhoneVirtualMachineView()
        screen.wantsLayer = true
        screen.layer?.backgroundColor = NSColor.systemBlue.cgColor
        var keys = [String]()
        let container = VPhoneDisplayContainerView(displayView: screen, chrome: .duo(pair)) { button, phase in
            keys.append("\(button.name):\(phase)")
        }
        let state = container.chromeState!
        if flat { state.fallbackReason = "test flat renderer" }
        container.panelSize = pair.cover.model.screenSize
        container.backingPanelSize = container.panelSize
        precondition(state.panel.model.id == pair.cover.model.id)
        precondition(container.setDuoHinge(.nan) == nil && state.hinge == 0)
        precondition(container.setDuoHinge(4.99) == nil)
        precondition(container.setDuoHinge(5) == pair.inner.size)
        precondition(container.setDuoHinge(30) == nil && state.hinge == 30)
        precondition(container.setDuoHinge(-1) == pair.cover.size && state.hinge == 0)
        let window = VPhoneChromeTestWindow(
            contentRect: CGRect(origin: .zero, size: pair.cover.size),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = container
        container.configureWindowBackground(in: window)
        window.setFrameOrigin(CGPoint(x: (NSScreen.main?.frame.maxX ?? 1000) - 2, y: 5))
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func send(_ type: NSEvent.EventType, at point: CGPoint) async throws {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            NSApp.sendEvent(event)
            try await Task.sleep(for: .milliseconds(40))
        }
        for degrees in [0.0, 100, 120, 180, 0] {
            let closed = degrees == 0
            let panel = closed ? pair.cover : pair.inner
            let orientation: VPhoneDisplayOrientation = closed ? .portrait : .landscapeLeft
            _ = container.setDuoHinge(degrees)
            window.setContentSize(orientation.displayedSize(panel: panel.size))
            container.turn(to: orientation, windowFrame: nil, animated: false)
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(flat ? 260 : 2200))
            precondition(state.panel.model.id == panel.model.id)
            precondition(screen.window === window, "Missing live screen at \(degrees)°")
            precondition(screen.activePanelPixels == CGSize(width: 1398, height: 2034))
            precondition((state.fallbackReason != nil) == flat, state.fallbackReason ?? "Unexpected 3D")
            if flat { verifyScreen(in: container) }
            if degrees == 0 && window.firstResponder !== screen { precondition(window.makeFirstResponder(screen)) }
            screen.points.removeAll()
            let center = CGPoint(x: container.bounds.midX, y: container.bounds.midY - expectedTitlebarSpacing / 2)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
                let point = type == .leftMouseDown ? center : CGPoint(x: center.x + 50, y: center.y + 35)
                try await send(type, at: point)
            }
            precondition(screen.points.count == 3, "Duo \(flat ? "flat" : "3D") \(degrees)°: \(screen.points)")
            precondition(abs(screen.points[0].x - screen.bounds.midX) < screen.bounds.width * 0.15)
            precondition(abs(screen.points[0].y - screen.bounds.midY) < screen.bounds.height * 0.15)
            let movement = orientation.screenVector(fromPanel: CGPoint(
                x: screen.points[1].x - screen.points[0].x, y: screen.points[1].y - screen.points[0].y
            ))
            precondition(movement.x > 0 && movement.y > 0, "Incorrect drag direction: \(movement)")
            if degrees == 120 {
                let size = orientation.displayedSize(panel: panel.size)
                let scale = (container.bounds.height - expectedTitlebarSpacing) / size.height
                let power: CGPoint
                if flat {
                    let key = panel.buttons.first { $0.name == "power" }!
                    power = CGPoint(x: center.x + (size.width / 2 - key.frame.midY) * scale,
                                    y: center.y + (size.height / 2 - key.frame.midX) * scale)
                } else {
                    // Projected power control on the pinned 120° Duo model.
                    power = CGPoint(x: container.bounds.width * 0.866, y: container.bounds.height * 0.58)
                }
                try await send(.leftMouseDown, at: power)
                try await send(.leftMouseUp, at: power)
                precondition(keys == ["power:down", "power:up", "power:click"], "Duo power \(keys)")
                precondition(screen.points.count == 3)
            }
            print("Duo \(flat ? "flat" : "3D") \(degrees)°: \(panel.model.id), \(screen.bounds.size), \(screen.points[0])")
        }
        if !flat {
            state.fallbackReason = "test runtime failure"
            // Let the retired scene finish its asynchronous RealityKit work
            // before the standalone test process tears down USD.
            try await Task.sleep(for: .seconds(2))
            precondition(screen.window === window)
            verifyScreen(in: container)
            container.isScreenDark = true
            try await Task.sleep(for: .milliseconds(100))
            verifyScreen(in: container, dark: true)
        }
    }

    static func verify(_ chrome: DeviceChrome) async throws {
        let screen = VPhoneVirtualMachineView()
        screen.screenScale = chrome.model.displayScale
        screen.wantsLayer = true
        screen.layer?.backgroundColor = NSColor.systemBlue.cgColor
        var buttons = VPhoneChromeButtons()
        var events = [VPhoneChromeButtons.Event]()
        let container = VPhoneDisplayContainerView(displayView: screen, chrome: .single(chrome)) { key, phase in
            if let event = buttons.handle(key, phase: phase) { events.append(event) }
        }
        container.panelSize = chrome.model.screenSize
        let window = VPhoneChromeTestWindow(
            contentRect: CGRect(origin: .zero, size: chrome.size),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.toolbar = NSToolbar(identifier: "vphone-toolbar")
        window.toolbarStyle = .unified
        container.configureWindowBackground(in: window)
        window.alphaValue = 0
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        precondition(!window.isOpaque && window.backgroundColor.alphaComponent == 0)
        precondition(window.hasShadow)
        precondition(!window.titlebarAppearsTransparent && window.toolbar?.isVisible == true)
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            let button = window.standardWindowButton(kind)!
            let center = CGPoint(x: button.frame.midX, y: button.frame.midY)
            precondition(!button.isHidden && button.hitTest(center) === button)
        }
        func send(_ type: NSEvent.EventType, at point: CGPoint) {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            window.sendEvent(event)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
        }
        for orientation in VPhoneDisplayOrientation.allCases {
            window.appearance = NSAppearance(named: orientation.isSideways ? .darkAqua : .aqua)
            let windowScale: CGFloat = orientation.isSideways ? 0.5 : 0.75
            let size = orientation.displayedSize(panel: chrome.size)
            window.setContentSize(CGSize(width: size.width * windowScale, height: size.height * windowScale))
            container.turn(to: orientation, windowFrame: nil, animated: false)
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(180))
            let height = container.bounds.height - expectedTitlebarSpacing
            let scale = min(container.bounds.width / size.width, height / size.height)
            func location(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                let point = orientation.screenPoint(fromPanel: CGPoint(x: x, y: chrome.size.height - y), panel: chrome.size)
                return CGPoint(
                    x: container.bounds.midX + (point.x - size.width / 2) * scale,
                    y: height / 2 + (point.y - size.height / 2) * scale
                )
            }
            let rect = chrome.screenFrame
            let start = location(rect.minX + rect.width / 4, rect.minY + rect.height / 3)
            let end = location(rect.midX, rect.midY)
            precondition(window.makeFirstResponder(screen))
            screen.points.removeAll()
            send(.leftMouseDown, at: start)
            send(.leftMouseDragged, at: end)
            send(.leftMouseUp, at: end)
            verifyScreen(in: container)
            precondition(screen.points.count == 3)
            precondition(abs(screen.points[0].x - screen.bounds.width / 4) < 2)
            precondition(abs(screen.points[0].y - screen.bounds.height * 2 / 3) < 2)
            precondition(abs(screen.points[2].x - screen.bounds.midX) < 2)
            precondition(abs(screen.points[2].y - screen.bounds.midY) < 2)
            for key in chrome.buttons {
                let point = location(key.frame.midX, key.frame.midY)
                events.removeAll()
                send(.leftMouseDown, at: point)
                precondition(events.map(\.down) == (key.type == "switch" ? [] : [true]))
                send(.leftMouseUp, at: point)
                let expected: [Bool?] = key.type == "switch" ? [nil] : [true, false]
                precondition(events == expected.map {
                    .init(page: UInt32(key.usagePage), usage: UInt32(key.usage), down: $0)
                }, "\(key.name) \(events)")
                if orientation == .portrait {
                    events.removeAll()
                    send(.leftMouseDown, at: point)
                    send(.leftMouseDragged, at: end)
                    send(.leftMouseUp, at: end)
                    precondition(events.map(\.down) == (key.type == "switch" ? [] : [true, false]))
                }
                precondition(screen.points.count == 3)
            }
            container.isScreenDark = true
            try await Task.sleep(for: .milliseconds(70))
            verifyScreen(in: container, dark: true)
            send(.leftMouseDown, at: end)
            send(.leftMouseUp, at: end)
            precondition(screen.points.count == 5)
            precondition(window.firstResponder === screen)
            container.isScreenDark = false
        }
    }

    static func verifyScreen(in view: NSView, dark: Bool = false) {
        // Sample the full window so a background behind the content also fails the test.
        let frame = view.superview!
        let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds)!
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        let titleHeight = bitmap.pixelsHigh - Int(view.convertToBacking(view.bounds).height.rounded())
        let midX = bitmap.pixelsWide / 2
        precondition(titleHeight > 2)
        let title = bitmap.colorAt(x: midX, y: titleHeight / 2)!
        let border = bitmap.colorAt(x: midX, y: titleHeight - 1)!
        precondition(title.alphaComponent > 0.99 && border.alphaComponent > 0.99)
        precondition(border != title)
        let gap = Int(expectedTitlebarSpacing * view.window!.backingScaleFactor)
        for y in titleHeight ..< titleHeight + gap {
            precondition(bitmap.colorAt(x: midX, y: y)!.alphaComponent == 0)
        }
        let center = bitmap.colorAt(x: midX, y: (bitmap.pixelsHigh + titleHeight) / 2)!
        precondition(center.alphaComponent > 0.99)
        precondition(dark ? center.blueComponent < 0.1 : center.blueComponent > 0.8)
        for x in [1, bitmap.pixelsWide - 2] {
            for y in [1, titleHeight - 2] {
                precondition(bitmap.colorAt(x: x, y: y)!.alphaComponent == 0)
            }
            for y in [titleHeight + 1, bitmap.pixelsHigh - 2] {
                precondition(bitmap.colorAt(x: x, y: y)!.alphaComponent == 0)
            }
        }
    }
}
