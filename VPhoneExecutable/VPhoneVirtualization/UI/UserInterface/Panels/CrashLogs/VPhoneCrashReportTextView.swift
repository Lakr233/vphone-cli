import AppKit
import VPhoneInterfaceKit

/// A read-only, selectable monospace text view for report text. AppKit's
/// text system lays out only what is visible, so reports of several
/// megabytes open without stalling the window, and lines scroll sideways
/// unless `wrapsLines` is on.
final class VPhoneCrashReportTextView: NSView {
    private let scrollView = NSScrollView()
    private let textView: NSTextView
    private let textStorage = NSTextStorage()
    private var identity: String?
    private var text = ""

    /// Whether long lines wrap to the width of the view.
    var wrapsLines = false {
        didSet {
            if wrapsLines != oldValue {
                applyWrapping()
            }
        }
    }

    init() {
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        textStorage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        layoutManager.addTextContainer(container)
        textView = NSTextView(frame: .zero, textContainer: container)
        super.init(frame: .zero)

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.setAccessibilityLabel(VPhoneLocalization.string("Report text"))

        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.documentView = textView
        embed(scrollView)
        applyWrapping()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Shows a report from its first line. The report already on screen is
    /// left as it is, with its layout, selection and scroll position.
    ///
    /// - Parameter identity: tells two reports with the same text apart.
    func show(_ text: String, identity: String) {
        // For the string already shown the comparison ends at its storage.
        guard identity != self.identity || text != self.text else { return }
        self.identity = identity
        self.text = text
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.textColor,
        ]
        textStorage.setAttributedString(NSAttributedString(string: text, attributes: attributes))
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.scroll(.zero)
    }

    // MARK: - Wrapping

    private func applyWrapping() {
        guard let container = textView.textContainer else { return }
        scrollView.hasHorizontalScroller = !wrapsLines
        textView.isHorizontallyResizable = !wrapsLines
        container.widthTracksTextView = wrapsLines
        if wrapsLines {
            let width = scrollView.contentSize.width
            textView.setFrameSize(NSSize(width: width, height: textView.frame.height))
            container.containerSize = NSSize(
                width: max(width - textView.textContainerInset.width * 2, 0),
                height: CGFloat.greatestFiniteMagnitude,
            )
        } else {
            container.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
        textView.sizeToFit()
    }
}
