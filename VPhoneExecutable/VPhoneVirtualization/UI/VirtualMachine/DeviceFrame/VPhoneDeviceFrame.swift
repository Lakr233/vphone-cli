import CoreGraphics
import VPhoneCoreKit

// MARK: - Device Frame

/// The device drawn around the guest's screen: how far its body reaches past
/// the panel, its corners, and its buttons.
///
/// Lengths are in the guest's interface points with the device held portrait.
/// Rectangles have their origin at the bottom left, as AppKit's do.
struct VPhoneDeviceFrame: Equatable, Sendable {
    struct Insets: Equatable, Sendable {
        var top, left, bottom, right: CGFloat
    }

    struct Corners: Equatable, Sendable {
        var topLeft, topRight, bottomLeft, bottomRight: CGFloat

        init(topLeft: CGFloat, topRight: CGFloat, bottomLeft: CGFloat, bottomRight: CGFloat) {
            self.topLeft = topLeft
            self.topRight = topRight
            self.bottomLeft = bottomLeft
            self.bottomRight = bottomRight
        }

        init(_ radius: CGFloat) {
            self.init(topLeft: radius, topRight: radius, bottomLeft: radius, bottomRight: radius)
        }

        /// The radius of every corner, when they share one.
        var uniform: CGFloat? {
            topLeft == topRight && topLeft == bottomLeft && topLeft == bottomRight ? topLeft : nil
        }
    }

    enum Finish: Sendable {
        case titanium, graphite, silver
    }

    /// A physical button, by what it does in the guest.
    enum Key: CaseIterable, Sendable {
        case action, ringSwitch, volumeUp, volumeDown, side, home, crown, watchSide

        /// The HID usage the device's own button sends.
        var usage: (page: UInt32, usage: UInt32) {
            switch self {
            case .action: (0x0B, 0x2D)
            case .ringSwitch: (0x0B, 0x2E)
            case .volumeUp: (0x0C, 0xE9)
            case .volumeDown: (0x0C, 0xEA)
            case .side: (0x0C, 0x30)
            case .home, .crown: (0x0C, 0x40)
            case .watchSide: (0x0C, 0x95)
            }
        }
    }

    enum Edge: Sendable {
        /// `start` counts from the body's top.
        case left, right
        /// `start` counts from the body's left.
        case top
        /// On the front, below the screen: a round button `length` across.
        case chin
    }

    struct Button: Equatable, Sendable {
        let key: Key
        let edge: Edge
        let start: CGFloat
        let length: CGFloat
        /// How far it stands out of the body.
        var height: CGFloat = 3
    }

    /// From the panel's edges to the body's.
    var insets: Insets
    var screenCorners: Corners
    var bodyCorners: Corners
    /// The metal seen from the front, inside `insets`.
    var band: CGFloat
    var finish: Finish
    /// A slot above the screen, on a device with room for one there.
    var hasEarpiece = false
    var buttons: [Button]

    /// Room around the body for the buttons, and the gap under the title bar.
    static let margin: CGFloat = 10

    // MARK: - Geometry

    /// The body with its margin around a `panel`-sized screen.
    func outerSize(panel: CGSize) -> CGSize {
        CGSize(
            width: panel.width + insets.left + insets.right + 2 * Self.margin,
            height: panel.height + insets.top + insets.bottom + 2 * Self.margin,
        )
    }

    /// The screen inside `outerSize(panel:)`.
    func screenRect(panel: CGSize) -> CGRect {
        CGRect(
            x: Self.margin + insets.left, y: Self.margin + insets.bottom,
            width: panel.width, height: panel.height,
        )
    }

    /// The body inside `outerSize(panel:)`.
    func bodyRect(panel: CGSize) -> CGRect {
        CGRect(origin: .zero, size: outerSize(panel: panel)).insetBy(dx: Self.margin, dy: Self.margin)
    }

