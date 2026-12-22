//
//  VPhoneDeviceChrome.swift
//  VPhoneVirtualMachineKit
//
//  Created by Phineas Guo on 2026/12/22.
//

import DeviceChromeKit
import SwiftUI
import VPhoneCoreKit

enum VPhoneDeviceChrome {
    /// The global probe can succeed with only a watch installed. Check the actual
    /// guest and panel as well, including the two different displays of a Duo.
    static func prepare(
        productType: String, pixels: CGSize,
        developerRoot: URL = URL(fileURLWithPath: "/Library/Developer")
    ) async -> DeviceChrome? {
        await Task.detached(priority: .userInitiated) { () -> DeviceChrome? in
            guard pixels.width > 0, pixels.height > 0,
                  DeviceChrome.isAvailable(developerRoot: developerRoot),
                  let models = try? DeviceModel.installed(developerRoot: developerRoot)
            else { return nil }

            let guest = VPhoneGuestDevice.named(productType)
            for model in models {
                guard model.modelIdentifier == productType || guest?.productType == model.modelIdentifier
                    || sharesPadCase(guest, with: model) else { continue }
                // A scaled framebuffer can differ by a pixel after rounding.
                let size = model.screenSize
                guard abs(size.width * pixels.height / size.height - pixels.width) <= 1,
                      let chrome = try? DeviceChrome(model: model),
                      CGRect(origin: .zero, size: chrome.size).contains(chrome.screenFrame)
                else { continue }
                return chrome
            }
            return nil
        }.value
    }

    /// CoreSimulator may ship just the cellular version of a Wi-Fi iPad.
    private static func sharesPadCase(_ guest: VPhoneGuestDevice?, with model: DeviceModel) -> Bool {
        guard let guest, guest.isPad, let other = VPhoneGuestDevice.named(model.modelIdentifier),
              other.isPad, guest.hasCellular != other.hasCellular, guest.screen == other.screen
        else { return false }
        let suffix = ", Wi-Fi + Cellular)"
        return guest.productName.replacingOccurrences(of: suffix, with: ")")
            == other.productName.replacingOccurrences(of: suffix, with: ")")
    }
}

@MainActor
@Observable
final class VPhoneChromeState {
    var angle: CGFloat = 0
    var isScreenDark = false
}

/// Keep the hosting view aligned with the window. Rotating its AppKit
/// ancestor breaks SwiftUI hit testing for the physical keys in landscape.
struct VPhoneChromeView: View {
    let chrome: DeviceChrome
    let screen: NSView
    let state: VPhoneChromeState
    let onButton: (DeviceButton, DeviceButtonPhase) -> Void
    @State private var status: DeviceChromeStatus?

    var body: some View {
        GeometryReader { geometry in
            let size = VPhoneDisplayOrientation.fittedSize(
                panel: chrome.size, angle: state.angle, in: geometry.size
            )
            DeviceChromeView(chrome, status: $status, onButton: onButton) {
                VPhoneChromeScreen(view: screen)
                    .overlay {
                        if state.isScreenDark { Color.black.allowsHitTesting(false) }
                    }
            }
            .frame(width: size.width, height: size.height)
            .rotationEffect(.degrees(-state.angle))
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
        .padding(.top, 8)
        .onChange(of: status) { _, status in
            guard let status else { return }
            print("[display] \(chrome.model.id): \(status.backend.rawValue)")
        }
    }
}

/// Keep the live Metal surface and its AppKit responder chain inside the
/// package's screen mask. SwiftUI owns the viewport's frame.
private struct VPhoneChromeScreen: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// DeviceChromeKit emits down, up and then click. Only a switch waits for
/// click, so dragging off it cancels the toggle. Button holds keep their timing.
struct VPhoneChromeButtons {
    struct Event: Equatable {
        let page: UInt32
        let usage: UInt32
        let down: Bool?
    }

    private var held: DeviceButton?

    mutating func handle(_ button: DeviceButton, phase: DeviceButtonPhase) -> Event? {
        guard let page = UInt16(exactly: button.usagePage), page != 0,
              let usage = UInt16(exactly: button.usage), usage != 0 else { return nil }
        let down: Bool?
        switch (button.type, phase) {
        case ("switch", .click):
            down = nil
        case ("button", .down), ("crown", .down):
            guard held == nil else { return nil }
            held = button
            down = true
        case ("button", .up), ("crown", .up):
            guard held == button else { return nil }
            held = nil
            down = false
        default:
            return nil
        }
        return Event(page: UInt32(page), usage: UInt32(usage), down: down)
    }

    mutating func release() -> Event? {
        guard let held else { return nil }
        return handle(held, phase: .up)
    }
}
