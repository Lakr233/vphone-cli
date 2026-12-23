import AppKit
import VPhoneInterfaceKit

/// New Machine's Advanced Options: six pages behind a segmented control, over
/// the basic page. It edits New Machine's own state, so Done only closes it.
final class VPhoneLaunchpadNewMachineAdvancedController: VPhoneSheetController {
    typealias Page = VPhoneLaunchpadNewMachineController.Page

    private let form: VPhoneLaunchpadNewMachineForm
    private let switcher = VPhoneSwitcherView()
    private var pages: [Page: VPhoneLaunchpadNewMachineAdvancedView] = [:]

    init(form: VPhoneLaunchpadNewMachineForm) {
        self.form = form
        super.init(title: String(localized: "Advanced Options"), width: VPhoneLaunchpadSheetSize.width, keepsHeight: true)
    }

    private lazy var segments = VPhoneSegments<Page>([
        (.hardware, String(localized: "Hardware")),
        (.template, String(localized: "Template")),
        (.slimming, String(localized: "Slimming")),
        (.firmware, String(localized: "Firmware")),
        (.patches, String(localized: "Patches")),
        (.storage, String(localized: "Storage")),
    ]) { [form] in form.open($0) }

    override func viewDidLoad() {
        super.viewDidLoad()
        install(
            content: VPhoneLaunchpadSheetPagesView(segments, over: switcher),
            actions: [
                VPhoneButton(String(localized: "Done")) { [weak self] in self?.dismissSheet() }.asDefault(),
            ],
        )
        // One height for every page; the form scrolls.
        view.height(500)
        observe { controller in
            let page = controller.form.page
            controller.segments.selected = page
            controller.switcher.show(controller.view(for: page))
        }
    }

    private func view(for page: Page) -> NSView {
        if let view = pages[page] {
            return view
        }
        let view = VPhoneLaunchpadNewMachineAdvancedView(page: page, form: form)
        pages[page] = view
        return view
    }
}