    /// Where a button is drawn. The part under the body is hidden by it.
    func rect(of button: Button, panel: CGSize) -> CGRect {
        let body = bodyRect(panel: panel)
        let depth = button.height + band
        return switch button.edge {
        case .left:
            CGRect(x: body.minX - button.height, y: body.maxY - button.start - button.length, width: depth, height: button.length)
        case .right:
            CGRect(x: body.maxX - band, y: body.maxY - button.start - button.length, width: depth, height: button.length)
        case .top:
            CGRect(x: body.minX + button.start, y: body.maxY - band, width: button.length, height: depth)
        case .chin:
            CGRect(
                x: body.midX - button.length / 2, y: body.minY + (insets.bottom - button.length) / 2,
                width: button.length, height: button.length,
            )
        }
    }

    /// The earpiece, midway between the body's top and the screen.
    func earpieceRect(panel: CGSize) -> CGRect? {
        guard hasEarpiece else { return nil }
        let body = bodyRect(panel: panel)
        let size = CGSize(width: insets.top * 0.56, height: insets.top * 0.06)
        return CGRect(x: body.midX - size.width / 2, y: body.maxY - (insets.top + size.height) / 2, width: size.width, height: size.height)
    }
}

// MARK: - Models

extension VPhoneDeviceFrame {
    /// The frame for a guest shown on a `panel`-sized screen. Apple TV,
    /// HomePod, HomeView and Vision Pro have no body around a screen like
    /// this one and get none. An `unfolded` iPhone Duo is as large as a closed
    /// one, because the guest shows both displays on the same panel; only the
    /// corners change.
    init?(device: VPhoneGuestDevice, panel: CGSize, unfolded: Bool = false) {
        guard let model = Self.model(for: device, unfolded: unfolded) else { return nil }
        self = model
        // A machine can be set to another resolution or scale than its
        // device's; the frame keeps its proportions to the screen.
        let native = CGFloat(device.screen.width) / CGFloat(device.screen.scale)
        guard native > 0, panel.width > 0 else { return nil }
        if panel.width != native {
            self = scaled(by: panel.width / native)
        }
    }

    private static func model(for device: VPhoneGuestDevice, unfolded: Bool) -> VPhoneDeviceFrame? {
        switch device.productType {
        case "iPhone11,6": phone(device, 77.4, 157.5, radius: 39, ringSwitch: true, keys: (147, 217, 306, 240))
        case "iPhone14,5": phone(device, 71.5, 146.7, radius: 47.33, ringSwitch: true, keys: (143, 207, 291, 230))
        case "iPhone14,6": homeButtonPhone(device)
        case "iPhone15,2": phone(device, 71.5, 147.5, radius: 55, ringSwitch: true, keys: (174, 239, 324, 284))
        case "iPhone15,4": phone(device, 71.6, 147.6, radius: 55, ringSwitch: true, keys: (174, 239, 324, 284))
        case "iPhone17,1": phone(device, 71.5, 149.6, radius: 62, finish: .titanium)
        case "iPhone17,2": phone(device, 77.6, 163.0, radius: 62, finish: .titanium, keys: largeKeys)
        case "iPhone17,3": phone(device, 71.6, 147.6, radius: 55)
        case "iPhone17,4": phone(device, 77.8, 160.9, radius: 55, keys: largeKeys)
        case "iPhone17,5", "iPhone18,5": phone(device, 71.5, 146.7, radius: 47.33)
        case "iPhone18,1", "iPhone19,2": phone(device, 71.9, 150.0, radius: 62, finish: .titanium)
        case "iPhone18,2": phone(device, 78.0, 163.4, radius: 62, finish: .titanium, keys: largeKeys)
        case "iPhone18,3": phone(device, 71.5, 149.6, radius: 62)
        case "iPhone18,4": phone(device, 74.7, 156.2, radius: 62, finish: .titanium, keys: largeKeys)
        case "iPhone19,4": duo(unfolded: unfolded)
        case "iPad16,1", "iPad16,2": pad(device, 134.8, 195.4, radius: 21.5, volumeOnTop: true)
        case "iPad15,7", "iPad15,8": pad(device, 179.5, 248.6, radius: 25)
        case "iPad15,3", "iPad15,4": pad(device, 178.5, 247.6, radius: 18)
        case "iPad15,5", "iPad15,6": pad(device, 214.9, 280.6, radius: 18)
        case "iPad16,3", "iPad16,4", "iPad17,1", "iPad17,2": pad(device, 177.5, 249.7, radius: 30)
        case "iPad16,5", "iPad16,6", "iPad17,3", "iPad17,4": pad(device, 215.5, 281.6, radius: 30)
        case "Watch7,18": watch(device)
        default: nil
        }
    }

