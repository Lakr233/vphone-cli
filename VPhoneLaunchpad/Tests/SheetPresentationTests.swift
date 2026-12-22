import AppKit
import Observation
import VPhoneInterfaceKit

@Observable
private final class Requests {
    var copy: Int?
    var panel: String?
    var error: String?
    var detail: String?
}

private final class Sheet: VPhoneSheetController {
    let name: String

    init(_ name: String) {
        self.name = name
        super.init(title: name, width: 300)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        install(content: VPhoneLabel(name), actions: [
            VPhoneButton("Done") { [weak self] in self?.dismissSheet() }.asDefault(),
        ])
    }

    func presentDetail(_ requests: Requests) {
        present(VPhoneLaunchpadPresentation(item: { requests.detail }, id: { $0 }) { detail, window, done in
            window.present(Sheet(detail), onDismiss: done)
        } onDismiss: { _ in
            requests.detail = nil
        })
    }
}

@main
private enum SheetPresentationTests {
    static let requests = Requests()

    static func main() {
        _ = NSApplication.shared
        let content = VPhoneViewController()
        let window = NSWindow(contentViewController: content)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 600, height: 400))
        window.setFrameOrigin(NSPoint(x: -10000, y: 0))
        let requests = requests
        content.present(VPhoneLaunchpadPresentation(item: { requests.copy }, id: { $0 }) { copy, window, done in
            window.present(Sheet("copy \(copy)"), onDismiss: done)
        } onDismiss: { _ in })
        content.present(VPhoneLaunchpadPresentation(item: { requests.panel }, id: { $0 }) { panel, window, done in
            window.present(Sheet(panel), onDismiss: done)
        } onDismiss: { panel in
            if requests.panel == panel {
                requests.panel = nil
            }
        })
        content.present(VPhoneLaunchpadPresentation(
            item: { requests.panel == nil ? requests.error : nil },
            id: { $0 },
        ) { error, window, done in
            window.present(Sheet(error), onDismiss: done)
        } onDismiss: { error in
            if requests.panel == nil, requests.error == error {
                requests.error = nil
            }
        })
        window.orderBack(nil)

        // A sheet the user is in stays when the one under it is done.
        requests.copy = 1
        expect(window, ["copy 1"])
        requests.panel = "New Machine"
        expect(window, ["copy 1", "New Machine"])
        requests.copy = nil
        wait(0.6)
        expect(window, ["copy 1", "New Machine"])
        precondition(requests.panel == "New Machine")
        dismissTop(of: window)
        expect(window, [])
        precondition(requests.panel == nil)

        // The next copy waits its turn too.
        requests.copy = 2
        expect(window, ["copy 2"])
        requests.panel = "Templates"
        expect(window, ["copy 2", "Templates"])
        requests.copy = 3
        wait(0.6)
        expect(window, ["copy 2", "Templates"])
        dismissTop(of: window)
        expect(window, ["copy 3"])
        requests.copy = nil
        expect(window, [])

        // One panel gives way to another.
        requests.panel = "Host Setup"
        expect(window, ["Host Setup"])
        requests.panel = "Core Bundle"
        expect(window, ["Core Bundle"])
        requests.panel = nil
        expect(window, [])

        // A sheet takes along what was opened from it, however that was done.
        requests.panel = "New Machine"
        expect(window, ["New Machine"])
        window.attachedSheet?.present(Sheet("Advanced Options"))
        expect(window, ["New Machine", "Advanced Options"])
        requests.panel = nil
        expect(window, [])
        requests.panel = "New Machine"
        expect(window, ["New Machine"])
        (window.attachedSheet?.contentViewController as? Sheet)?.presentDetail(requests)
        requests.detail = "Patches"
        expect(window, ["New Machine", "Patches"])
        window.attachedSheet?.attachedSheet?.present(Sheet("Filter"))
        expect(window, ["New Machine", "Patches", "Filter"])
        requests.panel = "Templates"
        expect(window, ["Templates"])
        precondition(requests.detail == nil)
        requests.panel = nil
        expect(window, [])

        // With one of its own open too, it still waits for one from elsewhere.
        requests.copy = 4
        expect(window, ["copy 4"])
        window.attachedSheet?.present(Sheet("Details"))
        expect(window, ["copy 4", "Details"])
        requests.panel = "New Machine"
        expect(window, ["copy 4", "Details", "New Machine"])
        requests.copy = nil
        wait(0.6)
        expect(window, ["copy 4", "Details", "New Machine"])
        dismissTop(of: window)
        expect(window, [])

        // An error leaves for a panel, which does not end up over it, and the
        // error itself is kept for the panel to show.
        requests.error = "Failed"
        expect(window, ["Failed"])
        requests.panel = "Host Setup"
        expect(window, ["Host Setup"])
        precondition(requests.error == "Failed")
        requests.error = nil
        requests.panel = nil
        expect(window, [])

        // Dismissed by the user, it is cleared.
        requests.error = "Failed"
        expect(window, ["Failed"])
        dismissTop(of: window)
        expect(window, [])
        precondition(requests.error == nil)
        print("Sheets stack, wait for the one over them, and give way: passed")
    }

    static func sheets(of window: NSWindow) -> [String] {
        var names: [String] = []
        var next = window.attachedSheet
        while let sheet = next {
            names.append((sheet.contentViewController as? Sheet)?.name ?? "?")
            next = sheet.attachedSheet
        }
        return names
    }

    static func dismissTop(of window: NSWindow) {
        var top = window
        while let sheet = top.attachedSheet {
            top = sheet
        }
        (top.contentViewController as? Sheet)?.dismissSheet()
    }

    static func wait(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    static func expect(_ window: NSWindow, _ names: [String], line: UInt = #line) {
        let deadline = Date(timeIntervalSinceNow: 5)
        while sheets(of: window) != names, Date() < deadline {
            wait(0.02)
        }
        precondition(sheets(of: window) == names, "line \(line): \(sheets(of: window)), expected \(names)")
    }
}
