import AppKit

// MARK: - Slot

/// One place that shows one of several views, and is always as tall as the
/// tallest of them: what is under it stays where it is when they change over.
public class VPhoneFormSlotView: NSView {
    private let views: [NSView]
    public private(set) var current: NSView?
    /// The width the hidden views were last laid out at.
    private var measuredWidth: CGFloat = 0

    /// - Parameter views: all it will ever show. The first one is shown.
    public init(_ views: [NSView]) {
        self.views = views
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        for view in views {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            // The least height that holds each of them; under the 750 with
            // which text resists being cut.
            let least = view.heightAnchor.constraint(equalToConstant: 0)
            least.priority = .init(590)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: topAnchor),
                view.leadingAnchor.constraint(equalTo: leadingAnchor),
                view.trailingAnchor.constraint(equalTo: trailingAnchor),
                bottomAnchor.constraint(greaterThanOrEqualTo: view.bottomAnchor),
                least,
            ])
        }
        let least = heightAnchor.constraint(equalToConstant: 0)
        least.priority = .init(590)
        least.isActive = true
        show(views.first)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    /// Shows one of the views, or none and keeps the room.
    public func show(_ view: NSView?) {
        current = view
        for other in views where other.isHidden != (other !== view) {
            other.isHidden = other !== view
        }
    }

    /// Wrapped text has its height only once it was laid out at its width,
    /// and what is hidden is not laid out: each view is, once per width.
    override public func layout() {
        super.layout()
        guard bounds.width > 0, measuredWidth != bounds.width else { return }
        measuredWidth = bounds.width
        for view in views where view.isHidden {
            view.isHidden = false
            view.layoutSubtreeIfNeeded()
            view.isHidden = true
        }
    }
}

// MARK: - Pages

/// The pages a segmented control chooses from, each a column of sections, in
/// a form or as the whole of one. They share the height of the tallest.
public final class VPhoneFormPagesView<Page: Hashable>: VPhoneFormSlotView {
    private let pages: [(page: Page, column: VPhoneFormColumnView)]

    public init(_ pages: [(page: Page, sections: [NSView])], selected: Page) {
        self.pages = pages.map { ($0.page, VPhoneFormColumnView($0.sections)) }
        self.selected = selected
        super.init(self.pages.map(\.column))
        showSelected()
    }

    public var selected: Page {
        didSet { showSelected() }
    }

    private func showSelected() {
        show(pages.first { $0.page == selected }?.column)
    }
}
