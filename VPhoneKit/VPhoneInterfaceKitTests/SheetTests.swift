import AppKit
import Testing
@testable import VPhoneInterfaceKit

@Suite("Sheet", .serialized)
@MainActor
struct SheetTests {
    private final class Sheet: VPhoneSheetController {
        override func viewDidLoad() {
            super.viewDidLoad()
            install(
                content: VPhoneFormView([VPhoneFormSection([VPhoneFormRow.text("Some text.")])]).fittingContent(limit: 300),
                actions: [VPhoneButton("Cancel") { [weak self] in self?.dismissSheet() }.asCancel()],
            )
        }
    }

    @Test("A sheet has its width, reports its end, and is freed")
    func presentation() async {
        let window = showWindow(NSViewController(), width: 600, height: 400)
        weak var released: Sheet?
        var isDismissed = false
        do {
            let sheet = Sheet(title: "A sheet", width: 420)
            released = sheet
            window.present(sheet) { isDismissed = true }
            #expect(window.attachedSheet?.frame.width == 420)
            await settle(500)
            sheet.dismissSheet()
        }
        await settle(until: { isDismissed && released == nil })
        #expect(isDismissed)
        #expect(window.attachedSheet == nil)
        #expect(released == nil)
        window.close()
    }

    /// A sheet whose text grows while it is open.
    private final class GrowingSheet: VPhoneSheetController {
        let section = VPhoneFormSection([VPhoneFormRow.text("Some text.")])

        override func viewDidLoad() {
            super.viewDidLoad()
            install(content: VPhoneFormView([section]).fittingContent(limit: 300), actions: [VPhoneButton("Done")])
        }
    }

    @Test("A sheet follows its content, unless it was made to keep its height", arguments: [false, true])
    func height(keepsHeight: Bool) async {
        let window = showWindow(NSViewController(), width: 600, height: 500)
        let sheet = GrowingSheet(title: "A sheet", width: 420, keepsHeight: keepsHeight)
        window.present(sheet)
        await settle(500)
        let height = sheet.view.frame.height
        sheet.section.footer = "A note that comes later.\nAnd another line of it."
        await settle(300)
        if keepsHeight {
            #expect(sheet.view.frame.height == height)
        } else {
            #expect(sheet.view.frame.height > height + 20)
        }
        window.close()
    }

    @Test("A sheet ends and is freed when the window under it closes")
    func parentCloses() async {
        let window = showWindow(NSViewController(), width: 600, height: 400)
        weak var released: Sheet?
        var isDismissed = false
        do {
            let sheet = Sheet(title: "A sheet", width: 420)
            released = sheet
            window.present(sheet) { isDismissed = true }
            await settle(500)
        }
        window.close()
        await settle(until: { isDismissed && released == nil })
        #expect(isDismissed)
        #expect(released == nil)
    }
}
