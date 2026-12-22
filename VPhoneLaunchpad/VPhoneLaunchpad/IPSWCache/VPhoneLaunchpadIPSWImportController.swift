import AppKit
import VPhoneInterfaceKit

/// The progress of an IPSW's copy into the cache, with Cancel. It closes with
/// the copy, which whoever presents it watches.
final class VPhoneLaunchpadIPSWImportController: VPhoneSheetController {
    private let importer: VPhoneLaunchpadIPSWImport
    private let label = VPhoneLabel.wrapping(maxLines: 2)
    private let bar = NSProgressIndicator.bar()

    init(model: VPhoneLaunchpadModel) {
        importer = model.ipswImport
        super.init(title: String(localized: "Adding IPSW"), width: VPhoneLaunchpadSheetSize.width)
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
            controller.label.text = String(localized: "Copying \(copy.fileName) into the IPSW cache…")
            controller.bar.doubleValue = copy.fraction
        }
    }
}
