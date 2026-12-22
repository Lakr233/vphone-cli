import AppKit

// MARK: - Title Bar Plate

/// The title bar's own background, for a window whose content is only the
/// device: the window is clear, so without it the title and the window buttons
/// would float on the desktop.
final class VPhoneTitlebarPlate: NSView {
/// The corners of the system's own windows with a toolbar.
private static let radius: CGFloat = if #available(macOS 26.0, *) { 26 } else { 10 }

private let background = NSVisualEffectView()
private let outline = CALayer()

/// Makes `window` clear around its content and puts a plate under its
/// title bar.
static func install(in window: NSWindow) -> VPhoneTitlebarPlate? {
    guard let titlebar = window.standardWindowButton(.closeButton)?.superview else { return nil }
    let plate = VPhoneTitlebarPlate(frame: titlebar.bounds)
    plate.autoresizingMask = [.width, .height]
    titlebar.addSubview(plate, positioned: .below, relativeTo: nil)
    window.titlebarSeparatorStyle = .none
    plate.follow(fullScreen: false, window: window)
    return plate
}

override private init(frame: NSRect) {
    super.init(frame: frame)
    wantsLayer = true
    background.material = .titlebar
    background.blendingMode = .behindWindow
    background.maskImage = Self.mask(radius: Self.radius)
    background.frame = bounds
    background.autoresizingMask = [.width, .height]
    addSubview(background)
    outline.borderWidth = 0.5
    outline.cornerRadius = Self.radius
    outline.zPosition = 1
    layer?.addSublayer(outline)
}

override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    outline.frame = bounds
    effectiveAppearance.performAsCurrentDrawingAppearance {
        outline.borderColor = NSColor.separatorColor.cgColor
    }
    CATransaction.commit()
}

override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsLayout = true
}

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// A full-screen window has no desktop behind it, and its title bar is the
    /// system's own.
    func follow(fullScreen: Bool, window: NSWindow) {
        isHidden = fullScreen
        window.isOpaque = fullScreen
        window.backgroundColor = fullScreen ? .black : .clear
        window.titlebarAppearsTransparent = !fullScreen
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    private static func mask(radius: CGFloat) -> NSImage {
        let side = radius * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}
