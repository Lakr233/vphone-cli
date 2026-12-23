import AppKit

/// Where a window opens that has no remembered place: beside the machine, whose
/// screen it is there to change.
enum VPhoneGuestToolPlace {
    static let gap: CGFloat = 12
    /// The title bar of a window, which stays in view under the next one.
    static let step: CGFloat = 52

    /// The frame of a window of `size`, with its top in line with the machine's:
    /// right of it, or left of it, or where neither has room at the edge of the
    /// screen where it covers less of the machine. All are in the coordinates of
    /// the screens.
    ///
    /// - Parameters:
    ///   - visible: the machine's screen without the menu bar and the Dock. The
    ///     window never leaves it, and is made smaller if it has to be.
    ///   - others: windows to keep in view. The other side of the machine is
    ///     used for that, or else a place a little lower.
    static func frame(
        for size: NSSize,
        beside machine: NSRect,
        in visible: NSRect,
        others: [NSRect] = [],
    ) -> NSRect {
        let size = NSSize(width: min(size.width, visible.width), height: min(size.height, visible.height))
        let y = min(max(machine.maxY - size.height, visible.minY), visible.maxY - size.height)
        func place(_ x: CGFloat) -> NSRect {
            NSRect(origin: NSPoint(x: x, y: y), size: size)
        }
        func covered(_ frame: NSRect) -> CGFloat {
            let common = frame.intersection(machine)
            return common.width * common.height
        }

        var places = [place(machine.maxX + gap), place(machine.minX - gap - size.width)]
            .filter { $0.minX >= visible.minX && $0.maxX <= visible.maxX }
        if places.isEmpty {
            let right = place(visible.maxX - size.width)
            let left = place(visible.minX)
            places = [covered(left) < covered(right) ? left : right]
        }
        if let free = places.first(where: { place in !others.contains { $0.intersects(place) } }) {
            return free
        }
        var lower = places[0]
        while lower.minY - step >= visible.minY,
              others.contains(where: { $0.intersects(lower) && abs($0.maxY - lower.maxY) < step })
        {
            lower.origin.y -= step
        }
        return lower
    }
}

extension NSWindow {
    /// Puts a window where it was the last time, or the first time beside the
    /// machine.
    func restorePlace(named name: FrameAutosaveName) {
        if !setFrameUsingName(name) {
            let machine = NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("vphone-scene-") == true }
            if let machine, let visible = machine.screen?.visibleFrame {
                let others = NSApp.windows.filter {
                    $0.isVisible && $0.styleMask.contains(.titled) && $0 !== machine && $0 !== self
                }
                let place = VPhoneGuestToolPlace.frame(
                    for: frame.size,
                    beside: machine.frame,
                    in: visible,
                    others: others.map(\.frame),
                )
                setFrame(place, display: false)
            } else {
                center()
            }
        }
        setFrameAutosaveName(name)
    }
}