    private static let largeKeys: PhoneKeys = (180, 268, 354, 293)

    /// Where the Action button or ring switch, volume up, volume down and side
    /// button start.
    private typealias PhoneKeys = (first: CGFloat, up: CGFloat, down: CGFloat, side: CGFloat)

    /// Insets from the device's published width and height in millimetres and
    /// its panel's density.
    private static func insets(of device: VPhoneGuestDevice, _ width: CGFloat, _ height: CGFloat) -> Insets {
        let screen = device.screen
        let scale = CGFloat(screen.scale)
        let pointsPerMillimetre = CGFloat(screen.pixelsPerInch) / scale / 25.4
        let side = (width * pointsPerMillimetre - CGFloat(screen.width) / scale) / 2
        let end = (height * pointsPerMillimetre - CGFloat(screen.height) / scale) / 2
        return Insets(top: end, left: side, bottom: end, right: side)
    }

    private static func phone(
        _ device: VPhoneGuestDevice,
        _ width: CGFloat,
        _ height: CGFloat,
        radius: CGFloat,
        ringSwitch: Bool = false,
        finish: Finish = .graphite,
        keys: PhoneKeys = (160, 221, 300, 262),
    ) -> VPhoneDeviceFrame {
        let insets = insets(of: device, width, height)
        return VPhoneDeviceFrame(
            insets: insets,
            screenCorners: Corners(radius),
            bodyCorners: Corners(radius + insets.left),
            band: 4.5,
            finish: finish,
            buttons: [
                Button(key: ringSwitch ? .ringSwitch : .action, edge: .left, start: keys.first, length: ringSwitch ? 28 : 33),
                Button(key: .volumeUp, edge: .left, start: keys.up, length: 62),
                Button(key: .volumeDown, edge: .left, start: keys.down, length: 62),
                Button(key: .side, edge: .right, start: keys.side, length: 101),
            ],
        )
    }

    private static func homeButtonPhone(_ device: VPhoneGuestDevice) -> VPhoneDeviceFrame {
        VPhoneDeviceFrame(
            insets: insets(of: device, 67.3, 138.4),
            screenCorners: Corners(0),
            bodyCorners: Corners(61),
            band: 4.5,
            finish: .graphite,
            hasEarpiece: true,
            buttons: [
                Button(key: .ringSwitch, edge: .left, start: 114, length: 30),
                Button(key: .volumeUp, edge: .left, start: 188, length: 58),
                Button(key: .volumeDown, edge: .left, start: 269, length: 58),
                Button(key: .side, edge: .right, start: 188, length: 58),
                Button(key: .home, edge: .chin, start: 0, length: 70),
            ],
        )
    }

    /// Closed, the iPhone Duo's cover is nearly square at the hinge on its
    /// left; its inner display is round on every side. The volume buttons are
    /// on top.
    private static func duo(unfolded: Bool) -> VPhoneDeviceFrame {
        VPhoneDeviceFrame(
            insets: Insets(top: 14, left: 24, bottom: 14, right: 20),
            screenCorners: unfolded ? Corners(55) : Corners(topLeft: 8, topRight: 59, bottomLeft: 8, bottomRight: 59),
            bodyCorners: unfolded ? Corners(76) : Corners(topLeft: 20, topRight: 76, bottomLeft: 20, bottomRight: 76),
            band: 4.5,
            finish: .titanium,
            buttons: [
                Button(key: .volumeDown, edge: .top, start: 236, length: 62),
                Button(key: .volumeUp, edge: .top, start: 316, length: 62),
                Button(key: .side, edge: .right, start: 202, length: 92),
            ],
        )
    }

    private static func pad(
        _ device: VPhoneGuestDevice,
        _ width: CGFloat,
        _ height: CGFloat,
        radius: CGFloat,
        volumeOnTop: Bool = false,
    ) -> VPhoneDeviceFrame {
        let insets = insets(of: device, width, height)
        let bodyWidth = CGFloat(device.screen.width) / CGFloat(device.screen.scale) + insets.left + insets.right
        return VPhoneDeviceFrame(
            insets: insets,
            screenCorners: Corners(radius),
            bodyCorners: Corners(radius + insets.left),
            band: 4,
            finish: .silver,
            buttons: [
                Button(key: .volumeUp, edge: volumeOnTop ? .top : .right, start: volumeOnTop ? 158 : 120, length: 54),
                Button(key: .volumeDown, edge: volumeOnTop ? .top : .right, start: volumeOnTop ? 90 : 188, length: 54),
                Button(key: .side, edge: .top, start: bodyWidth - 84 - 72, length: 72),
            ],
        )
    }

