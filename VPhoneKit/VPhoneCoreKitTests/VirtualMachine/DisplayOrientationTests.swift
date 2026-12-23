import CoreGraphics
import Testing
@testable import VPhoneCoreKit

struct DisplayOrientationTests {
    static let panel = CGSize(width: 393, height: 852)
    static let screen = CGRect(x: 0, y: 0, width: 1512, height: 944)

    @Test func `Duo screenshot pixels map into each fixed panel in every orientation`() {
        for panel in [CGSize(width: 1398, height: 2034), CGSize(width: 2007, height: 2853)] {
            for (orientation, expected) in [
                (VPhoneDisplayOrientation.portrait, CGPoint(x: 0.2, y: 0.3)),
                (.landscapeLeft, CGPoint(x: 0.3, y: 0.8)),
                (.upsideDown, CGPoint(x: 0.8, y: 0.7)),
                (.landscapeRight, CGPoint(x: 0.7, y: 0.2)),
            ] {
                let screen = orientation.displayedSize(panel: panel)
                let point = orientation.panelPoint(fromScreenshot: CGPoint(x: screen.width * 0.2, y: screen.height * 0.3), panel: panel)
                #expect(abs(point.x / panel.width - expected.x) < 0.000001)
                #expect(abs(point.y / panel.height - expected.y) < 0.000001)
                let restored = orientation.screenPoint(fromPanel: CGPoint(x: point.x, y: panel.height - point.y), panel: panel)
                #expect(abs(restored.x - screen.width * 0.2) < 0.000001)
                #expect(abs(screen.height - restored.y - screen.height * 0.3) < 0.000001)
            }
        }
    }

    // MARK: - Degrees

    @Test func `vphoned degrees map to orientations`() {
        #expect(VPhoneDisplayOrientation(degrees: 0) == .portrait)
        #expect(VPhoneDisplayOrientation(degrees: 90) == .landscapeLeft)
        #expect(VPhoneDisplayOrientation(degrees: 180) == .upsideDown)
        #expect(VPhoneDisplayOrientation(degrees: 270) == .landscapeRight)
        #expect(VPhoneDisplayOrientation(degrees: -90) == .landscapeRight)
        #expect(VPhoneDisplayOrientation(degrees: 450) == .landscapeLeft)
        #expect(VPhoneDisplayOrientation(degrees: 45) == nil)
    }

    /// The Mac repeats the device's clockwise turn; NSView rotation counts
    /// counterclockwise.
    @Test func `the view turns the way the device turned`() {
        #expect(VPhoneDisplayOrientation.portrait.viewRotation == 0)
        #expect(VPhoneDisplayOrientation.landscapeLeft.viewRotation == 270)
        #expect(VPhoneDisplayOrientation.upsideDown.viewRotation == 180)
        #expect(VPhoneDisplayOrientation.landscapeRight.viewRotation == 90)
    }

    @Test func `rotate right turns clockwise and rotate left undoes it`() {
        #expect(VPhoneDisplayOrientation.portrait.turned(clockwise: true) == .landscapeLeft)
        #expect(VPhoneDisplayOrientation.landscapeLeft.turned(clockwise: true) == .upsideDown)
        #expect(VPhoneDisplayOrientation.landscapeRight.turned(clockwise: true) == .portrait)
        #expect(VPhoneDisplayOrientation.portrait.turned(clockwise: false) == .landscapeRight)
        for orientation in VPhoneDisplayOrientation.allCases {
            #expect(orientation.turned(clockwise: true).turned(clockwise: false) == orientation)
            // An iPhone Duo passes over upside down, either way, and comes back to where it was after three turns.
            for clockwise in [true, false] where orientation != .upsideDown {
                var held = orientation
                for _ in 0 ..< 3 {
                    held = held.turned(clockwise: clockwise, passing: .upsideDown)
                    #expect(held != .upsideDown)
                }
                #expect(held == orientation)
            }
        }
    }

    @Test func `only landscape swaps the panel's sides`() {
        #expect(VPhoneDisplayOrientation.portrait.displayedSize(panel: Self.panel) == Self.panel)
        #expect(VPhoneDisplayOrientation.upsideDown.displayedSize(panel: Self.panel) == Self.panel)
        let sideways = CGSize(width: 852, height: 393)
        #expect(VPhoneDisplayOrientation.landscapeLeft.displayedSize(panel: Self.panel) == sideways)
        #expect(VPhoneDisplayOrientation.landscapeRight.displayedSize(panel: Self.panel) == sideways)
    }

    // MARK: - Screen and Panel

    @Test func `a view's turn reads back as its orientation`() {
        for orientation in VPhoneDisplayOrientation.allCases {
            #expect(VPhoneDisplayOrientation(viewRotation: orientation.viewRotation) == orientation)
        }
        // Mid-turn, the nearest quarter turn.
        #expect(VPhoneDisplayOrientation(viewRotation: 80) == .landscapeRight)
        #expect(VPhoneDisplayOrientation(viewRotation: -95) == .landscapeLeft)
        #expect(VPhoneDisplayOrientation(viewRotation: 350) == .portrait)
    }

