import AppKit
import Testing
@testable import VPhoneInterfaceKit

@Suite("Controls", .serialized)
@MainActor
struct ControlTests {
    @Test("A partly checked box turns on, and is an ordinary box from then on")
    func mixedCheckbox() {
        var reported: [Bool] = []
        let box = VPhoneCheckbox("Box") { reported.append($0) }
        box.showMixed()
        #expect(box.state == .mixed)
        box.performClick(nil)
        #expect(box.state == .on)
        box.performClick(nil)
        #expect(box.state == .off)

        // Set by the model after having been mixed.
        box.showMixed()
        box.isOn = true
        box.performClick(nil)
        #expect(box.state == .off)
        #expect(reported == [true, false, false])
    }

    @Test("Setting a control's value does not report a change")
    func silentValues() {
        var changes = 0
        let toggle = VPhoneSwitch { _ in changes += 1 }
        toggle.isOn = true
        let slider = VPhoneSlider(0 ... 10, onChange: { _ in changes += 1 }, onCommit: { _ in changes += 1 })
        slider.value = 4
        let stepper = VPhoneStepper(0 ... 10, value: 1) { _ in changes += 1 }
        stepper.value = 5
        let segments = VPhoneSegments([(1, "One"), (2, "Two")], selected: 1) { _ in changes += 1 }
        segments.selected = 2
        let field = VPhoneTextField { _ in changes += 1 }
        field.text = "text"
        #expect(changes == 0)
        #expect(toggle.isOn && slider.value == 4 && stepper.value == 5 && segments.selected == 2)
    }

    @Test("A slider with a step stops at its steps")
    func sliderSteps() {
        var committed: [Double] = []
        let slider = VPhoneSlider(1 ... 2, step: 0.25, onCommit: { committed.append($0) })
        slider.doubleValue = 1.6
        slider.sendAction(slider.action, to: slider.target)
        #expect(slider.value == 1.5)
        #expect(committed == [1.5])
    }

    @Test("Return and Escape reach the buttons after a click into text that can be selected")
    func selectableLabelKeys() throws {
        var presses: [String] = []
        let label = VPhoneLabel("Some text", selectable: true)
        let done = VPhoneButton("Done") { presses.append("done") }
        done.keyEquivalent = "\r"
        let cancel = VPhoneButton("Cancel") { presses.append("cancel") }
        cancel.keyEquivalent = "\u{1B}"
        let controller = NSViewController()
        controller.view = VPhoneStackView.vertical(spacing: 8, [label, done, cancel])
        let window = showWindow(controller, width: 300, height: 200)
        label.selectText(nil)
        #expect(window.firstResponder is NSTextView)

        for (characters, keyCode) in [("\r", UInt16(36)), ("\u{1B}", 53)] {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode,
            ))
            label.selectText(nil)
            window.sendEvent(event)
        }
        #expect(presses == ["done", "cancel"])
        window.close()
    }

    @Test("A menu has no separator at its ends, or two in a row")
    func menuSeparators() {
        let menu = NSMenu(items: [
            .separator(),
            VPhoneMenuItem("One") {},
            .separator(),
            .separator(),
            VPhoneMenuItem("Two", isEnabled: false) {},
            .separator(),
        ])
        #expect(menu.items.map(\.isSeparatorItem) == [false, true, false])
        #expect(menu.items.map(\.isEnabled) == [true, false, false])
    }

    @Test("Panes open at their own lengths, and the open one takes the rest")
    func splitPanes() {
        let sidebar = NSView()
        let main = NSView()
        let inspector = NSView()
        let controller = NSViewController()
        controller.view = VPhoneSplitView(sideBySide: true, [
            .init(sidebar, min: 100, ideal: 180),
            .init(main, min: 200),
            .init(inspector, min: 150, ideal: 220),
        ])
        let window = showWindow(controller, width: 900, height: 300)
        window.layoutIfNeeded()
        #expect(abs(sidebar.frame.width - 180) < 1)
        #expect(abs(inspector.frame.width - 220) < 1)

        window.setContentSize(NSSize(width: 700, height: 300))
        window.layoutIfNeeded()
        #expect(abs(sidebar.frame.width - 180) < 1)
        #expect(abs(inspector.frame.width - 220) < 1)
        #expect(main.frame.width >= 200)
        window.close()
    }
}
