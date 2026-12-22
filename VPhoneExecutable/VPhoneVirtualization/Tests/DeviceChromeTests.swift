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
    var enclosingDisplayRotation: CGFloat?
    var activePanelPixels: CGSize?
    var screenScale: CGFloat = 3
    var points = [CGPoint]()
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) { points.append(convert(event.locationInWindow, from: nil)) }
    override func mouseDragged(with event: NSEvent) { points.append(convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) { points.append(convert(event.locationInWindow, from: nil)) }
}

@main
@MainActor
struct DeviceChromeTests {
    static func main() async throws {
        _ = NSApplication.shared
        let missing = await VPhoneDeviceChrome.prepare(
            productType: "iPhone17,3", pixels: CGSize(width: 1179, height: 2556),
            developerRoot: URL(fileURLWithPath: "/nonexistent")
        )
        precondition(missing == nil)
        let screen = VPhoneVirtualMachineView()
        let plain = VPhoneDisplayContainerView(displayView: screen)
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
            precondition(["iPad16,1", "iPad16,2"].contains(wifi?.model.modelIdentifier ?? ""))
        }
        for device in [VPhoneGuestDevice.iPhone17_3, .iPhone14_6] {
            let pixels = CGSize(width: device.screen.width, height: device.screen.height)
            let mismatch = await VPhoneDeviceChrome.prepare(productType: device.productType, pixels: CGSize(width: 32, height: 32))
            precondition(mismatch == nil)
            guard let chrome = await VPhoneDeviceChrome.prepare(productType: device.productType, pixels: pixels) else {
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
        print("Device chrome tests passed")
    }

    static func verify(_ chrome: DeviceChrome) async throws {
        let screen = VPhoneVirtualMachineView()
        screen.screenScale = chrome.model.displayScale
        screen.wantsLayer = true
        screen.layer?.backgroundColor = NSColor.systemBlue.cgColor
        var buttons = VPhoneChromeButtons()
        var events = [VPhoneChromeButtons.Event]()
        let container = VPhoneDisplayContainerView(displayView: screen, chrome: chrome) { key, phase in
            if let event = buttons.handle(key, phase: phase) { events.append(event) }
        }
        container.panelSize = chrome.model.screenSize
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: chrome.size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        window.alphaValue = 0
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        func send(_ type: NSEvent.EventType, at point: CGPoint) {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            window.sendEvent(event)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
        }
        for orientation in VPhoneDisplayOrientation.allCases {
            let scale: CGFloat = orientation.isSideways ? 0.5 : 0.75
            let size = orientation.displayedSize(panel: chrome.size)
            window.setContentSize(CGSize(width: size.width * scale, height: size.height * scale))
            container.turn(to: orientation, windowFrame: nil, animated: false)
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(180))
            func location(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                let point = orientation.screenPoint(fromPanel: CGPoint(x: x, y: chrome.size.height - y), panel: chrome.size)
                return CGPoint(x: point.x * scale, y: point.y * scale)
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
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let center = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)!
        let corner = bitmap.colorAt(x: 1, y: 1)!
        precondition(dark ? center.blueComponent < 0.1 : center.blueComponent > 0.8)
        precondition(corner.blueComponent < 0.3)
    }
}
