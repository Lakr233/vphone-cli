import AppKit
import VPhoneInterfaceKit

/// A form in a window off the screen, set up as a user does: by the title of a
/// row and the control in it. What is off or hidden cannot be used.
class FormControls {
    let name: String
    private(set) var windows: [NSWindow] = []
    var failures: [String] = []

    init(_ name: String) {
        self.name = name
    }

    /// The window opened last is searched first.
    @discardableResult
    func open(_ controller: NSViewController) -> NSWindow {
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.borderless]
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -10000, y: 0))
        window.orderBack(nil)
        windows.insert(window, at: 0)
        return window
    }

    func close(_ window: NSWindow) {
        window.close()
        windows.removeAll { $0 === window }
    }

    func close() {
        windows.forEach { $0.close() }
        windows = []
    }

    /// Lets the form take in a change.
    func settle(_ milliseconds: Int = 60) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
        windows.forEach { $0.layoutIfNeeded() }
    }

    static func all<View: NSView>(_: View.Type, in view: NSView) -> [View] {
        view.subviews.flatMap { (($0 as? View).map { [$0] } ?? []) + all(View.self, in: $0) }
    }

    /// The control in the row with this title, or the one VoiceOver calls so.
    private func control<Control: NSControl>(_: Control.Type, _ title: String) -> Control? {
        for view in windows.compactMap(\.contentView) {
            let inRow = Self.all(VPhoneFormRow.self, in: view)
                .filter { $0.title == title || $0.title.hasPrefix("\(title):") }
                .flatMap { Self.all(Control.self, in: $0) }
            let named = Self.all(Control.self, in: view).filter { $0.accessibilityLabel() == title }
            guard let control = (inRow + named).first(where: { !$0.isHiddenOrHasHiddenAncestor }) else { continue }
            guard control.isEnabled else {
                failures.append("\(name): “\(title)” is off")
                return nil
            }
            return control
        }
        failures.append("\(name): there is no “\(title)”")
        return nil
    }

    private func send(_ control: NSControl) async {
        control.sendAction(control.action, to: control.target)
        await settle()
    }

    func turn(_ title: String, _ isOn: Bool) async {
        guard let control = control(NSSwitch.self, title) else { return }
        if (control.state == .on) == isOn {
            failures.append("\(name): “\(title)” is \(isOn ? "on" : "off") already")
        }
        control.state = isOn ? .on : .off
        await send(control)
    }

    func choose(_ title: String, _ item: String) async {
        guard let control = control(NSPopUpButton.self, title) else { return }
        guard let index = control.itemTitles.firstIndex(where: { $0.hasPrefix(item) }) else {
            failures.append("\(name): “\(title)” does not offer “\(item)”, but \(control.itemTitles)")
            return
        }
        control.selectItem(at: index)
        await send(control)
    }

    func step(_ title: String, to value: Int) async {
        guard let control = control(NSStepper.self, title) else { return }
        control.integerValue = value
        await send(control)
    }

    func type(_ title: String, _ text: String) async {
        guard let control = control(VPhoneTextField.self, title) else { return }
        control.stringValue = text
        control.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: control))
        await settle()
    }

    /// A segment of the page control.
    func show(page: String) async {
        for control in windows.compactMap(\.contentView).flatMap({ Self.all(NSSegmentedControl.self, in: $0) }) {
            for index in 0 ..< control.segmentCount where control.label(forSegment: index) == page {
                control.selectedSegment = index
                await send(control)
                return
            }
        }
        failures.append("\(name): there is no page “\(page)”")
    }

    private func button(_ title: String) -> NSButton? {
        windows.compactMap(\.contentView).flatMap { Self.all(NSButton.self, in: $0) }
            .first { ($0.title == title || $0.toolTip == title) && $0.isEnabled && !$0.isHiddenOrHasHiddenAncestor }
    }

    func canPress(_ title: String) -> Bool {
        button(title) != nil
    }

    /// Presses a button by its title or its tooltip, once it is on.
    @discardableResult
    func press(_ title: String) async -> Bool {
        for _ in 0 ..< 40 {
            if let button = button(title) {
                button.performClick(nil)
                await settle()
                return true
            }
            await settle()
        }
        failures.append("\(name): “\(title)” cannot be pressed")
        return false
    }
}
