import AppKit
import VPhoneInterfaceKit

/// The one window: the machine list, and over it the panels, the IPSW import
/// and the errors of work that belongs to no sheet. It is made once and kept
/// when it closes, since in menu bar mode it opens again.
final class VPhoneLaunchpadMainWindowController: NSWindowController {
    /// The name SwiftUI gave the window's frame before Launchpad drew its own
    /// window, so the window stays where it was.
    private static let frameName = "main"

    private let model: VPhoneLaunchpadModel
    private let content: VPhoneLaunchpadMachinesController

    init(model: VPhoneLaunchpadModel) {
        self.model = model
        content = VPhoneLaunchpadMachinesController(model: model)
        let size = NSSize(width: 900, height: 450)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false,
        )
        window.title = String(localized: "Machines")
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.primary, .fullScreenPrimary]
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        super.init(window: window)
        shouldCascadeWindows = false
        window.contentViewController = content
        content.toolbar.install(in: window)
        window.contentMinSize = NSSize(width: 640, height: 320)
        window.setContentSize(size)
        placeWindow(window)
        installPresentations()
        // Coming back from Settings, with or without Host Setup open.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil,
        )
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    private func placeWindow(_ window: NSWindow) {
        window.center()
        #if DEBUG
            // The snapshot run sizes the window for its pictures.
            if VPhoneLaunchpadPreview.isActive {
                return
            }
        #endif
        window.setFrameUsingName(Self.frameName)
        window.setFrameAutosaveName(Self.frameName)
    }

    /// Shows the window, also when it was closed or minimized.
    func open() {
        window?.makeKeyAndOrderFront(nil)
        // Does nothing after the first time.
        Task { [model] in await model.start() }
    }

    @objc private func applicationDidBecomeActive() {
        model.host.refreshDeveloperTools()
    }

    // MARK: - Sheets and alerts

    private func installPresentations() {
        let model = model
        let panels = VPhoneLaunchpadPresentation(item: { model.panel }, id: { $0 }) { panel, window, done in
            window.present(Self.controller(for: panel, model: model), onDismiss: done)
        } onDismiss: { panel in
            if model.panel == panel {
                model.panel = nil
            }
            model.panelDidDismiss()
        }
        content.present(panels)
        // Over whatever sheet is open: the copy can start from Finder. Only
        // the end of the copy closes it.
        content.present(VPhoneLaunchpadPresentation(item: { model.ipswImport.copy }, id: { $0.id }) { _, window, done in
            window.present(VPhoneLaunchpadIPSWImportController(model: model), onDismiss: done)
        } onDismiss: { _ in })
        content.present(VPhoneLaunchpadPresentation(item: { model.ipswImport.outcome }, id: { $0.id }) { outcome, window, done in
            window.inform(outcome.title, outcome.message, ok: String(localized: "OK"), onDismiss: done)
        } onDismiss: { outcome in
            if model.ipswImport.outcome?.id == outcome.id {
                model.ipswImport.outcome = nil
            }
        })
        content.present(VPhoneLaunchpadPresentation(item: { model.updater.outcome }, id: { $0.id }) { outcome, window, done in
            guard let page = outcome.page else {
                window.inform(outcome.title, outcome.message, ok: String(localized: "OK"), onDismiss: done)
                return
            }
            window.confirm(
                outcome.title,
                outcome.message,
                action: String(localized: "View on GitHub"),
                cancel: String(localized: "Cancel"),
                onCancel: done,
            ) {
                NSWorkspace.shared.open(page)
                done()
            }
        } onDismiss: { outcome in
            if model.updater.outcome?.id == outcome.id {
                model.updater.outcome = nil
            }
        })
        // A sheet shows its own errors; these cover work done with none open,
        // such as the helper update on launch.
        let hasNoPanel = { model.panel == nil && !panels.isShown }
        content.alertErrors(isEnabled: hasNoPanel) {
            model.host.actionError
        } clear: {
            model.host.actionError = nil
        }
        content.alertErrors(isEnabled: hasNoPanel) {
            model.bundles.actionError
        } clear: {
            model.bundles.actionError = nil
        }
    }

    private static func controller(
        for panel: VPhoneLaunchpadModel.Panel,
        model: VPhoneLaunchpadModel,
    ) -> VPhoneSheetController {
        switch panel {
        case .hostSetup: VPhoneLaunchpadHostSetupController(model: model)
        case .coreBundle: VPhoneLaunchpadCoreBundleController(model: model)
        case .bundleInstall: VPhoneLaunchpadInstallController(model: model)
        case .ipswCache: VPhoneLaunchpadIPSWCacheController(model: model)
        case .templates: VPhoneLaunchpadTemplatesController(model: model)
        case .update: VPhoneLaunchpadUpdateController(model: model)
        }
    }
}
