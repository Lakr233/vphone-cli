import AppKit
import Observation
import VPhoneInterfaceKit

/// The commands Launchpad ran, newest first, in a sheet.
final class VPhoneLaunchpadCommandHistoryController: VPhoneSheetController, NSUserInterfaceValidations {
    typealias Entry = VPhoneLaunchpadCommandHistory.Entry

    @Observable
    final class State {
        var selection: Set<Entry.ID> = []
        /// Newest first until a header click replaces it.
        var sortOrder = [KeyPathComparator(\Entry.date, order: .reverse)]
    }

    private let history: VPhoneLaunchpadCommandHistory
    private let state = State()

    init(model: VPhoneLaunchpadModel) {
        history = model.history
        super.init(title: String(localized: "Recent Commands"), width: VPhoneLaunchpadSheetSize.wide)
    }

    private var entries: [Entry] {
        history.entries.sorted(using: state.sortOrder)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        install(
            content: switcher,
            accessory: [copyButton],
            actions: [VPhoneButton(String(localized: "Done")) { [weak self] in self?.dismissSheet() }.asDefault()],
        )
        view.height(460)
        observe { $0.updateList() }
        observe { $0.copyButton.isEnabled = !$0.state.selection.isEmpty }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if switcher.current === table {
            table.focus()
        }
    }

    // MARK: - List

    private let switcher = VPhoneSwitcherView()
    private let empty = VPhoneEmptyStateView(
        String(localized: "Commands that Launchpad runs appear here."),
        symbol: "terminal",
    )
    private lazy var table = makeTable()

    private func updateList() {
        let entries = entries
        guard !entries.isEmpty else {
            switcher.show(empty)
            return
        }
        table.setRows(entries)
        table.sortOrder = state.sortOrder
        table.selection = state.selection
        if switcher.current !== table {
            switcher.show(table)
            table.focus()
        }
    }

    /// The icon and time keep fixed widths, so the command gets the rest.
    private func makeTable() -> VPhoneTableView<Entry> {
        let table = VPhoneTableView<Entry>([
            .custom("", min: 16, max: 16, sort: KeyPathComparator(\.statusOrder)) {
                VPhoneStackView.horizontal(spacing: 0, [VPhoneLaunchpadStatusView(), VPhoneSpacer()])
            } update: { (cell: VPhoneStackView, entry) in
                (cell.arrangedSubviews.first as? VPhoneLaunchpadStatusView)?.status = entry.status
                    .map { $0 == 0 ? .passed : .failed } ?? .running
                cell.toolTip = entry.status.map { String(localized: "Exit status \($0)") }
            },
            .text(
                String(localized: "Started"), min: 64, max: 64,
                sort: KeyPathComparator(\.date),
                style: .digits(),
            ) { $0.date.formatted(date: .omitted, time: .standard) },
            .text(
                String(localized: "Command"), ideal: 400,
                sort: KeyPathComparator(\.text),
                style: .mono(NSFont.systemFontSize),
            ) { $0.text },
        ])
        table.onSelectionChange = { [state] in state.selection = $0 }
        table.onSortOrderChange = { [state] in state.sortOrder = $0 }
        table.contextMenu = { [weak self] ids in
            [VPhoneMenuItem(String(localized: "Copy Command"), isEnabled: !ids.isEmpty) { self?.copy(ids) }]
        }
        return table
    }

    // MARK: - Copying

    private lazy var copyButton = VPhoneButton(String(localized: "Copy")) { [weak self] in
        if let self {
            copy(state.selection)
        }
    }

    /// The selected commands, one per line, in the order the table shows them.
    private func commands(_ ids: Set<Entry.ID>) -> String {
        entries.filter { ids.contains($0.id) }.map(\.text).joined(separator: "\n")
    }

    private func copy(_ ids: Set<Entry.ID>) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(commands(ids), forType: .string)
    }

    /// Edit > Copy, which the table passes up to here.
    @objc(copy:) func copySelection(_: Any?) {
        if !state.selection.isEmpty {
            copy(state.selection)
        }
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action != #selector(copySelection(_:)) || !state.selection.isEmpty
    }
}

extension VPhoneLaunchpadCommandHistory.Entry {
    /// The status column's order: running, then succeeded, then failed by
    /// exit status.
    nonisolated var statusOrder: Int {
        status.map { Int($0) } ?? -1
    }
}