    private static func watch(_ device: VPhoneGuestDevice) -> VPhoneDeviceFrame {
        let insets = insets(of: device, 39, 46)
        return VPhoneDeviceFrame(
            insets: insets,
            screenCorners: Corners(50),
            bodyCorners: Corners(50 + insets.left),
            band: 5,
            finish: .graphite,
            buttons: [
                Button(key: .crown, edge: .right, start: 66, length: 44, height: 6.5),
                Button(key: .watchSide, edge: .right, start: 154, length: 62, height: 2),
            ],
        )
    }

    private func scaled(by k: CGFloat) -> VPhoneDeviceFrame {
        VPhoneDeviceFrame(
            insets: Insets(top: insets.top * k, left: insets.left * k, bottom: insets.bottom * k, right: insets.right * k),
            screenCorners: screenCorners.scaled(by: k),
            bodyCorners: bodyCorners.scaled(by: k),
            band: band * k,
            finish: finish,
            hasEarpiece: hasEarpiece,
            buttons: buttons.map {
                Button(key: $0.key, edge: $0.edge, start: $0.start * k, length: $0.length * k, height: $0.height * k)
            },
        )
    }
}

// MARK: - Outline

extension VPhoneDeviceFrame.Corners {
    /// Moved `distance` out of (or, negative, into) the outline they round.
    func offset(by distance: CGFloat) -> Self {
        Self(
            topLeft: max(0, topLeft + distance), topRight: max(0, topRight + distance),
            bottomLeft: max(0, bottomLeft + distance), bottomRight: max(0, bottomRight + distance),
        )
    }

    func scaled(by k: CGFloat) -> Self {
        Self(topLeft: topLeft * k, topRight: topRight * k, bottomLeft: bottomLeft * k, bottomRight: bottomRight * k)
    }

    /// `rect` with these corners, curved continuously into its sides like the
    /// displays are. `CALayer.cornerCurve` draws the same curve but takes one
    /// radius for every corner.
    func path(in rect: CGRect) -> CGPath {
        // Where the curve leaves the side, in radii from the corner.
        let reach: CGFloat = 1.528665
        let limit = min(rect.width, rect.height) / 2 / reach
        let path = CGMutablePath()
        // `back` points along the side the path arrives on, `ahead` along the
        // one it leaves on.
        func corner(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, back: CGVector, ahead: CGVector) {
            let r = min(radius, limit)
            func point(_ a: CGFloat, _ b: CGFloat) -> CGPoint {
                CGPoint(x: x + (back.dx * a + ahead.dx * b) * r, y: y + (back.dy * a + ahead.dy * b) * r)
            }
            if path.isEmpty {
                path.move(to: point(reach, 0))
            } else {
                path.addLine(to: point(reach, 0))
            }
            guard r > 0 else { return }
            path.addCurve(to: point(0.631494, 0.074911), control1: point(1.088493, 0), control2: point(0.868407, 0))
            path.addCurve(to: point(0.074911, 0.631494), control1: point(0.372824, 0.169060), control2: point(0.169060, 0.372824))
            path.addCurve(to: point(0, reach), control1: point(0, 0.868407), control2: point(0, 1.088493))
        }
        let up = CGVector(dx: 0, dy: 1), down = CGVector(dx: 0, dy: -1)
        let left = CGVector(dx: -1, dy: 0), right = CGVector(dx: 1, dy: 0)
        corner(rect.maxX, rect.maxY, topRight, back: left, ahead: down)
        corner(rect.maxX, rect.minY, bottomRight, back: up, ahead: left)
        corner(rect.minX, rect.minY, bottomLeft, back: right, ahead: up)
        corner(rect.minX, rect.maxY, topLeft, back: down, ahead: right)
        path.closeSubpath()
        return path
    }
}
