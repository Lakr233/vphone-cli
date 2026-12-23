import AppKit
import Observation
import VPhoneInterfaceKit

/// Offered once a creation has built a template: its clones need neither
/// IPSW, so the two downloads can go. Nothing is deleted without the
/// confirmation, and only files the IPSW cache holds.
@Observable
final class VPhoneLaunchpadTemplateIPSWOffer {
    private var files: [VPhoneLaunchpadIPSWFile] = []
    private var isDone = false
    @ObservationIgnored private var cacheDirectories: [URL] = []

    private static func size(_ files: [VPhoneLaunchpadIPSWFile]) -> String {
        VPhoneLaunchpadIPSWCacheController.size(files.reduce(0) { $0 + $1.size })
    }

    /// `saved`, and what can be done with the IPSWs, or was; nil while there
    /// is nothing to delete.
    func message(after saved: String, in window: NSWindow?) -> VPhoneFormMessage? {
        if isDone {
            return VPhoneFormMessage(saved + "\n" + String(localized: "The IPSWs were deleted."))
        }
        guard !files.isEmpty else { return nil }
        return VPhoneFormMessage(
            saved + "\n" + String(localized: "Machines from this template do not need its IPSWs (\(Self.size(files)))."),
            action: (String(localized: "Delete IPSWs…"), { [weak self, weak window] in self?.confirmDeletion(in: window) }),
        )
    }

    private func confirmDeletion(in window: NSWindow?) {
        window?.confirm(
            String(localized: "Delete the IPSWs this template came from?"),
            String(localized: "\(files.map(\.name).joined(separator: ", ")) are deleted from the IPSW cache. A machine with other options downloads them again."),
            action: String(localized: "Delete \(Self.size(files))"),
            isDestructive: true,
            cancel: String(localized: "Cancel"),
        ) { [weak self] in
            Task { await self?.delete(in: window) }
        }
    }

    private func delete(in window: NSWindow?) async {
        var remaining = files
        for file in files {
            do {
                try await VPhoneLaunchpadIPSWCache.removeIPSW(file.url, cacheDirectories: cacheDirectories)
                remaining.removeAll { $0.id == file.id }
            } catch {
                files = remaining
                window?.inform(
                    String(localized: "Unable to Delete \(file.name)"),
                    error.localizedDescription,
                    ok: String(localized: "OK"),
                )
                return
            }
        }
        files = []
        isDone = true
    }

    /// Finds the cached IPSWs `creation` was given as sources and no unfinished
    /// creation still reads.
    func scan(_ creation: VPhoneLaunchpadCreationPipeline, library: VPhoneLaunchpadMachineLibrary) async {
        guard files.isEmpty, !isDone else { return }
        (files, cacheDirectories) = await Self.find(creation, library: library)
    }

    private static func find(
        _ creation: VPhoneLaunchpadCreationPipeline,
        library: VPhoneLaunchpadMachineLibrary,
    ) async -> ([VPhoneLaunchpadIPSWFile], [URL]) {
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
