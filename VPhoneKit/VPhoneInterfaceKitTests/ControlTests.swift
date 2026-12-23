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

    @Test("A colored symbol keeps the mark cut out of it")
    func coloredSymbol() throws {
        let image = NSImage.symbol("exclamationmark.triangle.fill", size: 60, color: .systemYellow, label: "Warning")
        #expect(image.accessibilityDescription == "Warning")
        let data = try #require(image.tiffRepresentation)
        let pixels = try #require(NSBitmapImageRep(data: data))
        let column = pixels.pixelsWide / 2
        let opacity = (0 ..< pixels.pixelsHigh).map { pixels.colorAt(x: column, y: $0)?.alphaComponent ?? 0 }
        let first = try #require(opacity.firstIndex { $0 > 0.9 })
        let last = try #require(opacity.lastIndex { $0 > 0.9 })
        #expect(opacity[first ... last].contains { $0 < 0.1 })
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

    @Test("Menus and their items can be copied, as a toolbar's overflow menu does")
    func menuCopies() throws {
        var chosen = 0
        let item = VPhoneMenuItem("One", key: "1") { chosen += 1 }
        let copy = try #require(item.copy() as? NSMenuItem)
        #expect(copy.title == "One")
        #expect(copy.keyEquivalent == "1")
        _ = try copy.target?.perform(#require(copy.action))
        #expect(chosen == 1)

        let menu = VPhoneDynamicMenu(title: "Menu") { [VPhoneMenuItem("Now") {}] }
        let menuCopy = try #require(menu.copy() as? NSMenu)
        menuCopy.delegate?.menuNeedsUpdate?(menuCopy)
        #expect(menuCopy.items.map(\.title) == ["Now"])
    }

    @Test("A shortcut matches the Latin letter of a layout for another script")
    func shortcutLayouts() throws {
        var pressed = 0
        let shortcut = VPhoneShortcut("r") { pressed += 1 }
        for (characters, plain) in [("r", "r"), ("r", "к"), ("t", "е")] {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
                context: nil, characters: characters, charactersIgnoringModifiers: plain, isARepeat: false, keyCode: 15,
            ))
            _ = shortcut.perform(event)
        }
        #expect(pressed == 2)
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

    @Test("What a pane shows does not move the divider")
    func splitContent() {
        let list = NSView()
        let detail = VPhoneSwitcherView()
        let controller = NSViewController()
        controller.view = VPhoneSplitView(sideBySide: true, [
            .init(list, min: 100, ideal: 200),
            .init(detail, min: 100),
        ])
        let window = showWindow(controller, width: 600, height: 300)
        window.layoutIfNeeded()
        let narrow = NSView()
        let width = narrow.widthAnchor.constraint(equalToConstant: 120)
        width.priority = .init(300)
        width.isActive = true
        detail.show(narrow)
        window.layoutIfNeeded()
        #expect(abs(list.frame.width - 200) < 1)
        window.close()
    }

    @Test("The text of an empty list has a readable width, or the pane's if that is less")
    func emptyStateWidth() {
        for (width, expected) in [(560.0, 360.0), (240.0, 200.0)] {
            let controller = NSViewController()
            controller.view = VPhoneEmptyStateView(
                "Guest Not Connected",
                symbol: "iphone.slash",
                message: "Device information appears once vphoned connects. Start the VM, then choose Refresh.",
            )
            let window = showWindow(controller, width: width, height: 400)
            window.layoutIfNeeded()
            let labels = all(VPhoneLabel.self, in: controller.view)
            #expect(labels.count == 2)
            for label in labels {
                #expect(abs(label.frame.width - expected) < 6)
            }
            window.close()
        }
    }

    @Test("An error that does not fit scrolls, with its button in sight")
    func emptyStateScrolls() throws {
        let button = VPhoneButton("Try Again") {}
        let empty = VPhoneEmptyStateView(actions: [button])
        let controller = NSViewController()
        controller.view = empty
        let window = showWindow(controller, width: 600, height: 380)
        for (lines, fits) in [(1, true), (24, false), (2, true)] {
            empty.set("Unable to List Patches", symbol: "exclamationmark.triangle", message: (1 ... lines).map { "line \($0)" }.joined(separator: "\n"))
            window.layoutIfNeeded()
            #expect(window.contentLayoutRect.height == 380)
            let scroll = try #require(all(NSScrollView.self, in: empty).first)
            let text = try #require(all(VPhoneLabel.self, in: scroll).first)
            #expect(abs(text.frame.height - text.intrinsicContentSize.height) < 1)
            #expect((scroll.contentView.bounds.height >= text.frame.height - 0.5) == fits)
            #expect(scroll.contentView.bounds.height > 100 || fits)
            let place = button.convert(button.bounds, to: empty)
            #expect(empty.bounds.contains(place))
            #expect(!place.intersects(scroll.convert(scroll.bounds, to: empty)))
            let stack = try #require(empty.subviews.first)
            #expect(abs(stack.frame.midY - empty.bounds.midY) < 1)
            #expect(abs(stack.frame.midX - empty.bounds.midX) < 1)
            // The last line, which says why.
            text.scrollToVisible(NSRect(x: 0, y: text.isFlipped ? text.bounds.maxY - 10 : 0, width: 10, height: 10))
            let shown = text.convert(text.visibleRect, to: scroll.documentView)
            #expect(abs(shown.maxY - scroll.documentView!.bounds.maxY) < 1)
        }
        window.close()
    }

    @Test("An error opens at its beginning or its end, and stays where it was scrolled to")
    func emptyStateOpens() throws {
        let empty = VPhoneEmptyStateView()
        let controller = NSViewController()
        controller.view = empty
        let window = showWindow(controller, width: 600, height: 380)
        let scroll = try #require(all(NSScrollView.self, in: empty).first)
        func show(_ lines: Int, atEnd: Bool) throws -> (place: CGFloat, end: CGFloat) {
            let text = (1 ... lines).map { "line \($0)" }.joined(separator: "\n")
            empty.set("Unable to List Patches", symbol: "exclamationmark.triangle", message: text, opensAtEnd: atEnd)
            window.layoutIfNeeded()
            let document = try #require(scroll.documentView)
            return (scroll.contentView.bounds.minY, document.frame.height - scroll.contentView.bounds.height)
        }
        for (lines, atEnd) in [(40, true), (24, true), (40, false), (24, true), (1, true)] {
            let (place, end) = try show(lines, atEnd: atEnd)
            #expect((end > 20) == (lines > 1))
            #expect(abs(place - (atEnd ? max(end, 0) : 0)) < 1)
        }
        // The same error once more is no reason to move.
        _ = try show(40, atEnd: true)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 30))
        #expect(try show(40, atEnd: true).place == 30)
        window.close()
    }

    private func all<View: NSView>(_: View.Type, in view: NSView) -> [View] {
        view.subviews.flatMap { (($0 as? View).map { [$0] } ?? []) + all(View.self, in: $0) }
    }
}
