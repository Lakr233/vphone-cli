import AppKit
import Testing
@testable import VPhoneInterfaceKit

@Suite("Form", .serialized)
@MainActor
struct FormTests {
    private final class Controller: VPhoneViewController {
        let value = VPhoneFormRow.value("Name")
        let long = VPhoneFormRow.value("Path", String(repeating: "/long/path/component", count: 12))
        let toggleRow = VPhoneFormRow.toggle("Enabled", VPhoneSwitch())
        lazy var section = VPhoneFormSection("First", footer: "A note.", [value, long, toggleRow])

        override func viewDidLoad() {
            super.viewDidLoad()
            view.embed(VPhoneFormView([section]))
        }
    }

    @Test("A long value truncates instead of widening its row or the window")
    func longValue() {
        let controller = Controller()
        let window = showWindow(controller, width: 460, height: 400)
        #expect(controller.section.frame.width == 420)
        #expect(controller.long.frame.width == 420)
        #expect(window.contentView?.frame.width == 460)
        window.close()
    }

    @Test("A hidden row closes up, and has its width back when shown")
    func hiddenRow() {
        let controller = Controller()
        let window = showWindow(controller, width: 460, height: 400)
        let height = controller.section.frame.height

        controller.toggleRow.isHidden = true
        window.layoutIfNeeded()
        #expect(controller.section.frame.height < height)

        controller.toggleRow.isHidden = false
        window.layoutIfNeeded()
        #expect(controller.section.frame.height == height)
        #expect(controller.toggleRow.frame.width == 420)

        controller.section.isHidden = true
        window.layoutIfNeeded()
        controller.section.isHidden = false
        window.layoutIfNeeded()
        #expect(controller.section.frame.width == 420)
        window.close()
    }

    @Test("A window with a fitted form follows it as rows hide and show, up to the limit")
    func fittedHeight() {
        let rows = (0 ..< 6).map { VPhoneFormRow.value("Row \($0)", "Value") }
        let form = VPhoneFormView([VPhoneFormSection("First", rows)]).fittingContent(limit: 300)
        let controller = NSViewController()
        controller.view = NSView()
        controller.view.embed(form)
        controller.view.widthAnchor.constraint(equalToConstant: 460).isActive = true
        let window = showWindow(controller, width: 460, height: 100)
        let document = form.scrollView.documentView
        let full = form.frame.height
        #expect(full == document?.frame.height)

        for row in rows.dropFirst(2) {
            row.isHidden = true
        }
        window.layoutIfNeeded()
        let short = form.frame.height
        #expect(short < full)
        #expect(short == document?.frame.height)
        #expect(rows[0].frame.height > 20)

        for row in rows {
            row.isHidden = false
        }
        window.layoutIfNeeded()
        #expect(form.frame.height == full)

        form.setSections([VPhoneFormSection("First", (0 ..< 20).map { VPhoneFormRow.value("Row \($0)", "Value") })])
        window.layoutIfNeeded()
        #expect(form.frame.height == 300)

        // Past the limit the form scrolls; nothing in it is squeezed.
        let long = (0 ..< 4).map { VPhoneFormSection("Section \($0)", [VPhoneFormRow.value("A", "B")]) }
        form.setSections(long)
        window.layoutIfNeeded()
        let natural = VPhoneFormSection("Section", [VPhoneFormRow.value("A", "B")]).fittingSize.height
        #expect(long.allSatisfy { $0.frame.height == natural })
        window.close()
    }

    @Test("A text field fills the row beside its title")
    func fieldWidth() {
        let field = VPhoneTextField("a-rather-long-machine-name-27", look: .formRow)
        let row = VPhoneFormRow("Name", field)
        let controller = NSViewController()
        controller.view = NSView()
        controller.view.embed(VPhoneFormView([VPhoneFormSection("First", [row])]))
        let window = showWindow(controller, width: 460, height: 200)
        #expect(field.frame.width > 300)
        #expect(row.titleLabel.frame.width >= row.titleLabel.intrinsicContentSize.width)
        window.close()
    }

    @Test("Lines are drawn between shown rows only")
    func separators() {
        let controller = Controller()
        let window = showWindow(controller, width: 460, height: 400)
        #expect(!controller.value.showsSeparator)
        #expect(controller.long.showsSeparator)

        controller.value.isHidden = true
        window.layoutIfNeeded()
        #expect(!controller.long.showsSeparator)
        #expect(controller.toggleRow.showsSeparator)
        window.close()
    }

