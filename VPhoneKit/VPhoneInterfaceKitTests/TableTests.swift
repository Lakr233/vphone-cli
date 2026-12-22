import AppKit
import Testing
@testable import VPhoneInterfaceKit

@Suite("Table", .serialized)
@MainActor
struct TableTests {
    private struct Item: Identifiable {
        let id: Int
        var name: String
        var size: Int
    }

    private let table = VPhoneTableView<Item>([
        .text("Name", ideal: 160, sort: KeyPathComparator(\.name)) { $0.name },
        .text("Size", ideal: 80, sort: KeyPathComparator(\.size)) { String($0.size) },
    ])
    private let items = (0 ..< 50).map { Item(id: $0, name: "item \($0)", size: $0) }

    @Test("Setting rows and selection is silent, and the selection follows its rows")
    func selection() {
        var reported: [Set<Int>] = []
        table.onSelectionChange = { reported.append($0) }
        table.setRows(items)
        table.selection = [5, 6]
        table.setRows(Array(items.dropFirst()))
        #expect(table.selection == [5, 6])
        #expect(reported.isEmpty)

        table.tableView.selectRowIndexes([0], byExtendingSelection: false)
        #expect(reported == [[1]])

        // A selected row that is gone leaves the selection.
        table.setRows(Array(items.dropFirst(2)))
        #expect(table.selection.isEmpty)
    }

    @Test("The sort order is set silently and reported from the headers")
    func sorting() {
        var reported = 0
        table.onSortOrderChange = { _ in reported += 1 }
        table.sortOrder = [KeyPathComparator(\Item.size, order: .reverse)]
        #expect(reported == 0)
        #expect(table.sortOrder.first?.order == .reverse)

        table.tableView.sortDescriptors = [NSSortDescriptor(key: "0", ascending: true)]
        #expect(reported == 1)
        #expect(table.sortOrder.first?.keyPath == \Item.name)
    }

    @Test("A row that changed in place is filled again")
    func refresh() throws {
        let controller = NSViewController()
        controller.view = table
        let window = showWindow(controller, width: 400, height: 200)
        var changed = items
        table.setRows(changed)
        window.layoutIfNeeded()
        changed[0].name = "renamed"
        table.setRows(changed)
        let cell = try #require(table.tableView.view(atColumn: 0, row: 0, makeIfNecessary: true))
        #expect((cell.subviews.first as? VPhoneLabel)?.text == "renamed")
        window.close()
    }
}
