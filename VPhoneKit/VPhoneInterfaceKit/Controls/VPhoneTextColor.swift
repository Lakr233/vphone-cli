import AppKit

public extension NSColor {
    /// Red for text: the system's red is for shapes, and too light to read at
    /// the size of a footer. These are the tones of Increase Contrast.
    static let errorText = text(light: 0xD70015, dark: 0xFF6961)
    /// Orange for text, for the same reason.
    static let warningText = text(light: 0xC93400, dark: 0xFFB340)

    private static func text(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(rgb: dark) : NSColor(rgb: light)
        }
    }

    private convenience init(rgb: UInt32) {
        self.init(
            srgbRed: CGFloat(rgb >> 16 & 0xFF) / 255,
            green: CGFloat(rgb >> 8 & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1,
        )
    }
}
