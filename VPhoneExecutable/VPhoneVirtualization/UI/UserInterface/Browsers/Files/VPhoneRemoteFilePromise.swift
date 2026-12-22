import AppKit
import UniformTypeIdentifiers
import VPhoneCoreKit

/// A guest file dragged out of the file browser. It is downloaded when it is
/// dropped, not when the drag starts.
final class VPhoneRemoteFilePromise: NSObject, NSFilePromiseProviderDelegate {
    private let file: VPhoneRemoteFile
    private let control: VPhoneGuestControl

    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private init(file: VPhoneRemoteFile, control: VPhoneGuestControl) {
        self.file = file
        self.control = control
    }

    /// What dragging `file` carries; nil for a folder, which has no one file
    /// to hand over.
    @MainActor
    static func provider(for file: VPhoneRemoteFile, control: VPhoneGuestControl) -> NSFilePromiseProvider? {
        guard !file.isDirectoryLike else { return nil }
        let promise = VPhoneRemoteFilePromise(file: file, control: control)
        let provider = NSFilePromiseProvider(fileType: UTType.data.identifier, delegate: promise)
        // The provider holds its delegate weakly.
        provider.userInfo = promise
        return provider
    }

    func filePromiseProvider(_: NSFilePromiseProvider, fileNameForType _: String) -> String {
        file.name
    }

    func operationQueue(for _: NSFilePromiseProvider) -> OperationQueue {
        Self.queue
    }

    nonisolated func filePromiseProvider(
        _: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping ((any Error)?) -> Void,
    ) {
        let completion = VPhoneRemoteFilePromiseCompletion(handler: completionHandler)
        Task { [file, control] in
            do {
                let data = try await control.downloadFile(path: file.path)
                try Self.write(data, named: file.name, to: url)
                completion.handler(nil)
            } catch {
                completion.handler(error)
            }
        }
    }

    /// Creates the file in a fresh private directory, exclusively and under
    /// quarantine, then moves it into place, which replaces nothing and
    /// follows no link.
    private nonisolated static func write(_ data: Data, named name: String, to url: URL) throws {
        let directory = try VPhoneHostDownloadDirectory.makeTemporary()
        defer { try? FileManager.default.removeItem(at: directory.url) }
        let file = try directory.writeNewFile(named: name, data: data)
        VPhoneHostDownloadDirectory.markQuarantined(file)
        try FileManager.default.moveItem(at: file, to: url)
    }
}

/// AppKit takes the answer on any thread, which its handler type does not say.
private struct VPhoneRemoteFilePromiseCompletion: @unchecked Sendable {
    let handler: ((any Error)?) -> Void
}