    @Test("A box whose rows were all hidden comes back with one of them")
    func hiddenBox() {
        let rows = [VPhoneFormRow.value("A", "1"), VPhoneFormRow.value("B", "2")]
        let controller = NSViewController()
        controller.view = VPhoneFormView([VPhoneFormSection("Title", rows)])
        let window = showWindow(controller, width: 460, height: 300)
        for row in rows {
            row.isHidden = true
        }
        window.layoutIfNeeded()
        #expect(rows[0].isHiddenOrHasHiddenAncestor)
        rows[1].isHidden = false
        window.layoutIfNeeded()
        #expect(!rows[1].isHiddenOrHasHiddenAncestor)
        #expect(!rows[1].showsSeparator)
        window.close()
    }

    @Test("Boxes with no text between them stand closer together")
    func sectionSpacing() {
        let sections = (1 ... 3).map { VPhoneFormSection([VPhoneFormRow.value("Row \($0)")]) }
        let form = VPhoneFormView(sections)
        let controller = VPhoneViewController()
        controller.view = form
        let window = showWindow(controller, width: 460, height: 400)
        func gap(_ first: Int, _ second: Int) -> CGFloat {
            window.layoutIfNeeded()
            let upper = sections[first].convert(sections[first].bounds, to: nil)
            let lower = sections[second].convert(sections[second].bounds, to: nil)
            return upper.minY - lower.maxY
        }
        #expect(gap(0, 1) == 10)
        #expect(gap(1, 2) == 10)
        sections[0].footer = "A note."
        sections[0].footerColor = .systemRed
        sections[0].footerColor = .secondaryLabelColor
        #expect(gap(0, 1) == 30)
        sections[2].header = "Title"
        #expect(gap(1, 2) == 30)
        sections[1].isHidden = true
        #expect(gap(0, 2) == 30)
        sections[0].footer = nil
        sections[2].header = nil
        #expect(gap(0, 2) == 10)
        sections[1].isHidden = false
        #expect(gap(0, 1) == 10)
        window.close()
    }

    @Test("A control with no text of its own is named after its row")
    func accessibilityLabels() {
        let popUp = VPhonePopUp<Int>([(1, "One")])
        let field = VPhoneTextField()
        let button = VPhoneButton("Choose…") {}
        _ = [VPhoneFormRow("Orientation", popUp), VPhoneFormRow("Name", field), VPhoneFormRow("Folder", button)]
        #expect(popUp.accessibilityLabel() == "Orientation")
        #expect(field.accessibilityLabel() == "Name")
        #expect(button.accessibilityLabel() != "Folder")
    }

    @Test("A pop-up keeps options whose titles are the same")
    func popUpOptions() {
        let popUp = VPhonePopUp<Int>([(1, "One"), (2, "Two"), (3, "Two")], selected: 3)
        #expect(popUp.numberOfItems == 3)
        #expect(popUp.selected == 3)
        popUp.setOptions([(3, "Two"), (4, "Four")])
        #expect(popUp.selected == 3)
        popUp.setOptions([(4, "Four")])
        #expect(popUp.selected == nil)
    }

    // MARK: - Fixed height

    /// A window with a form of two sections, the second with a title.
    private func twoSections(_ first: VPhoneFormSection, title: String? = "Second") -> (window: NSWindow, second: VPhoneFormSection) {
        let second = VPhoneFormSection(title, [VPhoneFormRow.value("B", "2")])
        let controller = NSViewController()
        controller.view = VPhoneFormView([first, second])
        return (showWindow(controller, width: 460, height: 500), second)
    }

    private func top(of view: NSView, in window: NSWindow) -> CGFloat {
        window.layoutIfNeeded()
        return view.convert(view.bounds, to: nil).maxY
    }

    private func button(titled title: String, in view: NSView) -> NSButton? {
        for child in view.subviews where !child.isHidden {
            if let button = child as? NSButton, button.title == title { return button }
            if let button = button(titled: title, in: child) { return button }
        }
        return nil
    }

    @Test("Kept lines stay as they are, and a message that needs more ends in a button")
    func keptLines() {
        let section = VPhoneFormSection([VPhoneFormRow.value("A", "1")], footerLines: 2)
        let (window, second) = twoSections(section)
        let empty = top(of: second, in: window)
        #expect(button(titled: VPhoneFormWording.details, in: section) == nil)

        section.footer = "A note."
        #expect(top(of: second, in: window) == empty)

        section.message = VPhoneFormMessage(String(repeating: "Something went wrong. ", count: 20), color: .errorText)
        #expect(top(of: second, in: window) == empty)
        #expect(button(titled: VPhoneFormWording.details, in: section) != nil)

        // The way out of a problem is not hidden behind the whole text.
        section.message = VPhoneFormMessage(
            String(repeating: "Something went wrong. ", count: 20), color: .errorText, action: ("Try Again", {}),
        )
        #expect(top(of: second, in: window) == empty)
        #expect(button(titled: VPhoneFormWording.details, in: section) != nil)
        #expect(button(titled: "Try Again", in: section) != nil)

        section.message = VPhoneFormMessage("Deleted.", action: ("Undo", {}))
        #expect(top(of: second, in: window) == empty)
        #expect(button(titled: VPhoneFormWording.details, in: section) == nil)
        #expect(button(titled: "Undo", in: section) != nil)

        section.message = nil
        section.footer = nil
        #expect(top(of: second, in: window) == empty)
        #expect(button(titled: "Undo", in: section) == nil)
        window.close()
    }

