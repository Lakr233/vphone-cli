import AppKit

/// One column of a `VPhoneTableView`: its title and widths, how its rows
/// compare, and the view that shows a row.
@MainActor
public struct VPhoneTableColumn<Row> {
    let title: String
    let minWidth: CGFloat
    let idealWidth: CGFloat
    let maxWidth: CGFloat
    let comparator: KeyPathComparator<Row>?
    let alignment: NSTextAlignment
    let makeCell: @MainActor () -> NSView
    let updateCell: @MainActor (NSView, Row) -> Void

    /// A column of single-line text.
    ///
    /// - Parameters:
    ///   - sort: what a click on the header sorts by; nil for none.
    ///   - style: the font and color, unless `color` gives a row its own.
    ///   - help: a row's tooltip; by default the text itself, so a truncated
    ///     value can be read.
    public static func text(
        _ title: String,
        min: CGFloat = 40,
        ideal: CGFloat? = nil,
        max: CGFloat = .greatestFiniteMagnitude,
        sort: KeyPathComparator<Row>? = nil,
        alignment: NSTextAlignment = .natural,
        style: VPhoneTextStyle = .body,
        truncation: NSLineBreakMode = .byTruncatingMiddle,
        color: (@MainActor (Row) -> NSColor)? = nil,
        help: (@MainActor (Row) -> String?)? = nil,
        _ text: @escaping @MainActor (Row) -> String,
    ) -> Self {
        custom(title, min: min, ideal: ideal, max: max, sort: sort, alignment: alignment) {
            let label = VPhoneLabel("", style, truncation: truncation)
            label.alignment = alignment
            return label
        } update: { (label: VPhoneLabel, row) in
            let value = text(row)
            label.text = value
            label.toolTip = help.map { $0(row) } ?? value
            if let color {
                label.textColor = color(row)
            }
        }
    }

    /// A column of one kind of view. `make` builds it and `update` fills it;
    /// a view is filled again for another row as the table scrolls, so
    /// `update` sets everything a row decides.
    public static func custom<Cell: NSView>(
        _ title: String,
        min: CGFloat = 40,
        ideal: CGFloat? = nil,
        max: CGFloat = .greatestFiniteMagnitude,
        sort: KeyPathComparator<Row>? = nil,
        alignment: NSTextAlignment = .natural,
        make: @escaping @MainActor () -> Cell,
        update: @escaping @MainActor (Cell, Row) -> Void,
    ) -> Self {
        Self(
            title: title,
            minWidth: min,
            idealWidth: ideal ?? min,
            maxWidth: max,
            comparator: sort,
            alignment: alignment,
            makeCell: make,
            updateCell: { view, row in
                if let cell = view as? Cell {
                    update(cell, row)
                }
            },
        )
    }
}
