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