    /// Landscape right: the panel is turned a quarter turn counterclockwise,
    /// so the interface's top is the panel's right edge.
    @Test func `an upward swipe on a sideways panel runs toward its top edge`() {
        let up = CGPoint(x: 0, y: 10)
        #expect(VPhoneDisplayOrientation.portrait.panelVector(fromScreen: up) == up)
        #expect(VPhoneDisplayOrientation.landscapeRight.panelVector(fromScreen: up) == CGPoint(x: 10, y: 0))
        #expect(VPhoneDisplayOrientation.landscapeLeft.panelVector(fromScreen: up) == CGPoint(x: -10, y: 0))
        #expect(VPhoneDisplayOrientation.upsideDown.panelVector(fromScreen: up) == CGPoint(x: 0, y: -10))
    }

    @Test func `screen and panel directions undo each other`() {
        let vector = CGPoint(x: 3, y: -7)
        for orientation in VPhoneDisplayOrientation.allCases {
            #expect(orientation.screenVector(fromPanel: orientation.panelVector(fromScreen: vector)) == vector)
        }
    }

    /// Landscape right shows the panel's right edge as the window's top, and
    /// its bottom edge as the window's right.
    @Test func `panel points land where the turned window shows them`() {
        let panel = CGSize(width: 1032, height: 1376)
        let landscape = VPhoneDisplayOrientation.landscapeRight
        #expect(landscape.screenPoint(fromPanel: CGPoint(x: 1032, y: 688), panel: panel) == CGPoint(x: 688, y: 1032))
        #expect(landscape.screenPoint(fromPanel: CGPoint(x: 516, y: 0), panel: panel) == CGPoint(x: 1376, y: 516))
        #expect(landscape.panelPoint(fromScreen: CGPoint(x: 0, y: 516), panel: panel) == CGPoint(x: 516, y: 1376))
        for orientation in VPhoneDisplayOrientation.allCases {
            let point = CGPoint(x: 100, y: 300)
            #expect(orientation.panelPoint(fromScreen: orientation.screenPoint(fromPanel: point, panel: panel), panel: panel) == point)
        }
        #expect(VPhoneDisplayOrientation.portrait.screenPoint(fromPanel: CGPoint(x: 5, y: 9), panel: panel) == CGPoint(x: 5, y: 9))
    }

    // MARK: - Turning

    @Test func `the panel fills the window at rest`() {
        let upright = VPhoneDisplayOrientation.fittedSize(panel: Self.panel, angle: 0, in: Self.panel)
        #expect(abs(upright.width - 393) < 1e-6 && abs(upright.height - 852) < 1e-6)
        let sideways = VPhoneDisplayOrientation.fittedSize(
            panel: Self.panel, angle: 90, in: CGSize(width: 852, height: 393),
        )
        #expect(abs(sideways.width - 393) < 1e-6 && abs(sideways.height - 852) < 1e-6)
    }

    @Test func `mid-turn the panel shrinks to stay inside and keeps its shape`() {
        let bounds = CGSize(width: 622, height: 622)
        let size = VPhoneDisplayOrientation.fittedSize(panel: Self.panel, angle: 45, in: bounds)
        let root = 0.5.squareRoot()
        #expect((size.width + size.height) * root <= 622 + 1e-6)
        #expect(abs(size.width / size.height - 393.0 / 852.0) < 1e-9)
    }

    @Test func `turns take the short way round`() {
        #expect(VPhoneDisplayOrientation.turnTarget(from: 0, to: 270) == -90)
        #expect(VPhoneDisplayOrientation.turnTarget(from: 0, to: 90) == 90)
        #expect(VPhoneDisplayOrientation.turnTarget(from: 270, to: 0) == 360)
        #expect(VPhoneDisplayOrientation.turnTarget(from: 0, to: 180) == 180)
        // A turn redirected halfway continues from where it is drawn.
        #expect(VPhoneDisplayOrientation.turnTarget(from: -45, to: 90) == 90)
    }

    @Test func `easing starts and ends at rest`() {
        #expect(VPhoneDisplayOrientation.easedProgress(0) == 0)
        #expect(VPhoneDisplayOrientation.easedProgress(1) == 1)
        #expect(VPhoneDisplayOrientation.easedProgress(0.5) == 0.5)
        #expect(VPhoneDisplayOrientation.easedProgress(-1) == 0)
        #expect(VPhoneDisplayOrientation.easedProgress(2) == 1)
        #expect(VPhoneDisplayOrientation.easedProgress(0.1) < 0.1)
    }

    // MARK: - Window

    @Test func `turning keeps the long side and the center`() {
        let portrait = CGRect(x: 400, y: 50, width: 393, height: 852)
        let rect = VPhoneDisplayOrientation.landscapeLeft.contentRect(
            from: portrait, panel: Self.panel, within: Self.screen,
        )
        #expect(rect.size == CGSize(width: 852, height: 393))
        #expect(abs(rect.midX - portrait.midX) <= 0.5 && abs(rect.midY - portrait.midY) <= 0.5)
    }

