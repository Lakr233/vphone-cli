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
