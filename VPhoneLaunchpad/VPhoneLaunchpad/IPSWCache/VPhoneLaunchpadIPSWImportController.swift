import AppKit
import VPhoneInterfaceKit

/// The progress of an IPSW's copy into the cache, with Cancel. It closes with
/// the copy, which whoever presents it watches.
final class VPhoneLaunchpadIPSWImportController: VPhoneSheetController {
    private let importer: VPhoneLaunchpadIPSWImport
    /// The file's name, which can be long: the whole of it is the tooltip.
    private let label = VPhoneLabel(truncation: .byTruncatingMiddle)
    private let bar = NSProgressIndicator.bar()

    init(model: VPhoneLaunchpadModel) {
        importer = model.ipswImport
        super.init(title: String(localized: "Adding to IPSW Cache"), width: VPhoneLaunchpadSheetSize.width, keepsHeight: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let content = VPhoneStackView.vertical(spacing: 8, insets: NSEdgeInsets(all: 16), [])
        content.addFullWidth(label)
        content.addFullWidth(bar)
        install(content: content, actions: [
            VPhoneButton(String(localized: "Cancel")) { [importer] in importer.cancel() }.asCancel(),
        ])
        observe { controller in
            // The last state stays while the sheet closes.
            guard let copy = controller.importer.copy else {
                return
            }
            controller.label.text = copy.fileName
            controller.label.toolTip = copy.fileName
            controller.bar.doubleValue = copy.fraction
        }
    }
}
