//
//  VPhoneDeviceChrome.swift
//  VPhoneVirtualMachineKit
//
//  Created by Phineas Guo on 2026/12/22.
//

import DeviceChromeKit
import SwiftUI
import VPhoneCoreKit

enum VPhoneDeviceChrome: Sendable {
    case single(DeviceChrome)
    case duo(DeviceFoldableChrome)

    func panel(at hinge: Double) -> DeviceChrome {
        switch self {
        case .single(let chrome): chrome
        case .duo(let pair): hinge < 5 ? pair.cover : pair.inner
        }
    }

    /// The global probe can succeed with only a watch installed. Check the actual
    /// guest and panel as well, including the two different displays of a Duo.
    static func prepare(
        productType: String, pixels: CGSize,
        developerRoot: URL = URL(fileURLWithPath: "/Library/Developer")
    ) async -> Self? {
        await Task.detached(priority: .userInitiated) { () -> Self? in
            guard pixels.width > 0, pixels.height > 0,
                  DeviceChrome.isAvailable(developerRoot: developerRoot),
                  let models = try? DeviceModel.installed(developerRoot: developerRoot)
            else { return nil }

            let guest = VPhoneGuestDevice.named(productType)
            if guest == .iPhone19_4 {
                // The guest composites either display onto one fixed framebuffer.
                guard let pair = try? DeviceFoldableChrome(models: models),
                      [pair.cover, pair.inner].allSatisfy({
                          CGRect(origin: .zero, size: $0.size).contains($0.screenFrame)
                      }),
                      [pair.cover, pair.inner].contains(where: {
                          let size = $0.model.screenSize
                          return abs(size.width * pixels.height / size.height - pixels.width) <= 1
                      }) else { return nil }
                return .duo(pair)
            }
            for model in models {
                guard model.modelIdentifier == productType || guest?.productType == model.modelIdentifier
                    || sharesPadCase(guest, with: model) else { continue }
                // A scaled framebuffer can differ by a pixel after rounding.
                let size = model.screenSize
                guard abs(size.width * pixels.height / size.height - pixels.width) <= 1,
                      let chrome = try? DeviceChrome(model: model),
                      CGRect(origin: .zero, size: chrome.size).contains(chrome.screenFrame)
                else { continue }
                return .single(chrome)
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
    let chrome: VPhoneDeviceChrome
    var hinge: Double
    var fallbackReason: String?
    var angle: CGFloat = 0
    var isScreenDark = false

    init(_ chrome: VPhoneDeviceChrome, hinge: Double) {
        self.chrome = chrome
        self.hinge = hinge
        if case .duo = chrome, !DeviceFoldableChrome.is3DAvailable {
            fallbackReason = DeviceFoldableChrome.fallbackReason
        }
    }

    var panel: DeviceChrome { chrome.panel(at: hinge) }

    // DeviceKit forwards a projected event directly to AppKit. The package
    // also routes the original through the SwiftUI host with the same stamp.
    @ObservationIgnored private var lastMouseEvent: (NSEvent.EventType, TimeInterval)?

    func isDuplicate(_ event: NSEvent) -> Bool {
        guard case .duo = chrome, fallbackReason == nil else { return false }
        let stamp = (event.type, event.timestamp)
        if let lastMouseEvent, lastMouseEvent == stamp { return true }
        lastMouseEvent = stamp
        return false
    }
}

/// Keep the hosting view aligned with the window. Rotating its AppKit
/// ancestor breaks SwiftUI hit testing for the physical keys in landscape.
struct VPhoneChromeView: View {
    let screen: NSView
    @Bindable var state: VPhoneChromeState
    let onButton: (DeviceButton, DeviceButtonPhase) -> Void
    @State private var status: DeviceChromeStatus?

    var body: some View {
        GeometryReader { geometry in
            let chrome = state.panel
            let size = VPhoneDisplayOrientation.fittedSize(
                panel: chrome.size, angle: state.angle, in: geometry.size
            )
            Group {
                if case .duo(let pair) = state.chrome, state.fallbackReason == nil {
                    foldable(pair, size: size)
                } else {
                    DeviceChromeView(chrome, status: $status, onButton: onButton) {
                        liveScreen
                    }
                    .frame(width: size.width, height: size.height)
                    .rotationEffect(.degrees(-state.angle))
                }
            }
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
        .padding(.top, 8)
        .onChange(of: state.fallbackReason, initial: true) { _, reason in
            guard case .duo = state.chrome else { return }
            print("[display] iPhone Duo: " + (reason.map { "flat (\($0))" } ?? "3D"))
        }
        .onChange(of: status) { _, status in
            guard let status else { return }
            print("[display] \(state.panel.model.id): \(status.backend.rawValue)")
        }
    }

    private var liveScreen: some View {
        VPhoneChromeScreen(view: screen)
            .overlay {
                if state.isScreenDark { Color.black.allowsHitTesting(false) }
            }
    }

    private func foldable(_ pair: DeviceFoldableChrome, size: CGSize) -> some View {
        let cover = state.panel.model.id == pair.cover.model.id
        // DeviceFoldableView expects landscape inside. The guest already draws
        // into portrait memory, so undo the package's inner mounting transform.
        return DeviceFoldableView(pair, hingeAngle: .degrees(state.hinge), fallbackReason: $state.fallbackReason) {
            if cover {
                Color.black
            } else {
                GeometryReader { proxy in
                    liveScreen
                        .frame(width: proxy.size.height, height: proxy.size.width)
                        .rotationEffect(.degrees(90))
                        .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                }
            }
        } cover: {
            if cover { liveScreen } else { Color.black }
        }
        .onButton { key, phase in
            if let button = state.panel.buttons.first(where: { $0.name == key.name }) {
                onButton(button, phase)
            }
        }
        // The native scene fits its 960 × 740 canvas even when showing the
        // narrower cover. Give it room horizontally to keep the cover legible.
        .frame(width: cover ? size.height * 960 / 740 : size.height,
               height: cover ? size.height : size.width)
        .rotationEffect(.degrees(-state.angle - (cover ? 0 : 90)))
    }
}

/// Keep the live Metal surface and its AppKit responder chain inside the
/// package's screen mask. SwiftUI owns the viewport's frame.
private struct VPhoneChromeScreen: NSViewRepresentable {
    let view: NSView
    // A retiring 3D scene can still create offscreen content during fallback.
    // Only a mounted panel may take ownership of the live Metal surface.
    final class Host: NSView {
        weak var screen: NSView?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, let screen, screen.superview !== self else { return }
            screen.frame = bounds
            screen.autoresizingMask = [.width, .height]
            addSubview(screen)
        }
    }

    func makeNSView(context: Context) -> Host {
        let host = Host()
        host.screen = view
        return host
    }
    func updateNSView(_ nsView: Host, context: Context) {}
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