    /// Counts its layout passes.
    private final class CountingNote: VPhoneFormNoteView {
        var passes = 0

        override func layout() {
            passes += 1
            super.layout()
        }
    }

    @Test("A cut message settles, and its button is not taken away and put back")
    func cutMessageSettles() throws {
        // At 240 there is no room for the message's own button as well.
        for (hasAction, width) in [(false, 320), (true, 420), (true, 240)] as [(Bool, CGFloat)] {
            let note = CountingNote()
            note.lines = 1
            let controller = NSViewController()
            controller.view = NSView()
            controller.view.embed(note)
            let window = showWindow(controller, width: width, height: 40)
            var message = VPhoneFormMessage(String(repeating: "Something went wrong. ", count: 20))
            if hasAction {
                message.action = (title: "Show…", perform: {})
            }
            note.show(message)
            window.layoutIfNeeded()
            let details = try #require(button(titled: VPhoneFormWording.details, in: note))
            #expect((button(titled: "Show…", in: note) != nil) == (hasAction && width > 240))
            #expect(window.makeFirstResponder(details))
            #expect(note.passes < 6)

            note.passes = 0
            for _ in 0 ..< 10 {
                note.needsLayout = true
                window.layoutIfNeeded()
            }
            #expect(note.passes == 10)
            #expect(window.firstResponder === details)
            window.close()
        }
    }

    @Test("One kept line before a box stands in the space two titled sections have; a title has more")
    func oneKeptLine() {
        func second(footerLines: Int, title: String?) -> CGFloat {
            let form = twoSections(VPhoneFormSection([VPhoneFormRow.value("A", "1")], footerLines: footerLines), title: title)
            defer { form.window.close() }
            return top(of: form.second, in: form.window)
        }
        let titled = second(footerLines: 0, title: "Title")
        #expect(second(footerLines: 1, title: nil) == titled)
        #expect(second(footerLines: 1, title: "Title") < titled)
    }

    @Test("Pages share the height of the tallest")
    func pages() {
        func section(_ rows: Int) -> VPhoneFormSection {
            VPhoneFormSection((0 ..< rows).map { VPhoneFormRow.value("Row \($0)", "Value") })
        }
        let long = section(6)
        let pages = VPhoneFormPagesView([(page: 0, sections: [section(1)]), (page: 1, sections: [long])], selected: 0)
        let controller = NSViewController()
        controller.view = VPhoneFormView([pages])
        let window = showWindow(controller, width: 460, height: 500)
        let height = pages.frame.height
        #expect(long.isHiddenOrHasHiddenAncestor)

        pages.selected = 1
        window.layoutIfNeeded()
        #expect(pages.frame.height == height)
        #expect(long.frame.height == height)
        window.close()
    }

    @Test("A list keeps its room with no rows and with many")
    func list() {
        let list = VPhoneFormListView(visibleRows: 3, empty: "Nothing here")
        let controller = NSViewController()
        controller.view = VPhoneFormView([VPhoneFormSection([list])])
        let window = showWindow(controller, width: 460, height: 500)
        let height = list.frame.height
        for count in [3, 20, 0] {
            list.rows = (0 ..< count).map { VPhoneFormRow.value("Row \($0)", "Value") }
            window.layoutIfNeeded()
            #expect(list.frame.height == height)
        }
        window.close()
    }

    @Test("A row that does not apply stays in its place, with its control off")
    func disabledRow() {
        let toggle = VPhoneSwitch()
        let row = VPhoneFormRow.toggle("Enabled", toggle)
        let (window, second) = twoSections(VPhoneFormSection([row]))
        let place = top(of: second, in: window)

        row.isEnabled = false
        #expect(top(of: second, in: window) == place)
        #expect(!toggle.isEnabled)
        #expect(row.titleLabel.alphaValue < 1)

        row.isEnabled = true
        #expect(toggle.isEnabled)
        #expect(row.titleLabel.alphaValue == 1)
        window.close()
    }
}
