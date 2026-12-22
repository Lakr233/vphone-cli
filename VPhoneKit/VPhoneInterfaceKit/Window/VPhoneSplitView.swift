import AppKit

/// Panes side by side, or one over the other, with a divider to drag.
public final class VPhoneSplitView: NSView, NSSplitViewDelegate {
    public struct Pane {
        let view: NSView
        let minLength: CGFloat
        let maxLength: CGFloat
        let idealLength: CGFloat?

        /// - Parameter ideal: the length the pane opens with; the one pane
        ///   without it takes the rest, and what a resize adds or removes.
        public init(_ view: NSView, min: CGFloat, ideal: CGFloat? = nil, max: CGFloat = .greatestFiniteMagnitude) {
            self.view = view
            minLength = min
            idealLength = ideal
            maxLength = max
        }
    }

    private let splitView = NSSplitView()
    private let panes: [Pane]
    private let isSideBySide: Bool
    private var hasPlacedDividers = false

    public init(sideBySide: Bool, _ panes: [Pane]) {
        self.panes = panes
        isSideBySide = sideBySide
        super.init(frame: .zero)
        splitView.isVertical = sideBySide
        splitView.dividerStyle = .thin
        for (index, pane) in panes.enumerated() {
            splitView.addArrangedSubview(pane.view)
            // Over whatever a pane's content asks for, or the divider moves as
            // the content changes; under the 490 a dragged divider has.
            splitView.setHoldingPriority(pane.idealLength == nil ? .defaultLow : .init(480), forSubviewAt: index)
            let length = sideBySide ? pane.view.widthAnchor : pane.view.heightAnchor
            length.constraint(greaterThanOrEqualToConstant: pane.minLength).isActive = true
            if pane.maxLength < .greatestFiniteMagnitude {
                length.constraint(lessThanOrEqualToConstant: pane.maxLength).isActive = true
            }
        }
        embed(splitView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override public func layout() {
        super.layout()
        let total = isSideBySide ? bounds.width : bounds.height
        // A window lays its content out once at the smallest size, before it
        // has its own; an ideal length does not fit there yet. One that is on
        // screen has its size, however small.
        let needed = panes.map { $0.idealLength ?? $0.minLength }.reduce(0, +)
            + splitView.dividerThickness * CGFloat(panes.count - 1)
        guard !hasPlacedDividers, total > 0, total >= needed || window?.isVisible == true else { return }
        hasPlacedDividers = true
        // The panes have no frames before this, and a divider set then moves.
        splitView.layoutSubtreeIfNeeded()
        // From each end toward the pane that has no length of its own. A
        // divider's position is where it starts; the pane after it is as much
        // further on as the divider is thick.
        let divider = splitView.dividerThickness
        var offset: CGFloat = 0
        for (index, pane) in panes.enumerated().dropLast() {
            guard let ideal = pane.idealLength else { break }
            splitView.setPosition(offset + ideal, ofDividerAt: index)
            offset += ideal + divider
        }
        offset = total
        for (index, pane) in panes.enumerated().dropFirst().reversed() {
            guard let ideal = pane.idealLength else { break }
            offset -= ideal + divider
            splitView.setPosition(offset, ofDividerAt: index - 1)
        }
    }
}
