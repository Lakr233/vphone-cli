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

        func scaled(by k: CGFloat) -> Insets {
            Insets(top: top * k, left: left * k, bottom: bottom * k, right: right * k)
        }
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

        /// The HID usage the device's own button sends. The ring switch has a
        /// position, not a press, and a guest ignored the usage Apple's simulator
        /// gives it (0x0B, 0x2E), so it is only drawn.
        var usage: (page: UInt32, usage: UInt32)? {
            switch self {
            case .action: (0x0B, 0x2D)
            case .ringSwitch: nil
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
    /// The glass inside the metal, where it does not follow the body.
    var glassCorners: Corners?
    /// The metal seen from the front, inside `insets`.
    var band: CGFloat
    var finish: Finish
    /// How far a closed iPhone Duo's hinge stands out on the left.
    var spine: CGFloat = 0
    /// An open iPhone Duo's hinge crosses the body halfway down its sides.
    var isHinged = false
    /// A slot above the screen, on a device with room for one there.
    var hasEarpiece = false
    /// The window's room around the body.
    var margins = Insets(top: 20, left: 20, bottom: 20, right: 20)
    var buttons: [Button]

    // MARK: - Geometry

    /// The body with its margins around a `panel`-sized screen.
    func outerSize(panel: CGSize) -> CGSize {
        CGSize(
            width: panel.width + insets.left + insets.right + margins.left + margins.right,
            height: panel.height + insets.top + insets.bottom + margins.top + margins.bottom,
        )
    }

    /// The screen inside `outerSize(panel:)`.
    func screenRect(panel: CGSize) -> CGRect {
        CGRect(
            x: margins.left + insets.left, y: margins.bottom + insets.bottom,
            width: panel.width, height: panel.height,
        )
    }

    /// The body inside `outerSize(panel:)`.
    func bodyRect(panel: CGSize) -> CGRect {
        CGRect(
            x: margins.left, y: margins.bottom,
            width: panel.width + insets.left + insets.right, height: panel.height + insets.top + insets.bottom,
        )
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

/// Sizes, corners and button places are those of Apple's device simulator.
extension VPhoneDeviceFrame {
    /// The frame for a guest shown on a `panel`-sized screen. Apple TV,
    /// HomePod, HomeView and Vision Pro have no body around a screen like
    /// this one and get none. `unfolded` is for the iPhone Duo.
    init?(device: VPhoneGuestDevice, panel: CGSize, unfolded: Bool = false) {
        guard let model = Self.model(for: device, unfolded: unfolded) else { return nil }
        self = model
        // A machine can be set to another resolution or scale than its
        // device's, and the frame grows with the screen. A screen of other
        // proportions is not that device's.
        let native = CGSize(
            width: CGFloat(device.screen.width) / CGFloat(device.screen.scale),
            height: CGFloat(device.screen.height) / CGFloat(device.screen.scale),
        )
        guard native.width > 0, native.height > 0, panel.width > 0,
              abs(panel.height / panel.width * native.width / native.height - 1) < 0.01
        else { return nil }
        if panel.width != native.width {
            self = scaled(by: panel.width / native.width)
        }
    }

    private static func model(for device: VPhoneGuestDevice, unfolded: Bool) -> VPhoneDeviceFrame? {
        switch device.productType {
        case "iPhone11,6": phone(radius: 39, .wideNotched, ringSwitch: true)
        case "iPhone14,5": phone(radius: 47.33, .notched, ringSwitch: true)
        case "iPhone14,6": homeButtonPhone
        case "iPhone15,2", "iPhone15,4": phone(radius: 55, .island, ringSwitch: true)
        case "iPhone17,1", "iPhone18,1", "iPhone19,2": phone(radius: 62, .action, finish: .titanium)
        case "iPhone17,2", "iPhone18,2": phone(radius: 62, .largePro, finish: .titanium)
        case "iPhone17,3": phone(radius: 55, .action)
        case "iPhone17,4": phone(radius: 55, .large)
        case "iPhone17,5", "iPhone18,5": phone(radius: 47.33, .notchedAction)
        case "iPhone18,3": phone(radius: 62, .action)
        case "iPhone18,4": phone(radius: 65, .largePro, finish: .titanium)
        case "iPhone19,4": unfolded ? openDuo : closedDuo
        case "iPad16,1", "iPad16,2": pad(device, radius: 21.5, .mini)
        case "iPad15,7", "iPad15,8": pad(device, radius: 21.5, .regular)
        case "iPad15,3", "iPad15,4", "iPad15,5", "iPad15,6": pad(device, radius: 18, .regular)
        case "iPad16,3", "iPad16,4", "iPad16,5", "iPad16,6", "iPad17,1", "iPad17,2", "iPad17,3", "iPad17,4": pad(device, radius: 30, .pro)
        case "Watch7,18": watch
        default: nil
        }
    }

    // MARK: iPhone

    /// The border of an iPhone, and where its buttons start and how long they
    /// are: the Action button or ring switch, both volume buttons and the
    /// side button.
    private struct PhoneBody {
        let inset: CGFloat
        let first, volumeUp, volumeDown, side: CGFloat
        let firstLength, volumeLength, sideLength: CGFloat

        static let wideNotched = PhoneBody(inset: 29, first: 147, volumeUp: 217, volumeDown: 306, side: 240, firstLength: 30, volumeLength: 70, sideLength: 115)
        static let notched = PhoneBody(inset: 22, first: 143, volumeUp: 207, volumeDown: 291, side: 230, firstLength: 30, volumeLength: 70, sideLength: 115)
        static let notchedAction = PhoneBody(inset: 22, first: 160, volumeUp: 221, volumeDown: 300, side: 262, firstLength: 30, volumeLength: 70, sideLength: 115)
        static let island = PhoneBody(inset: 21, first: 174, volumeUp: 239, volumeDown: 324, side: 284, firstLength: 33, volumeLength: 66, sideLength: 106)
        static let action = PhoneBody(inset: 18, first: 160, volumeUp: 221, volumeDown: 300, side: 262, firstLength: 32, volumeLength: 62, sideLength: 99)
        static let large = PhoneBody(inset: 18, first: 175, volumeUp: 255, volumeDown: 345, side: 270, firstLength: 32, volumeLength: 62, sideLength: 99)
        static let largePro = PhoneBody(inset: 18, first: 180, volumeUp: 268, volumeDown: 354, side: 293, firstLength: 32, volumeLength: 62, sideLength: 99)
    }

    private static func phone(
        radius: CGFloat,
        _ body: PhoneBody,
        ringSwitch: Bool = false,
        finish: Finish = .graphite,
    ) -> VPhoneDeviceFrame {
        VPhoneDeviceFrame(
            insets: Insets(top: body.inset, left: body.inset, bottom: body.inset, right: body.inset),
            screenCorners: Corners(radius),
            bodyCorners: Corners(radius + body.inset),
            band: 4.5,
            finish: finish,
            buttons: [
                Button(key: ringSwitch ? .ringSwitch : .action, edge: .left, start: body.first, length: body.firstLength),
                Button(key: .volumeUp, edge: .left, start: body.volumeUp, length: body.volumeLength),
                Button(key: .volumeDown, edge: .left, start: body.volumeDown, length: body.volumeLength),
                Button(key: .side, edge: .right, start: body.side, length: body.sideLength),
            ],
        )
    }

    private static let homeButtonPhone = VPhoneDeviceFrame(
        insets: Insets(top: 111, left: 28, bottom: 111, right: 28),
        screenCorners: Corners(0),
        bodyCorners: Corners(61),
        band: 4.5,
        finish: .graphite,
        hasEarpiece: true,
        buttons: [
            Button(key: .ringSwitch, edge: .left, start: 114, length: 34),
            Button(key: .volumeUp, edge: .left, start: 188, length: 66),
            Button(key: .volumeDown, edge: .left, start: 269, length: 66),
            Button(key: .side, edge: .right, start: 188, length: 66),
            Button(key: .home, edge: .chin, start: 0, length: 67),
        ],
    )

    // MARK: iPhone Duo

    /// Closed, the hinge is on the left and the corners there are square. The
    /// volume buttons are on top.
    private static let closedDuo = VPhoneDeviceFrame(
        insets: Insets(top: 14, left: 14, bottom: 14, right: 14),
        screenCorners: Corners(topLeft: 8, topRight: 59, bottomLeft: 8, bottomRight: 59),
        bodyCorners: Corners(topLeft: 2, topRight: 73, bottomLeft: 2, bottomRight: 73),
        glassCorners: Corners(topLeft: 14, topRight: 68.5, bottomLeft: 14, bottomRight: 68.5),
        band: 4.5,
        finish: .titanium,
        spine: 11,
        margins: Insets(top: 20, left: 31, bottom: 20, right: 20),
        buttons: [
            Button(key: .volumeDown, edge: .top, start: 224, length: 64),
            Button(key: .volumeUp, edge: .top, start: 304, length: 64),
            Button(key: .side, edge: .right, start: 202, length: 111),
        ],
    )

    /// Open, the inner display is another one, 669 points wide, that the guest
    /// shrinks to the cover's 466-point panel; its body shrinks with it. That
    /// panel is the device turned on its side: held as it opens, the volume
    /// buttons are on top and the side button on the right.
    private static let openDuo: VPhoneDeviceFrame = {
        // The simulator draws this body around a 626-point screen.
        var frame = VPhoneDeviceFrame(
            insets: Insets(top: 17, left: 17, bottom: 17, right: 17),
            screenCorners: Corners(55 * 626 / 669),
            bodyCorners: Corners(55 * 626 / 669 + 17),
            band: 4.5,
            finish: .titanium,
            isHinged: true,
            buttons: [
                Button(key: .volumeUp, edge: .left, start: 114, length: 61),
                Button(key: .volumeDown, edge: .left, start: 188, length: 61),
                Button(key: .side, edge: .top, start: 196, length: 105),
            ],
        ).scaled(by: 466 / 626)
        // The window keeps its size as the device opens and closes.
        let closed = closedDuo.outerSize(panel: .zero)
        let across = (closed.width - frame.insets.left - frame.insets.right) / 2
        let along = (closed.height - frame.insets.top - frame.insets.bottom) / 2
        frame.margins = Insets(top: along, left: across, bottom: along, right: across)
        return frame
    }()

    // MARK: iPad and Apple Watch

    private struct PadBody {
        let inset, corner: CGFloat
        let volumeEdge: Edge
        let volumeUp, volumeDown, volumeLength: CGFloat
        /// From the body's right.
        let top, topLength: CGFloat

        static let mini = PadBody(inset: 60, corner: 81, volumeEdge: .top, volumeUp: 158, volumeDown: 82, volumeLength: 63, top: 82, topLength: 109)
        static let regular = PadBody(inset: 59, corner: 81, volumeEdge: .right, volumeUp: 120, volumeDown: 182, volumeLength: 50, top: 84, topLength: 87)
        static let pro = PadBody(inset: 46, corner: 75, volumeEdge: .right, volumeUp: 100, volumeDown: 163, volumeLength: 50, top: 74, topLength: 61)
    }

    private static func pad(_ device: VPhoneGuestDevice, radius: CGFloat, _ body: PadBody) -> VPhoneDeviceFrame {
        let width = CGFloat(device.screen.width) / CGFloat(device.screen.scale) + 2 * body.inset
        return VPhoneDeviceFrame(
            insets: Insets(top: body.inset, left: body.inset, bottom: body.inset, right: body.inset),
            screenCorners: Corners(radius),
            bodyCorners: Corners(body.corner),
            band: 4.5,
            finish: .silver,
            buttons: [
                Button(key: .volumeUp, edge: body.volumeEdge, start: body.volumeUp, length: body.volumeLength),
                Button(key: .volumeDown, edge: body.volumeEdge, start: body.volumeDown, length: body.volumeLength),
                Button(key: .side, edge: .top, start: width - body.top - body.topLength, length: body.topLength),
            ],
        )
    }

    private static let watch = VPhoneDeviceFrame(
        insets: Insets(top: 22, left: 22, bottom: 22, right: 22),
        screenCorners: Corners(50),
        bodyCorners: Corners(72),
        band: 5,
        finish: .graphite,
        buttons: [
            Button(key: .crown, edge: .right, start: 65, length: 44, height: 6.5),
            Button(key: .watchSide, edge: .right, start: 153, length: 59, height: 2),
        ],
    )

    private func scaled(by k: CGFloat) -> VPhoneDeviceFrame {
        var frame = self
        frame.insets = insets.scaled(by: k)
        frame.margins = margins.scaled(by: k)
        frame.screenCorners = screenCorners.scaled(by: k)
        frame.bodyCorners = bodyCorners.scaled(by: k)
        frame.glassCorners = glassCorners?.scaled(by: k)
        frame.band *= k
        frame.spine *= k
        frame.buttons = buttons.map {
            Button(key: $0.key, edge: $0.edge, start: $0.start * k, length: $0.length * k, height: $0.height * k)
        }
        return frame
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
