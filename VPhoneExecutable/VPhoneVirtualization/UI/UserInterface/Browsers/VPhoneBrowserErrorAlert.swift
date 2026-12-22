import AppKit

/// Shows a browser model's error over its window for as long as the model has
/// one: a reload that clears the error closes the alert, and closing the alert
/// clears the error.
@MainActor
final class VPhoneBrowserErrorAlert {
    private var alert: NSAlert?

    func update(_ message: String?, over window: NSWindow?, onDismiss: @escaping @MainActor () -> Void) {
        guard let message else {
            if let alert {
                self.alert = nil
                alert.window.sheetParent?.endSheet(alert.window, returnCode: .cancel)
            }
            return
        }
        if let alert {
            alert.informativeText = message
            alert.layout()
            return
        }
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = VPhoneLocalization.string("Error")
        alert.informativeText = message
        alert.addButton(withTitle: VPhoneLocalization.string("OK"))
        self.alert = alert
        // AppKit queues the alert if a sheet is already showing.
        alert.beginSheetModal(for: window) { [weak self] _ in
            // Closed by `update`, the error is gone already.
            guard let self, self.alert === alert else { return }
            self.alert = nil
            onDismiss()
        }
    }
}
