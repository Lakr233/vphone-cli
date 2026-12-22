import AppKit
import VPhoneInterfaceKit

final class VPhoneGuestClipboardController: VPhoneGuestToolController {
    private static let textFont = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)

    private let model: VPhoneGuestClipboardModel
    private let switcher = VPhoneSwitcherView()

    // MARK: - Read Views

    private let readPane = VPhoneSwitcherView()
    private let loading = VPhoneLoadingView()
    private let notRead = VPhoneEmptyStateView(
        VPhoneLocalization.string("Clipboard Not Read"),
        symbol: "doc.on.clipboard",
        message: VPhoneLocalization.string("Choose Refresh to read the guest clipboard's text, image and types."),
    )
    private let nothing = VPhoneEmptyStateView(
        VPhoneLocalization.string("Clipboard Empty"),
        symbol: "clipboard",
        message: VPhoneLocalization.string("The guest clipboard holds no text or image. Copy something in the guest, then refresh."),
    )
    private let changeCountField = VPhoneGuestToolsFieldView(VPhoneLocalization.string("Change Count"))
    private let readAtField = VPhoneGuestToolsFieldView(VPhoneLocalization.string("Read At"))
    private let typesField = VPhoneGuestToolsFieldView(VPhoneLocalization.string("Types"))
    private let contentSwitcher = VPhoneSwitcherView()
    private let textView = VPhoneTextView(editable: false, font: textFont, inset: NSSize(width: 5, height: 10))
    private lazy var textBox = VPhoneGuestClipboardBoxView(textView)
    private let imageView = NSImageView()
    private lazy var imageBox = VPhoneGuestClipboardBoxView(imageView)
    private lazy var imageWidth = imageBox.widthAnchor.constraint(equalToConstant: 220)
    private lazy var clipboardPane = makeClipboardPane()
    private lazy var contents = makeContents()

    // MARK: - Write Views

    private lazy var composeView = VPhoneTextView(
        editable: true,
        font: Self.textFont,
        inset: NSSize(width: 6, height: 6),
    ) { [model] in model.composeText = $0 }
    private let characterCount = VPhoneLabel("", .mono(
        VPhoneTextStyle.caption.font.pointSize,
        color: .secondaryLabelColor,
    ))
    private lazy var writePane = makeWritePane()

    init(model: VPhoneGuestClipboardModel) {
        self.model = model
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let content = NSView()
        content.embed(switcher, insets: NSEdgeInsets(all: 16))
        install(content)

        observe { $0.updateMode() }
        observe { $0.updateReadPane() }
        observe { $0.updateClipboard() }
        observe { $0.updateWritePane() }
        observe { $0.updateToolbar() }
        observe { controller in
            let model = controller.model
            controller.statusBar.update(
                isConnected: model.control.isConnected,
                activity: model.activity?.title,
                status: model.status,
            )
        }
        observeChange(of: { $0.model.focusComposeRequested }) { controller, _ in controller.applyFocusRequest() }
        observeChange(of: { $0.model.mode }) { controller, mode in
            let model = controller.model
            if mode == .read, model.clipboard == nil {
                Task { await model.refresh() }
            } else if mode == .write {
                controller.focusCompose()
            }
        }
    }

    // MARK: - Focus

    /// A window made for a request has no focus to give until it is on screen.
    override func viewDidAppear() {
        super.viewDidAppear()
        applyFocusRequest()
    }

    private func applyFocusRequest() {
        guard model.focusComposeRequested, view.window != nil else { return }
        focusCompose()
        model.focusComposeRequested = false
    }

    private func focusCompose() {
        // The mode may have changed in this same turn, its pane not yet shown.
        updateMode()
        guard model.mode == .write else { return }
        view.window?.makeFirstResponder(composeView.textView)
    }

    // MARK: - Toolbar

    private lazy var modeControl = VPhoneGuestToolMode.segments { [model] in model.mode = $0 }
    private lazy var modeItem = VPhoneToolbarItem.view(
        "mode",
        VPhoneLocalization.string("Mode"),
        modeControl,
        help: modeControl.toolTip,
    )

    private lazy var copyTextItem = VPhoneToolbarItem.button(
        "copyText",
        VPhoneLocalization.string("Copy Text"),
        symbol: "doc.on.doc",
        help: VPhoneLocalization.string("Copy the guest text to the Mac clipboard"),
    ) { [model] in model.copyTextToMac() }

    private lazy var copyImageItem = VPhoneToolbarItem.button(
        "copyImage",
        VPhoneLocalization.string("Copy Image"),
        symbol: "photo.on.rectangle",
        help: VPhoneLocalization.string("Copy the guest image to the Mac clipboard"),
    ) { [model] in model.copyImageToMac() }

    private lazy var refreshItem = VPhoneToolbarItem.button(
        "refresh",
        VPhoneLocalization.string("Refresh"),
        symbol: "arrow.clockwise",
        help: VPhoneLocalization.string("Read the guest clipboard again (⌘R)"),
    ) { [model] in Task { await model.refresh() } }

    private lazy var pasteItem = VPhoneToolbarItem.button(
        "paste",
        VPhoneLocalization.string("Paste from Mac"),
        symbol: "doc.on.clipboard",
        help: VPhoneLocalization.string("Replace the text below with the Mac clipboard text"),
    ) { [model] in model.pasteFromMac() }

    private lazy var sendItem = VPhoneToolbarItem.button(
        "send",
        VPhoneLocalization.string("Send"),
        symbol: "paperplane",
        help: VPhoneLocalization.string("Set the guest clipboard to this text (⌘↩)"),
    ) { [model] in Task { await model.send() } }

    override func makeToolbar() -> VPhoneToolbar? {
        let toolbar = VPhoneToolbar(identifier: "vphone-guest-clipboard", [
            modeItem, .flexibleSpace(),
            copyTextItem, copyImageItem, refreshItem,
            pasteItem, sendItem,
        ])
        toolbar.toolbar.centeredItemIdentifiers = [modeItem.item.itemIdentifier]
        return toolbar
    }

    private func updateToolbar() {
        let isReading = model.mode == .read
        modeControl.selected = model.mode
        for item in [copyTextItem, copyImageItem, refreshItem] {
            item.isHidden = !isReading
        }
        for item in [pasteItem, sendItem] {
            item.isHidden = isReading
        }
        copyTextItem.isEnabled = model.canCopyText
        copyImageItem.isEnabled = model.canCopyImage
        refreshItem.isEnabled = !model.isBusy
        sendItem.isEnabled = model.canSend
    }

    override var shortcuts: [VPhoneShortcut] {
        let model = model
        return [
            VPhoneShortcut(VPhoneGuestToolMode.read.shortcut) { model.mode = .read },
            VPhoneShortcut(VPhoneGuestToolMode.write.shortcut) { model.mode = .write },
            VPhoneShortcut("r", isEnabled: model.mode == .read && !model.isBusy) {
                Task { await model.refresh() }
            },
            VPhoneShortcut(VPhoneShortcut.returnKey, isEnabled: model.mode == .write && model.canSend) {
                Task { await model.send() }
            },
        ]
    }

    private func updateMode() {
        switcher.show(model.mode == .read ? readPane : writePane)
    }

    // MARK: - Read

    private func updateReadPane() {
        if model.clipboard != nil {
            readPane.show(clipboardPane)
        } else if model.activity == .reading {
            readPane.show(loading)
        } else {
            readPane.show(notRead)
        }
    }

    private func updateClipboard() {
        changeCountField.value = String(model.clipboard?.changeCount ?? 0)
        readAtField.value = model.readDate?.formatted(date: .omitted, time: .standard) ?? "—"
        let types = model.clipboard?.types ?? []
        typesField.value = types.isEmpty ? VPhoneLocalization.string("None") : types.joined(separator: ", ")

        let text = model.clipboard?.text
        let image = model.clipboard?.imageData.flatMap(NSImage.init(data:))
        guard text != nil || image != nil else {
            contentSwitcher.show(nothing)
            return
        }
        textView.text = text ?? ""
        textBox.isHidden = text == nil
        imageView.image = image
        imageBox.isHidden = image == nil
        // Beside text the image takes a column; alone it has the whole pane.
        imageWidth.isActive = text != nil
        contentSwitcher.show(contents)
    }

    private func makeClipboardPane() -> NSView {
        let fields = VPhoneStackView.horizontal(
            spacing: 24,
            alignment: .top,
            [changeCountField, readAtField, typesField, VPhoneSpacer()],
        )
        // Where the three do not fit, the list of types is the one cut short.
        let narrowTypes = typesField.widthAnchor.constraint(equalToConstant: 0)
        narrowTypes.priority = .init(2)
        narrowTypes.isActive = true

        let pane = VPhoneStackView.vertical(spacing: 12, [])
        pane.addFullWidth(fields)
        pane.addFullWidth(contentSwitcher)
        contentSwitcher.setContentHuggingPriority(.init(1), for: .vertical)
        return pane
    }

    private func makeContents() -> NSView {
        textView.textView.setAccessibilityLabel(VPhoneLocalization.string("Guest clipboard text"))
        imageView.setAccessibilityLabel(VPhoneLocalization.string("Guest clipboard image"))
        imageView.imageScaling = .scaleProportionallyUpOrDown
        // The image fits the box; its own size must not push the window open.
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            imageView.setContentHuggingPriority(.init(1), for: axis)
            imageView.setContentCompressionResistancePriority(.init(1), for: axis)
        }
        let row = VPhoneStackView.horizontal(spacing: 12, alignment: .top, [textBox, imageBox])
        for box in [textBox, imageBox] {
            box.heightAnchor.constraint(equalTo: row.heightAnchor).isActive = true
        }
        return row
    }

    // MARK: - Write

    private func updateWritePane() {
        let text = model.composeText
        composeView.text = text
        characterCount.text = text.count == 1
            ? VPhoneLocalization.string("1 character")
            : VPhoneLocalization.string("\(text.count) characters")
    }

    private func makeWritePane() -> NSView {
        composeView.textView.setAccessibilityLabel(VPhoneLocalization.string("Text to send to the guest clipboard"))
        let pane = VPhoneStackView.vertical(spacing: 8, [])
        pane.addFullWidth(VPhoneGuestClipboardBoxView(composeView))
        pane.addFullWidth(characterCount)
        characterCount.setContentHuggingPriority(.required, for: .vertical)
        return pane
    }
}

// MARK: - Box

/// Content on the text background, in a rounded line.
private final class VPhoneGuestClipboardBoxView: NSView {
    init(_ content: NSView) {
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setContentHuggingPriority(.init(1), for: .vertical)
        embed(content)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override var wantsUpdateLayer: Bool {
        true
    }

    override func updateLayer() {
        layer?.cornerRadius = 6
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}
