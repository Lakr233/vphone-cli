import AppKit
import VPhoneInterfaceKit

/// A sheet for a machine's console, which `vm launch` writes, or a creation log.
final class VPhoneLaunchpadConsoleController: VPhoneSheetController {
    private let url: URL

    /// - Parameter title: the sheet's title, already localized.
    init(title: String, url: URL) {
        self.url = url
        super.init(title: title, width: VPhoneLaunchpadSheetSize.wide)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let content = NSView()
        content.embed(
            VPhoneLaunchpadLogTerminalView(url: url).minHeight(560),
            insets: NSEdgeInsets(horizontal: 16, vertical: 12),
        )
        install(content: content, actions: [
            VPhoneButton(String(localized: "Close")) { [weak self] in self?.dismissSheet() }.asCancel(),
        ])
    }
}
