import AppKit
import VPhoneInterfaceKit

/// One form in a window off the screen.
final class FormStage {
    /// A line the stand-in for `vphone-cli` writes. Output belongs in the
    /// console window; no form may show it.
    static let consoleLine = "[*] Guest Environment Update: Apricot"

    let name: String
    let controller: NSViewController
    private let window: NSWindow
    private var first: [CGFloat]?
    private var firstState = ""
    private var state = ""
    /// Where each row was first seen, by page and title.
    private var places: [String: CGFloat] = [:]
    private(set) var failures: [String] = []
    /// The page shown, for the names of the pictures.
    var part = ""

    init(_ name: String, size: NSSize? = nil, _ controller: NSViewController) {
        self.name = name
        self.controller = controller
        window = NSWindow(contentViewController: controller)
        window.styleMask = [.borderless]
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -10000, y: 0))
        window.orderBack(nil)
        if let size {
            controller.view.width(size.width)
            controller.view.height(size.height)
            window.setContentSize(size)
        }
    }

    /// The window's height, that of the content of every form in it, and of
    /// the room of every table, or of the place it shares with what stands
    /// there while there is none.
    private var heights: [CGFloat] {
        let places = FormHeightRun.all(VPhoneSwitcherView.self, in: controller.view)
        return [window.contentView?.frame.height ?? 0] + Self.forms(in: controller.view).map {
            $0.scrollView.documentView?.frame.height ?? 0
        } + places.map(\.frame.height) + FormHeightRun.all(NSTableView.self, in: controller.view).filter { table in
            !table.isHiddenOrHasHiddenAncestor && !places.contains { table.isDescendant(of: $0) }
        }.map {
            $0.enclosingScrollView?.frame.height ?? 0
        }
    }

    /// The rows of the forms that show, by title. A row of a list scrolls.
    private var rows: [String: CGFloat] {
        var rows: [String: CGFloat] = [:]
        for form in Self.forms(in: controller.view) where !form.isHiddenOrHasHiddenAncestor {
            for row in FormHeightRun.all(VPhoneFormRow.self, in: form)
                where !row.title.isEmpty && !row.isHiddenOrHasHiddenAncestor && row.enclosingScrollView === form.scrollView
            {
                rows["\(part)/\(row.title)"] = row.convert(row.bounds, to: form.scrollView.documentView).minY
            }
        }
        return rows
    }

    private static func forms(in view: NSView) -> [VPhoneFormView] {
        view.subviews.flatMap { ($0 as? VPhoneFormView).map { [$0] } ?? [] + forms(in: $0) }
    }

    /// Lets the form take in a state, and compares it with the first one.
    func check(_ stateName: String, wait: Int = 150, dark: Bool = false) async {
        state = part.isEmpty ? stateName : "\(part)-\(stateName)"
        try? await Task.sleep(for: .milliseconds(wait))
        window.layoutIfNeeded()
        let heights = heights
        if let first {
            if heights != first {
                failures.append("\(name): \(state) is \(heights), \(firstState) is \(first)")
            }
        } else {
            first = heights
            firstState = state
        }
        for (row, place) in rows {
            if let known = places[row], abs(known - place) > 0.5 {
                failures.append("\(name): “\(row)” moves from \(known) to \(place) in \(state)")
            }
            places[row] = places[row] ?? place
        }
        for label in FormHeightRun.all(NSTextField.self, in: controller.view)
            where !label.isHiddenOrHasHiddenAncestor && label.stringValue.contains("Guest Environment Update")
        {
            failures.append("\(name): \(state) shows the console's “\(label.stringValue)”")
        }
        draw(state, .aqua, "light")
        if dark {
            draw(state, .darkAqua, "dark")
            window.appearance = nil
        }
    }

    /// Whether a text shows, in the state checked last.
    func expect(_ text: String, shown: Bool = true) {
        let labels = FormHeightRun.all(NSTextField.self, in: controller.view).map { (view: $0 as NSView, text: $0.stringValue.replacing("\u{FFFC} ", with: "")) }
        let buttons = FormHeightRun.all(NSButton.self, in: controller.view).map { (view: $0 as NSView, text: $0.title) }
        if (labels + buttons).contains(where: { !$0.view.isHiddenOrHasHiddenAncestor && $0.text == text }) != shown {
            failures.append("\(name): \(state) \(shown ? "does not show" : "shows") “\(text)”")
        }
    }

    /// Whether a text or a button is in sight, not scrolled away, in the
    /// state checked last.
    func expectInSight(_ text: String) {
        let labels = FormHeightRun.all(NSTextField.self, in: controller.view).filter { $0.stringValue.contains(text) } as [NSView]
        let buttons = FormHeightRun.all(NSButton.self, in: controller.view).filter { $0.title == text }
        if !(labels + buttons).contains(where: { !$0.isHiddenOrHasHiddenAncestor && $0.visibleRect.height >= $0.bounds.height - 1 }) {
            failures.append("\(name): “\(text)” is out of sight in \(state)")
        }
    }

    /// Whether a list that failed shows the end of its text, which does not
    /// fit, or the beginning.
    func expectReason(atEnd: Bool) {
        let views = FormHeightRun.all(VPhoneEmptyStateView.self, in: controller.view).filter { !$0.isHiddenOrHasHiddenAncestor }
        guard let scroll = views.lazy.compactMap({ FormHeightRun.first(NSScrollView.self, in: $0) }).first, let text = scroll.documentView else {
            failures.append("\(name): no text to scroll in \(state)")
            return
        }
        let hidden = text.frame.height - scroll.contentView.bounds.height
        let place = scroll.contentView.bounds.minY
        if hidden < 20 || abs(place - (atEnd ? hidden : 0)) > 1 {
            failures.append("\(name): the text starts at \(place) of \(hidden) in \(state)")
        }
    }

    /// Every column of the table is in sight, without scrolling sideways.
    func expectAllColumns() {
        let table = FormHeightRun.all(NSTableView.self, in: controller.view).first
        if let table, table.visibleRect.width >= table.bounds.width - 1 { return }
        failures.append("\(name): the table is \(table?.bounds.width ?? 0) pt wide with \(table?.visibleRect.width ?? 0) pt in sight in \(state)")
    }

    func close() {
        window.close()
    }

    private func draw(_ state: String, _ appearance: NSAppearance.Name, _ suffix: String) {
        guard let folder = ProcessInfo.processInfo.environment["FORM_PICTURES"], let view = window.contentView else { return }
        window.appearance = NSAppearance(named: appearance)
        window.layoutIfNeeded()
        view.display()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        // The window's own color is not part of what the view draws.
        let picture = NSImage(size: view.bounds.size)
        picture.addRepresentation(bitmap)
        guard let filled = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: filled)
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            view.bounds.fill()
            picture.draw(in: view.bounds)
        }
        NSGraphicsContext.restoreGraphicsState()
        try? filled.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name)-\(state)-\(suffix).png"))
    }
}
