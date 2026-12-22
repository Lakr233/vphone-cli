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
}