    @Test func `turning back restores portrait`() {
        let landscape = CGRect(x: 170, y: 280, width: 852, height: 393)
        let rect = VPhoneDisplayOrientation.portrait.contentRect(
            from: landscape, panel: Self.panel, within: Self.screen,
        )
        #expect(rect.size == CGSize(width: 393, height: 852))
    }

    /// Around the same center, an odd difference of the sides puts the window at
    /// half a point, which AppKit cuts down to a whole one.
    @Test func `a window turned back and forth stays in its place`() {
        func cut(_ rect: CGRect) -> CGRect {
            CGRect(origin: CGPoint(x: rect.minX.rounded(.down), y: rect.minY.rounded(.down)), size: rect.size)
        }
        for (width, height) in [(269, 392), (239, 520), (300, 651), (393, 852)] {
            for sideways in [VPhoneDisplayOrientation.landscapeLeft, .landscapeRight] {
                let panel = CGSize(width: width, height: height), start = CGRect(x: 522, y: 65, width: width, height: height)
                let turned = cut(sideways.contentRect(from: start, panel: panel, within: Self.screen))
                #expect(cut(VPhoneDisplayOrientation.portrait.contentRect(from: turned, panel: panel, within: Self.screen)) == start)
            }
        }
    }

    /// A center reckoned from the guest's screen is off in its last digits.
    @Test func `half a point goes one way in spite of rounding errors`() {
        let cases: [(VPhoneDisplayOrientation, CGFloat, CGFloat)] = [(.landscapeLeft, 400.5, 400), (.portrait, 521.5, 522)]
        for (orientation, x, expected) in cases {
            let size = orientation.displayedSize(panel: CGSize(width: 315, height: 431))
            for error: CGFloat in [-1e-9, 0, 1e-9] {
                let current = CGRect(x: x + error, y: 230, width: size.width, height: size.height)
                let rect = orientation.contentRect(from: current, panel: CGSize(width: 315, height: 431), within: .zero)
                #expect(rect.minX == expected)
            }
        }
    }

    @Test func `a turned window too large for the screen shrinks to fit`() {
        let tall = CGRect(x: 0, y: 0, width: 800, height: 1734)
        let small = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let rect = VPhoneDisplayOrientation.landscapeRight.contentRect(from: tall, panel: Self.panel, within: small)
        #expect(rect.width <= 1200 && rect.height <= 800)
        #expect(abs(rect.width / rect.height - 852.0 / 393.0) < 0.01)
        #expect(small.contains(rect))
    }

    @Test func `a turned window stays on the screen`() {
        let nearEdge = CGRect(x: 0, y: 0, width: 393, height: 852)
        let rect = VPhoneDisplayOrientation.landscapeLeft.contentRect(
            from: nearEdge, panel: Self.panel, within: Self.screen,
        )
        #expect(Self.screen.contains(rect))
    }

    @Test func `a portrait window left portrait is unchanged`() {
        let portrait = CGRect(x: 400, y: 50, width: 393, height: 852)
        let rect = VPhoneDisplayOrientation.portrait.contentRect(from: portrait, panel: Self.panel, within: Self.screen)
        #expect(rect == portrait)
    }
}

@Suite struct DisplayViewportTests {
    @Test func `cover crop and input agree through every rotation`() {
        let panel = CGSize(width: 2007, height: 2853)
        let active = CGSize(width: 1398, height: 2034)
        for orientation in VPhoneDisplayOrientation.allCases {
            let viewport = VPhoneDisplayViewport(panel: panel, active: active, orientation: orientation)!
            let cropped = CGPoint(x: viewport.screenshotSize.width * 0.2, y: viewport.screenshotSize.height * 0.3)
            let full = CGPoint(x: viewport.screenshotCrop.minX + cropped.x, y: viewport.screenshotCrop.minY + cropped.y)
            let fromCrop = viewport.panelPoint(fromScreenshot: cropped)
            let fromFull = orientation.panelPoint(fromScreenshot: full, panel: panel)
            #expect(abs(fromCrop.x - fromFull.x) < 0.000001)
            #expect(abs(fromCrop.y - fromFull.y) < 0.000001)
            #expect(viewport.screenshotCrop.size == viewport.screenshotSize)
            #expect(CGRect(origin: .zero, size: orientation.displayedSize(panel: panel)).contains(viewport.screenshotCrop))
        }
    }

    @Test func `invalid viewport cannot escape its backing`() {
        let panel = CGSize(width: 2007, height: 2853)
        for active in [CGSize.zero, CGSize(width: -1, height: 10), CGSize(width: 2008, height: 2853), CGSize(width: CGFloat.infinity, height: 10)] {
            #expect(VPhoneDisplayViewport(panel: panel, active: active, orientation: .portrait) == nil)
        }
        let full = VPhoneDisplayViewport(panel: panel, active: panel, orientation: .landscapeLeft)!
        #expect(full.screenshotCrop.origin == .zero)
    }
}
