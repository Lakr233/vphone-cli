import AppKit
import VPhoneInterfaceKit

/// Offered once a creation has built a template: its clones need neither
/// IPSW, so the two downloads can go. Nothing is deleted without the
/// confirmation, and only files the IPSW cache holds.
final class VPhoneLaunchpadTemplateIPSWOfferView: NSView {
    private var files: [VPhoneLaunchpadIPSWFile] = []
    private var cacheDirectories: [URL] = []
    private let section = VPhoneFormSection(String(localized: "Downloaded Firmware"))
    private let deleteButton = VPhoneButton(String(localized: "Delete IPSWs…"))
    private lazy var deleteRow = VPhoneFormRow(content: VPhoneStackView.horizontal([VPhoneSpacer(), deleteButton]))

    init() {
        super.init(frame: .zero)
        embed(section)
        deleteButton.onPress = { [weak self] in self?.confirmDeletion() }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    func show(_ files: [VPhoneLaunchpadIPSWFile], cacheDirectories: [URL]) {
        self.files = files
        self.cacheDirectories = cacheDirectories
        section.rows = files.map { file in
            let row = VPhoneFormRow(file.name, VPhoneLabel(
                VPhoneLaunchpadIPSWCacheController.size(file.size),
                .digits(color: .secondaryLabelColor),
            ).fixedWidth())
            row.titleLabel.lineBreakMode = .byTruncatingMiddle
            row.titleLabel.toolTip = file.name
            return row
        } + [deleteRow]
        section.footer = String(localized: "Machines from this template need neither IPSW. A machine with other options downloads them again.")
        deleteButton.isEnabled = !files.isEmpty
    }

    private func showDeleted() {
        section.rows = [VPhoneFormRow.notice(
            "checkmark.circle",
            .wrapping(String(localized: "The IPSWs were deleted."), .secondary),
        )]
        section.footer = nil
    }

    private func confirmDeletion() {
        let total = files.reduce(0) { $0 + $1.size }
        window?.confirm(
            String(localized: "Delete the IPSWs this template came from?"),
            String(localized: "\(files.map(\.name).joined(separator: ", ")) are deleted from the IPSW cache."),
            action: String(localized: "Delete \(VPhoneLaunchpadIPSWCacheController.size(total))"),
            isDestructive: true,
            cancel: String(localized: "Cancel"),
        ) { [weak self] in
            Task { await self?.delete() }
        }
    }

    private func delete() async {
        var remaining = files
        for file in files {
            do {
                try await VPhoneLaunchpadIPSWCache.removeIPSW(file.url, cacheDirectories: cacheDirectories)
                remaining.removeAll { $0.id == file.id }
            } catch {
                show(remaining, cacheDirectories: cacheDirectories)
                window?.inform(
                    String(localized: "Unable to Delete \(file.name)"),
                    error.localizedDescription,
                    ok: String(localized: "OK"),
                )
                return
            }
        }
        files = []
        showDeleted()
    }

    /// The cached IPSWs `creation` was given as sources and no unfinished
    /// creation still reads.
    static func scan(
        _ creation: VPhoneLaunchpadCreationPipeline,
        library: VPhoneLaunchpadMachineLibrary,
    ) async -> (files: [VPhoneLaunchpadIPSWFile], directories: [URL]) {
        let sources = [creation.options.iphoneSource, creation.options.cloudOSSource]
        #if DEBUG
            if VPhoneLaunchpadPreview.isActive {
                let scan = VPhoneLaunchpadPreview.ipswScan
                return (scan.ipsws.filter { file in sources.contains { VPhoneLaunchpadIPSWUse.source($0, is: file) } }, scan.cacheDirectories)
            }
        #endif
        guard let scan = try? await VPhoneLaunchpadIPSWCache.scan(libraryRoots: library.roots, machineFolders: []) else {
            return ([], [])
        }
        let busy = library.creations.values.filter { !$0.isFinished && $0 !== creation }
            .flatMap { [$0.options.iphoneSource, $0.options.cloudOSSource] }
        let files = scan.ipsws.filter { file in
            !file.isDownloading
                && sources.contains { VPhoneLaunchpadIPSWUse.source($0, is: file) }
                && !busy.contains { VPhoneLaunchpadIPSWUse.source($0, is: file) }
        }
        return (files, scan.cacheDirectories)
    }
}
