import AppKit
import Testing
@testable import VPhoneInterfaceKit

@Suite("Observation", .serialized)
@MainActor
struct ObservationTests {
    private final class Controller: VPhoneViewController {
        let model = InterfaceTestModel()
        var shownName = ""
        var counts: [Int] = []
        var starts = 0
        var restarts = 0

        override func viewDidLoad() {
            super.viewDidLoad()
            observe { $0.shownName = $0.model.name }
            observeChange(of: { $0.model.count }) { controller, count in
                controller.counts.append(count)
                // Read here, and so not observed.
                _ = controller.model.isOn
            }
            task { [weak self] in self?.starts += 1 }
            task(id: { [model] in model.name }) { [weak self] in self?.restarts += 1 }
        }
    }

    @Test("A view follows its model, and a callback hears only its own value")
    func follows() async {
        let controller = Controller()
        let window = showWindow(controller, width: 200, height: 200)
        #expect(controller.shownName == "a")
        #expect(controller.counts.isEmpty)

        controller.model.name = "b"
        controller.model.count = 1
        controller.model.count = 2
        await settle(until: { controller.shownName == "b" && !controller.counts.isEmpty })
        #expect(controller.shownName == "b")
        #expect(controller.counts == [2])

        controller.model.isOn = true
        await settle()
        #expect(controller.counts == [2])
        window.close()
    }

    @Test("Tasks run until the window closes, and start again when their value changes")
    func tasks() async {
        let controller = Controller()
        let window = showWindow(controller, width: 200, height: 200)
        await settle(until: { controller.starts == 1 && controller.restarts == 1 })
        #expect(controller.starts == 1)
        #expect(controller.restarts == 1)

        controller.model.name = "b"
        await settle(until: { controller.restarts == 2 })
        #expect(controller.starts == 1)
        #expect(controller.restarts == 2)

        window.orderOut(nil)
        await settle()
        window.orderBack(nil)
        await settle()
        #expect(controller.starts == 1)

        window.close()
        await settle()
        controller.model.name = "c"
        await settle()
        #expect(controller.restarts == 2)
        window.orderBack(nil)
        await settle(until: { controller.starts == 2 && controller.restarts == 3 })
        #expect(controller.starts == 2)
        #expect(controller.restarts == 3)
        window.close()
    }

    @Test("An observation does not keep its owner")
    func releases() async {
        weak var released: Controller?
        let model: InterfaceTestModel
        do {
            let controller = Controller()
            released = controller
            model = controller.model
            _ = controller.view
        }
        await settle()
        model.name = "c"
        await settle(until: { released == nil })
        #expect(released == nil)
    }
}
